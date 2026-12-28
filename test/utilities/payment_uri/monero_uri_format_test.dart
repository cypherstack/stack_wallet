import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/utilities/payment_uri/payment_uri.dart';

void main() {
  const address =
      "46BeWrHpwXmHDpDEUmZBWZfoQpdc6HaERCNmx1pEYL2rAcuwufPN9rXHHtyUA4QVy66q"
      "eFQkn6sfK8aHYjA3jk3o1Bv16em";
  const other =
      "888tNkZrPN6JsEgekjMnABU4TBzc2Dt29EPAvkRxbANsAnjyPbb3iQ1YBRk1UXcdRsiK"
      "c9dhwMVgN5S9cQUiyoogDavup3H";
  PaymentUriData? read(String uri, {bool multi = false}) =>
      PaymentUriFormat.read(uri, allowMultipleRecipients: multi);

  for (final scheme in ["monero", "wownero", "salvium"]) {
    group("a $scheme request", () {
      test("gives its amount, name and description", () {
        final request = read(
          "$scheme:$address?tx_amount=239.39014&recipient_name=Ada"
          "&tx_description=donation%20for%20xyz",
        );

        expect(request?.address, address);
        expect(request?.amount, "239.39014");
        expect(request?.label, "Ada");
        expect(request?.message, "donation for xyz");
      });

      test("gives a description after a # without a query", () {
        final request = read("$scheme:$address#donation%20for%20xyz");

        expect(request?.address, address);
        expect(request?.message, "donation for xyz");
      });

      test("lists a value per recipient", () {
        final request = read(
          "$scheme:$address;$other?tx_amount=1;2&recipient_name=Ada;Bob",
          multi: true,
        );

        expect(request?.recipients.map((e) => (e.address, e.amount, e.label)), [
          (address, "1", "Ada"),
          (other, "2", "Bob"),
        ]);
      });

      test("pays its address, not an address parameter", () {
        expect(
          read("$scheme:$address?tx_amount=1&ADDRESS=$other")?.address,
          address,
        );
      });

      test("ignores a parameter it does not know", () {
        expect(read("$scheme:$address?tx_amount=1&unknown=x")?.amount, "1");
      });

      for (final (why, query) in [
        ("with a payment ID", "tx_payment_id=${"ab" * 32}"),
        ("with a payment ID in upper case", "TX_PAYMENT_ID=${"ab" * 32}"),
        ("with a parameter given twice", "tx_amount=1&tx_amount=1"),
        (
          "with a parameter given twice in two cases",
          "tx_amount=1&TX_AMOUNT=1",
        ),
        ("with a parameter given under two names", "tx_amount=1&amount=2"),
      ]) {
        test("is refused $why", () {
          expect(read("$scheme:$address?$query"), isNull);
        });
      }
    });
  }

  test("a Salvium request of older Stack Wallet versions gives its amount", () {
    final request = read("salvium:$address?amount=1.5&message=Rent");

    expect((request?.amount, request?.message), ("1.5", "Rent"));
  });

  for (final scheme in ["monero", "wownero", "salvium"]) {
    test("a $scheme request is written with Monero's parameters", () {
      final uri = PaymentUriFormat.forScheme(scheme)
          .buildPayment(scheme, address, amount: "1.5", message: "Rent May");

      expect(uri, "$scheme:$address?tx_amount=1.5&tx_description=Rent%20May");
      final request = read(uri);
      expect((request?.amount, request?.message), ("1.5", "Rent May"));
    });
  }
}
