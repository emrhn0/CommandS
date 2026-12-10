import 'package:flutter/material.dart';

import '../l10n/strings.dart';
import '../models/ssh_algorithms.dart';
import '../services/open_ssh_algorithms.dart';
import '../services/pty_session.dart';
import 'app_dialog.dart';

Future<({SshAlgorithms algorithms, bool? forwardAgent})?> showSshSettingsDialog(
  BuildContext context,
  SshAlgorithms algorithms, {
  required bool? forwardAgent,
}) => showDialog<({SshAlgorithms algorithms, bool? forwardAgent})>(
  context: context,
  builder: (_) =>
      _SshSettingsDialog(algorithms: algorithms, forwardAgent: forwardAgent),
);

class _SshSettingsDialog extends StatefulWidget {
  const _SshSettingsDialog({
    required this.algorithms,
    required this.forwardAgent,
  });
  final SshAlgorithms algorithms;
  final bool? forwardAgent;

  @override
  State<_SshSettingsDialog> createState() => _SshSettingsDialogState();
}

class _SshSettingsDialogState extends State<_SshSettingsDialog> {
  late final _selected = {
    for (final kind in SshAlgorithmKind.values)
      kind: widget.algorithms[kind].toSet(),
  };
  late bool? _forwardAgent = widget.forwardAgent;
  late final _catalog = _loadCatalog();
  SshAlgorithmKind _kind = SshAlgorithmKind.cipher;

  Future<Map<SshAlgorithmKind, Set<String>>> _loadCatalog() async {
    final executable = PtySessionController.openSshExecutable;
    return executable == null
        ? const {}
        : OpenSshAlgorithms.catalog(executable);
  }

  String _label(SshAlgorithmKind kind) => switch (kind) {
    SshAlgorithmKind.cipher => tr('Ciphers'),
    SshAlgorithmKind.hostKey => tr('Host keys'),
    SshAlgorithmKind.kex => tr('Key exchange'),
    SshAlgorithmKind.mac => 'MAC',
  };

  @override
  Widget build(BuildContext context) {
    return AppDialog(
      title: tr('SSH settings'),
      icon: Icons.tune,
      width: 540,
      maxHeight: 560,
      scrollable: false,
      body: FutureBuilder<Map<SshAlgorithmKind, Set<String>>>(
        future: _catalog,
        builder: (context, snapshot) {
          final supported = snapshot.data?[_kind] ?? const <String>{};
          final selected = _selected[_kind]!;
          final names = {...selected, ...supported}.toList()..sort();
          return DefaultTabController(
            length: SshAlgorithmKind.values.length,
            child: CustomScrollView(
              key: const Key('ssh-settings-scroll'),
              slivers: [
                SliverToBoxAdapter(child: _settingsHeader(context)),
                PinnedHeaderSliver(
                  child: ColoredBox(
                    color:
                        Theme.of(context).dialogTheme.backgroundColor ??
                        Theme.of(context).colorScheme.surface,
                    child: TabBar(
                      isScrollable: true,
                      tabAlignment: TabAlignment.start,
                      onTap: (index) => setState(
                        () => _kind = SshAlgorithmKind.values[index],
                      ),
                      tabs: [
                        for (final kind in SshAlgorithmKind.values)
                          Tab(text: _label(kind)),
                      ],
                    ),
                  ),
                ),
                if (names.isEmpty)
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Center(
                        child: snapshot.connectionState == ConnectionState.done
                            ? Text(
                                tr('Could not read algorithms from OpenSSH.'),
                              )
                            : const CircularProgressIndicator(),
                      ),
                    ),
                  )
                else
                  SliverList.builder(
                    key: ValueKey(_kind),
                    itemCount: names.length,
                    itemBuilder: (context, index) {
                      final name = names[index];
                      return CheckboxListTile(
                        dense: true,
                        visualDensity: VisualDensity.compact,
                        controlAffinity: ListTileControlAffinity.leading,
                        value: selected.contains(name),
                        title: Text(name),
                        subtitle: supported.contains(name)
                            ? null
                            : Text(tr('Unavailable in this OpenSSH version')),
                        onChanged: (value) => setState(() {
                          if (value == true) {
                            selected.add(name);
                          } else {
                            selected.remove(name);
                          }
                        }),
                      );
                    },
                  ),
              ],
            ),
          );
        },
      ),
      actions: [
        TextButton(
          onPressed: () => setState(() {
            _forwardAgent = false;
            for (final names in _selected.values) {
              names.clear();
            }
          }),
          child: Text(tr('Reset to default')),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(tr('Cancel')),
        ),
        ElevatedButton(
          onPressed: () => Navigator.pop(context, (
            algorithms: SshAlgorithms(_selected),
            forwardAgent: _forwardAgent,
          )),
          child: Text(tr('Apply')),
        ),
      ],
    );
  }

  Widget _settingsHeader(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        LabeledField(
          label: 'SSH agent forwarding',
          child: SegmentedButton<bool?>(
            key: const Key('ssh-agent-forwarding'),
            expandedInsets: EdgeInsets.zero,
            showSelectedIcon: false,
            segments: [
              ButtonSegment(value: null, label: Text(tr('OpenSSH defaults'))),
              ButtonSegment(value: false, label: Text(tr('Off'))),
              ButtonSegment(value: true, label: Text(tr('On'))),
            ],
            selected: {_forwardAgent},
            onSelectionChanged: (selection) =>
                setState(() => _forwardAgent = selection.single),
          ),
        ),
        if (_forwardAgent == true)
          Text(
            tr('This host can use your local agent while connected.'),
            style: Theme.of(context).textTheme.bodySmall,
          ),
        const Divider(height: 24),
        Text(
          tr('SSH algorithms'),
          style: const TextStyle(fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 4),
        Text(
          tr(
            'Select the algorithms to use. Categories with no selection use SSH defaults.',
          ),
        ),
        const SizedBox(height: 12),
      ],
    );
  }
}
