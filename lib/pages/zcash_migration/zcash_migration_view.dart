import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../pages_desktop_specific/desktop_home_view.dart';
import '../../providers/providers.dart';
import '../../route_generator.dart';
import '../../services/event_bus/events/global/wallet_sync_status_changed_event.dart';
import '../../services/event_bus/global_event_bus.dart';
import '../../themes/stack_colors.dart';
import '../../utilities/amount/amount.dart';
import '../../utilities/amount/amount_formatter.dart';
import '../../utilities/text_styles.dart';
import '../../utilities/util.dart';
import '../../wallets/models/tx_data.dart';
import '../../wallets/wallet/impl/zcash_wallet.dart';
import '../../wallets/wallet/intermediate/zcash_send.dart';
import '../../widgets/background.dart';
import '../../widgets/conditional_parent.dart';
import '../../widgets/custom_buttons/app_bar_icon_button.dart';
import '../../widgets/custom_loading_overlay.dart';
import '../../widgets/desktop/desktop_app_bar.dart';
import '../../widgets/desktop/desktop_dialog.dart';
import '../../widgets/desktop/desktop_scaffold.dart';
import '../../widgets/desktop/primary_button.dart';
import '../../widgets/desktop/secondary_button.dart';
import '../../widgets/loading_indicator.dart';
import '../../widgets/rounded_white_container.dart';
import '../../widgets/stack_dialog.dart';
import '../send_view/confirm_transaction_view.dart';

/// Moves what a Zcash wallet holds in the Sapling pool, and its transparent
/// coins, to Ironwood, the pool a send spends from.
class ZcashMigrationView extends ConsumerStatefulWidget {
  const ZcashMigrationView({super.key, required this.walletId});

  static const routeName = '/zcashMigration';

  final String walletId;

  @override
  ConsumerState<ZcashMigrationView> createState() => _ZcashMigrationViewState();
}

class _ZcashMigrationViewState extends ConsumerState<ZcashMigrationView> {
  late Future<Map<ZcashMovablePool, Amount>> _funds;
  bool _preparing = false;

  ZcashWallet get _wallet =>
      ref.read(pWallets).getWallet(widget.walletId) as ZcashWallet;

  StreamSubscription<WalletSyncStatusChangedEvent>? _synced;

  @override
  void initState() {
    super.initState();
    _funds = _wallet.movableFunds();
    // What can be moved changes as the wallet syncs.
    _synced = GlobalEventBus.instance.on<WalletSyncStatusChangedEvent>().listen(
      (event) {
        if (event.walletId == widget.walletId &&
            event.newStatus == WalletSyncStatus.synced) {
          _reload();
        }
      },
    );
  }

  @override
  void dispose() {
    unawaited(_synced?.cancel());
    super.dispose();
  }

  void _reload() {
    if (!mounted) return;
    setState(() {
      _funds = _wallet.movableFunds();
    });
  }

