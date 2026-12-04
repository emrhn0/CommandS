import 'dart:io';

import 'package:commands/models/models.dart';
import 'package:commands/providers/app_state.dart';
import 'package:commands/services/pty_session.dart';
import 'package:commands/services/ssh_options.dart';
import 'package:commands/widgets/terminal_tabs.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _host = '192.0.2.10';
const _user = 'test-user';
const _password = 'example-secret';
const _rejection =
    '$_user@$_host: Permission denied (keyboard-interactive,password).';

class _RetrySession extends PtySessionController {
  _RetrySession()
    : super(
        host: _host,
        port: 22,
        username: _user,
        password: _password,
        startImmediately: false,
      );

  final retries = <SavedConnection?>[];

  @override
  void reconnect({SavedConnection? credentials}) {
    retries.add(credentials);
    authenticationRetryOffer.value = false;
    authenticationRejected.value = false;
    debugSetStatus(SessionStatus.starting);
  }
}

void main() {
  test(
    'askpass shares one saved password across SSH authentication methods',
    () async {
      final dir = await Directory.systemTemp.createTemp('commands_retry_test_');
      addTearDown(() => dir.delete(recursive: true));
      if (Platform.isWindows) {
        await File.fromUri(dir.uri.resolve('askpass.cmd'))
            .writeAsString(windowsAskpassCmd);
        await File.fromUri(dir.uri.resolve('askpass.ps1'))
            .writeAsString(windowsAskpassPs1);
      } else {
        await File.fromUri(dir.uri.resolve('askpass.sh'))
            .writeAsString(terminalAskpassSh);
      }
      Future<ProcessResult> ask(String prompt) => Process.run(
        Platform.isWindows ? 'cmd.exe' : '/bin/sh',
        Platform.isWindows
            ? ['/d', '/c', 'askpass.cmd', prompt]
            : ['askpass.sh', prompt],
        workingDirectory: dir.path,
        environment: {
          'COMMANDS_SSH_SINGLE_PASSWORD': '1',
          'COMMANDS_SSH_PASSWORD': _password,
        },
      );

      expect((await ask('Accept (yes/no):')).stdout, 'yes');
      expect((await ask('Password:')).stdout, _password);
      final duplicate = await ask("$_user@$_host's password:");
      expect(duplicate.exitCode, isNot(0));
      expect(duplicate.stdout, isEmpty);
      expect(await File.fromUri(dir.uri.resolve('password-sent')).length(), 0);
      expect(
        await File.fromUri(dir.uri.resolve('password-repeated')).length(),
        0,
      );
      if (Platform.isWindows) {
        final client = File.fromUri(dir.uri.resolve('test-client.ps1'));
        await client.writeAsString(r'''
$env:COMMANDS_SSH_CLIENT_PATH = (Get-Process -Id $PID).Path
& cmd.exe /d /c askpass.cmd 'Password:'
[Console]::Out.Write('Client continued after the duplicate prompt')
''');
        final stopped = await Process.run(
          'powershell.exe',
          ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', client.path],
          workingDirectory: dir.path,
          environment: {
            'COMMANDS_SSH_SINGLE_PASSWORD': '1',
            'COMMANDS_SSH_PASSWORD': _password,
          },
        );
        expect(stopped.exitCode, isNot(0));
        expect(stopped.stdout, isEmpty);
      }
    },
  );

  test(
    'an SSH rejection is distinct from a shell error and a network drop',
    () {
      final session = _RetrySession();
      addTearDown(session.dispose);
      session.debugReceiveOutput(
        'Permission denied\r\nConnection closed by remote host.\r\n',
      );
      session.debugFinishSession(255);
      expect(session.authenticationRejected.value, isFalse);
      expect(session.authenticationRetryOffer.value, isFalse);

      session.debugReceiveOutput('\x1b[0m$_user@$_host: Permission ');
      session.debugReceiveOutput('denied (keyboard-interactive,password).\r\n');
      session.debugFinishSession(255);
      expect(session.authenticationRejected.value, isTrue);
      expect(session.lastError, PtySessionController.sshLoginRejectedMessage);
      expect(session.authenticationRetryOffer.value, isTrue);
    },
  );

  testWidgets(
    'rejected password offers edit, one manual retry and dismissal in the same tab',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final app = AppState();
      await app.ready;
      final saved = SavedConnection(
        id: 'device',
        host: _host,
        name: 'DEVICE-01',
        username: _user,
        password: _password,
        rememberPassword: true,
      );
      app.connections.add(saved);
      final session = _RetrySession();
      final tab = OpenTab(
        id: 'tab',
        controller: session,
        connectionId: saved.id,
      );
      app.tabs.add(tab);
      app.setActiveTab(0);
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: app,
          child: const MaterialApp(home: Scaffold(body: TerminalTabsArea())),
        ),
      );
      session.debugReceiveOutput('$_rejection\r\n');
      session.debugFinishSession(255);
      await tester.pumpAndSettle();

      final bar = find.byKey(const Key('ssh-retry-bar'));
      expect(bar, findsOneWidget);
      expect(session.retries, isEmpty);
      await tester.tap(find.text('Edit login details'));
      await tester.pumpAndSettle();
      expect(find.text('Edit Connection'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Try once more'));
      await tester.pumpAndSettle();
      expect(session.retries.single?.password, _password);
      expect(app.tabs.single, same(tab));
      expect(bar, findsNothing);
      session.debugReceiveOutput('$_rejection\r\n');
      session.debugFinishSession(255);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
      expect(bar, findsNothing);
      expect(session.authenticationRejected.value, isTrue);
      expect(session.retries, hasLength(1));
      await tester.pumpWidget(const SizedBox());
      session.dispose();
      app.dispose();
    },
  );
}
