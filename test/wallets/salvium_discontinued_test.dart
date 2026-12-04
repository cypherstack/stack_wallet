import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
import 'package:stackwallet/app_config.dart';
import 'package:stackwallet/db/hive/db.dart';
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/isar/models/address_label.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/address.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/transaction.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/utxo.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/v2/transaction_v2.dart';
import 'package:stackwallet/models/isar/models/transaction_note.dart';
import 'package:stackwallet/models/notification_model.dart';
import 'package:stackwallet/models/trade_wallet_lookup.dart';
import 'package:stackwallet/services/node_service.dart';
import 'package:stackwallet/services/wallets.dart';
import 'package:stackwallet/utilities/flutter_secure_storage_interface.dart';
import 'package:stackwallet/utilities/prefs.dart';
import 'package:stackwallet/utilities/stack_file_system.dart';
import 'package:stackwallet/wallets/isar/models/spark_coin.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/wallet/impl/salvium_wallet.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';

import '../support/isar_test_utils.dart';

void main() {
  final secureStorage = FakeSecureStorage();
  late Directory directory;
  late Isar isar;

  /// Stores a Salvium wallet the way an older version would have left it.
  Future<Wallet> loadExistingWallet(String walletId) async {
    await isar.writeTxn(
      () => isar.walletInfo.put(
        WalletInfo(
          walletId: walletId,
          name: 'Old Salvium wallet',
          mainAddressType: AddressType.cryptonote,
          coinName: 'salvium',
        ),
      ),
    );
    await secureStorage.write(
      key: Wallet.mnemonicKey(walletId: walletId),
      value: 'one two three',
    );
    return Wallet.load(
      walletId: walletId,
      mainDB: MainDB.instance,
      secureStorageInterface: secureStorage,
      nodeService: NodeService(secureStorageInterface: secureStorage),
      prefs: Prefs.instance,
    );
  }

  setUpAll(() async {
    await initializeTestIsar();
    directory = await Directory.systemTemp.createTemp('salvium-discontinued-');
    StackFileSystem.setDesktopOverrideDir(directory.path);
    isar = await Isar.open(
      [
        WalletInfoSchema,
        TransactionV2Schema,
        AddressSchema,
        TransactionSchema,
        UTXOSchema,
        SparkCoinSchema,
        AddressLabelSchema,
        TransactionNoteSchema,
      ],
      directory: directory.path,
      name: 'salvium-discontinued',
      inspector: false,
    );
    await MainDB.instance.initMainDB(mock: isar);
    final hive = DB.instance.hive..init(directory.path);
    await hive.openBox<String>(DB.boxNameWalletsToDeleteOnStart);
    await hive.openBox<TradeWalletLookup>(DB.boxNameTradeLookup);
    await hive.openBox<NotificationModel>(DB.boxNameNotifications);
  });

  tearDownAll(() async {
    await DB.instance.hive.close();
    await isar.close();
    await directory.delete(recursive: true);
  });

  test(
    'an existing Salvium wallet loads and shows its recovery phrase',
    () async {
      final wallet = await loadExistingWallet('old-salvium-wallet');

      expect(wallet, isA<SalviumWallet>());
      // Opening a wallet from the wallet list initializes it first.
      await wallet.init();
      expect(await (wallet as SalviumWallet).getMnemonicAsWords(), [
        'one',
        'two',
        'three',
      ]);
    },
  );

  test('an existing Salvium wallet can be deleted', () async {
    const walletId = 'deleted-salvium-wallet';
    final wallet = await loadExistingWallet(walletId);
    final wallets = Wallets.sharedInstance..mainDB = MainDB.instance;
    wallets.addWallet(wallet);
    final salviumDir = Directory('${directory.path}/wallets/salvium');
    final walletFiles = Directory('${salviumDir.path}/$walletId');
    await File('${walletFiles.path}/$walletId.keys').create(recursive: true);
    final otherWalletKeys = File('${salviumDir.path}/other/other.keys');
    await otherWalletKeys.create(recursive: true);

    await wallets.deleteWallet(wallet.info, secureStorage);

    expect(() => wallets.getWallet(walletId), throwsException);
    expect(await isar.walletInfo.getByWalletId(walletId), isNull);
    expect(
      await secureStorage.read(key: Wallet.mnemonicKey(walletId: walletId)),
      isNull,
    );
    expect(walletFiles.existsSync(), isFalse);
    expect(otherWalletKeys.existsSync(), isTrue);
  });

  test('Salvium is not offered as a coin to swap or buy', () {
    expect(AppConfig.getCryptoCurrencyForTicker('SAL'), isNull);
    expect(AppConfig.isStackCoin('SAL'), isFalse);
  });
}