  Future<void> _move(ZcashMovablePool pool) async {
    if (_preparing) return;
    final wallet = _wallet;
    _preparing = true;
    try {
      // A move starts with a sync of the wallet, which reads the blocks
      // since the last one, and a move of Sapling funds may wait for the
      // Sapling parameters to download, which can take long: the dialog
      // says how far either is, and lets the user give up.
      final cancellation = ZcashPreparationCancellation();
      final progress = ValueNotifier<String?>(null);
      final download = wallet.preparationProgress;
      void showDownload() {
        final downloaded = download.value;
        if (downloaded != null) progress.value = downloaded;
      }

      download.addListener(showDownload);
      final navigator = Navigator.of(context, rootNavigator: true);
      TxData? prepared;
      Object? failure;
      var waiting = true;
      var finished = false;
      // The dialog is taken away by its own route. A route put over it, as
      // the lock screen of an app that locked while the move was prepared,
      // stays, and the dialog waits under it: what follows is shown once it
      // is gone.
      late final DialogRoute<void> dialog;
      void close() {
        if (dialog.isActive) navigator.removeRoute(dialog);
      }

      final preparing = wallet.prepareMoveToIronwood(
        pool,
        onSyncProgress: (scanned, total) =>
            progress.value = 'Read $scanned of $total blocks',
        cancellation: cancellation,
      );
      unawaited(
        preparing
            .then<void>(
              (txData) => prepared = txData,
              onError: (Object e) => failure = e,
            )
            .whenComplete(() {
              download.removeListener(showDownload);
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
                child: ValueListenableBuilder<String?>(
                  valueListenable: progress,
                  builder: (_, read, _) => CustomLoadingOverlay(
                    message: 'Preparing transaction',
                    subMessage: read,
                    eventBus: null,
                    actionButton: SecondaryButton(
                      key: const Key('zcash_move_cancel'),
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
      if (cancellation.isCancelled || !finished || !mounted) {
        // Not by the user, when something else closed the dialog or the view.
        cancellation.cancel();
        // The wallet stops at the next piece of blocks and drops the move.
        // One it had prepared before it saw this is dropped here.
        unawaited(
          preparing.then<void>(
            (txData) => wallet.cancelSend(txData: txData),
            onError: (Object _) {},
          ),
        );
        return;
      }
      if (prepared == null) {
        final coin = wallet.cryptoCurrency;
        final formatter = ref.read(pAmountFormatter(coin));
        // In words for the user, its amounts as the wallet's are shown.
        final error = zcashErrorText(
          failure!,
          (zatoshis) => formatter.format(
            zatoshis.toAmountAsRaw(fractionDigits: coin.fractionDigits),
          ),
        );
        await showDialog<void>(
          context: context,
          builder: (_) => StackOkDialog(
            title: 'The funds were not moved',
            message: switch (failure) {
              final ZcashMoveException e => e.message,
              final ZcashSaplingParametersUnavailableException e =>
                e.toString(),
              _ =>
                'The transaction could not be prepared. Check that the '
                    'wallet is synced, then try again.\n\n$error',
            },
            desktopPopRootNavigator: Util.isDesktop,
          ),
        );
        return;
      }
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
              walletId: widget.walletId,
              onSuccess: () {},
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
              walletId: widget.walletId,
              onSuccess: () {},
              // A move that was sent comes back here, to what is left.
              routeOnSuccessName: ZcashMigrationView.routeName,
            ),
            settings: const RouteSettings(
              name: ConfirmTransactionView.routeName,
            ),
          ),
        );
      }
    } finally {
      _preparing = false;
      // What is left is read again, whether the move was sent or not: one
      // without an answer holds its funds, and preparing one syncs.
      _reload();
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDesktop = Util.isDesktop;
    final formatter = ref.watch(pAmountFormatter(_wallet.cryptoCurrency));
    return ConditionalParent(
      condition: !isDesktop,
      builder: (child) => Background(child: child),
      child: MasterScaffold(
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
                    Text(
                      'Migrate funds',
                      style: STextStyles.desktopH3(context),
                    ),
                  ],
                ),
              )
            : AppBar(
                leading: AppBarBackButton(onPressed: Navigator.of(context).pop),
                titleSpacing: 0,
                title: Text(
                  'Migrate funds',
                  style: STextStyles.navBarTitle(context),
                ),
              ),
        body: ConditionalParent(
          condition: !isDesktop,
          builder: (child) => SafeArea(
            child: Padding(padding: const EdgeInsets.all(16), child: child),
          ),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 640),
              child: FutureBuilder<Map<ZcashMovablePool, Amount>>(
                future: _funds,
                builder: (context, snapshot) {
                  if (snapshot.hasError) {
                    return Center(
                      child: Text(
                        'The funds of this wallet could not be read.',
                        textAlign: TextAlign.center,
                        style: STextStyles.smallMed14(context),
                      ),
                    );
                  }
                  final funds = snapshot.data;
                  if (funds == null) return const LoadingIndicator();
                  return ZcashMigrationPanel(
                    funds: funds,
                    format: formatter.format,
                    onMove: (pool) => unawaited(_move(pool)),
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The pools of [funds], each with what it holds and a button that moves it.
class ZcashMigrationPanel extends StatelessWidget {
  const ZcashMigrationPanel({
    super.key,
    required this.funds,
    required this.format,
    required this.onMove,
  });

  final Map<ZcashMovablePool, Amount> funds;
  final String Function(Amount amount) format;
  final ValueChanged<ZcashMovablePool> onMove;

  static String _title(ZcashMovablePool pool) => switch (pool) {
    ZcashMovablePool.sapling => 'Sapling funds',
    ZcashMovablePool.transparent => 'Transparent funds',
  };

  static String _detail(ZcashMovablePool pool) => switch (pool) {
    ZcashMovablePool.sapling =>
      'Funds received on a Sapling address of this wallet. Their move '
          'spends every Sapling note at once, and is public: everyone sees '
          'how much leaves Sapling. It needs the Sapling parameters, which '
          'are downloaded first if they are not on this device.',
    ZcashMovablePool.transparent =>
      'Funds received on a transparent address of this wallet. The '
          'transaction that moves them shows their amount and where they '
          'came from on the chain. Coins on different addresses move in one '
          'transaction, which shows that those addresses belong together: '
          'to keep them apart, move the coins of one address at a time in '
          'coin control. A coin that is frozen in coin control is not '
          'counted here and is not moved.',
  };

  @override
  Widget build(BuildContext context) => ListView(
    padding: Util.isDesktop ? const EdgeInsets.all(24) : EdgeInsets.zero,
    children: [
      Text(
        'A Zcash send spends the funds of the Ironwood pool. Funds this '
        'wallet holds in another pool count towards its balance and can be '
        'moved to Ironwood here, in a transaction to the wallet itself that '
        'you confirm like a send. A transaction moves up to 50 notes or '
        'coins.',
        style: STextStyles.smallMed14(context),
      ),
      const SizedBox(height: 16),
      for (final pool in ZcashMovablePool.values)
        Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: RoundedWhiteContainer(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(_title(pool), style: STextStyles.w600_14(context)),
                const SizedBox(height: 4),
                Text(_detail(pool), style: STextStyles.smallMed12(context)),
                const SizedBox(height: 12),
                Text(
                  format(funds[pool]!),
                  key: Key('zcash_movable_${pool.name}'),
                  style: STextStyles.w500_14(context),
                ),
                const SizedBox(height: 12),
                PrimaryButton(
                  key: Key('zcash_move_${pool.name}'),
                  buttonHeight: ButtonHeight.l,
                  label: 'Move to Ironwood',
                  enabled: funds[pool]!.raw > BigInt.zero,
                  onPressed: () => onMove(pool),
                ),
              ],
            ),
          ),
        ),
    ],
  );
}
