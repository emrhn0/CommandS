import 'dart:io';

import 'package:commands/services/update_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  // The installer started while the app was still closing, and Setup stopped
  // on "unable to automatically close all applications".
  test('the installer starts only after the app has exited, hidden', () async {
    final dir = await Directory.systemTemp.createTemp('commands_installer_wait_');
    addTearDown(() => dir.delete(recursive: true));
    final ran = File('${dir.path}\\ran.txt');
    final installer = File('${dir.path}\\setup.cmd');
    await installer.writeAsString('@echo %* > "%~dp0ran.txt"\r\n');
    final script = File('${dir.path}\\install.ps1');
    await script.writeAsString(UpdateService.windowsInstallerScript);

    // Stands in for the app: gone in about two seconds.
    final app = await Process.start('ping', ['-n', '3', '127.0.0.1']);
    var appExited = false;
    app.exitCode.then((_) => appExited = true);

    final result = await Process.run('powershell.exe', [
      '-NoProfile',
      '-ExecutionPolicy', 'Bypass',
      '-File', script.path,
      '-ProcessId', '${app.pid}',
      '-Installer', installer.path,
    ]);
    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(appExited, isTrue, reason: 'the script returned while the app still ran');
    for (var i = 0; i < 50 && !ran.existsSync(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(ran.readAsStringSync().trim(), '/VERYSILENT /CLOSEAPPLICATIONS /NORESTART /RELAUNCH');
  }, skip: !Platform.isWindows, timeout: const Timeout(Duration(seconds: 30)));
}
