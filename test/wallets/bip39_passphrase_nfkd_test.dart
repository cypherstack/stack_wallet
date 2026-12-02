import 'dart:convert';

import 'package:coinlib_flutter/coinlib_flutter.dart' as coinlib;
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/utilities/bip39_passphrase.dart';
import 'package:stackwallet/utilities/extensions/extensions.dart';
import 'package:stackwallet/utilities/flutter_secure_storage_interface.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/wallet/intermediate/bip39_hd_wallet.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';

import '../support/isar_test_utils.dart';
import '../support/offline_wallets.dart';

const _mnemonic =
    'abandon abandon abandon abandon abandon abandon abandon abandon abandon '
    'abandon abandon about';

// Full width ＴＲＥＺＯＲ. NFKD folds it to TREZOR, so the standard seed is the
// official BIP39 test vector's.
const _fullWidth = 'ＴＲＥＺＯＲ';
// "café" with é as one code point, and the same word in NFKD.
const _cafeNfc = 'café';
const _cafeNfkd = 'café';

// BIP32 master private keys, from Python: python-mnemonic's to_seed for the
// standard seed, hashlib.pbkdf2_hmac on the passphrase as typed for the old
// Stack Wallet seed, then HMAC-SHA512 with "Bitcoin seed".
const _masters = {
  (_fullWidth, true):
      'cbedc75b0d6412c85c79bc13875112ef912fd1e756631b5a00330866f22ff184',
  (_fullWidth, false):
      'a75bdc7c4cb705525e44bb0862cd516cf4f980baa19ac6b15c121b7d88300ad5',
  (_cafeNfc, true):
      '75fe0275dc5c31be30b0e50e445c641cc4a4f453896b392a3b8b7e6f101fa932',
  (_cafeNfc, false):
      '8c2d61ed09eefde874cb678710d0d251e2037c2ecaf818e2f85c348c1bf35ab8',
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('bip39SeedPassphrase', () {
    test('normalizes only when asked', () {
      expect(bip39SeedPassphrase(_cafeNfc, nfkd: true), _cafeNfkd);
      expect(bip39SeedPassphrase(_cafeNfc, nfkd: false), _cafeNfc);
      expect(bip39SeedPassphrase(_fullWidth, nfkd: true), 'TREZOR');
    });

    test('ASCII and empty passphrases are the same either way', () {
      for (final p in ['', 'TREZOR', 'correct horse 123 !@#']) {
        expect(bip39PassphraseChangesUnderNfkd(p), isFalse, reason: p);
      }
      for (final p in [_cafeNfc, _fullWidth, 'ﬁ', '①']) {
        expect(bip39PassphraseChangesUnderNfkd(p), isTrue, reason: p);
      }
      // Already decomposed text has nothing to change.
      expect(bip39PassphraseChangesUnderNfkd(_cafeNfkd), isFalse);
    });
  });

  group('WalletInfo', () {
    final coin = Bitcoin(CryptoCurrencyNetwork.main);

    test('new wallets derive the standard way', () {
      expect(
        WalletInfo.createNew(coin: coin, name: 'n').usesNfkdBip39Passphrase,
        isTrue,
      );
    });

    test('createNew keeps other data and an explicit choice', () {
      final info = WalletInfo.createNew(
        coin: coin,
        name: 'n',
        otherDataJsonString: jsonEncode({
          WalletInfoKeys.bip39PassphraseNfkd: false,
          WalletInfoKeys.enableLegacyAddresses: true,
        }),
      );
      expect(info.usesNfkdBip39Passphrase, isFalse);
      expect(info.otherData[WalletInfoKeys.enableLegacyAddresses], isTrue);
    });

    test('wallets and backups without the entry keep the old derivation', () {
      expect(oldStackWalletInfo(coin).usesNfkdBip39Passphrase, isFalse);
    });
  });

  group('wallets', () {
    late FakeSecureStorage storage;

    setUpAll(() async {
      await initializeTestIsar();
      await coinlib.loadCoinlib();
    });
    setUp(() async {
      await openTestMainDB('nfkd');
      storage = FakeSecureStorage();
    });

    Future<Wallet> make(
      CryptoCurrency coin,
      String passphrase, {
      required bool standard,
      String name = 'w',
    }) => createOfflineWallet(
      info: standard
          ? WalletInfo.createNew(coin: coin, name: name)
          : oldStackWalletInfo(coin, name: name),
      storage: storage,
      mnemonic: _mnemonic,
      passphrase: passphrase,
    );

    for (final MapEntry(key: (passphrase, standard), value: master)
        in _masters.entries) {
      final label = passphrase == _fullWidth ? 'full width' : 'café';
      test('Bitcoin root key, $label, '
          '${standard ? 'standard' : 'old Stack'}', () async {
        final wallet = await make(
          Bitcoin(CryptoCurrencyNetwork.main),
          passphrase,
          standard: standard,
        ) as Bip39HDWallet;
        expect((await wallet.getRootHDNode()).privateKey.data.toHex, master);
      });
    }

    // The old derivation hashed the passphrase as typed, so a standard
    // wallet must match an old one given the passphrase already in NFKD.
    for (final coin in [
      Bitcoin(CryptoCurrencyNetwork.main),
      Litecoin(CryptoCurrencyNetwork.main),
      Firo(CryptoCurrencyNetwork.main),
      Ethereum(CryptoCurrencyNetwork.main),
    ]) {
      test('${coin.prettyName} addresses follow the derivation', () async {
        Future<String> address(String p, {required bool standard}) async =>
            (await (await make(
              coin,
              p,
              standard: standard,
              name: '$p$standard',
            )).getCurrentReceivingAddress())!.value;

        final standard = await address(_cafeNfc, standard: true);
        expect(await address(_cafeNfkd, standard: false), standard);
        expect(await address(_cafeNfc, standard: false), isNot(standard));
      });
    }
  });
}
