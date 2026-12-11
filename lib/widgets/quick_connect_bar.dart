import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../app_version.dart';
import '../models/models.dart';
import '../providers/app_state.dart';
import '../services/serial_session.dart';
import 'context_menu.dart';
import '../l10n/strings.dart';

/// What the quick connect box connects with.
enum QuickProtocol {
  serial('Serial', Icons.cable),
  ssh('SSH', Icons.terminal),
  telnet('Telnet', Icons.settings_ethernet),
  rdp('RDP', Icons.desktop_windows_outlined);

  const QuickProtocol(this.label, this.icon);
  final String label;
  final IconData icon;
}

/// RDM-style "Bağlan" strip pinned to the bottom of the connections panel —
/// type a target and hit enter/connect for a one-off session, no dialog
/// needed. Serial takes a COM port number (a device's console cable); SSH
/// falls back to PuTTY-style `login as:` / `password:` prompts in the
/// terminal; RDP lets the Remote Desktop client ask for credentials.
class QuickConnectBar extends StatefulWidget {
  const QuickConnectBar({super.key});

  /// Reads the plugged-in serial ports; tests put a fake list here.
  @visibleForTesting
  static List<String> Function() listPorts = listSerialPorts;

  @override
  State<QuickConnectBar> createState() => _QuickConnectBarState();
}

class _QuickConnectBarState extends State<QuickConnectBar> {
  final _controller = TextEditingController();

  /// Serial by default, every launch: the console cable is what this box is
  /// reached for most. The other protocols are a click away.
  QuickProtocol _protocol = QuickProtocol.serial;

  /// Shown in front of what is typed for a serial port, and not part of the
  /// text, so it cannot be deleted: "COM" on Windows, "/dev/" on macOS.
  static String get serialPrefix => Platform.isWindows ? 'COM' : '/dev/';

  /// Serial ports plugged in, refreshed every two seconds so a cable that
  /// is plugged in or out shows up without looking in Device Manager.
  List<String> _ports = const [];

  /// The speed a serial port opens at, unless one is typed after a colon.
  int _baud = SerialSessionController.defaultBaud;
  Timer? _portTimer;

  @override
  void initState() {
    super.initState();
    _scanPorts();
    _portTimer = Timer.periodic(const Duration(seconds: 2), (_) => _scanPorts());
  }

  void _scanPorts() {
    if (_protocol != QuickProtocol.serial) return;
    final ports = QuickConnectBar.listPorts();
    if (listEquals(ports, _ports)) return;
    final added = ports.where((p) => !_ports.contains(p)).toList();
    setState(() => _ports = ports);
    // A cable just plugged in is the one to connect to: offer it, unless
    // something is already typed.
    if (added.isNotEmpty && _controller.text.isEmpty) _controller.text = _typed(added.last);
  }

  /// What goes in the box for [port]: the number after COM, or the /dev name.
  String _typed(String port) => port.startsWith('COM') ? port.substring(3) : port;

  @override
  void dispose() {
    _portTimer?.cancel();
    _controller.dispose();
    super.dispose();
  }

  void _setProtocol(QuickProtocol p) {
    if (p == _protocol) return;
    setState(() {
      // A port number is no host and a host is no port: start empty.
      if ((p == QuickProtocol.serial) != (_protocol == QuickProtocol.serial)) _controller.clear();
      _protocol = p;
      _ports = const [];
    });
    _scanPorts();
  }

