import 'dart:async';
import 'dart:convert';

import 'package:commands/models/models.dart';
import 'package:commands/providers/app_state.dart';
import 'package:commands/services/password_vault.dart';
import 'package:commands/services/sync/sync_merge.dart';
import 'package:commands/services/sync/sync_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

// Example data only: documentation addresses and placeholder names.

/// The server: one account's rows, passwords and settings, in memory.
class FakeServer {
  final rows = <String, RemoteRow>{};
  final secrets = <String, Secrets>{};
  SyncAccount? account;
  var _clock = DateTime.utc(2026, 1, 1);
  final changes = StreamController<void>.broadcast();
  int pulls = 0;
}

class FakeBackend implements SyncBackend {
  FakeBackend(this.server, {this.signedInAs});
  final FakeServer server;
  String? signedInAs;

  @override
  String? get userId => signedInAs;
  @override
  String? get email => signedInAs == null ? null : 'user@example.com';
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
    server.account = null;
  }
  @override
  Future<void> signOut() async => signedInAs = null;
  @override
  Future<SyncAccount?> account() async => server.account;
  @override
  Future<void> saveAccount(SyncAccount account) async => server.account = account;

  @override
  Future<List<RemoteRow>> pull(DateTime? since) async {
    server.pulls++;
    final out = server.rows.values.where((r) => since == null || r.updatedAt!.isAfter(since)).toList()
      ..sort((a, b) => a.updatedAt!.compareTo(b.updatedAt!));
    return out;
  }

  @override
  Future<void> push(List<RemoteRow> rows) async {
    server._clock = server._clock.add(const Duration(minutes: 1));
    for (final r in rows) {
      server.rows[r.key] = RemoteRow(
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
  Future<Map<String, Secrets>> secrets() async => {for (final e in server.secrets.entries) e.key: {...e.value}};

  @override
  Future<void> putSecrets(Map<String, Secrets> secrets) async {
    for (final e in secrets.entries) {
      for (final f in e.value.entries) {
        if (f.value.isNotEmpty) (server.secrets[e.key] ??= {})[f.key] = f.value;
      }
    }
  }

  @override
  Future<void> deleteSecrets(Map<String, List<String>> fields) async {
    for (final e in fields.entries) {
      for (final f in e.value) {
        server.secrets[e.key]?.remove(f);
      }
    }
  }

  @override
  Stream<void> get changes => server.changes.stream;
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
}
