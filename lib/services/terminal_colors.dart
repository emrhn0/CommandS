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

/// A ready-made rule offered in Settings: the user adds it and adjusts the
/// colour. [title] is English, the key for tr(); [sample] shows what it matches.
class ColorRuleTemplate {
  const ColorRuleTemplate(this.title, this.pattern, this.color, this.sample);
  final String title;
  final String pattern;
  final int color;
  final String sample;
}

const _configColor = 0xffffb454;
// Cisco-style `host(config...)#`, used by Cisco, Aruba and HPE ProCurve.
const _configPrompt = r'^[\w.-]+\(config[^)]*\)(?=#)';
const _rootPrompt = ColorRuleTemplate(
  'Root shell',
  r'^\[?root@[\w.-]+',
  0xffff6b6b,
  'root@server-01:~# systemctl status sshd',
);

const colorRuleTemplates = <DeviceKind, List<ColorRuleTemplate>>{
  DeviceKind.paloalto: [
    // Optional HA state: `admin@fw(active)#`.
    ColorRuleTemplate(
      'Config mode',
      r'^[\w.-]+@[\w.-]+(?:\([\w-]+\))?(?=#)',
      _configColor,
      'admin@DEVICE-01# set deviceconfig system timezone UTC',
    ),
  ],
  DeviceKind.cisco: [
    ColorRuleTemplate('Config mode', _configPrompt, _configColor, 'DEVICE-01(config-if)# description uplink'),
  ],
  DeviceKind.aruba: [
    ColorRuleTemplate('Config mode', _configPrompt, _configColor, 'DEVICE-01(config-if)# no shutdown'),
  ],
  DeviceKind.hpe: [
    // Comware's system view `[host]` or ProCurve's `host(config)#`.
    ColorRuleTemplate(
      'Config mode',
      r'^(?:\[[~*]?[\w.\-/:]+\]|[\w.-]+\(config[^)]*\)(?=#))',
      _configColor,
      '[DEVICE-01-GigabitEthernet1/0/1] undo shutdown',
    ),
  ],
  DeviceKind.dell: [
    // OS10 `conf-if-eth1/1/1`, OS6 `config-if-Gi1/0/1`.
    ColorRuleTemplate(
      'Config mode',
      r'^[\w.-]+\(conf[^)]*\)(?=#)',
      _configColor,
      'DEVICE-01(conf-if-eth1/1/1)# no shutdown',
    ),
  ],
  DeviceKind.huawei: [
    ColorRuleTemplate(
      'Config mode',
      r'^\[[~*]?[\w.\-/:]+\]',
      _configColor,
      '[~DEVICE-01-GigabitEthernet0/0/1] undo shutdown',
    ),
  ],
  DeviceKind.fortinet: [
    ColorRuleTemplate(
      'Config mode',
      r'^[\w.-]+ \([\w.-]+\)(?= #)',
      _configColor,
      'DEVICE-01 (port1) # set allowaccess ping https ssh',
    ),
  ],
  DeviceKind.linux: [_rootPrompt],
  DeviceKind.vmware: [_rootPrompt],
};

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
