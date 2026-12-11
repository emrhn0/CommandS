import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../password_vault.dart';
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

/// The server, as sync needs it. The real one is Supabase
/// (supabase_backend.dart); tests use one in memory.
abstract class SyncBackend {
  String? get userId;
  String? get email;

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
  Future<List<RemoteRow>> pull(DateTime? since);
  Future<void> push(List<RemoteRow> rows);

  /// Passwords kept server-side while end-to-end encryption is off, by
  /// item key and field.
  Future<Map<String, Secrets>> secrets();
  Future<void> putSecrets(Map<String, Secrets> secrets);
  Future<void> deleteSecrets(Map<String, List<String>> fields);

  /// Fires when another device changed something.
  Stream<void> get changes;
}

/// What sync reads from and writes to: the app's saved lists.
class SyncHost {
  SyncHost({required this.read, required this.apply, required this.loadFailed, required this.backUp});

  final SyncData Function() read;
  final Future<void> Function(SyncData data) apply;

  /// The saved lists could not be read: sync must not touch anything.
  final bool Function() loadFailed;

  /// A local backup, taken before sync first merges or removes anything.
  final Future<void> Function() backUp;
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

  /// How many items another device's deletions would remove, while
  /// [status] is [SyncStatus.confirmDeletes].
  int pendingDeletes = 0;
  List<String> _pendingDeleteKeys = [];

  bool get signedIn => backend.userId != null;
  String? get email => backend.email;

  /// How this account signed in: `google` or `github`.
  String? get provider => backend.provider;

  /// Deletions of more than this many items at once wait for the user.
  static const massDeleteLimit = 5;

  String get _kStatePrefix => '${prefsPrefix}state.';
  String get _kKeyPrefix => '${prefsPrefix}key.';

