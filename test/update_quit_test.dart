import 'dart:async';

import 'package:commands/services/update_service.dart';
import 'package:commands/widgets/update_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const _release = UpdateInfo(
  version: 'v99.0.0',
  releaseUrl: 'https://example.com/release',
  notes: 'Something new',
  assetName: 'setup.exe',
  assetUrl: 'https://example.com/setup.exe',
  assetSize: 1,
  checksumsUrl: null,
  method: UpdateMethod.windowsInstaller,
);

void main() {
  final realHandOver = handOverUpdate;
  final realQuit = quitForUpdate;
  final realShown = installingShownFor;
  tearDown(() {
    handOverUpdate = realHandOver;
    quitForUpdate = realQuit;
    installingShownFor = realShown;
  });

  // An exit(0) here would end the test run itself: the old code did.
  test('a handed-over update quits through the window close, which takes RDP sessions down', () async {
    var quits = 0;
    handOverUpdate = (info, {onProgress}) async => null;
    quitForUpdate = () async => quits++;
    expect(await installUpdate(_release), isNull);
    expect(quits, 1);
  });

  test('a failed hand-over keeps the app and reports why', () async {
    var quits = 0;
    handOverUpdate = (info, {onProgress}) async => 'The download did not complete.';
    quitForUpdate = () async => quits++;
    expect(await installUpdate(_release), 'The download did not complete.');
    expect(quits, 0);
  });

  testWidgets('the update screen walks download, verify and install, then quits', (tester) async {
    var quits = 0;
    final handed = Completer<String?>();
    void Function(double?)? report;
    handOverUpdate = (info, {onProgress}) {
      report = onProgress;
      return handed.future;
    };
    quitForUpdate = () async => quits++;
    installingShownFor = Duration.zero;
    String stage() => tester.widget<Text>(find.byKey(const Key('update-screen-stage'))).data!;

    await tester.pumpWidget(const MaterialApp(home: UpdateScreen(info: _release)));
    report!(0.5);
    await tester.pump();
    expect(stage(), 'Downloading… 50%');
    report!(1);
    await tester.pump();
    expect(stage(), 'Verifying…');
    handed.complete(null);
    await tester.pump();
    expect(stage(), 'Installing…');
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump(const Duration(milliseconds: 1));
    expect(quits, 1);
  });

  testWidgets('a failed update closes the screen and hands back why', (tester) async {
    var quits = 0;
    handOverUpdate = (info, {onProgress}) async => 'The download did not complete.';
    quitForUpdate = () async => quits++;
    String? result = 'unset';
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => TextButton(
          onPressed: () async => result = await showUpdateProgress(context, _release),
          child: const Text('go'),
        ),
      ),
    ));
    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('update-screen')), findsNothing);
    expect(result, 'The download did not complete.');
    expect(quits, 0);
  });
}
