import 'package:commands/models/models.dart';
import 'package:commands/services/sync/sync_crypto.dart';
import 'package:commands/services/sync/sync_merge.dart';
import 'package:flutter_test/flutter_test.dart';

// Example data only: documentation addresses and placeholder names.
SyncData _data({
  List<ConnectionFolder> folders = const [],
  List<SavedConnection> connections = const [],
  List<CredentialProfile> profiles = const [],
  List<SavedLayout> layouts = const [],
}) =>
    SyncData(folders: [...folders], connections: [...connections], profiles: [...profiles], layouts: [...layouts]);

SavedConnection _conn(String id, {String host = '192.0.2.10', String? folderId, String password = '', String? name}) => SavedConnection(
      id: id,
      name: name ?? 'DEVICE-$id',
      host: host,
      username: 'admin',
      folderId: folderId,
      password: password,
      rememberPassword: password.isNotEmpty,
    );

/// What a server returns for items another device sent.
List<SyncItem> _remote(SyncData d) => [
      for (final i in SyncCodec.encode(d))
        SyncItem(kind: i.kind, id: i.id, payload: i.payload, secrets: i.secrets, updatedAt: DateTime(2026)),
    ];

Map<String, String> _prints(SyncData d) => {for (final i in SyncCodec.encode(d)) i.key: SyncCodec.fingerprint(i)};

