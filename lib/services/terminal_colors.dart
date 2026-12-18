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
const _dimColor = 0xff8b93a7;
const _redColor = 0xffff6b6b;
const _interfaceColor = 0xff6cb6ff;

ColorRuleTemplate _config(String pattern, String sample) => ColorRuleTemplate('Config mode', pattern, _configColor, sample);
ColorRuleTemplate _prompt(String pattern, String sample) => ColorRuleTemplate('Normal prompt', pattern, _dimColor, sample);
ColorRuleTemplate _errors(String pattern, String sample) => ColorRuleTemplate('Errors', pattern, _redColor, sample);
ColorRuleTemplate _interfaces(String pattern, String sample) =>
    ColorRuleTemplate('Interface names', pattern, _interfaceColor, sample);

// Cisco-style `host(config...)#` and `host#`/`host>`, also Aruba and ProCurve.
const _ciscoConfig = r'^[\w.-]+\(config[^)]*\)(?=#)';
const _ciscoPrompt = r'^[\w.-]+(?=[>#](?:\s|$))';
const _ciscoErrors = r'^\s*(?:% ?(?:Invalid|Incomplete|Ambiguous|Unrecognized|Unknown|Error|Bad)|Invalid input|Error:).*';
const _ciscoError = "% Invalid input detected at '^' marker.";

const _ip = ColorRuleTemplate(
  'IP addresses',
  r'\b(?:(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\.){3}(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(?:/(?:3[0-2]|[12]?\d))?\b',
  0xff5ccfe6,
  'ip address 192.0.2.10/24 gateway 192.0.2.1',
);
// Six pairs joined by colons or dashes, or three groups of four joined by dots or dashes.
const _mac = ColorRuleTemplate(
  'MAC addresses',
  r'\b(?:(?:[0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}|[0-9A-Fa-f]{4}([.-])[0-9A-Fa-f]{4}\1[0-9A-Fa-f]{4})\b',
  0xffc49cff,
  '10    0000.5e00.5301    DYNAMIC',
);
const _allowed = ColorRuleTemplate(
  'Allowed traffic',
  r'\b(?:permit|allow|accept)\b',
  0xff7fd962,
  'permit ip 192.0.2.0/24 any',
);
const _blocked = ColorRuleTemplate(
  'Blocked traffic',
  r'\b(?:deny|drop|reject|reset-client|reset-server|reset-both)\b',
  _redColor,
  'deny ip any any log',
);
const _rootShell = ColorRuleTemplate(
  'Root shell',
  r'^\[?root@[\w.-]+',
  _redColor,
  'root@server-01:~# systemctl status sshd',
);
const _unixPrompt = r'^\[?(?!root@)[\w.-]+@[\w.-]+';
const _unixSample = r'user1@server-01:~$ ls';
const _unixErrors = r'\b(?:[Ee]rror|ERROR|[Ff]ailed|FAILED|[Ff]atal|FATAL|[Pp]ermission denied)\b';
const _unixError = 'Job for app.service failed because the control process exited with error code.';