  void _connect() {
    final raw = _controller.text.trim();
    if (raw.isEmpty) return;
    final app = context.read<AppState>();
    if (_protocol == QuickProtocol.serial) {
      final target = parseSerialTarget(raw.contains(':') ? raw : '$raw:$_baud', windows: Platform.isWindows);
      if (target == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('Type the port number, e.g. 3 for COM3 (3:115200 sets the speed).'))),
        );
        return;
      }
      app.openSerial(port: target.port, baud: target.baud);
      _controller.clear();
      return;
    }
    if (_protocol == QuickProtocol.telnet) {
      final literal = InternetAddress.tryParse(raw);
      final uri = literal == null ? Uri.tryParse('telnet://$raw') : null;
      final host = literal?.address ?? uri?.host ?? '';
      final port = uri?.hasPort == true ? uri!.port : ConnectionProtocol.telnet.defaultPort;
      if (host.isEmpty ||
          port < 1 ||
          port > 65535 ||
          (uri != null && (uri.userInfo.isNotEmpty || uri.path.isNotEmpty ||
              uri.hasQuery || uri.hasFragment))) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('Enter a valid Telnet host and port.'))),
        );
        return;
      }
      app.openQuickTelnet(host: host, port: port);
      _controller.clear();
      return;
    }
    final defaultPort = ConnectionProtocol.fromName(_protocol.name).defaultPort;
    final parts = raw.split(':');
    final host = parts.first.trim();
    final port = parts.length > 1 ? int.tryParse(parts[1].trim()) ?? defaultPort : defaultPort;
    if (host.isEmpty) return;
    if (_protocol == QuickProtocol.rdp) {
      app.openQuickRdp(host: host, port: port);
    } else {
      app.openBlankHostOnly(host: host, port: port);
    }
    _controller.clear();
  }

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final theme = Theme.of(context);
    final serial = _protocol == QuickProtocol.serial;
    return Container(
      padding: const EdgeInsets.fromLTRB(8, 4, 8, 6),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: theme.dividerColor)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.only(bottom: 4, left: 2),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    trCount(app.connections.length, '{n} connection', '{n} connections'),
                    overflow: TextOverflow.ellipsis,
                    maxLines: 1,
                    style: TextStyle(fontSize: 10, color: theme.textTheme.bodySmall?.color),
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  appVersion,
                  style: TextStyle(
                    fontSize: 10,
                    color: theme.textTheme.bodySmall?.color?.withValues(alpha: 0.4),
                  ),
                ),
              ],
            ),
          ),
          Row(
            children: [
              Expanded(
                child: SizedBox(
                  height: 28,
                  child: TextField(
                    key: ValueKey(serial),
                    controller: _controller,
                    onSubmitted: (_) => _connect(),
                    style: const TextStyle(fontSize: 12),
                    // A port number, and an optional :speed.
                    inputFormatters: serial && Platform.isWindows
                        ? [FilteringTextInputFormatter.allow(RegExp(r'[0-9:]'))]
                        : null,
                    decoration: InputDecoration(
                      // Short enough to fit beside the protocol picker; the
                      // strip's place and its arrow make "quick connect" clear.
                      hintText: serial ? tr('port no.') : tr('Host or IP'),
                      hintStyle: const TextStyle(fontSize: 12),
                      isDense: true,
                      contentPadding: EdgeInsets.only(top: 4, bottom: 4, left: serial ? 0 : 8, right: 8),
                      // A prefix icon, not prefixText: prefixText is only drawn
                      // once the field has focus or text, and "COM" should be
                      // there from the start.
                      prefixIcon: serial
                          ? Padding(
                              padding: const EdgeInsets.only(left: 8, right: 1),
                              child: Text(
                                serialPrefix,
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: theme.textTheme.bodySmall?.color,
                                ),
                              ),
                            )
                          : null,
                      prefixIconConstraints: const BoxConstraints(minWidth: 0, minHeight: 0),
                      suffixIconConstraints: const BoxConstraints(minWidth: 0, minHeight: 0),
                      // Serial's speed sits in the field: it belongs to the port,
                      // and the protocol picker keeps its width.
                      suffixIcon: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (serial)
                            _MenuPicker(
                              tooltip: tr('Speed'),
                              label: _baud.toString(),
                              header: tr('Speed'),
                              embedded: true,
                              actions: [
                                for (final baud in SerialSessionController.commonBauds)
                                  MenuAction('$baud', baud.toString(), Icons.speed, checked: baud == _baud),
                              ],
                              onPicked: (key) => setState(() => _baud = int.parse(key)),
                            ),
                          Tooltip(
                            message: tr('Connect'),
                            child: InkResponse(
                              onTap: _connect,
                              radius: 14,
                              child: const SizedBox(width: 28, height: 28, child: Icon(Icons.arrow_forward, size: 14)),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              // In a narrow sidebar the picker shows its icon alone, so the field stays usable.
              _ProtocolPicker(value: _protocol, onChanged: _setProtocol, compact: app.sidebarWidth < 250),
            ],
          ),
          if (serial && _ports.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Wrap(
                spacing: 4,
                runSpacing: 4,
                children: [
                  for (final port in _ports)
                    ActionChip(
                      key: ValueKey('serial-port-$port'),
                      label: Text(port, style: const TextStyle(fontSize: 11)),
                      tooltip: tr('Connect'),
                      visualDensity: VisualDensity.compact,
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      padding: EdgeInsets.zero,
                      onPressed: () {
                        // Keeps a speed typed after the colon.
                        final colon = _controller.text.indexOf(':');
                        _controller.text = _typed(port) + (colon < 0 ? '' : _controller.text.substring(colon));
                        _connect();
                      },
                    ),
                ],
              ),
            ),
          if (_protocol == QuickProtocol.telnet)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(tr('Telnet is not encrypted.'), style: theme.textTheme.bodySmall),
            ),
        ],
      ),
    );
  }
}

