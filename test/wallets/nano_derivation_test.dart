import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
import 'package:nanodart/nanodart.dart'
    show NanoAccountType, NanoAccounts, NanoKeys;
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/address.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/transaction.dart';
import 'package:stackwallet/services/node_service.dart';
import 'package:stackwallet/utilities/flutter_secure_storage_interface.dart';
import 'package:stackwallet/utilities/prefs.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/crypto_currency/intermediate/nano_currency.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';
import 'package:stackwallet/wallets/wallet/wallet_mixin_interfaces/nano_interface.dart';

import '../support/isar_test_utils.dart';

// Public test phrases. M1 and M2 are the docs.nano.org BIP39 vectors.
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

// First addresses other wallets give for these phrases, from running each
// wallet's own derivation code (2026-12-02).
// Legacy: Natrium, Nautilus "Import Standard", Nault "Nano Mnemonic", Cake
// with seed type Nano, Kalium, Banano Vault, bananojs.
// BIP39: Nault "BIP39 Mnemonic", Nautilus "Import HD", Cake default, Trust
// Wallet Core, Ledger Nano app (44'/165') and Ledger Banano app (44'/198').
const _vectors = <(String, String, NanoDerivation?, String)>[
  // phrase, passphrase, stored derivation (null = default), address
  (
    _m1,
    '',
    null,
    'nano_3msh5b7t9fsge5dna87xgj5pszhqzx4xbx4jj98k1uiq9s7qzipuxburz59w',
  ),
  (
    _m3,
    '',
    null,
    'nano_3i1aq1cchnmbn9x5rsbap8b15akfh7wj7pwskuzi7ahz8oq6cobd99d4r3b7',
  ),
  (
    _m2,
    '',
    null,
    'nano_16tfkg33dxndscjt3sdnzqjkdz4d5cxfmhbxf87zxycp8gtnzytqmcosi3zr',
  ),
  (
    _m4,
    '',
    null,
    'nano_1p6hocygi1pzjidi3hho3wn85qiw3ykapg7khu9b45dwf7momgqoytn1c1jz',
  ),
  (
    _m1,
    '',
    NanoDerivation.bip39,
    'nano_3yyipbgtnd7183k61nkh5mxnt9wpsfhto95mksdqj6s7p45mwj9osai7asad',
  ),
  (
    _m3,
    '',
    NanoDerivation.bip39,
    'nano_1ago7jdaipwf9jycz7fjn7s7sc7qz5gqdwrmqhham7fhfih1x9no74r15gwr',
  ),
  // docs.nano.org 24 word vector with a passphrase, which implies BIP39.
  (
    _m1,
    'some password',
    null,
    'nano_1pu7p5n3ghq1i1p4rhmek41f5add1uh34xpb94nkbxe8g4a6x1p69emk8y1d',
  ),
  (
    _m1,
    '',
    null,
    'ban_3msh5b7t9fsge5dna87xgj5pszhqzx4xbx4jj98k1uiq9s7qzipuxburz59w',
  ),
  (
    _m3,
    '',
    null,
    'ban_3i1aq1cchnmbn9x5rsbap8b15akfh7wj7pwskuzi7ahz8oq6cobd99d4r3b7',
  ),
  (
    _m2,
    '',
    null,
    'ban_37xku5omxyzwkag7oijhrjpjcdmg6sc3wkstdsr1sfzwa3dbki961w739ooj',
  ),
  (
    _m4,
    '',
    null,
    'ban_39me5prd6debfwo4kgns6g33rh73igd9bxxscpwgw8nng3ii5a7j68b56z8o',
  ),
  (
    _m1,
    '',
    NanoDerivation.bip39,
    'ban_3xbmmswt97hj1jwetehribtqkhnd3ii8bu3ytrc67u94dtqm8tacnneng9tw',
  ),
  (
    _m3,
    '',
    NanoDerivation.bip39,
    'ban_3ne7bamttotb1ifr9hdzsjfw1p43on5wenkj6b8994mojim7aryxpy94fth6',
  ),
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('rules', () {
    test('only 24 words without a passphrase default to legacy', () {
      for (final words in [12, 15, 18, 21, 24]) {
        expect(
          defaultNanoDerivation(wordCount: words, passphrase: ''),
          words == 24 ? NanoDerivation.legacy : NanoDerivation.bip39,
        );
        expect(
          defaultNanoDerivation(wordCount: words, passphrase: 'x'),
          NanoDerivation.bip39,
        );
      }
    });

    test('detection picks only when exactly one scheme was used', () {
      expect(
        pickNanoDerivation(legacyUsed: true, bip39Used: false),
        NanoDerivation.legacy,
      );
      expect(
        pickNanoDerivation(legacyUsed: false, bip39Used: true),
        NanoDerivation.bip39,
      );
      expect(pickNanoDerivation(legacyUsed: true, bip39Used: true), isNull);
      expect(pickNanoDerivation(legacyUsed: false, bip39Used: false), isNull);
    });

    test('node responses', () {
      expect(nanoAccountInfoIsOpen({'error': 'Account not found'}), isFalse);
      expect(
        nanoAccountInfoIsOpen({'frontier': 'ABC', 'balance': '0'}),
        isTrue,
      );
      expect(nanoReceivableHasBlocks({'blocks': ''}), isFalse);
      expect(nanoReceivableHasBlocks({'blocks': <String>[]}), isFalse);
      expect(
        nanoReceivableHasBlocks({
          'blocks': ['HASH'],
        }),
        isTrue,
      );
      expect(
        nanoReceivableHasBlocks({
          'blocks': {'HASH': '1'},
        }),
        isTrue,
      );
    });

    test('BIP39 normalizes the passphrase', () async {
      // "café" with é as one code point. NFKD splits it into e and U+0301,
      // which changes the seed. Expected key from Python's unicodedata,
      // hashlib and SLIP-0010; the old unnormalized seed gives
      // 9042CE6E1A377DDEBD8DA24FC329B73C752D56D042D56358EF75270B9F83079C.
      const expected =
          'AE23AE7C474DC702E88BC9EECB65399377BE6A686D8DAD90B820336D4ACC54A8';
      for (final passphrase in ['caf\u00e9', 'cafe\u0301']) {
        expect(
          await nanoBip39PrivateKey(
            mnemonic: _m1,
            passphrase: passphrase,
            coinType: 165,
          ),
          expected,
        );
      }
    });

    test('BIP39 key matches the docs.nano.org vector', () async {
      final key = await nanoBip39PrivateKey(
        mnemonic: _m1,
        passphrase: 'some password',
        coinType: 165,
      );
      expect(
        key,
        '3BE4FC2EF3F3B7374E6FC4FB6E7BB153F8A2998B3B3DAB50853EABE128024143',
      );
      final second = await nanoBip39PrivateKey(
        mnemonic: _m2,
        passphrase: '',
        coinType: 165,
        index: 2,
      );
      expect(
        NanoAccounts.createAccount(
          NanoAccountType.NANO,
          NanoKeys.createPublicKey(second),
        ),
        'nano_3z9drscninzf193671dtqwfo1n7riw14z5hayogi3jy8pqz143txaghe4gbk',
      );
    });
  });

  group('restore matches other wallets', () {
    late FakeSecureStorage storage;

    setUpAll(initializeTestIsar);
    setUp(() async {
      final dir = await Directory.systemTemp.createTemp('nano_derivation_');
      addTearDown(() => dir.delete(recursive: true));
      final isar = await Isar.open(
        [AddressSchema, TransactionSchema, WalletInfoSchema],
        directory: dir.path,
        name: 'nano-derivation',
        inspector: false,
      );
      addTearDown(isar.close);
      await MainDB.instance.initMainDB(mock: isar);
      storage = FakeSecureStorage();
    });

    for (final (phrase, passphrase, derivation, expected) in _vectors) {
      final NanoCurrency coin = expected.startsWith('ban_')
          ? Banano(CryptoCurrencyNetwork.main)
          : Nano(CryptoCurrencyNetwork.main);
      final words = phrase.split(' ').length;
      final how = derivation?.name ?? 'default';
      final pass = passphrase.isEmpty ? '' : ' with passphrase';
      test('${coin.ticker} $words words $how$pass: '
          '${expected.substring(0, 12)}', () async {
        final wallet = await Wallet.create(
          walletInfo: WalletInfo.createNew(coin: coin, name: 'restore'),
          mainDB: MainDB.instance,
          secureStorageInterface: storage,
          nodeService: NodeService(secureStorageInterface: storage),
          prefs: Prefs.instance,
          mnemonic: phrase,
          mnemonicPassphrase: passphrase,
        );
        final nano = wallet as NanoInterface;
        expect(
          await nano.hasAmbiguousNanoDerivation(),
          words == 24 && passphrase.isEmpty,
        );
        if (derivation != null) await nano.setNanoDerivation(derivation);
        await wallet.init();
        expect((await wallet.getCurrentReceivingAddress())!.value, expected);
        expect(
          await nano.nanoAddressFor(await nano.getNanoDerivation()),
          expected,
        );
      });
    }
  });
}
