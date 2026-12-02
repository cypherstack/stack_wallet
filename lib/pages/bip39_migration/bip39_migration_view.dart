import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../providers/providers.dart';
import '../../providers/wallet/public_private_balance_state_provider.dart';
import '../../route_generator.dart';
import '../../services/bip39_migration.dart';
import '../../themes/stack_colors.dart';
import '../../utilities/amount/amount.dart';
import '../../utilities/amount/amount_formatter.dart';
import '../../utilities/logger.dart';
import '../../utilities/text_styles.dart';
import '../../utilities/util.dart';
import '../../wallets/isar/providers/wallet_info_provider.dart';
import '../../wallets/models/tx_data.dart';
import '../../wallets/wallet/impl/ethereum_wallet.dart';
import '../../wallets/wallet/impl/firo_wallet.dart';
import '../../wallets/wallet/wallet.dart';
import '../../widgets/conditional_parent.dart';
import '../../widgets/custom_buttons/app_bar_icon_button.dart';
import '../../widgets/desktop/desktop_app_bar.dart';
import '../../widgets/desktop/desktop_scaffold.dart';
import '../../widgets/desktop/primary_button.dart';
import '../../widgets/loading_indicator.dart';
import '../../widgets/rounded_white_container.dart';
import '../../widgets/stack_dialog.dart';
import '../send_view/confirm_transaction_view.dart';
import '../send_view/sub_widgets/building_transaction_dialog.dart';

/// What the migration finds for a wallet. Rechecked when the wallet's info
/// changes, which includes every balance update.
final pBip39MigrationStatus = FutureProvider.autoDispose
    .family<Bip39MigrationStatus, String>((ref, walletId) {
      ref.watch(pWalletInfo(walletId));
      return bip39MigrationStatus(ref.read(pWallets).getWallet(walletId));
    });

/// Whether to offer the migration for a wallet in its menus.
final pShowBip39Migration = Provider.autoDispose.family<bool, String>(
  (ref, walletId) =>
      ref.watch(pBip39MigrationStatus(walletId)).asData?.value.hasWork ?? false,
);

class Bip39MigrationView extends ConsumerStatefulWidget {
  const Bip39MigrationView({super.key, required this.walletId});

  static const routeName = "/bip39MigrationView";

  final String walletId;

  @override
  ConsumerState<Bip39MigrationView> createState() => _Bip39MigrationViewState();
}

class _Bip39MigrationViewState extends ConsumerState<Bip39MigrationView> {
  Wallet _wallet(String walletId) => ref.read(pWallets).getWallet(walletId);

  Future<void> _addPartner(Bip39MigrationStatus status) async {
    final wallet = _wallet(widget.walletId);
    final standard = !status.usesStandardPassphrase;
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StackDialog(
        width: Util.isDesktop ? 580 : null,
        title: standard ? "Add standard wallet" : "Add old Stack wallet",
        message:
            "Stack Wallet adds a wallet with the same recovery phrase and "
            "passphrase, derived the "
            "${standard ? "standard" : "old Stack Wallet"} way, and scans it. "
            "Nothing is sent.",
        leftButton: TextButton(
          style: Theme.of(dialogContext)
              .extension<StackColors>()!
              .getSecondaryEnabledButtonStyle(context),
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: Text(
            "Cancel",
            style: STextStyles.button(dialogContext).copyWith(
              color: Theme.of(dialogContext)
                  .extension<StackColors>()!
                  .accentColorDark,
            ),
          ),
        ),
        rightButton: TextButton(
          key: const Key("bip39MigrationAddConfirm"),
          style: Theme.of(dialogContext)
              .extension<StackColors>()!
              .getPrimaryEnabledButtonStyle(context),
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: Text("Add", style: STextStyles.button(dialogContext)),
        ),
      ),
    );
    if (ok != true || !mounted) return;

