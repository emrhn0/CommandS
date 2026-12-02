import 'package:xterm/xterm.dart';

/// xterm.dart's terminal, with two of its escape-sequence handlings brought in
/// line with xterm and PuTTY. Both left text bold after a device's pager was
/// stopped with Ctrl+C, everything printed afterwards included.
class AppTerminal extends Terminal {
  AppTerminal({super.maxLines});

  /// SGR 22 is "normal intensity": neither bold nor faint. xterm.dart only
  /// turns faint off there (22 is the only code that reaches this).
  @override
  void unsetCursorFaint() {
    super.unsetCursorFaint();
    super.unsetCursorBold();
  }

  /// Set between `?1047l` clearing the alternate screen and switching back,
  /// the one switch back that must not restore the cursor.
  bool _justCleared = false;

  @override
  void clearAltBuffer() {
    super.clearAltBuffer();
    _justCleared = true;
  }

  @override
  void useAltBuffer() {
    _justCleared = false;
    super.useAltBuffer();
  }

  /// Leaving the alternate screen with `?1049l` restores the cursor and the
  /// text style saved on the way in (as DECRC does); xterm.dart only switches
  /// back, so a style left on in the alternate screen stayed on.
  @override
  void useMainBuffer() {
    final restore = isUsingAltBuffer && !_justCleared;
    _justCleared = false;
    super.useMainBuffer();
    if (restore) restoreCursor();
  }
}
