import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/utilities/amount/amount_formatter.dart';
import 'package:stackwallet/utilities/amount/amount_unit.dart';
import 'package:stackwallet/utilities/send_failure_text.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_send.dart';

void main() {
  AmountFormatter formatter(CryptoCurrency coin) => AmountFormatter(
    unit: AmountUnit.normal,
    locale: 'en_US',
    coin: coin,
    maxDecimals: coin.fractionDigits,
  );

  test('a Zcash send says what failed in words, its amounts as the wallet '
      'shows them', () {
    final coin = Zcash(CryptoCurrencyNetwork.main);
    final text = sendFailureText(
      coin,
      const ZcashTooManyNotesException(
        notes: 60,
        maximum: 50,
        sendableZatoshis: 120000000,
      ),
      formatter(coin),
    );
    expect(text, contains('Send 1.20000000 ZEC first'));
    expect(text, isNot(contains('zatoshis')));
    expect(
      sendFailureText(
        coin,
        StateError('The Zcash node changed after preparation; prepare again'),
        formatter(coin),
      ),
      isNot(startsWith('Bad state')),
    );
  });

  test('the send of another coin shows its error as it is', () {
    final coin = Bitcoin(CryptoCurrencyNetwork.main);
    expect(
      sendFailureText(coin, StateError('no route'), formatter(coin)),
      'Bad state: no route',
    );
  });
}
