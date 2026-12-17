import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/providers/global/wallets_provider.dart';
import 'package:stackwallet/services/wallets.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';

import '../pages/send_view/support/send_view_harness.dart';
import '../support/wallet_opening_fakes.dart';

class _Wallets extends Fake implements Wallets {
  @override
  final wallets = <Wallet>[];
}

void main() {
  testWidgets("the row of a coin opens its only wallet, created while the row "
      "was shown", (tester) async {
    final wallet = TorlessWallet();
    final wallets = _Wallets();
    final row = coinRow(wallet.cryptoCurrency, desktop: true);
    final routes = RecordedRoutes();
    await pumpWalletOpener(
      tester,
      wallet: wallet,
      desktop: true,
      view: row,
      overrides: [pWallets.overrideWithValue(wallets)],
      onGenerateRoute: routes.generate,
    );

    wallets.wallets.add(wallet);
    await tester.tap(find.byWidget(row));
    await tester.pumpAndSettle();

    expect(wallet.inits, 1);
    expect(routes.arguments, [wallet.walletId]);
  });
}
