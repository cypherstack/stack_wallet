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
import 'package:stackwallet/pages/add_wallet_views/new_wallet_options/new_wallet_options_view.dart';
import 'package:stackwallet/pages/add_wallet_views/new_wallet_recovery_phrase_view/new_wallet_recovery_phrase_view.dart';
import 'package:stackwallet/pages/add_wallet_views/new_wallet_recovery_phrase_warning_view/new_wallet_recovery_phrase_warning_view.dart';
import 'package:stackwallet/providers/global/node_service_provider.dart';
import 'package:stackwallet/providers/global/prefs_provider.dart';
import 'package:stackwallet/providers/global/secure_store_provider.dart';
import 'package:stackwallet/services/node_service.dart';
import 'package:stackwallet/themes/stack_colors.dart';
import 'package:stackwallet/themes/theme_providers.dart';
import 'package:stackwallet/utilities/flutter_secure_storage_interface.dart';
import 'package:stackwallet/utilities/prefs.dart';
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
  });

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
        addTearDown(db.close);
        await MainDB.instance.initMainDB(mock: db);
      });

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