  StreamSubscription<void>? _changes;
  Timer? _timer;
  bool _running = false;
  bool _again = false;
  bool _applying = false;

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
    await _changes?.cancel();
    _changes = null;
    try {
      await backend.signOut();
    } catch (_) {}
    e2e = false;
    _set(SyncStatus.signedOut);
  }

  /// Something was saved here, or another device changed something.
  void localChanged() {
    if (_applying || !signedIn) return;
    _timer?.cancel();
    _timer = Timer(debounce, () => unawaited(sync()));
  }

  /// One sync round now; another follows if anything changes meanwhile.
  Future<void> sync({bool allowDeletes = false}) async {
    if (!signedIn) return;
    if (_running) {
      _again = true;
      return;
    }
    _running = true;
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
    }
  }

  /// Keeps the items other devices deleted: they are sent again instead.
  Future<void> keepDeleted() async {
    final uid = backend.userId;
    if (uid == null) return;
    final state = await _loadState(uid);
    for (final k in _pendingDeleteKeys) {
      state.prints.remove(k);
    }
    await _saveState(uid, state);
    _pendingDeleteKeys = [];
    pendingDeletes = 0;
    await sync();
  }

  Future<void> _round({required bool allowDeletes}) async {
    if (host.loadFailed()) return _set(SyncStatus.storageError);
    final uid = backend.userId!;
    if (status != SyncStatus.confirmDeletes || allowDeletes) _set(SyncStatus.syncing);

    final account = await backend.account();
    e2e = account?.e2e ?? false;
    final key = await loadKey();
    if (e2e && (key == null || account?.keyCheck == null || !key.matches(account!.keyCheck!, uid))) {
      return _set(SyncStatus.needsKey);
    }

    final state = await _loadState(uid);
    final first = !state.merged;
    if (first) await host.backUp();

    final rows = await backend.pull(first ? null : state.since?.subtract(const Duration(seconds: 30)));
    final needSecrets = rows.any((r) => !r.deleted && !r.encrypted);
    final secrets = needSecrets ? await backend.secrets() : const <String, Secrets>{};
    final remote = <SyncItem>[];
    for (final r in rows) {
      final item = _open(r, uid, key, secrets);
      if (item != null) remote.add(item);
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
        await host.apply(incoming.data);
      } finally {
        _applying = false;
      }
    }

    final prints = incoming.fingerprints;
    final out = SyncMerge.outgoing(incoming.data, prints);
    if (!out.isEmpty) {
      await _send(out, uid, key);
      for (final i in out.upserts) {
        prints[i.key] = SyncCodec.fingerprint(i);
      }
      for (final k in out.deletions) {
        prints.remove(k);
      }
    }
    if (state.purgeSecrets && e2e) {
      await backend.deleteSecrets({for (final k in prints.keys) k: const ['password', 'enablePassword']});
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
    await _saveState(uid, state);
    lastSync = DateTime.now();
    _set(SyncStatus.upToDate);
  }

  Map<String, String> _prints(SyncData d) => {for (final i in SyncCodec.encode(d)) i.key: SyncCodec.fingerprint(i)};

  SyncItem? _open(RemoteRow r, String uid, SyncKey? key, Map<String, Secrets> secrets) {
    final kind = SyncKind.fromCode(r.kind);
    if (kind == null) return null;
    if (r.deleted) return SyncItem(kind: kind, id: r.id, payload: const {}, deleted: true, updatedAt: r.updatedAt);
    try {
      if (r.encrypted) {
        if (key == null) return null;
        final body = jsonDecode(key.open(r.payload, '$uid:${r.key}')) as Map<String, dynamic>;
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

  Future<void> _send(Outgoing out, String uid, SyncKey? key) async {
    final rows = <RemoteRow>[];
    final plainSecrets = <String, Secrets>{};
    for (final i in out.upserts) {
      if (e2e && key != null) {
        final body = jsonEncode({'p': i.payload, 's': i.secrets});
        rows.add(RemoteRow(kind: i.kind.code, id: i.id, payload: key.seal(body, '$uid:${i.key}'), encrypted: true));
      } else {
        rows.add(RemoteRow(kind: i.kind.code, id: i.id, payload: jsonEncode(i.payload)));
        if (i.secrets.isNotEmpty) plainSecrets[i.key] = i.secrets;
      }
    }
    for (final k in out.deletions) {
      final sep = k.indexOf(':');
      rows.add(RemoteRow(kind: k.substring(0, sep), id: k.substring(sep + 1), payload: '', deleted: true));
    }
    // Passwords first: an item never arrives on another device before them.
    if (plainSecrets.isNotEmpty) await backend.putSecrets(plainSecrets);
    await backend.push(rows);
    if (out.deletions.isNotEmpty) {
      await backend.deleteSecrets({for (final k in out.deletions) k: const ['password', 'enablePassword']});
    }
  }

  /// Deletes the account and its synced data from the server, after the user
  /// signs in again with the same account. Everything on this computer stays.
  /// False if they did not sign in again, or signed in as someone else.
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
    await backend.deleteAccount();
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('$_kStatePrefix$uid');
    await prefs.remove('$_kKeyPrefix$uid');
    await signOut();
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
    final key = SyncKey.generate();
    await _storeKey(key);
    await backend.saveAccount(SyncAccount(e2e: true, keyCheck: key.checkFor(uid)));
    final state = await _loadState(uid);
    state
      ..prints = {}
      ..purgeSecrets = true;
    await _saveState(uid, state);
    await sync();
    return key;
  }

  /// Turns end-to-end encryption off: items are sent again unsealed, and
  /// passwords are kept encrypted on the server.
  Future<void> disableE2e() async {
    final uid = backend.userId!;
    await backend.saveAccount(const SyncAccount(e2e: false));
    final state = await _loadState(uid);
    state
      ..prints = {}
      ..purgeSecrets = false;
    await _saveState(uid, state);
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

  // ---- What has been synced, per account ----

  Future<_SyncState> _loadState(String uid) async {
    final prefs = await SharedPreferences.getInstance();
    try {
      final j = jsonDecode(prefs.getString('$_kStatePrefix$uid') ?? '{}') as Map<String, dynamic>;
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

  Future<void> _saveState(String uid, _SyncState s) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      '$_kStatePrefix$uid',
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
