import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

import '../../pages_desktop_specific/desktop_home_view.dart';
import '../../providers/providers.dart';
import '../../route_generator.dart';
import '../../services/event_bus/events/global/wallet_sync_status_changed_event.dart';
import '../../services/event_bus/global_event_bus.dart';
import '../../services/tor_service.dart';
import '../../themes/stack_colors.dart';
import '../../utilities/amount/amount.dart';
import '../../utilities/amount/amount_formatter.dart';
import '../../utilities/logger.dart';
import '../../utilities/stack_file_system.dart';
import '../../utilities/text_styles.dart';
import '../../utilities/util.dart';
import '../../utilities/zcash_sapling_parameters_gate.dart';
import '../../wallets/models/tx_data.dart';
import '../../wallets/wallet/impl/zcash_wallet.dart';
import '../../wallets/wallet/intermediate/zcash_orchard_migration.dart';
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
/// coins, to Ironwood, the pool a send spends from, and plans and follows
/// the migration of its Orchard funds.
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

  /// Whether an action on the Orchard migration is under way, which a
  /// second press waits for.
  bool _orchardBusy = false;

  ZcashWallet get _wallet =>
      ref.read(pWallets).getWallet(widget.walletId) as ZcashWallet;

  Future<_Funds> _load() async => (
    movable: await _wallet.movableFunds(),
    orchard: await _wallet.orchardMigration(),
  );

  StreamSubscription<WalletSyncStatusChangedEvent>? _synced;

  /// Changes when the migration does, which a broadcast does without a
  /// sync.
  late final ValueListenable<int> _orchardChanges;

  @override
  void initState() {
    super.initState();
    _funds = _load();
    _orchardChanges = _wallet.orchardMigrationChanges..addListener(_reload);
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
    _orchardChanges.removeListener(_reload);
    super.dispose();
  }

  void _reload() {
    if (!mounted) return;
    setState(() {
      _funds = _load();
    });
  }

  Future<void> _tell(String title, String message) => showDialog<void>(
    context: context,
    builder: (_) => StackOkDialog(
      title: title,
      message: message,
      desktopPopRootNavigator: Util.isDesktop,
    ),
  );

  /// Runs [action] on the Orchard migration, one at a time, and tells the
  /// user why it failed when it did.
  Future<void> _onOrchard(String failed, Future<void> Function() action) async {
    if (_preparing || _orchardBusy) return;
    setState(() => _orchardBusy = true);
    try {
      await action();
    } on ZcashMigrationStartedException catch (e) {
      if (mounted) await _tell('The migration may have started', e.message);
    } on ZcashMoveException catch (e) {
      if (mounted) await _tell(failed, e.message);
    } catch (e) {
      if (mounted) await _tell(failed, zcashErrorText(e, _format));
    } finally {
      if (mounted) setState(() => _orchardBusy = false);
      _reload();
    }
  }

  String _format(int zatoshis) => ref
      .read(pAmountFormatter(_wallet.cryptoCurrency))
      .format(
        Amount(
          rawValue: BigInt.from(zatoshis),
          fractionDigits: _wallet.cryptoCurrency.fractionDigits,
        ),
      );

  /// Plans the migration of the Orchard funds from what the last sync
  /// found, shows the user its whole schedule and what the nodes it is sent
  /// to can learn, and starts it once the user agrees. Nothing syncs.
  Future<void> _planOrchard() =>
      _onOrchard('The migration was not planned', () async {
        final proposal = await _wallet.proposeOrchardMigration();
        if (!mounted) return;
        final agreed = Util.isDesktop
            ? await showDialog<bool>(
                context: context,
                builder: (_) => DesktopDialog(
                  maxWidth: 720,
                  // As high as the screen allows: the schedule scrolls.
                  maxHeight: null,
                  child: ZcashOrchardMigrationReview(
                    proposal: proposal,
                    format: _format,
                  ),
                ),
              )
            : await Navigator.of(context).push<bool>(
                RouteGenerator.getRoute<bool>(
                  shouldUseMaterialRoute: RouteGenerator.useMaterialPageRoute,
                  builder: (_) => ZcashOrchardMigrationReview(
                    proposal: proposal,
                    format: _format,
                  ),
                  settings: const RouteSettings(
                    name: ZcashOrchardMigrationReview.routeName,
                  ),
                ),
              );
        if (agreed == true) await _wallet.startOrchardMigration(proposal);
      });

  Future<void> _stopOrchard() =>
      _onOrchard('The migration was not stopped', () async {
        if (!await confirmZcashChoice(
          context,
          title: 'Stop the migration?',
          message:
              'The wallet will not send or retry any more transactions for '
              'this migration. Transactions already sent may still be mined. '
              'Wait for them to be mined or expire before planning a new move.',
          confirm: 'Stop',
          confirmKey: const Key('zcash_stop_orchard_confirm'),
        )) {
          return;
        }
        await _wallet.stopOrchardMigration();
      });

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
                    onPlanOrchard: () => unawaited(_planOrchard()),
                    onRetryOrchard: () => unawaited(
                      _onOrchard(
                        'The migration was not planned again',
                        _wallet.retryOrchardMigration,
                      ),
                    ),
                    onSendOrchardNow: () => unawaited(
                      _onOrchard(
                        'The transaction was not sent',
                        _wallet.sendOrchardMigrationNow,
                      ),
                    ),
                    onStopOrchard: () => unawaited(_stopOrchard()),
                    orchardBusy: _orchardBusy,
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

