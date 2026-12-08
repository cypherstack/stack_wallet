import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/isar/models/isar_models.dart';
import 'package:stackwallet/pages/coin_control/coin_control_view.dart';
import 'package:stackwallet/pages/coin_control/utxo_card.dart';
import 'package:stackwallet/wallets/isar/providers/wallet_info_provider.dart';
import 'package:stackwallet/widgets/custom_buttons/dropdown_button.dart';

import '../send_view/support/fake_wallets.dart';
import '../send_view/support/send_view_harness.dart';

void main() {
  setUpAll(() async {
    await setUpSendViews();
    await MainDB.instance.initMainDB();
  });

  testWithoutAnimation(
    'a coin that a refresh took is not listed further down, under its address',
    (tester) async {
      final isar = MainDB.instance.isar;
      final wallet = FakeBitcoinWallet();
      final coins = [
        for (var i = 10; i < 50; i++)
          UTXO(
            walletId: wallet.walletId,
            txid: '$i' * 32,
            vout: 0,
            value: 1000,
            name: '',
            isBlocked: false,
            blockedReason: null,
            isCoinbase: false,
            blockHash: null,
            blockHeight: 1,
            blockTime: null,
            address: 'address $i',
          ),
      ];
      isar.writeTxnSync(() => isar.utxos.putAllSync(coins));
      await pumpSendView(
        tester,
        wallet: wallet,
        desktop: false,
        view: CoinControlView(
          walletId: wallet.walletId,
          type: CoinControlViewType.manage,
        ),
        overrides: [pWalletChainHeight(wallet.walletId).overrideWithValue(9)],
      );
      tester
          .widget<JDropdownIconButton<CCSortDescriptor>>(
            find.byType(JDropdownIconButton<CCSortDescriptor>),
          )
          .onSelectionChanged!(CCSortDescriptor.address);
      await tester.pump();
      Finder card(UTXO coin) => find.byWidgetPredicate(
        (widget) => widget is UtxoCard && widget.utxo.txid == coin.txid,
        skipOffstage: false,
      );
      expect(card(coins.first), findsOneWidget);
      expect(card(coins.last), findsNothing);

      // A move holds the last one. The view is not built again for that.
      isar.writeTxnSync(
        () => isar.utxos.putSync(coins.last.copyWith(used: true)),
      );
      await tester.scrollUntilVisible(
        card(coins[coins.length - 2]),
        400,
        scrollable: find.byType(Scrollable).last,
      );
      await tester.drag(find.byType(ListView), const Offset(0, -400));
      await tester.pump();
      expect(find.text(coins.last.address!), findsWidgets);
      expect(card(coins.last), findsNothing);

      // The database closes once nothing reads the coins.
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(isar.close);
    },
  );
}
