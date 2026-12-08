import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/app_config.dart';
import 'package:stackwallet/utilities/payment_uri/payment_uri.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';

import '../../wallets/support/zcash_test_coins.dart';

/// ZIP 321 requests, which the parser of the Zcash package reads.
void main() {
  listZcashCoins();
  const shielded =
      "u1qpatys4zruk99pg59gcscrt7y6akvl9vrhcfyhm9yxvxz7h87q6n8cgrzzpe9zru"
      "68uq39uhmlpp5uefxu0su5uqyqfe5zp3tycn0ecl";
  const transparent = "t1PKtYdJJHhc3Pxowmznkg7vdTwnhEsCvR4";
  // "Thank you" as base64url.
  const memo = "VGhhbmsgeW91";
  PaymentUriData? read(String uri, {bool multi = false}) =>
      PaymentUriFormat.read(uri, allowMultipleRecipients: multi);
  String? refusal(String uri, {bool multi = false}) =>
      PaymentUriFormat.readOrRefuse(
        uri,
        allowMultipleRecipients: multi,
      ).refusal;

  test("a payment gives its address, amount and memo", () {
    final request = read("zcash:$shielded?amount=1.5&memo=$memo");

    expect(request?.address, shielded);
    expect(request?.amount, "1.5");
    expect(request?.additionalParams["memo"], "Thank you");
  });

  // The library that reads ZIP 321 comes with the coin.
  test("an app without Zcash reads a request as any other", () {
    final coins = AppConfig.coins;
    AppConfig.coinsOverride = [...coins.where((coin) => coin is! Zcash)];
    addTearDown(() => AppConfig.coinsOverride = coins);
    expect(PaymentUriFormat.forScheme("zcash").runtimeType, GenericUriFormat);
    final request = read("zcash:$transparent?amount=1.5");
    expect(request?.address, transparent);
    expect(request?.amount, "1.5");
  });

  for (final (why, uri, multi, reason) in [
    (
      "a required parameter",
      "zcash:$shielded?amount=1&req-futurefeature=1",
      false,
      "This payment request needs \"futurefeature\", which this wallet does "
          "not support",
    ),
    (
      "a required parameter of its second payment",
      "zcash:?address=$shielded&address.1=$transparent&req-other.1=1",
      true,
      "This payment request needs \"other\", which this wallet does not "
          "support",
    ),
    (
      "several recipients where one is taken",
      "zcash:?address=$shielded&amount=1&address.1=$transparent&amount.1=2",
      false,
      "This payment request pays several recipients, which cannot be sent "
          "from here",
    ),
    (
      "a memo with several recipients",
      "zcash:?address=$shielded&memo=$memo&address.1=$transparent",
      true,
      "This payment request has a memo for one of several recipients, which "
          "this wallet cannot send",
    ),
    (
      "a memo that is not text",
      "zcash:$shielded?amount=2&memo=9g",
      false,
      "This payment request has a memo that is not text, which this wallet "
          "cannot send",
    ),
  ]) {
    test("a request with $why is refused", () {
      expect(read(uri, multi: multi), isNull);
      expect(refusal(uri, multi: multi), reason);
    });
  }

  for (final (why, uri) in [
    ("with a memo to a transparent address", "zcash:$transparent?memo=$memo"),
    (
      "with more than 512 bytes of memo",
      "zcash:$shielded?memo=${"QUFB" * 171}",
    ),
    ("with more than eight decimals", "zcash:$shielded?amount=0.000000001"),
    ("with a parameter given twice", "zcash:$shielded?amount=1&amount=2"),
  ]) {
    test("a request $why is invalid", () {
      expect(read(uri, multi: true), isNull, reason: uri);
      expect(refusal(uri, multi: true), isNull, reason: uri);
    });
  }
}
