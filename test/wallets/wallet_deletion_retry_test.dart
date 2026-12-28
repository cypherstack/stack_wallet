import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
import 'package:stackwallet/app_config.dart';
import 'package:stackwallet/db/hive/db.dart';
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/v2/transaction_v2.dart';
import 'package:stackwallet/models/isar/models/isar_models.dart';
import 'package:stackwallet/models/notification_model.dart';
import 'package:stackwallet/models/trade_wallet_lookup.dart';
import 'package:stackwallet/pages/settings_views/global_settings_view/stack_backup_views/helpers/restore_create_backup.dart';
import 'package:stackwallet/services/node_service.dart';
import 'package:stackwallet/services/notifications_service.dart';
import 'package:stackwallet/services/trade_sent_from_stack_service.dart';
import 'package:stackwallet/services/wallets.dart';
import 'package:stackwallet/utilities/stack_file_system.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/models/frost_wallet_info.dart';
import 'package:stackwallet/wallets/isar/models/spark_coin.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info_meta.dart';
import 'package:stackwallet/wallets/isar/providers/all_wallets_info_provider.dart';
import 'package:stackwallet/wallets/isar/providers/favourite_wallets_provider.dart';
import 'package:stackwallet/wallets/wallet/impl/grin_wallet.dart';
import 'package:stackwallet/wallets/wallet/intermediate/lib_salvium_wallet.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';

