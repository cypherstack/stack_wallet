import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../models/isar/models/blockchain_data/utxo.dart';
import '../../pages_desktop_specific/desktop_home_view.dart';
import '../../route_generator.dart';
import '../../themes/stack_colors.dart';
import '../../utilities/amount/amount.dart';
import '../../utilities/amount/amount_formatter.dart';
import '../../utilities/text_styles.dart';
import '../../utilities/util.dart';
import '../../wallets/models/tx_data.dart';
import '../../wallets/wallet/impl/zcash_wallet.dart';
import '../../wallets/wallet/intermediate/zcash_send.dart';
import '../../widgets/custom_loading_overlay.dart';
import '../../widgets/desktop/desktop_dialog.dart';
import '../../widgets/desktop/desktop_dialog_close_button.dart';
import '../../widgets/desktop/secondary_button.dart';
import '../../widgets/stack_dialog.dart';
import '../send_view/confirm_transaction_view.dart';

/// Moves [coins], transparent coins of [wallet] that the user chose in coin
/// control, to the wallet's Ironwood funds. The transaction is prepared
/// under a dialog that the user can cancel, and is then shown for
/// confirmation as a send is. [onPrepared] is called before it is shown, and
/// [onSuccess] once it was handed to a node.
Future<void> moveZcashCoinsToIronwood(
  BuildContext context, {
  required ZcashWallet wallet,
  required Iterable<UTXO> coins,
  VoidCallback? onPrepared,
  required VoidCallback onSuccess,
}) async {
  final outpoints = {for (final coin in coins) '${coin.txid}:${coin.vout}'};
  final cancellation = ZcashPreparationCancellation();
  final navigator = Navigator.of(context, rootNavigator: true);
  TxData? prepared;
  Object? failure;
  var waiting = true;
  var finished = false;
  // The dialog is taken away by its own route. A route put over it, as the
  // lock screen of an app that locked while the move was prepared, stays,
  // and the dialog waits under it: what follows is shown once it is gone.
  late final DialogRoute<void> dialog;
  void close() {
    if (dialog.isActive) navigator.removeRoute(dialog);
  }

  final preparing = wallet.prepareCoinMoveToIronwood(
    outpoints,
    cancellation: cancellation,
  );
  unawaited(
    preparing
        .then<void>(
          (txData) => prepared = txData,
          onError: (Object e) => failure = e,
        )
        .whenComplete(() {
          finished = true;
          if (waiting && dialog.isCurrent) close();
        }),
  );
  dialog = DialogRoute<void>(
    context: context,
    themes: InheritedTheme.capture(from: context, to: navigator.context),
    barrierDismissible: false,
    builder: (context) => PopScope(
      canPop: false,
      child: Builder(
        builder: (context) {
          // Read on every build, so that the dialog is built again when a
          // route that was over it is gone.
          final shown = ModalRoute.of(context)?.isCurrent ?? false;
          if (finished && waiting && shown) {
            WidgetsBinding.instance.addPostFrameCallback((_) => close());
          }
          return Container(
            color: Theme.of(context)
                .extension<StackColors>()!
                .overlay
                .withValues(alpha: 0.6),
            // The wallet says when it is proving the transaction.
            child: ValueListenableBuilder<String?>(
              valueListenable: wallet.preparationProgress,
              builder: (_, progress, _) => CustomLoadingOverlay(
                message: 'Preparing transaction',
                subMessage: progress,
                eventBus: null,
                actionButton: SecondaryButton(
                  key: const Key('zcash_coin_move_cancel'),
                  label: 'Cancel',
                  onPressed: () {
                    if (!waiting) return;
                    waiting = false;
                    cancellation.cancel();
                    close();
                  },
                ),
              ),
            ),
          );
        },
      ),
    ),
  );
  await navigator.push(dialog);
  waiting = false;
  if (cancellation.isCancelled || !finished || !context.mounted) {
    // Not by the user, when something else closed the dialog or the page.
    cancellation.cancel();
    // The wallet drops the move. One it had prepared before it saw the
    // cancellation is dropped here.
    unawaited(
      preparing.then<void>(
        (txData) => wallet.cancelSend(txData: txData),
        onError: (Object _) {},
      ),
    );
    return;
  }
  if (prepared == null) {
    const title = 'The coins were not moved';
    // Amounts as coin control shows them.
    String amount(int zatoshis) =>
        ProviderScope.containerOf(context, listen: false)
            .read(pAmountFormatter(wallet.cryptoCurrency))
            .format(
              zatoshis.toAmountAsRaw(
                fractionDigits: wallet.cryptoCurrency.fractionDigits,
              ),
            );
    final message = switch (failure) {
      // Each coin by its amount.
      final ZcashUnmovableCoinsException e => e.describe(amount),
      final ZcashMoveException e => e.message,
      _ =>
        'The transaction could not be prepared. Check that the wallet is '
            'synced, then try again.\n\n${zcashErrorText(failure!, amount)}',
    };
    await showDialog<void>(
      context: context,
      builder: (context) => Util.isDesktop
          // As the desktop send view says that a send failed.
          ? DesktopDialog(
              maxWidth: 450,
              // Sized to the message, which scrolls in a window too short for
              // it, as when it names many coins.
              maxHeight: MediaQuery.of(context).size.height - 64,
              child: Padding(
                padding: const EdgeInsets.only(left: 32, bottom: 32),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(title, style: STextStyles.desktopH3(context)),
                        const DesktopDialogCloseButton(),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Flexible(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.only(right: 32),
                        child: Text(
                          message,
                          style: STextStyles.desktopTextExtraExtraSmall(context)
                              .copyWith(fontSize: 18),
                        ),
                      ),
                    ),
                    const SizedBox(height: 40),
                    Padding(
                      padding: const EdgeInsets.only(right: 32),
                      child: SecondaryButton(
                        buttonHeight: ButtonHeight.l,
                        label: 'Ok',
                        onPressed: () =>
                            Navigator.of(context, rootNavigator: true).pop(),
                      ),
                    ),
                  ],
                ),
              ),
            )
          : StackOkDialog(title: title, message: message),
    );
    return;
  }
  onPrepared?.call();
  // The mobile confirmation shows the note, which a send's form sets.
  final txData = prepared!.copyWith(note: '');
  if (Util.isDesktop) {
    await showDialog<void>(
      context: context,
      builder: (context) => DesktopDialog(
        maxHeight: MediaQuery.of(context).size.height - 64,
        maxWidth: 580,
        child: ConfirmTransactionView(
          txData: txData,
          walletId: wallet.walletId,
          onSuccess: onSuccess,
          routeOnSuccessName: DesktopHomeView.routeName,
        ),
      ),
    );
  } else {
    await Navigator.of(context).push(
      RouteGenerator.getRoute<void>(
        shouldUseMaterialRoute: RouteGenerator.useMaterialPageRoute,
        builder: (_) => ConfirmTransactionView(
          txData: txData,
          walletId: wallet.walletId,
          onSuccess: onSuccess,
        ),
        settings: const RouteSettings(name: ConfirmTransactionView.routeName),
      ),
    );
  }
}
