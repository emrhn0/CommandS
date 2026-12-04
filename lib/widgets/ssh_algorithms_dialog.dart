import 'package:flutter/material.dart';

import '../l10n/strings.dart';
import '../models/ssh_algorithms.dart';
import '../services/open_ssh_algorithms.dart';
import '../services/pty_session.dart';
import 'app_dialog.dart';

Future<SshAlgorithms?> showSshAlgorithmsDialog(
  BuildContext context,
  SshAlgorithms initial,
) => showDialog<SshAlgorithms>(
  context: context,
  builder: (_) => _SshAlgorithmsDialog(initial: initial),
);

class _SshAlgorithmsDialog extends StatefulWidget {
  const _SshAlgorithmsDialog({required this.initial});
  final SshAlgorithms initial;

  @override
  State<_SshAlgorithmsDialog> createState() => _SshAlgorithmsDialogState();
}

class _SshAlgorithmsDialogState extends State<_SshAlgorithmsDialog> {
  late final _selected = {
    for (final kind in SshAlgorithmKind.values)
      kind: widget.initial[kind].toSet(),
  };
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
      title: tr('SSH algorithms'),
      icon: Icons.tune,
      width: 540,
      maxHeight: 480,
      scrollable: false,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            tr(
              'Select the algorithms to use. Categories with no selection use SSH defaults.',
            ),
          ),
          const SizedBox(height: 12),
          DefaultTabController(
            length: SshAlgorithmKind.values.length,
            child: TabBar(
              isScrollable: true,
              tabAlignment: TabAlignment.start,
              onTap: (index) =>
                  setState(() => _kind = SshAlgorithmKind.values[index]),
              tabs: [
                for (final kind in SshAlgorithmKind.values)
                  Tab(text: _label(kind)),
              ],
            ),
          ),
          const SizedBox(height: 4),
          Expanded(
            child: FutureBuilder<Map<SshAlgorithmKind, Set<String>>>(
              future: _catalog,
              builder: (context, snapshot) {
                if (snapshot.connectionState != ConnectionState.done) {
                  return const Center(child: CircularProgressIndicator());
                }
                final supported = snapshot.data?[_kind] ?? const <String>{};
                final selected = _selected[_kind]!;
                final names = {...selected, ...supported}.toList()..sort();
                if (names.isEmpty) {
                  return Center(
                    child: Text(tr('Could not read algorithms from OpenSSH.')),
                  );
                }
                return ListView.builder(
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
                );
              },
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => setState(() {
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
          onPressed: () => Navigator.pop(context, SshAlgorithms(_selected)),
          child: Text(tr('Apply')),
        ),
      ],
    );
  }
}
