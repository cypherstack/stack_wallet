import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/utilities/address_utils.dart';
import 'package:stackwallet/utilities/payment_uri/payment_uri.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';

/// Bitcoin and Bitcoin SV payment requests.
void main() {
  const address = "1K6LZdwpKT5XkEZo2T2kW197aMXYbYMc4f";
  final bitcoin = Bitcoin(CryptoCurrencyNetwork.main);
  final bitcoinsv = Bitcoinsv(CryptoCurrencyNetwork.main);
  PaymentUriData? read(String uri) => PaymentUriFormat.read(uri);

  group("a request with sv is for Bitcoin SV", () {
    for (final uri in [
      "bitcoin:$address?sv",
      "bitcoin:$address?sv=",
      "bitcoin:$address?SV",
      "BITCOIN:$address?sv",
      "bitcoinsv:$address",
    ]) {
      test(uri, () {
        final request = read(uri);

        expect((request?.scheme, request?.address), ("bitcoinsv", address));
        expect(request?.hasAmount, isFalse);
      });
    }

    test("whatever the place of sv", () {
      for (final query in ["sv&amount=0.08", "amount=0.08&sv"]) {
        final request = read("bitcoin:$address?$query");

        expect(
          (request?.scheme, request?.amount),
          ("bitcoinsv", "0.08"),
          reason: query,
        );
      }
    });

    test("with a message", () {
      final request = read(
        "bitcoin:$address?sv&amount=0.08&message=Some%20kind%20of%20message%21",
      );

      expect(
        (request?.amount, request?.message),
        ("0.08", "Some kind of message!"),
      );
    });
  });

  group("a request without sv is for Bitcoin", () {
    for (final uri in [
      "bitcoin:$address",
      "bitcoin:$address?amount=0.08",
      "bitcoin:$address?message=sv",
      "bitcoin:$address?message=a%26sv",
    ]) {
      test(uri, () => expect(read(uri)?.scheme, "bitcoin"));
    }
  });

  test("the rules of BIP 21 hold for Bitcoin SV", () {
    for (final uri in [
      "bitcoin:?sv",
      "bitcoin:$address?sv&amount=1&amount=2",
      "bitcoin:$address?sv&amount=1,5",
      "bitcoin:$address?sv&req-unknown=1",
    ]) {
      expect(read(uri), isNull, reason: uri);
    }
  });

  group("a wallet", () {
    String? refusal(CryptoCurrency coin, String uri) {
      final read = AddressUtils.readPaymentRequest(coin, uri);
      expect(read.request == null, read.refusal != null, reason: uri);
      return read.refusal;
    }

    test("of Bitcoin SV takes only requests with sv", () {
      expect(refusal(bitcoinsv, "bitcoin:$address?sv&amount=1"), isNull);
      for (final uri in [
        "bitcoin:$address",
        "bitcoin:$address?amount=1",
        "bitcoin:?lightning=lnbc420bogusinvoice",
      ]) {
        expect(refusal(bitcoinsv, uri), isNotNull, reason: uri);
      }
      expect(
        refusal(bitcoinsv, "bitcoin:$address?amount=1"),
        "This payment request is for Bitcoin",
      );
    });

    test("of Bitcoin takes only requests without sv", () {
      expect(refusal(bitcoin, "bitcoin:$address?amount=1"), isNull);
      expect(
        refusal(bitcoin, "bitcoin:$address?sv&amount=1"),
        "This payment request is for Bitcoin SV",
      );
    });
  });

  group("a request is written", () {
    String build(CryptoCurrency coin, {String? amount, String? message}) =>
        AddressUtils.buildPaymentUriString(
          scheme: coin.uriScheme,
          address: address,
          amount: amount,
          message: message,
        );

    test("for Bitcoin SV with sv first", () {
      expect(
        build(bitcoinsv, amount: "0.08"),
        "bitcoin:$address?sv&amount=0.08",
      );
      expect(
        build(bitcoinsv, message: "Rent"),
        "bitcoin:$address?sv&message=Rent",
      );
      expect(
        build(bitcoinsv, amount: "0.08", message: "Rent & May"),
        "bitcoin:$address?sv&amount=0.08&message=Rent%20%26%20May",
      );
    });

    test("for a Bitcoin SV address alone as the bare address", () {
      expect(
        AddressUtils.buildUriString(bitcoinsv.uriScheme, address, {}),
        address,
      );
      expect(build(bitcoinsv, amount: "", message: ""), address);
    });

    test("for Bitcoin without sv", () {
      expect(
        AddressUtils.buildUriString(bitcoin.uriScheme, address, {}),
        "bitcoin:$address",
      );
      expect(build(bitcoin, amount: "0.08"), "bitcoin:$address?amount=0.08");
    });

    test("so that the same coin reads it back", () {
      const message = "a&sv=1 #?+%\u00fc b";
      for (final coin in [bitcoin, bitcoinsv]) {
        final request = AddressUtils.paymentRequestFor(
          coin,
          build(coin, amount: "1.5", message: message),
        );

        expect(
          (request?.address, request?.amount, request?.message),
          (address, "1.5", message),
          reason: coin.identifier,
        );
      }
    });
  });
}
