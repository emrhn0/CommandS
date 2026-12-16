import 'dart:async';
import 'dart:convert';

import 'package:commands/models/models.dart';
import 'package:commands/providers/app_state.dart';
import 'package:commands/services/password_vault.dart';
import 'package:commands/services/sync/supabase_backend.dart';
import 'package:commands/services/sync/sync_merge.dart';
import 'package:commands/services/sync/sync_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase/supabase.dart' show User;

// Example data only: documentation addresses and placeholder names.

/// The server: one account's rows, passwords and settings, in memory.
class FakeServer {
  /// The first workspace's, and the others' by workspace.
  final rows = <String, RemoteRow>{};
  final secrets = <String, Secrets>{};
  final workspaceRows = <String, Map<String, RemoteRow>>{};
  final workspaceSecrets = <String, Map<String, Secrets>>{};

  /// False for a server from before there were workspaces.
  bool hasWorkspaces = true;

  Map<String, RemoteRow> rowsOf(String w) => w == 'main' ? rows : workspaceRows[w] ??= {};
  Map<String, Secrets> secretsOf(String w) => w == 'main' ? secrets : workspaceSecrets[w] ??= {};

  /// The names of the workspaces it has, when they are not sealed.
  Set<String> get names => {
        for (final r in rowsOf('_').values)
          if (!r.deleted && !r.encrypted) (jsonDecode(r.payload) as List).first as String,
      };
  SyncAccount? account;
  var _clock = DateTime.utc(2026, 1, 1);
  final changes = StreamController<void>.broadcast();
  int pulls = 0;

  /// Reading this workspace fails, as with a lost connection.
  String? failing;
}

class FakeBackend implements SyncBackend {
  FakeBackend(this.server, {this.signedInAs});
  final FakeServer server;
  String? signedInAs;

  @override
  String? get userId => signedInAs;
  @override
  String? get accountName => signedInAs == null ? null : 'user@example.com';
  @override
  Future<void> restore() async {}
  @override
  Future<void> signIn({String provider = 'google', bool again = false}) async {
    signedInAs = reauthAs ?? 'user-1';
    signedInWith = provider;
  }
  String signedInWith = 'google';
  @override
  String? get provider => signedInAs == null ? null : signedInWith;
  String? reauthAs;
  bool deleted = false;
  @override
  Future<void> deleteAccount() async {
    deleted = true;
    server.rows.clear();
    server.secrets.clear();
    server.workspaceRows.clear();
    server.workspaceSecrets.clear();
    server.account = null;
  }
  @override
  Future<void> signOut() async => signedInAs = null;
  @override
  Future<SyncAccount?> account() async => server.account;
  @override
  Future<void> saveAccount(SyncAccount account) async => server.account = account;

  void _need(String workspace) {
    if (workspace != 'main' && !server.hasWorkspaces) throw WorkspacesUnavailable();
  }

  @override
  Future<void> removeWorkspace(String workspace, {required bool keep}) async {
    _need(workspace == 'main' ? '_' : workspace);
    server.rowsOf(workspace).clear();
    server.secretsOf(workspace).clear();
    await push([
      RemoteRow(kind: 'workspace', id: workspace, payload: keep ? 'keep' : '', deleted: true),
    ], workspace: '_');
  }

  @override
  Future<List<RemoteRow>> pull(DateTime? since, {String workspace = 'main'}) async {
    _need(workspace);
    if (workspace == server.failing) throw StateError('offline');
    server.pulls++;
    final out = server.rowsOf(workspace).values.where((r) => since == null || r.updatedAt!.isAfter(since)).toList()
      ..sort((a, b) => a.updatedAt!.compareTo(b.updatedAt!));
    return out;
  }

  @override
  Future<void> push(List<RemoteRow> rows, {String workspace = 'main'}) async {
    _need(workspace);
    server._clock = server._clock.add(const Duration(minutes: 1));
    for (final r in rows) {
      server.rowsOf(workspace)[r.key] = RemoteRow(
        kind: r.kind,
        id: r.id,
        payload: r.payload,
        encrypted: r.encrypted,
        deleted: r.deleted,
        updatedAt: server._clock,
      );
    }
  }

