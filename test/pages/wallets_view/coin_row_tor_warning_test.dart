import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/providers/global/prefs_provider.dart';

import '../../support/wallet_opening_fakes.dart';
import '../send_view/support/send_view_harness.dart';

/// Taps the coin row of [wallet] while Tor is on. Returns the routes it opens.
Future<RecordedRoutes> _tapCoinRow(
  WidgetTester tester,
  TorlessWallet wallet, {
  required bool desktop,
}) async {
  final row = coinRow(wallet.cryptoCurrency, desktop: desktop);
  final routes = RecordedRoutes();
  await pumpWalletOpener(
    tester,
    wallet: wallet,
    desktop: desktop,
    view: row,
    overrides: [prefsChangeNotifierProvider.overrideWithValue(TorPrefs())],
    onGenerateRoute: routes.generate,
  );

  await tester.tap(find.byWidget(row));
  await tester.pumpAndSettle();
  return routes;
}

void main() {
  for (final (desktop, layout) in [(false, "mobile"), (true, "desktop")]) {
    testWidgets("Continue on the Tor warning of a $layout coin row opens the "
        "wallet", (tester) async {
      final wallet = TorlessWallet();
      final routes = await _tapCoinRow(tester, wallet, desktop: desktop);

      await tester.tap(find.text("Continue"));
      await tester.pumpAndSettle();

      expect(wallet.inits, 1);
      expect(routes.arguments, [wallet.walletId]);
    });

    testWidgets("Cancel on the Tor warning of a $layout coin row keeps the "
        "wallet closed", (tester) async {
      final wallet = TorlessWallet();
      final routes = await _tapCoinRow(tester, wallet, desktop: desktop);

      await tester.tap(find.text("Cancel"));
      await tester.pumpAndSettle();

      expect(wallet.inits, 0);
      expect(routes.arguments, isEmpty);
    });
  }
}
