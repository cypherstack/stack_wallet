import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/app_config.dart';
import 'package:stackwallet/db/hive/db.dart';
import 'package:stackwallet/models/trade_wallet_lookup.dart';
import 'package:stackwallet/pages/settings_views/global_settings_view/stack_backup_views/helpers/restore_create_backup.dart';
import 'package:stackwallet/utilities/prefs.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';

void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('stack_swb_ids_');
    DB.instance.hive.init(root.path);
    await DB.instance.hive.openBox<String>(DB.boxNameWalletsToDeleteOnStart);
  });
  tearDown(() async {
    await DB.instance.hive.close();
    await root.delete(recursive: true);
  });

  test('a backup restores a deleted wallet under a new id while the old one '
      'waits for the startup cleanup', () async {
    await DB.instance.add<String>(
      boxName: DB.boxNameWalletsToDeleteOnStart,
      value: 'deleted',
    );
    final ids = SWB.restoredWalletIds(
      {'deleted': 'bitcoin', 'open': 'bitcoin', 'new': 'bitcoin'},
      currentWalletIds: ['open'],
    );
    expect(ids.keys, ['deleted', 'open', 'new']);
    expect(ids['deleted'], isNot('deleted'));
    expect(ids['open'], isNot('open'));
    expect(ids['deleted'], isNot(ids['open']));
    expect(ids['new'], 'new');
  });

  test('a trade restored twice keeps each wallet that paid it', () async {
    final hive = DB.instance.hive;
    final adapter = TradeWalletLookupAdapter();
    if (!hive.isAdapterRegistered(adapter.typeId)) {
      hive.registerAdapter(adapter);
    }
    await hive.openBox<TradeWalletLookup>(DB.boxNameTradeLookup);
    final backup = [
      TradeWalletLookup(
        uuid: 'uuid',
        txid: 'txid',
        tradeId: 'trade',
        walletIds: ['old'],
      ).toMap(),
    ];
    for (final id in ['first', 'second', 'second']) {
      await SWB.restoreTradesLookUpDataForTesting(backup, {'old': id});
    }
    await hive.box<TradeWalletLookup>(DB.boxNameTradeLookup).close();
    await hive.openBox<TradeWalletLookup>(DB.boxNameTradeLookup);
    final saved = DB.instance.values<TradeWalletLookup>(
      boxName: DB.boxNameTradeLookup,
    );
    expect(saved.single.walletIds, ['first', 'second']);
  });

  test(
    'restoring a Zcash backup twice cannot reuse a prior wallet journal',
    () {
      final main = Zcash(CryptoCurrencyNetwork.main);
      final testnet = Zcash(CryptoCurrencyNetwork.test);
      AppConfig.coinsOverride = [main, testnet];
      addTearDown(() => AppConfig.coinsOverride = null);

      Map<String, String> restore() => SWB.restoredWalletIds({
        'first': main.identifier,
        'second': testnet.identifier,
        'other': 'bitcoin',
      }, currentWalletIds: const []);
      final one = restore();
      final two = restore();
      expect(one.values.toSet(), hasLength(3));
      for (final id in ['first', 'second']) {
        expect(one[id], isNot(id));
        expect(two[id], isNot(id));
        expect(two[id], isNot(one[id]));
      }
      expect(one['other'], 'other');
      expect(two['other'], 'other');
    },
  );

  test(
    'startup selections follow restored IDs only on forward restore',
    () async {
      await DB.instance.hive.openBox<dynamic>(DB.boxNamePrefs);
      addTearDown(() => DB.instance.mutex.protect(() async {}));
      final backup = {
        'currency': 'USD',
        'language': Prefs.instance.language,
        'showFavoriteWallets': true,
        'wifiOnly': false,
        'syncType': 'selectedWalletsAtStartup',
        'walletIdsSyncOnStartup': ['kept', 'old', 'unrelated'],
        'showTestNetCoins': false,
        'isAutoBackupEnabled': false,
      };
      await SWB.restorePrefsForTesting(
        backup,
        walletIds: const {'old': 'fresh', 'kept': 'kept'},
      );
      expect(Prefs.instance.walletIdsSyncOnStartup, [
        'kept',
        'fresh',
        'unrelated',
      ]);
      // Cancellation restores the original selections without remapping.
      await SWB.restorePrefsForTesting(backup);
      expect(Prefs.instance.walletIdsSyncOnStartup, [
        'kept',
        'old',
        'unrelated',
      ]);
    },
  );
}
