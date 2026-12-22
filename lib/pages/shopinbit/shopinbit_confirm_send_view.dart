import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../models/isar/models/isar_models.dart';
import '../../notifications/show_flush_bar.dart';
import '../../pages_desktop_specific/my_stack_view/wallet_view/sub_widgets/desktop_auth_send.dart';
import '../../providers/global/shopin_bit_service_provider.dart';
import '../../providers/providers.dart';
import '../../route_generator.dart';
import '../../themes/stack_colors.dart';
import '../../utilities/amount/amount.dart';
import '../../utilities/amount/amount_formatter.dart';
import '../../utilities/constants.dart';
import '../../utilities/logger.dart';
import '../../utilities/send_failure_text.dart';
import '../../utilities/send_records.dart';
import '../../utilities/text_styles.dart';
import '../../utilities/util.dart';
import '../../wallets/isar/providers/wallet_info_provider.dart';
import '../../wallets/models/tx_data.dart';
import '../../wallets/wallet/impl/ethereum_wallet.dart';
import '../../wallets/wallet/impl/zcash_wallet.dart';
import '../../wallets/wallet/wallet.dart';
import '../../widgets/background.dart';
import '../../widgets/conditional_parent.dart';
import '../../widgets/custom_buttons/app_bar_icon_button.dart';
import '../../widgets/desktop/desktop_dialog.dart';
import '../../widgets/desktop/desktop_dialog_close_button.dart';
import '../../widgets/desktop/primary_button.dart';
import '../../widgets/desktop/secondary_button.dart';
import '../../widgets/rounded_container.dart';
import '../../widgets/rounded_white_container.dart';
import '../../widgets/stack_dialog.dart';
import '../pinpad_views/lock_screen_view.dart';
import '../send_view/sub_widgets/sending_transaction_dialog.dart';
import '../send_view/sub_widgets/split_transaction_warning.dart';
import '../wallet_view/wallet_view.dart';

class ShopInBitConfirmSendView extends ConsumerStatefulWidget {
  const ShopInBitConfirmSendView({
    super.key,
    required this.txData,
    required this.walletId,
    this.routeOnSuccessName = WalletView.routeName,
    required this.apiTicketId,
    this.tokenContract,
    this.popThroughRouteName,
  });

  static const String routeName = "/shopInBitConfirmSend";

  final TxData txData;
  final String walletId;
  final String routeOnSuccessName;
  final int apiTicketId;
  final EthContract? tokenContract;
  final String? popThroughRouteName;

  @override
  ConsumerState<ShopInBitConfirmSendView> createState() =>
      _ShopInBitConfirmSendViewState();
}

