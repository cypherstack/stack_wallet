import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:platform/platform.dart';
import 'package:stackwallet/models/keys/view_only_wallet_data.dart';
import 'package:stackwallet/models/keys/wallet_recovery_material.dart';
import 'package:stackwallet/models/transaction_filter.dart';
import 'package:stackwallet/pages/settings_views/wallet_settings_view/wallet_settings_wallet_settings/delete_view_only_wallet_keys_view.dart';
import 'package:stackwallet/pages/settings_views/wallet_settings_view/wallet_settings_wallet_settings/delete_wallet_recovery_phrase_view.dart';
import 'package:stackwallet/pages_desktop_specific/my_stack_view/wallet_view/sub_widgets/delete_wallet_keys_popup.dart';
import 'package:stackwallet/providers/global/active_wallet_provider.dart';
import 'package:stackwallet/providers/global/wallets_provider.dart';
import 'package:stackwallet/providers/ui/transaction_filter_provider.dart';
import 'package:stackwallet/utilities/util.dart';
import 'package:stackwallet/wallets/isar/providers/all_wallets_info_provider.dart';

import '../../../support/wallet_logout_fakes.dart';

void main() {
  tearDown(() => Util.layoutPlatform = const LocalPlatform());

  for (final (name, mobile, Widget Function(String) view, buttons) in [
    (
      "recovery phrase",
      true,
      (String id) => DeleteWalletRecoveryPhraseView(
        recoveryMaterial: MnemonicWalletRecoveryMaterial(
          walletId: id,
          words: List.filled(12, "abandon"),
        ),
      ),
      ["Continue", "Ok"],
    ),
    (
      "view only keys",
      true,
      (String id) => DeleteViewOnlyWalletKeysView(
        walletId: id,
        data: AddressViewOnlyWalletData(walletId: id, address: "address"),
      ),
      ["Continue", "Ok"],
    ),
    (
      "desktop confirmation",
      false,
      (String id) => ConfirmDelete(walletId: id),
      ["Continue"],
    ),
  ]) {
    testWidgets("cancelling from the $name view keeps the wallet open", (
      tester,
    ) async {
      if (mobile) {
        Util.layoutPlatform = FakePlatform(operatingSystem: Platform.android);
      }
      final wallet = FakeWallet();
      final app = await pumpWithOpenWallet(
        tester,
        wallet,
        view(wallet.walletId),
      );
      if (mobile) {
        await tester.tap(find.text("Continue"));
        await tester.pumpAndSettle();
      }
      await tester.tap(find.text("Cancel"));
      await tester.pumpAndSettle();

      expect(app.read(pWallets).wallets.single, same(wallet));
      expect(app.read(currentWalletIdProvider), wallet.walletId);
      expect(app.read(pUnavailableWalletIds), isEmpty);
    });

    for (final fails in [false, true]) {
      final outcome = fails ? "fails" : "succeeds";
      testWidgets("the $name view returns home when deletion $outcome", (
        tester,
      ) async {
        if (mobile) {
          Util.layoutPlatform = FakePlatform(operatingSystem: Platform.android);
        }
        final wallet = FakeWallet();
        final app = await pumpWithOpenWallet(
          tester,
          wallet,
          view(wallet.walletId),
        );
        final wallets = app.read(pWallets) as FakeWallets;
        if (fails) {
          wallets.deletionError = StateError("private storage details");
        }
        app.read(transactionFilterProvider.notifier).state = TransactionFilter(
          sent: true,
          received: false,
          trade: false,
          from: null,
          to: null,
          amount: null,
          keyword: "",
        );

        for (final button in buttons) {
          await tester.tap(find.text(button).hitTestable());
          await tester.pumpAndSettle();
        }

        expect(wallets.wallets, isEmpty);
        expect(app.read(currentWalletIdProvider), isNull);
        expect(app.read(transactionFilterProvider), isNull);
        expect(wallet.exits, 0);
        expect(app.read(pUnavailableWalletIds), {if (fails) wallet.walletId});
        if (fails) {
          expect(find.text("Wallet deletion failed"), findsOneWidget);
          expect(find.textContaining("private storage details"), findsNothing);
          await tester.tap(find.text("OK"));
          await tester.pumpAndSettle();
        }
        expect(find.text("home"), findsOneWidget);
        expect(find.text("Wallet deletion failed"), findsNothing);
      });
    }
  }
}
