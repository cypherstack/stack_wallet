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

/// Moves what a Zcash wallet holds in the Sapling and Orchard pools, and its
/// transparent coins, to Ironwood, the pool a send spends from.
class ZcashMigrationView extends ConsumerStatefulWidget {
  const ZcashMigrationView({super.key, required this.walletId});

  static const routeName = '/zcashMigration';

  final String walletId;

  @override
  ConsumerState<ZcashMigrationView> createState() => _ZcashMigrationViewState();
}

class _ZcashMigrationViewState extends ConsumerState<ZcashMigrationView> {
  late Future<_Funds> _funds;
  bool _preparing = false;

  ZcashWallet get _wallet =>
      ref.read(pWallets).getWallet(widget.walletId) as ZcashWallet;

  Future<_Funds> _load({bool scheduleOrchard = false}) async => (
    movable: await _wallet.movableFunds(),
    orchard: await _wallet.orchardMigration(schedule: scheduleOrchard),
  );
  StreamSubscription<WalletSyncStatusChangedEvent>? _synced;

  @override
  void initState() {
    super.initState();
    _funds = _load();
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
      _funds = _load();
    });
  }

  /// Draws the next transfer of the Orchard funds and shows when it is due.
  void _scheduleOrchard() {
    if (_preparing) return;
    setState(() {
      _funds = _load(scheduleOrchard: true);
    });
  }

  Future<void> _move(ZcashMovablePool pool) async {
    if (_preparing) return;
    _preparing = true;
    try {
      // A move of Sapling or Orchard funds reads the blocks since its oldest
      // note for the witnesses, which can take long: the dialog says how far
      // it is, and lets the user give up.
      final cancellation = ZcashMoveCancellation();
      final progress = ValueNotifier<String?>(null);
      final navigator = Navigator.of(context, rootNavigator: true);
      TxData? prepared;
      Object? failure;
      var waiting = true;
      final preparing = _wallet.prepareMoveToIronwood(
        pool,
        onWitnessProgress: (scanned, total) =>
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
              if (waiting && mounted) navigator.pop();
            }),
      );
      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (context) => PopScope(
          canPop: false,
          child: Container(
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
                    navigator.pop();
                  },
                ),
              ),
            ),
          ),
        ),
      );
      waiting = false;
      if (cancellation.isCancelled) {
        // The wallet stops at the next piece of blocks and drops the move.
        // One it had prepared before it saw this is dropped here.
        unawaited(
          preparing.then<void>(
            (txData) => _wallet.cancelSend(txData: txData),
            onError: (Object _) {},
          ),
        );
        return;
      }
      if (!mounted) return;
      if (prepared == null) {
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
                    'wallet is synced, then try again.\n\n$failure',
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
              onSuccess: _reload,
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
              onSuccess: _reload,
            ),
            settings: const RouteSettings(
              name: ConfirmTransactionView.routeName,
            ),
          ),
        );
      }
    } finally {
      _preparing = false;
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
              child: FutureBuilder<_Funds>(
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
                    funds: funds.movable,
                    orchard: funds.orchard,
                    format: formatter.format,
                    onMove: (pool) => unawaited(_move(pool)),
                    onScheduleOrchard: _scheduleOrchard,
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

typedef _Funds = ({
  Map<ZcashMovablePool, Amount> movable,
  ZcashOrchardMigration orchard,
});

/// The pools of [funds], each with what it holds and a button that moves it.
/// Orchard funds move one scheduled transfer at a time, see [orchard].
class ZcashMigrationPanel extends StatelessWidget {
  const ZcashMigrationPanel({
    super.key,
    required this.funds,
    required this.orchard,
    required this.format,
    required this.onMove,
    required this.onScheduleOrchard,
  });

  final Map<ZcashMovablePool, Amount> funds;
  final ZcashOrchardMigration orchard;
  final String Function(Amount amount) format;
  final ValueChanged<ZcashMovablePool> onMove;
  final VoidCallback onScheduleOrchard;

  static String _title(ZcashMovablePool pool) => switch (pool) {
    ZcashMovablePool.sapling => 'Sapling funds',
    ZcashMovablePool.transparent => 'Transparent funds',
    ZcashMovablePool.orchard => 'Orchard funds',
  };

  static String _detail(ZcashMovablePool pool) => switch (pool) {
    ZcashMovablePool.sapling =>
      'Funds received on a Sapling address of this wallet. Moving them '
          'needs the Sapling parameters, which are downloaded first if they '
          'are not on this device.',
    ZcashMovablePool.transparent =>
      'Funds received on a transparent address of this wallet. The '
          'transaction that moves them shows their amount and where they '
          'came from on the chain.',
    ZcashMovablePool.orchard =>
      'Funds this wallet received before the Ironwood upgrade. The amount '
          'of every transaction that moves them is public, so they move in '
          'round amounts that many wallets use (1, 2 or 5 times a power of '
          'ten, 0.01 at least), one transaction for each amount, each with '
          'a fee of 0.00015. A transaction is sent a random time, usually a '
          'few hours, after the one before it was mined, so moving '
          'everything takes several visits to this screen. What is too '
          'little for an amount and its fee stays in Orchard.',
  };

  /// "about 3 hours", "about 40 minutes".
  static String _about(Duration wait) {
    if (wait.inMinutes < 90) {
      final minutes = wait.inMinutes < 1 ? 1 : wait.inMinutes;
      return 'about $minutes ${minutes == 1 ? 'minute' : 'minutes'}';
    }
    final hours = (wait.inMinutes / 60).round();
    return 'about $hours hours';
  }

  /// What [pool] holds that can move, and for Orchard in how many
  /// transactions.
  String _amount(ZcashMovablePool pool) {
    final amount = format(funds[pool]!);
    final count = orchard.transfersLeft;
    if (pool != ZcashMovablePool.orchard || count == 0) return amount;
    return '$amount in $count ${count == 1 ? 'transaction' : 'transactions'}';
  }

  /// What the Orchard funds are doing, under their amount.
  String _orchardStatus() {
    final next = orchard.nextAmount;
    if (next == null) {
      return orchard.transfersLeft == 0
          ? 'Nothing to move.'
          : 'No transaction is scheduled.';
    }
    if (orchard.nextWasSent) {
      return 'A transaction of ${format(next)} was sent and is not mined '
          'yet. It can be sent again.';
    }
    final wait = orchard.nextWait;
    return wait == null
        ? 'The next transaction, of ${format(next)}, is ready.'
        : 'The next transaction, of ${format(next)}, is scheduled for block '
              '${orchard.nextHeight}, in ${_about(wait)}.';
  }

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
                  _amount(pool),
                  key: Key('zcash_movable_${pool.name}'),
                  style: STextStyles.w500_14(context),
                ),
                if (pool == ZcashMovablePool.orchard) ...[
                  const SizedBox(height: 4),
                  Text(
                    _orchardStatus(),
                    key: const Key('zcash_orchard_status'),
                    style: STextStyles.smallMed12(context),
                  ),
                ],
                const SizedBox(height: 12),
                if (pool == ZcashMovablePool.orchard &&
                    orchard.nextAmount == null)
                  PrimaryButton(
                    key: const Key('zcash_schedule_orchard'),
                    buttonHeight: ButtonHeight.l,
                    label: 'Schedule the next transaction',
                    enabled: orchard.transfersLeft > 0,
                    onPressed: onScheduleOrchard,
                  )
                else
                  PrimaryButton(
                    key: Key('zcash_move_${pool.name}'),
                    buttonHeight: ButtonHeight.l,
                    label:
                        pool == ZcashMovablePool.orchard && orchard.nextWasSent
                        ? 'Send again'
                        : 'Move to Ironwood',
                    enabled: pool == ZcashMovablePool.orchard
                        ? orchard.nextIsDue
                        : funds[pool]!.raw > BigInt.zero,
                    onPressed: () => onMove(pool),
                  ),
              ],
            ),
          ),
        ),
    ],
  );
}
