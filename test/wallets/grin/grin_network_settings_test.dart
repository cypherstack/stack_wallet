import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
import 'package:stackwallet/pages/settings_views/wallet_settings_view/wallet_network_settings_view/wallet_network_settings_view.dart';

import '../support/grin_fakes.dart';

/// What the wallet network settings show for a Grin wallet.
void main() {
  useGrinCoinConfig();
  late Directory dataRoot;
  late Directory isarRoot;
  late Isar isar;
  late GrinHarness h;

  setUpAll(() async => dataRoot = await setUpGrinTests());
  tearDownAll(() => dataRoot.delete(recursive: true));
  setUp(() async {
    isarRoot = await Directory.systemTemp.createTemp('stack_grin_isar_');
    isar = await openTestIsar(isarRoot);
    h = await GrinHarness.create(restoreHeight: 1000);
  });
  tearDown(() async {
    await h.dispose();
    await isar.close();
    await isarRoot.delete(recursive: true);
  });

  bool shows() => showsBlocksRemaining(
    h.wallet.cryptoCurrency,
    h.wallet,
    mwebEnabled: false,
  );

  test('an opened wallet shows no blocks to go', () async {
    await h.wallet.init();
    expect(shows(), isFalse, reason: 'an ordinary refresh has none to count');
  });

  test('a restore shows blocks to go while its scan is pending', () async {
    h.backend.scanBlocks = true;
    await h.wallet.init(isRestore: true);
    await h.wallet.recover(isRescan: false);
    expect(h.wallet.isScanPending, isTrue);
    expect(shows(), isTrue);
    final api = h.backend.api;
    await eventually(() => api.scanRunning);
    api.finishScan();
    await eventually(() => !h.wallet.isScanPending);
    expect(shows(), isFalse);
  });
}
