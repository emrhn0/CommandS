import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../password_vault.dart';
import '../workspace_store.dart';
import 'settings_sync.dart';
import 'sync_crypto.dart';
import 'sync_merge.dart';

/// One row of `sync_items` as stored on the server.
class RemoteRow {
  RemoteRow({
    required this.kind,
    required this.id,
    required this.payload,
    this.encrypted = false,
    this.deleted = false,
    this.updatedAt,
  });

  final String kind;
  final String id;
  final String payload;
  final bool encrypted;
  final bool deleted;
  final DateTime? updatedAt;

  String get key => '$kind:$id';
}

/// The account row: whether end-to-end encryption is on, and the value that
/// tells a right sync key from a wrong one.
class SyncAccount {
  const SyncAccount({this.e2e = false, this.keyCheck});
  final bool e2e;
  final String? keyCheck;
}

/// The server has no tables for workspaces yet; the first one still syncs.
class WorkspacesUnavailable implements Exception {}

/// The server, as sync needs it. The real one is Supabase
/// (supabase_backend.dart); tests use one in memory.
abstract class SyncBackend {
  /// The `workspace` the rows describing the workspaces themselves are in,
  /// and the account's settings.
  static const registry = '_';

  /// The account: a Google and a GitHub sign-in are two, even with one email.
  String? get userId;
  /// What the account is shown as: the GitHub user name, or the email.
  String? get accountName;

  /// How the signed-in user signed in: `google` or `github`.
  String? get provider;

  /// Signs back in with the session saved on this computer, if any.
  Future<void> restore();
  /// Sign-in with [provider] (`google` or `github`) in the browser. With
  /// [again], the account is picked again: used to confirm it is the owner
  /// before the account is deleted.
  Future<void> signIn({String provider = 'google', bool again = false});
  Future<void> signOut();

  /// Deletes the account and everything synced with it on the server.
  Future<void> deleteAccount();

  Future<SyncAccount?> account();
  Future<void> saveAccount(SyncAccount account);

  /// Rows changed after [since]; all rows when null.
  Future<List<RemoteRow>> pull(DateTime? since, {String workspace = WorkspaceStore.main});
  Future<void> push(List<RemoteRow> rows, {String workspace = WorkspaceStore.main});

  /// Passwords kept server-side while end-to-end encryption is off, by
  /// item key and field.
  Future<Map<String, Secrets>> secrets({String workspace = WorkspaceStore.main});
  Future<void> putSecrets(Map<String, Secrets> secrets, {String workspace = WorkspaceStore.main});
  Future<void> deleteSecrets(Map<String, List<String>> fields, {String workspace = WorkspaceStore.main});

  /// Takes a workspace and everything in it off the server. With [keep], the
  /// other computers keep their copy as their own; without, they drop it.
  Future<void> removeWorkspace(String workspace, {required bool keep});

  /// Fires when another device changed something.
  Stream<void> get changes;
}

/// What sync reads from and writes to: the app's saved lists.
class SyncHost {
  SyncHost({
    required this.read,
    required this.apply,
    required this.loadFailed,
    required this.backUp,
    this.workspaces,
    this.settingsApplied,
  });

  final SyncData Function() read;
  final Future<void> Function(SyncData data) apply;

  /// The saved lists could not be read: sync must not touch anything.
  final bool Function() loadFailed;

  /// A local backup, taken before sync first merges or removes anything.
  final Future<void> Function() backUp;

  /// Without it there is one list, the account's first workspace.
  final WorkspaceStore? workspaces;

  /// Stored settings were replaced by the account's: they take effect now.
  final Future<void> Function()? settingsApplied;
}

enum SyncStatus { signedOut, signingIn, syncing, upToDate, offline, needsKey, confirmDeletes, storageError }

