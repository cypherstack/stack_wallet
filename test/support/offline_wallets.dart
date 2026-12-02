import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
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
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/models/frost_wallet_info.dart';
import 'package:stackwallet/wallets/isar/models/spark_coin.dart';
import 'package:stackwallet/wallets/isar/models/token_wallet_info.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info_meta.dart';
import 'package:stackwallet/wallets/isar/models/wallet_solana_token_info.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';

/// Opens a throwaway MainDB for one test. Call from setUp.
Future<void> openTestMainDB(String name) async {
  final dir = await Directory.systemTemp.createTemp('${name}_');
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
    name: name,
    inspector: false,
  );
  addTearDown(isar.close);
  await MainDB.instance.initMainDB(mock: isar);
}

/// Creates a wallet from [info] without touching the network or Hive.
Future<Wallet> createOfflineWallet({
  required WalletInfo info,
  required SecureStorageInterface storage,
  required String mnemonic,
  String passphrase = '',
  bool init = true,
}) async {
  final wallet = await Wallet.create(
    walletInfo: info,
    mainDB: MainDB.instance,
    secureStorageInterface: storage,
    nodeService: OfflineNodeService(secureStorageInterface: storage),
    prefs: Prefs.instance,
    mnemonic: mnemonic,
    mnemonicPassphrase: passphrase,
  );
  if (init) await wallet.init();
  return wallet;
}

/// A wallet as Stack Wallet made it before the passphrase fix, or as a Stack
/// backup from then restores it: no bip39PassphraseNfkd entry.
WalletInfo oldStackWalletInfo(CryptoCurrency coin, {String name = 'old'}) =>
    WalletInfo(
      coinName: coin.identifier,
      walletId: 'old-${coin.identifier}-$name',
      name: name,
      mainAddressType: coin.defaultAddressType,
    );

/// Node lookups read Hive, which these tests do not open.
class OfflineNodeService extends NodeService {
  OfflineNodeService({required super.secureStorageInterface});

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
