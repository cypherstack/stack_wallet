import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/address.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/transaction.dart';
import 'package:stackwallet/services/node_service.dart';
import 'package:stackwallet/utilities/flutter_secure_storage_interface.dart';
import 'package:stackwallet/utilities/prefs.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';

import '../support/isar_test_utils.dart';

const _m1 =
    'edge defense waste choose enrich upon flee junk siren film clown finish '
    'luggage leader kid quick brick print evidence swap drill paddle truly '
    'occur';
const _m2 =
    'company public remove bread fashion tortoise ahead shrimp onion prefer '
    'waste blade';
const _m3 =
    'abandon abandon abandon abandon abandon abandon abandon abandon abandon '
    'abandon abandon abandon abandon abandon abandon abandon abandon abandon '
    'abandon abandon abandon abandon abandon art';
const _m4 =
    'abandon abandon abandon abandon abandon abandon abandon abandon abandon '
    'abandon abandon about';

// Index 0 addresses other wallets give for the same phrase, from running
// their own derivation code.
// 24 words, legacy: Natrium, Nautilus "Import Standard", Nault "Nano
// Mnemonic", Cake with seed type "Nano", Kalium, Banano Vault, bananojs.
// 12 words, BIP39: Nault "BIP39 Mnemonic", Nautilus "Import HD", Cake
// default, Trust Wallet Core, Ledger Nano app (44'/165') and Ledger Banano
// app (44'/198').
const _vectors = [
  (_m1, 'nano_3msh5b7t9fsge5dna87xgj5pszhqzx4xbx4jj98k1uiq9s7qzipuxburz59w'),
  (_m3, 'nano_3i1aq1cchnmbn9x5rsbap8b15akfh7wj7pwskuzi7ahz8oq6cobd99d4r3b7'),
  (_m2, 'nano_16tfkg33dxndscjt3sdnzqjkdz4d5cxfmhbxf87zxycp8gtnzytqmcosi3zr'),
  (_m4, 'nano_1p6hocygi1pzjidi3hho3wn85qiw3ykapg7khu9b45dwf7momgqoytn1c1jz'),
  (_m1, 'ban_3msh5b7t9fsge5dna87xgj5pszhqzx4xbx4jj98k1uiq9s7qzipuxburz59w'),
  (_m3, 'ban_3i1aq1cchnmbn9x5rsbap8b15akfh7wj7pwskuzi7ahz8oq6cobd99d4r3b7'),
  (_m2, 'ban_37xku5omxyzwkag7oijhrjpjcdmg6sc3wkstdsr1sfzwa3dbki961w739ooj'),
  (_m4, 'ban_39me5prd6debfwo4kgns6g33rh73igd9bxxscpwgw8nng3ii5a7j68b56z8o'),
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeSecureStorage storage;

  setUpAll(initializeTestIsar);
  setUp(() async {
    final dir = await Directory.systemTemp.createTemp('nano_cross_wallet_');
    addTearDown(() => dir.delete(recursive: true));
    final isar = await Isar.open(
      [AddressSchema, TransactionSchema, WalletInfoSchema],
      directory: dir.path,
      name: 'nano-cross-wallet',
      inspector: false,
    );
    addTearDown(isar.close);
    await MainDB.instance.initMainDB(mock: isar);
    storage = FakeSecureStorage();
  });

  for (final (phrase, expected) in _vectors) {
    final coin = expected.startsWith('ban_')
        ? Banano(CryptoCurrencyNetwork.main)
        : Nano(CryptoCurrencyNetwork.main);
    final words = phrase.split(' ').length;
    test('$words word ${coin.ticker} restore matches other wallets: '
        '${expected.substring(0, 12)}', () async {
      final wallet = await Wallet.create(
        walletInfo: WalletInfo.createNew(coin: coin, name: 'restore'),
        mainDB: MainDB.instance,
        secureStorageInterface: storage,
        nodeService: NodeService(secureStorageInterface: storage),
        prefs: Prefs.instance,
        mnemonic: phrase,
        mnemonicPassphrase: '',
      );
      await wallet.init();
      expect((await wallet.getCurrentReceivingAddress())!.value, expected);
    });
  }
}