/// Keeps this computer's saved connections in step with the account's other
/// devices. This computer's copy stays the one the app uses; the server only
/// carries changes between devices. Nothing is lost on the way:
///
/// * the first sync on a computer takes a backup and removes nothing;
/// * a deletion from another device is applied only to an item not changed
///   here, after a backup, and many at once wait for the user to confirm;
/// * a store that could not be read is never synced.
class SyncService extends ChangeNotifier {
  SyncService({
    required this.backend,
    required this.host,
    this.debounce = const Duration(milliseconds: 800),
    this.prefsPrefix = 'commands.sync.',
  });

  final SyncBackend backend;
  final SyncHost host;
  final Duration debounce;

  /// Where this computer keeps what it has synced; tests give each simulated
  /// computer its own.
  final String prefsPrefix;

  SyncStatus status = SyncStatus.signedOut;
  String? lastError;
  DateTime? lastSync;
  bool e2e = false;

  /// This sign-in put another account's workspaces aside.
  bool listSwitched = false;
  String? _opened;

  /// How many items another device's deletions would remove, while
  /// [status] is [SyncStatus.confirmDeletes].
  int pendingDeletes = 0;
  List<String> _pendingDeleteKeys = [];

  bool get signedIn => backend.userId != null;
  String? get accountName => backend.accountName;

  /// How this account signed in: `google` or `github`.
  String? get provider => backend.provider;

  /// Deletions of more than this many items at once wait for the user.
  static const massDeleteLimit = 5;

  String get _kStatePrefix => '${prefsPrefix}state.';
  String get _kKeyPrefix => '${prefsPrefix}key.';
  String get _kResealPrefix => '${prefsPrefix}reseal.';

  StreamSubscription<void>? _changes;
  Timer? _timer;
  bool _running = false;
  bool _again = false;
  bool _applying = false;

  /// The account is being deleted: nothing may be sent back to the server.
  bool _deleting = false;

  /// The server has no table for workspaces yet: only the first one syncs.
  bool _noWorkspaces = false;
  bool waitsForServer(Workspace w) =>
      _noWorkspaces && signedIn && w.account == backend.userId && w.remote != WorkspaceStore.main;

  /// What to show: a sync running in the background keeps the last outcome
  /// on screen, so the panel and the dot do not flicker with every round.
  SyncStatus get shownStatus => status == SyncStatus.syncing ? _settled ?? status : status;
  SyncStatus? _settled;

  void _set(SyncStatus s, [String? error]) {
    if (s != SyncStatus.syncing) _settled = s == SyncStatus.signedOut || s == SyncStatus.signingIn ? null : s;
    status = s;
    lastError = error;
    notifyListeners();
  }

  Future<void> start() async {
    try {
      await backend.restore();
    } catch (e) {
      debugPrint('Sync session could not be restored: ${e.runtimeType}');
    }
    if (signedIn) await _signedIn();
  }

  Future<void> signIn({String provider = 'google'}) async {
    _set(SyncStatus.signingIn);
    try {
      await backend.signIn(provider: provider);
    } catch (e) {
      _set(SyncStatus.signedOut, '$e');
      return;
    }
    if (!signedIn) return _set(SyncStatus.signedOut);
    await _signedIn();
  }

  Future<void> _signedIn() async {
    _changes ??= backend.changes.listen((_) => localChanged());
    await sync();
  }

  /// Stops syncing. Everything saved on this computer stays.
  Future<void> signOut() async {
    _timer?.cancel();
    _settingsTimer?.cancel();
    await _changes?.cancel();
    _changes = null;
    try {
      await backend.signOut();
    } catch (_) {}
    e2e = false;
    listSwitched = false;
    _opened = null;
    _set(SyncStatus.signedOut);
  }

  /// Something was saved here, or another device changed something.
  void localChanged() {
    if (_applying || _deleting || !signedIn) return;
    _timer?.cancel();
    _timer = Timer(debounce, () => unawaited(sync()));
  }

  Timer? _settingsTimer;

