import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import '../models/models.dart';

class TerminalColorRule {
  const TerminalColorRule(this.device, this.pattern, this.color, {this.caseSensitive = true, this.enabled = true});

  final DeviceKind device;
  final String pattern;
  final int color;
  final bool caseSensitive;
  final bool enabled;

  TerminalColorRule toggle() =>
      TerminalColorRule(device, pattern, color, caseSensitive: caseSensitive, enabled: !enabled);

  RegExp get expression => RegExp(pattern, caseSensitive: caseSensitive, unicode: true);

  bool get valid {
    if (pattern.isEmpty) return false;
    try {
      expression;
      return true;
    } on FormatException {
      return false;
    }
  }

  String encode() => jsonEncode({
    'device': device.name,
    'pattern': pattern,
    'color': color,
    'caseSensitive': caseSensitive,
    'enabled': enabled,
  });

  static Iterable<TerminalColorRule> decode(List<String> entries) sync* {
    for (final entry in entries) {
      try {
        final data = jsonDecode(entry);
        if (data case {'device': String name, 'pattern': String pattern, 'color': int color}) {
          final device = DeviceKind.byName(name);
          if (device == null) continue;
          final rule = TerminalColorRule(
            device,
            pattern,
            color,
            caseSensitive: data['caseSensitive'] != false,
            enabled: data['enabled'] != false,
          );
          if (rule.valid) yield rule;
        }
      } on FormatException {
        // A broken entry must not hide the other rules.
      }
    }
  }
}

typedef ColorRange = ({int start, int end, int color});
typedef LineColors = Map<String, List<ColorRange>>;

/// Offsets are UTF-16 indices into the displayed text, never into raw PTY data.
/// Apply low-priority ranges first so earlier rules win at overlapping cells.
void _matchLines((SendPort, List<TerminalColorRule>) input) {
  final (reply, rules) = input;
  final expressions = [
    for (final rule in rules.reversed)
      if (rule.enabled) (rule.expression, rule.color),
  ];
  final requests = ReceivePort();
  reply.send(requests.sendPort);
  requests.listen((message) {
    final colors = <String, List<ColorRange>>{};
    for (final line in message as Set<String>) {
      colors[line] = [
        for (final (expression, color) in expressions)
          for (final match in expression.allMatches(line))
            if (match.end > match.start) (start: match.start, end: match.end, color: color),
      ];
    }
    reply.send(colors);
  });
}

/// Regexes run away from the UI thread. Keep only the current viewport and
/// coalesce changes while busy. A pathological expression stops this worker
/// until the rules change instead of stalling the terminal on every write.
class ColorMatcher {
  ColorMatcher(List<TerminalColorRule> rules, this.onResult) {
    _replies.listen((message) {
      if (message is SendPort) {
        _requests = message;
      } else if (message is LineColors) {
        _timer?.cancel();
        _timer = null;
        colors.addAll(message);
        colors.removeWhere((text, _) => !_visible.contains(text));
        onResult();
      } else {
        _fail();
        return;
      }
      _send();
    });
    Isolate.spawn(_matchLines, (_replies.sendPort, rules), onError: _replies.sendPort).then((worker) {
      _worker = worker;
      if (_closed) worker.kill(priority: Isolate.immediate);
    }, onError: (_) => _fail());
  }

  final void Function() onResult;
  final LineColors colors = {};
  final _replies = ReceivePort();
  Set<String> _visible = {};
  Isolate? _worker;
  SendPort? _requests;
  Timer? _timer;
  bool _closed = false;
  bool failed = false;

  void match(Set<String> lines) {
    _visible = lines;
    colors.removeWhere((line, _) => !lines.contains(line));
    _send();
  }

  void _send() {
    if (_closed || _requests == null || _timer != null) return;
    final missing = _visible.where((line) => !colors.containsKey(line)).toSet();
    if (missing.isEmpty) return;
    _timer = Timer(const Duration(milliseconds: 500), _fail);
    _requests!.send(missing);
  }

  void _fail() {
    if (_closed) return;
    failed = true;
    dispose();
    onResult();
  }

  void dispose() {
    _closed = true;
    _timer?.cancel();
    _replies.close();
    _worker?.kill(priority: Isolate.immediate);
  }
}
