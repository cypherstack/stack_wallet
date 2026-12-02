import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
import 'package:nanodart/nanodart.dart' show NanoMnemomics;
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/address.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/transaction.dart';
import 'package:stackwallet/pages/add_wallet_views/new_wallet_recovery_phrase_warning_view/new_wallet_recovery_phrase_warning_view.dart';
import 'package:stackwallet/services/node_service.dart';
import 'package:stackwallet/utilities/flutter_secure_storage_interface.dart';
import 'package:stackwallet/utilities/prefs.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';

import '../support/isar_test_utils.dart';

const _words12 =
    'abandon abandon abandon abandon abandon abandon '
    'abandon abandon abandon abandon abandon about';
const _words24 =
    'abandon abandon abandon abandon abandon abandon '
    'abandon abandon abandon abandon abandon abandon '
    'abandon abandon abandon abandon abandon abandon '
    'abandon abandon abandon abandon abandon art';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Isar isar;
  late FakeSecureStorage storage;

  setUpAll(initializeTestIsar);
  setUp(() async {
    final dir = await Directory.systemTemp.createTemp('nano_new_wallet_');
    addTearDown(() => dir.delete(recursive: true));
    isar = await Isar.open(
      [AddressSchema, TransactionSchema, WalletInfoSchema],
      directory: dir.path,
      name: 'nano-new-wallet',
      inspector: false,
    );
    addTearDown(() => isar.close());
    await MainDB.instance.initMainDB(mock: isar);
    storage = FakeSecureStorage();
  });

  Future<Wallet> create(
    CryptoCurrency coin,
    String mnemonic,
    String? passphrase,
  ) => Wallet.create(
    walletInfo: WalletInfo.createNew(coin: coin, name: coin.prettyName),
    mainDB: MainDB.instance,
    secureStorageInterface: storage,
    nodeService: NodeService(secureStorageInterface: storage),
    prefs: Prefs.instance,
    mnemonic: mnemonic,
    mnemonicPassphrase: passphrase,
  );

  // Nano, Banano and Tezos have no passphrase support but do reach the
  // advanced options screen. It used to hand Wallet.create a null passphrase.
  for (final (coin, words) in [
    (Nano(CryptoCurrencyNetwork.main), _words24),
    (Banano(CryptoCurrencyNetwork.main), _words24),
    (Tezos(CryptoCurrencyNetwork.main), _words24),
    (Tezos(CryptoCurrencyNetwork.main), _words12),
  ]) {
    final count = words.split(' ').length;
    test(
      'advanced create works for ${coin.prettyName} ($count words)',
      () async {
        final passphrase = newWalletMnemonicPassphrase(
          coin,
          'typed but unused',
        );
        expect(passphrase, '');
        final wallet = await create(coin, words, passphrase);
        await wallet.init();
        expect(await wallet.getCurrentReceivingAddress(), isNotNull);
      },
    );
  }

  test('passphrase coins keep what the user typed', () {
    final btc = Bitcoin(CryptoCurrencyNetwork.main);
    expect(newWalletMnemonicPassphrase(btc, 'hunter2'), 'hunter2');
    expect(newWalletMnemonicPassphrase(btc, null), '');
  });

  test('Nano based coins only offer 24 words', () {
    expect(Nano(CryptoCurrencyNetwork.main).possibleMnemonicLengths, [24]);
    expect(Banano(CryptoCurrencyNetwork.main).possibleMnemonicLengths, [24]);
  });

  test('default 24 word Nano wallet gets an address', () async {
    final wallet = await create(Nano(CryptoCurrencyNetwork.main), _words24, '');
    await wallet.init();
    final address = await wallet.getCurrentReceivingAddress();
    expect(address?.value, startsWith('nano_'));
  });

  // Why 12 words is off for Nano: init swallows the derivation error, so a
  // 12 word wallet would open with a seed and no receiving address.
  test('a 12 word Nano wallet cannot derive an address', () async {
    final wallet = await create(Nano(CryptoCurrencyNetwork.main), _words12, '');
    await wallet.init();
    expect(await wallet.getCurrentReceivingAddress(), isNull);
    expect(
      () => NanoMnemomics.mnemonicListToSeed(_words12.split(' ')),
      throwsA(
        predicate((e) => e.toString().contains('Expected a 24-word list')),
      ),
    );
  });
}