  /// A setting may have changed: called often, so it looks only now and then
  /// and syncs only if one did.
  void settingsChanged() {
    if (_applying || _deleting || !signedIn || _noWorkspaces || (_settingsTimer?.isActive ?? false)) return;
    _settingsTimer = Timer(debounce, () async {
      final uid = backend.userId;
      if (uid == null || _opened != uid) return;
      final prefs = await SharedPreferences.getInstance();
      if (SettingsMerge.changed(prefs, _settingIds(uid), _settingsState(prefs, uid))) localChanged();
    });
  }

  /// Sends what is waiting before the workspace changes. Not for long: what
  /// does not make it goes out when the workspace is opened again.
  Future<void> flush() async {
    if (!signedIn || !(_running || (_timer?.isActive ?? false))) return;
    _timer?.cancel();
    if (_running) {
      _again = true;
    } else {
      unawaited(sync());
    }
    await _rounds?.future.timeout(const Duration(milliseconds: 1500), onTimeout: () {});
  }

  Completer<void>? _rounds;

  /// One sync round now; another follows if anything changes meanwhile.
  Future<void> sync({bool allowDeletes = false}) async {
    if (!signedIn || _deleting) return;
    if (_running) {
      _again = true;
      return;
    }
    _running = true;
    final rounds = _rounds = Completer<void>();
    try {
      do {
        _again = false;
        await _round(allowDeletes: allowDeletes);
        allowDeletes = false;
      } while (_again && signedIn);
    } catch (e) {
      debugPrint('Sync failed: $e');
      _set(SyncStatus.offline, '$e');
    } finally {
      _running = false;
      rounds.complete();
    }
    // Asked for while a round was failing, say by a sign-in.
    if (_again && signedIn) await sync();
  }

  /// Waits until nothing is being synced any more.
  Future<void> _settle() async {
    await sync();
    while (_running) {
      await _rounds?.future;
    }
  }

  /// Brings the items of [which] to this computer, opening one after another:
  /// only the workspace in use is synced. False if one could not be.
  Future<bool> _fetch(List<Workspace> which) async {
    final store = host.workspaces!;
    final back = store.current.id;
    var ok = true;
    try {
      for (final w in which) {
        await store.switchTo(w.id);
        await _settle();
        // Without its key or its table on the server there is nothing to get.
        ok = ok &&
            (waitsForServer(w) ||
                const {SyncStatus.upToDate, SyncStatus.confirmDeletes, SyncStatus.needsKey}.contains(status));
      }
    } finally {
      await store.switchTo(back);
    }
    return ok;
  }

  /// Before a workspace leaves the server: one never opened on this computer
  /// has its items only there. False if they could not be brought here.
  Future<bool> bringHere(Workspace w) async {
    final uid = w.account;
    if (!w.attached || (await _loadState(uid!, w.remote)).merged) return true;
    if ((await host.workspaces!.listsOf(w)).values.any((v) => v != null && v != '[]')) return true;
    if (backend.userId != uid) return false;
    await _fetch([w]);
    return (await _loadState(uid, w.remote)).merged;
  }

  /// The same sign-in under a new id: the account was deleted on another
  /// computer and made again. The old one can never sign in here any more, so
  /// its workspaces become this computer's own instead of staying hidden.
  Future<void> _releaseDeleted(String uid) async {
    final name = accountName;
    if (name == null) return;
    final prefs = await SharedPreferences.getInstance();
    final key = '${prefsPrefix}who.${sha256.convert(utf8.encode('$provider:$name'))}';
    final before = prefs.getString(key);
    if (before != null && before.split('~').first != uid.split('~').first) {
      await host.workspaces?.accountDeleted(before);
    }
    if (before != uid) await prefs.setString(key, uid);
  }

  /// Keeps the items other devices deleted: they are sent again instead.
  Future<void> keepDeleted() async {
    final uid = backend.userId;
    final remote = uid == null ? null : _remote(uid);
    if (uid == null || remote == null) return;
    final state = await _loadState(uid, remote);
    for (final k in _pendingDeleteKeys) {
      state.prints.remove(k);
    }
    await _saveState(uid, remote, state);
    _pendingDeleteKeys = [];
    pendingDeletes = 0;
    await sync();
  }

