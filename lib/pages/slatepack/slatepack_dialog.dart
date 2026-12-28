import 'dart:async';
import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:share_plus/share_plus.dart';

import '../../models/slatepack_models.dart';
import '../../notifications/show_flush_bar.dart';
import '../../themes/stack_colors.dart';
import '../../utilities/assets.dart';
import '../../utilities/clipboard_interface.dart';
import '../../utilities/exception_message.dart';
import '../../utilities/logger.dart';
import '../../utilities/slatepack_terms.dart';
import '../../utilities/text_styles.dart';
import '../../utilities/util.dart';
import '../../widgets/conditional_parent.dart';
import '../../widgets/desktop/primary_button.dart';
import '../../widgets/desktop/secondary_button.dart';
import '../../widgets/detail_item.dart';
import '../../widgets/rounded_container.dart';
import '../../widgets/rounded_white_container.dart';
import 'slatepack_popup.dart';
import 'slatepack_qr.dart';

String slatepackMonospaceFontFamily(TargetPlatform platform) =>
    switch (platform) {
      TargetPlatform.iOS || TargetPlatform.macOS => 'Menlo',
      TargetPlatform.windows => 'Consolas',
      TargetPlatform.android ||
      TargetPlatform.fuchsia ||
      TargetPlatform.linux => 'monospace',
    };

/// Shows a slatepack the user has to pass to the other party.
Future<void> showSlatepackDialog({
  required BuildContext context,
  required SlatepackTerms terms,
  required SlatepackResult result,
  required bool supportsEncryption,
  String? formattedAmount,
  String? formattedFee,
  bool waitForDismissalAnimation = false,
}) {
  return showSlatepackPopup<void>(
    context: context,
    barrierDismissible: false,
    waitForDismissalAnimation: waitForDismissalAnimation,
    child: SlatepackDialog.fromResult(
      terms: terms,
      result: result,
      showEncryptionStatus: supportsEncryption,
      formattedAmount: formattedAmount,
      formattedFee: formattedFee,
    ),
  );
}

/// One dialog for every slatepack the wallet hands out (S1, S2):
/// copy, share on mobile/iPad or save to file on desktop, and a QR code when
/// the text is short enough.
class SlatepackDialog extends StatefulWidget {
  const SlatepackDialog({
    super.key,
    required this.terms,
    required this.slatepack,
    required this.state,
    this.slateId,
    this.isEncrypted = false,
    this.showEncryptionStatus = true,
    this.formattedAmount,
    this.formattedFee,
    this.clipboard = const ClipboardWrapper(),
  });

  factory SlatepackDialog.fromResult({
    Key? key,
    required SlatepackTerms terms,
    required SlatepackResult result,
    ClipboardInterface clipboard = const ClipboardWrapper(),
    bool showEncryptionStatus = true,
    String? formattedAmount,
    String? formattedFee,
  }) {
    final slatepack = ArgumentError.checkNotNull(
      result.slatepack,
      'result.slatepack',
    );
    return SlatepackDialog(
      key: key,
      terms: terms,
      slatepack: slatepack,
      state: result.state,
      slateId: result.slateId,
      isEncrypted: result.wasEncrypted ?? false,
      showEncryptionStatus: showEncryptionStatus,
      formattedAmount: formattedAmount,
      formattedFee: formattedFee,
      clipboard: clipboard,
    );
  }

  final SlatepackTerms terms;
  final String slatepack;
  final SlateState state;
  final String? slateId;
  final bool isEncrypted;
  final bool showEncryptionStatus;
  final String? formattedAmount;
  final String? formattedFee;
  final ClipboardInterface clipboard;

  String get title => switch (state) {
    SlateState.s1 => "Send ${terms.title}",
    SlateState.s2 => "Response ${terms.title}",
    _ => terms.title,
  };

