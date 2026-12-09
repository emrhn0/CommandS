import 'dart:io';

import 'package:commands/models/models.dart';
import 'package:commands/providers/app_state.dart';
import 'package:commands/services/device_detect.dart';
import 'package:commands/services/pty_session.dart';
import 'package:commands/theme/app_theme.dart';
import 'package:commands/widgets/connection_tree.dart';
import 'package:commands/widgets/new_connection_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('detectDevice', () {
    test('from the server identification line', () {
      expect(detectDevice(serverVersion: 'SSH-2.0-Cisco-1.25'), DeviceKind.cisco);
      expect(detectDevice(serverVersion: 'SSH-2.0-HUAWEI-1.5'), DeviceKind.huawei);
      expect(detectDevice(serverVersion: 'SSH-2.0-OpenSSH_for_Windows_8.1'), DeviceKind.windows);
      expect(detectDevice(serverVersion: 'SSH-2.0-OpenSSH_9.6'), isNull);
    });

    test('from what the device prints after login', () {
      expect(
        detectDevice(output: 'The time and date of this login have been sent to the system logs.\r\n\r\n'
            'VMware offers supported, powerful system administration tools.\r\n[root@host:~] '),
        DeviceKind.vmware,
      );
      expect(
        detectDevice(output: 'Last login: Mon Oct 27 10:00:00 2026\r\n'
            'Number of failed attempts since last successful login: 0\r\n\r\nadmin@FW-01> '),
        DeviceKind.paloalto,
      );
      expect(detectDevice(output: 'Version: FortiGate-60F v7.2.5,build1517\r\n'), DeviceKind.fortinet);
      // No banner, a random identification line: the prompt or FortiOS's errors.
      expect(detectDeviceKind(serverVersion: 'SSH-2.0-xYz12AbC', output: '\r\nFGT60FTK00000000 # '),
          (kind: DeviceKind.fortinet, certain: true));
      expect(detectDeviceKind(output: '\r\nFW-01 (root) # '), (kind: DeviceKind.fortinet, certain: false));
      expect(detectDeviceKind(output: r'FW-01 $ '), (kind: DeviceKind.fortinet, certain: false));
      expect(detectDevice(output: 'FW-01 # foo\r\nUnknown action 0\r\nFW-01 # '), DeviceKind.fortinet);
      expect(detectDevice(output: 'command parse error before \'x\'\r\nCommand fail. Return code -61\r\n'),
          DeviceKind.fortinet);
      // Prompts of other makers stay theirs.
      expect(detectDevice(output: 'SW-01# '), isNull);
      expect(detectDevice(output: '(Aruba7010) # '), isNull);
      expect(
        detectDevice(output: 'Info: The max number of VTY users is 10, and the number\r\n'
            '      of current VTY users on line is 1.\r\n<SW-01>'),
        DeviceKind.huawei,
      );
      expect(detectDevice(output: 'ArubaOS-CX\r\n(c) Copyright Hewlett Packard Enterprise\r\nSW-01# '), DeviceKind.aruba);
      expect(detectDevice(output: 'Cisco IOS Software, C2960X Software\r\nSW-01>'), DeviceKind.cisco);
      expect(detectDevice(output: 'Welcome to Ubuntu 22.04.3 LTS (GNU/Linux 5.15.0 x86_64)\r\n', settled: true), DeviceKind.linux);
      expect(detectDevice(output: 'Microsoft Windows [Version 10.0.20348.2340]\r\n'), DeviceKind.windows);
    });

    test('an HP 5406R switch banner is HPE before the key prompt', () {
      const banner = 'Please register your products now at: www.hpe.com/networking/register\r\n'
          'HP J9850A Switch 5406Rzl2\r\n'
          'Software revision KB.16.11.0029\r\n'
          '(C) Copyright 2026 Hewlett Packard Enterprise Development LP\r\n'
          'Press any key to continue';
      expect(detectDevice(output: banner), DeviceKind.hpe);
      expect(detectDevice(output: 'Hewlett Packard Enterprise Development LP'), isNull);
    });

    test('HPE networking support banner identifies a switch without a model line', () {
      const legal = '(C) Copyright 2017-2026 Hewlett Packard Enterprise Development LP\r\n'
          'Confidential computer software. License found at\r\n'
          'https://www.hpe.com/software/SWLicensing.\r\n';
      const support = 'Please register your products now at: https://networkingsupport.hpe.com';
      expect(detectDevice(output: legal), isNull);
      expect(detectDevice(output: '$legal$support'), DeviceKind.hpe);
      expect(detectDevice(output: 'ArubaOS-CX\r\n$support'), DeviceKind.aruba);
    });

    test('a coloured bash prompt is Linux; a bare ESXi prompt is not', () {
      expect(
        detectDevice(output: '\x1B[01;32muser@host\x1B[00m:\x1B[01;34m~\x1B[00m\$ '),
        DeviceKind.linux,
      );
      expect(detectDevice(output: '[root@host:~] '), isNull);
    });

    test('an appliance banner beats the Linux signs it also prints', () {
      expect(
        detectDevice(output: 'VMware vCenter Server 8.0\r\nroot@vcsa:~# '),
        DeviceKind.vmware,
      );
    });

    test('a Debian/Ubuntu version line alone counts only once settled', () {
      const v = 'SSH-2.0-OpenSSH_8.9p1 Ubuntu-3ubuntu0.6';
      expect(detectDevice(serverVersion: v), isNull);
      expect(detectDevice(serverVersion: v, settled: true), DeviceKind.linux);
      expect(detectDevice(serverVersion: v, output: 'VMware vCenter Server', settled: true), DeviceKind.vmware);
    });

    test('a Debian login banner waits for a delayed appliance banner', () {
      const debian = 'Debian GNU/Linux 9\r\n'
          'Linux DEVICE-01 4.9.210 #1 SMP Debian 4.9.210-1+deb9u1 x86_64\r\n';
      expect(detectDevice(output: debian), isNull);
      expect(detectDevice(output: debian, settled: true), DeviceKind.linux);
      expect(detectDevice(output: '$debian\r\nDell EMC Networking Operating System (OS10)\r\n'), DeviceKind.dell);
      expect(detectDevice(output: '$debian\r\nDell EMC Network Operating System (OS10)\r\n', settled: true), DeviceKind.dell);
      expect(detectDevice(output: 'Copyright (c) by Dell Inc.\r\n'), isNull);
    });

    test('Dell N-series show output identifies the switch', () {
      const system = 'DEVICE-01>show system\r\n'
          'System Description: Dell EMC Networking Switch\r\n'
          'System Model ID: N1148P-ON\r\n'
          'Machine Type: Dell EMC Networking N1148P-ON\r\n';
      const version = 'DEVICE-02>show version\r\n'
          'Machine Description............... Dell EMC Networking Switch\r\n'
          'System Model ID................... N1148P-ON\r\n'
          'Machine Type...................... Dell EMC Networking N1148P-ON\r\n';
      expect(detectDevice(output: system), DeviceKind.dell);
      expect(detectDevice(output: version), DeviceKind.dell);
      expect(detectDevice(output: 'Machine Type...................... Dell EMC Networking N1148P-ON\r\n'), DeviceKind.dell);
      expect(detectDevice(output: 'System Model ID: N1148P-ON\r\n'), isNull);
    });
  });

  test('a Dell banner upgrades Linux even after the settle timer', () {
    final session = PtySessionController(host: '192.0.2.10', port: 22, startImmediately: false);
    addTearDown(session.dispose);
    final detected = <DeviceKind>[];
    session.onDeviceDetected = detected.add;

    session.debugWatchDevice('Debian GNU/Linux 9\r\n', start: true);
    expect(detected, isEmpty);
    session.debugWatchDevice('', settled: true);
    expect(detected, [DeviceKind.linux]);
    session.debugWatchDevice('Dell EMC Network Operating System (OS10)\r\n');
    expect(detected, [DeviceKind.linux, DeviceKind.dell]);
    session.debugWatchDevice('DEVICE-01# ');
    expect(detected, [DeviceKind.linux, DeviceKind.dell]);
  });

  test('Dell N-series: the head of show running-config names it, with or without EMC', () {
    const run = 'DEVICE-01#show run\r\n\r\n!Current Configuration:\r\n'
        '!System Description "Dell EMC Networking N3024, 6.0.0, Linux 3.0.0"\r\n'
        '!System Software Version 6.0.0\r\n';
    expect(detectDevice(output: run), DeviceKind.dell);
    expect(detectDevice(output: '!System Description "Dell Networking N2048, 6.0.0, Linux 3.0.0"\r\n'), DeviceKind.dell);
    expect(detectDevice(output: 'slot 1/0 1    ! Dell EMC Networking N3024\r\n'), DeviceKind.dell);
  });

  test('Dell OS10: the login banner, its words spaced out', () {
    const banner = '-*-*-*-*-*-*-*-*-*-*-*-*-*-*-*-*-\r\n'
        '-*        Dell EMC  Network Operating System (OS10)        *-\r\n'
        '-*-*-*-*-*-*-*-*-*-*-*-*-*-*-*-*-\r\n';
    expect(detectDeviceKind(output: banner), (kind: DeviceKind.dell, certain: true));
  });

  test('IOS-style config lines are only a guess: Dell N-series prints them too', () {
    const lines = 'interface Gi1/0/1\r\nswitchport access vlan 10\r\nspanning-tree portfast\r\n';
    expect(detectDeviceKind(output: lines), (kind: DeviceKind.cisco, certain: false));
    expect(detectDeviceKind(output: '$lines!System Description "Dell EMC Networking N3024, 6.0.0"\r\n'),
        (kind: DeviceKind.dell, certain: true));
    expect(detectDeviceKind(output: 'Cisco IOS Software, C2960X Software\r\n'), (kind: DeviceKind.cisco, certain: true));
  });

  test('a session first taken for a Cisco by its config lines is set right when Dell names itself', () {
    final session = PtySessionController(host: '192.0.2.10', port: 22, startImmediately: false);
    addTearDown(session.dispose);
    final detected = <DeviceKind>[];
    session.onDeviceDetected = detected.add;

    session.debugWatchDevice('DEVICE-01#', start: true);
    session.debugWatchDevice('interface Gi1/0/1\r\nswitchport access vlan 10\r\n');
    expect(detected, [DeviceKind.cisco]);
    session.debugWatchDevice('!System Description "Dell EMC Networking N3024, 6.0.0"\r\n');
    expect(detected, [DeviceKind.cisco, DeviceKind.dell]);
    session.debugWatchDevice('Cisco IOS Software\r\n');
    expect(detected, [DeviceKind.cisco, DeviceKind.dell], reason: 'certain: no longer listening');
  });

  group('a Cisco that names no maker on login', () {
    const plainBanner = 'Authorized access only.\r\nswitch-01#';

    test('stays unknown until it prints something of its own', () {
      expect(detectDevice(serverVersion: 'SSH-2.0-Generic_1.0', output: plainBanner), isNull);
    });

    test('is known from its running config', () {
      const config = '$plainBanner show running-config interface GigabitEthernet2/0/34\r\n'
          'interface GigabitEthernet2/0/34\r\n'
          ' switchport access vlan 40\r\n'
          ' spanning-tree portfast\r\n';
      expect(detectDevice(serverVersion: 'SSH-2.0-Generic_1.0', output: config), DeviceKind.cisco);
    });

    test('is known from a smartport macro line', () {
      expect(detectDevice(output: ' macro auto smartport type ip_phone_desktop\r\n'), DeviceKind.cisco);
    });

    test('is known from an IOS error', () {
      expect(detectDevice(output: "% Invalid input detected at '^' marker.\r\n"), DeviceKind.cisco);
    });

    test('whatever the case of the identification line', () {
      expect(detectDevice(serverVersion: 'SSH-2.0-CISCO_WLC'), DeviceKind.cisco);
    });
  });

  test('a Cisco Business switch is known from show inventory', () {
    const inventory = 'switch-01#show inventory\r\n\r\n'
        'NAME: "1"   DESCR: "CBS350-24XS 24-Port 10G SFP+ Stackable Managed Switch"\r\n'
        'PID: CBS350-24XS   VID: V02   SN: <SERIAL>\r\n';
    expect(detectDevice(output: inventory), DeviceKind.cisco);
    expect(detectDevice(output: 'PID: WS-C2960X-48FPD-L , VID: V05  , SN: <SERIAL>\r\n'), DeviceKind.cisco);
    expect(detectDevice(output: ' DESCR: "Cisco SFP-10GBase-SR"\r\n'), DeviceKind.cisco);
    expect(detectDevice(output: 'Model: C9200L-24P-4G\r\n'), DeviceKind.cisco);
  });

  test('a Huawei interface config is not taken for a Cisco', () {
    const huawei = 'interface GigabitEthernet0/0/1\r\n port default vlan 40\r\n';
    expect(detectDevice(output: huawei), isNot(DeviceKind.cisco));
  });

  test('a slow server still gets its identification line read', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((s) {
      Future<void>.delayed(const Duration(milliseconds: 2500), () => s.add('SSH-2.0-Slow_1.0\r\n'.codeUnits));
    });
    final socket = await Socket.connect(InternetAddress.loopbackIPv4, server.port);
    final line = await PtySessionController.readIdentification(socket);
    socket.destroy();
    await server.close();
    expect(line, 'SSH-2.0-Slow_1.0');
  });

  test('the identification line is read without sending anything', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final received = <int>[];
    server.listen((s) {
      s.listen(received.addAll, onError: (_) {});
      s.add('SSH-2.0-Test_1.0\r\n'.codeUnits);
    });
    final socket = await Socket.connect(InternetAddress.loopbackIPv4, server.port);
    final line = await PtySessionController.readIdentification(socket);
    socket.destroy();
    await server.close();
    expect(line, 'SSH-2.0-Test_1.0');
    expect(received, isEmpty);
  });

  test('a server that says nothing gives an empty line, not a hang', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final held = <Socket>[];
    server.listen(held.add);
    final socket = await Socket.connect(InternetAddress.loopbackIPv4, server.port);
    final line = await PtySessionController.readIdentification(socket).timeout(const Duration(seconds: 8));
    socket.destroy();
    for (final s in held) {
      s.destroy();
    }
    await server.close();
    expect(line, '');
  });

  test('the device is saved with the connection', () {
    final c = SavedConnection(name: 'DEVICE-01', host: '192.0.2.10', device: DeviceKind.paloalto);
    final back = SavedConnection.fromJson(c.toJson());
    expect(back.device, DeviceKind.paloalto);
    expect(back.deviceManual, isFalse);
    expect(SavedConnection.fromJson(SavedConnection(name: 'x', host: '192.0.2.1').toJson()).device, isNull);
    final hpe = SavedConnection(name: 'DEVICE-02', host: '192.0.2.11', device: DeviceKind.hpe);
    expect(SavedConnection.fromJson(hpe.toJson()).device, DeviceKind.hpe);
    final dell = SavedConnection(name: 'DEVICE-03', host: '192.0.2.12', device: DeviceKind.dell);
    expect(SavedConnection.fromJson(dell.toJson()).device, DeviceKind.dell);
  });

  testWidgets('the list shows the logo; RDP is always Windows', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final app = AppState();
    await tester.pump();
    app.connections.addAll([
      SavedConnection(name: 'DEVICE-01', host: '192.0.2.10', device: DeviceKind.paloalto),
      SavedConnection(name: 'DEVICE-02', host: '192.0.2.11', port: 3389, protocol: ConnectionProtocol.rdp),
      SavedConnection(name: 'DEVICE-03', host: '192.0.2.12'),
      SavedConnection(name: 'DEVICE-04', host: '192.0.2.13', device: DeviceKind.hpe),
      SavedConnection(name: 'DEVICE-05', host: '192.0.2.14', device: DeviceKind.dell),
    ]);
    await tester.pumpWidget(ChangeNotifierProvider.value(
      value: app,
      child: const MaterialApp(home: Scaffold(body: SizedBox(width: 300, height: 400, child: ConnectionTree()))),
    ));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('device-paloalto')), findsOneWidget);
    expect(find.byKey(const ValueKey('device-windows')), findsOneWidget);
    expect(find.byKey(const ValueKey('device-hpe')), findsOneWidget);
    expect(find.byKey(const ValueKey('device-dell')), findsOneWidget);
    expect(find.byIcon(Icons.terminal), findsOneWidget, reason: 'unknown devices keep the plain icon');
  });

  Future<AppState> openEdit(WidgetTester tester, SavedConnection conn) async {
    tester.view.physicalSize = const Size(1000, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    final app = AppState();
    await tester.pump();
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
    return app;
  }

  Future<void> save(WidgetTester tester) async {
    await tester.tap(find.widgetWithText(OutlinedButton, 'Save'));
    await tester.pumpAndSettle();
  }

  testWidgets('editing keeps a detected device', (tester) async {
    final app = await openEdit(tester, SavedConnection(name: 'DEVICE-01', host: '192.0.2.10', device: DeviceKind.cisco));
    expect(find.text('Automatic (Cisco)'), findsOneWidget);
    await save(tester);
    expect(app.connections.single.device, DeviceKind.cisco);
    expect(app.connections.single.deviceManual, isFalse);
  });

  testWidgets('a device picked by hand sticks', (tester) async {
    final app = await openEdit(tester, SavedConnection(name: 'DEVICE-01', host: '192.0.2.10'));
    await tester.tap(find.byKey(const ValueKey('device-field')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('HPE').last);
    await tester.pumpAndSettle();
    await save(tester);
    expect(app.connections.single.device, DeviceKind.hpe);
    expect(app.connections.single.deviceManual, isTrue);
  });

  testWidgets('detection updates a connection but never a hand-picked one', (tester) async {
    SharedPreferences.setMockInitialValues({});
    PtySessionController.checkReachability = false;
    addTearDown(() => PtySessionController.checkReachability = true);
    final app = AppState();
    await tester.pump();
    final auto = SavedConnection(name: 'DEVICE-01', host: '192.0.2.10', username: 'u');
    final manual = SavedConnection(
      name: 'DEVICE-02',
      host: '192.0.2.11',
      username: 'u',
      device: DeviceKind.aruba,
      deviceManual: true,
    );
    app.connections.addAll([auto, manual]);
    await app.openConnection(auto);
    await app.openConnection(manual);
    for (final t in app.tabs) {
      (t.controller as PtySessionController).onDeviceDetected!(DeviceKind.linux);
    }
    await tester.pump();
    expect(auto.device, DeviceKind.linux);
    expect(manual.device, DeviceKind.aruba);
    for (final t in app.tabs) {
      t.controller.dispose();
    }
    await tester.pump(const Duration(seconds: 1));
  });
}
