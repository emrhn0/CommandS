import 'package:xterm/xterm.dart';

import 'terminal_colors.dart';

/// xterm.dart's terminal, with two of its escape-sequence handlings brought in
/// line with xterm and PuTTY. Both left text bold after a device's pager was
/// stopped with Ctrl+C, everything printed afterwards included.
class AppTerminal extends Terminal {
  AppTerminal({super.maxLines});

  // Custom foregrounds are temporary. Before xterm can move cells, reflow
  // lines or parse another escape, give it the original ANSI styles back.
  final _original = <(BufferLine, int, int)>[];
  void Function()? refreshColors;

  void clearColors() {
    if (_original.isEmpty) return;
    for (final (line, column, foreground) in _original.reversed) {
      line.setForeground(column, foreground);
    }
    _original.clear();
  }

  // getText() drops empty cells. Preserve gaps made by cursor movement so a
  // regex cannot match across two unrelated columns as if they were joined.
  static String displayedLine(BufferLine line) {
    final text = StringBuffer();
    final end = line.getTrimmedLength(line.length);
    for (var x = 0; x < end; x++) {
      final code = line.getCodePoint(x);
      text.writeCharCode(code == 0 ? 32 : code);
      if (line.getWidth(x) == 2) x++;
    }
    return text.toString();
  }

  void colorLine(BufferLine line, List<ColorRange> ranges) {
    // Regex indices count UTF-16 units. A wide glyph occupies two cells and
    // a supplementary code point occupies two code units.
    final columns = <int>[];
    for (var x = 0; x < line.length; x++) {
      final code = line.getCodePoint(x);
      columns.add(x);
      if (code > 0xffff) columns.add(x);
      if (line.getWidth(x) == 2) x++;
    }
    for (final range in ranges) {
      for (var i = range.start; i < range.end && i < columns.length; i++) {
        final x = columns[i];
        _original.add((line, x, line.getForeground(x)));
        line.setForeground(x, CellColor.rgb | (range.color & CellColor.valueMask));
      }
    }
  }

  @override
  void write(String data) {
    clearColors();
    super.write(data);
    refreshColors?.call();
  }

  @override
  void resize(int newWidth, int newHeight, [int? pixelWidth, int? pixelHeight]) {
    clearColors();
    super.resize(newWidth, newHeight, pixelWidth, pixelHeight);
    refreshColors?.call();
  }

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