  Future<void> _round({required bool allowDeletes}) async {
    if (host.loadFailed()) return _set(SyncStatus.storageError);
    final uid = backend.userId!;
    if (status != SyncStatus.confirmDeletes || allowDeletes) _set(SyncStatus.syncing);

    final store = host.workspaces;
    if (_opened != uid) {
      _applying = true;
      try {
        await _releaseDeleted(uid);
        if (await store?.signedIn(uid) ?? false) listSwitched = true;
      } finally {
        _applying = false;
      }
      _opened = uid;
    }

    final account = await backend.account();
    e2e = account?.e2e ?? false;
    final key = await loadKey();
    if (e2e && (key == null || account?.keyCheck == null || !key.matches(account!.keyCheck!, uid))) {
      return _set(SyncStatus.needsKey);
    }

    if (store != null) await _syncWorkspaces(store, uid, key);
    await _reseal(uid, key);
    // Signed out, or in to another account, while this was loading.
    if (backend.userId != uid) return;
    final open = store?.current;
    final remoteId = _remote(uid);
    if (remoteId == null) {
      // This workspace stays on this computer.
      lastSync = DateTime.now();
      return _set(SyncStatus.upToDate);
    }

    final state = await _loadState(uid, remoteId);
    final first = !state.merged;
    if (first) await host.backUp();

    final rows = await backend.pull(
      first ? null : state.since?.subtract(const Duration(seconds: 30)),
      workspace: remoteId,
    );
    final needSecrets = rows.any((r) => !r.deleted && !r.encrypted);
    final secrets = needSecrets ? await backend.secrets(workspace: remoteId) : const <String, Secrets>{};
    final remote = <SyncItem>[];
    for (final r in rows) {
      final item = _open(r, WorkspaceStore.stateKey(uid, remoteId), key, secrets);
      if (item != null) remote.add(item);
    }
    if (backend.userId != uid) return;
    if (store?.current != open) {
      _again = true;
      return;
    }

    final local = host.read();
    final incoming = SyncMerge.incoming(local, remote, state.prints, firstMerge: first);
    if (incoming.removed > 0) {
      if (incoming.removed > massDeleteLimit && !allowDeletes) {
        final present = {for (final i in SyncCodec.encode(local)) i.key};
        _pendingDeleteKeys = [for (final r in remote) if (r.deleted && present.contains(r.key)) r.key];
        pendingDeletes = incoming.removed;
        return _set(SyncStatus.confirmDeletes);
      }
      await host.backUp();
    }
    pendingDeletes = 0;
    _pendingDeleteKeys = [];
    if (!mapEquals(_prints(local), _prints(incoming.data))) {
      _applying = true;
      try {
        if (store == null) {
          await host.apply(incoming.data);
        } else if (!await store.whileOpen(open!.id, () => host.apply(incoming.data))) {
          _again = true;
          return;
        }
      } finally {
        _applying = false;
      }
    }

    final prints = incoming.fingerprints;
    final out = SyncMerge.outgoing(incoming.data, prints);
    if (backend.userId != uid) return;
    if (!out.isEmpty) {
      await _send(out, uid, remoteId, key);
      for (final i in out.upserts) {
        prints[i.key] = SyncCodec.fingerprint(i);
      }
      for (final k in out.deletions) {
        prints.remove(k);
      }
    }
    if (state.purgeSecrets && e2e) {
      await backend.deleteSecrets({for (final k in prints.keys) k: const ['password', 'enablePassword']}, workspace: remoteId);
      state.purgeSecrets = false;
    }

    DateTime? newest = state.since;
    for (final r in rows) {
      final t = r.updatedAt;
      if (t != null && (newest == null || t.isAfter(newest))) newest = t;
    }
    state
      ..merged = true
      ..since = newest
      ..prints = prints;
    await _saveState(uid, remoteId, state);
    lastSync = DateTime.now();
    _set(SyncStatus.upToDate);
  }

