import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/app_config.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';

/// Lists every Zcash network in [AppConfig.coins] for the tests of the calling
/// file, so that a [WalletInfo] can name one. An app config lists mainnet at
/// most, and never regtest.
void listZcashCoins({int? saplingActivationHeight}) {
  setUpAll(() => setZcashCoins(saplingActivationHeight));
  tearDownAll(() => AppConfig.coinsOverride = null);
}

/// As [listZcashCoins], with mainnet's Sapling pool from
/// [saplingActivationHeight] on: a wallet test runs on a short chain.
void setZcashCoins(int? saplingActivationHeight) => AppConfig.coinsOverride = [
  ...AppConfig.coins.where((coin) => coin is! Zcash),
  Zcash(
    CryptoCurrencyNetwork.main,
    saplingActivationHeight: saplingActivationHeight,
  ),
  Zcash(CryptoCurrencyNetwork.test),
  Zcash.regtest(),
];