/// "about 3 hours", "about 40 minutes", "about 2 days".
String zcashAbout(Duration wait) {
  if (wait.inMinutes < 90) {
    final minutes = wait.inMinutes < 1 ? 1 : wait.inMinutes;
    return 'about $minutes ${minutes == 1 ? 'minute' : 'minutes'}';
  }
  if (wait.inHours < 48) return 'about ${(wait.inMinutes / 60).round()} hours';
  return 'about ${(wait.inHours / 24).round()} days';
}

/// The pools of [funds], each with what it holds and a button that moves it,
/// and the Orchard funds, which move in a migration: see [orchard].
class ZcashMigrationPanel extends StatelessWidget {
  const ZcashMigrationPanel({
    super.key,
    required this.funds,
    required this.orchard,
    required this.format,
    required this.onMove,
    required this.onPlanOrchard,
    required this.onRetryOrchard,
    required this.onSendOrchardNow,
    required this.onStopOrchard,
    this.orchardBusy = false,
  });

  final Map<ZcashMovablePool, Amount> funds;
  final ZcashOrchardMigration orchard;
  final String Function(Amount amount) format;
  final ValueChanged<ZcashMovablePool> onMove;
  final VoidCallback onPlanOrchard;
  final VoidCallback onRetryOrchard;
  final VoidCallback onSendOrchardNow;
  final VoidCallback onStopOrchard;

  /// Whether an action on the Orchard migration is under way: its buttons
  /// wait for it.
  final bool orchardBusy;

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

  String _zatoshis(int zatoshis) =>
      format(Amount(rawValue: BigInt.from(zatoshis), fractionDigits: 8));