    unawaited(
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => const LoadingIndicator(width: 100),
      ),
    );
    Object? error;
    try {
      final partner = await addBip39MigrationPartner(
        wallet: wallet,
        wallets: ref.read(pWallets),
      );
      // Finds the partner's history. Its balance shows here when done.
      unawaited(partner.recover(isRescan: false));
    } catch (e, s) {
      error = e;
      Logging.instance.e(
        "Adding BIP39 migration wallet failed",
        error: e,
        stackTrace: s,
      );
    }
    if (!mounted) return;
    Navigator.of(context, rootNavigator: true).pop();
    ref.refresh(pBip39MigrationStatus(widget.walletId));
    if (error != null) {
      await showDialog<void>(
        context: context,
        builder: (_) => StackOkDialog(
          maxWidth: Util.isDesktop ? 580 : null,
          title: "Could not add the wallet",
          message: error.toString(),
        ),
      );
    }
  }

  Future<void> _prepareAndConfirm({
    required String sourceWalletId,
    required bool isSpark,
    required Future<TxData> Function() prepare,
  }) async {
    final source = _wallet(sourceWalletId);
    var cancelled = false;
    BuildContext? buildingContext;
    unawaited(
      showDialog<void>(
        context: context,
        useSafeArea: false,
        barrierDismissible: false,
        builder: (dialogContext) {
          buildingContext = dialogContext;
          return BuildingTransactionDialog(
            coin: source.cryptoCurrency,
            isSpark: isSpark,
            onCancel: () {
              cancelled = true;
              Navigator.of(dialogContext).pop();
            },
          );
        },
      ),
    );
    void closeBuilding() {
      final c = buildingContext;
      if (!cancelled && c != null && c.mounted) Navigator.of(c).pop();
    }

    try {
      final txData = await prepare();
      closeBuilding();
      if (cancelled || !mounted) return;
      if (source is FiroWallet) {
        // ConfirmTransactionView sends Firo from the selected balance.
        ref.read(publicPrivateBalanceStateProvider.state).state = isSpark
            ? BalanceType.private
            : BalanceType.public;
      }
      await Navigator.of(context).push(
        RouteGenerator.getRoute<void>(
          shouldUseMaterialRoute: RouteGenerator.useMaterialPageRoute,
          builder: (_) => ConfirmTransactionView(
            txData: txData,
            walletId: sourceWalletId,
            routeOnSuccessName: Bip39MigrationView.routeName,
            onSuccess: () =>
                ref.refresh(pBip39MigrationStatus(widget.walletId)),
          ),
          settings: const RouteSettings(name: ConfirmTransactionView.routeName),
        ),
      );
    } catch (e, s) {
      closeBuilding();
      Logging.instance.e(
        "Preparing BIP39 migration failed",
        error: e,
        stackTrace: s,
      );
      if (mounted && !cancelled) {
        await showDialog<void>(
          context: context,
          builder: (_) => StackOkDialog(
            maxWidth: Util.isDesktop ? 580 : null,
            title: "Could not prepare the transaction",
            message:
                "$e\n\nMake sure both wallets have finished syncing and try "
                "again.",
          ),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDesktop = Util.isDesktop;
    final status = ref.watch(pBip39MigrationStatus(widget.walletId));
    const title = "Migrate";

    return MasterScaffold(
      isDesktop: isDesktop,
      appBar: isDesktop
          ? DesktopAppBar(
              isCompactHeight: true,
              background: Theme.of(context).extension<StackColors>()!.popupBG,
              leading: Row(
                children: [
                  Padding(
                    padding: const EdgeInsets.only(left: 24, right: 20),
                    child: AppBarBackButton(
                      size: 32,
                      onPressed: Navigator.of(context).pop,
                    ),
                  ),
                  Text(title, style: STextStyles.desktopH3(context)),
                ],
              ),
            )
          : AppBar(
              leading: AppBarBackButton(onPressed: Navigator.of(context).pop),
              titleSpacing: 0,
              title: Text(title, style: STextStyles.navBarTitle(context)),
            ),
      body: ConditionalParent(
        condition: !isDesktop,
        builder: (child) => SafeArea(
          child: Padding(padding: const EdgeInsets.all(16), child: child),
        ),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 640),
            child: status.when(
              loading: () => const LoadingIndicator(),
              error: (e, _) => Center(
                child: Text(
                  "Could not check this wallet: $e",
                  textAlign: TextAlign.center,
                  style: STextStyles.smallMed14(context),
                ),
              ),
              data: (status) => _buildPanel(status),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildPanel(Bip39MigrationStatus status) {
    final wallet = _wallet(widget.walletId);
    final info = ref.watch(pWalletInfo(widget.walletId));
    final partnerId = status.partnerWalletId;
    final partnerInfo = partnerId == null
        ? null
        : ref.watch(pWalletInfo(partnerId));
    final formatter = ref.watch(pAmountFormatter(wallet.cryptoCurrency));

    // The wallet on the old derivation sends, the standard one receives.
    final sourceId = status.usesStandardPassphrase
        ? partnerId
        : widget.walletId;
    final destinationId = status.usesStandardPassphrase
        ? widget.walletId
        : partnerId;
    final moves = sourceId == null
        ? const <(Bip39MigrationBalance, Amount)>[]
        : bip39MigrationBalances(_wallet(sourceId));

    return Bip39MigrationPanel(
      walletName: info.name,
      coinName: wallet.cryptoCurrency.prettyName,
      status: status,
      partnerName: partnerInfo?.name,
      isEthereum: wallet is EthereumWallet,
      moves: [
        for (final (kind, amount) in moves) (kind, formatter.format(amount)),
      ],
      oldPathAmount: formatter.format(
        Amount(
          rawValue: status.oldPathValue,
          fractionDigits: wallet.cryptoCurrency.fractionDigits,
        ),
      ),
      onAddPartner: () => unawaited(_addPartner(status)),
      onMove: (kind) => unawaited(
        _prepareAndConfirm(
          sourceWalletId: sourceId!,
          isSpark: kind == Bip39MigrationBalance.spark,
          prepare: () => prepareBip39MigrationMove(
            source: _wallet(sourceId),
            destination: _wallet(destinationId!),
            kind: kind,
          ),
        ),
      ),
      onSweepOldPath: () => unawaited(
        _prepareAndConfirm(
          sourceWalletId: widget.walletId,
          isSpark: false,
          prepare: () =>
              prepareOldPathSweep(wallet: wallet, utxos: status.oldPathUtxos),
        ),
      ),
    );
  }
}

/// The migration screen's content, apart from the wallet plumbing.
class Bip39MigrationPanel extends StatelessWidget {
  const Bip39MigrationPanel({
    super.key,
    required this.walletName,
    required this.coinName,
    required this.status,
    required this.partnerName,
    required this.isEthereum,
    required this.moves,
    required this.oldPathAmount,
    required this.onAddPartner,
    required this.onMove,
    required this.onSweepOldPath,
  });

  final String walletName;
  final String coinName;
  final Bip39MigrationStatus status;

  /// Name of the wallet with the same phrase under the other derivation.
  final String? partnerName;
  final bool isEthereum;

  /// Balances the old derivation wallet can move, formatted.
  final List<(Bip39MigrationBalance, String)> moves;
  final String oldPathAmount;
  final VoidCallback onAddPartner;
  final ValueChanged<Bip39MigrationBalance> onMove;
  final VoidCallback onSweepOldPath;

  static String balanceLabel(Bip39MigrationBalance kind) => switch (kind) {
    Bip39MigrationBalance.main => "Balance",
    Bip39MigrationBalance.spark => "Spark balance",
    Bip39MigrationBalance.mweb => "MWEB balance",
  };

  String get _oldName =>
      status.usesStandardPassphrase ? partnerName! : walletName;
  String get _standardName =>
      status.usesStandardPassphrase ? walletName : partnerName!;

  String get _passphraseDetail {
    const why =
        "Older Stack Wallet versions used the passphrase without the Unicode "
        "normalization (NFKD) that BIP39 requires, so a passphrase with "
        "accented, full width or other composed characters gave different "
        "addresses than Electrum, Sparrow, Trezor, Ledger and other wallets.";
    if (partnerName != null) {
      return "$why $_oldName uses the old derivation and $_standardName the "
          "standard one. Move the funds to $_standardName. After they arrive "
          "you can delete $_oldName in its wallet settings; both use the same "
          "recovery phrase and passphrase.";
    }
    return status.usesStandardPassphrase
        ? "$why This wallet uses the standard derivation. If this phrase and "
              "passphrase were used in an older Stack Wallet, add the old "
              "derivation as a wallet to find those funds and move them here."
        : "$why This wallet still uses the old derivation, so other wallets "
              "restoring this phrase won't find its funds. Add a standard "
              "wallet beside it and move the funds there.";
  }

  @override
  Widget build(BuildContext context) {
    final cards = <Widget>[
      if (status.passphraseChanges)
        _Card(
          title: "Passphrase derivation",
          detail: _passphraseDetail,
          children: [
            if (partnerName == null)
              PrimaryButton(
                key: const Key("bip39MigrationAddPartner"),
                buttonHeight: ButtonHeight.l,
                label: status.usesStandardPassphrase
                    ? "Find old Stack funds"
                    : "Add standard wallet",
                onPressed: onAddPartner,
              )
            else if (moves.isEmpty)
              Text(
                "$_oldName has nothing to move. A wallet that is still "
                "syncing shows its balance here when it finishes.",
                style: STextStyles.w500_14(context),
              )
            else
              for (final (kind, amount) in moves) ...[
                Text(
                  "${balanceLabel(kind)} in $_oldName: $amount",
                  style: STextStyles.w500_14(context),
                ),
                const SizedBox(height: 8),
                PrimaryButton(
                  key: Key("bip39MigrationMove_${kind.name}"),
                  buttonHeight: ButtonHeight.l,
                  label: "Move to $_standardName",
                  onPressed: () => onMove(kind),
                ),
                const SizedBox(height: 12),
              ],
            if (partnerName != null && isEthereum) ...[
              const SizedBox(height: 8),
              Text(
                "Tokens are not moved here. Send them from $_oldName to "
                "$_standardName on each token's send screen first: moving the "
                "ETH balance leaves nothing to pay their fees.",
                style: STextStyles.smallMed12(context),
              ),
            ],
          ],
        ),
      if (status.oldPathUtxos.isNotEmpty)
        _Card(
          title: "Old $coinName addresses",
          detail:
              "Until April 2023 Stack Wallet gave $coinName addresses on "
              "m/44'/145'/0', the Bitcoin Cash path. Electrum ABC and other "
              "$coinName wallets use m/44'/899'/0' and won't find these funds "
              "if this phrase is restored there. Move them to this wallet's "
              "current address.",
          children: [
            Text(
              "On old addresses: $oldPathAmount",
              style: STextStyles.w500_14(context),
            ),
            const SizedBox(height: 12),
            PrimaryButton(
              key: const Key("bip39MigrationSweepOldPath"),
              buttonHeight: ButtonHeight.l,
              label: "Move funds",
              onPressed: onSweepOldPath,
            ),
          ],
        ),
    ];

    return ListView(
      padding: Util.isDesktop ? const EdgeInsets.all(24) : EdgeInsets.zero,
      children: [
        Text(
          cards.isEmpty
              ? "Nothing to migrate in this wallet."
              : "Move funds that older Stack Wallet versions kept where other "
                    "wallets don't look. Every transaction is shown for review "
                    "before it is sent.",
          style: STextStyles.smallMed14(context),
        ),
        const SizedBox(height: 16),
        ...cards,
      ],
    );
  }
}

class _Card extends StatelessWidget {
  const _Card({
    required this.title,
    required this.detail,
    required this.children,
  });

  final String title;
  final String detail;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: RoundedWhiteContainer(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(title, style: STextStyles.w600_16(context)),
          const SizedBox(height: 4),
          Text(detail, style: STextStyles.smallMed12(context)),
          const SizedBox(height: 12),
          ...children,
        ],
      ),
    ),
  );
}
