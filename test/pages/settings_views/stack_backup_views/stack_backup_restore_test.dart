import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/app_config.dart';
import 'package:stackwallet/db/drift/shared_db/shared_database.dart';
import 'package:stackwallet/db/hive/db.dart';
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/exchange/response_objects/trade.dart';
import 'package:stackwallet/models/node_model.dart';
import 'package:stackwallet/models/notification_model.dart';
import 'package:stackwallet/models/trade_wallet_lookup.dart';
import 'package:stackwallet/pages/settings_views/global_settings_view/stack_backup_views/helpers/restore_create_backup.dart';
import 'package:stackwallet/services/node_service.dart';
import 'package:stackwallet/services/shopinbit/shopinbit_service.dart';
import 'package:stackwallet/services/wallets.dart';
import 'package:stackwallet/utilities/prefs.dart';
import 'package:stackwallet/utilities/stack_file_system.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_wallet_persistence.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';

import '../../../support/isar_test_utils.dart';
import '../../../wallets/support/xelis_test_fakes.dart';
import '../../../wallets/support/zcash_test_coins.dart';

class _NoShop extends Fake implements ShopInBitService {}

/// What the app holds after the restore of a backup.
void main() {
  listZcashCoins();
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final service = Wallets.sharedInstance;
  late Directory root;
  late MemorySecrets secrets;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('stack_swb_restore_');
    StackFileSystem.setDesktopOverrideDir(root.path);
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => root.path,
    );
    await initializeTestIsar();
    await MainDB.instance.initMainDB();
    final hive = DB.instance.hive..init(root.path);
    hive
      ..registerAdapter(NodeModelAdapter())
      ..registerAdapter(TradeAdapter())
      ..registerAdapter(TradeWalletLookupAdapter())
      ..registerAdapter(NotificationModelAdapter());
    await hive.openBox<dynamic>(DB.boxNamePrefs);
    await hive.openBox<NodeModel>(DB.boxNameNodeModels);
    await hive.openBox<Trade>(DB.boxNameTradesV2);
    await hive.openBox<String>(DB.boxNameTradeNotes);
    await hive.openBox<TradeWalletLookup>(DB.boxNameTradeLookup);
    await hive.openBox<NotificationModel>(DB.boxNameNotifications);
    await hive.openBox<String>(DB.boxNameWalletsToDeleteOnStart);
    await Prefs.instance.init();
    secrets = MemorySecrets();
    service
      ..mainDB = MainDB.instance
      ..nodeService = NodeService(secureStorageInterface: secrets);
    await service.nodeService.updateDefaults();
  });
  tearDownAll(() async {
    await SharedDrift.get().close();
    await MainDB.instance.isar.close();
    await DB.instance.hive.close();
    await root.delete(recursive: true);
  });

  Future<Map<String, dynamic>> state() async {
    final json = jsonDecode(
      jsonEncode(await SWB.createStackWalletJSON(secureStorage: secrets)),
    ) as Map<String, dynamic>;
    // Written in a form that a restore does not read.
    (json['prefs'] as Map).remove('backupFrequencyType');
    return json;
  }

  test('an undone restore removes its Zcash wallets with their files and keys, '
      'at the next start if they are busy', () async {
    final isar = MainDB.instance.isar;
    final coin = Zcash(CryptoCurrencyNetwork.main);
    final otherCoin = Zcash(CryptoCurrencyNetwork.test);
    final before = PreRestoreState({'kept'}, await state());
    List<String> keys(String id) => [
      Wallet.mnemonicKey(walletId: id),
      Wallet.mnemonicPassphraseKey(walletId: id),
      ...zcashWalletPersistenceKeys(id),
    ];
    final directory = Directory(
      '${(await StackFileSystem.applicationRootDirectory()).path}/zcash',
    );
    await directory.create(recursive: true);
    for (final id in ['added', 'busy', 'kept']) {
      final info = WalletInfo.createNew(
        coin: id == 'kept' ? otherCoin : coin,
        name: id,
        walletIdOverride: id,
      );
      await MainDB.instance.putWalletInfo(info);
      await info.setMnemonicVerified(isar: isar);
      for (final key in keys(id)) {
        secrets.values[key] = 'fixture';
      }
    }
    final file = File('${directory.path}/added.db')..writeAsStringSync('x');
    // What is no file there cannot be deleted as one.
    final busy = await Directory('${directory.path}/busy.db').create();

    await SWB.revertForTesting(before, secrets, _NoShop());
    expect(file.existsSync(), isFalse);
    expect(await isar.walletInfo.getByWalletId('added'), isNull);
    expect(keys('added').where(secrets.values.containsKey), isEmpty);
    expect(Wallets.pendingDeletionIds, contains('busy'));
    expect(secrets.values, isNot(contains(keys('busy').first)));

    await busy.delete();
    Wallets.hasLoaded = false;
    addTearDown(() => Wallets.hasLoaded = false);
    // The wallet that is kept is not loaded, which would connect it.
    AppConfig.coinsOverride = [coin];
    await service.load(SessionPrefs(), MainDB.instance, false);
    setZcashCoins(null);
    expect(await isar.walletInfo.getByWalletId('busy'), isNull);
    expect(keys('busy').where(secrets.values.containsKey), isEmpty);
    expect(await isar.walletInfo.getByWalletId('kept'), isNotNull);
    expect(keys('kept').every(secrets.values.containsKey), isTrue);
  });
}
