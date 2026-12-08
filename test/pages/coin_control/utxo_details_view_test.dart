import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/isar/models/isar_models.dart';
import 'package:stackwallet/pages/coin_control/utxo_details_view.dart';
import 'package:stackwallet/wallets/isar/providers/wallet_info_provider.dart';
import 'package:stackwallet/widgets/custom_buttons/simple_edit_button.dart';

import '../send_view/support/fake_wallets.dart';
import '../send_view/support/send_view_harness.dart';

void main() {
  setUpAll(() async {
    await setUpSendViews();
    await MainDB.instance.initMainDB();
  });

  testWithoutAnimation(
    'a coin that a refresh took is shown as gone, and a change to it does not '
    'list it again',
    (tester) async {
      final isar = MainDB.instance.isar;
      final wallet = FakeBitcoinWallet();
      final coin = UTXO(
        walletId: wallet.walletId,
        txid: 'aa' * 32,
        vout: 0,
        value: 1000,
        name: 'old',
        isBlocked: true,
        blockedReason: 'old',
        isCoinbase: false,
        blockHash: null,
        blockHeight: 1,
        blockTime: null,
        address: 'address',
      );
      final id = isar.writeTxnSync(() => isar.utxos.putSync(coin));
      await pumpSendView(
        tester,
        wallet: wallet,
        desktop: false,
        view: UtxoDetailsView(utxoId: id, walletId: wallet.walletId),
        overrides: [pWalletChainHeight(wallet.walletId).overrideWithValue(9)],
      );
      Iterable<SimpleEditButton> buttons() =>
          tester.widgetList(find.byType(SimpleEditButton));
      Future<void> change(
        Iterable<SimpleEditButton> buttons,
        String value,
      ) async {
        await tester.runAsync(() async {
          for (final button in buttons) {
            button.onValueChanged?.call(value);
          }
          // It waits for the writes before it.
          await isar.writeTxn(() async {});
        });
        // The view reads the coin again for each of them.
        for (var i = 0; i < 5; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump();
        }
      }

      await change(buttons(), 'new');
      final changed = isar.utxos.getSync(id)!;
      expect((changed.name, changed.blockedReason), ('new', 'new'));
      final gone = find.text('This coin is no longer in the wallet.');
      expect(gone, findsNothing);

      final open = buttons().toList();
      for (final (row, take) in [
        // On its way out, in a transaction that may still not be mined.
        (
          'new',
          () => isar.utxos.putSync(
            changed.copyWith(isBlocked: false, used: true),
          ),
        ),
        (null, () => isar.utxos.deleteSync(id)),
      ]) {
        isar.writeTxnSync(take);
        // From an edit that was open as the coin was taken.
        await change(open, 'late');
        expect(isar.utxos.getSync(id)?.name, row);
        expect(gone, findsOneWidget);
        expect(buttons(), isEmpty);
      }

      // The database closes once nothing reads the coin.
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(isar.close);
    },
  );
}
