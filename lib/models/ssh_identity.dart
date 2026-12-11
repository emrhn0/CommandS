/// A local SSH private key, selected by path or by its id in the key vault.
class SshIdentity {
  const SshIdentity.file(String this.path, {this.sealedPassphrase = ''}) : vaultId = null;
  const SshIdentity.vault(String this.vaultId, {this.sealedPassphrase = ''}) : path = null;

  final String? path;
  final String? vaultId;
  final String sealedPassphrase;

  String get passphraseScope =>
      path != null ? 'ssh:file:$path' : 'ssh:vault:$vaultId';

  Map<String, dynamic> toJson({bool includeSecrets = false}) => {
    if (path != null) 'path': path,
    if (vaultId != null) 'vaultId': vaultId,
    if (includeSecrets && sealedPassphrase.isNotEmpty)
      'passphraseEnc': sealedPassphrase,
  };

  static SshIdentity? fromJson(Object? raw, {bool includeSecrets = false}) {
    if (raw is! Map) return null;
    final sealed = raw['passphraseEnc'];
    final passphrase = includeSecrets && sealed is String ? sealed : '';
    final path = raw['path'];
    final id = raw['vaultId'];
    if (path is String && path.isNotEmpty) {
      return SshIdentity.file(path, sealedPassphrase: passphrase);
    }
    if (id is String && id.isNotEmpty) {
      return SshIdentity.vault(id, sealedPassphrase: passphrase);
    }
    return null;
  }
}
