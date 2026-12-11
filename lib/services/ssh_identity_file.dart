import 'dart:io';

import '../models/ssh_identity.dart';
import 'ssh_key_vault.dart';
import 'ssh_options.dart';

/// The caller owns the scratch directory and removes it on exit or failure.
Future<String> prepareSshIdentity(
  SshIdentity identity,
  Directory scratch,
  String ssh,
) async {
  final path = identity.path;
  final passphrase = await SshKeyVault.unlockPassphrase(identity);
  final source = path == null ? null : File(path).absolute;
  if (source != null &&
      (!await source.exists() ||
          source.path.contains(RegExp(r'[\x00-\x1f]')))) {
    throw const SshKeyException('The SSH private key file is unavailable.');
  }
  // OpenSSH expands tokens in IdentityFile. Treat a picked file name literally.
  if (source != null &&
      passphrase.isEmpty &&
      !source.path.contains(RegExp(r'%|\$\{'))) {
    return source.path;
  }

  final directory = Directory.fromUri(scratch.uri.resolve('identity/'));
  await directory.create();
  await _protectDirectory(directory);
  final key = File.fromUri(directory.uri.resolve('key'));
  if (source != null) {
    await key.writeAsBytes(await source.readAsBytes(), flush: true);
    final certificate = File('${source.path}-cert.pub');
    if (await certificate.exists()) {
      await certificate.copy('${key.path}-cert.pub');
    }
  } else {
    await key.writeAsString(
      await SshKeyVault.unlock(identity.vaultId!),
      flush: true,
    );
  }
  if (!Platform.isWindows) {
    final chmod = await Process.run('/bin/chmod', ['600', key.path]);
    if (chmod.exitCode != 0) {
      throw const SshKeyException('Could not protect the temporary SSH key.');
    }
  }
  if (passphrase.isNotEmpty) await _unlockLocalKey(key, passphrase, ssh);
  return key.path;
}

Future<void> _protectDirectory(Directory directory) async {
  if (Platform.isWindows) {
    final system = Platform.environment['SystemRoot'] ?? r'C:\Windows';
    final user = await Process.run('$system\\System32\\whoami.exe', [
      '/user',
      '/fo',
      'csv',
      '/nh',
    ]);
    final sid = RegExp(r'S-1-\d+(?:-\d+)+')
        .firstMatch('${user.stdout}')
        ?.group(0);
    if (user.exitCode == 0 && sid != null) {
      final acl = await Process.run('$system\\System32\\icacls.exe', [
        directory.path,
        '/inheritance:r',
        '/grant:r',
        '*$sid:(OI)(CI)F',
      ]);
      if (acl.exitCode == 0) return;
    }
  } else {
    final chmod = await Process.run('/bin/chmod', ['700', directory.path]);
    if (chmod.exitCode == 0) return;
  }
  throw const SshKeyException('Could not protect the temporary SSH key.');
}

/// The local key tool is the only process that receives the key passphrase.
/// SSH keyboard-interactive prompts can contain arbitrary server text.
Future<void> _unlockLocalKey(File key, String passphrase, String ssh) async {
  final dir = key.parent;
  final windows = Platform.isWindows;
  final helper = await writeSshAskpass(
    dir,
    unixScript: r'''#!/bin/sh
printf %s "$COMMANDS_SSH_KEY_PASSPHRASE"
''',
    windowsScript:
        r'''[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
[Console]::Out.Write($env:COMMANDS_SSH_KEY_PASSPHRASE)
''',
  );
  final executable = ssh == 'ssh'
      ? 'ssh-keygen'
      : File.fromUri(
          File(ssh).parent.uri
              .resolve(windows ? 'ssh-keygen.exe' : 'ssh-keygen'),
        ).path;
  final result = await Process.run(
    executable,
    ['-p', '-N', '', '-f', key.path],
    environment: {
      'COMMANDS_SSH_KEY_PASSPHRASE': passphrase,
      'SSH_ASKPASS': helper,
      'SSH_ASKPASS_REQUIRE': 'force',
      'DISPLAY': ':0',
    },
  );
  if (result.exitCode != 0) {
    throw const SshKeyException(
      'Could not unlock the SSH key. Check its passphrase.',
    );
  }
}