import '../support/isar_test_utils.dart';
import 'support/xelis_test_fakes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const queue = DB.boxNameWalletsToDeleteOnStart;
  const id = 'delete-me';
  final bitcoin = Bitcoin(CryptoCurrencyNetwork.main);
  final epic = Epiccash(CryptoCurrencyNetwork.main);
  final mwc = Mimblewimblecoin(CryptoCurrencyNetwork.main);
  final frost = BitcoinFrost(CryptoCurrencyNetwork.main);
  final salvium = Salvium(CryptoCurrencyNetwork.main);
  final db = MainDB.instance;
  final wallets = Wallets.sharedInstance;
  late Directory root;
  late Directory data;
  late MemorySecrets secrets;

  setUpAll(() async {
    await initializeTestIsar();
    root = await Directory.systemTemp.createTemp('wallet-delete-retry-');
    StackFileSystem.setDesktopOverrideDir(root.path);
    AppConfig.coinsOverride = [bitcoin, epic, mwc, frost, salvium];
    DB.instance.hive
      ..registerAdapter(TradeWalletLookupAdapter())
      ..registerAdapter(NotificationModelAdapter());
  });
  tearDownAll(() async {
    AppConfig.coinsOverride = null;
    await root.delete(recursive: true);
  });

  Future<void> openDatabases() async {
    final isar = await Isar.open(
      [
        WalletInfoSchema,
        WalletInfoMetaSchema,
        FrostWalletInfoSchema,
        TransactionSchema,
        TransactionV2Schema,
        AddressSchema,
        UTXOSchema,
        SparkCoinSchema,
        AddressLabelSchema,
        TransactionNoteSchema,
      ],
      directory: data.path,
      inspector: false,
    );
    await db.initMainDB(mock: isar);
    final hive = DB.instance.hive..init(data.path);
    await hive.openBox<String>(queue);
    await hive.openBox<TradeWalletLookup>(DB.boxNameTradeLookup);
    await hive.openBox<NotificationModel>(DB.boxNameNotifications);
    await hive.openBox<NotificationModel>(DB.boxNameWatchedTrades);
    await hive.openBox<NotificationModel>(DB.boxNameWatchedTransactions);
  }

  Future<void> closeDatabases() async {
    await DB.instance.hive.close();
    await db.isar.close();
  }

  setUp(() async {
    data = await root.createTemp();
    await openDatabases();
    secrets = MemorySecrets();
    wallets
      ..mainDB = db
      ..nodeService = NodeService(secureStorageInterface: secrets);
  });
  tearDown(() async {
    Wallets.hasLoaded = false;
    await closeDatabases();
    final walletFiles = Directory('${root.path}/wallets');
    if (await walletFiles.exists()) await walletFiles.delete(recursive: true);
  });

  List<String> pending() => DB.instance.values<String>(boxName: queue);

  Future<void> restart() async {
    await closeDatabases();
    await openDatabases();
    Wallets.hasLoaded = false;
    await wallets.load(SessionPrefs(), db, false);
  }

  Future<void> failDeletion(CryptoCurrency coin, String key) async {
    final info = WalletInfo.createNew(
      coin: coin,
      name: 'Wallet',
      walletIdOverride: id,
    );
    await db.putWalletInfo(info);
    secrets.failingDeleteKey = key;
    await expectLater(wallets.deleteWallet(info, secrets), throwsStateError);
    expect(pending(), [id]);
    expect(secrets.values.containsKey(key), isTrue);
  }

  test('mobile shows a restored wallet after startup clears its ID', () async {
    await DB.instance.add<String>(boxName: queue, value: id);
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final visible = Completer<void>();
    final subscription = container.listen(pAllWalletsInfo, (_, infos) {
      if (infos.isNotEmpty && !visible.isCompleted) visible.complete();
    });
    addTearDown(subscription.close);

    // Mobile reads the list before unlocking and running startup cleanup.
    expect(container.read(pAllWalletsInfo), isEmpty);
    await wallets.load(SessionPrefs(), db, false);
    expect(pending(), isEmpty);

    final restoredId = SWB.restoredWalletIds([id], currentWalletIds: [])[id]!;
    expect(restoredId, id);
    await db.putWalletInfo(
      WalletInfo.createNew(
        coin: bitcoin,
        name: 'Restored',
        walletIdOverride: restoredId,
      ).copyWith(favouriteOrderIndex: 0),
    );
    expect(container.read(pFavouriteWalletInfos(true)).single.walletId, id);
    await visible.future.timeout(const Duration(seconds: 5));
    expect(container.read(pAllWalletsInfo).single.walletId, id);
  });

  for (final (coin, config) in [
    (epic, 'epicboxConfigNewNewNew'),
    (mwc, 'mwcmqsConfig'),
  ]) {
    test('${coin.ticker} clears credentials after file deletion', () async {
      final info = WalletInfo.createNew(
        coin: coin,
        name: 'Wallet',
        walletIdOverride: id,
      );
      await db.putWalletInfo(info);
      final keys = ['${id}_password', '${id}_config', '${id}_$config'];
      for (final key in keys) {
        secrets.values[key] = 'fixture';
      }
      await wallets.deleteWallet(info, secrets);
      expect(keys.any(secrets.values.containsKey), isFalse);
      expect(await db.isar.walletInfo.getByWalletId(id), isNull);
    });
  }

  Future<Wallet> newWallet(CryptoCurrency coin) async {
    await db.putWalletInfo(
      WalletInfo.createNew(coin: coin, name: 'New', walletIdOverride: id),
    );
    return Wallet.load(
      walletId: id,
      mainDB: db,
      secureStorageInterface: secrets,
      nodeService: wallets.nodeService,
      prefs: SessionPrefs(),
    );
  }

  test('cancelling creation requires a durable deletion request', () async {
    final wallet = await newWallet(mwc);
    final key = Wallet.mnemonicKey(walletId: id);
    secrets.values[key] = 'fixture';
    await DB.instance.hive.box<String>(queue).close();

    await expectLater(wallets.discardNewWallet(wallet), throwsA(anything));
    expect(secrets.values[key], 'fixture');
    expect(await db.isar.walletInfo.getByWalletId(id), isNotNull);
  });

  for (final (coin, name) in [(epic, 'epiccash'), (mwc, 'mimblewimblecoin')]) {
    test(
      'cancelling ${coin.ticker} can exit when the native config is missing',
      () async {
        final wallet = await newWallet(coin);
        final seed = await File('${root.path}/$name/$id/wallet.seed')
            .create(recursive: true);
        final key = Wallet.mnemonicKey(walletId: id);
        secrets.values[key] = 'fixture';

        await wallets.discardNewWallet(wallet);
        expect(secrets.values.containsKey(key), isFalse);
        expect(pending(), [id]);

        await restart();
        expect(await seed.exists(), isFalse);
        expect(await db.isar.walletInfo.getByWalletId(id), isNull);
        expect(pending(), isEmpty);
      },
    );
  }

  test('MWC keeps credentials until native file cleanup succeeds', () async {
    final directory = await Directory('${root.path}/mimblewimblecoin/$id')
        .create(recursive: true);
    const password = '${id}_password';
    secrets.values[password] = 'fixture';
    // A missing configuration prevents the native delete.
    final info = WalletInfo.createNew(
      coin: mwc,
      name: 'Wallet',
      walletIdOverride: id,
    );
    await db.putWalletInfo(info);
    await expectLater(wallets.deleteWallet(info, secrets), throwsStateError);
    expect(secrets.values[password], 'fixture');
    expect(pending(), [id]);

    await restart();
    expect(await directory.exists(), isFalse);
    expect(secrets.values.containsKey(password), isFalse);
    expect(pending(), isEmpty);
  });

  for (final (coin, name) in [(epic, 'epiccash'), (mwc, 'mimblewimblecoin')]) {
    for (final unfinished in [true, false]) {
      final state = unfinished ? 'unfinished' : 'missing its record';
      test('${coin.ticker} removes seed and credentials when $state', () async {
        if (unfinished) {
          await db.putWalletInfo(
            WalletInfo.createNew(
              coin: coin,
              name: 'Unfinished',
              walletIdOverride: id,
            ),
          );
        } else {
          await DB.instance.add<String>(boxName: queue, value: id);
        }
        final seed = await File('${root.path}/$name/$id/wallet.seed')
            .create(recursive: true);
        final other = await File('${root.path}/$name/other/wallet.seed')
            .create(recursive: true);
        secrets.values['${id}_password'] = 'fixture';
        secrets.values['${id}_config'] = 'incomplete';
        await restart();
        expect(await seed.exists(), isFalse);
        expect(await other.exists(), isTrue);
        expect(secrets.values.containsKey('${id}_password'), isFalse);
        expect(secrets.values.containsKey('${id}_config'), isFalse);
        expect(await db.isar.walletInfo.getByWalletId(id), isNull);
        expect(pending(), isEmpty);
      });
    }
  }

  test(
    'startup never follows a wallet path outside its coin directory',
    () async {
      final other = await File('${root.path}/other/wallet.seed')
          .create(recursive: true);
      await DB.instance.add<String>(boxName: queue, value: '../other');
      await restart();
      expect(await other.exists(), isTrue);
      expect(pending(), ['../other']);
    },
  );

  test('an unexpected native path keeps the password and retry', () async {
    final blocked = await File('${root.path}/epiccash/$id')
        .create(recursive: true);
    secrets.values['${id}_password'] = 'fixture';
    await DB.instance.add<String>(boxName: queue, value: id);
    await restart();
    expect(pending(), [id]);
    expect(secrets.values['${id}_password'], 'fixture');
    await blocked.delete();
    await restart();
    expect(pending(), isEmpty);
    expect(secrets.values.containsKey('${id}_password'), isFalse);
  });

  test('Epic and MWC cleanup retries without a wallet record', () async {
    const keys = [
      '${id}_password',
      '${id}_config',
      '${id}_epicboxConfigNewNewNew',
      '${id}_mwcmqsConfig',
      '${id}_wallet',
    ];
    for (final key in keys) {
      secrets.values[key] = 'fixture';
    }
    secrets.values['other_password'] = 'keep';
    await DB.instance.add<String>(boxName: queue, value: id);
    secrets.failingDeleteKey = '${id}_config';
    await restart();
    expect(pending(), [id]);
    expect(secrets.values['${id}_config'], 'fixture');

    secrets.failingDeleteKey = null;
    await restart();
    expect(pending(), isEmpty);
    expect(keys.any(secrets.values.containsKey), isFalse);
    expect(secrets.values['other_password'], 'keep');
  });

  test('a failed queue read allows a later load to retry', () async {
    await DB.instance.hive.box<String>(queue).close();
    await expectLater(
      wallets.load(SessionPrefs(), db, false),
      throwsA(anything),
    );
    expect(Wallets.hasLoaded, isFalse);
    await DB.instance.hive.openBox<String>(queue);
    await wallets.load(SessionPrefs(), db, false);
    expect(Wallets.hasLoaded, isTrue);
  });

  test('a failed queue update does not abort startup', () async {
    await DB.instance.add<String>(boxName: queue, value: id);
    secrets.beforeDelete = (key) async {
      if (key == GrinWallet.passwordKey(id)) {
        await DB.instance.hive.box<String>(queue).close();
      }
    };
    await wallets.load(SessionPrefs(), db, false);
    expect(Wallets.hasLoaded, isTrue);
    await DB.instance.hive.openBox<String>(queue);
    expect(pending(), [id]);
    secrets.beforeDelete = null;
    await restart();
    expect(pending(), isEmpty);
  });

  final mnemonic = Wallet.mnemonicKey(walletId: id);
  final passphrase = Wallet.mnemonicPassphraseKey(walletId: id);
  final restoreKeys = Wallet.keysRestoreDataKey(walletId: id);
  for (final failedKey in [mnemonic, passphrase, restoreKeys]) {
    test(
      'startup finishes deleting secrets after a failure at $failedKey',
      () async {
        final keys = [
          mnemonic,
          passphrase,
          Wallet.privateKeyKey(walletId: id),
          Wallet.getViewOnlyWalletDataSecStoreKey(walletId: id),
          restoreKeys,
        ];
        for (final key in keys) {
          secrets.values[key] = 'fixture';
        }
        await failDeletion(bitcoin, failedKey);

        secrets.failingDeleteKey = null;
        await restart();

        expect(keys.any(secrets.values.containsKey), isFalse);
        expect(await db.isar.walletInfo.getByWalletId(id), isNull);
        expect(pending(), isEmpty);
      },
    );
  }

  Future<String> salviumDir() async => salviumWalletDir(
    walletId: id,
    appRoot: await StackFileSystem.applicationRootDirectory(),
  );

  final notification = NotificationModel(
    id: 1,
    walletId: id,
    title: 'test',
    description: '',
    iconAssetName: '',
    date: DateTime.now(),
    read: false,
    shouldWatchForUpdates: false,
    coinName: salvium.identifier,
  );

  test(
    'startup finishes file and data cleanup after the first secret fails',
    () async {
      final file = await File('${await salviumDir()}/$id.keys')
          .writeAsString('fixture');
      final trades = TradeSentFromStackService();
      final notifications = NotificationsService.instance;
      await trades.save(
        tradeWalletLookup: TradeWalletLookup(
          uuid: 'lookup',
          txid: 'tx',
          tradeId: 'trade',
          walletIds: [id, 'keep'],
        ),
      );
      await notifications.add(notification, false);
      await db.isar.writeTxn(() async {
        await db.isar.transactionV2s.put(
          TransactionV2(
            walletId: id,
            txid: 'tx',
            hash: 'hash',
            timestamp: 0,
            height: null,
            blockHash: null,
            inputs: [],
            outputs: [],
            version: 1,
            type: TransactionType.incoming,
            subType: TransactionSubType.none,
            otherData: null,
          ),
        );
        await db.isar.addressLabels.put(
          AddressLabel(
            walletId: id,
            addressString: 'address',
            value: 'label',
            tags: [],
          ),
        );
        for (final walletId in [id, 'keep']) {
          await db.isar.transactionNotes.put(
            TransactionNote(walletId: walletId, txid: 'tx', value: 'note'),
          );
        }
      });
      secrets.values[mnemonic] = 'fixture';
      await failDeletion(salvium, mnemonic);
      secrets.failingDeleteKey = null;
      await restart();

      expect(await file.exists(), isFalse);
      expect(await db.isar.transactionV2s.count(), 0);
      expect(await db.isar.addressLabels.count(), 0);
      expect(
        (await db.isar.transactionNotes.where().findAll()).single.walletId,
        'keep',
      );
      expect(trades.all.single.walletIds, ['keep']);
      expect(notifications.notifications, isEmpty);
      expect(secrets.values.containsKey(mnemonic), isFalse);
      expect(await db.isar.walletInfo.getByWalletId(id), isNull);
      expect(pending(), isEmpty);
    },
  );

  test(
    'a file failure at startup preserves the coin for another retry',
    () async {
      // Block creation of the wallet directory until the second restart.
      final path = await salviumDir();
      await Directory(path).delete();
      final blocker = await File(path).create();
      final info = WalletInfo.createNew(
        coin: salvium,
        name: 'Wallet',
        walletIdOverride: id,
      );
      await db.putWalletInfo(info);
      secrets.values[mnemonic] = 'fixture';
      await expectLater(
        wallets.deleteWallet(info, secrets),
        throwsA(isA<FileSystemException>()),
      );
      expect(secrets.values.containsKey(mnemonic), isFalse);

      await restart();
      expect(pending(), [id]);
      expect(wallets.wallets, isEmpty);
      expect(
        (await db.isar.walletInfo.getByWalletId(id))?.coinName,
        salvium.identifier,
      );

      await blocker.delete();
      final file = await File('${await salviumDir()}/$id.keys')
          .writeAsString('fixture');
      await restart();
      expect(await file.exists(), isFalse);
      expect(await db.isar.walletInfo.getByWalletId(id), isNull);
      expect(pending(), isEmpty);
    },
  );

  test(
    'an interrupted notification delete can still find its watch entry',
    () async {
      const watched = DB.boxNameWatchedTransactions;
      final info = WalletInfo.createNew(
        coin: bitcoin,
        name: 'Wallet',
        walletIdOverride: id,
      );
      await db.putWalletInfo(info);
      await NotificationsService.instance.add(notification, false);
      final box = DB.instance.hive.box<NotificationModel>(watched);
      await box.put(notification.id, notification);
      await box.close();
      await expectLater(wallets.deleteWallet(info, secrets), throwsA(anything));
      expect(pending(), [id]);

      await restart();
      expect(DB.instance.values<NotificationModel>(boxName: watched), isEmpty);
      expect(NotificationsService.instance.notifications, isEmpty);
      expect(pending(), isEmpty);
    },
  );

  test('a mnemonic still unavailable at startup is retried again', () async {
    final retained = Wallet.mnemonicKey(walletId: 'keep-me');
    secrets.values[retained] = 'unrelated';
    secrets.values[mnemonic] = 'fixture';
    await failDeletion(bitcoin, mnemonic);

    await restart();
    expect(pending(), [id]);
    expect(await db.isar.walletInfo.getByWalletId(id), isNull);
    expect(secrets.values.containsKey(mnemonic), isTrue);

    secrets.failingDeleteKey = null;
    await restart();
    expect(pending(), isEmpty);
    expect(secrets.values.containsKey(mnemonic), isFalse);
    expect(secrets.values[retained], 'unrelated');
  });

  test(
    'a persistent FROST failure stays hidden and queued until recovery',
    () async {
      const key = '{$id}_serializedFROSTKeys';
      const recovery = '{$id}_recoveryStringFROST';
      secrets.values[key] = 'fixture';
      secrets.values[recovery] = 'fixture';
      await db.isar.writeTxn(() async {
        await db.isar.frostWalletInfo.put(
          FrostWalletInfo(
            walletId: id,
            knownSalts: [],
            participants: ['alice', 'bob'],
            myName: 'alice',
            threshold: 2,
          ),
        );
      });
      await failDeletion(frost, key);
      await DB.instance.add<String>(boxName: queue, value: 'other');
      final other = Wallet.mnemonicKey(walletId: 'other');
      secrets.values[other] = 'fixture';

      await restart();
      expect(pending(), [id]);
      expect(wallets.wallets, isEmpty);
      expect(await db.isar.walletInfo.getByWalletId(id), isNull);
      expect(secrets.values.containsKey(other), isFalse);

      secrets.failingDeleteKey = null;
      await restart();
      expect(pending(), isEmpty);
      expect(secrets.values.containsKey(key), isFalse);
      expect(secrets.values.containsKey(recovery), isFalse);
      expect(await db.isar.frostWalletInfo.getByWalletId(id), isNull);
    },
  );

  test(
    'a Grin password failure keeps its retry and any newly queued IDs',
    () async {
      final key = GrinWallet.passwordKey(id);
      secrets.values[key] = 'fixture';
      secrets.failingDeleteKey = key;
      await DB.instance.add<String>(boxName: queue, value: id);
      secrets.beforeDelete = (deleting) async {
        if (deleting == key) {
          await DB.instance.add<String>(boxName: queue, value: 'later');
        }
      };

      await restart();
      expect(pending(), [id, 'later']);

      secrets.beforeDelete = null;
      secrets.failingDeleteKey = null;
      await restart();
      expect(pending(), isEmpty);
      expect(secrets.values.containsKey(key), isFalse);
    },
  );
}
