import 'package:uuid/uuid.dart';

import 'ssh_algorithms.dart';
import 'ssh_identity.dart';

export 'ssh_algorithms.dart';
export 'ssh_identity.dart';

const _uuid = Uuid();

enum ConnectionProtocol {
  ssh('SSH', 22),
  rdp('RDP', 3389),
  telnet('Telnet', 23),
  // A console cable: host holds the port (COM3, /dev/tty.usbserial-120)
  // and port the speed in baud.
  serial('Serial', 9600);

  const ConnectionProtocol(this.label, this.defaultPort);
  final String label;
  final int defaultPort;

  static ConnectionProtocol fromName(String? name) =>
      values.firstWhere((protocol) => protocol.name == name, orElse: () => ssh);
}

/// What is at the other end of a connection, shown as its maker's logo in
/// the connection list. Learnt from what the device prints when a session
/// opens (see device_detect.dart), or picked by hand.
enum DeviceKind {
  linux('Linux'),
  vmware('VMware ESXi / vCenter'),
  windows('Windows'),
  paloalto('Palo Alto'),
  fortinet('Fortinet'),
  cisco('Cisco'),
  aruba('Aruba'),
  hpe('HPE'),
  dell('Dell'),
  huawei('Huawei');

  const DeviceKind(this.label);
  final String label;

  static DeviceKind? byName(String? name) {
    for (final k in values) {
      if (k.name == name) return k;
    }
    return null;
  }
}

/// What a folder holds, each with a colour of its own that no other folder
/// can take: network gear blue, firewalls orange, systems green.
enum FolderKind {
  network('Network', 0xFF4C8DF6),
  firewall('Firewall', 0xFFF2853A),
  system('System', 0xFF3DB86A);

  const FolderKind(this.label, this.color);

  /// The English name, also the translation key. Brand-like, so shown as is
  /// in every language too if no translation exists.
  final String label;
  final int color;

  static FolderKind? fromName(Object? name) => FolderKind.values.where((k) => k.name == name).firstOrNull;

  /// The kind whose colour is [color], if any.
  static FolderKind? ofColor(int? color) => FolderKind.values.where((k) => k.color == color).firstOrNull;
}

class ConnectionFolder {
  String id;
  String name;
  String? parentId;

  /// Network, firewall or system: the folder then wears that kind's colour.
  /// Null for an ordinary folder.
  FolderKind? kind;

  /// A colour picked for an ordinary folder (ARGB), shown on its icon, the
  /// folders inside it and the tabs of its connections. Null for none. Never
  /// one of the kinds' colours, and ignored while [kind] is set.
  int? color;

  ConnectionFolder({String? id, required this.name, this.parentId, this.color, this.kind})
      : id = id ?? _uuid.v4();

  /// The colour the folder shows: its kind's, else its own.
  int? get shownColor => kind?.color ?? color;

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'parentId': parentId,
        if (kind != null) 'kind': kind!.name,
        if (color != null) 'color': color,
      };

  factory ConnectionFolder.fromJson(Map<String, dynamic> json) => ConnectionFolder(
        id: json['id'] as String,
        name: json['name'] as String,
        parentId: json['parentId'] as String?,
        kind: FolderKind.fromName(json['kind']),
        color: json['color'] is int ? json['color'] as int : null,
      );
}

class SavedConnection {
  String id;
  String name;
  String host;
  int port;
  String username;
  bool rememberPassword;
  String password;
  String enablePassword; // SSH switch privilege password, separate from login
  String? folderId;
  ConnectionProtocol protocol;
  String? domain; // RDP only
  bool rdpClipboard; // RDP only — redirect local clipboard to/from the session
  bool rdpWallpaper; // RDP only — show remote desktop wallpaper (off = faster)
  bool recordSessionByDefault; // SSH and Telnet

  /// The kind of device, for its logo. Null until it is known.
  DeviceKind? device;

  /// [device] was picked by hand, so detection leaves it alone.
  bool deviceManual;

  /// Name was left blank, so the first SSH session may replace [host] with
  /// the hostname shown by the remote prompt.
  bool autoNamePending;

  /// The credential profile this connection logs in with, in place of its
  /// own [username] and [password]. Null to use its own.
  String? credentialProfileId;

  /// SSH: the yes/no question some devices ask at login (a firewall's banner
  /// acknowledgement) is answered yes by itself, and the saved password
  /// typed after it. Set when the user answers yes and keeps "Remember".
  bool answerLoginQuestionYes;
  SshAlgorithms sshAlgorithms;
  SshIdentity? sshIdentity;
  /// Null lets OpenSSH read ForwardAgent from its own configuration.
  bool? sshForwardAgent;

  SavedConnection({
    String? id,
    required this.name,
    required this.host,
    int? port,
    this.username = '',
    this.rememberPassword = false,
    this.password = '',
    this.enablePassword = '',
    this.folderId,
    this.protocol = ConnectionProtocol.ssh,
    this.domain,
    this.rdpClipboard = true,
    this.rdpWallpaper = false,
    this.recordSessionByDefault = false,
    this.device,
    this.deviceManual = false,
    this.autoNamePending = false,
    this.credentialProfileId,
    this.answerLoginQuestionYes = false,
    this.sshAlgorithms = const SshAlgorithms.defaults(),
    this.sshIdentity,
    this.sshForwardAgent = false,
  }) : id = id ?? _uuid.v4(),
       port = port ?? protocol.defaultPort;

