import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/db/hive/db.dart';
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/notification_model.dart';
import 'package:stackwallet/models/trade_wallet_lookup.dart';
import 'package:stackwallet/services/node_service.dart';
import 'package:stackwallet/services/wallets.dart';
import 'package:stackwallet/utilities/stack_file_system.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_wallet_persistence.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';

import '../support/isar_test_utils.dart';
import '../wallets/support/xelis_test_fakes.dart';
import '../wallets/support/zcash_test_coins.dart';

void main() {
  listZcashCoins();
  TestWidgetsFlutterBinding.ensureInitialized();
  final service = Wallets.sharedInstance;
  late Directory root;
  late MemorySecrets secrets;
  late WalletInfo info;
  late String path;
  late List<String> keys;
  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('stack_unfinished_zcash_');
    StackFileSystem.setDesktopOverrideDir(root.path);
    await initializeTestIsar();
    DB.instance.hive
      ..registerAdapter(TradeWalletLookupAdapter())
      ..registerAdapter(NotificationModelAdapter());
  });
  tearDownAll(() => root.delete(recursive: true));

  /// A wallet with its recovery phrase, its database and the keys of that.
  setUp(() async {
    await MainDB.instance.initMainDB();
    final hive = DB.instance.hive..init(root.path);
    await hive.openBox<String>(DB.boxNameWalletsToDeleteOnStart);
    await hive.openBox<TradeWalletLookup>(DB.boxNameTradeLookup);
    await hive.openBox<NotificationModel>(DB.boxNameNotifications);
    info = WalletInfo.createNew(
      coin: Zcash(CryptoCurrencyNetwork.main),
      name: 'Zcash',
    );
    await MainDB.instance.putWalletInfo(info);
    path = zcashWalletPersistencePath(
      applicationRoot: await StackFileSystem.applicationRootDirectory(),
      walletId: info.walletId,
    );
    // Not one that this build can open.
    await (await File(path).create(recursive: true)).writeAsString('encrypted');
    keys = [
      Wallet.mnemonicKey(walletId: info.walletId),
      ...zcashWalletPersistenceKeys(info.walletId),
    ];
    secrets = MemorySecrets()
      ..values.addAll({for (final key in keys) key: 's'});
    service
      ..mainDB = MainDB.instance
      ..nodeService = NodeService(secureStorageInterface: secrets);
  });
  tearDown(() async {
    Wallets.hasLoaded = false;
    await DB.instance.hive.deleteFromDisk();
    await DB.instance.hive.close();
    await MainDB.instance.isar.close(deleteFromDisk: true);
  });

  Future<void> start() {
    Wallets.hasLoaded = false;
    return service.load(SessionPrefs(), MainDB.instance, false);
  }

  /// Whether the wallet is on file, and is not waiting to be deleted.
  Future<bool> listed() async =>
      await MainDB.instance.isar.walletInfo.getByWalletId(info.walletId) !=
          null &&
      !Wallets.pendingDeletionIds.contains(info.walletId);

  Future<void> expectGone() async {
    expect(
      await MainDB.instance.isar.walletInfo.getByWalletId(info.walletId),
      isNull,
    );
    expect(await File(path).exists(), isFalse);
    expect(keys.where(secrets.values.containsKey), isEmpty);
  }

  // The user did not confirm its recovery phrase, as when the app was closed
  // on the backup screen, after the wallet wrote its files.
  test('a Zcash wallet whose creation the user left is removed at startup '
      'with its encrypted files and their key', () async {
    await start();
    await expectGone();
  });

  for (final busy in [true, false]) {
    final what = busy ? 'files are busy' : 'phrase cannot be deleted';
    test('an unfinished Zcash wallet whose $what holds up no start and is '
        'removed at a later one', () async {
      if (busy) {
        await File(path).delete();
        await Directory(path).create();
      } else {
        secrets.failingDeleteKey = keys.first;
      }
      for (var i = 0; i < 2; i++) {
        await start();
        expect(await listed(), isFalse);
      }

      if (busy) await Directory(path).delete();
      secrets.failingDeleteKey = null;
      await start();
      await expectGone();
      expect(Wallets.pendingDeletionIds, isEmpty);
    });
  }

  test('deleting a Zcash wallet removes a database that this build cannot '
      'open', () async {
    await service.deleteWallet(info, secrets);
    await expectGone();
  });

  test('deleting a Zcash wallet goes on at the next start when its files are '
      'busy', () async {
    await File(path).delete();
    await Directory(path).create();
    await expectLater(
      service.deleteWallet(info, secrets),
      throwsA(isA<ZcashStatePersistenceException>()),
    );
    expect(await listed(), isFalse);
    expect(secrets.values, isNot(contains(keys.first)));

    await Directory(path).delete();
    await start();
    await expectGone();
  });
}
