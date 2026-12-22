import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/pages/wallets_view/sub_widgets/favorite_card.dart';
import 'package:stackwallet/pages/wallets_view/wallets_overview.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';

import '../../support/wallet_opening_fakes.dart';
import '../send_view/support/fake_wallets.dart';
import '../send_view/support/send_view_harness.dart';

void main() {
  setUpAll(() async {
    await setUpSendViews();
    await openTestMainDB([WalletInfoSchema]);
  });

  for (final desktop in [false, true]) {
    final layout = desktop ? "desktop" : "mobile";
    final routes = RecordedRoutes();

    Future<void> pump(WidgetTester tester, Wallet wallet, Widget view) {
      routes.arguments.clear();
      return pumpWithFailedWallet(
        tester,
        wallet: wallet,
        desktop: desktop,
        view: view,
        onGenerateRoute: routes.generate,
      );
    }

    /// A tap on [card] leaves the screen as it is.
    Future<void> expectFailedWallet(WidgetTester tester, Finder card) async {
      expect(find.text("Failed to load"), findsOneWidget);

      await tester.tap(card);
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(routes.arguments, isEmpty);
    }

    for (final Wallet wallet in [FakeBitcoinWallet(), FakeEthereumWallet()]) {
      final coin = wallet.cryptoCurrency;

      testWidgets("the ${coin.prettyName} wallets list a wallet that failed to "
          "load ($layout)", (tester) async {
        await pump(tester, wallet, WalletsOverview(coin: coin));

        await expectFailedWallet(tester, find.text(wallet.info.name));
      });
    }

    testWidgets("the favorite card of a wallet that failed to load opens "
        "nothing ($layout)", (tester) async {
      final wallet = FakeBitcoinWallet();
      await pump(
        tester,
        wallet,
        FavoriteCard(walletId: wallet.walletId, width: 300, height: 180),
      );

      await expectFailedWallet(tester, find.byType(FavoriteCard));
    });
  }

  testWidgets("the row of a coin whose only wallet failed to load opens its "
      "wallets (mobile)", (tester) async {
    final wallet = FakeBitcoinWallet();
    final coin = wallet.cryptoCurrency;
    final row = coinRow(coin, desktop: false);
    final routes = RecordedRoutes();
    await pumpWithFailedWallet(
      tester,
      wallet: wallet,
      desktop: false,
      view: row,
      onGenerateRoute: routes.generate,
    );

    await tester.tap(find.byWidget(row));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(routes.arguments, [coin]);
  });

  testWidgets("the row of a coin whose only wallet failed to load lists its "
      "wallets (desktop)", (tester) async {
    final wallet = FakeBitcoinWallet();
    final row = coinRow(wallet.cryptoCurrency, desktop: true);
    await pumpWithFailedWallet(
      tester,
      wallet: wallet,
      desktop: true,
      view: row,
    );

    await tester.tap(find.byWidget(row));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.text("Failed to load"), findsOneWidget);
  });
}
