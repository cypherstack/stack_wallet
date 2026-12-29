import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
import 'package:platform/platform.dart';
import 'package:stackwallet/app_config.dart';
import 'package:stackwallet/db/drift/shared_db/shared_database.dart';
import 'package:stackwallet/db/hive/db.dart';
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/exchange/response_objects/trade.dart';
import 'package:stackwallet/models/isar/models/transaction_note.dart';
import 'package:stackwallet/models/isar/stack_theme.dart';
import 'package:stackwallet/models/node_model.dart';
import 'package:stackwallet/models/notification_model.dart';
import 'package:stackwallet/models/stack_restoring_ui_state.dart';
import 'package:stackwallet/models/trade_wallet_lookup.dart';
import 'package:stackwallet/pages/settings_views/global_settings_view/stack_backup_views/helpers/restore_create_backup.dart';
import 'package:stackwallet/pages/settings_views/global_settings_view/stack_backup_views/stack_backup_view.dart';
import 'package:stackwallet/pages/settings_views/global_settings_view/stack_backup_views/sub_views/stack_restore_progress_view.dart';
import 'package:stackwallet/providers/global/secure_store_provider.dart';
import 'package:stackwallet/providers/global/shopin_bit_service_provider.dart';
import 'package:stackwallet/services/node_service.dart';
import 'package:stackwallet/services/shopinbit/shopinbit_service.dart';
import 'package:stackwallet/services/trade_notes_service.dart';
import 'package:stackwallet/services/wallets.dart';
import 'package:stackwallet/themes/stack_colors.dart';
import 'package:stackwallet/themes/theme_providers.dart';
import 'package:stackwallet/utilities/enums/backup_frequency_type.dart';
import 'package:stackwallet/utilities/enums/stack_restoring_status.dart';
import 'package:stackwallet/utilities/enums/sync_type_enum.dart';
import 'package:stackwallet/utilities/prefs.dart';
import 'package:stackwallet/utilities/stack_file_system.dart';
import 'package:stackwallet/utilities/util.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/models/frost_wallet_info.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/wallet/impl/grin_wallet.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_wallet_persistence.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';

import '../../../sample_data/theme_json.dart';
import '../../../support/isar_test_utils.dart';
import '../../../support/wakelock_stand_in.dart';
import '../../../wallets/support/xelis_test_fakes.dart';
import '../../../wallets/support/zcash_test_coins.dart';

class _NoShop extends Fake implements ShopInBitService {}

/// Holds the import after it has chosen the wallet IDs.
class _PausedShop extends _NoShop {
  final started = Completer<void>();
  final resume = Completer<void>();

  @override
  Future<String> recoverCustomerKey(String key) async {
    started.complete();
    await resume.future;
    return key;
  }
}

/// Cancels the restore it shows once the preferences are restored, or [late],
/// when its wallets are loaded.
class _Cancelling extends StackRestoringUIState {
  _Cancelling({this.late = false});

  final bool late;
  Future<bool>? cancelled;

  @override
  set preferences(StackRestoringStatus state) {
    super.preferences = state;
    if (!late) cancelled ??= SWB.cancelRestore();
  }

  @override
  List<Wallet> get wallets {
    cancelled ??= SWB.cancelRestore();
    return super.wallets;
  }
}

/// Secure storage whose next [refusals] writes fail, as while it is locked.
class _Secrets extends MemorySecrets {
  int refusals = 0;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      invocation.memberName == #write && refusals > 0
      ? Future<void>.error(StateError('Locked ${refusals--}'))
      : super.noSuchMethod(invocation);
}

class _BusyDirectory extends Fake implements Directory {
  @override
  Future<bool> exists() async => true;

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      throw const FileSystemException('busy');
}

