import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/app_config.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';

/// Lists every Zcash network in [AppConfig.coins] for the tests of the calling
/// file, so that a [WalletInfo] can name one. An app config lists mainnet at
/// most, and never regtest.
void listZcashCoins() {
  setUpAll(() {
    AppConfig.coinsOverride = [
      ...AppConfig.coins.where((coin) => coin is! Zcash),
      Zcash(CryptoCurrencyNetwork.main),
      Zcash(CryptoCurrencyNetwork.test),
      Zcash.regtest(),
    ];
  });
  tearDownAll(() => AppConfig.coinsOverride = null);
}
