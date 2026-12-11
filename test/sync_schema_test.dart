import 'dart:io';

import 'package:commands/services/sync/sync_merge.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('the server accepts every kind of item the app syncs', () {
    // The last migration that sets the check on sync_items.kind wins.
    final files = Directory('supabase/migrations').listSync().whereType<File>().toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    List<String>? allowed;
    for (final f in files) {
      for (final m in RegExp(r"kind in \(([^)]*)\)").allMatches(f.readAsStringSync())) {
        allowed = RegExp(r"'([^']+)'").allMatches(m.group(1)!).map((e) => e.group(1)!).toList();
      }
    }
    expect(allowed, isNotNull);
    for (final kind in SyncKind.values) {
      expect(allowed, contains(kind.code), reason: 'add ${kind.code} to the sync_items kind check');
    }
  });
}
