import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/wallet/impl/salvium_wallet.dart';
import 'package:stackwallet/wl_gen/interfaces/cs_salvium_interface.dart';

import '../support/wallet2_account_checks.dart';

class _OfflineWallet extends SalviumWallet {
  _OfflineWallet() : super(CryptoCurrencyNetwork.main);

  @override
  String get walletId => 'disposable-salvium';
}

// Run with the packaged Linux library on LD_LIBRARY_PATH and
// flutter test --dart-define=TEST_NATIVE_SALVIUM=true <this file>.
void main() {
  const enabled = bool.fromEnvironment('TEST_NATIVE_SALVIUM');

  test('Salvium validates keys independently of zero payment IDs', () {
    final coin = Salvium(CryptoCurrencyNetwork.main);
    // The public test keys from monero_stagenet_native_test.dart, encoded
    // with Salvium's integrated address prefix and an all-zero payment ID.
    const valid =
        'SaLvi5HQK6rBZkMDKfmDCvD6HKuLQcjVqYDHxDPH8KPq5nuzFgXVm6udnuyijLT8U'
        '7hyLre1mGym6hMw2k1788D45QENBwJzn9d111111Mwr95';
    const zeroSpend =
        'SaLvi5FkXTD111111111111111111111111111111111111111n2paRdnuyijLT8U'
        '7hyLre1mGym6hMw2k1788D45QENBwJzn9d111112mZcBY';
    const zeroView =
        'SaLvi5HQK6rBZkMDKfmDCvD6HKuLQcjVqYDHxDPH8KPq5nuzFfkTwXV1111111111'
        '1111111111111111111111111111111111111115h7Tvi';
    expect(valid.contains('111'), isTrue);
    expect(csSalvium.validateAddress(valid, 0), isTrue);
    expect(coin.validateAddress(valid), isTrue);
    expect(coin.validateAddress(zeroSpend), isFalse);
    expect(coin.validateAddress(zeroView), isFalse);
    expect(coin.validateAddress('x${valid.substring(1)}'), isFalse);
    expect(coin.validateAddress('$valid\x00'), isFalse);
  }, skip: !enabled);

  test(
    'Salvium keeps one native wallet and rotates only the selected account',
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
        seed: csSalvium.getSeed,
        close: csSalvium.close,
      );
    },
    skip: !enabled,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
