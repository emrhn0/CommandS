import 'dart:async';
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import 'backup_service.dart';

/// A list of its own: folders, connections, credential profiles, layouts and
/// their order. One is in use at a time.
class Workspace {
  Workspace({
    String? id,
    this.name = '',
    this.icon = 'server',
    this.color = 'blue',
    this.account,
    this.remote = '',
    this.synced = '',
  }) : id = id ?? const Uuid().v4();

  factory Workspace.fromJson(Map<String, dynamic> j) => Workspace(
        id: j['id'] as String,
        name: j['name'] as String? ?? '',
        icon: j['icon'] as String? ?? 'server',
        color: j['color'] as String? ?? 'blue',
        account: j['account'] as String?,
        remote: j['remote'] as String? ?? '',
        synced: j['synced'] as String? ?? '',
      );

  /// This computer's id for it.
  final String id;

  /// Empty until the user names it.
  String name;
  String icon;
  String color;

  /// The account it syncs with. Null: it stays on this computer. Empty: not
  /// yet with any, it joins the account that signs in.
  String? account;

  /// Its id in the account, [WorkspaceStore.main] for the first one.
  String remote;

  /// [look] as last sent or received.
  String synced;

  String get look => jsonEncode([name, icon, color]);

  bool get attached => account != null && account!.isNotEmpty;

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'icon': icon,
        'color': color,
        'account': account,
        'remote': remote,
        'synced': synced,
      };
}

/// A workspace taken out of its account here, not yet told to the server.
class WorkspaceRemoval {
  const WorkspaceRemoval(this.account, this.remote, {required this.keep});
  final String account;
  final String remote;

  /// The other computers keep their copy, as a workspace of their own.
  final bool keep;
}

/// A workspace as the account has it.
class RemoteWorkspace {
  const RemoteWorkspace({this.look, this.deleted = false, this.keep = false, this.resend = false});

  /// `[name, icon, color]`; null when it could not be read.
  final String? look;
  final bool deleted;
  final bool keep;

  /// Stored in the form the account no longer uses (plain or sealed).
  final bool resend;
}

/// The workspaces of this computer. The one in use is in the app's normal
/// store, where every version of the app has kept its lists; the others are
/// put aside, exactly as they were stored (passwords stay encrypted).
///
/// Nothing is replaced before it is put aside, and a switch cut short is
/// finished by [load] at the next start.
class WorkspaceStore {
  WorkspaceStore({required this.swap, required this.backUp});

  /// Runs a change of the stored lists: writes what is in memory first, and
  /// reads the new lists after.
  final Future<void> Function(Future<void> Function() change) swap;

  /// Backs up a workspace that is not in use, before it is removed.
  final Future<void> Function(Workspace workspace, Map<String, String?> lists) backUp;

  /// The first workspace of an account: its items are where versions before
  /// v1.11.0-beta.19 sync.
  static const main = 'main';

  static const _kRegistry = 'commands.workspaces';
  static const _kAside = 'commands.workspace.list.';
  static const _kState = 'commands.sync.state.';
  static const _ids = [
    'commands.folderOrder',
    'commands.connectionOrder',
    'commands.recentConnections',
    'commands.favorites',
    'commands.expandedSidebarFolders',
  ];

  List<Workspace> all = [];
  String _current = '';
  List<WorkspaceRemoval> removals = [];

  /// The account last signed in here; its workspaces stay after signing out.
  String? account;
  String? _switchingTo;

  Workspace get current => all.firstWhere((w) => w.id == _current);

  /// The ones shown: this computer's own and the account's. Another account's
  /// wait until it signs in again.
  List<Workspace> get visible => [for (final w in all) if (!w.attached || w.account == account) w];

  /// Which sync state goes with a workspace.
  static String stateKey(String account, String remote) => remote == main ? account : '$account/$remote';

  Future<void> _last = Future.value();

  /// One change at a time: a switch and what sync brings never mix.
  Future<T> _exclusive<T>(Future<T> Function() change) {
    final done = Completer<T>();
    _last = _last.then((_) async {
      try {
        done.complete(await change());
      } catch (e, s) {
        done.completeError(e, s);
      }
    });
    return done.future;
  }