  /// The account's id for the workspace in use; null if it does not sync.
  String? _remote(String uid) {
    final store = host.workspaces;
    if (store == null) return WorkspaceStore.main;
    return store.current.account == uid ? store.current.remote : null;
  }

  static const _workspaceKind = 'workspace';

  /// Which workspaces the account has, and their names. A name is sealed like
  /// everything else when end-to-end encryption is on.
  Future<void> _syncWorkspaces(WorkspaceStore store, String uid, SyncKey? key) async {
    String bound(String id) => '$uid:$_workspaceKind:$id';
    final remote = <String, RemoteWorkspace>{};
    final settings = <RemoteRow>[];
    var available = true;
    try {
      for (final r in store.removals.where((r) => r.account == uid).toList()) {
        await backend.removeWorkspace(r.remote, keep: r.keep);
        await store.removalDone(r);
      }
      for (final r in await backend.pull(null, workspace: SyncBackend.registry)) {
        if (r.kind == _settingKind && !r.deleted) settings.add(r);
        if (r.kind != _workspaceKind) continue;
        String? look;
        try {
          if (!r.deleted) {
            look = r.encrypted ? key!.open(r.payload, bound(r.id)) : r.payload;
            if ((jsonDecode(look) as List).cast<String>().length != 3) look = null;
          }
        } catch (e) {
          debugPrint('A workspace could not be read: ${e.runtimeType}');
          look = null;
        }
        remote[r.id] =
            RemoteWorkspace(look: look, deleted: r.deleted, keep: r.payload == 'keep', resend: r.encrypted != e2e);
      }
    } on WorkspacesUnavailable {
      available = false;
    }
    if (backend.userId != uid) return;
    _noWorkspaces = !available;
    _applying = true;
    try {
      await store.reconcile(uid, remote);
    } finally {
      _applying = false;
    }
    final looks = {
      for (final w in store.all)
        if (w.account == uid && w.look != w.synced) w.remote: w.look,
    };
    if (!available) return;
    if (looks.isNotEmpty) {
      await backend.push([
        for (final MapEntry(key: id, value: look) in looks.entries)
          RemoteRow(
            kind: _workspaceKind,
            id: id,
            payload: e2e && key != null ? key.seal(look, bound(id)) : look,
            encrypted: e2e && key != null,
          ),
      ], workspace: SyncBackend.registry);
      await store.sent(uid, looks);
    }
    await _syncSettings(store, uid, key, settings);
  }

  static const _settingKind = 'setting';

  /// The server takes 200000 characters a row, and sealing adds a third.
  static const _settingLimit = 140000;

  String _settingsKey(String uid) => '${prefsPrefix}settings.$uid';

  Iterable<String> _settingIds(String uid) {
    final open = _remote(uid);
    return [...syncedSettings.keys, if (open != null) favoritesOf(open)];
  }

  Map<String, List<String>> _settingsState(SharedPreferences prefs, String uid) {
    try {
      final j = jsonDecode(prefs.getString(_settingsKey(uid)) ?? '{}') as Map<String, dynamic>;
      return {for (final e in j.entries) e.key: (e.value as List).cast<String>()};
    } catch (_) {
      return {};
    }
  }

