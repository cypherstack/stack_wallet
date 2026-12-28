import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/pages_desktop_specific/my_stack_view/wallet_view/sub_widgets/desktop_delete_wallet_dialog.dart';
import 'package:stackwallet/pages_desktop_specific/my_stack_view/wallet_view/sub_widgets/wallet_options_button.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/providers/wallet_info_provider.dart';

import '../support/wallet_logout_fakes.dart';

void main() {
  for (final (outcome, deleted) in [("fails", false), ("succeeds", true)]) {
    testWidgets("the wallet screen is left when deletion $outcome after the "
        "screen lost its options button", (tester) async {
      final wallet = FakeWallet();
      // The wallet screen cannot rebuild once its wallet is unloaded.
      final isBuilt = ValueNotifier(true);
      addTearDown(isBuilt.dispose);
      await pumpWithOpenWallet(
        tester,
        wallet,
        Material(
          child: ValueListenableBuilder(
            valueListenable: isBuilt,
            builder: (_, isBuilt, _) => isBuilt
                ? WalletOptionsButton(walletId: wallet.walletId)
                : const Text("wallet screen"),
          ),
        ),
        overrides: [
          pWalletCoin.overrideWithProvider(
            (_) => Provider((_) => Bitcoin(CryptoCurrencyNetwork.main)),
          ),
        ],
      );

      await tester.tap(find.byType(WalletOptionsButton));
      await tester.pumpAndSettle();
      await tester.tap(find.text("Delete wallet"));
      await tester.pumpAndSettle();
      expect(find.byType(DesktopDeleteWalletDialog), findsOneWidget);

      isBuilt.value = false;
      await tester.pump();
      expect(find.byType(WalletOptionsButton), findsNothing);

      // The deletion dialogs end with whether the wallet was deleted.
      tester.state<NavigatorState>(find.byType(Navigator).first).pop(deleted);
      await tester.pumpAndSettle();

      expect(find.text("wallet screen"), findsNothing);
      expect(find.text("home"), findsOneWidget);
    });
  }
}
