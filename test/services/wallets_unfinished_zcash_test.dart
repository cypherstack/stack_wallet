import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/db/hive/db.dart';
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/services/node_service.dart';
import 'package:stackwallet/services/wallets.dart';
import 'package:stackwallet/utilities/flutter_secure_storage_interface.dart';
import 'package:stackwallet/utilities/stack_file_system.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_wallet_persistence.dart';

import '../support/isar_test_utils.dart';
import '../wallets/support/xelis_test_fakes.dart';
import '../wallets/support/zcash_test_coins.dart';

void main() {
  listZcashCoins();
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(initializeTestIsar);

  test('a Zcash wallet whose creation the user left is removed at startup '
      'with its encrypted files and their key', () async {
    final root = await Directory.systemTemp.createTemp(
      'stack_unfinished_zcash_',
    );
    addTearDown(() => root.delete(recursive: true));
    StackFileSystem.setDesktopOverrideDir(root.path);
    await MainDB.instance.initMainDB();
    addTearDown(() async {
      if (MainDB.instance.isar.isOpen) await MainDB.instance.isar.close();
    });
    final hive = DB.instance.hive;
    hive.init(root.path);
    await hive.openBox<String>(DB.boxNameWalletsToDeleteOnStart);
    addTearDown(hive.close);

    // Its recovery phrase was never confirmed, as when the app was closed
    // on the backup screen, after the wallet wrote its files.
    final info = WalletInfo.createNew(
      coin: Zcash(CryptoCurrencyNetwork.main),
      name: 'unfinished',
    );
    await MainDB.instance.isar.writeTxn(
      () => MainDB.instance.isar.walletInfo.put(info),
    );
    final applicationRoot = await StackFileSystem.applicationRootDirectory();
    final zcashRoot = await Directory('${applicationRoot.path}/zcash')
        .create(recursive: true);
    final files = [
      for (final suffix in zcashWalletPersistenceSuffixes)
        File('${zcashRoot.path}/${info.walletId}.$suffix'),
    ];
    for (final file in files) {
      await file.writeAsString('encrypted');
    }
    final secrets = FakeSecureStorage();
    for (final key in zcashWalletPersistenceKeys(info.walletId)) {
      await secrets.write(key: key, value: 'secret');
    }

    Wallets.hasLoaded = false;
    await (Wallets.sharedInstance
          ..mainDB = MainDB.instance
          ..nodeService = NodeService(secureStorageInterface: secrets))
        .load(SessionPrefs(), MainDB.instance, false);

    expect(
      await MainDB.instance.isar.walletInfo.getByWalletId(info.walletId),
      isNull,
    );
    for (final file in files) {
      expect(await file.exists(), isFalse, reason: file.path);
    }
    for (final key in zcashWalletPersistenceKeys(info.walletId)) {
      expect(await secrets.read(key: key), isNull, reason: key);
    }
  });
}
