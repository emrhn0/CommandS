import 'package:commands/services/login_watcher.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('recognizes split prompts and sends each credential once', () {
    final watcher = TelnetLoginWatcher(hasUsername: true, hasPassword: true);

    expect(watcher.feed('Password: '), isNull, reason: 'username has not been entered');
    expect(watcher.feed('\r\nWelcome\r\nUser'), isNull);
    expect(watcher.feed('name: '), TelnetLoginPrompt.username);
    expect(watcher.feed('\r\nPass'), isNull);
    expect(watcher.feed('word: '), TelnetLoginPrompt.password);
    expect(watcher.feed('\r\nPassword: '), isNull);
  });

  test('recognizes password-only login while ignoring banner text', () {
    final watcher = TelnetLoginWatcher(hasUsername: false, hasPassword: true);
    expect(watcher.feed('Change your Password: '), isNull);
    expect(watcher.feed('\r\n${'x' * 257}'), isNull);
    expect(watcher.feed('Password: '), isNull, reason: 'same long banner line');
    expect(watcher.feed('\r\n\x1b[32mPassword:\x1b[0m '), TelnetLoginPrompt.password);
  });

  test('stops after the login window or a rejected username', () {
    var now = DateTime(2026);
    final watcher = TelnetLoginWatcher(
      hasUsername: true,
      hasPassword: true,
      clock: () => now,
    );
    final retry = TelnetLoginWatcher(hasUsername: true, hasPassword: true);
    expect(retry.feed('login: '), TelnetLoginPrompt.username);
    expect(retry.feed('\r\nlogin: '), isNull);
    expect(retry.feed('\r\nPassword: '), isNull);

    now = now.add(TelnetLoginWatcher.window + const Duration(seconds: 1));
    expect(watcher.feed('login: '), isNull);
  });
}
