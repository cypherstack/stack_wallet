import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/utilities/show_node_tor_settings_mismatch.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';

import '../pages/send_view/support/fake_wallets.dart';
import '../support/wallet_opening_fakes.dart';

void main() {
  for (final coin in [
    Xelis(CryptoCurrencyNetwork.main),
    Mimblewimblecoin(CryptoCurrencyNetwork.main),
  ]) {
    testWidgets("${coin.prettyName} ignores the Tor settings of its node, so "
        "it gets no node warning", (tester) async {
      late BuildContext context;
      await pumpWalletOpener(
        tester,
        wallet: FakeBitcoinWallet(),
        desktop: false,
        view: Builder(
          builder: (builderContext) {
            context = builderContext;
            return const SizedBox();
          },
        ),
      );

      final canContinue = checkShowNodeTorSettingsMismatch(
        context: context,
        currency: coin,
        prefs: OpeningPrefs(),
        nodeService: FakeNodeService(isClearnetEnabled: false),
        allowCancel: true,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.textContaining("Node connection issue"), findsNothing);
      expect(await canContinue, isTrue);
    });
  }
}
