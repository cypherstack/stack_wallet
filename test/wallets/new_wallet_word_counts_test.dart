import 'dart:io';

import 'package:bip39/bip39.dart' as bip39;
import 'package:coinlib_flutter/coinlib_flutter.dart' as coinlib;
import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
import 'package:stackwallet/app_config.dart';
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/isar/models/block_explorer.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/v2/transaction_v2.dart';
import 'package:stackwallet/models/isar/models/contact_entry.dart';
import 'package:stackwallet/models/isar/models/isar_models.dart';
import 'package:stackwallet/models/isar/ordinal.dart';
import 'package:stackwallet/models/isar/stack_theme.dart';
import 'package:stackwallet/models/node_model.dart';
import 'package:stackwallet/services/node_service.dart';
import 'package:stackwallet/utilities/flutter_secure_storage_interface.dart';
import 'package:stackwallet/utilities/prefs.dart';
import 'package:stackwallet/utilities/stack_file_system.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/crypto_currency/intermediate/bip39_currency.dart';
import 'package:stackwallet/wallets/isar/models/frost_wallet_info.dart';
import 'package:stackwallet/wallets/isar/models/spark_coin.dart';
import 'package:stackwallet/wallets/isar/models/token_wallet_info.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info_meta.dart';
import 'package:stackwallet/wallets/isar/models/wallet_solana_token_info.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';

import '../support/isar_test_utils.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeSecureStorage storage;

  setUpAll(() async {
    await initializeTestIsar();
    await coinlib.loadCoinlib();
    // Grin creates native wallet files even during offline creation.
    final root = await Directory.systemTemp.createTemp('wallet-options-');
    addTearDown(() => root.delete(recursive: true));
    StackFileSystem.setDesktopOverrideDir(root.path);
  });
  setUp(() async {
    final dir = await Directory.systemTemp.createTemp('word_counts_');
    addTearDown(() => dir.delete(recursive: true));
    final isar = await Isar.open(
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
      name: 'word-counts',
      inspector: false,
    );
    addTearDown(isar.close);
    await MainDB.instance.initMainDB(mock: isar);
    storage = FakeSecureStorage();
  });

  Future<String?> create(
    CryptoCurrency coin,
    String mnemonic, {
    bool storePassphrase = true,
  }) async {
    final wallet = await Wallet.create(
      walletInfo: WalletInfo.createNew(coin: coin, name: coin.prettyName),
      mainDB: MainDB.instance,
      secureStorageInterface: storage,
      nodeService: _OfflineNodeService(secureStorageInterface: storage),
      prefs: Prefs.instance,
      mnemonic: mnemonic,
      mnemonicPassphrase: '',
    );
    if (!storePassphrase) {
      await storage.delete(
        key: Wallet.mnemonicPassphraseKey(walletId: wallet.walletId),
      );
    }
    await wallet.init();
    if (coin is Grin) addTearDown(wallet.exit);
    return (await wallet.getCurrentReceivingAddress())?.value;
  }

  // Every word count the create and restore screens offer has to give a
  // wallet with an address. A coin that cannot derive from a length it lists
  // fails here, not in front of a user.
  // Epic and MWC derive in their native libraries and open an epicbox
  // listener on init, so they are left to their own tests.
  for (final coin in AppConfig.coins.whereType<Bip39Currency>().where(
    (c) => c is! Epiccash && c is! Mimblewimblecoin,
  )) {
    for (final words in coin.possibleMnemonicLengths) {
      if (words < 12 || words > 24 || words % 3 != 0) continue;
      test('${coin.prettyName} ${coin.network.name} $words words', () async {
        final mnemonic = bip39.generateMnemonic(strength: words ~/ 3 * 32);
        expect(await create(coin, mnemonic), isNotNull);
      });
    }
  }

  // A wallet with no stored passphrase reads it back as "", so storing null
  // or "" gives the same keys.
  for (final coin in [
    Bitcoin(CryptoCurrencyNetwork.main),
    Ethereum(CryptoCurrencyNetwork.main),
    Solana(CryptoCurrencyNetwork.main),
    Stellar(CryptoCurrencyNetwork.main),
    Tezos(CryptoCurrencyNetwork.main),
    Cardano(CryptoCurrencyNetwork.main),
  ]) {
    test('${coin.prettyName}: no stored passphrase derives as ""', () async {
      final words = coin.possibleMnemonicLengths.first;
      final mnemonic = bip39.generateMnemonic(strength: words ~/ 3 * 32);
      final withEmpty = await create(coin, mnemonic);
      final withNone = await create(coin, mnemonic, storePassphrase: false);
      expect(withEmpty, isNotNull);
      expect(withNone, withEmpty);
    });
  }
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
