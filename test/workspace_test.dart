import 'dart:convert';
import 'dart:io';

import 'package:commands/models/models.dart';
import 'package:commands/providers/app_state.dart';
import 'package:commands/services/backup_service.dart';
import 'package:commands/services/mcp_server.dart';
import 'package:commands/services/password_vault.dart';
import 'package:commands/services/sync/sync_service.dart';
import 'package:commands/services/workspace_store.dart';
import 'package:commands/theme/app_theme.dart';
import 'package:commands/widgets/import_export_dialog.dart';
import 'package:commands/widgets/workspace_switcher.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'sync_service_test.dart' show FakeBackend, FakeServer;

// Example data only: documentation addresses and placeholder names.

SavedConnection _conn(String id, {String host = '192.0.2.10', String password = ''}) => SavedConnection(
      id: id,
      name: 'DEVICE-$id',
      host: host,
      username: 'user',
      password: password,
      rememberPassword: password.isNotEmpty,
    );

/// A computer: what it has stored, kept between starts of the app.
class _Computer {
  Map<String, Object> _stored = {};

  Future<T> run<T>(FakeServer server, Future<T> Function(AppState app) use, {String? signedInAs = 'user-1'}) async {
    SharedPreferences.setMockInitialValues(_stored);
    final app = AppState(syncBackend: FakeBackend(server, signedInAs: signedInAs));
    await app.ready;
    await app.sync!.sync();
    final result = await use(app);
    await app.sync!.sync();
    await app.sync!.flush();
    final prefs = await SharedPreferences.getInstance();
    _stored = {for (final k in prefs.getKeys()) k: prefs.get(k)!};
    app.dispose();
    return result;
  }
}

Set<String> _names(AppState app) => {for (final w in app.workspaces.visible) w.name};
Set<String> _ids(AppState app) => {for (final c in app.connections) c.id};

Future<void> _open(AppState app, String name) async {
  await app.switchWorkspace(app.workspaces.visible.firstWhere((w) => w.name == name).id);
  await app.sync!.sync();
}

Future<void> _create(AppState app, String name, {bool synced = true, SavedConnection? connection}) async {
  await app.createWorkspace(name: name, icon: 'home', color: 'teal', synced: synced);
  if (connection != null) {
    await app.upsertConnection(connection);
    await app.sync!.sync();
  }
}

/// Everything the server holds, as text.
String _everything(FakeServer s) => [
      for (final m in [s.rows, ...s.workspaceRows.values]) for (final r in m.values) '${r.id} ${r.payload}',
      for (final m in [s.secrets, ...s.workspaceSecrets.values]) '$m',
    ].join('\n');

Future<void> _nameFirst(AppState app, String name) =>
    app.editWorkspace(app.workspaces.current.id, name: name, icon: 'work', color: 'purple');

