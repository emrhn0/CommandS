import 'dart:io';

import '../l10n/strings.dart';
import '../models/ssh_algorithms.dart';

/// Resolve both terminal and SFTP options against the local OpenSSH build.
class OpenSshAlgorithms {
  static const _options = {
    SshAlgorithmKind.cipher: (
      'Ciphers',
      'cipher',
      ['aes256-cbc', 'aes192-cbc', 'aes128-cbc', '3des-cbc'],
    ),
    SshAlgorithmKind.hostKey: (
      'HostKeyAlgorithms',
      'key',
      ['ssh-rsa', 'ssh-dss'],
    ),
    SshAlgorithmKind.kex: (
      'KexAlgorithms',
      'kex',
      [
        'diffie-hellman-group14-sha1',
        'diffie-hellman-group-exchange-sha1',
        'diffie-hellman-group1-sha1',
      ],
    ),
    SshAlgorithmKind.mac: (
      'MACs',
      'mac',
      ['hmac-sha1', 'hmac-sha1-96', 'hmac-md5'],
    ),
  };

  static final _queries = <(String, String), Future<Set<String>>>{};

  static String _query(SshAlgorithmKind kind) =>
      kind == SshAlgorithmKind.hostKey
      // Unlike "key", this also reports signature variants like rsa-sha2-512.
      ? 'HostKeyAlgorithms'
      : _options[kind]!.$2;

  static Future<Map<SshAlgorithmKind, Set<String>>> catalog(
    String executable,
  ) async => Map.fromEntries(
    await Future.wait([
      for (final kind in SshAlgorithmKind.values)
        _supported(
          executable,
          _query(kind),
        ).then((names) => MapEntry(kind, names)),
    ]),
  );

  static Future<Set<String>> _supported(String executable, String query) =>
      _queries.putIfAbsent((executable, query), () async {
        try {
          final result = await Process.run(executable, ['-Q', query]);
          if (result.exitCode == 0) {
            return (result.stdout as String)
                .split('\n')
                .map((line) => line.trim())
                .where(SshAlgorithms.isAlgorithmName)
                .toSet();
          }
        } on ProcessException {
          // Default settings still work if algorithm discovery fails.
        }
        return const {};
      });

  static Future<List<String>> arguments(
    String executable,
    SshAlgorithms selection,
  ) async {
    final supported = await Future.wait([
      for (final kind in SshAlgorithmKind.values)
        _supported(
          executable,
          selection[kind].isEmpty ? _options[kind]!.$2 : _query(kind),
        ),
    ]);
    final args = <String>[];
    for (final kind in SshAlgorithmKind.values) {
      final (option, _, legacy) = _options[kind]!;
      final have = supported[kind.index];
      final selected = selection[kind];
      final compatible = legacy.where(have.contains).join(',');
      // Host key preferences and user authentication are separate options.
      if (kind == SshAlgorithmKind.hostKey && compatible.isNotEmpty) {
        args.addAll(['-o', 'PubkeyAcceptedAlgorithms=+$compatible']);
      }
      if (selected.isNotEmpty) {
        final missing = selected.where((name) => !have.contains(name)).toList();
        if (missing.isNotEmpty) {
          throw StateError(
            tr('OpenSSH does not support: {algorithms}', {
              'algorithms': missing.join(', '),
            }),
          );
        }
        args.addAll(['-o', '$option=${selected.join(',')}']);
        continue;
      }
      if (compatible.isEmpty) continue;
      args.addAll(['-o', '$option=+$compatible']);
    }
    return args;
  }
}