  String get instructions => switch (state) {
    SlateState.s1 =>
      "1. Share this ${terms.noun} with the recipient\n"
          "2. Wait for them to return the response ${terms.noun}\n"
          "3. Import their response on the "
          "${terms.title} screen to finalize the "
          "transaction\n\n"
          "The funds stay locked until the transaction is finalized or "
          "cancelled.",
    SlateState.s2 =>
      "Return this ${terms.noun} to the sender. They finalize and broadcast "
          "the transaction.",
    _ => "Pass this ${terms.noun} to the other party.",
  };

  /// `<slateId>.<state>.<extension>`, e.g. `0436...a1.S1.slatepack`.
  String get fileName {
    final id = (slateId == null || slateId!.isEmpty) ? terms.noun : slateId!;
    final suffix = state == SlateState.unknown ? "" : ".${state.code}";
    return "$id$suffix.${terms.fileExtension}";
  }

  @override
  State<SlatepackDialog> createState() => _SlatepackDialogState();
}

class _SlatepackDialogState extends State<SlatepackDialog> {
  bool _busy = false;

  Future<void> _copy(BuildContext context) async {
    await widget.clipboard.setData(ClipboardData(text: widget.slatepack));
    if (context.mounted) {
      await showFloatingFlushBar(
        type: FlushBarType.info,
        message: "${widget.terms.title} copied to clipboard",
        iconAsset: Assets.svg.copy,
        context: context,
      );
    }
  }

  /// [context] is the Share button's. An iPad anchors the share sheet to the
  /// button's rect and will not open it without one.
  Future<void> _share(BuildContext context) async {
    if (_busy) return;
    _busy = true;
    final box = context.findRenderObject();
    final origin = box is RenderBox && box.hasSize
        ? box.localToGlobal(Offset.zero) & box.size
        : null;
    ({FlushBarType type, String message})? toast;
    try {
      await SharePlus.instance.share(
        ShareParams(
          text: widget.slatepack,
          subject: widget.title,
          sharePositionOrigin: origin,
        ),
      );
    } catch (e, s) {
      Logging.instance.e(
        "Sharing ${widget.terms.noun} failed",
        error: e,
        stackTrace: s,
      );
      toast = (
        type: FlushBarType.warning,
        message:
            "Could not share the ${widget.terms.noun}: "
            "${stripExceptionPrefixes(e)}",
      );
    } finally {
      _busy = false;
    }
    if (toast != null && context.mounted) {
      unawaited(
        showFloatingFlushBar(
          type: toast.type,
          message: toast.message,
          context: context,
        ),
      );
    }
  }

  Future<void> _save(BuildContext context) async {
    if (_busy) return;
    _busy = true;
    ({FlushBarType type, String message})? toast;
    try {
      final path = await FilePicker.platform.saveFile(
        dialogTitle: "Save ${widget.terms.noun}",
        fileName: widget.fileName,
        bytes: Uint8List.fromList(utf8.encode(widget.slatepack)),
        lockParentWindow: true,
      );
      if (path != null) {
        toast = (type: FlushBarType.success, message: "Saved to $path");
      }
    } catch (e, s) {
      Logging.instance.e(
        "Saving ${widget.terms.noun} failed",
        error: e,
        stackTrace: s,
      );
      toast = (
        type: FlushBarType.warning,
        message:
            "Could not save the ${widget.terms.noun}: "
            "${stripExceptionPrefixes(e)}",
      );
    } finally {
      _busy = false;
    }
    if (toast != null && context.mounted) {
      unawaited(
        showFloatingFlushBar(
          type: toast.type,
          message: toast.message,
          context: context,
        ),
      );
    }
  }

  Widget _icon(BuildContext context, String asset) => SvgPicture.asset(
    asset,
    width: 14,
    height: 14,
    colorFilter: ColorFilter.mode(
      Theme.of(context).extension<StackColors>()!.buttonTextSecondary,
      BlendMode.srcIn,
    ),
  );

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<StackColors>()!;
    final isDesktop = Util.isDesktop;