/// In each list the prompt rules come first: a rule added earlier wins.
final colorRuleTemplates = <DeviceKind, List<ColorRuleTemplate>>{
  DeviceKind.paloalto: [
    // Optional HA state: `admin@fw(active)#`.
    _config(r'^[\w.-]+@[\w.-]+(?:\([\w-]+\))?(?=#)', 'admin@DEVICE-01# set deviceconfig system timezone UTC'),
    _prompt(r'^[\w.-]+@[\w.-]+(?:\([\w-]+\))?(?=>)', 'admin@DEVICE-01> show system info'),
    _errors(r'^\s*(?:Invalid syntax|Unknown command|Server error|Validation Error|Error:).*', 'Invalid syntax.'),
    _interfaces(
      r'\b(?:ethernet\d+/\d+|ae\d+|tunnel|vlan|loopback)(?:\.\d+)?\b',
      'set network interface ethernet ethernet1/1 layer3',
    ),
    _ip, _mac, _allowed, _blocked,
  ],
  DeviceKind.cisco: [
    _config(_ciscoConfig, 'DEVICE-01(config-if)# description uplink'),
    _prompt(_ciscoPrompt, 'DEVICE-01# show ip interface brief'),
    _errors(_ciscoErrors, _ciscoError),
    _interfaces(
      r'\b(?:Gi|Te|Fa|Fo|Hu|Tw|Et|Po|Vl|Lo|Tu|Mg)[\w-]*?\d+(?:/\d+)*(?:\.\d+)?\b',
      'GigabitEthernet1/0/1   unassigned   YES unset  up   up',
    ),
    _ip, _mac, _allowed, _blocked,
  ],
  DeviceKind.aruba: [
    _config(_ciscoConfig, 'DEVICE-01(config-if)# no shutdown'),
    _prompt(_ciscoPrompt, 'DEVICE-01# show interface brief'),
    _errors(_ciscoErrors, 'Invalid input: shw'),
    _interfaces(r'\b(?:\d+/\d+/\d+|(?:vlan|lag|loopback) ?\d+)\b', 'interface 1/1/1'),
    _ip, _mac, _allowed, _blocked,
  ],
  DeviceKind.hpe: [
    // Comware's system view `[host]` or ProCurve's `host(config)#`.
    _config(r'^(?:\[[~*]?[\w.\-/:]+\]|[\w.-]+\(config[^)]*\)(?=#))', '[DEVICE-01-GigabitEthernet1/0/1] undo shutdown'),
    _prompt(r'^(?:<[\w.\-/:]+>|[\w.-]+(?=[>#](?:\s|$)))', '<DEVICE-01> display interface brief'),
    _errors(_ciscoErrors, "% Unrecognized command found at '^' position."),
    _interfaces(
      r'\b(?:Ten-GigabitEthernet|M-GigabitEthernet|GigabitEthernet|Bridge-Aggregation|Route-Aggregation|Vlan-interface|LoopBack|M-GE|XGE|FGE|HGE|GE)\s?\d+(?:/\d+)*\b',
      'interface GigabitEthernet1/0/1',
    ),
    _ip, _mac, _allowed, _blocked,
  ],
  DeviceKind.dell: [
    // OS10 `conf-if-eth1/1/1`, OS6 `config-if-Gi1/0/1`.
    _config(r'^[\w.-]+\(conf[^)]*\)(?=#)', 'DEVICE-01(conf-if-eth1/1/1)# no shutdown'),
    _prompt(_ciscoPrompt, 'DEVICE-01# show interface status'),
    _errors(_ciscoErrors, '% Error: Unrecognized command.'),
    _interfaces(
      r'\b(?:[Ee]thernet ?\d+/\d+/\d+(?::\d+)?|[Mm]gmt ?\d+/\d+/\d+|[Pp]ort-channel ?\d+|[Vv]lan ?\d+|[Ll]oopback ?\d+|(?:Gi|Te|Tw|Fo)\d+/\d+/\d+)\b',
      'interface ethernet1/1/1',
    ),
    _ip, _mac, _allowed, _blocked,
  ],
  DeviceKind.huawei: [
    _config(r'^\[~?[\w.\-/:]+\]', '[~DEVICE-01-GigabitEthernet0/0/1] undo shutdown'),
    // Two-stage mode marks a view holding changes not yet committed with `*`.
    ColorRuleTemplate(
      'Uncommitted changes',
      r'^\[\*[\w.\-/:]+\]',
      0xffff9f43,
      '[*DEVICE-01-GigabitEthernet0/0/1] description uplink',
    ),
    _prompt(r'^<[\w.\-/:]+>', '<DEVICE-01> display interface brief'),
    _errors(r'^\s*(?:Error:|% ?(?:Unrecognized|Incomplete|Ambiguous|Too many)).*', "Error: Unrecognized command found at '^' position."),
    _interfaces(
      r'\b(?:X?GigabitEthernet|(?:10|25|40|100)GE|XGE|GE|Eth-Trunk|Vlanif|MEth|LoopBack)\s?\d+(?:/\d+)*(?:\.\d+)?\b',
      'interface GigabitEthernet0/0/1',
    ),
    _ip, _mac, _allowed, _blocked,
  ],
  DeviceKind.fortinet: [
    _config(r'^[\w.-]+ \([\w.-]+\)(?= #)', 'DEVICE-01 (port1) # set allowaccess ping https ssh'),
    _prompt(r'^[\w.-]+(?= [#$](?:\s|$))', 'DEVICE-01 # get system status'),
    _errors(r'^(?:Command fail\.|Unknown action|command parse error|entry not found).*', 'Command fail. Return code -61'),
    _interfaces(r'\b(?:port|wan|lan|dmz|internal|mgmt|ha|x)\d+\b', 'edit "port1"'),
    _ip, _mac, _allowed, _blocked,
  ],
  DeviceKind.linux: [
    _rootShell,
    _prompt(_unixPrompt, _unixSample),
    _errors(_unixErrors, _unixError),
    _interfaces(
      r'\b(?:eth\d+|en[ops]\d\w*|bond\d+|br\d+|wl[a-z]*\d\w*|docker\d+|virbr\d+|lo)\b',
      '2: ens192: <BROADCAST,MULTICAST,UP> mtu 1500',
    ),
    _ip, _mac,
  ],
  DeviceKind.vmware: [
    _rootShell,
    _prompt(_unixPrompt, _unixSample),
    _errors(_unixErrors, _unixError),
    _interfaces(r'\b(?:vmnic|vmk|vSwitch|vmhba)\d+\b', 'vmk0  Management Network  IPv4'),
    _ip, _mac,
  ],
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