class _ShopInBitConfirmSendViewState
    extends ConsumerState<ShopInBitConfirmSendView> {
  late final String walletId;
  late final String routeOnSuccessName;

  /// Releases a payment this view was closed without sending.
  late final VoidCallback _release;
  late final int apiTicketId;

  final isDesktop = Util.isDesktop;

  Future<void> _attemptSend(BuildContext context) async {
    final parentWallet = ref.read(pWallets).getWallet(walletId);
    final coin = parentWallet.info.coin;

    final sendProgressController = ProgressAndSuccessController();

    unawaited(
      showDialog<void>(
        context: context,
        useSafeArea: false,
        barrierDismissible: false,
        builder: (context) {
          return SendingTransactionDialog(
            coin: coin,
            controller: sendProgressController,
          );
        },
      ),
    );

    final time = Future<dynamic>.delayed(const Duration(milliseconds: 2500));

    Future<TxData> txidFuture;

    final String note = widget.txData.note ?? "";
    final navigator = Navigator.of(context, rootNavigator: true);
    final db = ref.read(mainDBProvider);
    Future<bool> saveRecords(Iterable<String> txids) => saveSendRecords([
      for (final txid in txids)
        () => db.putTransactionNote(
          TransactionNote(walletId: walletId, txid: txid, value: note),
        ),
    ]);

    try {
      final wallet = widget.tokenContract != null
          ? Wallet.loadTokenWallet(
              ethWallet: parentWallet as EthereumWallet,
              contract: widget.tokenContract!,
            )
          : parentWallet;

      txidFuture = wallet.confirmSend(txData: widget.txData);

      unawaited(wallet.refresh());

      final results = await Future.wait([txidFuture, time]);

      sendProgressController.triggerSuccess?.call();
      await Future<void>.delayed(const Duration(seconds: 5));

      final confirmedTx = results.first as TxData;
      final saved = await saveRecords(confirmedTx.txids);

      // The server (and the BTCPay webhook) own ticket + payment state from
      // here, so there's nothing to persist locally; just nudge a refresh so
      // the ticket row reflects the new payment status promptly.
      if (apiTicketId != 0) {
        unawaited(ref.read(pShopinBitService).refreshOne(apiTicketId));
      }

      // pop back to wallet
      if (context.mounted) {
        final popThroughRouteName = widget.popThroughRouteName;
        if (popThroughRouteName != null) {
          final navigator = Navigator.of(context, rootNavigator: true);
          navigator.popUntil(ModalRoute.withName(popThroughRouteName));
          navigator.pop();
        } else {
          // pop sending dialog (pushed via showDialog which uses root navigator)
          Navigator.of(context, rootNavigator: true).pop();

          if (Util.isDesktop) {
            // pop the confirm send desktop dialog
            Navigator.of(context, rootNavigator: true).pop();
          }

          Navigator.of(context)
              .popUntil(ModalRoute.withName(routeOnSuccessName));
        }
      }
      if (!saved) warnSendRecordsNotSaved(navigator);
    } catch (e, s) {
      Logging.instance.e(
        "Broadcast transaction failed: ",
        error: e,
        stackTrace: s,
      );
      // The node did not answer: the send may have left, and the wallet
      // sends it again as it syncs. It keeps its note, as a send does.
      final unanswered = e is ZcashSendUnansweredException;
      final saved = !unanswered || await saveRecords(widget.txData.txids);

      if (context.mounted) {
        // pop sending dialog (pushed via showDialog which uses root navigator)
        Navigator.of(context, rootNavigator: true).pop();

        await showDialog<dynamic>(
          context: context,
          useSafeArea: false,
          barrierDismissible: true,
          builder: (context) {
            return StackDialog(
              title: unanswered
                  ? "Transaction may have been sent"
                  : "Broadcast transaction failed",
              message: [
                sendFailureText(coin, e, ref.read(pAmountFormatter(coin))),
                if (!saved) sendRecordsNotSaved,
              ].join("\n\n"),
              rightButton: TextButton(
                style: Theme.of(context)
                    .extension<StackColors>()!
                    .getSecondaryEnabledButtonStyle(context),
                child: Text(
                  "Ok",
                  style: STextStyles.button(context).copyWith(
                    color: Theme.of(context)
                        .extension<StackColors>()!
                        .buttonTextSecondary,
                  ),
                ),
                onPressed: () {
                  Navigator.of(context).pop();
                },
              ),
            );
          },
        );
      }
    }
  }

  Future<void> _confirmSend() async {
    final dynamic unlocked;

    final coin = ref.read(pWalletCoin(walletId));

    if (Util.isDesktop) {
      unlocked = await showDialog<bool?>(
        context: context,
        builder: (context) => DesktopDialog(
          maxWidth: 580,
          maxHeight: double.infinity,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [DesktopDialogCloseButton()],
              ),
              Padding(
                padding: const EdgeInsets.only(left: 32, right: 32, bottom: 32),
                child: DesktopAuthSend(
                  coin: coin,
                  tokenTicker: widget.tokenContract?.symbol,
                ),
              ),
            ],
          ),
        ),
      );
    } else {
      unlocked = await Navigator.push(
        context,
        RouteGenerator.getRoute<dynamic>(
          shouldUseMaterialRoute: RouteGenerator.useMaterialPageRoute,
          builder: (_) => const LockscreenView(
            showBackButton: true,
            popOnSuccess: true,
            routeOnSuccessArguments: true,
            routeOnSuccess: "",
            biometricsCancelButtonString: "CANCEL",
            biometricsLocalizedReason: "Authenticate to send transaction",
            biometricsAuthenticationTitle: "Confirm Transaction",
          ),
          settings: const RouteSettings(name: "/confirmsendlockscreen"),
        ),
      );
    }

    if (unlocked is bool && mounted) {
      if (unlocked) {
        await _attemptSend(context);
      } else {
        unawaited(
          showFloatingFlushBar(
            type: FlushBarType.warning,
            message: "Invalid passphrase",
            context: context,
          ),
        );
      }
    }
  }

  @override
  void initState() {
    walletId = widget.walletId;
    routeOnSuccessName = widget.routeOnSuccessName;
    apiTicketId = widget.apiTicketId;
    super.initState();
    final wallet = ref.read(pWallets).getWallet(walletId);
    _release = () => releasePreparedSend(wallet, widget.txData);
  }

  @override
  void dispose() {
    _release();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ticketNumber =
        ref.watch(pShopInBitTicket(apiTicketId)).asData?.value?.ticketNumber ??
        "";
    return ConditionalParent(
      condition: !isDesktop,
      builder: (child) {
        return Background(
          child: Scaffold(
            backgroundColor: Theme.of(context)
                .extension<StackColors>()!
                .background,
            appBar: AppBar(
              backgroundColor: Theme.of(context)
                  .extension<StackColors>()!
                  .backgroundAppBar,
              leading: AppBarBackButton(
                onPressed: () async {
                  Navigator.of(context).pop();
                },
              ),
              title: Text(
                "Confirm transaction",
                style: STextStyles.navBarTitle(context),
              ),
            ),
            body: SafeArea(
              child: LayoutBuilder(
                builder: (builderContext, constraints) {
                  return Padding(
                    padding: const EdgeInsets.only(
                      left: 12,
                      top: 12,
                      right: 12,
                    ),
                    child: SingleChildScrollView(
                      child: ConstrainedBox(
                        constraints: BoxConstraints(
                          minHeight: constraints.maxHeight - 24,
                        ),
                        child: IntrinsicHeight(
                          child: Padding(
                            padding: const EdgeInsets.all(4),
                            child: child,
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        );
      },
      child: ConditionalParent(
        condition: isDesktop,
        builder: (child) => DesktopDialog(
          maxHeight: double.infinity,
          maxWidth: 580,
          child: Column(
            children: [
              Row(
                children: [
                  const SizedBox(width: 6),
                  const AppBarBackButton(isCompact: true, iconSize: 23),
                  const SizedBox(width: 12),
                  Text(
                    "Confirm ${widget.tokenContract?.symbol ?? ref.watch(pWalletCoin(walletId)).ticker} transaction",
                    style: STextStyles.desktopH3(context),
                  ),
                ],
              ),
              Padding(
                padding: const EdgeInsets.only(left: 32, right: 32, bottom: 32),
                child: Column(
                  children: [
                    RoundedWhiteContainer(
                      padding: const EdgeInsets.all(0),
                      borderColor: Theme.of(context)
                          .extension<StackColors>()!
                          .background,
                      child: child,
                    ),
                    const SizedBox(height: 16),
                    Row(
                      children: [
                        Text(
                          "Transaction fee",
                          style: STextStyles.desktopTextExtraExtraSmall(
                            context,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    RoundedContainer(
                      color: Theme.of(context)
                          .extension<StackColors>()!
                          .textFieldDefaultBG,
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: [
                          Text(
                            ref
                                .watch(
                                  pAmountFormatter(
                                    ref.watch(pWalletCoin(walletId)),
                                  ),
                                )
                                .format(widget.txData.fee!),
                            style:
                                STextStyles.desktopTextExtraExtraSmall(context)
                                    .copyWith(
                                      color: Theme.of(context)
                                          .extension<StackColors>()!
                                          .textDark,
                                    ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),
                    RoundedContainer(
                      color: Theme.of(context)
                          .extension<StackColors>()!
                          .snackBarBackSuccess,
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text(
                            "Total amount",
                            style: STextStyles.titleBold12(context).copyWith(
                              color: Theme.of(context)
                                  .extension<StackColors>()!
                                  .textConfirmTotalAmount,
                            ),
                          ),
                          Builder(
                            builder: (context) {
                              final coin = ref.read(pWalletCoin(walletId));
                              final fee = widget.txData.fee!;
                              final amount = widget.txData.amountWithoutChange!;

                              if (widget.tokenContract != null) {
                                final amountStr =
                                    "${amount.decimal.toStringAsFixed(widget.tokenContract!.decimals)} ${widget.tokenContract!.symbol}";
                                final feeStr = ref
                                    .watch(pAmountFormatter(coin))
                                    .format(fee);
                                return Text(
                                  "$amountStr + $feeStr",
                                  style: STextStyles.itemSubtitle12(context)
                                      .copyWith(
                                        color: Theme.of(context)
                                            .extension<StackColors>()!
                                            .textConfirmTotalAmount,
                                      ),
                                  textAlign: TextAlign.right,
                                );
                              }

                              final total = amount + fee;
                              return Text(
                                ref.watch(pAmountFormatter(coin)).format(total),
                                style: STextStyles.itemSubtitle12(context)
                                    .copyWith(
                                      color: Theme.of(context)
                                          .extension<StackColors>()!
                                          .textConfirmTotalAmount,
                                    ),
                                textAlign: TextAlign.right,
                              );
                            },
                          ),
                        ],
                      ),
                    ),
                    if (widget.txData.txids.length > 1)
                      Padding(
                        padding: const .only(top: 16),
                        child: SplitTransactionWarning(
                          transactionCount: widget.txData.txids.length,
                        ),
                      ),
                    const SizedBox(height: 16),
                    Row(
                      children: [
                        Expanded(
                          child: SecondaryButton(
                            label: "Cancel",
                            buttonHeight: ButtonHeight.l,
                            onPressed: Navigator.of(context).pop,
                          ),
                        ),
                        const SizedBox(width: 16),
                        Expanded(
                          child: PrimaryButton(
                            label: "Send",
                            buttonHeight: isDesktop ? ButtonHeight.l : null,
                            onPressed: _confirmSend,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ConditionalParent(
              condition: isDesktop,
              builder: (child) => Container(
                decoration: BoxDecoration(
                  color: Theme.of(context).extension<StackColors>()!.background,
                  borderRadius: BorderRadius.vertical(
                    top: Radius.circular(Constants.size.circularBorderRadius),
                  ),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Row(children: [child]),
                ),
              ),
              child: Text(
                "Send ${widget.tokenContract?.symbol ?? ref.watch(pWalletCoin(walletId)).ticker}",
                style: isDesktop
                    ? STextStyles.desktopTextMedium(context)
                    : STextStyles.pageTitleH1(context),
              ),
            ),
            isDesktop
                ? Container(
                    color: Theme.of(context)
                        .extension<StackColors>()!
                        .background,
                    height: 1,
                  )
                : const SizedBox(height: 12),
            RoundedWhiteContainer(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text("Send from", style: STextStyles.smallMed12(context)),
                  const SizedBox(height: 4),
                  Text(
                    widget.tokenContract != null
                        ? "${ref.watch(pWalletName(walletId))} (${widget.tokenContract!.symbol})"
                        : ref.watch(pWalletName(walletId)),
                    style: STextStyles.itemSubtitle12(context),
                  ),
                ],
              ),
            ),
            isDesktop
                ? Container(
                    color: Theme.of(context)
                        .extension<StackColors>()!
                        .background,
                    height: 1,
                  )
                : const SizedBox(height: 12),
            RoundedWhiteContainer(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    "ShopinBit address",
                    style: STextStyles.smallMed12(context),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    widget.txData.recipients!.first.address,
                    style: STextStyles.itemSubtitle12(context),
                  ),
                ],
              ),
            ),
            isDesktop
                ? Container(
                    color: Theme.of(context)
                        .extension<StackColors>()!
                        .background,
                    height: 1,
                  )
                : const SizedBox(height: 12),
            RoundedWhiteContainer(
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text("Amount", style: STextStyles.smallMed12(context)),
                  ConditionalParent(
                    condition: isDesktop,
                    builder: (child) => Row(
                      children: [
                        child,
                        if (widget.tokenContract == null)
                          Builder(
                            builder: (context) {
                              final coin = ref.watch(pWalletCoin(walletId));
                              final price = ref.watch(
                                priceAnd24hChangeNotifierProvider.select(
                                  (value) => value.getPrice(coin),
                                ),
                              );
                              final String extra;
                              if (price == null) {
                                extra = "";
                              } else {
                                final amountWithoutChange =
                                    widget.txData.amountWithoutChange!;
                                final value =
                                    (price.value * amountWithoutChange.decimal)
                                        .toAmount(fractionDigits: 2);
                                final currency = ref.watch(
                                  prefsChangeNotifierProvider.select(
                                    (value) => value.currency,
                                  ),
                                );
                                final locale = ref.watch(
                                  localeServiceChangeNotifierProvider.select(
                                    (value) => value.locale,
                                  ),
                                );

                                extra =
                                    " | ${value.fiatString(locale: locale)} $currency";
                              }

                              return Text(
                                extra,
                                style:
                                    STextStyles.desktopTextExtraExtraSmall(
                                      context,
                                    ).copyWith(
                                      color: Theme.of(context)
                                          .extension<StackColors>()!
                                          .textSubtitle2,
                                    ),
                              );
                            },
                          ),
                      ],
                    ),
                    child: Text(
                      widget.tokenContract != null
                          ? "${widget.txData.amountWithoutChange!.decimal.toStringAsFixed(widget.tokenContract!.decimals)} ${widget.tokenContract!.symbol}"
                          : ref
                                .watch(
                                  pAmountFormatter(
                                    ref.watch(pWalletCoin(walletId)),
                                  ),
                                )
                                .format(widget.txData.amountWithoutChange!),
                      style: STextStyles.itemSubtitle12(context),
                      textAlign: TextAlign.right,
                    ),
                  ),
                ],
              ),
            ),
            isDesktop
                ? Container(
                    color: Theme.of(context)
                        .extension<StackColors>()!
                        .background,
                    height: 1,
                  )
                : const SizedBox(height: 12),
            RoundedWhiteContainer(
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    "Transaction fee",
                    style: STextStyles.smallMed12(context),
                  ),
                  Text(
                    ref
                        .watch(
                          pAmountFormatter(ref.read(pWalletCoin(walletId))),
                        )
                        .format(widget.txData.fee!),
                    style: STextStyles.itemSubtitle12(context),
                    textAlign: TextAlign.right,
                  ),
                ],
              ),
            ),
            isDesktop
                ? Container(
                    color: Theme.of(context)
                        .extension<StackColors>()!
                        .background,
                    height: 1,
                  )
                : const SizedBox(height: 12),
            RoundedWhiteContainer(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text("Note", style: STextStyles.smallMed12(context)),
                  const SizedBox(height: 4),
                  Text(
                    widget.txData.note ?? "",
                    style: STextStyles.itemSubtitle12(context),
                  ),
                ],
              ),
            ),
            isDesktop
                ? Container(
                    color: Theme.of(context)
                        .extension<StackColors>()!
                        .background,
                    height: 1,
                  )
                : const SizedBox(height: 12),
            RoundedWhiteContainer(
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text("Request ID", style: STextStyles.smallMed12(context)),
                  Text(
                    ticketNumber,
                    style: STextStyles.itemSubtitle12(context),
                    textAlign: TextAlign.right,
                  ),
                ],
              ),
            ),
            if (!isDesktop) const SizedBox(height: 12),
            if (!isDesktop)
              RoundedContainer(
                color: Theme.of(context)
                    .extension<StackColors>()!
                    .snackBarBackSuccess,
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      "Total amount",
                      style: STextStyles.titleBold12(context).copyWith(
                        color: Theme.of(context)
                            .extension<StackColors>()!
                            .textConfirmTotalAmount,
                      ),
                    ),
                    Builder(
                      builder: (context) {
                        final coin = ref.watch(pWalletCoin(walletId));
                        final fee = widget.txData.fee!;
                        final amount = widget.txData.amountWithoutChange!;

                        if (widget.tokenContract != null) {
                          final amountStr =
                              "${amount.decimal.toStringAsFixed(widget.tokenContract!.decimals)} ${widget.tokenContract!.symbol}";
                          final feeStr = ref
                              .watch(pAmountFormatter(coin))
                              .format(fee);
                          return Text(
                            "$amountStr + $feeStr",
                            style: STextStyles.itemSubtitle12(context).copyWith(
                              color: Theme.of(context)
                                  .extension<StackColors>()!
                                  .textConfirmTotalAmount,
                            ),
                            textAlign: TextAlign.right,
                          );
                        }

                        final total = amount + fee;
                        return Text(
                          ref.watch(pAmountFormatter(coin)).format(total),
                          style: STextStyles.itemSubtitle12(context).copyWith(
                            color: Theme.of(context)
                                .extension<StackColors>()!
                                .textConfirmTotalAmount,
                          ),
                          textAlign: TextAlign.right,
                        );
                      },
                    ),
                  ],
                ),
              ),
            if (!isDesktop) const SizedBox(height: 16),
            if (!isDesktop) const Spacer(),
            if (!isDesktop && widget.txData.txids.length > 1)
              Padding(
                padding: const .only(bottom: 16),
                child: SplitTransactionWarning(
                  transactionCount: widget.txData.txids.length,
                ),
              ),
            if (!isDesktop)
              PrimaryButton(
                label: "Send",
                buttonHeight: isDesktop ? ButtonHeight.l : null,
                onPressed: _confirmSend,
              ),
          ],
        ),
      ),
    );
  }
}
