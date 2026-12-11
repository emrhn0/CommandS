import 'dart:async';

import 'package:commands/services/pty_session.dart';
import 'package:commands/widgets/terminal_clipboard.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/xterm.dart';

void main() {
  test('a paste goes at once when there is nothing to wait for', () async {
    final terminal = Terminal();
    final sent = <String>[];
    terminal.onOutput = sent.add;
    final clipboard = TerminalClipboard(terminal: terminal, controller: TerminalController());
    addTearDown(clipboard.dispose);
    await clipboard.pasteText('show clock\r\nshow system info\r\n');
    expect(sent, ['show clock\rshow system info\r']);
  });

  test('a paced paste sends each line after the device answered the last', () async {
    final terminal = Terminal();
    final sent = <String>[];
    terminal.onOutput = sent.add;
    final answers = <Completer<void>>[];
    final clipboard = TerminalClipboard(
      terminal: terminal,
      controller: TerminalController(),
      waitBetweenLines: () => () {
        final answer = Completer<void>();
        answers.add(answer);
        return answer.future;
      },
    );
    addTearDown(clipboard.dispose);
    final paste = clipboard.pasteText('show clock\nshow system info\nshow jobs');
    await Future<void>.delayed(Duration.zero);
    expect(sent, ['show clock\r']);
    answers.last.complete();
    await Future<void>.delayed(Duration.zero);
    expect(sent, ['show clock\r', 'show system info\r']);
    answers.last.complete();
    await paste;
    expect(sent, ['show clock\r', 'show system info\r', 'show jobs']);
  });

  test('the wait ends once output stops, not before it starts', () async {
    final c = PtySessionController(host: '192.0.2.10', port: 22, username: 'user1', startImmediately: false);
    addTearDown(c.dispose);
    var settled = false;
    final wait = c.outputSettled(quiet: const Duration(milliseconds: 20)).then((_) => settled = true);
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(settled, isFalse);
    c.debugReceiveOutput('show clock\r\n');
    await Future<void>.delayed(const Duration(milliseconds: 10));
    c.debugReceiveOutput('Fri Dec 11 10:00:00 UTC 2026\r\nuser1@DEVICE-01> ');
    expect(settled, isFalse);
    await wait;
    expect(settled, isTrue);
  });
}
