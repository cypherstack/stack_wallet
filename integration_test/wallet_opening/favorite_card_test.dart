import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/pages/wallets_view/sub_widgets/favorite_card.dart';
import 'package:stackwallet/providers/db/main_db_provider.dart';
import 'package:stackwallet/providers/global/active_wallet_provider.dart';

import '../buy_flow/harness.dart';
import '../wallet_creation/drivers/desktop_driver.dart';

void main() {
  buyFlowTest('a favorite card opens its wallet', (t) async {
    await t.launch();
    final wallet = await t.addWallet('Wallet');
    await wallet.info.updateIsFavourite(
      true,
      isar: t.container.read(mainDBProvider).isar,
    );

    t.ui.stage = 'open the wallet from its favorite card';
    await t.ui.tap(find.byType(FavoriteCard));
    await t.ui.waitFor(DesktopDriver(t.ui).walletScreen);
    expect(t.container.read(currentWalletIdProvider), wallet.walletId);
  });
}
