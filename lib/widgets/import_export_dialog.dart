import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/models.dart';
import '../providers/app_state.dart';
import '../services/rdm_import.dart';
import '../services/storage_service.dart';
import 'selection_tree_dialog.dart';
import 'app_dialog.dart';
import '../l10n/strings.dart';

Future<void> showExportDialog(BuildContext context) async {
  final app = context.read<AppState>();
  if (app.connections.isEmpty && app.workspaces.visible.length < 2) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('No connections to export yet.'))));
    return;
  }

  final picked = await showSelectionTreeDialog(
    context,
    title: 'Export connections',
    folders: app.folders,
    connections: app.connections,
    // Passwords leave the computer in plain text only when the user asks
    // for it, connection by connection.
    showPasswordToggle: true,
    passwordsIncludedAtFirst: false,
    workspace: app.workspaces.current,
    workspaceLabel: tr('Export from'),
    listsOf: app.listsOf,
  );
  if (picked == null) return;

  if (!context.mounted) return;
  final format = await showDialog<String>(
    context: context,
    builder: (ctx) => AppDialog(
      title: tr('Export format'),
      icon: Icons.file_upload_outlined,
      width: 380,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final (key, label, hint, icon) in const [
            ('json', 'JSON', 'Everything, for importing into CommandS again', Icons.data_object),
            ('xml', 'XML', 'Folders and connections', Icons.code),
            ('csv', 'CSV (Excel/Sheets)', 'One row per connection', Icons.table_chart_outlined),
          ])
            ListTile(
              dense: true,
              leading: Icon(icon, size: 18),
              title: Text(tr(label), style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500)),
              subtitle: Text(tr(hint), style: const TextStyle(fontSize: 11.5)),
              onTap: () => Navigator.pop(ctx, key),
            ),
        ],
      ),
      actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Cancel')))],
    ),
  );
  if (format == null) return;

  final from = app.listsOf(picked.workspace!);
  final String content;
  if (format == 'xml') {
    content = app.exportAllXml(from: from, connectionIds: picked.connectionIds, passwordIds: picked.passwordIds);
  } else if (format == 'csv') {
    content = app.exportAllCsv(from: from, connectionIds: picked.connectionIds, passwordIds: picked.passwordIds);
  } else {
    content = app.exportAll(from: from, connectionIds: picked.connectionIds, passwordIds: picked.passwordIds);
  }

  final path = await FilePicker.platform.saveFile(
    dialogTitle: tr('Export CommandS connections'),
    fileName: 'commands-export.$format',
    type: FileType.custom,
    allowedExtensions: [format],
  );
  if (path == null) return;
  final file = File(path.endsWith('.$format') ? path : '$path.$format');
  await file.writeAsString(content);
  if (context.mounted) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(tr('Exported to {path}', {'path': file.path}))));
  }
}

Future<void> showImportDialog(BuildContext context) async {
  final app = context.read<AppState>();
  final result = await FilePicker.platform.pickFiles(
    dialogTitle: tr('Import connections (CommandS JSON/XML/CSV or Remote Desktop Manager JSON)'),
    type: FileType.custom,
    allowedExtensions: ['json', 'xml', 'csv'],
  );
  if (result == null || result.files.single.path == null) return;
  final file = File(result.files.single.path!);
  final storage = StorageService();

  try {
    final raw = await file.readAsString();
    final isXml = file.path.toLowerCase().endsWith('.xml');
    final isCsv = file.path.toLowerCase().endsWith('.csv');

    if (isCsv) {
      final parsed = storage.parseCsv(raw);
      if (!context.mounted) return;
      await _confirmAndImportParsed(context, app, parsed.folders, parsed.connections);
      return;
    }

    if (isXml) {
      final parsed = storage.parseXml(raw);
      if (parsed.folders.isEmpty && parsed.connections.isEmpty) {
        throw FormatException(
          tr(
            "This XML doesn't look like a CommandS export (no <Connection>/<Folder> elements found). "
            "CommandS's own XML import only round-trips its own export — for Remote Desktop Manager, "
            'export as JSON instead, or as CSV if you need passwords included.',
          ),
        );
      }
      if (!context.mounted) return;
      await _confirmAndImportParsed(context, app, parsed.folders, parsed.connections, layouts: parsed.layouts);
      return;
    }

    final doc = jsonDecode(raw) as Map<String, dynamic>;
    if (looksLikeRdmExport(doc)) {
      final rdm = parseRdmExport(doc);
      if (!context.mounted) return;
      final picked = await showSelectionTreeDialog(
        context,
        title: 'Import from Remote Desktop Manager',
        folders: rdm.folders,
        connections: rdm.connections,
        showPasswordToggle: false,
        workspace: app.workspaces.current,
        workspaceLabel: tr('Import into'),
      );
      if (picked == null) return;
      await app.switchWorkspace(picked.workspace!.id);
      final chosen = RdmImportResult(
        folders: rdm.folders,
        connections: rdm.connections.where((c) => picked.connectionIds.contains(c.id)).toList(),
        skippedUnsupported: rdm.skippedUnsupported,
        passwordsNotImported: rdm.passwordsNotImported,
      );
      await app.importRdm(chosen);
      if (!context.mounted) return;
      final parts = <String>[
        tr('Imported {n} connection(s)', {'n': chosen.connections.length}),
      ];
      if (rdm.skippedUnsupported > 0) {
        parts.add(tr('{n} skipped (unsupported type)', {'n': rdm.skippedUnsupported}));
      }
      if (rdm.passwordsNotImported > 0) {
        parts.add(
          tr(
            "{n} password(s) are AES-encrypted by RDM's own vault and can't be decrypted from this file "
            '(true for JSON or XML alike) — re-enter them, or export from RDM as CSV/spreadsheet with '
            'credentials revealed and import that instead',
            {'n': rdm.passwordsNotImported},
          ),
        );
      }
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(parts.join('. ')), duration: const Duration(seconds: 6)));
    } else {
      final parsed = storage.parseJson(raw);
      if (!context.mounted) return;
      await _confirmAndImportParsed(
        context,
        app,
        parsed.folders,
        parsed.connections,
        layouts: parsed.layouts,
      );
    }
  } catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(tr('Import failed: {error}', {'error': e}))));
    }
  }
}

Future<void> _confirmAndImportParsed(
  BuildContext context,
  AppState app,
  List<ConnectionFolder> folders,
  List<SavedConnection> connections, {
  List<SavedLayout> layouts = const [],
}) async {
  final picked = await showSelectionTreeDialog(
    context,
    title: 'Import connections',
    folders: folders,
    connections: connections,
    showPasswordToggle: true,
    workspace: app.workspaces.current,
    workspaceLabel: tr('Import into'),
  );
  if (picked == null) return;
  await app.switchWorkspace(picked.workspace!.id);
  final chosenConnections = connections.where((c) => picked.connectionIds.contains(c.id)).map((c) {
    if (!picked.passwordIds.contains(c.id)) {
      c.password = '';
      c.rememberPassword = false;
      c.enablePassword = '';
      // A profile link would bring this computer's saved credentials to
      // whatever host the file names.
      c.credentialProfileId = null;
    }
    return c;
  }).toList();
  await app.importParsed(folders, chosenConnections, parsedLayouts: layouts);
  if (context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(tr('Imported {n} connection(s)', {'n': chosenConnections.length}))),
    );
  }
}
