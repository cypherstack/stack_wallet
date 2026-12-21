import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/providers/global/wallets_provider.dart';
import 'package:stackwallet/services/wallets.dart';
import 'package:stackwallet/utilities/show_wallets_load_failure.dart';

import '../pages/send_view/support/fake_wallets.dart';
import '../support/wallet_opening_fakes.dart';

class _Wallets extends Fake implements Wallets {
  _Wallets(this.loadError);

  @override
  final Object? loadError;
}

/// Shows the failure of [wallets], if any, from a widget of the app.
Future<void> _showFailure(
  WidgetTester tester,
  Wallets wallets, {
  required bool desktop,
}) async {
  late BuildContext context;
  late WidgetRef ref;
  await pumpWalletOpener(
    tester,
    wallet: FakeBitcoinWallet(),
    desktop: desktop,
    view: Consumer(
      builder: (builderContext, builderRef, _) {
        context = builderContext;
        ref = builderRef;
        return const SizedBox();
      },
    ),
    overrides: [pWallets.overrideWithValue(wallets)],
  );
  unawaited(showWalletsLoadFailure(context, ref));
  await tester.pumpAndSettle();
}

void main() {
  for (final (desktop, layout) in [(false, "mobile"), (true, "desktop")]) {
    testWidgets("a failed loading of the wallets shows its error ($layout)", (
      tester,
    ) async {
      await _showFailure(
        tester,
        _Wallets(Exception("database unreadable")),
        desktop: desktop,
      );

      expect(find.text("Wallets could not be loaded"), findsOneWidget);
      expect(find.textContaining("database unreadable"), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.tap(find.text("OK"));
      await tester.pumpAndSettle();
      expect(find.text("Wallets could not be loaded"), findsNothing);
    });
  }

  testWidgets("a loading that went through shows nothing", (tester) async {
    await _showFailure(tester, _Wallets(null), desktop: false);

    expect(find.text("Wallets could not be loaded"), findsNothing);
  });
}