  /// The account's settings, kept beside the list of workspaces: versions
  /// before v1.11.0 skip them there.
  Future<void> _syncSettings(WorkspaceStore store, String uid, SyncKey? key, List<RemoteRow> rows) async {
    String bound(String id) => '$uid:$_settingKind:$id';
    final remote = <String, String>{};
    final unreadable = <String>{};
    for (final r in rows) {
      try {
        remote[r.id] = r.encrypted ? key!.open(r.payload, bound(r.id)) : r.payload;
      } catch (e) {
        debugPrint('A synced setting could not be read: ${e.runtimeType}');
        unreadable.add(r.id);
      }
    }
    final prefs = await SharedPreferences.getInstance();
    late SettingsMerge merge;
    _applying = true;
    try {
      // The starred connections are those of the open workspace.
      if (!await store.whileOpen(store.current.id, () async {
        final ids = _settingIds(uid).where((id) => !unreadable.contains(id));
        merge = await SettingsMerge.run(prefs, ids, remote, _settingsState(prefs, uid));
        if (merge.applied) await host.settingsApplied?.call();
      })) {
        _again = true;
        return;
      }
    } finally {
      _applying = false;
    }
    final send = {
      // Stored in the form the account no longer uses (plain or sealed).
      for (final r in rows)
        if (r.encrypted != e2e) r.id: ?remote[r.id],
      ...merge.send,
    };
    // shortcut: a setting over the server's limit stays on this computer,
    // until it is split over several rows.
    for (final id in [for (final e in send.entries) if (e.value.length > _settingLimit) e.key]) {
      send.remove(id);
      final theirs = remote[id];
      merge.state[id]?.first = theirs == null ? '' : SettingsMerge.print(theirs);
    }
    if (backend.userId != uid) return;
    if (send.isNotEmpty) {
      await backend.push([
        for (final MapEntry(key: id, :value) in send.entries)
          RemoteRow(
            kind: _settingKind,
            id: id,
            payload: e2e && key != null ? key.seal(value, bound(id)) : value,
            encrypted: e2e && key != null,
          ),
      ], workspace: SyncBackend.registry);
    }
    await prefs.setString(_settingsKey(uid), jsonEncode(merge.state));
  }

  /// Stores what is on the server in the form the account uses now, after
  /// end-to-end encryption was turned on or off. All of it is on the server,
  /// so this also reaches the workspaces that are not in use here.
  Future<void> _reseal(String uid, SyncKey? key) async {
    final prefs = await SharedPreferences.getInstance();
    final waiting = prefs.getStringList('$_kResealPrefix$uid') ?? const [];
    for (final workspace in [...waiting]) {
      final bound = WorkspaceStore.stateKey(uid, workspace);
      final rows = [
        for (final r in await backend.pull(null, workspace: workspace))
          if (!r.deleted && r.encrypted != e2e) r,
      ];
      final secrets = e2e && rows.isNotEmpty ? await backend.secrets(workspace: workspace) : const <String, Secrets>{};
      final items = [for (final r in rows) ?_open(r, bound, key, secrets)];
      if (items.isNotEmpty) await _send(Outgoing(items, const []), uid, workspace, key);
      // A row that could not be read keeps its password where it is.
      if (e2e && items.length == rows.length) {
        final left = await backend.secrets(workspace: workspace);
        if (left.isNotEmpty) {
          await backend.deleteSecrets({for (final e in left.entries) e.key: e.value.keys.toList()}, workspace: workspace);
        }
      }
      await prefs.setStringList('$_kResealPrefix$uid', waiting.sublist(waiting.indexOf(workspace) + 1));
    }
  }

  Future<void> _resealAll(String uid) async {
    final store = host.workspaces;
    await (await SharedPreferences.getInstance()).setStringList('$_kResealPrefix$uid', [
      if (store == null) WorkspaceStore.main,
      for (final w in store?.all ?? const <Workspace>[]) if (w.account == uid) w.remote,
    ]);
  }

  Map<String, String> _prints(SyncData d) => {for (final i in SyncCodec.encode(d)) i.key: SyncCodec.fingerprint(i)};

