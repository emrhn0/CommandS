import 'dart:io';

import 'package:commands/providers/app_state.dart';
import 'package:commands/services/serial_session.dart';
import 'package:commands/widgets/quick_connect_bar.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _SerialApp extends AppState {
  final opened = <(String, int)>[];

  @override
  void openSerial({required String port, int baud = SerialSessionController.defaultBaud}) {
    opened.add((port, baud));
  }
}

void main() {
  tearDown(() => QuickConnectBar.listPorts = listSerialPorts);
  _builtInPorts();

  testWidgets('a plugged-in serial cable is offered without typing its port', (tester) async {
    SharedPreferences.setMockInitialValues({});
    var ports = <String>['COM1'];
    QuickConnectBar.listPorts = () => ports;
    final app = _SerialApp();
    await tester.pumpWidget(ChangeNotifierProvider<AppState>.value(
      value: app,
      child: const MaterialApp(home: Scaffold(body: QuickConnectBar())),
    ));
    await tester.pump();
    final input = find.byType(TextField);
    expect(tester.widget<TextField>(input).controller!.text, '1');
    expect(find.byKey(const ValueKey('serial-port-COM1')), findsOneWidget);
    // The protocol picker keeps its name; the speed sits inside the port field.
    expect(find.text(QuickProtocol.serial.label), findsOneWidget);
    expect(find.descendant(of: input, matching: find.byTooltip('Speed')), findsOneWidget);

    // Something typed is never overwritten.
    await tester.enterText(input, '7:115200');
    ports = ['COM1', 'COM4'];
    await tester.pump(const Duration(seconds: 2));
    expect(tester.widget<TextField>(input).controller!.text, '7:115200');

    // Clicking a port connects to it, keeping the speed typed.
    await tester.tap(find.byKey(const ValueKey('serial-port-COM4')));
    await tester.pump();
    expect(app.opened, [('COM4', 115200)]);

    // Unplugged, then a new cable: it shows up and is filled in.
    ports = ['COM1'];
    await tester.pump(const Duration(seconds: 2));
    expect(find.byKey(const ValueKey('serial-port-COM4')), findsNothing);
    ports = ['COM1', 'COM9'];
    await tester.pump(const Duration(seconds: 2));
    expect(tester.widget<TextField>(input).controller!.text, '9');

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('the speed picked beside the port is used unless one is typed', (tester) async {
    SharedPreferences.setMockInitialValues({});
    QuickConnectBar.listPorts = () => const [];
    final app = _SerialApp();
    await tester.pumpWidget(ChangeNotifierProvider<AppState>.value(
      value: app,
      child: const MaterialApp(home: Scaffold(body: QuickConnectBar())),
    ));
    await tester.tap(find.byTooltip('Speed'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('115200').last);
    await tester.pumpAndSettle();
    final input = find.byType(TextField);
    await tester.enterText(input, '3');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    await tester.enterText(input, '4:9600');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(app.opened, [('COM3', 115200), ('COM4', 9600)]);
    await tester.pumpWidget(const SizedBox());
  });

  test("a Mac's own ports are not offered as cables", () {
    expect(isCableSerialName('tty.usbserial-120'), isTrue);
    expect(isCableSerialName('tty.usbmodem14101'), isTrue);
    for (final own in ['tty.wlan-debug', 'tty.debug-console', 'tty.Bluetooth-Incoming-Port', 'cu.usbserial-120']) {
      expect(isCableSerialName(own), isFalse, reason: own);
    }
  });

  test('the ports this computer has are listed in COM order', () {
    final ports = listSerialPorts();
    final numbers = [for (final p in ports) int.parse(p.substring(3))];
    expect(numbers, [...numbers]..sort());
  }, skip: !Platform.isWindows);
}

void _builtInPorts() {
  test('ports the computer keeps for itself are not offered', () {
    expect(isBuiltInSerialPort('Intel(R) Active Management Technology - SOL (COM3)'), isTrue);
    expect(isBuiltInSerialPort('Standard Serial over Bluetooth link (COM6)'), isTrue);
    expect(isBuiltInSerialPort('USB-SERIAL CH340 (COM5)'), isFalse);
    expect(isBuiltInSerialPort('Silicon Labs CP210x USB to UART Bridge (COM7)'), isFalse);
    expect(isBuiltInSerialPort('Communications Port (COM1)'), isFalse);
  });
}
