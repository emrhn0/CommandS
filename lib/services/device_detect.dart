import '../models/models.dart';

/// Works out what kind of device a session is talking to, from what it says
/// on its own: the identification line every SSH server sends before
/// anything else ([serverVersion], e.g. `SSH-2.0-Cisco-1.25`) and the first
/// screenful it prints after login ([output]: banner, message of the day,
/// prompt). Nothing is ever sent to the device to find out.
///
/// [settled] is set once the session has been up for a while: only then is
/// a distribution banner or version line taken to mean plain Linux, since
/// an appliance built on Linux may print its own banner a moment later.
///
/// Null when nothing gives it away; the next connection tries again.
DeviceKind? detectDevice({String serverVersion = '', String output = '', bool settled = false}) =>
    detectDeviceKind(serverVersion: serverVersion, output: output, settled: settled)?.kind;

/// As [detectDevice], and whether the answer is [certain]: a maker's own
/// name or banner. An answer from signs other makers share (config lines
/// Dell N-series switches print like a Cisco, a bash prompt, a Linux
/// banner) is not, and a later certain answer replaces it.
({DeviceKind kind, bool certain})? detectDeviceKind({
  String serverVersion = '',
  String output = '',
  bool settled = false,
}) {
  final v = serverVersion;
  if (v.toLowerCase().contains('cisco')) return (kind: DeviceKind.cisco, certain: true);
  if (v.contains('HUAWEI')) return (kind: DeviceKind.huawei, certain: true);
  if (v.contains('OpenSSH_for_Windows')) return (kind: DeviceKind.windows, certain: true);

  final text = output.replaceAll(_ansi, '');
  for (final (kind, pattern) in _rules) {
    if (pattern.hasMatch(text)) return (kind: kind, certain: true);
  }
  for (final (kind, pattern) in _weakRules) {
    if (pattern.hasMatch(text)) return (kind: kind, certain: false);
  }

  if (settled && (_linuxBanner.hasMatch(text) || RegExp(r'Ubuntu|Debian|Raspbian').hasMatch(v))) {
    return (kind: DeviceKind.linux, certain: false);
  }
  return null;
}

/// Colour and cursor sequences, which sit between the words of a banner.
final _ansi = RegExp(r'\x1B(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1B]*(?:\x07|\x1B\\)|[@-Z\\-_])');

final _linuxBanner = RegExp(
  r'Welcome to (Ubuntu|Debian|CentOS|Red Hat|Rocky|AlmaLinux|Fedora|Kali|Raspbian|openSUSE|Oracle Linux|Linux Mint|Proxmox)'
  r'|GNU/Linux',
);

/// Most specific first: an appliance's banner beats the generic Linux
/// signs (a shell prompt, a kernel version) that it may print as well.
final List<(DeviceKind, RegExp)> _rules = [
  (
    DeviceKind.dell,
    RegExp(
      // OS10's login banner spaces its words out: "Dell EMC  Network ...".
      r'\bDell(?:\s+EMC)?\s+Network(?:ing)?\s+Operating\s+System\s*\(OS10\)'
      // N-series: `show system`, `show version`, and the head of
      // `show running-config` (!System Description "Dell EMC Networking
      // N3024, ..."), with or without EMC.
      r'|^!?\s*(?:System Description|Machine Description|Machine Type)\s*(?::|\.{2,})?\s*"?Dell(?: EMC)? Networking\b'
      r'|\bDell(?: EMC)? Networking [NSZ]\d{4}',
      multiLine: true,
      caseSensitive: false,
    ),
  ),
  (DeviceKind.vmware, RegExp(r'VMware ESXi|VMware offers supported|VMware vCenter|vCenter Server Appliance')),
  (DeviceKind.paloalto, RegExp(r'Number of failed attempts since last successful login|PAN-OS')),
  (
    DeviceKind.fortinet,
    RegExp(
      r'Forti(Gate|OS|Switch|Analyzer|Manager|WiFi)'
      // A FortiGate usually prints no banner and its SSH identification line
      // is random: its default hostname (FGT60F..., FGVM...) at the prompt,
      // or FortiOS's own errors, give it away.
      r'|^(?:FGT|FGVM|FWF)\w*(?: \([\w-]+\))? [#$] ?$'
      r'|Command fail\. Return code -?\d+|command parse error before|^Unknown action 0',
      multiLine: true,
    ),
  ),
  (DeviceKind.huawei, RegExp(r'The max number of VTY users|Huawei Versatile Routing Platform|Huawei Technologies')),
  (DeviceKind.aruba, RegExp(r'ArubaOS|Aruba Networks|HPE Aruba|Aruba Instant|ProCurve')),
  (
    DeviceKind.hpe,
    RegExp(
      r'^[ \t]*(?:HP|HPE) J\d{4}[A-Z] Switch\b'
      r'|https?://networkingsupport\.hpe\.com\b',
      multiLine: true,
    ),
  ),
  (
    DeviceKind.cisco,
    RegExp(
      r'Cisco (IOS|Nexus|Systems|Adaptive Security|Catalyst|Small Business|Business|Sx\d+)'
      // Many switches name no maker on login: a custom banner, and an
      // identification line that is not their own. What they print once in
      // use still gives them away, as the session's output is read.
      r'|\bIOS[- ]XE\b|\bNX-OS\b|\bWS-C\d{4}'
      // Model numbers of Cisco's switch families, and the PID/VID/SN lines
      // that only Cisco's `show inventory` prints.
      r'|\bCBS\d{3}(?:-\w+)?\b|\bC9[2-6]00[A-Z]*-|\bC1000[A-Z]*-|\bS[GF]\d{3}[A-Z]*-\d{2}|\bIE-\d{4}'
      r'|\bCisco SFP\b'
      r'|^\s*PID: \S+\s*,?\s+VID: \S+',
      multiLine: true,
    ),
  ),
  (DeviceKind.windows, RegExp(r'Microsoft Windows \[Version|^PS [A-Z]:\\', multiLine: true)),
];

/// Signs other makers share: taken when nothing certain is there, and
/// replaced if something certain turns up later in the session.
final List<(DeviceKind, RegExp)> _weakRules = [
  (
    DeviceKind.cisco,
    RegExp(
      // IOS-style output and config, which Dell N-series switches print too.
      r'^Building configuration\.\.\.'
      r'|^Current configuration ?: ?\d+ bytes'
      r"|^% Invalid input detected at '\^' marker"
      r'|^\s*macro (auto smartport|description)\b'
      r'|^\s*switchport access vlan \d+\s*$'
      r'|^\s*spanning-tree (portfast|bpduguard enable)\b',
      multiLine: true,
    ),
  ),
  (
    DeviceKind.fortinet,
    // FortiOS's prompt: the hostname, an optional (vdom) or (config) part,
    // then a space before # ($ for a read-only admin). Cisco, HPE and Aruba
    // CX put no space before #; an Aruba controller starts with "(".
    RegExp(r'^[A-Za-z][\w.-]*(?: \([\w.-]+\))? [#$] ?$', multiLine: true),
  ),
  (
    DeviceKind.linux,
    RegExp(
      // A bash-style prompt, user@host:path$ (or # for root).
      r'^[\w.-]+@[\w.-]+:[^\r\n]*[$#] ?$',
      multiLine: true,
    ),
  ),
];
