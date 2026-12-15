import 'package:flutter/material.dart';

import '../l10n/strings.dart';
import 'app_dialog.dart';

/// Login and enable passwords have independent visibility and keep spaces intact.
class CredentialPasswordField extends StatefulWidget {
  const CredentialPasswordField({
    super.key,
    required this.label,
    required this.controller,
    required this.hint,
    this.fieldKey,
    this.onSubmitted,
  });

  final String label;
  final TextEditingController controller;
  final String hint;
  final Key? fieldKey;
  final ValueChanged<String>? onSubmitted;

  @override
  State<CredentialPasswordField> createState() => _CredentialPasswordFieldState();
}

class _CredentialPasswordFieldState extends State<CredentialPasswordField> {
  bool _obscure = true;

  @override
  Widget build(BuildContext context) => LabeledField(
    label: widget.label,
    child: ValueListenableBuilder<TextEditingValue>(
      valueListenable: widget.controller,
      builder: (context, value, _) {
        final warnings = [
          if (value.text.startsWith(' ')) tr('Password starts with a space.'),
          if (value.text.endsWith(' ')) tr('Password ends with a space.'),
        ];
        final warningColor = Theme.of(context).colorScheme.error;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              key: widget.fieldKey,
              controller: widget.controller,
              obscureText: _obscure,
              onSubmitted: widget.onSubmitted,
              decoration: InputDecoration(
                hintText: tr(widget.hint),
                suffixIcon: IconButton(
                  icon: Icon(_obscure ? Icons.visibility_off_outlined : Icons.visibility_outlined, size: 16),
                  tooltip: _obscure ? tr('Show password') : tr('Hide password'),
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints.tightFor(width: 30, height: 30),
                  style: IconButton.styleFrom(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                  onPressed: () => setState(() => _obscure = !_obscure),
                ),
              ),
            ),
            for (final warning in warnings)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(Icons.warning_amber_rounded, size: 14, color: warningColor),
                    const SizedBox(width: 4),
                    Expanded(child: Text(warning, style: TextStyle(fontSize: 11, color: warningColor))),
                  ],
                ),
              ),
          ],
        );
      },
    ),
  );
}
