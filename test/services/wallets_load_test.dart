import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
import 'package:stackwallet/db/hive/db.dart';
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/address.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/transaction.dart';
import 'package:stackwallet/models/node_model.dart';
import 'package:stackwallet/pages/settings_views/global_settings_view/stack_backup_views/helpers/restore_create_backup.dart';
import 'package:stackwallet/services/event_bus/events/global/wallet_sync_status_changed_event.dart';
import 'package:stackwallet/services/event_bus/global_event_bus.dart';
import 'package:stackwallet/services/node_service.dart';
import 'package:stackwallet/services/wallets.dart';
import 'package:stackwallet/utilities/enums/sync_type_enum.dart';
import 'package:stackwallet/utilities/flutter_secure_storage_interface.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info_meta.dart';

import '../hive/hive_ce_test_utils.dart';
import '../support/isar_test_utils.dart';
import '../support/wallet_logout_fakes.dart';

/// Fails every node lookup, which makes a wallet fail to load.
class _NodelessService extends ChangeNotifier implements NodeService {
  @override
  SecureStorageInterface get secureStorageInterface => FakeSecureStorage();

  @override
  dynamic noSuchMethod(Invocation invocation) => throw Exception("no node");
}

/// Its secure storage closes the list of wallets to delete at the next
/// start, then throws: a deletion fails and cannot be left to that start.
class _ListClosingService extends _NodelessService {
  @override
  SecureStorageInterface get secureStorageInterface => _ListClosingStorage();
}

class _ListClosingStorage implements SecureStorageInterface {
  @override
  dynamic noSuchMethod(Invocation invocation) async {
    await DB.instance.hive
        .box<String>(DB.boxNameWalletsToDeleteOnStart)
        .close();
    throw Exception("storage locked");
  }
}

/// Leaves each wallet on the default node of its coin.
class _DefaultNodeService extends _NodelessService {
  @override
  NodeModel? getPrimaryNodeFor({required CryptoCurrency currency}) => null;

  @override
  List<NodeModel> failoverNodesFor({required CryptoCurrency currency}) => [];
}

/// Fails once the wallets are listed, before any of them is loaded.
class _UnreadablePrefs extends FakePrefs {
  @override
  SyncingType get syncType => throw Exception("settings unreadable");
}

class _UnreadableDB extends Fake implements MainDB {
  @override
  Isar get isar => throw Exception("database unreadable");
}

/// Opens the databases a loading reads, the main one with [schemas], and
/// makes the next loading the first one.
Future<Isar> openDatabases(List<CollectionSchema<dynamic>> schemas) async {
  await setUpHiveCeTest();
  addTearDown(tearDownHiveCeTest);
  await DB.instance.hive.openBox<String>(DB.boxNameWalletsToDeleteOnStart);
  await initializeTestIsar();
  final directory = await Directory.systemTemp.createTemp("wallets_load_");
  addTearDown(() => directory.delete(recursive: true));
  final isar = await Isar.open(
    schemas,
    directory: directory.path,
    inspector: false,
  );
  addTearDown(isar.close);
  await MainDB.instance.initMainDB(mock: isar);
  Wallets.hasLoaded = false;
  Wallets.sharedInstance
    ..failedWalletIds.clear()
    ..loadError = null;
  return isar;
}

/// Stores the database rows of a [coin] wallet, whose creation ended when
/// [isVerified].
Future<void> putWallet(
  Isar isar,
  CryptoCurrency coin,
  String walletId, {
  bool isVerified = true,
}) => isar.writeTxn(() async {
  await isar.walletInfo.put(
    WalletInfo(
      walletId: walletId,
      name: walletId,
      mainAddressType: coin.defaultAddressType,
      coinName: coin.identifier,
    ),
  );
  await isar.walletInfoMeta.put(
    WalletInfoMeta(walletId: walletId, isMnemonicVerified: isVerified),
  );
});

