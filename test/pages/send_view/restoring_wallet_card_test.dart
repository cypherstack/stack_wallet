import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/models/stack_restoring_ui_state.dart';
import 'package:stackwallet/models/wallet_restore_state.dart';
import 'package:stackwallet/pages/settings_views/global_settings_view/stack_backup_views/sub_widgets/restoring_item_card.dart';
import 'package:stackwallet/pages/settings_views/global_settings_view/stack_backup_views/sub_widgets/restoring_wallet_card.dart';
import 'package:stackwallet/providers/stack_restore/stack_restoring_ui_state_provider.dart';
import 'package:stackwallet/services/zcash_sapling_parameters.dart';
import 'package:stackwallet/utilities/enums/stack_restoring_status.dart';

import 'support/fake_wallets.dart';
import 'support/send_view_harness.dart';

void main() {
  setUpAll(setUpSendViews);

  testWithoutAnimation(
    'Retry of a Zcash wallet opens it as the restore of the backup does',
    (tester) async {
      final parameters = ZcashSaplingParameters.instance;
      ZcashSaplingParameters.instance = _InstalledParameters();
      addTearDown(() => ZcashSaplingParameters.instance = parameters);
      final wallet = _WithoutRestoreHeight();
      final state = WalletRestoreState(
        walletId: wallet.walletId,
        walletName: 'Restore',
        coin: wallet.cryptoCurrency,
        restoringStatus: StackRestoringStatus.failed,
        wallet: wallet,
      );
      await pumpSendView(
        tester,
        wallet: wallet,
        desktop: true,
        view: RestoringWalletCard(
          provider: ChangeNotifierProvider<WalletRestoreState>((_) => state),
        ),
        overrides: [
          stackRestoringUIStateProvider.overrideWithValue(
            StackRestoringUIState()
              ..walletStates = {wallet.walletId: state}
              ..loaded = true,
          ),
        ],
      );
      final card = tester.widget<RestoringItemCard>(
        find.byType(RestoringItemCard),
      );
      card.onRightTapped?.call();
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(wallet.restores, [true]);
      expect(state.restoringState, StackRestoringStatus.failed);
    },
  );

  testWithoutAnimation(
    'Retry of a restore that failed before there was a wallet starts it again',
    (tester) async {
      final wallet = FakeBitcoinWallet();
      var restores = 0;
      final state = WalletRestoreState(
        walletId: wallet.walletId,
        walletName: 'Restore',
        coin: wallet.cryptoCurrency,
        restoringStatus: StackRestoringStatus.failed,
        restoreAgain: () async => restores++,
      );
      await pumpSendView(
        tester,
        wallet: wallet,
        desktop: true,
        view: RestoringWalletCard(
          provider: ChangeNotifierProvider<WalletRestoreState>((_) => state),
        ),
        overrides: [
          stackRestoringUIStateProvider.overrideWithValue(
            StackRestoringUIState()
              ..walletStates = {wallet.walletId: state}
              ..loaded = true,
          ),
        ],
      );
      final card = tester.widget<RestoringItemCard>(
        find.byType(RestoringItemCard),
      );
      card.onRightTapped?.call();
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(restores, 1);
      // It did not restore the wallet, so the card offers it once more.
      expect(state.restoringState, StackRestoringStatus.failed);
    },
  );

  for (final leaves in [false, true]) {
    testWithoutAnimation('Retry of a Zcash wallet that was not made, '
        '${leaves ? 'with the card gone before' : 'tapped again before'} the '
        'parameters were looked for, restores it '
        '${leaves ? 'not at all' : 'once'}', (tester) async {
      final original = ZcashSaplingParameters.instance;
      final parameters = _InstalledParameters();
      ZcashSaplingParameters.instance = parameters;
      addTearDown(() => ZcashSaplingParameters.instance = original);
      final wallet = FakeZcashWallet();
      final shown = ValueNotifier(true);
      var restores = 0;
      late final WalletRestoreState state;
      state = WalletRestoreState(
        walletId: wallet.walletId,
        walletName: 'Restore',
        coin: wallet.cryptoCurrency,
        restoringStatus: StackRestoringStatus.failed,
        restoreAgain: () async {
          restores++;
          state.restoringState = StackRestoringStatus.success;
        },
      );
      await pumpSendView(
        tester,
        wallet: wallet,
        desktop: true,
        view: ValueListenableBuilder<bool>(
          valueListenable: shown,
          child: RestoringWalletCard(
            provider: ChangeNotifierProvider<WalletRestoreState>((_) => state),
          ),
          builder: (_, shown, card) => shown ? card! : const SizedBox(),
        ),
        overrides: [
          stackRestoringUIStateProvider.overrideWithValue(
            StackRestoringUIState()
              ..walletStates = {wallet.walletId: state}
              ..loaded = true,
          ),
        ],
      );
      VoidCallback? retry() => tester
          .widget<RestoringItemCard>(find.byType(RestoringItemCard))
          .onRightTapped;

      final looked = parameters.looked = Completer<void>();
      final tap = retry()!;
      tap();
      tap();
      await tester.pump();
      expect(retry(), isNull);
      expect(restores, 0);

      shown.value = !leaves;
      await tester.pump();
      looked.complete();
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(restores, leaves ? 0 : 1);
      expect(
        state.restoringState,
        leaves ? StackRestoringStatus.failed : StackRestoringStatus.success,
      );
    });
  }
}

/// A wallet whose backup says no restore height. [init] refuses it when it is
/// told that this is a restore.
class _WithoutRestoreHeight extends FakeZcashWallet {
  final restores = <bool?>[];

  @override
  Future<void> init({bool? isRestore}) async {
    restores.add(isRestore);
    throw StateError('no restore height');
  }
}

class _InstalledParameters extends Fake implements ZcashSaplingParameters {
  /// What a look for them waits for.
  Completer<void>? looked;

  @override
  Future<bool> isInstalled() async {
    await looked?.future;
    return true;
  }
}