  Map<String, dynamic> toJson({bool includeSshSecrets = false}) => {
        'id': id,
        'name': name,
        'host': host,
        'port': port,
        'username': username,
        'rememberPassword': rememberPassword,
        'password': rememberPassword ? password : '',
        if (enablePassword.isNotEmpty) 'enablePassword': enablePassword,
        'folderId': folderId,
        'protocol': protocol.name,
        'domain': domain,
        'rdpClipboard': rdpClipboard,
        'rdpWallpaper': rdpWallpaper,
        if (recordSessionByDefault) 'recordSessionByDefault': true,
        if (device != null) 'device': device!.name,
        if (deviceManual) 'deviceManual': true,
        if (autoNamePending) 'autoNamePending': true,
        if (credentialProfileId != null) 'credentialProfileId': credentialProfileId,
        if (answerLoginQuestionYes) 'answerLoginQuestionYes': true,
        if (!sshAlgorithms.isDefault) 'sshAlgorithms': sshAlgorithms.toJson(),
        if (sshIdentity case final identity?) 'sshIdentity': identity.toJson(includeSecrets: includeSshSecrets),
        if (protocol == ConnectionProtocol.ssh && sshForwardAgent != false) 'sshForwardAgent': sshForwardAgent,
      };

  factory SavedConnection.fromJson(Map<String, dynamic> json, {bool includeSshSecrets = false}) => SavedConnection(
        id: json['id'] as String,
        name: json['name'] as String,
        host: json['host'] as String,
        port: (json['port'] as num?)?.toInt(),
        username: json['username'] as String? ?? '',
        rememberPassword: json['rememberPassword'] as bool? ?? false,
        password: json['password'] as String? ?? '',
        enablePassword: json['enablePassword'] as String? ?? '',
        folderId: json['folderId'] as String?,
        protocol: ConnectionProtocol.fromName(json['protocol'] as String?),
        domain: json['domain'] as String?,
        rdpClipboard: json['rdpClipboard'] as bool? ?? true,
        rdpWallpaper: json['rdpWallpaper'] as bool? ?? false,
        recordSessionByDefault: json['recordSessionByDefault'] as bool? ?? false,
        device: DeviceKind.byName(json['device'] as String?),
        deviceManual: json['deviceManual'] as bool? ?? false,
        autoNamePending: json['autoNamePending'] as bool? ?? false,
        credentialProfileId: json['credentialProfileId'] as String?,
        answerLoginQuestionYes: json['answerLoginQuestionYes'] as bool? ?? false,
        sshAlgorithms: SshAlgorithms.fromJson(json['sshAlgorithms']),
        sshIdentity: SshIdentity.fromJson(json['sshIdentity'], includeSecrets: includeSshSecrets),
        sshForwardAgent: json.containsKey('sshForwardAgent') ? json['sshForwardAgent'] as bool? : false,
      );

  String get label => '$name - $host';
}

/// Credentials shared by connections. The optional enable password is for SSH.
class CredentialProfile {
  CredentialProfile({
    String? id,
    required this.name,
    this.username = '',
    this.password = '',
    this.enablePassword = '',
    this.enablePasswordCleared = false,
    this.sshIdentity,
  }) : id = id ?? _uuid.v4();

  String id;
  String name;
  String username;
  String password;
  String enablePassword;

  /// Sync distinguishes an intentional removal from a legacy profile that
  /// never had this field. An older client must not erase a local password.
  bool enablePasswordCleared;
  SshIdentity? sshIdentity;

  Map<String, dynamic> toJson({bool includeSshSecrets = false}) => {
    'id': id,
    'name': name,
    'username': username,
    'password': password,
    if (enablePassword.isNotEmpty) 'enablePassword': enablePassword,
    if (enablePassword.isEmpty && enablePasswordCleared) 'enablePasswordCleared': true,
    if (sshIdentity case final identity?) 'sshIdentity': identity.toJson(includeSecrets: includeSshSecrets),
  };

  factory CredentialProfile.fromJson(Map<String, dynamic> json, {bool includeSshSecrets = false}) => CredentialProfile(
        id: json['id'] as String,
        name: json['name'] as String? ?? '',
        username: json['username'] as String? ?? '',
        password: json['password'] as String? ?? '',
        enablePassword: json['enablePassword'] as String? ?? '',
        enablePasswordCleared: json['enablePasswordCleared'] == true,
        sshIdentity: SshIdentity.fromJson(json['sshIdentity'], includeSecrets: includeSshSecrets),
      );
}

/// A split-view arrangement saved into a folder together with the
/// connections in its panes, so opening it brings the same sessions back in
/// the same layout.
class SavedLayout {
  String id;
  String name;
  String? folderId;

  /// A `SplitPreset` name (see services/pane_layout.dart).
  String preset;

  /// One saved connection id per pane, in reading order; null for a pane
  /// that was empty or held a quick connection, which cannot be reopened.
  List<String?> connectionIds;

  /// For a layout drawn in Split view > Custom: its shape (`ZoneNode` JSON),
  /// kept here so the saved arrangement opens even if that custom layout is
  /// later deleted. Null for the built-in presets.
  Map<String, Object?>? shape;

  SavedLayout({
    String? id,
    required this.name,
    this.folderId,
    required this.preset,
    required this.connectionIds,
    this.shape,
  }) : id = id ?? _uuid.v4();

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'folderId': folderId,
        'preset': preset,
        'connectionIds': connectionIds,
        if (shape != null) 'shape': shape,
      };

  factory SavedLayout.fromJson(Map<String, dynamic> json) => SavedLayout(
        id: json['id'] as String,
        name: json['name'] as String? ?? 'Layout',
        folderId: json['folderId'] as String?,
        preset: json['preset'] as String? ?? 'sideBySide',
        connectionIds: [for (final e in (json['connectionIds'] as List? ?? const [])) e as String?],
        shape: json['shape'] is Map ? Map<String, Object?>.from(json['shape'] as Map) : null,
      );
}
