import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:platform/platform.dart';
import 'package:stackwallet/models/keys/view_only_wallet_data.dart';
import 'package:stackwallet/models/transaction_filter.dart';
import 'package:stackwallet/pages/settings_views/wallet_settings_view/wallet_settings_wallet_settings/delete_view_only_wallet_keys_view.dart';
import 'package:stackwallet/pages/settings_views/wallet_settings_view/wallet_settings_wallet_settings/delete_wallet_recovery_phrase_view.dart';
import 'package:stackwallet/pages_desktop_specific/my_stack_view/wallet_view/sub_widgets/delete_wallet_keys_popup.dart';
import 'package:stackwallet/providers/global/active_wallet_provider.dart';
import 'package:stackwallet/providers/ui/transaction_filter_provider.dart';
import 'package:stackwallet/utilities/util.dart';

import '../../../support/wallet_logout_fakes.dart';

void main() {
  tearDown(() => Util.layoutPlatform = const LocalPlatform());

  for (final (name, mobile, Widget Function(String) view, buttons) in [
    (
      "recovery phrase",
      true,
      (String id) => DeleteWalletRecoveryPhraseView(
        walletId: id,
        mnemonic: List.filled(12, "abandon"),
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
    testWidgets("deleting from the $name view forgets the wallet", (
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

      expect(app.read(currentWalletIdProvider), isNull);
      expect(app.read(transactionFilterProvider), isNull);
    });
  }
}