/// A compact button that opens a desktop menu, like the protocol picker.
class _MenuPicker extends StatelessWidget {
  const _MenuPicker({
    required this.tooltip,
    required this.label,
    required this.header,
    required this.actions,
    required this.onPicked,
    this.embedded = false,
  });

  /// Inside a text field: no frame of its own, a hairline before it.
  final bool embedded;
  final String tooltip;
  final String label;
  final String header;
  final List<MenuAction> actions;
  final ValueChanged<String> onPicked;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Tooltip(
      message: tooltip,
      child: Material(
        color: embedded ? Colors.transparent : theme.inputDecorationTheme.fillColor,
        shape: embedded
            ? Border(left: BorderSide(color: theme.dividerColor))
            : RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(6),
                side: BorderSide(color: theme.dividerColor),
              ),
        clipBehavior: Clip.antiAlias,
        child: Builder(
          builder: (context) => InkWell(
            onTap: () async {
              final box = context.findRenderObject() as RenderBox;
              final picked = await showContextMenu(
                context,
                anchor: box.localToGlobal(Offset.zero) & box.size,
                header: header,
                minWidth: 120,
                actions: actions,
              );
              if (picked != null) onPicked(picked);
            },
            child: Container(
              height: embedded ? 18 : 28,
              padding: EdgeInsets.only(left: embedded ? 6 : 8, right: embedded ? 1 : 4),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(label,
                      style: TextStyle(
                        fontSize: embedded ? 11 : 11.5,
                        fontWeight: FontWeight.w600,
                        color: embedded ? theme.textTheme.bodySmall?.color : null,
                      )),
                  Icon(Icons.expand_more, size: embedded ? 13 : 16, color: embedded ? theme.textTheme.bodySmall?.color : null),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Shows the protocol quick connect will use; clicking it opens the same
/// desktop menu as the connection tree, with the current choice ticked.
class _ProtocolPicker extends StatefulWidget {
  const _ProtocolPicker({required this.value, required this.onChanged, this.compact = false});
  final bool compact;
  final QuickProtocol value;
  final ValueChanged<QuickProtocol> onChanged;

  @override
  State<_ProtocolPicker> createState() => _ProtocolPickerState();
}

class _ProtocolPickerState extends State<_ProtocolPicker> {
  Future<void> _open() async {
    final box = context.findRenderObject() as RenderBox;
    final picked = await showContextMenu(
      context,
      anchor: box.localToGlobal(Offset.zero) & box.size,
      header: tr('Quick connect with'),
      minWidth: 170,
      actions: [
        for (final p in QuickProtocol.values) MenuAction(p.name, p.label, p.icon, checked: p == widget.value),
      ],
    );
    if (picked == null) return;
    widget.onChanged(QuickProtocol.values.byName(picked));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Tooltip(
      message: tr('Quick connect protocol'),
      child: Material(
        color: theme.inputDecorationTheme.fillColor,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(6),
          side: BorderSide(color: theme.dividerColor),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: _open,
          child: Container(
            height: 28,
            padding: const EdgeInsets.only(left: 8, right: 4),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(widget.value.icon, size: 13),
                if (!widget.compact) ...[
                  const SizedBox(width: 5),
                  Text(
                    tr(widget.value.label),
                    style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600),
                  ),
                ],
                const SizedBox(width: 2),
                const Icon(Icons.expand_more, size: 16),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