void main() {
  final bitcoin = Bitcoin(CryptoCurrencyNetwork.main);

  test("the loading ends after a wallet failed to load", () async {
    final isar = await openDatabases([WalletInfoSchema, WalletInfoMetaSchema]);
    await putWallet(isar, bitcoin, "unloadable");
    final wallets = Wallets.sharedInstance..nodeService = _NodelessService();

    await wallets
        .load(FakePrefs(), MainDB.instance, false)
        .timeout(const Duration(seconds: 5));

    expect(wallets.failedWalletIds, {"unloadable"});
    await expectLater(
      SWB.createStackWalletJSON(secureStorage: FakeSecureStorage()),
      throwsException,
    );
  });

  test("a loading that fails as a whole keeps its error, and its wallets "
      "count as failed", () async {
    final isar = await openDatabases([WalletInfoSchema, WalletInfoMetaSchema]);
    await putWallet(isar, bitcoin, "unloaded");
    final wallets = Wallets.sharedInstance..nodeService = _DefaultNodeService();

    await wallets.load(_UnreadablePrefs(), MainDB.instance, false);

    expect(wallets.loadError, isNotNull);
    expect(wallets.failedWalletIds, {"unloaded"});
  });

  test("a backup is refused after a loading that failed before listing its "
      "wallets", () async {
    await openDatabases([WalletInfoSchema, WalletInfoMetaSchema]);
    final wallets = Wallets.sharedInstance..nodeService = _DefaultNodeService();

    await wallets.load(FakePrefs(), _UnreadableDB(), false);

    expect(wallets.loadError, isNotNull);
    expect(wallets.failedWalletIds, isEmpty);
    await expectLater(
      SWB.createStackWalletJSON(secureStorage: FakeSecureStorage()),
      throwsException,
    );
  });

  test("an unfinished wallet failing to be deleted is left to the next "
      "start", () async {
    final isar = await openDatabases([WalletInfoSchema, WalletInfoMetaSchema]);
    await putWallet(isar, bitcoin, "unfinished", isVerified: false);
    // The deletion reads the wallet from this database.
    final wallets = Wallets.sharedInstance
      ..mainDB = _UnreadableDB()
      ..nodeService = _DefaultNodeService();
    addTearDown(() => wallets.mainDB = MainDB.instance);

    await wallets.load(FakePrefs(), MainDB.instance, false);

    expect(wallets.loadError, isNull);
    expect(Wallets.pendingDeletionIds, {"unfinished"});
  });

  test("the loading ends after an unfinished wallet could be neither deleted "
      "nor left to the next start", () async {
    final isar = await openDatabases([WalletInfoSchema, WalletInfoMetaSchema]);
    await putWallet(isar, bitcoin, "unfinished", isVerified: false);
    final wallets = Wallets.sharedInstance
      ..mainDB = MainDB.instance
      ..nodeService = _ListClosingService();

    await wallets.load(FakePrefs(), MainDB.instance, false);

    expect(wallets.loadError, isNull);
  });

  test("the wallets are refreshed at startup after one failed to "
      "initialize", () async {
    final isar = await openDatabases([
      WalletInfoSchema,
      WalletInfoMetaSchema,
      AddressSchema,
      TransactionSchema,
    ]);
    // Missing its mnemonic, an Ethereum wallet fails to initialize.
    await putWallet(
      isar,
      Ethereum(CryptoCurrencyNetwork.main),
      "uninitialized",
    );
    await putWallet(isar, bitcoin, "refreshed");
    final refreshEnd = GlobalEventBus.instance
        .on<WalletSyncStatusChangedEvent>()
        .firstWhere(
          (event) =>
              event.walletId == "refreshed" &&
              event.newStatus != WalletSyncStatus.syncing,
        );
    final wallets = Wallets.sharedInstance..nodeService = _DefaultNodeService();

    await wallets.load(
      FakePrefs(syncType: SyncingType.allWalletsOnStartup),
      MainDB.instance,
      false,
    );

    await refreshEnd.timeout(const Duration(seconds: 5));
  });
}
