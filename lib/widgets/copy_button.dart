import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../l10n/strings.dart';

/// Copies [text], then says so on the button itself for a moment. It keeps
/// its width meanwhile, so nothing beside it moves.
class CopyButton extends StatefulWidget {
  const CopyButton({super.key, required this.text, this.label = 'Copy', this.outlined = false});

  final String text;
  final String label;
  final bool outlined;

  @override
  State<CopyButton> createState() => _CopyButtonState();
}

class _CopyButtonState extends State<CopyButton> {
  bool _copied = false;

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: widget.text));
    if (!mounted) return;
    setState(() => _copied = true);
    await Future<void>.delayed(const Duration(seconds: 2));
    if (mounted) setState(() => _copied = false);
  }

  Widget _face(IconData icon, String text, [Color? color]) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [Icon(icon, size: 16, color: color), const SizedBox(width: 8), Flexible(child: Text(text))],
      );

  @override
  Widget build(BuildContext context) {
    final child = IndexedStack(
      index: _copied ? 1 : 0,
      alignment: Alignment.center,
      children: [
        _face(Icons.copy_rounded, tr(widget.label)),
        _face(Icons.check_rounded, tr('Copied'), const Color(0xFF3FB950)),
      ],
    );
    return widget.outlined
        ? OutlinedButton(onPressed: _copy, child: child)
        : TextButton(onPressed: _copy, child: child);
  }
}
