import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/pages/settings_views/wallet_settings_view/wallet_settings_view.dart';
import 'package:stackwallet/providers/global/active_wallet_provider.dart';
import 'package:stackwallet/providers/global/wallets_provider.dart';
import 'package:stackwallet/services/event_bus/events/global/node_connection_status_changed_event.dart';
import 'package:stackwallet/services/event_bus/events/global/wallet_sync_status_changed_event.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';

import '../../../support/wallet_logout_fakes.dart';

void main() {
  for (final loaded in [true, false]) {
    testWidgets("the Log out button logs out of a wallet "
        "${loaded ? "" : "no longer "}loaded", (tester) async {
      final wallet = FakeWallet();
      final app = await pumpWithOpenWallet(
        tester,
        wallet,
        WalletSettingsView(
          walletId: wallet.walletId,
          coin: Bitcoin(CryptoCurrencyNetwork.main),
          initialSyncStatus: WalletSyncStatus.synced,
          initialNodeStatus: NodeConnectionStatus.connected,
        ),
      );

      if (!loaded) (app.read(pWallets) as FakeWallets).wallets = [];

      await tester.tap(find.text("Log out"));
      await tester.pumpAndSettle();

      expect(find.byType(WalletSettingsView), findsNothing);
      expect(app.read(currentWalletIdProvider), isNull);
      expect(wallet.exits, loaded ? 1 : 0);
    });
  }
}
