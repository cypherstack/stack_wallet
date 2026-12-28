import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/db/hive/db.dart';
import 'package:stackwallet/pages_desktop_specific/my_stack_view/wallet_view/sub_widgets/delete_wallet_keys_popup.dart';
import 'package:stackwallet/pages_desktop_specific/my_stack_view/wallet_view/sub_widgets/desktop_delete_wallet_dialog.dart';
import 'package:stackwallet/pages_desktop_specific/my_stack_view/wallet_view/sub_widgets/wallet_options_button.dart';
import 'package:stackwallet/providers/global/active_wallet_provider.dart';
import 'package:stackwallet/providers/global/prefs_provider.dart';
import 'package:stackwallet/providers/global/wallets_provider.dart';
import 'package:stackwallet/utilities/enums/sync_type_enum.dart';
import 'package:stackwallet/wallets/isar/providers/all_wallets_info_provider.dart';

import '../buy_flow/harness.dart';
import '../wallet_creation/drivers/desktop_driver.dart';
import '../wallet_creation/drivers/platform_driver.dart';

/// Opens a wallet that closes when left, and returns the app's providers.
Future<ProviderContainer> openWallet(
  BuyFlowTest t,
  PlatformDriver driver,
) async {
  final app = ProviderScope.containerOf(t.tester.element(driver.home));
  app.read(prefsChangeNotifierProvider).syncType =
      SyncingType.currentWalletOnly;
  await driver.openWallet(await t.addWallet('Wallet'));
  await t.ui.until(() => t.electrumX.connections > 0, 'a connection');
  return app;
}

Future<void> expectLoggedOut(BuyFlowTest t, ProviderContainer app) async {
  await t.ui.until(
    () => t.electrumX.connections == 0,
    'the wallet to disconnect',
  );
  expect(app.read(currentWalletIdProvider), isNull);
}

Future<void> openDesktopDeleteConfirmation(BuyFlowTest t) async {
  await t.ui.tap(find.byType(WalletOptionsButton));
  await t.ui.tapText('Delete wallet');
  await t.ui.enter(
    find.byKey(const Key('desktopDeleteWalletPasswordFieldKey')),
    testPassword,
  );
  await t.ui.tapText(
    'Continue',
    within: find.byType(DesktopDeleteWalletDialog),
  );
  await t.ui.tapText('View Backup Key');
  await t.ui.tapText('Continue', within: find.byType(DeleteWalletKeysPopup));
  await t.ui.waitFor(find.byType(ConfirmDelete));
}

/// Fail the cleanup write after the service has unloaded the wallet.
/// Only the test app's temporary Hive database is affected.
Future<void> expectFailedDeletion(
  BuyFlowTest t,
  ProviderContainer app,
  PlatformDriver driver,
  Finder confirm,
) async {
  final wallets = app.read(pWallets);
  final wallet = wallets.wallets.single;

  // The wallet screen redraws when a refresh ends, which needs the wallet.
  var refreshed = false;
  unawaited(wallet.refresh().whenComplete(() => refreshed = true));
  await t.ui.until(() => refreshed, 'the refresh to end');
  await t.ui.pump();

  const box = DB.boxNameWalletsToDeleteOnStart;
  await DB.instance.hive.box<String>(box).close();
  try {
    await t.ui.tap(confirm);
    await t.ui.waitFor(find.text('Wallet deletion failed'));
  } finally {
    await DB.instance.hive.openBox<String>(box);
  }

  expect(wallets.wallets, isEmpty);
  await expectLoggedOut(t, app);
  await t.ui.tapText('OK');
  await t.ui.until(
    () => driver.walletScreen.evaluate().isEmpty,
    'the wallet screen to close',
  );
  await t.ui.waitFor(driver.home);
  expect(app.read(pAllWalletsInfo), isEmpty);
}