  SyncItem? _open(RemoteRow r, String bound, SyncKey? key, Map<String, Secrets> secrets) {
    final kind = SyncKind.fromCode(r.kind);
    if (kind == null) return null;
    if (r.deleted) return SyncItem(kind: kind, id: r.id, payload: const {}, deleted: true, updatedAt: r.updatedAt);
    try {
      if (r.encrypted) {
        if (key == null) return null;
        final body = jsonDecode(key.open(r.payload, '$bound:${r.key}')) as Map<String, dynamic>;
        return SyncItem(
          kind: kind,
          id: r.id,
          payload: Map<String, dynamic>.from(body['p'] as Map),
          secrets: Map<String, String>.from(body['s'] as Map? ?? const {}),
          updatedAt: r.updatedAt,
        );
      }
      return SyncItem(
        kind: kind,
        id: r.id,
        payload: jsonDecode(r.payload) as Map<String, dynamic>,
        secrets: Map<String, String>.from(secrets[r.key] ?? const {}),
        updatedAt: r.updatedAt,
      );
    } catch (e) {
      // An item this device cannot read is left alone, never applied half.
      debugPrint('A synced item could not be read: ${e.runtimeType}');
      return null;
    }
  }

  Future<void> _send(Outgoing out, String uid, String workspace, SyncKey? key) async {
    final bound = WorkspaceStore.stateKey(uid, workspace);
    final rows = <RemoteRow>[];
    final plainSecrets = <String, Secrets>{};
    final cleared = <String, List<String>>{};
    for (final i in out.upserts) {
      if (e2e && key != null) {
        final body = jsonEncode({'p': i.payload, 's': i.secrets});
        rows.add(RemoteRow(kind: i.kind.code, id: i.id, payload: key.seal(body, '$bound:${i.key}'), encrypted: true));
      } else {
        rows.add(RemoteRow(kind: i.kind.code, id: i.id, payload: jsonEncode(i.payload)));
        if (i.secrets.isNotEmpty) plainSecrets[i.key] = i.secrets;
        if (i.kind == SyncKind.profile && i.payload['enablePasswordCleared'] == true) {
          cleared[i.key] = const ['enablePassword'];
        }
      }
    }
    for (final k in out.deletions) {
      final sep = k.indexOf(':');
      rows.add(RemoteRow(kind: k.substring(0, sep), id: k.substring(sep + 1), payload: '', deleted: true));
    }
    // Passwords first: an item never arrives on another device before them.
    if (plainSecrets.isNotEmpty) await backend.putSecrets(plainSecrets, workspace: workspace);
    if (cleared.isNotEmpty) await backend.deleteSecrets(cleared, workspace: workspace);
    await backend.push(rows, workspace: workspace);
    if (out.deletions.isNotEmpty) {
      await backend.deleteSecrets({for (final k in out.deletions) k: const ['password', 'enablePassword']}, workspace: workspace);
    }
  }

  /// Deletes the account and its synced data from the server, after the user
  /// signs in again with the same account. Everything on this computer stays.
  /// Its workspaces stay too, as ones kept only on this computer.
  /// False if they did not sign in again, or signed in as someone else; throws
  /// if the server could not be reached, with nothing deleted.
  Future<bool> deleteAccount() async {
    final uid = backend.userId;
    if (uid == null) return false;
    try {
      await backend.signIn(provider: backend.provider ?? 'google', again: true);
    } catch (_) {
      return false;
    }
    if (backend.userId != uid) {
      // Another account was picked: nothing is deleted, and this computer
      // does not start syncing into that account unasked.
      await signOut();
      return false;
    }
    if (host.workspaces case final store?) {
      // First the list of workspaces, with any made on another computer.
      await _settle();
      if (!await _fetch([for (final w in store.all) if (w.account == uid) w])) {
        throw StateError('The workspaces could not be brought to this computer');
      }
    }
    _deleting = true;
    try {
      _timer?.cancel();
      while (_running) {
        await _rounds?.future;
      }
      await backend.deleteAccount();
      final prefs = await SharedPreferences.getInstance();
      for (final k in prefs.getKeys().toList()) {
        if (k == '$_kStatePrefix$uid' || k.startsWith('$_kStatePrefix$uid/')) await prefs.remove(k);
      }
      await prefs.remove('$_kKeyPrefix$uid');
      await prefs.remove('$_kResealPrefix$uid');
      await prefs.remove(_settingsKey(uid));
      await host.workspaces?.accountDeleted(uid);
      await signOut();
    } finally {
      _deleting = false;
    }
    return true;
  }