  @override
  Future<Map<String, Secrets>> secrets({String workspace = 'main'}) async =>
      {for (final e in server.secretsOf(workspace).entries) e.key: {...e.value}};

  @override
  Future<void> putSecrets(Map<String, Secrets> secrets, {String workspace = 'main'}) async {
    for (final e in secrets.entries) {
      for (final f in e.value.entries) {
        if (f.value.isNotEmpty) (server.secretsOf(workspace)[e.key] ??= {})[f.key] = f.value;
      }
    }
  }

  @override
  Future<void> deleteSecrets(Map<String, List<String>> fields, {String workspace = 'main'}) async {
    for (final e in fields.entries) {
      for (final f in e.value) {
        server.secretsOf(workspace)[e.key]?.remove(f);
      }
    }
  }

  @override
  Stream<void> get changes => server.changes.stream;
}

/// Google and GitHub as two accounts, each with its own data on the server.
class TwoAccounts extends FakeBackend {
  TwoAccounts(this.google, this.github, {super.signedInAs}) : super(google);
  final FakeServer google, github;

  @override
  FakeServer get server => signedInAs == 'github-1' ? github : google;

  /// Holds the next pull until it completes.
  Completer<void>? hold;

  @override
  Future<List<RemoteRow>> pull(DateTime? since, {String workspace = 'main'}) async {
    final rows = await super.pull(since, workspace: workspace);
    if (workspace != 'main') return rows;
    final wait = hold;
    hold = null;
    await wait?.future;
    return rows;
  }

  @override
  Future<void> signIn({String provider = 'google', bool again = false}) async {
    signedInAs = '$provider-1';
    signedInWith = provider;
  }
}

/// One computer: its saved lists, its backups and its sync.
class Device {
  Device(FakeServer server, {SyncData? data, bool signedIn = true}) {
    final name = 'device${++_count}.';
    this.data = data ?? SyncData(folders: [], connections: [], profiles: [], layouts: []);
    backend = FakeBackend(server, signedInAs: signedIn ? 'user-1' : null);
    sync = SyncService(
      backend: backend,
      debounce: Duration.zero,
      prefsPrefix: name,
      host: SyncHost(
        read: () => this.data,
        apply: (d) async => this.data = d,
        loadFailed: () => loadFailed,
        backUp: () async => backups++,
      ),
    );
  }

  static var _count = 0;
  late SyncData data;
  late final FakeBackend backend;
  late final SyncService sync;
  int backups = 0;
  bool loadFailed = false;

  Set<String> get connectionIds => {for (final c in data.connections) c.id};
}

SavedConnection _conn(String id, {String host = '192.0.2.10', String password = '', String? folderId}) => SavedConnection(
      id: id,
      name: 'DEVICE-$id',
      host: host,
      username: 'admin',
      password: password,
      rememberPassword: password.isNotEmpty,
      folderId: folderId,
    );

