import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/pages/settings_views/wallet_settings_view/frost_ms/frost_ms_options_view.dart';
import 'package:stackwallet/pages/settings_views/wallet_settings_view/frost_ms/frost_participants_view.dart';
import 'package:stackwallet/pages/settings_views/wallet_settings_view/frost_ms/initiate_resharing/complete_reshare_config_view.dart';
import 'package:stackwallet/pages/settings_views/wallet_settings_view/frost_ms/initiate_resharing/initiate_resharing_view.dart';
import 'package:stackwallet/pages_desktop_specific/my_stack_view/exit_to_my_stack_button.dart';
import 'package:stackwallet/pages_desktop_specific/my_stack_view/my_stack_view.dart';
import 'package:stackwallet/providers/global/active_wallet_provider.dart';
import 'package:stackwallet/wallets/isar/models/frost_wallet_info.dart';

import '../../../support/isar_test_utils.dart';
import '../../../support/wallet_logout_fakes.dart';

void main() {
  setUpAll(() async {
    await initializeTestIsar();
    final dir = await Directory.systemTemp.createTemp("frost_exit_");
    addTearDown(() => dir.delete(recursive: true));
    final isar = await Isar.open(
      [FrostWalletInfoSchema],
      directory: dir.path,
      inspector: false,
    );
    addTearDown(isar.close);
    isar.writeTxnSync(
      () => isar.frostWalletInfo.putSync(
        FrostWalletInfo(
          walletId: FakeWallet().walletId,
          knownSalts: [],
          participants: ["me", "other"],
          myName: "me",
          threshold: 2,
        ),
      ),
    );
    await MainDB.instance.initMainDB(mock: isar);
  });

  for (final (name, Widget Function(String) page) in [
    ("options", (String id) => FrostMSWalletOptionsView(walletId: id)),
    ("participants", (String id) => FrostParticipantsView(walletId: id)),
    ("resharing", (String id) => InitiateResharingView(walletId: id)),
    (
      "reshare config",
      (String id) =>
          CompleteReshareConfigView(walletId: id, resharers: const {}),
    ),
  ]) {
    testWidgets("exiting the FROST $name page logs out of the wallet", (
      tester,
    ) async {
      final wallet = FakeWallet();
      final app = await pumpWithOpenWallet(
        tester,
        wallet,
        page(wallet.walletId),
        home: MyStackView.routeName,
      );

      await tester.tap(find.byType(ExitToMyStackButton));
      await tester.pumpAndSettle();

      expect(find.text("home"), findsOneWidget);
      expect(app.read(currentWalletIdProvider), isNull);
      expect(wallet.exits, 1);
    });
  }
}
