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
            StackRestoringUIState()..walletStates = {wallet.walletId: state},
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
  @override
  Future<bool> isInstalled() async => true;
}
