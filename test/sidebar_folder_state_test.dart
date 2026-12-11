import 'dart:async';
import 'dart:convert';

import 'package:commands/models/models.dart';
import 'package:commands/providers/app_state.dart';
import 'package:commands/screens/home_screen.dart';
import 'package:commands/theme/app_theme.dart';
import 'package:commands/widgets/connection_tree.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('sidebar restores the live scroll position after reopening', (tester) async {
    SharedPreferences.setMockInitialValues({
      'commands.connections': jsonEncode([
        for (var i = 1; i <= 60; i++)
          SavedConnection(name: 'DEVICE-${i.toString().padLeft(2, '0')}', host: '192.0.2.$i').toJson(),
      ]),
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('window_manager'),
      (call) async => call.method == 'isMaximized' ? false : null,
    );
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1000, 640);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ChangeNotifierProvider(
      create: (_) => AppState(),
      child: MaterialApp(theme: AppTheme.light(), home: const HomeScreen()),
    ));
    await tester.pumpAndSettle();

    final treeScroll = find.descendant(
      of: find.byType(ConnectionTree),
      matching: find.byWidgetPredicate((widget) => widget is Scrollable && widget.axisDirection == AxisDirection.down),
    );
    ScrollPosition position() => tester.state<ScrollableState>(treeScroll).position;
    unawaited(position().animateTo(500, duration: const Duration(seconds: 1), curve: Curves.linear));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    final previousOffset = position().pixels;
    expect(previousOffset, closeTo(250, 0.01));

    final toggle = find.byKey(const Key('sidebar-toggle'));
    await tester.tap(toggle);
    await tester.pump();
    expect(treeScroll, findsNothing);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(position().pixels, closeTo(previousOffset, 0.01));
  });

  testWidgets('sidebar remembers folder expansion after hiding and restarting', (tester) async {
    final customer = ConnectionFolder(id: 'customer-a', name: 'CUSTOMER-A');
    final site = ConnectionFolder(id: 'site-1', name: 'SITE-1', parentId: customer.id);
    final device = SavedConnection(name: 'DEVICE-01', host: '192.0.2.10', folderId: site.id);
    SharedPreferences.setMockInitialValues({
      'commands.folders': jsonEncode([customer.toJson(), site.toJson()]),
      'commands.connections': jsonEncode([device.toJson()]),
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('window_manager'),
      (call) async => call.method == 'isMaximized' ? false : null,
    );
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1000, 640);
    addTearDown(tester.view.reset);

    Future<void> startApp() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(ChangeNotifierProvider(
        create: (_) => AppState(),
        child: MaterialApp(theme: AppTheme.light(), home: const HomeScreen()),
      ));
      await tester.pumpAndSettle();
    }

    Future<void> tap(Finder target) async {
      await tester.tap(target);
      await tester.pumpAndSettle();
    }

    final toggle = find.byKey(const Key('sidebar-toggle'));
    final chevrons = find.byIcon(Icons.chevron_right);
    final siteRow = find.text(site.name);
    final deviceRow = find.text(device.name);
    await startApp();
    expect(siteRow, findsNothing);
    await tap(chevrons.first);
    expect(siteRow, findsOneWidget);
    await tap(chevrons.at(1));
    expect(deviceRow, findsOneWidget);

    await tap(toggle);
    expect(siteRow, findsNothing);
    await tap(toggle);
    expect(deviceRow, findsOneWidget);

    await startApp();
    expect(deviceRow, findsOneWidget);
    await tap(chevrons.at(1));
    expect(deviceRow, findsNothing);

    await startApp();
    expect(siteRow, findsOneWidget);
    expect(deviceRow, findsNothing);
  });
}
