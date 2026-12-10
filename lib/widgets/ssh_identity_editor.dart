import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../l10n/strings.dart';
import '../models/ssh_identity.dart';
import '../providers/app_state.dart';
import '../services/ssh_key_vault.dart';
import 'app_dialog.dart';
import 'app_select.dart';

class SshIdentityField extends StatelessWidget {
  const SshIdentityField({
    super.key,
    required this.identity,
    required this.onChanged,
  });

  final SshIdentity? identity;
  final ValueChanged<SshIdentity?> onChanged;

  @override
  Widget build(BuildContext context) => LabeledField(
    label: 'SSH private key',
    child: OutlinedButton.icon(
      key: const Key('ssh-identity'),
      style: OutlinedButton.styleFrom(
        minimumSize: Size.zero,
        padding: Theme.of(context).inputDecorationTheme.contentPadding,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        textStyle: Theme.of(context).textTheme.bodyLarge,
      ),
      icon: const Icon(Icons.key_outlined, size: 16),
      label: Text(switch (identity) {
        SshIdentity(path: final path?) => File(path).uri.pathSegments.last,
        SshIdentity() => tr('From the key vault'),
        null => tr('OpenSSH defaults'),
      }, overflow: TextOverflow.ellipsis),
      onPressed: () async {
        final result = await showDialog<({SshIdentity? identity})>(
          context: context,
          builder: (_) => _IdentityDialog(identity: identity),
        );
        if (context.mounted && result != null) onChanged(result.identity);
      },
    ),
  );
}

enum _KeySource { defaults, file, vault }

class _IdentityDialog extends StatefulWidget {
  const _IdentityDialog({this.identity});
  final SshIdentity? identity;

  @override
  State<_IdentityDialog> createState() => _IdentityDialogState();
}

class _IdentityDialogState extends State<_IdentityDialog> {
  late final _path = TextEditingController(text: widget.identity?.path ?? '');
  final _passphrase = TextEditingController();
  late var _source = switch (widget.identity) {
    SshIdentity(path: final _?) => _KeySource.file,
    SshIdentity() => _KeySource.vault,
    null => _KeySource.defaults,
  };
  late String? _keyId = widget.identity?.vaultId;
  late Future<List<SshVaultKey>> _keys = SshKeyVault.list();
  bool _clearPassphrase = false;
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _path.dispose();
    _passphrase.dispose();
    super.dispose();
  }

  Future<void> _pickFile() async {
    try {
      final result = await FilePicker.platform.pickFiles();
      final path = result?.files.single.path;
      if (mounted && path != null) setState(() => _path.text = path);
    } on Object {
      if (mounted) {
        setState(() => _error = tr('Could not open the SSH key file.'));
      }
    }
  }

  Future<void> _save() async {
    final path = _path.text;
    final id = _keyId;
    if (_source == _KeySource.file && path.trim().isEmpty ||
        _source == _KeySource.vault && id == null) {
      setState(() => _error = tr('Select an SSH private key.'));
      return;
    }
    final identity = switch (_source) {
      _KeySource.defaults => null,
      _KeySource.file => SshIdentity.file(path),
      _KeySource.vault => SshIdentity.vault(id!),
    };
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final original = widget.identity;
      final keep =
          !_clearPassphrase &&
          original?.passphraseScope == identity?.passphraseScope;
      final selected = identity != null && _passphrase.text.isNotEmpty
          ? await SshKeyVault.withPassphrase(identity, _passphrase.text)
          : keep
          ? original
          : identity;
      if (mounted) Navigator.of(context).pop((identity: selected));
    } on Object {
      if (mounted) {
        setState(() {
          _error = tr('Could not encrypt the SSH key passphrase.');
          _busy = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final existing = widget.identity;
    final savedPassphrase =
        existing != null &&
        existing.sealedPassphrase.isNotEmpty &&
        (_source == _KeySource.file && existing.path == _path.text ||
            _source == _KeySource.vault && existing.vaultId == _keyId);
    return AppDialog(
      title: tr('SSH private key'),
      icon: Icons.key_outlined,
      width: 440,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          LabeledField(
            label: 'Key source',
            child: AppSelect<_KeySource>(
              key: const Key('ssh-key-source'),
              value: _source,
              items: [
                AppSelectItem(_KeySource.defaults, tr('OpenSSH defaults')),
                AppSelectItem(_KeySource.file, tr('Private key file')),
                AppSelectItem(_KeySource.vault, tr('From the key vault')),
              ],
              onChanged: (source) => setState(() {
                _source = source;
                _error = null;
              }),
            ),
          ),
          if (_source == _KeySource.file)
            LabeledField(
              label: 'Private key file',
              child: TextField(
                key: const Key('ssh-key-path'),
                controller: _path,
                onChanged: (_) => setState(() {}),
                decoration: InputDecoration(
                  suffixIcon: IconButton(
                    onPressed: _pickFile,
                    icon: const Icon(Icons.folder_open_outlined, size: 18),
                    tooltip: tr('Browse'),
                  ),
                ),
              ),
            ),
          if (_source == _KeySource.vault)
            FutureBuilder<List<SshVaultKey>>(
              future: _keys,
              builder: (context, snapshot) {
                final keys = snapshot.data ?? const <SshVaultKey>[];
                return LabeledField(
                  label: 'SSH key vault',
                  child: AppSelect<String?>(
                    key: const Key('ssh-vault-key'),
                    value: _keyId,
                    items: [
                      AppSelectItem(null, tr('Select an SSH private key.')),
                      if (_keyId != null &&
                          !keys.any((key) => key.id == _keyId))
                        AppSelectItem(
                          _keyId,
                          tr('The SSH key is missing from the vault.'),
                        ),
                      for (final key in keys) AppSelectItem(key.id, key.name),
                      AppSelectItem(
                        '__import__',
                        tr('Import private key…'),
                        action: true,
                        dividerBefore: true,
                      ),
                    ],
                    onChanged: (id) async {
                      if (id != '__import__') {
                        setState(() => _keyId = id);
                        return;
                      }
                      final added = await _importSshKey(context);
                      if (mounted && added != null) {
                        setState(() {
                          _keyId = added.id;
                          _keys = SshKeyVault.list();
                        });
                      }
                    },
                  ),
                );
              },
            ),
          if (_source != _KeySource.defaults)
            LabeledField(
              label: 'Key passphrase',
              child: TextField(
                key: const Key('ssh-key-passphrase'),
                controller: _passphrase,
                obscureText: true,
                enableSuggestions: false,
                autocorrect: false,
                decoration: InputDecoration(
                  hintText: savedPassphrase && !_clearPassphrase
                      ? tr('Passphrase saved')
                      : tr('Optional'),
                  suffixIcon: savedPassphrase && !_clearPassphrase
                      ? IconButton(
                          tooltip: tr('Forget saved passphrase'),
                          icon: const Icon(Icons.clear, size: 16),
                          onPressed: () =>
                              setState(() => _clearPassphrase = true),
                        )
                      : null,
                ),
              ),
            ),
          if (_error case final error?)
            Text(
              error,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: Text(tr('Cancel')),
        ),
        ElevatedButton(
          key: const Key('ssh-key-save'),
          onPressed: _busy ? null : _save,
          child: Text(tr('Save')),
        ),
      ],
    );
  }
}

Future<SshVaultKey?> _importSshKey(BuildContext context) async {
  try {
    final result = await FilePicker.platform.pickFiles();
    final file = result?.files.single;
    final path = file?.path;
    if (file == null || path == null) return null;
    final names = (await SshKeyVault.list()).map((key) => key.name).toSet();
    var name = file.name;
    for (var i = 2; names.contains(name); i++) {
      name = '${file.name} ($i)';
    }
    return await SshKeyVault.importKey(File(path), name: name);
  } on Object catch (error) {
    if (context.mounted) _showKeyError(context, error);
    return null;
  }
}

void _showKeyError(BuildContext context, Object error) {
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(
      content: Text(
        error is SshKeyException
            ? error.toString()
            : tr('Could not update the SSH key vault.'),
      ),
    ),
  );
}

