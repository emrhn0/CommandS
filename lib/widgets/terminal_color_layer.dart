import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:xterm/xterm.dart';

import '../services/app_terminal.dart';
import '../services/terminal_colors.dart';

/// Colour only visible rows. Never feed the matcher output to the terminal
/// parser, session recording, clipboard or MCP.
class TerminalColorLayer {
  TerminalColorLayer(this.view, this.scroll);
  final GlobalKey<TerminalViewState> view;
  final ScrollController scroll;
  AppTerminal? _terminal;
  List<TerminalColorRule> _rules = const [];
  ColorMatcher? _matcher;
  bool _scheduled = false;

  void configure(Terminal terminal, List<TerminalColorRule> rules) {
    if (terminal == _terminal && listEquals(_rules, rules)) return;
    if (_terminal != null) {
      dispose();
      view.currentState?.renderTerminal.markNeedsPaint();
    }
    if (terminal is! AppTerminal || rules.isEmpty) return;
    _terminal = terminal;
    _rules = rules;
    _matcher = ColorMatcher(rules, _schedule);
    terminal.refreshColors = _schedule;
    scroll.addListener(_schedule);
    _schedule();
  }

  void _schedule() {
    if (_scheduled) return;
    _scheduled = true;
    WidgetsBinding.instance.scheduleFrameCallback((_) {
      _scheduled = false;
      final terminal = _terminal;
      final matcher = _matcher;
      final render = view.currentState?.renderTerminal;
      if (terminal == null || matcher == null || render == null || !render.hasSize) return;
      terminal.clearColors();
      if (!matcher.failed) {
        final lines = terminal.buffer.lines;
        final first = scroll.hasClients && scroll.position.extentAfter == 0
            ? (lines.length - terminal.viewHeight).clamp(0, lines.length - 1)
            : render.getCellOffset(Offset.zero).y;
        final visible = <String>{};
        for (var i = first; i < lines.length && i <= first + terminal.viewHeight; i++) {
          final line = lines[i];
          final text = AppTerminal.displayedLine(line);
          if (text.isEmpty) continue;
          visible.add(text);
          final ranges = matcher.colors[text];
          if (ranges != null && ranges.isNotEmpty) terminal.colorLine(line, ranges);
        }
        matcher.match(visible);
      }
      render.markNeedsPaint();
    });
  }

  void dispose() {
    if (_terminal == null) return;
    scroll.removeListener(_schedule);
    _terminal!.refreshColors = null;
    _terminal!.clearColors();
    _terminal = null;
    _matcher?.dispose();
    _matcher = null;
  }
}
