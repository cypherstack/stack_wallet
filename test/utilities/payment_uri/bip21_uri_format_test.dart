import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/utilities/payment_uri/payment_uri.dart';

/// The examples of BIP 321, whose addresses are left invalid on purpose.
void main() {
  const address = "175tWpb8K1S7NmH4Zx6rewF9WQrcZv245W";
  PaymentUriData? read(String uri) => PaymentUriFormat.read(uri);

  group("a valid request", () {
    test("gives its amount, label and message", () {
      final request = read(
        "bitcoin:$address?amount=50&label=Luke-Jr"
        "&message=Donation%20for%20project%20xyz",
      );

      expect(request?.address, address);
      expect(request?.amount, "50");
      expect(request?.label, "Luke-Jr");
      expect(request?.message, "Donation for project xyz");
    });

    test("reads its parameter keys in any case", () {
      final request = read("bitcoin:$address?AMOUNT=20.3&Label=Luke-Jr");

      expect((request?.amount, request?.label), ("20.3", "Luke-Jr"));
    });

    test("in a QR code's upper case gives its address in lower case", () {
      const upper = "BC1QUFGY354J3KMVUCH987XE4S40836X3H0LG8F5NQ";
      final request = read("BITCOIN:$upper?AMOUNT=1");

      expect(request?.scheme, "bitcoin");
      expect(request?.address, upper.toLowerCase());
    });

    test("keeps a base58 address as written", () {
      expect(read("BITCOIN:$address")?.address, address);
    });

    for (final params in [
      "lightning=lnbc420bogusinvoice",
      "sp=sp1qsilentpayment",
      "somethingyoudontunderstand=50&somethingelseyoudontget=999",
      "pop=initiatingapp%3a",
      "other=1&other=2",
    ]) {
      test("pays its address and ignores $params", () {
        expect(read("bitcoin:$address?$params")?.address, address);
      });
    }

    test("reads a required parameter this wallet reads", () {
      final request = read(
        "bitcoin:$address?req-amount=1&REQ-message=Rent&req-label=Bob",
      );

      expect(request?.amount, "1");
      expect(request?.message, "Rent");
      expect(request?.label, "Bob");
    });

    test("keeps its address for a parameter named address", () {
      final request = read("bitcoin:$address?address=bc1qother&amount=1");

      expect(request?.address, address);
    });
  });

  group("a request is refused", () {
    for (final (why, uri) in [
      ("without an address", "bitcoin:?lightning=lnbc420bogusinvoice"),
      ("without an address", "bitcoin:?lno=lno1bogusoffer"),
      (
        "without an address",
        "bitcoin:?bc=bc1qufgy354j3kmvuch987xe4s40836x3h0lg8f5nq",
      ),
      ("without anything", "bitcoin:"),
      (
        "with required parameters it does not understand",
        "bitcoin:$address?req-somethingyoudontunderstand=50"
            "&req-somethingelseyoudontget=999",
      ),
      ("asking for a proof of payment", "bitcoin:$address?req-pop=app%3a"),
      ("with two labels", "bitcoin:$address?label=Luke-Jr&label=Matt"),
      ("with two amounts", "bitcoin:$address?amount=42&amount=10"),
      ("with the same amount twice", "bitcoin:$address?amount=42&amount=42"),
      ("with two amounts in two cases", "bitcoin:$address?amount=4&AMOUNT=4"),
      (
        "with an amount given and required",
        "bitcoin:$address?amount=4&req-amount=4",
      ),
      ("with two messages", "bitcoin:$address?message=a&message=b"),
      (
        "with an amount required and given under Monero's name",
        "bitcoin:$address?req-amount=1&tx_amount=2",
      ),
      (
        "with two messages under two names",
        "bitcoin:$address?message=a&tx_description=b",
      ),
      (
        "with two labels under two names",
        "bitcoin:$address?label=a&recipient_name=b",
      ),
      (
        "with two proof of payment URIs",
        "bitcoin:$address?pop=callback%3a&req-pop=callback%3a",
      ),
      ("with an amount in commas", "bitcoin:$address?amount=50,000.00"),
    ]) {
      test(why, () => expect(read(uri), isNull, reason: uri));
    }
  });

  test("the rules hold for the coins that took BIP 21", () {
    for (final scheme in ["litecoin", "dogecoin", "firo", "bitcoincash"]) {
      expect(read("$scheme:$address?amount=1&amount=2"), isNull);
      expect(read("$scheme:?amount=1"), isNull);
    }
  });
}