  /// What the Orchard migration is doing, a line each.
  List<String> _orchardStatus() {
    final record = orchard.record;
    if (orchard.unreadable) {
      return [
        'The migration on file could not be read. A transaction it sent '
            'may still be mined. Keep this wallet and try reopening it.',
      ];
    }
    final transferMinimum = _zatoshis(
      zcash.Zip318Parameters.provisional.maxResidualValueZatoshis,
    );
    final tooLittle =
        'Too little to move: a transfer moves $transferMinimum '
        'at least and pays a fee of '
        '${_zatoshis(orchard.transferFee)}, and the transaction '
        'that makes a note of that value pays '
        '${_zatoshis(orchard.preparationFee)}.';
    if (record == null) {
      return [
        // Its first step is built before the migration is on file.
        if (orchard.building)
          'The migration is being started. This can take a few minutes.'
        else if (orchard.orchardZatoshis == 0)
          'Nothing to move.'
        else if (!orchard.canMove)
          tooLittle
        else
          'No migration is planned.',
      ];
    }
    final lines = <String>[];
    if (orchard.building) {
      lines.add(
        'The next transaction is being built. This can take a few minutes.',
      );
    }
    if (record.observeOnly && (!record.stopped || record.engine != null)) {
      lines.add('Update the app to verify this migration.');
      return lines;
    }
    final needsStop = record.needsNewPlan || record.outsideSpend;
    if (record.stopped) {
      lines.add(
        'The migration was stopped. A transaction that was sent may still be '
        'mined.',
      );
      if (orchard.sentUntil case final until?) {
        lines.add(
          'A new migration can be planned once the transaction that was sent '
          'is mined, or block $until is past.',
        );
      }
    } else if (needsStop) {
      lines.add(
        record.needsNewPlan
            ? 'The signed schedule can no longer be completed.'
            : 'Orchard funds of this wallet were spent outside the migration, '
                  'so its schedule no longer fits what is left.',
      );
      lines.add('Stop this migration before planning a new one.');
      if (orchard.orchardZatoshis > 0 && !orchard.canMove) lines.add(tooLittle);
    }
    final total = orchard.transferCount;
    if (total > 0) {
      lines.add(
        '${orchard.transfersMined} of $total transfers mined, '
        '${_zatoshis(orchard.movedZatoshis)} moved.',
      );
    }
    if (orchard.preparationsWaiting > 0) {
      final count = orchard.preparationsWaiting;
      lines.add(
        count == 1
            ? 'A preparation transaction was sent and waits to be mined.'
            : '$count preparation transactions were sent and wait to be '
                  'mined.',
      );
    }
    final inactive = record.stopped || needsStop;
    if (record.shiftedBlocks case final shifted? when !inactive) {
      lines.add(
        'Transactions could not be sent at their time: the wallet was '
        'closed or could not reach the node, or they waited for a '
        'preparation. The first is sent now, and the rest of the schedule '
        'moved '
        '${zcashAbout(Duration(seconds: shifted * orchard.secondsPerBlock))} '
        'later.',
      );
    }
    if (orchard.stepsToRetry > 0) {
      final count = orchard.stepsToRetry;
      // A migration under way plans a transaction that expired again by
      // itself: what waits for the user is one a node refused.
      lines.add(
        inactive
            ? count == 1
                  ? 'A transaction expired before it was mined, or a node '
                        'refused it.'
                  : '$count transactions expired before they were mined, or '
                        'a node refused them.'
            : record.hasRefusal
            ? 'A node refused a transaction. The migration is paused '
                  'until you choose Retry or Stop.'
            : 'The wallet checks expired transactions at the next sync.',
      );
      // What the node said, once for each reason it gave.
      final reasons = {
        for (final step in record.steps)
          if (step.state == ZcashMigrationStepState.refused)
            if (step.failure?.trim() case final reason? when reason.isNotEmpty)
              reason,
      };
      if (reasons.isNotEmpty) {
        lines.add('The node said: ${reasons.join('; ')}.');
      }
    }
    final failure = orchard.next?.failure;
    if (failure != null) {
      lines.add('The next transaction could not be built: $failure');
    }
    if (inactive) return lines;
    if (orchard.finishing) {
      final at = orchard.finalAt;
      final when = at == null
          ? ''
          : ', at block $at, in ${zcashAbout(orchard.until(at))}';
      lines.add(
        'Every transaction of the migration is mined. The migration is kept '
        'until the last of them is too deep to leave the chain$when, so that '
        'it is sent again if a reorganisation takes its block out.',
      );
      return lines;
    }
    // What a broadcast, or Send now, hands to the node next: a built step
    // goes before one with no answer that was the last handed over.
    if (orchard.toSend?.state == ZcashMigrationStepState.built) {
      lines.add(
        orchard.unanswered == null
            ? 'The next transaction is built and is sent shortly.'
            : 'The next transaction is built and is sent shortly, or now. A '
                  'transaction the node did not answer is sent again after it.',
      );
    } else if (orchard.unanswered case final step?) {
      lines.add(switch (step.failure?.trim()) {
        final reason? when reason.isNotEmpty =>
          'The node refused a copy of a transaction that was sent before: '
              '$reason. A node may have the one sent before. The wallet sends '
              'it again a while after its next sync, or now.',
        _ =>
          'A transaction was sent and the node did not answer. The wallet '
              'sends it again a while after its next sync, or now.',
      });
    } else if (orchard.ready != null) {
      lines.add('The next transaction is built and is sent shortly.');
    } else if (orchard.next case final next?) {
      final what = next.isPreparation
          ? 'a preparation transaction'
          : 'a transfer of ${_zatoshis(next.denominationZatoshis)}';
      final wait = orchard.until(next.broadcastHeight);
      lines.add(
        orchard.nextWaits
            ? 'Next, $what, once the required preparations are mined.'
            : wait == Duration.zero
            ? 'Next, $what. The wallet checks the inputs and anchor before '
                  'building it.'
            : 'Next, $what, at block ${next.broadcastHeight}, in '
                  '${zcashAbout(wait)}.',
      );
    }
    return lines;
  }

