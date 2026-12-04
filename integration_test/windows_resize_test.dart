import 'dart:ffi' hide Size;
import 'dart:io';

import 'package:commands/main.dart' as app;
import 'package:commands/screens/home_screen.dart';
import 'package:commands/services/backup_service.dart';
import 'package:commands/widgets/launch_splash.dart';
import 'package:commands/widgets/welcome_panel.dart';
import 'package:ffi/ffi.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:win32/win32.dart';
import 'package:window_manager/window_manager.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('Windows can size the main CommandS window below 900 by 600', (tester) async {
    SharedPreferences.setMockInitialValues({});
    BackupService.enabled = false;
    LaunchSplash.enabled = false;
    WelcomePanel.animate = false;
    app.main();
    final home = find.byType(HomeScreen);
    for (var frame = 0; frame < 100 && home.evaluate().isEmpty; frame++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(home, findsOneWidget);

    // Work with the test process, even if CommandS is open independently.
    final windowClass = 'FLUTTER_RUNNER_WIN32_WINDOW'.toNativeUtf16();
    final windowPid = calloc<Uint32>();
    final limit = calloc<MINMAXINFO>();
    addTearDown(() {
      calloc.free(windowClass);
      calloc.free(windowPid);
      calloc.free(limit);
    });
    var hwnd = 0;
    do {
      hwnd = FindWindowEx(0, hwnd, windowClass, nullptr);
      if (hwnd != 0) GetWindowThreadProcessId(hwnd, windowPid);
    } while (hwnd != 0 && windowPid.value != pid);
    expect(hwnd, isNot(0));

    SendMessage(hwnd, WM_GETMINMAXINFO, 0, limit.address);
    final scale = tester.view.devicePixelRatio;
    expect(limit.ref.ptMinTrackSize.x, lessThan(900 * scale));
    expect(limit.ref.ptMinTrackSize.y, lessThan(600 * scale));

    await windowManager.setSize(const Size(420, 280));
    await tester.pump(const Duration(milliseconds: 100));
    final actual = await windowManager.getSize();
    expect(actual.width, closeTo(420, 2));
    expect(actual.height, closeTo(280, 2));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  }, skip: !Platform.isWindows);
}
