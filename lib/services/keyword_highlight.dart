/// Colours interface states in a session's output, as it reaches the
/// screen: `up` and `connected` green, `down`, `notconnect` and
/// `err-disabled` red. Only what the terminal shows changes; logs and MCP
/// get the output as the device sent it.
///
/// Escape sequences pass through untouched, and nothing is coloured while
/// the device has set a text colour of its own, so its colours win.
class KeywordHighlighter {
  /// Settings > Terminal; on unless turned off.
  static bool enabled = true;

  static const _green = '\x1B[32m';
  static const _red = '\x1B[31m';
  static const _defaultColour = '\x1B[39m';

  // Whole words only: "up" in "uplink" or "set-up" stays as it is.
  static final _words = RegExp(
    r'(?<![\w-])(up|connected|down|notconnect|err-disabled|errdisabled)(?![\w-])',
    caseSensitive: false,
  );

  // A CSI sequence (colours, cursor moves), an OSC title, or a two-byte escape.
  static final _escape = RegExp(r'\x1B(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1B]*(?:\x07|\x1B\\)|[@-Z\\-_])');

  /// An escape cut off at the end of a chunk, finished by the next one.
  String _carry = '';

  /// Whether the device has set a foreground colour that is still on.
  bool _deviceColour = false;

  String apply(String chunk) {
    if (!enabled) {
      final all = _carry + chunk;
      _carry = '';
      return all;
    }
    final text = _carry + chunk;
    _carry = '';
    final out = StringBuffer();
    var at = 0;
    for (final m in _escape.allMatches(text)) {
      out.write(_plain(text.substring(at, m.start)));
      final seq = m.group(0)!;
      if (seq.endsWith('m') && seq.startsWith('\x1B[')) _trackColour(seq.substring(2, seq.length - 1));
      out.write(seq);
      at = m.end;
    }
    var rest = text.substring(at);
    final cut = rest.lastIndexOf('\x1B');
    // shortcut: an escape longer than 64 characters split across chunks is written as text; real ones are far shorter.
    if (cut >= 0 && rest.length - cut < 64) {
      _carry = rest.substring(cut);
      rest = rest.substring(0, cut);
    }
    out.write(_plain(rest));
    return out.toString();
  }

  String _plain(String s) => s.isEmpty || _deviceColour
      ? s
      : s.replaceAllMapped(_words, (m) {
          final word = m.group(0)!;
          final good = word.toLowerCase() == 'up' || word.toLowerCase() == 'connected';
          return '${good ? _green : _red}$word$_defaultColour';
        });

  void _trackColour(String params) {
    final codes = params.isEmpty ? const [0] : params.split(';').map((p) => int.tryParse(p) ?? 0).toList();
    for (var i = 0; i < codes.length; i++) {
      final c = codes[i];
      if (c == 0 || c == 39) {
        _deviceColour = false;
      } else if ((c >= 30 && c <= 37) || (c >= 90 && c <= 97)) {
        _deviceColour = true;
      } else if (c == 38) {
        _deviceColour = true;
        // 38;5;n or 38;2;r;g;b: skip the colour's own numbers.
        i += i + 1 < codes.length && codes[i + 1] == 2 ? 4 : 2;
      } else if (c == 48) {
        i += i + 1 < codes.length && codes[i + 1] == 2 ? 4 : 2;
      }
    }
  }
}
