import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/pages_desktop_specific/desktop_home_view.dart';
import 'package:stackwallet/providers/global/active_wallet_provider.dart';
import 'package:stackwallet/providers/global/shopin_bit_service_provider.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/isar/providers/all_wallets_info_provider.dart';

import '../support/wallet_logout_fakes.dart';

void main() {
  testWidgets("leaving a wallet through the menu logs out of it", (
    tester,
  ) async {
    final wallet = FakeWallet();
    final app = await pumpWithOpenWallet(
      tester,
      wallet,
      const DesktopHomeView(),
      overrides: [
        pAllWalletsInfo.overrideWithValue(const <WalletInfo>[]),
        pAnyGlobalUnreadNotifications.overrideWithValue(false),
      ],
    );

    await tester.tap(find.byKey(const ValueKey('myStack')));
    await tester.pump();

    expect(app.read(currentWalletIdProvider), isNull);
    expect(wallet.exits, 1);
  });
}
