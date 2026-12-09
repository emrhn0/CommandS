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

  test('the ports this computer has are listed in COM order', () {
    final ports = listSerialPorts();
    final numbers = [for (final p in ports) int.parse(p.substring(3))];
    expect(numbers, [...numbers]..sort());
  }, skip: !Platform.isWindows);
}
