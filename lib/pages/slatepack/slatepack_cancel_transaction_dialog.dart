import 'dart:async';

import 'package:flutter/material.dart';

import '../../models/slatepack_models.dart';
import '../../notifications/show_flush_bar.dart';
import '../../themes/stack_colors.dart';
import '../../utilities/exception_message.dart';
import '../../utilities/route_presentation.dart';
import '../../utilities/text_styles.dart';
import '../../utilities/util.dart';
import '../../wallets/wallet/wallet.dart';
import '../../wallets/wallet/wallet_mixin_interfaces/slatepack_interface.dart';
import '../../widgets/desktop/primary_button.dart';
import '../../widgets/desktop/secondary_button.dart';
import '../../widgets/stack_dialog.dart';
import '../wallet_view/transaction_views/dialogs/cancelling_transaction_progress_dialog.dart';
import '../wallet_view/wallet_view.dart';

bool canCancelSlateTransaction({
  required String? slateId,
  required bool isCancelled,
  required int confirmations,
}) =>
    (slateId?.trim().isNotEmpty ?? false) && !isCancelled && confirmations < 1;

/// Confirms, executes, and reports cancelling a pending slate transaction.
/// [prompt] explains what cancelling does for this transaction; the generic
/// wording is used when it is null.
Future<void> cancelSlatepackTransaction({
  required BuildContext context,
  required Wallet wallet,
  required String? slateId,
  SlatepackCancelPrompt? prompt,
}) async {
  if (wallet is! SlatepackInterface) {
    unawaited(
      showFloatingFlushBar(
        type: FlushBarType.warning,
        message: "ERROR: This wallet cannot cancel slatepack transactions",
        context: context,
      ),
    );
    return;
  }

  final id = slateId?.trim();
  if (id == null || id.isEmpty) {
    unawaited(
      showFloatingFlushBar(
        type: FlushBarType.warning,
        message:
            "Could not find ${wallet.cryptoCurrency.ticker} transaction ID",
        context: context,
      ),
    );
    return;
  }

  final proceed = await showDialog<bool>(
    context: context,
    builder: (_) => prompt == null
        ? const SlatepackCancelTransactionDialog()
        : SlatepackCancelTransactionDialog(prompt: prompt),
  );
  if (proceed != true || !context.mounted) return;

  final outcome = await runWithCurrentAwareOverlay<String>(
    context: context,
    builder: (_) => const CancellingTransactionProgressDialog(),
    action: () => wallet.cancelPendingTransactionAndPost(id),
  );
  if (outcome.aborted) return;

  final rawMessage = outcome.error != null
      ? stripExceptionPrefixes(outcome.error!)
      : stripExceptionPrefixes(outcome.value ?? "");
  final succeeded = outcome.error == null && rawMessage.isEmpty;
  if (outcome.canPresentResult && context.mounted) {
    if (succeeded) {
      await showDialog<dynamic>(
        context: context,
        builder: (_) => StackOkDialog(
          title: "Transaction cancelled",
          maxWidth: Util.isDesktop ? 400 : null,
          onOkPressed: (_) {
            Navigator.of(context)
                .popUntil(ModalRoute.withName(WalletView.routeName));
          },
        ),
      );
      unawaited(wallet.refresh());
    } else {
      await showDialog<dynamic>(
        context: context,
        builder: (_) => StackOkDialog(
          title: "Failed to cancel transaction",
          message: rawMessage.isEmpty
              ? "Failed to cancel transaction"
              : rawMessage,
          maxWidth: Util.isDesktop ? 400 : null,
        ),
      );
    }
  } else if (succeeded) {
    unawaited(wallet.refresh());
  }
}

class SlatepackCancelTransactionDialog extends StatelessWidget {
  const SlatepackCancelTransactionDialog({
    super.key,
    this.prompt = const SlatepackCancelPrompt(
      title: "Cancel this transaction?",
      message:
          "This cancels the transaction in this wallet. It may not prevent "
          "another party from completing or broadcasting it.",
      confirmLabel: "Cancel it",
    ),
  });

  final SlatepackCancelPrompt prompt;

  @override
  Widget build(BuildContext context) {
    final isDesktop = Util.isDesktop;

    return StackDialogBase(
      width: isDesktop ? 400 : null,
      padding: EdgeInsets.all(isDesktop ? 24 : 16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            prompt.title,
            style: isDesktop
                ? STextStyles.desktopH3(context)
                : STextStyles.pageTitleH2(context),
          ),
          const SizedBox(height: 12),
          Text(
            prompt.message,
            style: STextStyles.smallMed14(context).copyWith(
              color: Theme.of(context).extension<StackColors>()!.textDark3,
            ),
          ),
          const SizedBox(height: 20),
          SecondaryButton(
            label: "Go back",
            buttonHeight: isDesktop ? ButtonHeight.l : null,
            onPressed: () => Navigator.of(context).pop(false),
          ),
          const SizedBox(height: 8),
          PrimaryButton(
            label: prompt.confirmLabel,
            buttonHeight: isDesktop ? ButtonHeight.l : null,
            onPressed: () => Navigator.of(context).pop(true),
          ),
        ],
      ),
    );
  }
}
