import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/pages/settings_views/wallet_settings_view/frost_ms/frost_ms_options_view.dart';
import 'package:stackwallet/pages_desktop_specific/my_stack_view/exit_to_my_stack_button.dart';
import 'package:stackwallet/pages_desktop_specific/my_stack_view/my_stack_view.dart';
import 'package:stackwallet/providers/global/active_wallet_provider.dart';

import '../buy_flow/harness.dart';
import '../wallet_creation/drivers/desktop_driver.dart';
import 'steps.dart';

void main() {
  buyFlowTest('a wallet left from its FROST options closes', (t) async {
    await t.launch();
    final driver = DesktopDriver(t.ui);
    final app = await openWallet(t, driver);

    t.ui.stage = 'exit from the FROST options';
    // Opened by its route: the wallet options list it for a FROST wallet.
    unawaited(
      Navigator.of(t.tester.element(driver.walletScreen)).pushNamed(
        FrostMSWalletOptionsView.routeName,
        arguments: app.read(currentWalletIdProvider),
      ),
    );
    await t.ui.tap(find.byType(ExitToMyStackButton));
    await expectLoggedOut(t, app);
    await t.ui.until(
      () => driver.walletScreen.evaluate().isEmpty,
      'the wallet to leave the screen',
    );
    expect(find.byType(MyStackView), findsOneWidget);
  });
}
