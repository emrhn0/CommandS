import 'dart:convert';
import 'dart:io';

import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../l10n/strings.dart';
import '../models/ssh_identity.dart';
import 'password_vault.dart';

class SshKeyException implements Exception {
  const SshKeyException(this.reason);
  final String reason;

  @override
  String toString() => tr(reason);
}

class SshVaultKey {
  const SshVaultKey(this.id, this.name);
  final String id;
  final String name;
}

/// Each entry is independent of the connections and profiles that use it.
/// Only ciphertext and a display name are stored in preferences.
class SshKeyVault {
  static const _prefix = 'commands.sshKey.';
  static final _privateKeyHeader = RegExp(
    r'^-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----\r?$',
    multiLine: true,
  );
  static const _maxKeySize = 1024 * 1024;

  static Future<List<SshVaultKey>> list() async {
    final prefs = await SharedPreferences.getInstance();
    final entries = [
      for (final key in prefs.getKeys())
        if (key.startsWith(_prefix)) key.substring(_prefix.length),
    ];
    return [
      for (final id in entries)
        if (_read(prefs, id) case final entry?) SshVaultKey(id, entry.name),
    ]..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
  }

  static ({String name, String ciphertext})? _read(
    SharedPreferences prefs,
    String id,
  ) {
    final raw = prefs.getString('$_prefix$id');
    if (raw == null) return null;
    try {
      final json = jsonDecode(raw);
      return (
        name: json['name'] as String,
        ciphertext: json['keyEnc'] as String,
      );
    } on Object {
      return null;
    }
  }

  static Future<SshVaultKey> importKey(
    File file, {
    required String name,
  }) async {
    if (await file.length() > _maxKeySize) {
      throw const SshKeyException('Select an OpenSSH private key.');
    }
    final key = await file.readAsString();
    if (!_privateKeyHeader.hasMatch(key)) {
      throw const SshKeyException('Select an OpenSSH private key.');
    }
    final id = const Uuid().v4();
    final sealed = await PasswordVault.platformVault().encrypt(
      key,
      'ssh:key:$id',
    );
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.setString(
      '$_prefix$id',
      jsonEncode({'name': name, 'keyEnc': sealed}),
    )) {
      throw const SshKeyException('Could not save the SSH key.');
    }
    return SshVaultKey(id, name);
  }

  static Future<void> remove(String id) async {
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.remove('$_prefix$id')) {
      throw const SshKeyException('Could not remove the SSH key.');
    }
  }

  static Future<String> unlock(String id) async {
    final entry = _read(await SharedPreferences.getInstance(), id);
    if (entry == null) {
      throw const SshKeyException('The SSH key is missing from the vault.');
    }
    try {
      return await PasswordVault.platformVault().decrypt(
        entry.ciphertext,
        'ssh:key:$id',
      );
    } on Object {
      throw const SshKeyException('Could not decrypt the SSH key.');
    }
  }

  static Future<SshIdentity> withPassphrase(
    SshIdentity identity,
    String passphrase,
  ) async {
    final sealed = passphrase.isEmpty
        ? ''
        : await PasswordVault.platformVault().encrypt(
            passphrase,
            identity.passphraseScope,
          );
    return identity.path != null
        ? SshIdentity.file(identity.path!, sealedPassphrase: sealed)
        : SshIdentity.vault(identity.vaultId!, sealedPassphrase: sealed);
  }

  static Future<String> unlockPassphrase(SshIdentity identity) async {
    if (identity.sealedPassphrase.isEmpty) return '';
    try {
      return await PasswordVault.platformVault().decrypt(
        identity.sealedPassphrase,
        identity.passphraseScope,
      );
    } on Object {
      throw const SshKeyException('Could not decrypt the SSH key passphrase.');
    }
  }
}
