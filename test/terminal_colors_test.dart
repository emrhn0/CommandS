import 'dart:async';

import 'package:commands/models/models.dart';
import 'package:commands/providers/app_state.dart';
import 'package:commands/screens/settings_screen.dart';
import 'package:commands/services/app_terminal.dart';
import 'package:commands/services/pty_session.dart';
import 'package:commands/services/terminal_colors.dart';
import 'package:commands/widgets/terminal_color_layer.dart';
import 'package:commands/widgets/terminal_colors_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xterm/xterm.dart';

const _device = DeviceKind.paloalto;
const _prompt = TerminalColorRule(_device, r'^[\w.-]+@[\w.-]+[>#]', 0xff00ccaa);
const _errors = TerminalColorRule(_device, r'\berror\b', 0xffff0044, caseSensitive: false);
// The rule editor's first field; the Settings page behind it has fields too.
final _regexField = find.descendant(of: find.byType(Dialog), matching: find.byType(TextField)).first;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('rules keep priority, switches and case per device across restarts', () async {
    SharedPreferences.setMockInitialValues({});
    final app = AppState();
    await app.ready;
    await app.setColorRules(_device, [_errors.toggle(), _prompt]);
    await app.setColorRules(DeviceKind.dell, [const TerminalColorRule(DeviceKind.dell, 'up', 0xff00cc00)]);
    final again = AppState();
    await again.ready;
    expect(again.colorRulesFor(_device).map((r) => r.encode()), [_errors.toggle().encode(), _prompt.encode()]);
    expect(again.colorRulesFor(DeviceKind.dell).single.pattern, 'up');
    expect(again.colorRulesFor(DeviceKind.linux), isEmpty);
  });

  test('malformed settings and invalid regexes cannot break other rules', () {
    expect(const TerminalColorRule(_device, '[', 0).valid, isFalse);
    expect(const TerminalColorRule(_device, '', 0).valid, isFalse);
    final rules = TerminalColorRule.decode(['{', '{"device":"other","pattern":"x","color":0}', _prompt.encode()]);
    expect(rules.single.pattern, _prompt.pattern);
  });

  test('manual device selection wins over detection, quick sessions use the detected device', () async {
    SharedPreferences.setMockInitialValues({});
    final app = AppState();
    await app.ready;
    final session = PtySessionController(host: '192.0.2.10', port: 22, startImmediately: false)
      ..device = DeviceKind.linux;
    addTearDown(session.dispose);
    final conn = SavedConnection(name: 'DEVICE-01', host: session.host, device: _device, deviceManual: true);
    app.connections.add(conn);
    final tab = OpenTab(id: 'sample', controller: session, connectionId: conn.id);
    await app.setColorRules(_device, [_prompt, _errors.toggle()]);
    expect(app.activeColorRules(tab), [_prompt]);
    tab.connectionId = null;
    expect(app.activeColorRules(tab), isEmpty);
    session.device = _device;
    expect(app.activeColorRules(tab), [_prompt]);
  });

  test('matches fragmented prompts after ANSI parsing and restores original colors', () async {
    final terminal = AppTerminal()..write('\x1b[31moperator@DE');
    terminal.write('VICE-01#\x1b[0m Error error');
    final line = terminal.buffer.lines[0];
    final original = line.getForeground(0);
    final text = line.getText();
    final done = Completer<void>();
    final worker = ColorMatcher([
      _prompt,
      _errors,
      const TerminalColorRule(_device, 'DEVICE', 0xff123456),
      const TerminalColorRule(_device, r'^', 0),
      _prompt.toggle(),
    ], done.complete);
    addTearDown(worker.dispose);
    worker.match({text});
    await done.future.timeout(const Duration(seconds: 5));
    final ranges = worker.colors[text]!;
    expect(ranges, hasLength(4));
    terminal.colorLine(line, ranges);
    expect(line.getForeground(10), CellColor.rgb | 0x00ccaa);
    expect(line.getForeground(19), 0);
    expect(line.getForeground(20), CellColor.rgb | 0xff0044);
    expect(line.getText(), 'operator@DEVICE-01# Error error');
    terminal.write('!');
    expect(line.getForeground(10), original);
    expect(line.getForeground(20), 0);
    expect(line.getForeground(text.length), 0);
  });

  test('wide characters do not move matches and resize removes custom styles', () {
    final terminal = AppTerminal()..write('界abc');
    final line = terminal.buffer.lines[0];
    expect(AppTerminal.displayedLine(line), '界abc');
    terminal.colorLine(line, [(start: 1, end: 2, color: 0xff112233)]);
    expect(line.getForeground(2), CellColor.rgb | 0x112233);
    expect(line.getForeground(3), 0);
    terminal.resize(60, 12);
    expect(terminal.buffer.lines[0].getForeground(2), 0);
  });

  test('cursor motion leaves spaces between columns when matching', () {
    final terminal = AppTerminal()..write('abc\x1b[3Cxyz');
    final line = terminal.buffer.lines[0];
    expect(AppTerminal.displayedLine(line), 'abc   xyz');
    terminal.colorLine(line, [(start: 6, end: 9, color: 0xff112233)]);
    expect(line.getForeground(6), CellColor.rgb | 0x112233);
    expect(line.getForeground(3), 0);
  });

  test('expensive patterns are stopped without blocking terminal input', () async {
    final done = Completer<void>();
    final worker = ColorMatcher([const TerminalColorRule(_device, r'^(a+)+$', 0)], done.complete);
    addTearDown(worker.dispose);
    worker.match({'a' * 100 + '!'});
    await done.future.timeout(const Duration(seconds: 5));
    expect(worker.failed, isTrue);
  });

  testWidgets('changing rules recolors a mounted terminal and removing them restores it', (tester) async {
    final terminal = AppTerminal()..write('operator@DEVICE-01#');
    final key = GlobalKey<TerminalViewState>();
    final scroll = ScrollController();
    final layer = TerminalColorLayer(key, scroll);
    addTearDown(layer.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: TerminalView(terminal, key: key, scrollController: scroll),
      ),
    );
    await tester.runAsync(() async => layer.configure(terminal, [_prompt]));
    await tester.pump();
    for (var i = 0; i < 50 && terminal.buffer.lines[0].getForeground(0) == 0; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    expect(terminal.buffer.lines[0].getForeground(0), CellColor.rgb | 0x00ccaa);
    layer.configure(terminal, []);
    await tester.pump();
    expect(terminal.buffer.lines[0].getForeground(0), 0);
  });

  testWidgets('create, validate, edit, prioritize, disable and delete device rules', (tester) async {
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('window_manager'),
      (call) async => call.method.startsWith('is') ? false : null,
    );
    tester.view.physicalSize = const Size(1060, 2000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final app = AppState();
    await tester.pump();
    await app.setColorRules(_device, [_errors]);
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: app,
        child: const MaterialApp(home: SettingsScreen(initialPage: SettingsPage.terminalColors)),
      ),
    );
    await tester.pumpAndSettle();
    Future<void> tap(Finder finder) async {
      await tester.tap(finder);
      await tester.pumpAndSettle();
    }

    await tester.ensureVisible(find.text('Add rule'));
    await tap(find.text('Add rule'));
    await tester.enterText(_regexField, '[');
    await tester.pump();
    expect(find.text('Invalid regular expression'), findsOneWidget);
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Save')).onPressed, isNull);
    await tester.enterText(_regexField, _prompt.pattern);
    await tester.pump();
    await tap(find.text('Save'));
    expect(app.colorRulesFor(_device).last.pattern, _prompt.pattern);
    await tap(find.byTooltip('Move up').last);
    await tap(find.byTooltip('Edit').first);
    await tester.enterText(_regexField, 'DEVICE');
    await tester.pump();
    await tap(find.text('Save'));
    await tap(find.descendant(of: find.byType(TerminalColorsPanel), matching: find.byType(Switch)).first);
    expect(app.colorRulesFor(_device).first.pattern, 'DEVICE');
    expect(app.colorRulesFor(_device).first.enabled, isFalse);
    await tap(find.byTooltip('Delete').first);
    await tap(find.text('Delete'));
    expect(app.colorRulesFor(_device).single.pattern, _errors.pattern);
  });

  test('every template is valid and colors its own sample', () {
    for (final MapEntry(key: device, value: templates) in colorRuleTemplates.entries) {
      expect(templates.map((t) => t.title).toSet(), hasLength(templates.length), reason: '$device');
      for (final t in templates) {
        final rule = TerminalColorRule(device, t.pattern, t.color);
        expect(rule.valid, isTrue, reason: '$device ${t.title}');
        expect(rule.expression.hasMatch(t.sample), isTrue, reason: '$device ${t.title}');
      }
    }
  });

  test('config mode and the normal prompt never color each other', () {
    RegExp? of(DeviceKind d, String title) {
      final t = colorRuleTemplates[d]!.where((t) => t.title == title).firstOrNull;
      return t == null ? null : RegExp(t.pattern);
    }

    const normal = {
      DeviceKind.paloalto: ['admin@DEVICE-01> show system info'],
      DeviceKind.cisco: ['DEVICE-01# show running-config', 'DEVICE-01> enable'],
      DeviceKind.aruba: ['DEVICE-01# show running-config'],
      DeviceKind.hpe: ['<DEVICE-01> display version', 'DEVICE-01# show running-config'],
      DeviceKind.dell: ['DEVICE-01# show running-configuration'],
      DeviceKind.huawei: ['<DEVICE-01> display version'],
      DeviceKind.fortinet: ['DEVICE-01 # get system status'],
      DeviceKind.linux: [r'user1@server-01:~$ ls'],
      DeviceKind.vmware: [r'[user1@DEVICE-01:~] ls'],
    };
    expect(colorRuleTemplates.keys.toSet(), normal.keys.toSet());
    for (final MapEntry(key: device, value: lines) in normal.entries) {
      final config = of(device, 'Config mode') ?? of(device, 'Root shell')!;
      final configSample = colorRuleTemplates[device]!.first.sample;
      final prompt = of(device, 'Normal prompt')!;
      for (final line in lines) {
        expect(config.hasMatch(line), isFalse, reason: '$device: $line');
        expect(prompt.firstMatch(line)?.start, 0, reason: '$device: $line');
      }
      expect(prompt.hasMatch(configSample), isFalse, reason: '$device: $configSample');
    }
    expect(of(DeviceKind.paloalto, 'Config mode')!.firstMatch('admin@DEVICE-01(active)# show')![0], 'admin@DEVICE-01(active)');
    expect(of(DeviceKind.cisco, 'Config mode')!.firstMatch('DEVICE-01(config-if)# shutdown')![0], 'DEVICE-01(config-if)');
    // Huawei: a view with uncommitted changes is told apart from a clean one.
    const pending = '[*DEVICE-01] commit';
    expect(of(DeviceKind.huawei, 'Config mode')!.hasMatch(pending), isFalse);
    expect(of(DeviceKind.huawei, 'Uncommitted changes')!.hasMatch(pending), isTrue);
  });

  test('address, interface and traffic templates match what they say', () {
    List<String> all(DeviceKind d, String title, String line) => RegExp(
      colorRuleTemplates[d]!.firstWhere((t) => t.title == title).pattern,
    ).allMatches(line).map((m) => m[0]!).toList();

    expect(all(DeviceKind.cisco, 'IP addresses', 'ip address 192.0.2.10 255.255.255.0'), ['192.0.2.10', '255.255.255.0']);
    expect(all(DeviceKind.cisco, 'IP addresses', 'route 198.51.100.0/24 via 999.1.1.1'), ['198.51.100.0/24']);
    expect(all(DeviceKind.cisco, 'MAC addresses', '0000.5e00.5301 00:00:5e:00:53:02 0000-5e00-5303 0000.5e00-5304'), [
      '0000.5e00.5301',
      '00:00:5e:00:53:02',
      '0000-5e00-5303',
    ]);
    expect(all(DeviceKind.cisco, 'Interface names', 'Gi1/0/1 Port-channel10 Vlan20 Te1/1/1.100 Total 5'), [
      'Gi1/0/1',
      'Port-channel10',
      'Vlan20',
      'Te1/1/1.100',
    ]);
    expect(all(DeviceKind.paloalto, 'Interface names', 'ethernet1/1.100 ae2 tunnel.3'), ['ethernet1/1.100', 'ae2', 'tunnel.3']);
    expect(all(DeviceKind.huawei, 'Interface names', '10GE1/0/1 Eth-Trunk1 Vlanif10'), ['10GE1/0/1', 'Eth-Trunk1', 'Vlanif10']);
    expect(all(DeviceKind.fortinet, 'Interface names', 'port1 wan2 support'), ['port1', 'wan2']);
    expect(all(DeviceKind.linux, 'Interface names', 'eth0 ens192 enable bond0'), ['eth0', 'ens192', 'bond0']);
    expect(all(DeviceKind.fortinet, 'Allowed traffic', 'set action accept'), ['accept']);
    expect(all(DeviceKind.paloalto, 'Blocked traffic', 'action reset-both; dropped'), ['reset-both']);
    expect(all(DeviceKind.cisco, 'Errors', "% Invalid input detected at '^' marker."), hasLength(1));
    expect(all(DeviceKind.cisco, 'Errors', 'interface errors 0'), isEmpty);
  });

  testWidgets('a template opens the rule editor filled in and is marked once added', (tester) async {
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('window_manager'),
      (call) async => call.method.startsWith('is') ? false : null,
    );
    tester.view.physicalSize = const Size(1060, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final app = AppState();
    await tester.pump();
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: app,
        child: const MaterialApp(home: SettingsScreen(initialPage: SettingsPage.terminalColors)),
      ),
    );
    await tester.pumpAndSettle();
    final template = colorRuleTemplates[_device]!.first;
    final card = find.byKey(ValueKey('color-template-${template.title}'));
    await tester.ensureVisible(card);
    await tester.pumpAndSettle();
    await tester.tap(card);
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(_regexField).controller!.text, template.pattern);
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    final added = app.colorRulesFor(_device).single;
    expect((added.pattern, added.color), (template.pattern, template.color));
    expect(find.descendant(of: card, matching: find.text('Added')), findsOneWidget);
  });
}