  Future<void> load() => _exclusive(() async {
        final prefs = await SharedPreferences.getInstance();
        final raw = prefs.getString(_kRegistry);
        final aside = [for (final k in prefs.getKeys()) if (k.startsWith(_kAside)) k.substring(_kAside.length)];
        try {
          final j = jsonDecode(raw!) as Map<String, dynamic>;
          all = [for (final w in j['items'] as List) Workspace.fromJson(w as Map<String, dynamic>)];
          removals = [
            for (final r in (j['removals'] as List).cast<Map>())
              WorkspaceRemoval(r['account'] as String, r['remote'] as String, keep: r['keep'] as bool),
          ];
          _current = j['current'] as String;
          account = j['account'] as String?;
          _switchingTo = j['switchingTo'] as String?;
          current;
        } catch (_) {
          // The first start with workspaces: what is here is the first one. It
          // belongs to the account this computer synced with, if just one.
          final synced = [for (final k in prefs.getKeys()) if (k.startsWith(_kState)) k.substring(_kState.length)];
          final known = raw == null && aside.isEmpty && synced.length == 1;
          account = known ? synced.single : null;
          all = [Workspace(account: account ?? '', remote: known ? main : '')];
          _current = all.single.id;
          removals = [];
          _switchingTo = null;
        }
        // Lists put aside that nothing points to are shown, not lost.
        for (final id in aside) {
          if (!all.any((w) => w.id == id)) all.add(Workspace(id: id));
        }
        if (_switchingTo != null) {
          await _finish();
        } else {
          await _save();
        }
      });

  Future<void> _save() async {
    final prefs = await SharedPreferences.getInstance();
    await _write(prefs, _kRegistry, jsonEncode({
      'items': all,
      'current': _current,
      'account': account,
      'switchingTo': _switchingTo,
      'removals': [for (final r in removals) {'account': r.account, 'remote': r.remote, 'keep': r.keep}],
    }));
  }

  static Future<void> _write(SharedPreferences prefs, String key, String value) async {
    if (!await prefs.setString(key, value)) throw StateError('The workspaces could not be saved.');
  }

  // ---- Switching ----

  Future<void> switchTo(String id) => _exclusive(() => _open(id));

  Future<void> _open(String id) async {
    if (id == _current || !all.any((w) => w.id == id)) return;
    await swap(() async {
      final prefs = await SharedPreferences.getInstance();
      await _write(prefs, '$_kAside$_current', jsonEncode({
        for (final k in BackupService.keys) k: prefs.getString(k),
        for (final k in _ids) k: prefs.getStringList(k),
      }));
      _switchingTo = id;
      await _save();
      await _finish();
    });
  }

  Future<void> _finish() async {
    final prefs = await SharedPreferences.getInstance();
    final id = _switchingTo!;
    final aside = _read(prefs, id);
    // Without its lists here, a workspace starts from what the server has: an
    // empty list next to an old sync state would look like deletions.
    final target = all.firstWhere((w) => w.id == id);
    if (aside == null) await _forgetState(target);
    for (final k in BackupService.keys) {
      final value = aside?[k] as String?;
      value == null ? await prefs.remove(k) : await _write(prefs, k, value);
    }
    for (final k in _ids) {
      final value = aside?[k] as List?;
      value == null ? await prefs.remove(k) : await prefs.setStringList(k, value.cast<String>());
    }
    _current = id;
    _switchingTo = null;
    await _save();
    if (aside != null) await prefs.remove('$_kAside$id');
  }

