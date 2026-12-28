import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/wallet/impl/wownero_wallet.dart';
import 'package:stackwallet/wl_gen/interfaces/cs_wownero_interface.dart';

import '../support/wallet2_account_checks.dart';

class _OfflineWallet extends WowneroWallet {
  _OfflineWallet() : super(CryptoCurrencyNetwork.main);

  @override
  String get walletId => 'disposable-wownero';
}

// Run with the packaged Linux library on LD_LIBRARY_PATH and
// flutter test --dart-define=TEST_NATIVE_WOWNERO=true <this file>.
void main() {
  const enabled = bool.fromEnvironment('TEST_NATIVE_WOWNERO');

  test('Wownero validates keys independently of zero payment IDs', () {
    final coin = Wownero(CryptoCurrencyNetwork.main);
    // The public test keys from monero_stagenet_native_test.dart, encoded
    // with Wownero's integrated address prefix and an all-zero payment ID.
    const valid =
        'So16AccWSQQHfxDBsT7KBnV9z9sLWzgv5TQj22dfySbEW5fBFQZsp3wKxz7Y1VUUo'
        '4YjXPzigwn1zEEKaXLtNcTg5f7vAnjmNMd1111A6GKv';
    const zeroSpend =
        'So15cSXkDLB111111111111111111111111111111111111G8HMo12DKxz7Y1VUUo'
        '4YjXPzigwn1zEEKaXLtNcTg5f7vAnjmNMd1117QFWBX';
    const zeroView =
        'So16AccWSQQHfxDBsT7KBnV9z9sLWzgv5TQj22dfySbEW5ev88D5p2j1111111111'
        '1111111111111111111111111111111111111589YZJ';
    expect(valid.contains('111'), isTrue);
    expect(csWownero.validateAddress(valid, 0), isTrue);
    expect(coin.validateAddress(valid), isTrue);
    expect(coin.validateAddress(zeroSpend), isFalse);
    expect(coin.validateAddress(zeroView), isFalse);
    expect(coin.validateAddress('x${valid.substring(1)}'), isFalse);
    expect(coin.validateAddress('$valid\x00'), isFalse);
  }, skip: !enabled);

  test(
    'Wownero keeps one native wallet and rotates only the selected account',
    () async {
      final wallet = _OfflineWallet();
      await checkWallet2Accounts(
        wallet,
        create: (path) => wallet.getCreatedWallet(
          path: path,
          password: '',
          wordCount: wallet.cryptoCurrency.defaultSeedPhraseLength,
          seedOffset: '',
        ),
        reopen: (path) => wallet.loadWallet(path: path, password: ''),
        restore: (path, mnemonic) => wallet.getRestoredWallet(
          path: path,
          password: '',
          mnemonic: mnemonic,
          seedOffset: '',
        ),
        seed: csWownero.getSeed,
        close: csWownero.close,
      );
    },
    skip: !enabled,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
