import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/models/isar/models/contract.dart';
import 'package:stackwallet/models/isar/models/ethereum/eth_contract.dart';
import 'package:stackwallet/models/isar/models/solana/sol_contract.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';
import 'package:stackwallet/widgets/desktop/desktop_dialog.dart';
import 'package:stackwallet/widgets/wallet_card.dart';

import '../pages/send_view/support/fake_wallets.dart';
import '../pages/send_view/support/send_view_harness.dart';
import '../support/wallet_opening_fakes.dart';

/// Shows the card of [token] in the wallet list. Returns what opens the token
/// and the screen that stays under the card.
Future<(Finder, Finder)> pumpMobileTokenCard(
  WidgetTester tester, {
  required Wallet wallet,
  required Contract token,
  RouteFactory? onGenerateRoute,
}) async {
  await pumpWalletOpener(
    tester,
    wallet: wallet,
    desktop: false,
    onGenerateRoute: onGenerateRoute,
    view: SimpleWalletCard(
      walletId: wallet.walletId,
      contractAddress: token.address,
    ),
  );
  final opener = find.byKey(
    Key("walletsSheetItemButtonKey_${wallet.walletId}"),
  );
  return (opener, opener);
}

/// Shows the card of [token] in a dialog over a page of a nested navigator.
/// Returns what opens the token and the screen that stays under the card.
Future<(Finder, Finder)> pumpDesktopTokenCard(
  WidgetTester tester, {
  required Wallet wallet,
  required Contract token,
  RouteFactory? onGenerateRoute,
}) async {
  await pumpWalletOpener(
    tester,
    wallet: wallet,
    desktop: true,
    view: Navigator(
      onGenerateRoute: onGenerateRoute,
      onGenerateInitialRoutes: (_, _) => [
        MaterialPageRoute<void>(
          builder: (context) => TextButton(
            onPressed: () => showDialog<void>(
              context: context,
              builder: (_) => DesktopDialog(
                child: SimpleWalletCard(
                  walletId: wallet.walletId,
                  contractAddress: token.address,
                  popPrevious: true,
                  desktopNavigatorState: Navigator.of(context),
                ),
              ),
            ),
            child: const Text("wallets"),
          ),
        ),
      ],
    ),
  );
  await tester.tap(find.text("wallets"));
  await tester.pumpAndSettle();
  return (find.text("Open wallet", findRichText: true), find.text("wallets"));
}

Object mobileTokenArguments(Wallet wallet) =>
    (walletId: wallet.walletId, popPrevious: true);

Object desktopTokenArguments(Wallet wallet) => wallet.walletId;

/// Pumps frames until [finder] finds a widget.
Future<void> pumpUntilFound(WidgetTester tester, Finder finder) async {
  for (var i = 0; i < 10 && finder.evaluate().isEmpty; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  setUpAll(() async {
    await setUpSendViews();
    // The balance of a token row is read from the main database.
    await openTestMainDB([SolContractSchema, EthContractSchema]);
  });

  testWidgets("a wallet is opened from its card (mobile)", (tester) async {
    final wallet = SolanaWalletOfLoadingTokens();
    final routes = RecordedRoutes();
    await pumpWalletOpener(
      tester,
      wallet: wallet,
      desktop: false,
      onGenerateRoute: routes.generate,
      view: SimpleWalletCard(walletId: wallet.walletId),
    );

    await tester.tap(
      find.byKey(Key("walletsSheetItemButtonKey_${wallet.walletId}")),
    );
    await tester.pumpAndSettle();

    expect(routes.arguments, [wallet.walletId]);
  });

  for (final (layout, pumpTokenCard, tokenArguments) in [
    ("mobile", pumpMobileTokenCard, mobileTokenArguments),
    ("desktop", pumpDesktopTokenCard, desktopTokenArguments),
  ]) {
    testWidgets("a Solana token that loads is opened from its card "
        "($layout)", (tester) async {
      final wallet = SolanaWalletOfLoadingTokens();
      final routes = RecordedRoutes();
      final (opener, _) = await pumpTokenCard(
        tester,
        wallet: wallet,
        token: testSolContract,
        onGenerateRoute: routes.generate,
      );

      await tester.tap(opener);
      await tester.pumpAndSettle();

      expect(routes.arguments, [tokenArguments(wallet)]);
    });

    testWidgets("a token that fails to load leaves the screen under its card "
        "open ($layout)", (tester) async {
      final (opener, screen) = await pumpTokenCard(
        tester,
        wallet: SolanaWalletOfFailingTokens(),
        token: testSolContract,
      );
      await failTokenLoad(tester, opener, screen: screen);
    });

    testWidgets("a token loads under an opaque overlay from its card "
        "($layout)", (tester) async {
      final (opener, _) = await pumpTokenCard(
        tester,
        wallet: SolanaWalletOfFailingTokens(),
        token: testSolContract,
      );
      final loading = find.text("Loading ${testSolContract.name}");

      await tester.tap(opener);
      await pumpUntilFound(tester, loading);

      expect(overlayAlpha(tester, loading), 1.0);
      await pumpTokenLoad(tester);
      await tester.tap(find.text("OK"));
      await tester.pumpAndSettle();
    });

    testWidgets("an Ethereum token that fails to load is opened from its card "
        "after the failure dialog ($layout)", (tester) async {
      final wallet = EthereumWalletOfFailingTokens();
      final routes = RecordedRoutes();
      final (opener, screen) = await pumpTokenCard(
        tester,
        wallet: wallet,
        token: testEthContract,
        onGenerateRoute: routes.generate,
      );

      await failTokenLoad(tester, opener, screen: screen);
      expect(routes.arguments, [tokenArguments(wallet)]);
    });
  }
}