void main() {
  group('SyncKey', () {
    test('shows as groups and reads back, forgiving case, spaces and look-alikes', () {
      final key = SyncKey.generate();
      final shown = key.display;
      expect(shown, matches(RegExp(r'^([0-9A-Z]{4}-){12}[0-9A-Z]{4}$')));
      expect(SyncKey.parse(shown), key);
      expect(SyncKey.parse(' ${shown.toLowerCase().replaceAll('-', ' ')} '), key);
      expect(SyncKey.parse(shown.replaceAll('0', 'O').replaceAll('1', 'l')), key);
      expect(SyncKey.parse(shown.substring(1)), isNull);
      expect(SyncKey.parse('not a key'), isNull);
    });

    test('seals and opens, bound to its item; a wrong key or item fails', () {
      final key = SyncKey.generate();
      final sealed = key.seal('{"host":"192.0.2.10"}', 'user-1:connection:a');
      expect(sealed, isNot(contains('192.0.2.10')));
      expect(key.open(sealed, 'user-1:connection:a'), '{"host":"192.0.2.10"}');
      expect(() => key.open(sealed, 'user-1:connection:b'), throwsA(anything));
      expect(() => SyncKey.generate().open(sealed, 'user-1:connection:a'), throwsA(anything));
    });

    test('key check tells a right key from a wrong one', () {
      final key = SyncKey.generate();
      final check = key.checkFor('user-1');
      expect(key.matches(check, 'user-1'), isTrue);
      expect(SyncKey.generate().matches(check, 'user-1'), isFalse);
      expect(key.matches(check, 'user-2'), isFalse);
    });
  });

  group('SyncCodec', () {
    test('a legacy profile cannot erase an enable password, including on first merge', () {
      final profile = CredentialProfile(id: 'local', name: 'Lab', enablePassword: 'example-enable');
      final local = _data(profiles: [profile]);
      final legacy = _remote(_data(profiles: [CredentialProfile(id: 'remote', name: 'Lab')]));
      final decoded = SyncCodec.decode(legacy.single, profile) as CredentialProfile;
      expect(decoded.enablePassword, 'example-enable');
      final merged = SyncMerge.incoming(local, legacy, {}, firstMerge: true);
      expect(merged.data.profiles.single.id, 'remote');
      expect(merged.data.profiles.single.enablePassword, 'example-enable');
    });

    test('passwords travel apart from the item; SSH key paths never travel', () {
      final c = _conn('a', password: 'example-pass')
        ..enablePassword = 'example-enable'
        ..sshIdentity = const SshIdentity.file('id_ed25519.example');
      final item = SyncCodec.encode(_data(connections: [c])).single;
      expect(item.payload.containsKey('password'), isFalse);
      expect(item.payload.containsKey('enablePassword'), isFalse);
      expect(item.payload.containsKey('sshIdentity'), isFalse);
      expect(item.secrets, {'password': 'example-pass', 'enablePassword': 'example-enable'});
    });

    test('a changed password changes the fingerprint', () {
      final a = SyncCodec.encode(_data(connections: [_conn('a', password: 'example-one')])).single;
      final b = SyncCodec.encode(_data(connections: [_conn('a', password: 'example-two')])).single;
      expect(SyncCodec.fingerprint(a), isNot(SyncCodec.fingerprint(b)));
    });

    test('decoding keeps the local SSH key and a password the server lacks', () {
      final local = _conn('a', password: 'example-kept')..sshIdentity = const SshIdentity.vault('vault-1');
      final fromServer = SyncCodec.encode(_data(connections: [_conn('a')..rememberPassword = true])).single;
      final c = SyncCodec.decode(fromServer, local) as SavedConnection;
      expect(c.password, 'example-kept');
      expect(c.sshIdentity?.vaultId, 'vault-1');
    });
  });

  group('first sign-in', () {
    test('an empty server gets everything; nothing local is removed', () {
      final local = _data(
        folders: [ConnectionFolder(id: 'f1', name: 'CUSTOMER-A')],
        connections: [_conn('a', folderId: 'f1', password: 'example-p')],
        profiles: [CredentialProfile(id: 'p1', name: 'Network admin', username: 'admin', password: 'example-x')],
        layouts: [SavedLayout(id: 'l1', name: 'Pair', preset: 'sideBySide', connectionIds: ['a'])],
      );
      final inc = SyncMerge.incoming(local, [], {}, firstMerge: true);
      expect(inc.data.length, 4);
      expect(inc.removed, 0);
      final out = SyncMerge.outgoing(inc.data, inc.fingerprints);
      expect(out.upserts.length, 4);
      expect(out.deletions, isEmpty);
    });

    test('a second computer keeps its own items and gains the server\'s', () {
      final server = _data(connections: [_conn('a', host: '192.0.2.10')]);
      final local = _data(connections: [_conn('b', host: '198.51.100.20', password: 'example-local-only')]);
      final inc = SyncMerge.incoming(local, _remote(server), {}, firstMerge: true);
      expect(inc.data.connections.map((c) => c.id).toSet(), {'a', 'b'});
      expect(inc.data.connections.firstWhere((c) => c.id == 'b').password, 'example-local-only');
      expect(SyncMerge.outgoing(inc.data, inc.fingerprints).upserts.map((i) => i.id), ['b']);
    });

    test('the same folders and connections under other ids are kept once, with their passwords', () {
      final server = _data(
        folders: [ConnectionFolder(id: 'sf', name: 'CUSTOMER-A')],
        connections: [_conn('sa', folderId: 'sf', name: 'DEVICE-01')],
      );
      final local = _data(
        folders: [ConnectionFolder(id: 'lf', name: 'customer-a ')],
        connections: [_conn('la', folderId: 'lf', password: 'example-only-here', name: 'DEVICE-01'), _conn('lb', host: '198.51.100.30', folderId: 'lf')],
        layouts: [SavedLayout(id: 'l1', name: 'Pair', folderId: 'lf', preset: 'sideBySide', connectionIds: ['la', 'lb'])],
      );
      final inc = SyncMerge.incoming(local, _remote(server), {}, firstMerge: true);
      expect(inc.data.folders.map((f) => f.id), ['sf']);
      expect(inc.data.connections.map((c) => c.id).toSet(), {'sa', 'lb'});
      expect(inc.data.connections.firstWhere((c) => c.id == 'sa').password, 'example-only-here');
      expect(inc.data.connections.firstWhere((c) => c.id == 'lb').folderId, 'sf');
      expect(inc.data.layouts.single.folderId, 'sf');
      expect(inc.data.layouts.single.connectionIds, ['sa', 'lb']);
      expect(inc.idMap, {'lf': 'sf', 'la': 'sa'});
    });

    test('a server deletion never removes anything on the first merge', () {
      final local = _data(connections: [_conn('a')]);
      final tomb = SyncItem(kind: SyncKind.connection, id: 'a', payload: {}, deleted: true);
      final inc = SyncMerge.incoming(local, [tomb], {}, firstMerge: true);
      expect(inc.data.connections.map((c) => c.id), ['a']);
      expect(inc.removed, 0);
    });
  });

  group('later rounds', () {
    test('a server change replaces an unchanged local copy', () {
      final local = _data(connections: [_conn('a', host: '192.0.2.10')]);
      final synced = _prints(local);
      final server = _data(connections: [_conn('a', host: '192.0.2.99')]);
      final inc = SyncMerge.incoming(local, _remote(server), synced);
      expect(inc.data.connections.single.host, '192.0.2.99');
      expect(SyncMerge.outgoing(inc.data, inc.fingerprints).isEmpty, isTrue);
    });

    test('a local edit wins over a server change and is sent again', () {
      final before = _data(connections: [_conn('a', host: '192.0.2.10')]);
      final synced = _prints(before);
      final local = _data(connections: [_conn('a', host: '192.0.2.50')]);
      final server = _data(connections: [_conn('a', host: '192.0.2.99')]);
      final inc = SyncMerge.incoming(local, _remote(server), synced);
      expect(inc.data.connections.single.host, '192.0.2.50');
      expect(SyncMerge.outgoing(inc.data, inc.fingerprints).upserts.single.id, 'a');
    });

    test('a server deletion removes an unchanged item, but never one edited here', () {
      final before = _data(connections: [_conn('a'), _conn('b', host: '192.0.2.11')]);
      final synced = _prints(before);
      final local = _data(connections: [_conn('a'), _conn('b', host: '192.0.2.77')]);
      final tombs = [
        SyncItem(kind: SyncKind.connection, id: 'a', payload: {}, deleted: true),
        SyncItem(kind: SyncKind.connection, id: 'b', payload: {}, deleted: true),
      ];
      final inc = SyncMerge.incoming(local, tombs, synced);
      expect(inc.data.connections.map((c) => c.id), ['b']);
      expect(inc.removed, 1);
    });

    test('an item removed here is a deletion to send', () {
      final before = _data(connections: [_conn('a'), _conn('b', host: '192.0.2.11')]);
      final out = SyncMerge.outgoing(_data(connections: [_conn('a')]), _prints(before));
      expect(out.upserts, isEmpty);
      expect(out.deletions, ['connection:b']);
    });
  });

  group('order', () {
    SyncData ordered(List<String> folders, {int ranked = 0}) => SyncData(
        folders: [], connections: [], profiles: [], layouts: [], folderOrder: folders, folderRanked: ranked);

    test('when two orders meet, the one arranged by hand is the base, the rest follows in its order', () {
      final local = ordered(['x', 'y', 'c'], ranked: 3);
      final remote = _remote(ordered(['c', 'd'], ranked: 0));
      final result = SyncMerge.incoming(local, remote, {}, firstMerge: true);
      expect(result.data.folderOrder, ['x', 'y', 'c', 'd']);
    });

    test('an order changed only elsewhere is taken as it is', () {
      final before = ordered(['a', 'b'], ranked: 2);
      final prints = _prints(before);
      final result = SyncMerge.incoming(before, _remote(ordered(['b', 'a'], ranked: 2)), prints);
      expect(result.data.folderOrder, ['b', 'a']);
    });

    test('an order nobody changed is left alone', () {
      final before = ordered(['a', 'b'], ranked: 2);
      final result = SyncMerge.incoming(before, _remote(before), _prints(before));
      expect(result.data.folderOrder, ['a', 'b']);
      expect(result.fingerprints, _prints(before));
    });
  });
}
