import 'dart:io';

import 'package:commands/models/models.dart';
import 'package:commands/providers/app_state.dart';
import 'package:commands/services/open_ssh_algorithms.dart';
import 'package:commands/services/pty_session.dart';
import 'package:commands/services/storage_service.dart';
import 'package:commands/theme/app_theme.dart';
import 'package:commands/widgets/app_dialog.dart';
import 'package:commands/widgets/new_connection_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('a serial console is saved with its port and speed, and loads back', (tester) async {
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    final app = AppState();
    await app.ready;
    addTearDown(app.dispose);
    await tester.pumpWidget(ChangeNotifierProvider.value(
      value: app,
      child: MaterialApp(
        theme: AppTheme.light(),
        home: Builder(builder: (context) => Scaffold(
          body: TextButton(onPressed: () => showNewConnectionDialog(context), child: const Text('open')),
        )),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Serial'));
    await tester.pumpAndSettle();
    expect(find.text('Username'), findsNothing, reason: 'a console cable has no saved login');
    expect(find.text('Baud'), findsOneWidget);
    final fields = find.byType(TextField);
    await tester.enterText(fields.at(0), 'DEVICE-01 console');
    await tester.enterText(fields.at(1), 'com3');
    await tester.enterText(fields.at(2), '115200');
    final save = find.widgetWithText(OutlinedButton, 'Save');
    await tester.ensureVisible(save);
    await tester.tap(save);
    await tester.pumpAndSettle();
    final saved = (await StorageService().loadConnections()).single;
    expect(saved.protocol, ConnectionProtocol.serial);
    expect(saved.host, 'COM3');
    expect(saved.port, 115200);
    expect(saved.name, 'DEVICE-01 console');
    await tester.pumpWidget(const SizedBox());
  }, skip: !Platform.isWindows);

  testWidgets('SSH settings group algorithms and forwarding and support cancel, save and reset', (tester) async {
    final ssh = PtySessionController.openSshExecutable;
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    final app = AppState();
    await app.ready;
    addTearDown(app.dispose);
    app.connections.add(SavedConnection(name: 'DEVICE-01', host: '192.0.2.10'));
    await tester.pumpWidget(ChangeNotifierProvider.value(
      value: app,
      child: MaterialApp(
        theme: AppTheme.light(),
        home: Builder(builder: (context) => Scaffold(
          body: TextButton(
            onPressed: () => showEditConnectionDialog(context, app.connections.single),
            child: const Text('open'),
          ),
        )),
      ),
    ));
    Future<void> tap(Finder finder) async {
      await tester.ensureVisible(finder);
      await tester.pump();
      await tester.tap(finder);
      await tester.pumpAndSettle();
    }
    final settings = find.byKey(const Key('ssh-settings'));
    final forwarding = find.byKey(const Key('ssh-agent-forwarding'));
    Set<bool?> selectedForwarding() => tester.widget<SegmentedButton<bool?>>(forwarding).selected;
    Future<void> openSettings() async {
      await tester.ensureVisible(settings);
      await tester.pump();
      await tester.tap(settings);
      await tester.runAsync(() async {
        await tester.pump();
        await OpenSshAlgorithms.catalog(ssh!);
      });
      await tester.pumpAndSettle();
    }
    final apply = find.text('Apply');
    final save = find.widgetWithText(OutlinedButton, 'Save');
    await tap(find.text('open'));
    expect(forwarding, findsNothing);
    await openSettings();
    expect(selectedForwarding(), {false});
    await tap(find.text('On'));
    await tap(find.text('Cancel').last);
    await openSettings();
    expect(selectedForwarding(), {false});
    await tap(find.text('On'));
    await tap(find.text('aes128-ctr'));
    await tap(find.text('MAC'));
    final mac = find.text('hmac-sha2-256');
    await tester.scrollUntilVisible(
      mac,
      140,
      scrollable: find.descendant(
        of: find.byKey(const Key('ssh-settings-scroll')),
        matching: find.byWidgetPredicate((widget) => widget is Scrollable && widget.axisDirection == AxisDirection.down),
      ),
    );
    await tap(mac);
    await tap(apply);
    expect(forwarding, findsNothing);
    await tap(save);
    final storage = StorageService();
    final saved = (await storage.loadConnections()).single;
    expect(saved.sshForwardAgent, isTrue);
    expect(saved.sshAlgorithms[SshAlgorithmKind.cipher], ['aes128-ctr']);
    expect(saved.sshAlgorithms[SshAlgorithmKind.mac], ['hmac-sha2-256']);
    expect(saved.sshAlgorithms[SshAlgorithmKind.kex], isEmpty);
    await tap(find.text('open'));
    await openSettings();
    expect(selectedForwarding(), {true});
    expect(tester.widget<CheckboxListTile>(
      find.widgetWithText(CheckboxListTile, 'aes128-ctr'),
    ).value, isTrue);
    await tap(find.text('Reset to default'));
    expect(selectedForwarding(), {false});
    await tap(apply);
    await tap(save);
    final reset = (await storage.loadConnections()).single;
    expect(reset.sshAlgorithms.isDefault, isTrue);
    expect(reset.sshForwardAgent, isFalse);
    await tester.pumpWidget(const SizedBox());
  }, skip: PtySessionController.openSshExecutable == null);

  Finder secretField(String label) => find.descendant(
    of: find.ancestor(of: find.text(label), matching: find.byType(LabeledField)),
    matching: find.byType(TextField),
  );

  testWidgets('a Telnet connection saves and reloads its username and password', (tester) async {
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    final app = AppState();
    await tester.pump();
    await tester.pumpWidget(ChangeNotifierProvider.value(
      value: app,
      child: MaterialApp(
        home: Builder(builder: (context) => Scaffold(
          body: TextButton(
            onPressed: () => showNewConnectionDialog(context),
            child: const Text('open'),
          ),
        )),
      ),
    ));

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Telnet'));
    await tester.pumpAndSettle();
    expect(find.text('Telnet is not encrypted. Saved credentials fill recognized login prompts.'), findsOneWidget);
    expect(find.text('Username'), findsOneWidget);
    expect(find.text('Enable password'), findsNothing);
    final port = find.byWidgetPredicate(
      (widget) => widget is TextField && widget.controller?.text == '23',
    );
    expect(port, findsOneWidget);
    await tester.enterText(port, '2323');
    // The host field initially has focus when the dialog opens.
    final host = find.byWidgetPredicate(
      (widget) => widget is TextField && widget.autofocus,
    );
    await tester.enterText(host, '192.0.2.11');
    final username = find.descendant(
      of: find.widgetWithText(LabeledField, 'Username'),
      matching: find.byType(TextField),
    );
    await tester.enterText(username, 'test-user');
    await tester.enterText(
      find.byWidgetPredicate((widget) => widget is TextField && widget.obscureText),
      'example-secret',
    );
    await tester.tap(find.widgetWithText(OutlinedButton, 'Save'));
    await tester.pumpAndSettle();

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('commands.connections'), contains('passwordEnc'));
    expect(prefs.getString('commands.connections'), isNot(contains('example-secret')));
    final connection = (await StorageService().loadConnections()).single;
    expect(connection.protocol, ConnectionProtocol.telnet);
    expect(connection.host, '192.0.2.11');
    expect(connection.port, 2323);
    expect(connection.rememberPassword, isTrue);
    expect(connection.username, 'test-user');
    expect(connection.password, 'example-secret');
  });

  testWidgets('editing a connection: switch to RDP, set options, save in place', (tester) async {
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    final app = AppState();
    await tester.pump();
    final folder = ConnectionFolder(name: 'CUSTOMER-A');
    final conn = SavedConnection(name: 'DEVICE-01', host: '192.0.2.10', username: 'admin', folderId: folder.id);
    app.folders.add(folder);
    app.connections.add(conn);

    await tester.pumpWidget(ChangeNotifierProvider.value(
      value: app,
      child: MaterialApp(
        theme: AppTheme.light(),
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(onPressed: () => showEditConnectionDialog(context, conn), child: const Text('open')),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.text('Edit Connection'), findsOneWidget);
    expect(find.text('CONNECTION'), findsOneWidget);
    expect(find.text('CUSTOMER-A'), findsOneWidget);
    expect(find.text('Domain'), findsNothing);
    expect(find.text('Share clipboard'), findsNothing);
    expect(find.text('Enable password'), findsOneWidget);

    await tester.tap(find.text('RDP'));
    await tester.pumpAndSettle();
    expect(find.text('Domain'), findsOneWidget);
    expect(find.text('Enable password'), findsNothing);
    expect(find.text('3389'), findsOneWidget, reason: 'the default port follows the protocol');
    await tester.ensureVisible(find.text('Show wallpaper'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Show wallpaper'));
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(OutlinedButton, 'Save'));
    await tester.pumpAndSettle();
    expect(find.text('Edit Connection'), findsNothing);
    final saved = app.connections.single;
    expect(saved.id, conn.id);
    expect(saved.protocol, ConnectionProtocol.rdp);
    expect(saved.port, 3389);
    expect(saved.rdpWallpaper, isTrue);
    expect(saved.folderId, folder.id);
  });

  testWidgets(
    'SSH connection has an off-by-default recording checkbox under Other',
    (tester) async {
      // The recording box, among the others under Other.
      bool? recording(WidgetTester tester) => tester
          .widget<Checkbox>(find.descendant(
            of: find.ancestor(of: find.text('Record session automatically'), matching: find.byType(Row)).first,
            matching: find.byType(Checkbox),
          ))
          .value;
      tester.view.physicalSize = const Size(1000, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      SharedPreferences.setMockInitialValues({});
      final app = AppState();
      await tester.pump();
      final connection = SavedConnection(name: 'DEVICE-01', host: '192.0.2.10');
      app.connections.add(connection);
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: app,
          child: MaterialApp(
            theme: AppTheme.light(),
            home: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () =>
                      showEditConnectionDialog(context, app.connections.single),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(find.text('OTHER')).dy,
        greaterThan(tester.getTopLeft(find.text('CREDENTIALS')).dy),
      );
      expect(recording(tester), isFalse);
      await tester.ensureVisible(find.text('Record session automatically'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Record session automatically'));
      await tester.pump();
      expect(recording(tester), isTrue);
      await tester.tap(find.widgetWithText(OutlinedButton, 'Save'));
      await tester.pumpAndSettle();
      expect(app.connections.single.recordSessionByDefault, isTrue);

      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(recording(tester), isTrue);
      await tester.tap(find.text('RDP'));
      await tester.pumpAndSettle();
      expect(find.text('Record session automatically'), findsNothing);
      await tester.tap(find.widgetWithText(OutlinedButton, 'Save'));
      await tester.pumpAndSettle();
      expect(app.connections.single.recordSessionByDefault, isFalse);
    },
  );

  testWidgets('a switch keeps a separate enable password when edited', (tester) async {
    tester.view.physicalSize = const Size(1000, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    final app = AppState();
    await tester.pump();
    final conn = SavedConnection(
      name: 'DEVICE-01', host: '192.0.2.10', username: 'user1',
      password: 'ssh-example-secret', rememberPassword: true,
      enablePassword: 'old-enable-secret', device: DeviceKind.cisco,
    );
    app.connections.add(conn);
    await tester.pumpWidget(ChangeNotifierProvider.value(
      value: app,
      child: MaterialApp(
        theme: AppTheme.light(),
        home: Builder(builder: (context) => Scaffold(
          body: TextButton(onPressed: () => showEditConnectionDialog(context, conn), child: const Text('open')),
        )),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    final field = find.byKey(const ValueKey('enable-password-field'));
    expect(tester.widget<TextField>(field).controller!.text, 'old-enable-secret');
    await tester.enterText(field, 'new-enable-secret');
    await tester.tap(find.widgetWithText(OutlinedButton, 'Save'));
    await tester.pumpAndSettle();
    expect(app.connections.single.enablePassword, 'new-enable-secret');
    expect(app.connections.single.password, 'ssh-example-secret');
  });

  testWidgets('connection password warns about edge spaces as they are typed', (tester) async {
    tester.view.physicalSize = const Size(1000, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    final app = AppState();
    await tester.pump();
    await tester.pumpWidget(ChangeNotifierProvider.value(
      value: app,
      child: MaterialApp(
        theme: AppTheme.light(),
        home: Builder(builder: (context) => Scaffold(
          body: TextButton(onPressed: () => showNewConnectionDialog(context), child: const Text('open')),
        )),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    final password = secretField('Password');
    final enable = secretField('Enable password');
    await tester.enterText(password, ' example ');
    await tester.pump();
    expect(find.text('Password starts with a space.'), findsOneWidget);
    expect(find.text('Password ends with a space.'), findsOneWidget);

    await tester.enterText(password, 'exam ple');
    await tester.pump();
    expect(find.text('Password starts with a space.'), findsNothing);
    expect(find.text('Password ends with a space.'), findsNothing);

    await tester.enterText(password, 'example ');
    await tester.enterText(enable, ' enable');
    await tester.pump();
    expect(find.text('Password starts with a space.'), findsOneWidget);
    expect(find.text('Password ends with a space.'), findsOneWidget);

    await tester.tap(find.text('RDP'));
    await tester.pumpAndSettle();
    expect(find.text('Password starts with a space.'), findsNothing);
    expect(find.text('Password ends with a space.'), findsOneWidget);
  });

  testWidgets('saving keeps a password with edge spaces unchanged', (tester) async {
    tester.view.physicalSize = const Size(1000, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    final app = AppState();
    await tester.pump();
    final conn = SavedConnection(name: 'DEVICE-01', host: '192.0.2.10');
    app.connections.add(conn);
    await tester.pumpWidget(ChangeNotifierProvider.value(
      value: app,
      child: MaterialApp(
        theme: AppTheme.light(),
        home: Builder(builder: (context) => Scaffold(
          body: TextButton(onPressed: () => showEditConnectionDialog(context, conn), child: const Text('open')),
        )),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    await tester.enterText(secretField('Password'), ' example ');
    await tester.pump();
    expect(find.text('Password starts with a space.'), findsOneWidget);
    expect(find.text('Password ends with a space.'), findsOneWidget);
    await tester.tap(find.widgetWithText(OutlinedButton, 'Save'));
    await tester.pumpAndSettle();
    expect(app.connections.single.password, ' example ');
  });
}
