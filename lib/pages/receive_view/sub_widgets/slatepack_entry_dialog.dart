import 'package:flutter/material.dart';

import '../../../utilities/clipboard_interface.dart';
import '../../../utilities/route_presentation.dart';
import '../../../utilities/slatepack_terms.dart';
import '../../../utilities/text_styles.dart';
import '../../../widgets/desktop/primary_button.dart';
import '../../../widgets/desktop/secondary_button.dart';
import '../../slatepack/slatepack_input_field.dart';
import '../../slatepack/slatepack_popup.dart';

Future<String?> showSlatepackEntryDialog({
  required BuildContext context,
  required SlatepackTerms terms,
  ClipboardInterface clipboard = const ClipboardWrapper(),
}) => showSlatepackPopup<String>(
  context: context,
  child: SlatepackEntryDialog(terms: terms, clipboard: clipboard),
);

/// Asks for a slatepack on mobile and pops with the text.
class SlatepackEntryDialog extends StatefulWidget {
  const SlatepackEntryDialog({
    super.key,
    required this.terms,
    this.clipboard = const ClipboardWrapper(),
  });

  final SlatepackTerms terms;
  final ClipboardInterface clipboard;

  @override
  State<SlatepackEntryDialog> createState() => _SlatepackEntryDialogState();
}

class _SlatepackEntryDialogState extends State<SlatepackEntryDialog> {
  final _controller = TextEditingController();
  final _focusNode = FocusNode();
  bool _submitting = false;

  bool get _hasText => _controller.text.trim().isNotEmpty;

  Future<void> _submit() async {
    if (_submitting) return;
    setState(() => _submitting = true);
    var popped = false;
    try {
      if (_focusNode.hasFocus) {
        _focusNode.unfocus();
        await Future<void>.delayed(const Duration(milliseconds: 75));
      }
      if (mounted && (modalRouteOfUnwatched(context)?.isCurrent ?? false)) {
        popped = true;
        Navigator.of(context).pop(_controller.text.trim());
      }
    } finally {
      if (!popped && mounted) {
        setState(() => _submitting = false);
      }
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          "Import ${widget.terms.title}",
          style: STextStyles.pageTitleH2(context),
          textAlign: TextAlign.left,
        ),
        const SizedBox(height: 12),
        SlatepackInputField(
          controller: _controller,
          focusNode: _focusNode,
          hint: "Enter ${widget.terms.payload}",
          terms: widget.terms,
          clipboard: widget.clipboard,
          onChanged: (_) => setState(() {}),
        ),
        const SizedBox(height: 16),
        PrimaryButton(
          label: "Import",
          enabled: _hasText && !_submitting,
          onPressed: _hasText && !_submitting ? _submit : null,
        ),
        const SizedBox(height: 16),
        SecondaryButton(
          label: "Cancel",
          enabled: !_submitting,
          onPressed: _submitting ? null : Navigator.of(context).pop,
        ),
      ],
    );
  }
}
