import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/providers/global/active_wallet_provider.dart';
import 'package:stackwallet/providers/global/prefs_provider.dart';
import 'package:stackwallet/providers/global/wallets_provider.dart';
import 'package:stackwallet/utilities/enums/sync_type_enum.dart';
import 'package:stackwallet/utilities/flutter_secure_storage_interface.dart';

import '../buy_flow/harness.dart';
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

/// Deletes the open wallet with a storage that fails, which stops the
/// deletion after it unloaded the wallet.
Future<void> failDeletion(BuyFlowTest t, ProviderContainer app) async {
  final wallets = app.read(pWallets);
  final wallet = wallets.wallets.single;

  // The wallet screen redraws when a refresh ends, which needs the wallet.
  var refreshed = false;
  unawaited(wallet.refresh().whenComplete(() => refreshed = true));
  await t.ui.until(() => refreshed, 'the refresh to end');
  await t.ui.pump();

  await expectLater(
    wallets.deleteWallet(wallet.info, _BrokenStorage()),
    throwsNoSuchMethodError,
  );
}

class _BrokenStorage implements SecureStorageInterface {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