SyncData _data({List<ConnectionFolder> folders = const [], List<SavedConnection> connections = const []}) =>
    SyncData(folders: [...folders], connections: [...connections], profiles: [], layouts: []);

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    PasswordVault.storeOverride = MemoryKeyStore();
  });
  tearDown(() => PasswordVault.storeOverride = null);

  test('first sign-in backs up, keeps everything here and sends it all', () async {
    final server = FakeServer();
    final a = Device(server,
        data: _data(
          folders: [ConnectionFolder(id: 'f1', name: 'CUSTOMER-A')],
          connections: [_conn('c1', folderId: 'f1', password: 'example-pass'), _conn('c2', host: '198.51.100.20')],
        ));
    await a.sync.sync();
    expect(a.sync.status, SyncStatus.upToDate);
    expect(a.backups, 1);
    expect(a.connectionIds, {'c1', 'c2'});
    expect(a.data.connections.first.password, 'example-pass');
    expect(server.rows.keys.toSet(), {'folder:f1', 'connection:c1', 'connection:c2'});
    // The password went to the password store, never into the item.
    expect(server.rows['connection:c1']!.payload, isNot(contains('example-pass')));
    expect(server.secrets['connection:c1'], {'password': 'example-pass'});
  });

  test('profile enable passwords sync separately and can be removed without losing login', () async {
    final server = FakeServer();
    final a = Device(server);
    a.data.profiles.add(CredentialProfile(
      id: 'p1', name: 'Lab', password: 'example-login', enablePassword: 'example-enable',
    ));
    await a.sync.sync();
    expect(server.rows['profile:p1']!.payload, isNot(contains('example-')));
    expect(server.secrets['profile:p1'], {'password': 'example-login', 'enablePassword': 'example-enable'});
    final b = Device(server);
    await b.sync.sync();
    expect(b.data.profiles.single.enablePassword, 'example-enable');
    a.data.profiles.single
      ..enablePassword = ''
      ..enablePasswordCleared = true;
    await a.sync.sync();
    await b.sync.sync();
    expect(server.secrets['profile:p1'], {'password': 'example-login'});
    expect(b.data.profiles.single.enablePassword, isEmpty);
    expect(b.data.profiles.single.password, 'example-login');
  });

  test('a second computer keeps its own items, gains the others, with passwords', () async {
    final server = FakeServer();
    final a = Device(server, data: _data(connections: [_conn('c1', password: 'example-pass-a')]));
    await a.sync.sync();
    final b = Device(server, data: _data(connections: [_conn('c9', host: '198.51.100.9', password: 'example-pass-b')]));
    await b.sync.sync();
    expect(b.backups, 1);
    expect(b.connectionIds, {'c1', 'c9'});
    expect(b.data.connections.firstWhere((c) => c.id == 'c1').password, 'example-pass-a');
    await a.sync.sync();
    expect(a.connectionIds, {'c1', 'c9'});
    expect(a.data.connections.firstWhere((c) => c.id == 'c9').password, 'example-pass-b');
  });

  test('an edit and a delete reach the other computer; the delete after a backup', () async {
    final server = FakeServer();
    final a = Device(server, data: _data(connections: [_conn('c1'), _conn('c2', host: '192.0.2.11')]));
    await a.sync.sync();
    final b = Device(server);
    await b.sync.sync();
    expect(b.connectionIds, {'c1', 'c2'});

    a.data = _data(connections: [_conn('c1', host: '192.0.2.99')]);
    await a.sync.sync();
    final backupsBefore = b.backups;
    await b.sync.sync();
    expect(b.connectionIds, {'c1'});
    expect(b.data.connections.single.host, '192.0.2.99');
    expect(b.backups, backupsBefore + 1);
  });

  test('many deletions at once wait for the user, and can be kept', () async {
    final server = FakeServer();
    final many = [for (var i = 0; i < 10; i++) _conn('c$i', host: '192.0.2.${i + 1}')];
    final a = Device(server, data: _data(connections: many));
    await a.sync.sync();
    final b = Device(server);
    await b.sync.sync();
    expect(b.connectionIds.length, 10);

    a.data = _data();
    await a.sync.sync();
    await b.sync.sync();
    expect(b.sync.status, SyncStatus.confirmDeletes);
    expect(b.sync.pendingDeletes, 10);
    expect(b.connectionIds.length, 10, reason: 'nothing removed before the user says so');

    await b.sync.keepDeleted();
    expect(b.connectionIds.length, 10);
    expect(server.rows.values.where((r) => r.deleted), isEmpty, reason: 'kept items are sent again');
    await a.sync.sync();
    expect(a.connectionIds.length, 10);
  });

  test('confirmed deletions are applied after a backup', () async {
    final server = FakeServer();
    final a = Device(server, data: _data(connections: [for (var i = 0; i < 8; i++) _conn('c$i')]));
    await a.sync.sync();
    final b = Device(server);
    await b.sync.sync();
    a.data = _data();
    await a.sync.sync();
    await b.sync.sync();
    final backups = b.backups;
    await b.sync.sync(allowDeletes: true);
    expect(b.connectionIds, isEmpty);
    expect(b.backups, backups + 1);
  });

  test('a store that could not be read is never synced', () async {
    final server = FakeServer();
    final a = Device(server, data: _data(connections: [_conn('c1')]))..loadFailed = true;
    await a.sync.sync();
    expect(a.sync.status, SyncStatus.storageError);
    expect(server.pulls, 0);
    expect(server.rows, isEmpty);
  });

  test('end-to-end encryption: the server sees nothing, a new computer needs the key', () async {
    final server = FakeServer();
    final a = Device(server, data: _data(connections: [_conn('c1', host: '192.0.2.44', password: 'example-secret-pass')]));
    await a.sync.sync();
    final key = await a.sync.enableE2e();
    expect(a.sync.e2e, isTrue);
    final row = server.rows['connection:c1']!;
    expect(row.encrypted, isTrue);
    expect(row.payload, isNot(contains('192.0.2.44')));
    expect(server.secrets['connection:c1'] ?? {}, isEmpty, reason: 'server copies of passwords are removed');

    final b = Device(server, data: _data(connections: [_conn('c7', host: '198.51.100.7')]));
    await b.sync.sync();
    expect(b.sync.status, SyncStatus.needsKey);
    expect(b.connectionIds, {'c7'});
    expect(await b.sync.enterKey('0000-0000-0000-0000-0000-0000-0000-0000-0000-0000-0000-0000-0000'), isFalse);
    expect(await b.sync.enterKey(key.display.toLowerCase()), isTrue);
    expect(b.connectionIds, {'c1', 'c7'});
    expect(b.data.connections.firstWhere((c) => c.id == 'c1').password, 'example-secret-pass');
  });

  test('turning end-to-end encryption off sends passwords to the server store again', () async {
    final server = FakeServer();
    final a = Device(server, data: _data(connections: [_conn('c1', password: 'example-p1')]));
    await a.sync.sync();
    await a.sync.enableE2e();
    await a.sync.disableE2e();
    expect(server.rows['connection:c1']!.encrypted, isFalse);
    expect(server.secrets['connection:c1'], {'password': 'example-p1'});
  });

  test('signing out keeps everything on this computer', () async {
    final server = FakeServer();
    final a = Device(server, data: _data(connections: [_conn('c1', password: 'example-p1')]));
    await a.sync.sync();
    await a.sync.signOut();
    expect(a.sync.status, SyncStatus.signedOut);
    expect(a.connectionIds, {'c1'});
    expect(a.data.connections.single.password, 'example-p1');
  });

  test('deleting the account asks for the same account again, and keeps this computer\'s data', () async {
    final server = FakeServer();
    final a = Device(server, data: _data(connections: [_conn('c1', password: 'example-p1')]));
    await a.sync.sync();

    a.backend.reauthAs = 'someone-else';
    expect(await a.sync.deleteAccount(), isFalse);
    expect(a.backend.deleted, isFalse);
    expect(server.rows, isNotEmpty);
    expect(a.sync.signedIn, isFalse, reason: 'never left signed in to the other account');

    a.backend
      ..signedInAs = 'user-1'
      ..reauthAs = 'user-1';
    expect(await a.sync.deleteAccount(), isTrue);
    expect(a.backend.deleted, isTrue);
    expect(server.rows, isEmpty);
    expect(a.sync.status, SyncStatus.signedOut);
    expect(a.connectionIds, {'c1'});
    expect(a.data.connections.single.password, 'example-p1');
  });

  test('deleting the account signs in again the way the user signed in', () async {
    final a = Device(FakeServer(), signedIn: false);
    await a.sync.signIn(provider: 'github');
    expect(a.backend.signedInWith, 'github');
    expect(await a.sync.deleteAccount(), isTrue);
    expect(a.backend.signedInWith, 'github');
  });

  test('an existing install keeps its saved connections and passwords when it signs in', () async {
    // Saved by an older version: a plain-text password, no sync state.
    SharedPreferences.setMockInitialValues({
      'commands.folders': jsonEncode([ConnectionFolder(id: 'f1', name: 'CUSTOMER-A').toJson()]),
      'commands.connections': jsonEncode([
        {..._conn('c1', folderId: 'f1').toJson(), 'password': 'example-old-pass', 'rememberPassword': true},
      ]),
    });
    final server = FakeServer();
    final app = AppState(syncBackend: FakeBackend(server));
    await app.ready;
    expect(app.sync!.signedIn, isFalse);
    expect(server.rows, isEmpty, reason: 'nothing leaves the computer before sign-in');

    await app.sync!.signIn();
    expect(app.sync!.status, SyncStatus.upToDate);
    expect(app.connections.single.password, 'example-old-pass');
    expect(app.folders.single.name, 'CUSTOMER-A');
    expect(server.rows.keys.toSet(), {'folder:f1', 'connection:c1', 'order:folders', 'order:connections'});
    expect(server.secrets['connection:c1'], {'password': 'example-old-pass'});

    // A change made in the app is sent on its own.
    await app.deleteConnection('c1');
    await Future<void>.delayed(const Duration(seconds: 1));
    expect(server.rows['connection:c1']!.deleted, isTrue);
    // ...and the saved data on disk still reads back.
    final reloaded = AppState(syncBackend: FakeBackend(server));
    await reloaded.ready;
    expect(reloaded.folders.single.name, 'CUSTOMER-A');
  });

  test('the tree order follows the account: a moved folder moves on the other computer too', () async {
    final server = FakeServer();
    ConnectionFolder folder(String id) => ConnectionFolder(id: id, name: 'CUSTOMER-$id');
    SyncData withOrder(SyncData d, List<String> folders, List<String> connections, {int ranked = 0}) => SyncData(
          folders: d.folders,
          connections: d.connections,
          profiles: d.profiles,
          layouts: d.layouts,
          folderOrder: folders,
          connectionOrder: connections,
          folderRanked: ranked,
          connectionRanked: ranked,
        );

    // Arranged by hand on the first computer.
    final a = Device(server,
        data: withOrder(_data(folders: [folder('a'), folder('b')], connections: [_conn('1'), _conn('2')]), ['b', 'a'],
            ['2', '1'], ranked: 2));
    await a.sync.start();

    // The second has a folder and a connection of its own, in name order.
    final b = Device(server,
        data: withOrder(_data(folders: [folder('c')], connections: [_conn('3')]), ['c'], ['3']));
    await b.sync.start();
    expect(b.data.folderOrder, ['b', 'a', 'c']);
    expect(b.data.connectionOrder, ['2', '1', '3']);

    // The first computer takes the extras at the end, its own order kept.
    await a.sync.sync();
    expect(a.data.folderOrder, ['b', 'a', 'c']);

    // A folder dragged above another on one computer moves on the other.
    a.data = withOrder(a.data, ['a', 'b', 'c'], a.data.connectionOrder!, ranked: 3);
    await a.sync.sync();
    await b.sync.sync();
    expect(b.data.folderOrder, ['a', 'b', 'c']);
    expect(b.data.folders.length, 3);
  });

  test('two computers with the same order stop sending it: no endless back and forth', () async {
    final server = FakeServer();
    SyncData ordered(List<String> ids, int ranked) => SyncData(
        folders: [for (final id in ids) ConnectionFolder(id: id, name: 'CUSTOMER-$id')],
        connections: [],
        profiles: [],
        layouts: [],
        folderOrder: ids,
        connectionOrder: [],
        folderRanked: ranked,
        connectionRanked: 0);
    // Arranged by hand on one; the other follows names, so nothing is placed by hand there.
    final a = Device(server, data: ordered(['b', 'a'], 2));
    await a.sync.start();
    final b = Device(server, data: ordered([], 0));
    await b.sync.start();
    // The app keeps only what it shows; its hand-placed count stays its own.
    b.data = ordered(b.data.folderOrder!, 0);
    await a.sync.sync();
    await b.sync.sync();
    final settled = server.rows['order:folders']!.updatedAt;
    for (var i = 0; i < 3; i++) {
      await a.sync.sync();
      await b.sync.sync();
    }
    expect(server.rows['order:folders']!.updatedAt, settled);
    expect(b.data.folderOrder, ['b', 'a']);
  });

  test('dragging a folder in the app sends the new order, and an order from elsewhere is shown', () async {
    SharedPreferences.setMockInitialValues({
      'commands.folders': jsonEncode([
        ConnectionFolder(id: 'f1', name: 'CUSTOMER-A').toJson(),
        ConnectionFolder(id: 'f2', name: 'CUSTOMER-B').toJson(),
      ]),
    });
    final server = FakeServer();
    final app = AppState(syncBackend: FakeBackend(server));
    await app.ready;
    await app.sync!.signIn();
    List<Object?> sent() => (jsonDecode(server.rows['order:folders']!.payload) as Map)['ids'] as List;
    expect(sent(), ['f1', 'f2']);

    await app.placeFolders(['f2'], null, before: 'f1');
    await Future<void>.delayed(const Duration(seconds: 1));
    expect(sent(), ['f2', 'f1']);

    // Another computer puts them back.
    final other = FakeBackend(server);
    final row = server.rows['order:folders']!;
    await other.push([
      RemoteRow(kind: row.kind, id: row.id, payload: jsonEncode({'ids': ['f1', 'f2'], 'ranked': 2}), encrypted: false),
    ]);
    await app.sync!.sync();
    expect([for (final f in app.sortFolders([...app.folders])) f.id], ['f1', 'f2']);
  });

  test('a sync in the background keeps showing the last outcome', () async {
    final a = Device(FakeServer(), data: _data(connections: [_conn('1')]));
    await a.sync.start();
    expect(a.sync.shownStatus, SyncStatus.upToDate);
    final seen = <SyncStatus>[];
    a.sync.addListener(() => seen.add(a.sync.shownStatus));
    final round = a.sync.sync();
    expect(a.sync.status, SyncStatus.syncing);
    await round;
    expect(seen, everyElement(SyncStatus.upToDate));
  });

  group('Google and GitHub are separate accounts', () {
    late FakeServer google, github;
    Set<String> ids(AppState app) => {for (final c in app.connections) c.id};
    void expectNothingDeleted() {
      for (final s in [google, github]) {
        expect(s.rows.values.where((r) => r.deleted), isEmpty);
      }
    }

    setUp(() {
      google = FakeServer();
      github = FakeServer();
      SharedPreferences.setMockInitialValues({
        'commands.folders': jsonEncode([
          ConnectionFolder(id: 'f1', name: 'CUSTOMER-A').toJson(),
          ConnectionFolder(id: 'f2', name: 'CUSTOMER-B').toJson(),
        ]),
        'commands.connections': jsonEncode([
          {..._conn('c1', folderId: 'f1').toJson(), 'password': 'example-password', 'rememberPassword': true},
        ]),
        'commands.folderOrder': ['f2', 'f1'],
        'commands.favorites': ['c1'],
      });
    });

    test('each has its own list, and switching back and forth loses nothing', () async {
      final app = AppState(syncBackend: TwoAccounts(google, github));
      await app.ready;
      await app.sync!.signIn();
      expect(app.sync!.status, SyncStatus.upToDate);
      expect(ids(app), {'c1'}, reason: 'the first account takes what was on the computer');
      expect(app.sync!.listSwitched, isFalse);

      await app.sync!.signOut();
      expect(ids(app), {'c1'});
      await app.sync!.signIn(provider: 'github');
      expect(app.sync!.status, SyncStatus.upToDate);
      expect(app.sync!.listSwitched, isTrue);
      expect(app.connections, isEmpty);
      expect(app.folders, isEmpty);
      expect(app.favoriteConnectionIds, isEmpty);
      expect(github.rows.keys.where((k) => !k.startsWith('order:')), isEmpty);
      expect(github.secrets, isEmpty);

      app.connections.add(_conn('g1'));
      await app.sync!.sync();
      expect(github.rows.keys, contains('connection:g1'));
      expect(google.rows.keys, isNot(contains('connection:g1')));

      await app.sync!.signOut();
      await app.sync!.signIn();
      expect(ids(app), {'c1'});
      expect(app.connections.single.password, 'example-password');
      expect(app.folders.length, 2);
      expect(app.folderOrder, ['f2', 'f1']);
      expect(app.favoriteConnectionIds, ['c1']);

      await app.sync!.signOut();
      await app.sync!.signIn(provider: 'github');
      expect(ids(app), {'g1'});
      expectNothingDeleted();

      // Still so after a restart.
      final restarted = AppState(syncBackend: TwoAccounts(google, github, signedInAs: 'github-1'));
      await restarted.ready;
      expect(ids(restarted), {'g1'});
    });

    test('a computer that synced before the accounts were separate keeps its list with that account', () async {
      final before = AppState(syncBackend: TwoAccounts(google, github));
      await before.ready;
      await before.sync!.signIn();
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('commands.workspaces');

      final app = AppState(syncBackend: TwoAccounts(google, github));
      await app.ready;
      await app.sync!.signIn(provider: 'github');
      expect(app.connections, isEmpty);
      expect(github.rows.keys, isNot(contains('connection:c1')));
      await app.sync!.signOut();
      await app.sync!.signIn();
      expect(ids(app), {'c1'});
      expectNothingDeleted();
    });

    test('a switch cut short is finished at the next start', () async {
      final app = AppState(syncBackend: TwoAccounts(google, github));
      await app.ready;
      await app.sync!.signIn();
      await app.sync!.signOut();
      await app.sync!.signIn(provider: 'github');
      // As if the app had closed with the lists half replaced.
      final prefs = await SharedPreferences.getInstance();
      final registry = jsonDecode(prefs.getString('commands.workspaces')!) as Map<String, dynamic>;
      final here = registry['current'];
      registry['switchingTo'] = here;
      registry['current'] = ((registry['items'] as List).cast<Map>().firstWhere((w) => w['account'] == 'google-1'))['id'];
      await prefs.setString('commands.workspaces', jsonEncode(registry));
      await prefs.setString('commands.folders', jsonEncode([ConnectionFolder(id: 'f1', name: 'CUSTOMER-A').toJson()]));

      final next = AppState(syncBackend: TwoAccounts(google, github));
      await next.ready;
      expect(next.folders, isEmpty);
      await next.sync!.signIn();
      expect(next.folders.length, 2);
      expect(ids(next), {'c1'});
      expectNothingDeleted();
    });

    test('a list missing on this computer comes from the server, never as deletions', () async {
      final app = AppState(syncBackend: TwoAccounts(google, github));
      await app.ready;
      await app.sync!.signIn();
      await app.sync!.signOut();
      await app.sync!.signIn(provider: 'github');
      await app.sync!.signOut();
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(prefs.getKeys().singleWhere((k) => k.startsWith('commands.workspace.list.')));
      await app.sync!.signIn();
      expect(ids(app), {'c1'});
      expect(app.connections.single.password, 'example-password');
      expectNothingDeleted();
    });

    test('after an account is deleted, its list stays here as this computer\'s own', () async {
      final app = AppState(syncBackend: TwoAccounts(google, github));
      await app.ready;
      await app.sync!.signIn();
      await app.sync!.signOut();
      await app.sync!.signIn(provider: 'github');
      app.connections.add(_conn('g1'));
      await app.sync!.sync();
      await app.sync!.signOut();
      await app.sync!.signIn();
      expect(await app.sync!.deleteAccount(), isTrue);
      expect(ids(app), {'c1'}, reason: 'everything on this computer stays');
      expect(app.workspaces.current.account, isNull);
      expect(github.rows, isNotEmpty);

      await app.sync!.signIn(provider: 'github');
      expect(ids(app), {'c1'});
      expect(github.rows.keys, isNot(contains('connection:c1')));
      await app.switchWorkspace(app.workspaces.visible.firstWhere((w) => w.account == 'github-1').id);
      expect(ids(app), {'g1'});
      expectNothingDeleted();
    });

    test('a round still loading when the account changes does not touch the next account', () async {
      final backend = TwoAccounts(google, github);
      final app = AppState(syncBackend: backend);
      await app.ready;
      await app.sync!.signIn();
      final hold = backend.hold = Completer<void>();
      final round = app.sync!.sync();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await app.sync!.signOut();
      final signIn = app.sync!.signIn(provider: 'github');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      hold.complete();
      await Future.wait([round, signIn]);
      expect(app.sync!.status, SyncStatus.upToDate);
      expect(app.connections, isEmpty);
      expect(github.rows.keys, isNot(contains('connection:c1')));
      expectNothingDeleted();
    });

    test('a list that cannot be read is never put aside or replaced', () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('commands.connections', '{broken');
      final app = AppState(syncBackend: TwoAccounts(google, github));
      await app.ready;
      await app.sync!.signIn(provider: 'github');
      expect(app.sync!.status, SyncStatus.storageError);
      expect(prefs.getString('commands.connections'), '{broken');
      expect(app.workspaces.current.account, '');
      expect(github.rows, isEmpty);
    });

    test('the sign-in joined to a user later is the separate one', () {
      Map<String, dynamic> identity(String provider, String created) => {
            'id': provider, 'user_id': 'u', 'identity_id': provider, 'provider': provider,
            'identity_data': <String, dynamic>{}, 'created_at': created, 'last_sign_in_at': created,
          };
      final user = User.fromJson({
        'id': 'u', 'aud': 'authenticated', 'created_at': '2026-01-01T00:00:00Z',
        'app_metadata': {'provider': 'github'}, 'user_metadata': <String, dynamic>{},
        'identities': [identity('github', '2026-02-01T00:00:00Z'), identity('google', '2026-01-01T00:00:00Z')],
      })!;
      expect(SupabaseSyncBackend.homeProvider(user), 'google');
      expect(SupabaseSyncBackend.isLinked(user, 'google'), isFalse);
      expect(SupabaseSyncBackend.isLinked(user, 'github'), isTrue);
      expect(SupabaseSyncBackend.isLinked(user, null), isFalse, reason: 'a session from an older version');
    });

    test('a GitHub sign-in is shown by its user name, a Google one by its email', () {
      User user({Map<String, dynamic> github = const {}, Map<String, dynamic> metadata = const {}}) => User.fromJson({
            'id': 'u', 'aud': 'authenticated', 'created_at': '2026-01-01T00:00:00Z', 'email': 'user@example.com',
            'app_metadata': {'provider': 'google'}, 'user_metadata': metadata,
            'identities': [
              for (final (provider, data) in [('google', <String, dynamic>{}), ('github', github)])
                {
                  'id': provider, 'user_id': 'u', 'identity_id': provider, 'provider': provider,
                  'identity_data': data, 'created_at': '2026-01-01T00:00:00Z', 'last_sign_in_at': '2026-01-01T00:00:00Z',
                },
            ],
          })!;
      final named = user(github: {'user_name': 'example-user'});
      expect(SupabaseSyncBackend.nameOf(named, 'github'), 'example-user');
      expect(SupabaseSyncBackend.nameOf(named, 'google'), 'user@example.com');
      expect(SupabaseSyncBackend.nameOf(user(metadata: {'user_name': 'example-user'}), 'github'), 'example-user');
      expect(SupabaseSyncBackend.nameOf(user(), 'github'), 'user@example.com', reason: 'better than nothing');
    });
  });
}
