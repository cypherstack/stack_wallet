import 'dart:io';

import 'package:bip39/bip39.dart' as bip39;
import 'package:coinlib_flutter/coinlib_flutter.dart' as coinlib;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
import 'package:platform/platform.dart' as platform;
import 'package:stackwallet/app_config.dart';
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/isar/models/block_explorer.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/v2/transaction_v2.dart';
import 'package:stackwallet/models/isar/models/contact_entry.dart';
import 'package:stackwallet/models/isar/models/isar_models.dart';
import 'package:stackwallet/models/isar/ordinal.dart';
import 'package:stackwallet/models/isar/stack_theme.dart';
import 'package:stackwallet/models/node_model.dart';
import 'package:stackwallet/pages/add_wallet_views/name_your_wallet_view/name_your_wallet_view.dart';
import 'package:stackwallet/pages/add_wallet_views/new_wallet_options/new_wallet_options_view.dart';
import 'package:stackwallet/pages/add_wallet_views/new_wallet_recovery_phrase_view/new_wallet_recovery_phrase_view.dart';
import 'package:stackwallet/pages/add_wallet_views/new_wallet_recovery_phrase_warning_view/new_wallet_recovery_phrase_warning_view.dart';
import 'package:stackwallet/providers/global/node_service_provider.dart';
import 'package:stackwallet/providers/global/prefs_provider.dart';
import 'package:stackwallet/providers/global/secure_store_provider.dart';
import 'package:stackwallet/services/node_service.dart';
import 'package:stackwallet/themes/stack_colors.dart';
import 'package:stackwallet/themes/theme_providers.dart';
import 'package:stackwallet/utilities/enums/add_wallet_type_enum.dart';
import 'package:stackwallet/utilities/enums/sync_type_enum.dart';
import 'package:stackwallet/utilities/flutter_secure_storage_interface.dart';
import 'package:stackwallet/utilities/prefs.dart';
import 'package:stackwallet/utilities/stack_file_system.dart';
import 'package:stackwallet/utilities/util.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/crypto_currency/intermediate/bip39_currency.dart';
import 'package:stackwallet/wallets/isar/models/frost_wallet_info.dart';
import 'package:stackwallet/wallets/isar/models/spark_coin.dart';
import 'package:stackwallet/wallets/isar/models/token_wallet_info.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info_meta.dart';
import 'package:stackwallet/wallets/isar/models/wallet_solana_token_info.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';
import 'package:tuple/tuple.dart';

import '../../sample_data/theme_json.dart';
import '../../support/isar_test_utils.dart';