/// What the app holds after the restore of a backup.
void main() {
  listZcashCoins();
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final service = Wallets.sharedInstance;
  late Directory root;
  late _Secrets secrets;

  setUpAll(() async {
    standInForWakelock();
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
    secrets = _Secrets();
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

  Future<Map<String, dynamic>> state() async => jsonDecode(
    jsonEncode(await SWB.createStackWalletJSON(secureStorage: secrets)),
  ) as Map<String, dynamic>;

  for (final outcome in ['success', 'cancel', 'failure', 'collision']) {
    test('a wallet created during restore keeps its record and phrase on '
        '$outcome', () async {
      final backup = await state();
      backup['shopinBit'] = {
        'shopinBitCustomerKeys': ['pause'],
      };
      if (outcome == 'failure') {
        backup['wallets'] = [
          {'id': 'nameless', 'coinName': 'bitcoin'},
        ];
      }
      final info = WalletInfo.createNew(
        coin: Bitcoin(CryptoCurrencyNetwork.main),
        name: 'Independent',
      );
      if (outcome == 'collision') {
        backup['wallets'] = [
          {'id': info.walletId, 'name': 'From backup', 'coinName': 'bitcoin'},
        ];
      }
      final shop = _PausedShop();
      final restore = SWB.restoreStackWalletJSON(
        jsonEncode(backup),
        null,
        secrets,
        shop,
      );
      await shop.started.future;
      const phrase =
          'abandon abandon abandon abandon abandon abandon '
          'abandon abandon abandon abandon abandon about';
      final wallet = await Wallet.create(
        walletInfo: info,
        mainDB: MainDB.instance,
        secureStorageInterface: secrets,
        nodeService: service.nodeService,
        prefs: Prefs.instance,
        mnemonic: phrase,
        mnemonicPassphrase: '',
      );
      service.addWallet(wallet);
      final isar = MainDB.instance.isar;
      await info.setMnemonicVerified(isar: isar);
      final id = info.walletId;
      addTearDown(() async {
        if (service.wallets.contains(wallet)) {
          await service.deleteWallet(info, secrets);
        }
      });
      final cancelled = outcome == 'cancel' ? SWB.cancelRestore() : null;
      shop.resume.complete();
      if (outcome == 'collision') {
        await expectLater(restore, throwsStateError);
      } else if (outcome == 'failure') {
        await expectLater(restore, throwsA(isA<TypeError>()));
      } else {
        expect(await restore, outcome == 'success');
        if (cancelled != null) expect(await cancelled, isTrue);
      }
      expect(await isar.walletInfo.getByWalletId(id), isNotNull);
      expect(await info.isMnemonicVerified(isar), isTrue);
      expect(service.getWallet(id), same(wallet));
      expect(secrets.values[Wallet.mnemonicKey(walletId: id)], phrase);
      expect(Wallets.pendingDeletionIds, isNot(contains(id)));
    });
  }

  test('a backup that fails half way changes nothing', () async {
    Prefs.instance
      ..backupFrequencyType = BackupFrequencyType.everyTenMinutes
      ..syncType = SyncingType.selectedWalletsAtStartup;
    await TradeNotesService().set(tradeId: 'trade', note: 'newer');
    final before = await state();
    final backup = jsonDecode(jsonEncode(before)) as Map<String, dynamic>;
    (backup['prefs'] as Map)['currency'] = 'EUR';
    backup['tradeNotes'] = {'trade': 'older', 'other': 'added'};
    backup['addressBookEntries'] = [
      {
        'id': 'contact',
        'name': 'Contact',
        'emoji': null,
        'isFavorite': false,
        'addresses': [
          {'coin': 'bitcoin', 'address': 'address', 'label': 'label'},
        ],
      },
    ];
    // The last thing read before the wallets are restored.
    backup['wallets'] = [
      {'id': 'nameless', 'coinName': 'bitcoin'},
    ];
    await expectLater(
      SWB.restoreStackWalletJSON(jsonEncode(backup), null, secrets, _NoShop()),
      throwsA(isA<TypeError>()),
    );
    expect(await state(), before);
  });

  test('a restore that is cancelled is undone when the cancel returns, and one '
      'that is past that is kept', () async {
    // Nothing is restored, and this does not cancel the next restore.
    expect(await SWB.cancelRestore(), isTrue);

    final before = await state();
    final backup = jsonDecode(jsonEncode(before)) as Map<String, dynamic>;
    (backup['prefs'] as Map)['currency'] = 'EUR';
    Future<(bool?, bool)> restoreAndCancel(_Cancelling ui) async {
      final restored = await SWB.restoreStackWalletJSON(
        jsonEncode(backup),
        ui,
        secrets,
        _NoShop(),
      );
      return (
        restored,
        await ui.cancelled!.timeout(const Duration(minutes: 1)),
      );
    }

    expect(await restoreAndCancel(_Cancelling()), (false, true));
    expect(await state(), before);

    expect(await restoreAndCancel(_Cancelling(late: true)), (true, false));
    expect(Prefs.instance.currency, 'EUR');
  });

  test('a restore does not start while another one is under way', () async {
    final backup = jsonEncode(await state());
    Future<bool?> restore() =>
        SWB.restoreStackWalletJSON(backup, null, secrets, _NoShop());
    final first = restore();
    await expectLater(restore(), throwsStateError);
    // The first one goes on, and a cancel reaches it.
    expect(await SWB.cancelRestore(), isTrue);
    expect(await first, isFalse);
  });

  testWidgets('the view of a restore closes once it is cancelled, stays when '
      'that comes too late, and starts none beside another', (tester) async {
    final layout = Util.layoutPlatform;
    addTearDown(() => Util.layoutPlatform = layout);
    Util.layoutPlatform = FakePlatform(operatingSystem: 'android');
    tester.view.physicalSize = const Size(1200, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final backup = jsonEncode(await tester.runAsync(state));
    final theme = StackTheme.fromJson(json: lightThemeJsonMap);
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          secureStoreProvider.overrideWithValue(secrets),
          pShopinBitService.overrideWithValue(_NoShop()),
          themeProvider.overrideWithProvider(StateProvider((_) => theme)),
        ],
        child: MaterialApp(
          theme: ThemeData(
            extensions: [StackColors.fromStackColorTheme(theme)],
          ),
          navigatorKey: navigator,
          initialRoute: StackBackupView.routeName,
          onGenerateRoute: (settings) => MaterialPageRoute<void>(
            settings: settings,
            builder: (_) => const SizedBox(),
          ),
        ),
      ),
    );

    Future<void> pumpUntil(bool Function() done) async {
      for (var i = 0; i < 4000 && !done(); i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(done(), isTrue);
    }

    final view = find.byType(StackRestoreProgressView);
    Future<void> show() async {
      unawaited(
        navigator.currentState!.push(
          MaterialPageRoute<void>(
            builder: (_) => StackRestoreProgressView(jsonString: backup),
          ),
        ),
      );
      // The restore starts here, and works on files: not on the test's clock.
      await tester.runAsync(tester.pump);
      await tester.pump(const Duration(seconds: 1));
    }

    for (final late in [false, true]) {
      await show();
      await tester.tap(find.text('Cancel restore process'));
      await tester.pump(const Duration(seconds: 1));
      // The restore ends while the user is asked.
      if (late) await pumpUntil(() => find.text('OK').evaluate().isNotEmpty);
      await tester.tap(find.text('Yes, cancel'));
      if (!late) {
        await pumpUntil(() => view.evaluate().isEmpty);
      } else {
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(find.textContaining('Cancelling restore'), findsNothing);
        expect(ModalRoute.of(tester.element(view))!.isCurrent, isTrue);
      }
    }
    navigator.currentState!.popUntil((route) => route.isFirst);
    await tester.pump(const Duration(seconds: 1));

    late final Future<bool?> other;
    await tester.runAsync(() async {
      other = SWB.restoreStackWalletJSON(backup, null, secrets, _NoShop());
    });
    await show();
    expect(
      find.text('Another backup is still being restored.'),
      findsOneWidget,
    );
    await tester.tap(find.text('OK'));
    await pumpUntil(() => view.evaluate().isEmpty);
    expect(await tester.runAsync(() => other), isTrue);
  });

  test('a wallet that its card restores again is listed', () async {
    final backup = await state();
    backup['wallets'] = [
      {
        'id': 'again',
        'name': 'Again',
        'coinName': 'banano',
        'mnemonic': '${'abandon ' * 23}art',
        'mnemonicPassphrase': '',
      },
    ];
    final ui = StackRestoringUIState();
    secrets.refusals = 1;
    expect(
      await SWB.restoreStackWalletJSON(
        jsonEncode(backup),
        ui,
        secrets,
        _NoShop(),
      ),
      isTrue,
    );
    final card = ui.getWalletRestoreState(ui.walletStateProviders.keys.single);
    expect(card.restoringState, StackRestoringStatus.failed);
    expect(service.wallets, isEmpty);
    expect(ui.loaded, isTrue);

    await card.restoreAgain!();
    expect(card.restoringState, StackRestoringStatus.success);
    expect(service.wallets.single.info.name, 'Again');
    await service.deleteWallet(service.wallets.single.info, secrets);
  });

  test('rollback removes a phrase saved before the wallet row', () async {
    final backup = await state();
    const id = 'partial';
    backup['wallets'] = [
      {
        'id': id,
        'name': 'Partial',
        'coinName': 'bitcoin',
        'mnemonic': '${'abandon ' * 11}about',
      },
      // Ends the import after creation of the first wallet failed.
      {'id': 'bad', 'name': 'Bad', 'coinName': 'bitcoin', 'mnemonic': 1},
    ];
    final phraseKey = Wallet.mnemonicKey(walletId: id);
    secrets.failingKey = Wallet.mnemonicPassphraseKey(walletId: id);
    var hadPhrase = false;
    secrets.beforeDelete = (key) async {
      if (key == phraseKey) hadPhrase = secrets.values.containsKey(key);
    };
    addTearDown(() {
      secrets.failingKey = null;
      secrets.beforeDelete = null;
    });
    await expectLater(
      SWB.restoreStackWalletJSON(jsonEncode(backup), null, secrets, _NoShop()),
      throwsA(isA<TypeError>()),
    );
    expect(hadPhrase, isTrue);
    expect(secrets.values, isNot(contains(phraseKey)));
    expect(Wallets.pendingDeletionIds, contains(id));
    expect(Wallets.pendingDeletionIds, isNot(contains('bad')));
  });

  test('an undone restore removes the wallets of all coins with their keys '
      'and records', () async {
    final isar = MainDB.instance.isar;
    const network = CryptoCurrencyNetwork.main;
    final kept = await isar.walletInfo.where().walletIdProperty().findAll();
    final before = PreRestoreState(await state());
    final added = {
      'bitcoin': Bitcoin(network),
      'frost': BitcoinFrost(network),
      'grin': Grin(network),
      'xelis': Xelis(network),
    };
    final keys = [
      for (final id in added.keys) ...[
        Wallet.mnemonicKey(walletId: id),
        Wallet.mnemonicPassphraseKey(walletId: id),
        Wallet.privateKeyKey(walletId: id),
      ],
      '{frost}_serializedFROSTKeys',
      GrinWallet.passwordKey('grin'),
    ];
    for (final key in keys) {
      secrets.values[key] = 'fixture';
    }
    for (final MapEntry(key: id, value: coin) in added.entries) {
      final info = WalletInfo.createNew(
        coin: coin,
        name: id,
        walletIdOverride: id,
      );
      before.addedWallets.add(info);
      await MainDB.instance.putWalletInfo(info);
    }
    await isar.writeTxn(() async {
      await isar.frostWalletInfo.put(
        FrostWalletInfo(
          walletId: 'frost',
          knownSalts: [],
          participants: ['a', 'b'],
          myName: 'a',
          threshold: 2,
        ),
      );
      await isar.transactionNotes.put(
        TransactionNote(walletId: 'bitcoin', txid: 'txid', value: 'note'),
      );
    });

    // The files of the Xelis wallet cannot be deleted now.
    await IOOverrides.runZoned(
      () => SWB.revertForTesting(before, secrets, _NoShop()),
      createDirectory: (path) => path.endsWith('xelis/xelis')
          ? _BusyDirectory()
          : Zone.root.run(() => Directory(path)),
    );
    expect(
      keys.where(secrets.values.containsKey),
      everyElement(startsWith('xelis')),
    );
    expect(
      (await isar.walletInfo.where().walletIdProperty().findAll()).toSet(),
      {...kept, 'xelis'},
    );
    expect(Wallets.pendingDeletionIds, contains('xelis'));
    expect(await isar.frostWalletInfo.count(), 0);
    expect(await isar.transactionNotes.count(), 0);
    await service.deleteWallet(
      (await isar.walletInfo.getByWalletId('xelis'))!,
      secrets,
    );
  });

  test('an undone restore removes its Zcash wallets with their files and keys, '
      'at the next start if they are busy', () async {
    final isar = MainDB.instance.isar;
    final coin = Zcash(CryptoCurrencyNetwork.main);
    final otherCoin = Zcash(CryptoCurrencyNetwork.test);
    final before = PreRestoreState(await state());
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
      if (id != 'kept') before.addedWallets.add(info);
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
