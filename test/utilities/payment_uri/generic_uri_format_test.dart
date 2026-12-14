import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/utilities/address_utils.dart';
import 'package:stackwallet/utilities/payment_uri/payment_uri.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';

void main() {
  PaymentUriData? read(String uri) => PaymentUriFormat.read(uri);

  group("a request of a scheme without a spec", () {
    for (final query in [
      "amount=1&amount=2",
      "amount=1&AMOUNT=2",
      "amount=1&tx_amount=2",
      "message=a&tx_description=b",
    ]) {
      test("is invalid with $query", () {
        expect(read("ripple:rAddress?$query"), isNull);
      });
    }

    test("may give a parameter it does not read twice", () {
      expect(read("ripple:rAddress?x=1&x=2&amount=1")?.amount, "1");
    });
  });

  for (final link in [
    "http://esAddr1@epicbox.epic.tech",
    "https://esAddr1@epicbox.epic.tech/",
    "mailto:esAddr1@epicbox.epic.tech",
    "https://link.metamask.io/asset?assetId=x",
  ]) {
    test("a link is no payment request: $link", () {
      expect(read(link), isNull);
    });
  }

  group("the address a text gives", () {
    final epic = Epiccash(CryptoCurrencyNetwork.main);

    for (final link in [
      "http://esAddr1@epicbox.epic.tech",
      "https://esAddr1@epicbox.epic.tech/",
      "mailto:esAddr1@epicbox.epic.tech",
    ]) {
      test("for Epic Cash leaves out the link of $link", () {
        expect(
          AddressUtils.addressIn(link, coin: epic).address,
          "esAddr1@epicbox.epic.tech",
        );
      });
    }

    test("is that of a payment request for the coin", () {
      final read = AddressUtils.addressIn(
        "bitcoin:bc1qu58svs9983e2vuyqh7gq7ratf8k5qehz5k0cn5?amount=1\nnote",
        coin: Bitcoin(CryptoCurrencyNetwork.main),
      );

      expect(read.address, "bc1qu58svs9983e2vuyqh7gq7ratf8k5qehz5k0cn5");
      expect(read.request?.amount, "1");
    });

    test("is the first line for a request for another coin", () {
      const request = "litecoin:ltc1qg42tkwuuxefutzxezdkdel39gfstuap288mfea";
      final read = AddressUtils.addressIn(
        "$request\nnote",
        coin: Bitcoin(CryptoCurrencyNetwork.main),
      );

      expect((read.address, read.request), (request, null));
    });

    test("is that of a request for any coin without one", () {
      final read = AddressUtils.addressIn("ripple:rAddress?dt=5");

      expect((read.address, read.request?.memo), ("rAddress", "5"));
    });
  });
}
