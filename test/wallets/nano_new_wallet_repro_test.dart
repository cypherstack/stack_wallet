import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
import 'package:nanodart/nanodart.dart' show NanoMnemomics;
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

const _words12 =
    'abandon abandon abandon abandon abandon abandon '
    'abandon abandon abandon abandon abandon about';
const _words24 =
    'abandon abandon abandon abandon abandon abandon '
    'abandon abandon abandon abandon abandon abandon '
    'abandon abandon abandon abandon abandon abandon '
    'abandon abandon abandon abandon abandon art';

// Reproduces the Nano/Banano "advanced" create failure on staging.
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

  // NewWalletRecoveryPhraseWarningView leaves mnemonicPassphrase null when
  // advanced options are set and the coin has no passphrase support, unless
  // it is Epic, MWC or Solana.
  for (final coin in [
    Nano(CryptoCurrencyNetwork.main),
    Banano(CryptoCurrencyNetwork.main),
    Tezos(CryptoCurrencyNetwork.main),
  ]) {
    test('advanced create passes a null passphrase for ${coin.prettyName}', () {
      expect(
        create(coin, _words24, null),
        throwsA(
          isA<TypeError>().having(
            (e) => e.toString(),
            'message',
            contains('Null check operator'),
          ),
        ),
      );
    });
  }

  test('default 24 word Nano wallet gets an address', () async {
    final wallet = await create(Nano(CryptoCurrencyNetwork.main), _words24, '');
    await wallet.init();
    final address = await wallet.getCurrentReceivingAddress();
    expect(address?.value, startsWith('nano_'));
  });

  test('12 word Nano wallet is created but has no address', () async {
    final wallet = await create(Nano(CryptoCurrencyNetwork.main), _words12, '');
    // init swallows the derivation error, so the user lands in a wallet
    // with a seed and no receiving address.
    await wallet.init();
    expect(await wallet.getCurrentReceivingAddress(), isNull);
    // Restore derives through the same call, so it fails outright.
    expect(
      () => NanoMnemomics.mnemonicListToSeed(_words12.split(' ')),
      throwsA(
        predicate((e) => e.toString().contains('Expected a 24-word list')),
      ),
    );
  });
}