  Map<String, dynamic>? _read(SharedPreferences prefs, String id) {
    final raw = prefs.getString('$_kAside$id');
    if (raw == null) return null;
    try {
      return jsonDecode(raw) as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }

  /// The stored lists of a workspace that is not in use.
  Future<Map<String, String?>> listsOf(Workspace w) async {
    final prefs = await SharedPreferences.getInstance();
    final aside = w.id == _current ? null : _read(prefs, w.id);
    return {
      for (final k in BackupService.keys) k: w.id == _current ? prefs.getString(k) : aside?[k] as String?,
    };
  }

  Future<bool> _isEmpty(Workspace w) async => (await listsOf(w)).values.every((v) => v == null || v == '[]');

  Future<void> _forgetState(Workspace w) async {
    if (w.attached) await (await SharedPreferences.getInstance()).remove('$_kState${stateKey(w.account!, w.remote)}');
  }

  /// Runs [change] if [id] is still in use, and keeps it in use meanwhile.
  Future<bool> whileOpen(String id, Future<void> Function() change) => _exclusive(() async {
        if (_current != id) return false;
        await change();
        return true;
      });

  // ---- Changes by the user ----

  /// A new, empty workspace; with [sync] it goes to the signed-in account.
  Future<Workspace> create({required String name, required String icon, required String color, required bool sync}) =>
      _exclusive(() async {
        final w = Workspace(name: name, icon: icon, color: color);
        if (sync) _attach(w, account!);
        all.add(w);
        await _save();
        return w;
      });

  Future<void> edit(String id, {required String name, required String icon, required String color}) =>
      _exclusive(() async {
        all.firstWhere((w) => w.id == id)
          ..name = name
          ..icon = icon
          ..color = color;
        await _save();
      });

  void _attach(Workspace w, String account) {
    w
      ..account = account
      // Never one that was used before: a removed workspace stays removed.
      ..remote = const Uuid().v4()
      ..synced = '';
  }

  /// Syncs a workspace with the signed-in account, or stops: then it is taken
  /// off the server, and every computer that has it keeps its own copy.
  Future<void> setSynced(String id, bool sync) => _exclusive(() async {
        final w = all.firstWhere((w) => w.id == id);
        if (sync) {
          if (!w.attached) _attach(w, account!);
        } else {
          await _detach(w, removal: true);
        }
        await _save();
      });

  Future<void> _detach(Workspace w, {bool removal = false}) async {
    await _forgetState(w);
    if (removal && w.attached) removals.add(WorkspaceRemoval(w.account!, w.remote, keep: true));
    w
      ..account = null
      ..remote = ''
      ..synced = '';
  }

  /// Deletes a workspace, on every computer if it is synced. Never the last.
  Future<bool> delete(String id) => _exclusive(() async {
        final w = all.where((w) => w.id == id).firstOrNull;
        if (w == null || visible.length < 2) return false;
        if (w.attached) removals.add(WorkspaceRemoval(w.account!, w.remote, keep: false));
        await _drop(w);
        return true;
      });

  Future<void> _drop(Workspace w) async {
    if (w.id == _current) {
      final others = visible.where((o) => o.id != w.id);
      await _open((others.where((o) => o.account == w.account).firstOrNull ?? others.first).id);
    }
    if (!await _isEmpty(w)) await backUp(w, await listsOf(w));
    await _forgetState(w);
    all.remove(w);
    await _save();
    await (await SharedPreferences.getInstance()).remove('$_kAside${w.id}');
  }

  // ---- What sync brings ----

  /// [id] signed in: another account's workspaces are put aside. True if the
  /// one in use was among them.
  Future<bool> signedIn(String id) => _exclusive(() async {
        account = id;
        if (visible.any((w) => w.id == _current)) {
          await _save();
          return false;
        }
        var next = visible.where((w) => w.account != null).firstOrNull;
        if (next == null) all.add(next = Workspace(account: ''));
        await _open(next.id);
        return true;
      });

  /// The account is gone from the server: its workspaces stay here, as this
  /// computer's own.
  Future<void> accountDeleted(String id) => _exclusive(() async {
        for (final w in all.where((w) => w.account == id)) {
          await _detach(w);
        }
        removals.removeWhere((r) => r.account == id);
        await _save();
      });

  Future<void> removalDone(WorkspaceRemoval r) => _exclusive(() async {
        removals.remove(r);
        await _save();
      });

  /// Brings the workspaces here in line with the account's.
  Future<void> reconcile(String id, Map<String, RemoteWorkspace> remote) => _exclusive(() async {
        Workspace? mine(String r) => all.where((w) => w.account == id && w.remote == r).firstOrNull;
        bool removedHere(String r) => removals.any((x) => x.account == id && x.remote == r);
        final doomed = <Workspace>[];
        final waiting = all.where((w) => w.account == '').toList();

        // The first workspace of an account is always there, unless removed:
        // older versions sync into it without saying so.
        final first = remote[main];
        if (mine(main) == null && !(first?.deleted ?? false) && !removedHere(main)) {
          final Workspace w;
          if (waiting.isEmpty) {
            all.add(w = Workspace());
          } else {
            w = waiting.removeAt(0);
          }
          w
            ..account = id
            ..remote = main;
          // What was synced before is forgotten: these lists join it, and an
          // item missing here is not a deletion.
          await _forgetState(w);
          if (first?.look != null) _take(w, first!);
        }

        for (final MapEntry(key: r, value: row) in remote.entries) {
          if (removedHere(r)) continue;
          final w = mine(r);
          if (row.deleted) {
            if (w == null) continue;
            row.keep ? await _detach(w) : doomed.add(w);
          } else if (row.look == null) {
            continue;
          } else if (w == null) {
            final added = Workspace(account: id, remote: r);
            _take(added, row);
            all.add(added);
          } else if (w.look == w.synced || w.look == row.look) {
            _take(w, row);
          }
        }

        // The account's first workspace was removed: one that waited for an
        // account joins as another, or goes if it was never used.
        for (final w in waiting) {
          if (await _isEmpty(w) && visible.any((o) => o != w && !doomed.contains(o))) {
            doomed.add(w);
          } else {
            _attach(w, id);
          }
        }
        if (visible.every(doomed.contains)) all.add(Workspace());
        await _save();
        for (final w in doomed) {
          if (w.id == _current) await _open(visible.firstWhere((o) => !doomed.contains(o)).id);
          await _drop(w);
        }
      });

  void _take(Workspace w, RemoteWorkspace row) {
    final look = (jsonDecode(row.look!) as List).cast<String>();
    w
      ..name = look[0]
      ..icon = look[1]
      ..color = look[2]
      ..synced = row.resend ? '' : w.look;
  }

  /// [looks] reached the server, by remote id.
  Future<void> sent(String id, Map<String, String> looks) => _exclusive(() async {
        for (final w in all) {
          if (w.account == id && looks.containsKey(w.remote)) w.synced = looks[w.remote]!;
        }
        await _save();
      });
}
