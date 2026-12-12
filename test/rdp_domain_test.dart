import 'dart:async';
import 'dart:ui' as ui;

import 'package:commands/models/models.dart';
import 'package:commands/services/rdp_session.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the first RDP connection sends a separate account namespace and the saved password', () async {
    final login = Completer<Map>();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = MethodChannel('commands/rdp');
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'create':
          return 1;
        case 'connect':
          login.complete(call.arguments as Map);
          return true;
        default:
          return null;
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    RdpStartQueue.instance = RdpStartQueue(spacing: Duration.zero);
    final connection = SavedConnection(
      name: 'DEVICE-01',
      host: '192.0.2.10',
      protocol: ConnectionProtocol.rdp,
      username: r'DEVICE-01\Administrator',
      rememberPassword: true,
      password: 'fixture-password',
    );
    final controller = RdpSessionController(connection);
    addTearDown(controller.dispose);
    controller.reposition(const ui.Rect.fromLTWH(0, 0, 1000, 700), 1);
    final sent = await login.future.timeout(const Duration(seconds: 5));
    expect(sent['username'], 'Administrator');
    expect(sent['domain'], 'DEVICE-01');
    expect(sent['password'], 'fixture-password');
    expect(connection.username, r'DEVICE-01\Administrator');
    expect(connection.domain, isNull);
  });

  test('an empty domain signs in to the local account', () {
    for (final domain in [null, '', '  ']) {
      expect(rdpAccount(domain, 'Administrator'), (
        username: 'Administrator',
        domain: '.',
      ));
    }
  });

  test('a domain given is used as it is', () {
    expect(rdpAccount('CORP', 'Administrator'), (
      username: 'Administrator',
      domain: 'CORP',
    ));
    expect(rdpAccount('.', 'Administrator'), (
      username: 'Administrator',
      domain: '.',
    ));
  });

  test('a Windows username prefix supplies the Domain field', () {
    expect(rdpAccount('', r'CORP\Administrator'), (
      username: 'Administrator',
      domain: 'CORP',
    ));
    expect(rdpAccount(null, r'.\Administrator'), (
      username: 'Administrator',
      domain: '.',
    ));
  });

  test('a UPN is passed through as a single username', () {
    expect(rdpAccount(null, 'admin@corp.example'), (
      username: 'admin@corp.example',
      domain: '',
    ));
  });
}
