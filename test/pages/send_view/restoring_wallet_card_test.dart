import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/models/stack_restoring_ui_state.dart';
import 'package:stackwallet/models/wallet_restore_state.dart';
import 'package:stackwallet/pages/settings_views/global_settings_view/stack_backup_views/sub_widgets/restoring_item_card.dart';
import 'package:stackwallet/pages/settings_views/global_settings_view/stack_backup_views/sub_widgets/restoring_wallet_card.dart';
import 'package:stackwallet/providers/stack_restore/stack_restoring_ui_state_provider.dart';
import 'package:stackwallet/utilities/enums/stack_restoring_status.dart';

import 'support/fake_wallets.dart';
import 'support/send_view_harness.dart';

void main() {
  setUpAll(setUpSendViews);

  testWithoutAnimation(
    'Retry of a restore that failed before there was a wallet starts it again',
    (tester) async {
      final wallet = FakeBitcoinWallet();
      var restores = 0;
      final provider = ChangeNotifierProvider<WalletRestoreState>(
        (ref) => WalletRestoreState(
          walletId: wallet.walletId,
          walletName: 'Restore',
          coin: wallet.cryptoCurrency,
          restoringStatus: StackRestoringStatus.failed,
          restoreAgain: () async => restores++,
        ),
      );
      await pumpSendView(
        tester,
        wallet: wallet,
        desktop: true,
        view: RestoringWalletCard(provider: provider),
        overrides: [
          stackRestoringUIStateProvider.overrideWithValue(
            StackRestoringUIState()..loaded = true,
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
    },
  );
}
