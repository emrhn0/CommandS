import 'package:commands/services/app_terminal.dart';
import 'package:commands/services/pty_session.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/xterm.dart';

int attrsAt(Terminal t, int x, [int y = 0]) => t.buffer.lines[y].getAttributes(x);

void main() {
  test('SGR 22 turns bold off as well as faint, as xterm and PuTTY do', () {
    final t = AppTerminal();
    t.write('\x1b[1mA\x1b[22mB\x1b[2mC\x1b[22mD');
    expect(attrsAt(t, 0) & CellAttr.bold, isNot(0));
    expect(attrsAt(t, 1) & CellAttr.bold, 0, reason: 'bold left on after 22 made every later line bold');
    expect(attrsAt(t, 3) & CellAttr.faint, 0);
  });

  test('leaving the alternate screen restores the style it was entered with', () {
    final t = AppTerminal();
    t.write('a\x1b[?1049h\x1b[1;7mpager\x1b[?1049lb');
    expect(t.isUsingAltBuffer, isFalse);
    expect(attrsAt(t, 1), 0, reason: 'a pager stopped with Ctrl+C left its bold on');
    expect(t.buffer.lines[0].getText().trim(), 'ab', reason: 'the cursor is back where it was');
  });

  test('?1047 does not restore the cursor, as in xterm', () {
    final t = AppTerminal();
    t.write('a\x1b7\x1b[?1047h\x1b[1mx\x1b[?1047lb');
    expect(attrsAt(t, 1) & CellAttr.bold, isNot(0));
  });

  test('SSH sessions use it', () {
    final c = PtySessionController(host: '192.0.2.10', port: 22, startImmediately: false);
    addTearDown(c.dispose);
    expect(c.terminal, isA<AppTerminal>());
  });
}