  // ---- End-to-end encryption ----

  Future<SyncKey?> loadKey() async {
    final uid = backend.userId;
    if (uid == null) return null;
    final prefs = await SharedPreferences.getInstance();
    final stored = prefs.getString('$_kKeyPrefix$uid');
    if (stored == null) return null;
    try {
      return SyncKey.parse(await PasswordVault.platformVault().decrypt(stored, 'sync-key:$uid'));
    } catch (_) {
      return null;
    }
  }

  Future<void> _storeKey(SyncKey? key) async {
    final uid = backend.userId!;
    final prefs = await SharedPreferences.getInstance();
    if (key == null) {
      await prefs.remove('$_kKeyPrefix$uid');
    } else {
      await prefs.setString('$_kKeyPrefix$uid', await PasswordVault.platformVault().encrypt(key.display, 'sync-key:$uid'));
    }
  }

  /// Turns end-to-end encryption on and returns the new key to show. Every
  /// item is sent again sealed, and the server's copies of the passwords are
  /// removed once that is done.
  Future<SyncKey> enableE2e() async {
    final uid = backend.userId!;
    final prefs = await SharedPreferences.getInstance();
    // Rows still sealed with the old key, from turning it off, need that key.
    final old = (prefs.getStringList('$_kResealPrefix$uid') ?? const []).isEmpty ? null : await loadKey();
    final key = old ?? SyncKey.generate();
    await _storeKey(key);
    await backend.saveAccount(SyncAccount(e2e: true, keyCheck: key.checkFor(uid)));
    await _resealAll(uid);
    await sync();
    return key;
  }

  /// Turns end-to-end encryption off: items are sent again unsealed, and
  /// passwords are kept encrypted on the server.
  Future<void> disableE2e() async {
    final uid = backend.userId!;
    await backend.saveAccount(const SyncAccount(e2e: false));
    await _resealAll(uid);
    await sync();
  }

  /// The key pasted on a new device. False if it is not this account's.
  Future<bool> enterKey(String text) async {
    final uid = backend.userId;
    final key = SyncKey.parse(text);
    if (uid == null || key == null) return false;
    final account = await backend.account();
    if (account?.keyCheck == null || !key.matches(account!.keyCheck!, uid)) return false;
    await _storeKey(key);
    await sync();
    return true;
  }

  // ---- What has been synced, per workspace ----

  Future<_SyncState> _loadState(String uid, String remote) async {
    final prefs = await SharedPreferences.getInstance();
    try {
      final j = jsonDecode(prefs.getString('$_kStatePrefix${WorkspaceStore.stateKey(uid, remote)}') ?? '{}') as Map<String, dynamic>;
      return _SyncState(
        merged: j['merged'] as bool? ?? false,
        since: DateTime.tryParse(j['since'] as String? ?? ''),
        prints: Map<String, String>.from(j['prints'] as Map? ?? const {}),
        purgeSecrets: j['purgeSecrets'] as bool? ?? false,
      );
    } catch (_) {
      // Unreadable: start as a first merge, which removes nothing.
      return _SyncState();
    }
  }

  Future<void> _saveState(String uid, String remote, _SyncState s) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      '$_kStatePrefix${WorkspaceStore.stateKey(uid, remote)}',
      jsonEncode({
        'merged': s.merged,
        'since': s.since?.toUtc().toIso8601String(),
        'prints': s.prints,
        'purgeSecrets': s.purgeSecrets,
      }),
    );
  }

  @override
  void dispose() {
    _timer?.cancel();
    _settingsTimer?.cancel();
    _changes?.cancel();
    super.dispose();
  }
}

class _SyncState {
  _SyncState({this.merged = false, this.since, Map<String, String>? prints, this.purgeSecrets = false})
      : prints = prints ?? {};
  bool merged;
  DateTime? since;
  Map<String, String> prints;
  bool purgeSecrets;
}