    return SlatepackPopupLayout(
      title: widget.title,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          RoundedContainer(
            color: colors.textFieldDefaultBG,
            child: Text(
              widget.instructions,
              style: STextStyles.w400_14(context),
            ),
          ),
          const SizedBox(height: 12),
          if (widget.showEncryptionStatus) ...[
            Row(
              children: [
                SvgPicture.asset(
                  widget.isEncrypted ? Assets.svg.lock : Assets.svg.lockOpen,
                  width: 14,
                  height: 14,
                  colorFilter: ColorFilter.mode(
                    colors.infoItemIcons,
                    BlendMode.srcIn,
                  ),
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    widget.isEncrypted
                        ? "Encrypted to the other party's address"
                        : "Not encrypted",
                    style: STextStyles.label(context),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
          ],
          if (widget.formattedAmount != null ||
              widget.formattedFee != null) ...[
            ConditionalParent(
              condition: isDesktop,
              builder: (child) => RoundedWhiteContainer(
                borderColor: colors.backgroundAppBar,
                padding: EdgeInsets.zero,
                child: child,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (widget.formattedAmount != null)
                    DetailItem(
                      title: "Amount",
                      detail: widget.formattedAmount!,
                    ),
                  if (widget.formattedAmount != null &&
                      widget.formattedFee != null)
                    const DetailDivider(),
                  if (widget.formattedFee != null)
                    DetailItem(title: "Fee", detail: widget.formattedFee!),
                ],
              ),
            ),
            const SizedBox(height: 12),
          ],
          Center(
            child: SlatepackQr(data: widget.slatepack, noun: widget.terms.noun),
          ),
          const SizedBox(height: 12),
          RoundedWhiteContainer(
            borderColor: isDesktop ? colors.backgroundAppBar : null,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  widget.terms.title,
                  style: STextStyles.itemSubtitle(context),
                ),
                const SizedBox(height: 8),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 200),
                  child: SingleChildScrollView(
                    child: SelectableText(
                      widget.slatepack,
                      style: STextStyles.w400_14(context).copyWith(
                        fontFamily: slatepackMonospaceFontFamily(
                          Theme.of(context).platform,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          LayoutBuilder(
            builder: (context, constraints) {
              final canShare =
                  Util.layoutPlatform.isAndroid || Util.layoutPlatform.isIOS;
              final scaledText = MediaQuery.textScalerOf(context).scale(16);
              final useOneColumn =
                  (constraints.maxWidth < 260 && scaledText > 16) ||
                  constraints.maxWidth < 200;

              final copy = SecondaryButton(
                label: "Copy",
                buttonHeight: isDesktop ? ButtonHeight.l : null,
                icon: _icon(context, Assets.svg.copy),
                onPressed: () => _copy(context),
              );
              final secondaryAction = canShare
                  ? Builder(
                      builder: (context) => SecondaryButton(
                        label: "Share",
                        buttonHeight: isDesktop ? ButtonHeight.l : null,
                        icon: _icon(context, Assets.svg.share),
                        onPressed: () => _share(context),
                      ),
                    )
                  : SecondaryButton(
                      label: "Save",
                      buttonHeight: isDesktop ? ButtonHeight.l : null,
                      icon: _icon(context, Assets.svg.downloadFolder),
                      onPressed: () => _save(context),
                    );

              if (useOneColumn) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [copy, const SizedBox(height: 12), secondaryAction],
                );
              }

              return Row(
                children: [
                  Expanded(child: copy),
                  const SizedBox(width: 12),
                  Expanded(child: secondaryAction),
                ],
              );
            },
          ),
          const SizedBox(height: 16),
          PrimaryButton(
            label: "Done",
            buttonHeight: isDesktop ? ButtonHeight.l : null,
            onPressed: Navigator.of(context).pop,
          ),
        ],
      ),
    );
  }
}
