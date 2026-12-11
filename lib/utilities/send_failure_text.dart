import '../wallets/crypto_currency/crypto_currency.dart';
import '../wallets/wallet/intermediate/zcash_send.dart';
import 'amount/amount.dart';
import 'amount/amount_formatter.dart';

/// What a send of [coin] that failed with [error] tells the user. A Zcash
/// error is put in words, its amounts as [formatter] writes the wallet's;
/// the error of any other coin is shown as it is.
String sendFailureText(
  CryptoCurrency coin,
  Object error,
  AmountFormatter formatter,
) => coin is Zcash
    ? zcashErrorText(
        error,
        (zatoshis) => formatter.format(
          Amount(
            rawValue: BigInt.from(zatoshis),
            fractionDigits: coin.fractionDigits,
          ),
        ),
      )
    : error.toString();
