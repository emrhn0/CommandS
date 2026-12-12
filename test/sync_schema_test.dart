import 'dart:io';

import 'package:commands/services/sync/sync_merge.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('the server accepts every kind of item the app syncs', () {
    // The last migration that sets the check on a table's kind wins.
    final files = Directory('supabase/migrations').listSync().whereType<File>().toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    final allowed = <String, List<String>>{};
    for (final f in files) {
      final pattern = RegExp(r"table (?:if not exists )?public\.(\w+)[^;]*?kind in \(([^)]*)\)");
      for (final m in pattern.allMatches(f.readAsStringSync())) {
        allowed[m.group(1)!] = [for (final e in RegExp(r"'([^']+)'").allMatches(m.group(2)!)) e.group(1)!];
      }
    }
    for (final table in ['sync_items', 'sync_items_linked', 'sync_workspace_items']) {
      for (final kind in SyncKind.values) {
        expect(allowed[table], contains(kind.code), reason: 'add ${kind.code} to the $table kind check');
      }
    }
  });
}
