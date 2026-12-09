import 'package:commands/services/keyword_highlight.dart';
import 'package:flutter_test/flutter_test.dart';

const g = '\x1B[32m', r = '\x1B[31m', end = '\x1B[39m';

void main() {
  tearDown(() => KeywordHighlighter.enabled = true);

  test('interface states turn green or red, whole words only', () {
    final h = KeywordHighlighter();
    expect(
      h.apply('Gi1/0/1  connected  1\r\nGi1/0/2  notconnect  1\r\nVlan10  up  up\r\nVlan20  administratively down  down\r\n'),
      'Gi1/0/1  ${g}connected$end  1\r\nGi1/0/2  ${r}notconnect$end  1\r\n'
      'Vlan10  ${g}up$end  ${g}up$end\r\nVlan20  administratively ${r}down$end  ${r}down$end\r\n',
    );
    expect(h.apply('Gi1/0/3 err-disabled *down UP'), 'Gi1/0/3 ${r}err-disabled$end *${r}down$end ${g}UP$end');
    expect(h.apply('uplink setup shutdown up-time'), 'uplink setup shutdown up-time');
  });

  test('escape sequences are left whole, even split across chunks', () {
    final h = KeywordHighlighter();
    expect(h.apply('\x1B[2Kup \x1B'), '\x1B[2K${g}up$end ');
    expect(h.apply('[1m down'), '\x1B[1m ${r}down$end');
  });

  test("the device's own colours win", () {
    final h = KeywordHighlighter();
    expect(h.apply('\x1B[33mup\x1B[0m up'), '\x1B[33mup\x1B[0m ${g}up$end');
    expect(h.apply('\x1B[38;5;2mdown\x1B[39m down'), '\x1B[38;5;2mdown\x1B[39m ${r}down$end');
  });

  test('off in Settings, output is untouched', () {
    KeywordHighlighter.enabled = false;
    expect(KeywordHighlighter().apply('Vlan10 up down'), 'Vlan10 up down');
  });
}
