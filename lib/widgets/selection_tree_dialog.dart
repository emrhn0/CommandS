import 'package:flutter/material.dart';

import '../models/models.dart';
import '../services/sync/sync_merge.dart' show SyncData;
import '../services/workspace_store.dart';
import 'app_dialog.dart';
import 'workspace_switcher.dart';
import '../l10n/strings.dart';

class SelectionResult {
  SelectionResult({required this.connectionIds, required this.passwordIds, this.workspace});
  final Workspace? workspace;
  final Set<String> connectionIds;
  final Set<String> passwordIds; // subset of connectionIds whose password should travel too
}

/// RDM-style "pick what to bring over" screen — shown before both export
/// (which folders/connections go into the file) and import (which of the
/// parsed entries actually get added), instead of silently taking
/// everything. Every row starts checked; per-connection password toggles
/// only appear where a password actually exists to include.
///
/// With [workspace] the user also picks a workspace, starting there: the one
/// to import into or, with [listsOf], the one whose items are shown.
Future<SelectionResult?> showSelectionTreeDialog(
  BuildContext context, {
  required String title,
  required List<ConnectionFolder> folders,
  required List<SavedConnection> connections,
  bool showPasswordToggle = false,
  bool passwordsIncludedAtFirst = true,
  Workspace? workspace,
  String? workspaceLabel,
  SyncData Function(Workspace)? listsOf,
}) {
  return showDialog<SelectionResult>(
    context: context,
    builder: (_) => _SelectionTreeDialog(
      title: title,
      folders: folders,
      connections: connections,
      showPasswordToggle: showPasswordToggle,
      passwordsIncludedAtFirst: passwordsIncludedAtFirst,
      workspace: workspace,
      workspaceLabel: workspaceLabel,
      listsOf: listsOf,
    ),
  );
}

class _Row {
  _Row.folder(this.folder, this.depth) : connection = null;
  _Row.connection(this.connection, this.depth) : folder = null;
  final ConnectionFolder? folder;
  final SavedConnection? connection;
  final int depth;
}

class _SelectionTreeDialog extends StatefulWidget {
  const _SelectionTreeDialog({
    required this.title,
    required this.folders,
    required this.connections,
    required this.showPasswordToggle,
    required this.passwordsIncludedAtFirst,
    this.workspace,
    this.workspaceLabel,
    this.listsOf,
  });
  final String title;
  final List<ConnectionFolder> folders;
  final List<SavedConnection> connections;
  final bool showPasswordToggle;
  final bool passwordsIncludedAtFirst;
  final Workspace? workspace;
  final String? workspaceLabel;
  final SyncData Function(Workspace)? listsOf;

  @override
  State<_SelectionTreeDialog> createState() => _SelectionTreeDialogState();
}

class _SelectionTreeDialogState extends State<_SelectionTreeDialog> {
  late Set<String> _checkedConnections;
  late Set<String> _checkedPasswords;

  late Workspace? _workspace = widget.workspace;
  late List<ConnectionFolder> _folders = widget.folders;
  late List<SavedConnection> _connections = widget.connections;

  @override
  void initState() {
    super.initState();
    _checkAll();
  }

  void _pickWorkspace(Workspace w) => setState(() {
        _workspace = w;
        final lists = widget.listsOf?.call(w);
        if (lists == null) return;
        _folders = lists.folders;
        _connections = lists.connections;
        _checkAll();
      });

  void _checkAll() {
    _checkedConnections = _connections.map((c) => c.id).toSet();
    _checkedPasswords = widget.passwordsIncludedAtFirst
        ? _connections.where(hasCredentials).map((c) => c.id).toSet()
        : <String>{};
  }

