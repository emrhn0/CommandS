import 'dart:convert';
import 'dart:io';

import 'package:commands/models/models.dart';
import 'package:commands/providers/app_state.dart';
import 'package:commands/services/password_vault.dart';
import 'package:commands/services/pty_session.dart';
import 'package:commands/services/ssh_identity_file.dart';
import 'package:commands/services/ssh_key_vault.dart';
import 'package:commands/services/ssh_options.dart';
import 'package:commands/services/storage_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    PasswordVault.storeOverride = MemoryKeyStore();
  });

  test(
    'legacy connections and profiles load without explicit SSH authentication',
    () {
      final connection = SavedConnection.fromJson({
        'id': 'device',
        'name': 'DEVICE-01',
        'host': '192.0.2.10',
      });
      final profile = CredentialProfile.fromJson({
        'id': 'profile',
        'name': 'PROFILE-01',
        'password': 'test-password',
      });
      expect(connection.sshIdentity, isNull);
      expect(connection.sshForwardAgent, isFalse);
      expect(SavedConnection.fromJson(connection.toJson()).sshForwardAgent, isFalse);
      connection.sshForwardAgent = null;
      expect(SavedConnection.fromJson(connection.toJson()).sshForwardAgent, isNull);
      expect(profile.sshIdentity, isNull);
      expect(profile.password, 'test-password');
    },
  );

  test('loads encrypted key passphrases and forwarding settings without exporting secrets', () async {
    final identity = await SshKeyVault.withPassphrase(
      const SshIdentity.file('/fixtures/test identity'),
      'test passphrase',
    );
    final connection = SavedConnection(
      name: 'DEVICE-01',
      host: '192.0.2.10',
      sshIdentity: identity,
      sshForwardAgent: true,
    );
    final profile = CredentialProfile(
      name: 'PROFILE-01',
      sshIdentity: identity,
    );
    final storage = StorageService();
    await storage.saveConnections([connection]);
    await storage.saveProfiles([profile]);
    final prefs = await SharedPreferences.getInstance();
    for (final key in ['commands.connections', 'commands.credentialProfiles']) {
      final snapshot = prefs.getString(key)!;
      expect(snapshot, contains('passphraseEnc'));
      expect(snapshot, isNot(contains('test passphrase')));
    }
    final restored = (await StorageService().loadConnections()).single;
    expect(restored.sshForwardAgent, isTrue);
    expect(
      await SshKeyVault.unlockPassphrase(restored.sshIdentity!),
      'test passphrase',
    );
    final savedProfile = (await StorageService().loadProfiles()).single;
    expect(
      await SshKeyVault.unlockPassphrase(savedProfile.sshIdentity!),
      'test passphrase',
    );
    final export = storage.exportJson(folders: [], connections: [restored]);
    expect(export, contains('sshIdentity'));
    expect(export, isNot(contains('passphraseEnc')));
    expect(jsonEncode(savedProfile.toJson()), isNot(contains('passphraseEnc')));
  });

  test(
    'inherits a profile key, and keeps it when the profile is removed',
    () async {
      final app = AppState();
      await app.ready;
      addTearDown(app.dispose);
      final identity = await SshKeyVault.withPassphrase(
        const SshIdentity.vault('key-1'),
        'test passphrase',
      );
      final profile = CredentialProfile(
        name: 'PROFILE-01',
        username: 'test-user',
        sshIdentity: identity,
      );
      await app.upsertProfile(profile);
      final connection = SavedConnection(
        name: 'DEVICE-01',
        host: '192.0.2.10',
        credentialProfileId: profile.id,
        sshForwardAgent: false,
      );
      await app.upsertConnection(connection);
      expect(app.resolved(connection).sshIdentity, same(identity));
      expect(app.resolved(connection).sshForwardAgent, isFalse);
      final clone = await app.cloneConnection(connection.id);
      expect(app.resolved(clone).sshIdentity, same(identity));
      expect(clone.sshForwardAgent, isFalse);
      await app.deleteProfile(profile.id);
      final reloaded = (await StorageService().loadConnections()).firstWhere((c) => c.id == connection.id);
      expect(reloaded.credentialProfileId, isNull);
      expect(reloaded.sshIdentity?.vaultId, 'key-1');
      expect(
        await SshKeyVault.unlockPassphrase(reloaded.sshIdentity!),
        'test passphrase',
      );
      expect(reloaded.sshForwardAgent, isFalse);
    },
  );

  final ssh = Platform.isWindows
      ? '${Platform.environment['SystemRoot'] ?? r'C:\Windows'}\\System32\\OpenSSH\\ssh.exe'
      : '/usr/bin/ssh';
  final keygen = File.fromUri(
    File(ssh).parent.uri
        .resolve(Platform.isWindows ? 'ssh-keygen.exe' : 'ssh-keygen'),
  ).path;
  test('OpenSSH uses the selected key before password and honors agent forwarding', () async {
    final dir = await Directory.systemTemp.createTemp('commands_ssh_options_');
    addTearDown(() => dir.delete(recursive: true));
    final key = await File.fromUri(dir.uri.resolve('identity with spaces')).create();
    final config = await File.fromUri(dir.uri.resolve('config')).create();
    for (final forward in [false, true]) {
      final args = sshAuthenticationOptions(identityFile: key.path, forwardAgent: forward, hasPassword: true);
      final effective = await Process.run(ssh, ['-G', '-F', config.path, ...args, '192.0.2.10']);
      expect(effective.exitCode, 0, reason: '${effective.stderr}');
      expect(effective.stdout, contains('identityfile ${key.path}'));
      expect(effective.stdout, contains('identitiesonly yes'));
      expect(effective.stdout, contains('preferredauthentications publickey,keyboard-interactive,password'));
      expect(effective.stdout, contains('forwardagent ${forward ? 'yes' : 'no'}'));
    }
  }, skip: !File(ssh).existsSync());
  test(
    'opens an encrypted key locally from a path and the vault using OpenSSH',
    () async {
      final fixture = await Directory.systemTemp.createTemp(
        'commands_key_test_',
      );
      addTearDown(() => fixture.delete(recursive: true));
      final original = File.fromUri(fixture.uri.resolve('test identity'));
      final generated = await Process.run(keygen, [
        '-q',
        '-t',
        'ed25519',
        '-C',
        'test-fixture',
        '-N',
        'fixture passphrase',
        '-f',
        original.path,
      ]);
      expect(generated.exitCode, 0, reason: '${generated.stderr}');
      final originalBytes = await original.readAsBytes();
      final item = await SshKeyVault.importKey(original, name: 'KEY-01');
      final prefs = await SharedPreferences.getInstance();
      final entry = prefs.getString('commands.sshKey.${item.id}')!;
      expect(entry, contains('keyEnc'));
      expect(entry, isNot(contains('PRIVATE KEY')));
      expect((await SshKeyVault.list()).single.name, 'KEY-01');

      final identities = [
        SshIdentity.file(original.path),
        SshIdentity.vault(item.id),
      ];
      for (final id in identities) {
        final scratch = await fixture.createTemp('scratch_');
        final secured = await SshKeyVault.withPassphrase(
          id,
          'fixture passphrase',
        );
        final prepared = await prepareSshIdentity(secured, scratch, ssh);
        expect(prepared, startsWith(scratch.path));
        final publicKey = await Process.run(keygen, [
          '-y',
          '-P',
          '',
          '-f',
          prepared,
        ]);
        expect(publicKey.exitCode, 0, reason: '${publicKey.stderr}');
        final expected = await File('${original.path}.pub').readAsString();
        expect(publicKey.stdout.toString().trim(), expected.trim());
        await scratch.delete(recursive: true);
      }
      expect(await original.readAsBytes(), originalBytes);
      final bad = await SshKeyVault.withPassphrase(
        SshIdentity.vault(item.id),
        'wrong passphrase',
      );
      await expectLater(
        prepareSshIdentity(bad, await fixture.createTemp('wrong_'), ssh),
        throwsA(isA<SshKeyException>()),
      );
      await SshKeyVault.remove(item.id);
      expect(await SshKeyVault.list(), isEmpty);
    },
    skip: !File(keygen).existsSync(),
  );
  test('the temporary key copy is removed while the session goes on', () async {
    final scratch = Directory.systemTemp.createTempSync('commands-identity-');
    addTearDown(() => scratch.deleteSync(recursive: true));
    final key = File('${scratch.path}/identity/key')..createSync(recursive: true);
    final launcher = File('${scratch.path}/connect.cmd')..writeAsStringSync('');
    PtySessionController.scheduleIdentityRemoval(scratch, after: Duration.zero);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(key.existsSync(), isFalse);
    expect(launcher.existsSync(), isTrue);
  });
}