  Widget _orchardCard(BuildContext context) {
    final record = orchard.unreadable ? null : orchard.record;
    // The native plan owns its inputs until Stop. Transactions already sent
    // can still spend them until they are mined or expire.
    final canPlan =
        orchard.canMove &&
        !orchard.unreadable &&
        (record == null ||
            (record.stopped &&
                !record.observeOnly &&
                orchard.sentUntil == null));
    final active = record != null && !record.stopped && !record.observeOnly;
    final needsStop = active && (record.needsNewPlan || record.outsideSpend);
    return RoundedWhiteContainer(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Orchard funds', style: STextStyles.w600_14(context)),
          const SizedBox(height: 4),
          Text(
            'Funds this wallet received before the Ironwood upgrade. They are '
            'at risk until they move to Ironwood. Their move is public: '
            'everyone sees what leaves Orchard. The migration moves them in '
            'round amounts that many wallets use, one transaction each, at '
            'random times hours apart, after a few transactions inside '
            'Orchard that split them into notes of those amounts. You see '
            'the whole schedule, and its fees, before anything is sent.',
            style: STextStyles.smallMed12(context),
          ),
          const SizedBox(height: 12),
          Text(
            _zatoshis(orchard.orchardZatoshis),
            key: const Key('zcash_movable_orchard'),
            style: STextStyles.w500_14(context),
          ),
          for (final line in _orchardStatus()) ...[
            const SizedBox(height: 4),
            Text(line, style: STextStyles.smallMed12(context)),
          ],
          const SizedBox(height: 12),
          if (canPlan)
            PrimaryButton(
              key: const Key('zcash_plan_orchard'),
              buttonHeight: ButtonHeight.l,
              label: record == null ? 'Plan the move' : 'Plan again',
              enabled: !orchardBusy,
              onPressed: onPlanOrchard,
            ),
          if (active && !needsStop) ...[
            if (record.hasRefusal) ...[
              PrimaryButton(
                key: const Key('zcash_retry_orchard'),
                buttonHeight: ButtonHeight.l,
                label: 'Retry after sync',
                enabled: !orchardBusy,
                onPressed: onRetryOrchard,
              ),
              const SizedBox(height: 8),
            ],
            if (orchard.unanswered != null || orchard.ready != null) ...[
              PrimaryButton(
                key: const Key('zcash_send_orchard_now'),
                buttonHeight: ButtonHeight.l,
                label: 'Send now',
                enabled: !orchardBusy,
                onPressed: onSendOrchardNow,
              ),
              const SizedBox(height: 8),
            ],
          ],
          if (active && (needsStop || !orchard.finishing))
            SecondaryButton(
              key: const Key('zcash_stop_orchard'),
              buttonHeight: ButtonHeight.l,
              label: 'Stop the migration',
              enabled: !orchardBusy,
              onPressed: onStopOrchard,
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ListView(
    padding: Util.isDesktop ? const EdgeInsets.all(24) : EdgeInsets.zero,
    children: [
      Text(
        'A Zcash send spends the funds of the Ironwood pool. Funds this '
        'wallet holds in another pool count towards its balance and can be '
        'moved to Ironwood here. Sapling and transparent funds move in a '
        'transaction to the wallet itself that you confirm like a send, up '
        'to 50 notes or coins each.',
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
      if (orchard.orchardZatoshis > 0 ||
          orchard.record != null ||
          orchard.unreadable)
        Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: _orchardCard(context),
        ),
    ],
  );
}

/// The schedule of a migration of Orchard funds, which the user reads and
/// agrees to before anything of it is sent, with what the nodes it is sent
/// to can learn. It pops true when the user starts it.
class ZcashOrchardMigrationReview extends ConsumerStatefulWidget {
  const ZcashOrchardMigrationReview({
    super.key,
    required this.proposal,
    required this.format,
  });

  static const routeName = '/zcashOrchardMigrationReview';

  final ZcashOrchardMigrationProposal proposal;
  final String Function(int zatoshis) format;

  @override
  ConsumerState<ZcashOrchardMigrationReview> createState() =>
      _ZcashOrchardMigrationReviewState();
}

class _ZcashOrchardMigrationReviewState
    extends ConsumerState<ZcashOrchardMigrationReview> {
  ZcashOrchardMigrationProposal get proposal => widget.proposal;
  String Function(int zatoshis) get format => widget.format;

  /// Whether Tor is starting, which takes a while: the migration starts once
  /// it is connected.
  bool _torStarting = false;

  /// Starts Tor and turns it on in the settings once it is connected, as the
  /// Tor settings do, whether or not this review is still open then.
  Future<void> _turnOnTor() async {
    if (_torStarting) return;
    setState(() => _torStarting = true);
    // Read now: a review that was closed meanwhile can read nothing.
    final tor = ref.read(pTorService);
    final prefs = ref.read(prefsChangeNotifierProvider);
    try {
      final torDir = await StackFileSystem.applicationTorDirectory();
      tor.init(torDataDirPath: torDir.path);
      await tor.start();
      prefs.useTor = true;
    } catch (e, s) {
      Logging.instance.e('Tor could not be started', error: e, stackTrace: s);
      if (mounted) {
        await showDialog<void>(
          context: context,
          builder: (_) => StackOkDialog(
            title: 'Tor could not be started',
            message:
                'Tor is off. Each transaction is sent to the node '
                'straight from this device.',
            desktopPopRootNavigator: Util.isDesktop,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _torStarting = false);
    }
  }

  String _when(int height) {
    final wait = proposal.until(height);
    return wait == Duration.zero
        ? 'block $height, now'
        : 'block $height, in ${zcashAbout(wait)}';
  }

  Widget _privacy(BuildContext context) {
    final useTor = ref.watch(
      prefsChangeNotifierProvider.select((p) => p.useTor),
    );
    return RoundedWhiteContainer(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Network privacy', style: STextStyles.w600_14(context)),
          const SizedBox(height: 4),
          Text(
            useTor
                ? 'Tor is on. Each transaction of the migration is sent '
                      'through Tor on a circuit of its own, and waits while '
                      'Tor is not connected. The sync before it reads what '
                      'it needs from the chain the way every sync of the '
                      'wallet does, about a minute before it is sent.'
                : 'Tor is off. Each transaction is sent to the node straight '
                      'from this device.',
            key: const Key('zcash_orchard_tor_status'),
            style: STextStyles.smallMed12(context),
          ),
          const SizedBox(height: 8),
          Text(
            'The node a transaction is sent to sees the IP address it comes '
            'from, and the amount each transfer moves out of Orchard is '
            'public. A node, or someone who watches the network, that sees '
            'several of them come from one IP address can link them, and '
            'learn about how much this wallet moved. Tor hides the IP '
            'address. A VPN you trust also helps. The wallet\'s node also '
            'sees what each sync asks for: the state of the chain a transfer '
            'is built on is read by the sync before it, so that node can tie '
            'a transfer to this wallet by that and its timing.',
            style: STextStyles.smallMed12(context),
          ),
          if (!useTor) ...[
            const SizedBox(height: 12),
            SecondaryButton(
              key: const Key('zcash_orchard_use_tor'),
              buttonHeight: ButtonHeight.l,
              label: _torStarting ? 'Connecting to Tor…' : 'Turn on Tor',
              enabled: !_torStarting,
              onPressed: () => unawaited(_turnOnTor()),
            ),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDesktop = Util.isDesktop;
    final record = proposal.record;
    final preparations = record.preparations.toList();
    final transfers = record.transfers.toList();
    final remaining = proposal.remainingZatoshis;
    final splits = preparations.length == 1
        ? 'transaction splits'
        : 'transactions split';
    final body = ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Text(
          'This wallet holds ${format(proposal.orchardZatoshis)} in Orchard. '
          'The migration moves ${format(proposal.migratedZatoshis)} to '
          'Ironwood in ${transfers.length} '
          '${transfers.length == 1 ? 'transfer' : 'transfers'}, for '
          '${format(proposal.feeZatoshis)} in fees.'
          '${remaining > 0 ? ' ${format(remaining)} stays in Orchard for '
                    'now: what is too little for a transfer and its fee, '
                    'what was received too recently, and what is more than '
                    'one migration moves, which a later one can.' : ''}',
          key: const Key('zcash_orchard_summary'),
          style: STextStyles.smallMed14(context),
        ),
        const SizedBox(height: 16),
        if (preparations.isNotEmpty) ...[
          Text('First, inside Orchard', style: STextStyles.w600_14(context)),
          const SizedBox(height: 4),
          Text(
            '${preparations.length} $splits '
            'the funds into notes of the amounts below. Each pays a fee of '
            '${format(preparations.first.feeZatoshis)}.',
            style: STextStyles.smallMed12(context),
          ),
          const SizedBox(height: 4),
          for (final step in preparations)
            Text(
              'Preparation at ${_when(step.broadcastHeight)}',
              style: STextStyles.smallMed12(context),
            ),
          const SizedBox(height: 16),
        ],
        if (proposal.ticket != null) ...[
          Text(
            'Starting this migration reads the chain to verify your notes '
            'and signs the scheduled transactions on this device. The wallet '
            'saves them encrypted and proves them as they become due. '
            'An expired transfer may need a new signature. You can stop '
            'before the remaining transactions are sent.',
            style: STextStyles.smallMed12(context),
          ),
          const SizedBox(height: 16),
        ],
        Text('Then, to Ironwood', style: STextStyles.w600_14(context)),
        const SizedBox(height: 4),
        Text(
          'Each transfer pays a fee of '
          '${format(transfers.isEmpty ? 0 : transfers.first.feeZatoshis)}. '
          'A transfer whose notes come from a preparation waits until that '
          'preparation is mined.',
          style: STextStyles.smallMed12(context),
        ),
        const SizedBox(height: 4),
        for (final step in transfers)
          Text(
            '${format(step.denominationZatoshis)} at '
            '${_when(step.broadcastHeight)}',
            style: STextStyles.smallMed12(context),
          ),
        const SizedBox(height: 16),
        _privacy(context),
        const SizedBox(height: 16),
        Text(
          'The times are estimates, and the migration is not guaranteed to '
          'finish. The wallet builds and sends each transaction only while '
          'it is open, a while after a sync. A transaction whose time passed '
          'while the wallet was closed is sent after it is opened again, '
          'and the rest of the schedule moves later by as much, as it does '
          'when a transaction is held up for a while another way. You can '
          'stop the migration at any time. If you spend Orchard funds '
          'another way, stop this migration before planning another.',
          style: STextStyles.smallMed12(context),
        ),
        const SizedBox(height: 16),
        Row(
          children: [
            Expanded(
              child: SecondaryButton(
                buttonHeight: ButtonHeight.l,
                label: 'Cancel',
                onPressed: () => Navigator.of(context).pop(false),
              ),
            ),
            const SizedBox(width: 16),
            Expanded(
              child: PrimaryButton(
                key: const Key('zcash_start_orchard'),
                buttonHeight: ButtonHeight.l,
                label: 'Start the migration',
                enabled: !_torStarting,
                onPressed: () => Navigator.of(context).pop(true),
              ),
            ),
          ],
        ),
      ],
    );
    if (isDesktop) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(32, 32, 32, 0),
            child: Text(
              'Migrate Orchard funds',
              style: STextStyles.desktopH3(context),
            ),
          ),
          Flexible(child: body),
        ],
      );
    }
    return Background(
      child: Scaffold(
        backgroundColor: Theme.of(context).extension<StackColors>()!.background,
        appBar: AppBar(
          leading: AppBarBackButton(
            onPressed: () => Navigator.of(context).pop(false),
          ),
          titleSpacing: 0,
          title: Text(
            'Migrate Orchard funds',
            style: STextStyles.navBarTitle(context),
          ),
        ),
        body: SafeArea(child: body),
      ),
    );
  }
}