  List<_Row> _rows() {
    final rows = <_Row>[];
    List<ConnectionFolder> foldersUnder(String? parentId) =>
        _folders.where((f) => f.parentId == parentId).toList()
          ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    List<SavedConnection> connectionsUnder(String? folderId) =>
        _connections.where((c) => c.folderId == folderId).toList()
          ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));

    void walk(String? parentId, int depth) {
      for (final folder in foldersUnder(parentId)) {
        rows.add(_Row.folder(folder, depth));
        walk(folder.id, depth + 1);
        for (final c in connectionsUnder(folder.id)) {
          rows.add(_Row.connection(c, depth + 1));
        }
      }
    }

    walk(null, 0);
    for (final c in connectionsUnder(null)) {
      rows.add(_Row.connection(c, 0));
    }
    return rows;
  }

  List<String> _descendantConnectionIds(String folderId) {
    final childFolderIds = _folders.where((f) => f.parentId == folderId).map((f) => f.id).toList();
    final direct = _connections.where((c) => c.folderId == folderId).map((c) => c.id);
    return [...direct, for (final cf in childFolderIds) ..._descendantConnectionIds(cf)];
  }

  bool? _folderState(String folderId) {
    final ids = _descendantConnectionIds(folderId);
    if (ids.isEmpty) return true;
    final checkedCount = ids.where(_checkedConnections.contains).length;
    if (checkedCount == 0) return false;
    if (checkedCount == ids.length) return true;
    return null;
  }

  void _toggleFolder(String folderId, bool check) {
    setState(() {
      for (final id in _descendantConnectionIds(folderId)) {
        if (check) {
          _checkedConnections.add(id);
        } else {
          _checkedConnections.remove(id);
        }
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final rows = _rows();
    return AppDialog(
      title: tr(widget.title),
      icon: Icons.checklist,
      width: 460,
      maxHeight: 600,
      scrollable: false,
      body: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_workspace case final w?)
            WorkspaceSelect(value: w, label: widget.workspaceLabel, onChanged: _pickWorkspace),
          Text(
            tr('{n} of {total} selected', {
              'n': _checkedConnections.length,
              'total': _connections.length,
            }),
            style: TextStyle(fontSize: 12, color: Theme.of(context).textTheme.bodySmall?.color),
          ),
          const SizedBox(height: 8),
          Flexible(
            child: rows.isEmpty
                ? Padding(
                    padding: const EdgeInsets.symmetric(vertical: 24),
                    child: Center(child: Text(tr('Nothing to show'), style: const TextStyle(fontSize: 12))),
                  )
                : ListView.builder(
                    shrinkWrap: true,
                    itemCount: rows.length,
                    itemBuilder: (context, i) {
                      final row = rows[i];
                      if (row.folder != null) {
                        final state = _folderState(row.folder!.id);
                        return Padding(
                          padding: EdgeInsets.only(left: row.depth * 16),
                          child: CheckboxListTile(
                            value: state,
                            tristate: true,
                            dense: true,
                            visualDensity: VisualDensity.compact,
                            controlAffinity: ListTileControlAffinity.leading,
                            title: Row(
                              children: [
                                const Icon(Icons.folder, size: 15),
                                const SizedBox(width: 6),
                                Text(
                                  row.folder!.name,
                                  style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                                ),
                              ],
                            ),
                            onChanged: (v) => _toggleFolder(row.folder!.id, v ?? true),
                          ),
                        );
                      }
                      final conn = row.connection!;
                      final checked = _checkedConnections.contains(conn.id);
                      final hasPassword = hasCredentials(conn);
                      return Padding(
                        padding: EdgeInsets.only(left: row.depth * 16),
                        child: CheckboxListTile(
                          value: checked,
                          dense: true,
                          visualDensity: VisualDensity.compact,
                          controlAffinity: ListTileControlAffinity.leading,
                          title: Text(conn.label, style: const TextStyle(fontSize: 12)),
                          secondary: widget.showPasswordToggle && hasPassword
                              ? IconButton(
                                  tooltip: _checkedPasswords.contains(conn.id)
                                      ? tr('Password will be included')
                                      : tr('Password will be excluded'),
                                  icon: Icon(
                                    _checkedPasswords.contains(conn.id) ? Icons.lock : Icons.lock_open,
                                    size: 16,
                                  ),
                                  onPressed: () => setState(() {
                                    if (_checkedPasswords.contains(conn.id)) {
                                      _checkedPasswords.remove(conn.id);
                                    } else {
                                      _checkedPasswords.add(conn.id);
                                    }
                                  }),
                                )
                              : null,
                          onChanged: (v) => setState(() {
                            if (v ?? false) {
                              _checkedConnections.add(conn.id);
                            } else {
                              _checkedConnections.remove(conn.id);
                            }
                          }),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('Cancel'))),
        ElevatedButton(
          onPressed: _checkedConnections.isEmpty
              ? null
              : () => Navigator.pop(
                  context,
                  SelectionResult(connectionIds: _checkedConnections, passwordIds: _checkedPasswords, workspace: _workspace),
                ),
          child: Text(tr('Confirm ({n})', {'n': _checkedConnections.length})),
        ),
      ],
    );
  }
}

/// Whether a connection carries anything secret that an import or export
/// could take along: a password, an enable password, or a link to a saved
/// credential profile.
bool hasCredentials(SavedConnection c) =>
    c.password.isNotEmpty || c.enablePassword.isNotEmpty || c.credentialProfileId != null;
