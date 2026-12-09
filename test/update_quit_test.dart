import 'package:commands/services/update_service.dart';
import 'package:commands/widgets/update_dialog.dart';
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
  tearDown(() {
    handOverUpdate = realHandOver;
    quitForUpdate = realQuit;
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
}