void main() {
  late FakeServer server;
  late _Computer a, b;

  setUp(() {
    server = FakeServer();
    a = _Computer();
    b = _Computer();
    PasswordVault.storeOverride = MemoryKeyStore();
  });
  tearDown(() => PasswordVault.storeOverride = null);

  /// WORK (the first one, with w1) and PERSONAL (with p1), both synced.
  Future<void> twoWorkspaces() => a.run(server, (app) async {
        await _nameFirst(app, 'WORK');
        await app.upsertConnection(_conn('w1', password: 'example-password'));
        await app.sync!.sync();
        await _create(app, 'PERSONAL', connection: _conn('p1', host: '198.51.100.7', password: 'example-pass-2'));
      });

  test('each workspace has its own list, and both are on the other computer', () async {
    await twoWorkspaces();
    await b.run(server, (app) async {
      expect(_names(app), {'WORK', 'PERSONAL'});
      await _open(app, 'WORK');
      expect(_ids(app), {'w1'});
      expect(app.connections.single.password, 'example-password');
      await _open(app, 'PERSONAL');
      expect(_ids(app), {'p1'});
      expect(app.connections.single.password, 'example-pass-2');
      expect(app.workspaces.current.icon, 'home');
      // A change here reaches the first computer, in the right workspace.
      await app.upsertConnection(_conn('p2'));
    });
    await a.run(server, (app) async {
      await _open(app, 'PERSONAL');
      expect(_ids(app), {'p1', 'p2'});
      await _open(app, 'WORK');
      expect(_ids(app), {'w1'});
    });
    expect(_everything(server), contains('PERSONAL'));
    for (final rows in [server.rows, ...server.workspaceRows.values]) {
      expect(rows.values.where((r) => r.deleted), isEmpty);
    }
  });

  test('a new name, icon or color reaches the other computer', () async {
    await twoWorkspaces();
    await b.run(server, (app) async {
      final w = app.workspaces.visible.firstWhere((w) => w.name == 'PERSONAL');
      await app.editWorkspace(w.id, name: 'HOME-LAB', icon: 'lab', color: 'pink');
    });
    await a.run(server, (app) async {
      expect(_names(app), {'WORK', 'HOME-LAB'});
      expect(app.workspaces.visible.firstWhere((w) => w.name == 'HOME-LAB').color, 'pink');
    });
  });

  test('a local workspace never reaches the server', () async {
    await a.run(server, (app) async {
      await _create(app, 'PRIVATE', synced: false, connection: _conn('x1', host: '203.0.113.5', password: 'example-x'));
      expect(app.sync!.status, SyncStatus.upToDate);
      await app.sync!.enableE2e();
      await app.sync!.disableE2e();
    });
    final sent = _everything(server);
    for (final text in ['PRIVATE', 'x1', '203.0.113.5', 'example-x']) {
      expect(sent, isNot(contains(text)));
    }
    // It is still here after a restart, and after signing out.
    await a.run(server, (app) async {
      expect(_ids(app), {'x1'});
      await app.sync!.signOut();
      expect(_names(app), contains('PRIVATE'));
    });
  });

  test('made local: gone from the server, and every computer keeps its copy', () async {
    await twoWorkspaces();
    await b.run(server, (app) => _open(app, 'PERSONAL'));
    await a.run(server, (app) async {
      final w = app.workspaces.visible.firstWhere((w) => w.name == 'PERSONAL');
      await app.editWorkspace(w.id, name: w.name, icon: w.icon, color: w.color, synced: false);
    });
    final sent = _everything(server);
    for (final text in ['PERSONAL', 'p1', '198.51.100.7', 'example-pass-2']) {
      expect(sent, isNot(contains(text)));
    }
    for (final computer in [a, b]) {
      await computer.run(server, (app) async {
        final w = app.workspaces.visible.firstWhere((w) => w.name == 'PERSONAL');
        expect(w.account, isNull);
        await _open(app, 'PERSONAL');
        expect(_ids(app), {'p1'});
        expect(app.connections.single.password, 'example-pass-2');
      });
    }
    // A computer that never had it does not get it.
    await _Computer().run(server, (app) async => expect(_names(app), {'WORK'}));
  });

  test('the first workspace can be the local one, and does not come back', () async {
    await twoWorkspaces();
    await a.run(server, (app) async {
      final w = app.workspaces.visible.firstWhere((w) => w.name == 'WORK');
      await app.editWorkspace(w.id, name: w.name, icon: w.icon, color: w.color, synced: false);
    });
    expect(server.rows, isEmpty);
    expect(server.secrets, isEmpty);
    await b.run(server, (app) async {
      expect(_names(app), {'PERSONAL'});
      expect(app.workspaces.current.name, 'PERSONAL');
    });
    // Synced again, it is a workspace like any other.
    await a.run(server, (app) async {
      final w = app.workspaces.visible.firstWhere((w) => w.name == 'WORK');
      await app.editWorkspace(w.id, name: w.name, icon: w.icon, color: w.color, synced: true);
      await _open(app, 'WORK');
      expect(_ids(app), {'w1'});
    });
    await b.run(server, (app) async {
      await _open(app, 'WORK');
      expect(_ids(app), {'w1'});
      expect(app.connections.single.password, 'example-password');
    });
  });

  test('deleted: gone from every computer, backed up there first', () async {
    final dir = await Directory.systemTemp.createTemp('commands-workspace-test');
    BackupService.enabled = true;
    addTearDown(() async {
      BackupService.enabled = false;
      await dir.delete(recursive: true);
    });
    await twoWorkspaces();
    await b.run(server, (app) => _open(app, 'PERSONAL'));
    await a.run(server, (app) async {
      expect(await app.deleteWorkspace(app.workspaces.visible.firstWhere((w) => w.name == 'PERSONAL').id), isTrue);
      expect(app.workspaces.current.name, 'WORK');
      expect(await app.deleteWorkspace(app.workspaces.current.id), isFalse, reason: 'the last one stays');
      expect(_ids(app), {'w1'});
    });
    await b.run(server, (app) async {
      expect(_names(app), {'WORK'});
      expect(_ids(app), {'w1'}, reason: 'it was open here, so another is shown');
      final saved = (await app.backups.list()).where((e) => e.workspaceName == 'PERSONAL' && e.connections == 1);
      expect(saved, isNotEmpty);
    });
  });

  test('deleting the account keeps every workspace here, only on this computer', () async {
    await twoWorkspaces();
    // PERSONAL has never been opened on this computer.
    await b.run(server, (app) async {
      await _open(app, 'WORK');
      expect(await app.sync!.deleteAccount(), isTrue);
      expect(app.sync!.signedIn, isFalse);
      expect(_names(app), {'WORK', 'PERSONAL'});
      expect(app.workspaces.visible.map((w) => w.account), everyElement(isNull));
      expect(app.workspaces.current.name, 'WORK', reason: 'the same one stays open');
      expect(_ids(app), {'w1'});
      expect(app.connections.single.password, 'example-password');
      await app.switchWorkspace(app.workspaces.visible.firstWhere((w) => w.name == 'PERSONAL').id);
      expect(_ids(app), {'p1'});
      expect(app.connections.single.password, 'example-pass-2');
    }, signedInAs: 'user-1');
    expect(_everything(server), '{}', reason: 'no rows and no passwords');
  });

  test('deleting the account with a single workspace keeps it, only on this computer', () async {
    await a.run(server, (app) async {
      await _nameFirst(app, 'WORK');
      await app.upsertConnection(_conn('w1', password: 'example-password'));
      final id = app.workspaces.current.id;
      expect(app.workspaces.current.account, 'user-1');
      expect(await app.sync!.deleteAccount(), isTrue);
      final w = app.workspaces.visible.single;
      expect((w.id, w.name, w.icon, w.color, w.account), (id, 'WORK', 'work', 'purple', null));
      expect(_ids(app), {'w1'});
      expect(app.connections.single.password, 'example-password');
      // Nothing saved later goes to the server.
      await app.upsertConnection(_conn('w2', host: '192.0.2.11'));
    });
    expect(_everything(server), '{}', reason: 'no rows and no passwords');
    await a.run(server, signedInAs: null, (app) async => expect(_ids(app), {'w1', 'w2'}));
  });

  test('the account is not deleted while a workspace could not be brought here', () async {
    await twoWorkspaces();
    await b.run(server, (app) async {
      await _open(app, 'WORK');
      server.failing = server.workspaceRows.keys.firstWhere((k) => k != '_');
      await expectLater(app.sync!.deleteAccount(), throwsStateError);
      expect(app.sync!.signedIn, isTrue);
      expect(app.workspaces.current.name, 'WORK');
      server.failing = null;
    });
    expect(_everything(server), contains('p1'));
  });

  test('a workspace never opened here is brought here before it leaves the server', () async {
    await twoWorkspaces();
    await b.run(server, (app) async {
      await _open(app, 'WORK');
      final w = app.workspaces.visible.firstWhere((w) => w.name == 'PERSONAL');
      Future<void> makeLocal() =>
          app.editWorkspace(w.id, name: w.name, icon: w.icon, color: w.color, synced: false);
      server.failing = w.remote;
      await expectLater(makeLocal(), throwsStateError);
      expect(w.account, 'user-1');
      server.failing = null;
      await makeLocal();
      expect(app.workspaces.current.name, 'WORK');
      await app.switchWorkspace(w.id);
      expect(_ids(app), {'p1'});
      expect(app.connections.single.password, 'example-pass-2');
    });
  });

  test('deleted and made again, the account does not hide the other computer\'s workspaces', () async {
    await twoWorkspaces();
    await b.run(server, (app) async {
      await _open(app, 'PERSONAL');
      await _open(app, 'WORK');
    });
    await a.run(server, (app) => app.sync!.deleteAccount());
    // The same sign-in, which the server now knows under a new id.
    await b.run(server, signedInAs: 'user-2', (app) async {
      expect(_names(app), containsAll(['WORK', 'PERSONAL']));
      await _open(app, 'PERSONAL');
      expect(_ids(app), {'p1'});
      expect(app.workspaces.current.account, isNull);
    });
  });

  test('a backup goes back into its own workspace', () async {
    BackupService.enabled = true;
    addTearDown(() => BackupService.enabled = false);
    await a.run(server, (app) async {
      await app.upsertConnection(_conn('w1'));
      await _create(app, 'PERSONAL', connection: _conn('p1'));
      await app.backups.backUp(BackupReason.manual);
      final entry = (await app.backups.list()).firstWhere((e) => e.workspaceId == app.workspaces.current.id);
      await app.switchWorkspace(app.workspaces.visible.first.id);
      expect(_ids(app), {'w1'});
      expect(await app.restoreBackup(entry), isTrue);
      expect(app.workspaces.current.name, 'PERSONAL');
      await app.switchWorkspace(app.workspaces.visible.first.id);
      expect(_ids(app), {'w1'});
    });
  });

  test('end-to-end encryption seals every workspace, open or not, and its name', () async {
    await twoWorkspaces();
    final key = await a.run(server, (app) async {
      expect(app.workspaces.current.name, 'PERSONAL');
      return app.sync!.enableE2e();
    });
    final sealed = _everything(server);
    for (final text in ['WORK', 'PERSONAL', '192.0.2.10', '198.51.100.7', 'example-pass']) {
      expect(sealed, isNot(contains(text)));
    }
    await b.run(server, (app) async {
      expect(app.sync!.status, SyncStatus.needsKey);
      expect(await app.sync!.enterKey(key.display), isTrue);
      await _open(app, 'WORK');
      expect(app.connections.single.password, 'example-password');
      await _open(app, 'PERSONAL');
      expect(app.connections.single.password, 'example-pass-2');
      await app.sync!.disableE2e();
    });
    for (final rows in [server.rows, ...server.workspaceRows.values]) {
      expect(rows.values.where((r) => r.encrypted), isEmpty);
    }
    expect(server.names, {'WORK', 'PERSONAL'});
    await _Computer().run(server, (app) async {
      await _open(app, 'WORK');
      expect(app.connections.single.password, 'example-password');
    });
  });

  test('turning encryption on keeps the password of an item it could not read', () async {
    await twoWorkspaces();
    server.rows['connection:bad'] =
        RemoteRow(kind: 'connection', id: 'bad', payload: '{broken', updatedAt: DateTime.utc(2025));
    server.secrets['connection:bad'] = {'password': 'example-kept'};
    await a.run(server, (app) => app.sync!.enableE2e());
    expect(server.secrets['connection:bad'], {'password': 'example-kept'});
  });

  test('a server without workspaces still syncs the first one', () async {
    server.hasWorkspaces = false;
    await a.run(server, (app) async {
      await app.upsertConnection(_conn('w1'));
      await app.sync!.sync();
      expect(app.sync!.status, SyncStatus.upToDate);
    });
    expect(server.rows.keys, contains('connection:w1'));
    server.hasWorkspaces = true;
    await twoWorkspaces();
    await b.run(server, (app) async => expect(_names(app), {'WORK', 'PERSONAL'}));
  });

  test('what each workspace says about sync is the same from either one', () async {
    const waiting = 'Not synced yet: waiting for the server';
    server.hasWorkspaces = false;
    await a.run(server, (app) async {
      await _nameFirst(app, 'WORK');
      await _create(app, 'PERSONAL');
      Future<List<String>> from(String open) async {
        await _open(app, open);
        return [for (final w in app.workspaces.visible) workspaceStatus(app, w)];
      }

      expect(await from('PERSONAL'), ['Synced with your account', waiting]);
      expect(await from('WORK'), ['Synced, up to date', waiting]);
      server.hasWorkspaces = true;
      expect(await from('PERSONAL'), ['Synced with your account', 'Synced, up to date']);
      server.failing = 'main';
      expect(await from('WORK'), ['Offline', 'Offline']);
      server.failing = null;
    });
  });

  test('without an account workspaces work, and stay on the computer when one signs in', () async {
    await a.run(server, signedInAs: null, (app) async {
      await app.upsertConnection(_conn('w1'));
      await _create(app, 'PERSONAL', connection: _conn('p1'));
      expect(app.workspaces.current.account, isNull);
      await app.sync!.signIn();
      expect(app.workspaces.visible.length, 2);
      expect(_ids(app), {'p1'});
      expect(_everything(server), isNot(contains('p1')));
    });
  });

  test('an unreadable list of workspaces loses no connections', () async {
    await twoWorkspaces();
    (a._stored)['commands.workspaces'] = '{broken';
    await a.run(server, (app) async {
      final seen = <String>{};
      for (final w in app.workspaces.visible.toList()) {
        await app.switchWorkspace(w.id);
        seen.addAll(_ids(app));
      }
      expect(seen, {'w1', 'p1'});
    });
    for (final rows in [server.rows, ...server.workspaceRows.values]) {
      expect(rows.values.where((r) => r.deleted), isEmpty);
    }
  });

  test('an agent may use an allowed connection of a workspace that is not open', () async {
    await twoWorkspaces();
    await a.run(server, (app) async {
      await _open(app, 'WORK');
      final mcp = AppMcpGateway(app);
      await mcp.setAllowedAll(['w1', 'p1'], true);
      expect(mcp.listConnections().map((c) => c['name']).toSet(), {'DEVICE-w1', 'DEVICE-p1'});
      final work = app.listsOf(app.workspaces.visible.firstWhere((w) => w.name == 'WORK'));
      final personal = app.listsOf(app.workspaces.visible.firstWhere((w) => w.name == 'PERSONAL'));
      expect((work.connections.single.id, personal.connections.single.id), ('w1', 'p1'));
      expect(personal.connections.single.password, 'example-pass-2');
      // Exported from there, without opening it.
      final exported = app.exportAll(from: personal, connectionIds: {'p1'}, passwordIds: {});
      expect(exported, contains('198.51.100.7'));
      expect(exported, isNot(contains('DEVICE-w1')));
      expect(exported, isNot(contains('example-pass-2')));
      await _open(app, 'PERSONAL');
      expect(mcp.allowedConnections, hasLength(2));
      mcp.dispose();
    });
  });

  testWidgets('the export picks a workspace first, then shows what is in it', (tester) async {
    await tester.runAsync(twoWorkspaces);
    // A computer that has only opened WORK: PERSONAL is still on the server.
    late AppState app;
    await tester.runAsync(() async {
      SharedPreferences.setMockInitialValues({});
      app = AppState(syncBackend: FakeBackend(server, signedInAs: 'user-1'));
      await app.ready;
      await app.sync!.sync();
    });
    addTearDown(app.dispose);
    await tester.pumpWidget(ChangeNotifierProvider.value(
      value: app,
      child: MaterialApp(
        theme: AppTheme.light(),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(onPressed: () => showExportDialog(context), child: const Text('open')),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.textContaining('DEVICE-w1'), findsOneWidget);
    await tester.tap(find.byKey(const Key('workspace-select')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('PERSONAL').last);
    for (var i = 0; i < 40 && find.textContaining('DEVICE-p1').evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump(const Duration(milliseconds: 50));
    }
    await tester.pumpAndSettle();
    expect(find.textContaining('DEVICE-p1'), findsOneWidget);
    expect(find.textContaining('DEVICE-w1'), findsNothing);
    expect(find.text('1 of 1 selected'), findsOneWidget);
    expect(app.workspaces.current.name, 'WORK');
    await tester.runAsync(app.sync!.signOut);
  });

  testWidgets('the sidebar shows the workspace, switches it and makes new ones', (tester) async {
    SharedPreferences.setMockInitialValues({
      'commands.connections': jsonEncode([_conn('w1').toJson()]),
    });
    final app = AppState(syncBackend: FakeBackend(server));
    await tester.runAsync(() => app.ready);
    await tester.pumpWidget(ChangeNotifierProvider.value(
      value: app,
      child: MaterialApp(
        theme: AppTheme.light(),
        home: const Scaffold(
          body: Align(alignment: Alignment.topLeft, child: SizedBox(width: 200, child: WorkspaceSwitcher())),
        ),
      ),
    ));
    Future<void> tap(String key) async {
      await tester.ensureVisible(find.byKey(Key(key)));
      await tester.tap(find.byKey(Key(key)));
      // Storage and encryption finish outside the test's own clock.
      for (var i = 0; i < 10; i++) {
        await tester.pump();
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      }
      await tester.pumpAndSettle();
    }

    expect(find.text('My workspace'), findsOneWidget);
    expect(find.text('Only on this computer'), findsOneWidget);
    await tap('workspace-switcher');
    await tap('workspace-new');
    await tap('workspace-save');
    expect(find.text('Enter a name.'), findsOneWidget);
    await tester.enterText(find.byKey(const Key('workspace-name')), 'my WORKSPACE');
    await tap('workspace-save');
    expect(find.text('A workspace with this name already exists.'), findsOneWidget);
    await tester.enterText(find.byKey(const Key('workspace-name')), 'PERSONAL');
    // Signed out, so it cannot be synced.
    await tap('workspace-synced');
    await tap('workspace-save');
    expect(find.byType(WorkspaceDialog), findsNothing);
    expect(app.workspaces.current.name, 'PERSONAL');
    expect(app.workspaces.current.account, isNull);
    expect(app.connections, isEmpty);

    final first = app.workspaces.visible.first;
    await tap('workspace-switcher');
    await tap('workspace-${first.id}');
    expect(app.connections.single.id, 'w1');

    // Closed again, the button rests: no focus color left on it.
    bool focused() => tester
        .widget<InkWell>(find.byKey(const Key('workspace-switcher')))
        .focusNode!
        .hasFocus;
    expect(focused(), isFalse);
    await tap('workspace-switcher');
    await tester.tapAt(const Offset(700, 500));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('workspace-new')), findsNothing);
    expect(focused(), isFalse);
    await tap('workspace-switcher');
    await tap('workspace-switcher');
    expect(find.byKey(const Key('workspace-new')), findsNothing);
    expect(focused(), isFalse);

    // Deleting asks first.
    final Workspace personal = app.workspaces.visible.last;
    await tap('workspace-switcher');
    await tap('workspace-settings-${personal.id}');
    await tap('workspace-delete');
    expect(find.text('Delete this workspace?'), findsOneWidget);
    await tester.tap(find.text('Cancel').last);
    await tester.pumpAndSettle();
    expect(app.workspaces.visible.length, 2);
  });
}
