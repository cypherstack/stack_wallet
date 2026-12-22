import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/providers/global/active_wallet_provider.dart';
import 'package:stackwallet/widgets/wallet_card.dart';

import '../buy_flow/harness.dart';
import '../wallet_creation/drivers/desktop_driver.dart';

void main() {
  buyFlowTest('a card of the wallets dialog opens its wallet', (t) async {
    await t.launch();
    await t.addWallet('First wallet');
    final second = await t.addWallet('Second wallet');

    t.ui.stage = 'open the second wallet from the wallets dialog';
    await DesktopDriver(t.ui).openWallet(second);
    expect(t.container.read(currentWalletIdProvider), second.walletId);
    await t.ui.until(
      () => find.byType(SimpleWalletCard).evaluate().isEmpty,
      'the dialog to close',
    );
  });
}
