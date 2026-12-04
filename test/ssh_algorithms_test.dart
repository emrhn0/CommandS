import 'dart:io';

import 'package:commands/models/models.dart';
import 'package:commands/services/open_ssh_algorithms.dart';
import 'package:commands/services/pty_session.dart';
import 'package:commands/services/storage_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final custom = SshAlgorithms({
    SshAlgorithmKind.cipher: ['aes256-ctr', 'aes128-ctr'],
    SshAlgorithmKind.hostKey: ['rsa-sha2-512'],
    SshAlgorithmKind.kex: ['diffie-hellman-group14-sha256'],
    SshAlgorithmKind.mac: ['hmac-sha2-256'],
  });

  test('old saves use defaults and custom selections round trip through JSON and XML', () {
    final conn = SavedConnection(
      id: 'c1',
      name: 'DEVICE-01',
      host: '192.0.2.10',
    );
    expect(conn.toJson(), isNot(contains('sshAlgorithms')));
    expect(
      SavedConnection.fromJson(conn.toJson()).sshAlgorithms.isDefault,
      isTrue,
    );
    conn.sshAlgorithms = custom;
    expect(SavedConnection.fromJson(conn.toJson()).sshAlgorithms, custom);
    final storage = StorageService();
    final xml = storage.exportXml(folders: [], connections: [conn]);
    expect(storage.parseXml(xml).connections.single.sshAlgorithms, custom);
  });

  test(
    'imported names cannot supply patterns, option modifiers or shell syntax',
    () {
      final selection = SshAlgorithms.fromJson({
        'cipher': [
          'aes128-ctr',
          'aes128-ctr',
          '+aes192-ctr',
          'aes*',
          'aes128-cbc\n',
          'aes128-cbc,3des-cbc',
          '%TEMP%',
          'aes128-cbc"&',
        ],
      });
      expect(selection[SshAlgorithmKind.cipher], ['aes128-ctr']);
    },
  );

  final ssh = PtySessionController.openSshExecutable;
  test('OpenSSH and SFTP use the exact selected lists and preserve legacy defaults', () async {
    final catalog = await OpenSshAlgorithms.catalog(ssh!);
    expect(catalog[SshAlgorithmKind.hostKey], contains('rsa-sha2-512'));
    final defaults = await OpenSshAlgorithms.arguments(
      ssh,
      const SshAlgorithms.defaults(),
    );
    expect(
      defaults,
      contains('Ciphers=+aes256-cbc,aes192-cbc,aes128-cbc,3des-cbc'),
    );
    final controller = PtySessionController(
      host: '192.0.2.10',
      port: 22,
      username: 'test-user',
      sshAlgorithms: custom,
      startImmediately: false,
    );
    addTearDown(controller.dispose);
    final args = await OpenSshAlgorithms.arguments(ssh, custom);
    expect((await controller.createSftpClient()).sshOptions, args);
    expect(controller.connectionForDuplicate().sshAlgorithms, custom);
    final resolved = await Process.run(ssh, [
      '-G',
      '-F',
      'none',
      ...args,
      '192.0.2.10',
    ]);
    expect(resolved.exitCode, 0, reason: resolved.stderr.toString());
    final lines = resolved.stdout.toString().split(RegExp(r'\r?\n'));
    expect(
      lines,
      containsAll([
        'ciphers aes256-ctr,aes128-ctr',
        'hostkeyalgorithms rsa-sha2-512',
        'kexalgorithms diffie-hellman-group14-sha256',
        'macs hmac-sha2-256',
      ]),
    );
    final mixed = await OpenSshAlgorithms.arguments(
      ssh,
      SshAlgorithms({
        SshAlgorithmKind.cipher: ['aes128-ctr'],
      }),
    );
    expect(mixed, contains('Ciphers=aes128-ctr'));
    expect(
      mixed.where((arg) => !arg.startsWith('Ciphers=')),
      defaults.where((arg) => !arg.startsWith('Ciphers=')),
    );
    await expectLater(
      OpenSshAlgorithms.arguments(
        ssh,
        SshAlgorithms({
          SshAlgorithmKind.cipher: ['not-an-ssh-cipher'],
        }),
      ),
      throwsStateError,
    );
  }, skip: ssh == null);
}