class SshKeyVaultPanel extends StatefulWidget {
  const SshKeyVaultPanel({super.key});

  @override
  State<SshKeyVaultPanel> createState() => _SshKeyVaultPanelState();
}

class _SshKeyVaultPanelState extends State<SshKeyVaultPanel> {
  late var _keys = SshKeyVault.list();
  bool _busy = false;

  Future<void> _import() async {
    setState(() => _busy = true);
    await _importSshKey(context);
    if (mounted) {
      setState(() {
        _busy = false;
        _keys = SshKeyVault.list();
      });
    }
  }

  Future<void> _remove(SshVaultKey key) async {
    final confirmed = await showConfirmDialog(
      context,
      title: tr('Remove SSH key?'),
      message: tr('Remove {key} from the SSH key vault?', {'key': key.name}),
      confirmLabel: 'Remove',
      icon: Icons.delete_outline,
    );
    if (!confirmed || !mounted) return;
    final app = context.read<AppState>();
    try {
      if (app.connections.any((c) => c.sshIdentity?.vaultId == key.id) ||
          app.credentialProfiles.any((p) => p.sshIdentity?.vaultId == key.id)) {
        throw const SshKeyException(
          'This key is still used by a connection or credential profile.',
        );
      }
      await SshKeyVault.remove(key.id);
      if (mounted) setState(() => _keys = SshKeyVault.list());
    } on Object catch (error) {
      if (mounted) _showKeyError(context, error);
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<List<SshVaultKey>>(
    future: _keys,
    builder: (context, snapshot) {
      final keys = snapshot.data ?? const <SshVaultKey>[];
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (snapshot.hasData && keys.isEmpty)
            Text(tr('No private keys saved.')),
          for (final key in keys)
            ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.key_outlined, size: 18),
              title: Text(key.name),
              trailing: IconButton(
                icon: const Icon(Icons.delete_outline, size: 18),
                tooltip: tr('Remove'),
                onPressed: () => _remove(key),
              ),
            ),
          TextButton.icon(
            onPressed: _busy ? null : _import,
            icon: const Icon(Icons.add, size: 16),
            label: Text(tr('Import private key…')),
          ),
        ],
      );
    },
  );
}