// The create flow leaves the passphrase null for a coin without passphrase
// support unless that coin is listed in NewWalletRecoveryPhraseWarningView,
// so an unlisted coin that reaches the options screen crashes on Advanced.
// This walks every coin that reaches it, so a new one fails here first.
void main() {
  setUpAll(() async {
    await initializeTestIsar();
    await coinlib.loadCoinlib();
    // Grin creates native wallet files even during offline creation.
    final root = await Directory.systemTemp.createTemp('wallet-options-');
    addTearDown(() => root.delete(recursive: true));
    StackFileSystem.setDesktopOverrideDir(root.path);
  });

  Future<void> openWalletDb(WidgetTester tester) async {
    await tester.runAsync(() async {
      final dir = await Directory.systemTemp.createTemp('options-gate-');
      addTearDown(() => dir.delete(recursive: true));
      final db = await Isar.open(
        [
          TransactionSchema,
          TransactionNoteSchema,
          UTXOSchema,
          AddressSchema,
          AddressLabelSchema,
          EthContractSchema,
          SolContractSchema,
          TransactionBlockExplorerSchema,
          StackThemeSchema,
          ContactEntrySchema,
          OrdinalSchema,
          WalletInfoSchema,
          TransactionV2Schema,
          SparkCoinSchema,
          WalletInfoMetaSchema,
          TokenWalletInfoSchema,
          FrostWalletInfoSchema,
          WalletSolanaTokenInfoSchema,
        ],
        directory: dir.path,
        inspector: false,
      );
      addTearDown(() async {
        if (db.isOpen) await db.close();
      });
      await MainDB.instance.initMainDB(mock: db);
    });
  }

  // Walk the actual screens as well as exercising each coin below. The
  // recovery warning must get the options from this wallet, never a prior one.
  for (final advanced in [false, true]) {
    final mode = advanced ? 'Advanced' : 'Default';
    testWidgets('desktop wallet name passes $mode options to the warning', (
      tester,
    ) async {
      final originalPlatform = Util.layoutPlatform;
      Util.layoutPlatform = platform.FakePlatform(operatingSystem: 'linux');
      addTearDown(() => Util.layoutPlatform = originalPlatform);
      await tester.binding.setSurfaceSize(const Size(1200, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await openWalletDb(tester);

      final coin = Bitcoin(CryptoCurrencyNetwork.main);
      final theme = StackTheme.fromJson(json: lightThemeJsonMap);
      final container = ProviderContainer(
        overrides: [themeProvider.overrideWithValue(StateController(theme))],
      );
      addTearDown(container.dispose);
      container.read(pNewWalletOptions.notifier).state = (
        mnemonicPassphrase: 'previous wallet',
        mnemonicWordsCount: 24,
        convertToViewOnly: false,
        convertToViewOnlySpark: false,
      );
      final args = Tuple2('Test wallet', coin);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: ThemeData(
              extensions: [StackColors.fromStackColorTheme(theme)],
            ),
            routes: {
              NewWalletOptionsView.routeName: (context) {
                expect(ModalRoute.of(context)!.settings.arguments, args);
                return NewWalletOptionsView(walletName: args.item1, coin: coin);
              },
              NewWalletRecoveryPhraseWarningView.routeName: (context) {
                expect(ModalRoute.of(context)!.settings.arguments, args);
                return const Scaffold(body: Text('Recovery warning'));
              },
            },
            home: NameYourWalletView(
              coin: coin,
              addWalletType: AddWalletType.New,
            ),
          ),
        ),
      );
      // The name screen looks up existing names in Isar. Pump its asynchronous
      // read to completion before teardown leaves the widget test's fake clock.
      final db = MainDB.instance.isar;
      final closing = db.close();
      final elapsed = Stopwatch()..start();
      while (db.isOpen && elapsed.elapsed < const Duration(seconds: 10)) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      expect(db.isOpen, isFalse, reason: "Name lookup did not finish");
      await closing;
      await tester.enterText(find.byType(TextField), args.item1);
      await tester.pump();
      await tester.tap(find.text('Next'));
      await tester.pumpAndSettle();
      expect(find.byType(NewWalletOptionsView), findsOneWidget);
      expect(container.read(pNewWalletOptions), isNull);
      if (advanced) {
        await tester.tap(find.text('Default'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Advanced').last);
        await tester.pumpAndSettle();
        await tester.tap(find.text('12 word seed'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('24 word seed').last);
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const Key('mnemonicPassphraseFieldKey1')),
          'new passphrase',
        );
        await tester.pump();
      }
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();
      expect(find.text('Recovery warning'), findsOneWidget);
      final options = container.read(pNewWalletOptions);
      if (advanced) {
        expect(options?.mnemonicWordsCount, 24);
        expect(options?.mnemonicPassphrase, 'new passphrase');
      } else {
        expect(options, isNull);
      }
    });
  }

  final cases = <(CryptoCurrency, bool, int)>[
    for (final coin in AppConfig.coins.whereType<Bip39Currency>().where(
      // Epic and MWC open an epicbox connection on init.
      (c) => c is! Epiccash && c is! Mimblewimblecoin,
    ))
      if (NewWalletOptionsView.isShownFor(coin))
        for (final words in coin.possibleMnemonicLengths) (coin, true, words)
      else
        (coin, false, coin.defaultSeedPhraseLength),
  ];

  for (final (coin, advanced, words) in cases) {
    final mode = advanced ? 'Advanced $words words' : 'Default';
    testWidgets('${coin.prettyName} ${coin.network.name} $mode', (
      tester,
    ) async {
      final originalPlatform = Util.layoutPlatform;
      Util.layoutPlatform = platform.FakePlatform(operatingSystem: 'android');
      addTearDown(() => Util.layoutPlatform = originalPlatform);
      await tester.binding.setSurfaceSize(const Size(420, 920));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await openWalletDb(tester);

      final storage = FakeSecureStorage();
      Object? recoveryArguments;
      final errorDialog = find.text('Create Wallet Error');
      final theme = StackTheme.fromJson(json: lightThemeJsonMap);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            secureStoreProvider.overrideWithValue(storage),
            themeProvider.overrideWithValue(StateController(theme)),
            prefsChangeNotifierProvider.overrideWithValue(_TestPrefs()),
            nodeServiceChangeNotifierProvider.overrideWithValue(
              _OfflineNodeService(secureStorageInterface: storage),
            ),
            if (advanced)
              pNewWalletOptions.overrideWithValue(
                StateController((
                  mnemonicPassphrase: '',
                  mnemonicWordsCount: words,
                  convertToViewOnly: false,
                  convertToViewOnlySpark: false,
                )),
              ),
          ],
          child: MaterialApp(
            theme: ThemeData(
              extensions: [StackColors.fromStackColorTheme(theme)],
            ),
            routes: {
              NewWalletRecoveryPhraseView.routeName: (context) {
                recoveryArguments = ModalRoute.of(context)!.settings.arguments;
                return const Scaffold();
              },
            },
            home: NewWalletRecoveryPhraseWarningView(
              coin: coin,
              walletName: 'test wallet',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byType(Checkbox));
      await tester.pump();
      // Wallet creation uses real Isar I/O. Let it progress between frames.
      await tester.runAsync(
        () => tester.tap(find.text('View recovery phrase')),
      );
      final elapsed = Stopwatch()..start();
      while (recoveryArguments == null &&
          errorDialog.evaluate().isEmpty &&
          elapsed.elapsed < const Duration(seconds: 10)) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 16));
      }

      expect(errorDialog, findsNothing);
      expect(
        recoveryArguments,
        isA<Tuple2<Wallet<CryptoCurrency>, List<String>>>(),
      );
      await tester.pumpAndSettle();
      final result =
          recoveryArguments as Tuple2<Wallet<CryptoCurrency>, List<String>>;
      if (coin is Grin) addTearDown(result.item1.exit);
      expect(result.item2.length, words);
      expect(bip39.validateMnemonic(result.item2.join(' ')), isTrue);
      final address = result.item1.info.cachedReceivingAddress;
      expect(address, isNotEmpty);
      expect(coin.validateAddress(address), isTrue);
    });
  }
}

class _TestPrefs extends ChangeNotifier implements Prefs {
  @override
  bool get useTor => false;
  @override
  bool get torKillSwitch => false;
  @override
  SyncingType get syncType => SyncingType.allWalletsOnStartup;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

// Node lookups read Hive, which these tests do not open.
class _OfflineNodeService extends NodeService {
  _OfflineNodeService({required super.secureStorageInterface});

  @override
  List<NodeModel> get nodes => const [];

  @override
  List<NodeModel> getNodesFor(CryptoCurrency coin) => [
    coin.defaultNode(isPrimary: true),
  ];

  @override
  NodeModel getPrimaryNodeFor({required CryptoCurrency currency}) =>
      currency.defaultNode(isPrimary: true);
}
