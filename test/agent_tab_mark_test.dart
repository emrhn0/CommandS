import 'package:commands/models/models.dart';
import 'package:commands/providers/app_state.dart';
import 'package:commands/services/mcp_server.dart';
import 'package:commands/services/pty_session.dart';
import 'package:commands/widgets/terminal_tabs.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('the AI outline keeps the folder stripe and the badge follows the active agent session', (tester) async {
    SharedPreferences.setMockInitialValues({});
    PtySessionController.checkReachability = false;
    addTearDown(() => PtySessionController.checkReachability = true);
    final app = AppState();
    await tester.pump();
    const folderColor = Color(0xFFE6B94A);
    app.folders = [ConnectionFolder(id: 'f1', name: 'CUSTOMER-A', color: 0xFFE6B94A)];
    app.connections = [SavedConnection(id: 'c1', name: 'DEVICE-01', host: '192.0.2.10', folderId: 'f1')];
    final gateway = AppMcpGateway(app);
    await tester.runAsync(gateway.load);
    await tester.runAsync(() => gateway.setAllowed('c1', true));
    final server = McpServer(gateway);

    await tester.binding.setSurfaceSize(const Size(1000, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider.value(value: app),
        ChangeNotifierProvider<McpServer>.value(value: server),
      ],
      child: const MaterialApp(home: Scaffold(body: TerminalTabsArea())),
    ));

    await tester.runAsync(() => app.openConnection(app.connections.first));
    await tester.pump(const Duration(milliseconds: 50));
    final own = app.tabs.single.id;
    final mark = find.byKey(const ValueKey('session-agent-mark'));
    final outline = find.byKey(const ValueKey('tab-agent-outline'));
    final robot = find.byKey(const ValueKey('tab-agent-mark'));
    expect(mark, findsNothing);
    expect(outline, findsNothing);
    expect(robot, findsNothing);

    final session = await tester.runAsync(() => gateway.openConnection('DEVICE-01'));
    await tester.pump(const Duration(milliseconds: 50));
    final agentTab = find.byKey(ValueKey('tab-$session'));
    expect(mark, findsOneWidget);
    expect(find.text('AI'), findsOneWidget);
    final total = find.byKey(const Key('session-status-total'));
    expect(tester.getRect(mark).left, greaterThan(tester.getRect(total).right));
    expect(
      find.ancestor(of: mark, matching: find.byType(SessionStatusBar)),
      findsOneWidget,
    );
    expect(find.descendant(of: agentTab, matching: find.text('AI')), findsNothing);
    expect(find.descendant(of: agentTab, matching: outline), findsOneWidget);
    // The tab itself says an agent works in it, not only the status bar.
    expect(find.descendant(of: agentTab, matching: robot), findsOneWidget);
    expect(find.descendant(of: find.byKey(ValueKey('tab-$own')), matching: robot), findsNothing);
    final stripe = find.descendant(of: agentTab, matching: find.byKey(const ValueKey('tab-underline')));
    expect(tester.widget<Container>(stripe).color, folderColor);
    final accent = Theme.of(tester.element(mark)).colorScheme.primary;
    final border = (tester.widget<DecoratedBox>(outline).decoration as BoxDecoration).border as Border;
    expect(border.top.color, accent.withValues(alpha: 0.75));
    expect(border.top.width, 1.5);

    await tester.tap(find.byKey(ValueKey('tab-$own')));
    await tester.pump();
    expect(mark, findsNothing);
    expect(outline, findsOneWidget);
    expect(find.descendant(of: find.byKey(ValueKey('tab-$own')), matching: outline), findsNothing);

    await tester.tap(agentTab);
    await tester.pump();
    expect(mark, findsOneWidget);
    gateway.close();
    await tester.pump();
    expect(mark, findsNothing);
    expect(outline, findsNothing);
    expect(robot, findsNothing);

    await tester.pumpWidget(const SizedBox());
    gateway.close();
    for (final t in app.tabs) {
      t.controller.dispose();
    }
    await tester.pump(const Duration(seconds: 1));
  });
}
