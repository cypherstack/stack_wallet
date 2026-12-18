import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/utilities/payment_uri/payment_uri.dart';

/// With the forms of CIP-13.
void main() {
  const address =
      "addr1qxltwdqxzkemhcp4sxnyrp2n6t3sh6wsm4cqhs9fvrgdq8qkuhmzrps7xflzpw"
      "lwptuk8rxwpggd8syj23cmdwqqt5sq9t6rln";
  PaymentUriData? read(String uri) => PaymentUriFormat.read(uri);

  test("a payment gives its address and its amount in ADA", () {
    final request = read("web+cardano:$address?amount=1.5");

    expect(request?.scheme, "cardano");
    expect((request?.address, request?.amount), (address, "1.5"));
  });

  test("a payment without an amount gives its address", () {
    final request = read("web+cardano:$address");

    expect((request?.address, request?.hasAmount), (address, false));
  });

  test("a request of older Stack Wallet versions is read", () {
    final request = read("cardano:$address?amount=2&message=Rent");

    expect((request?.amount, request?.message), ("2", "Rent"));
  });

  test("a stake pool delegation is refused", () {
    const uri =
        "web+cardano://stake?c94e6fe1123bf111b77b57994bcd836af8ba2b3aa72cfcefbec2b3d2";
    expect(read(uri), isNull);
    expect(
      PaymentUriFormat.readOrRefuse(uri).refusal,
      "This request asks to delegate to a stake pool, which this wallet "
      "cannot do",
    );
  });

  for (final (why, uri) in [
    ("of a draft's form", "web+cardano://pay/v1/$address?l=1500000"),
    ("with two amounts", "web+cardano:$address?amount=1&amount=2"),
    ("with an amount in commas", "web+cardano:$address?amount=1,5"),
    ("without an address", "web+cardano:?amount=1"),
  ]) {
    test("a request $why is invalid", () {
      expect(read(uri), isNull, reason: uri);
      expect(PaymentUriFormat.readOrRefuse(uri).refusal, isNull, reason: uri);
    });
  }

  group("a request is written", () {
    test("as a CIP-13 payment, without a note", () {
      final uri = const Cip13UriFormat().buildPayment(
        "cardano",
        address,
        amount: "1.5",
        message: "Rent",
      );

      expect(uri, "web+cardano:$address?amount=1.5");
      expect(read(uri)?.amount, "1.5");
      expect(const Cip13UriFormat().writesMessage, isFalse);
    });

    test("for an address alone as the bare address", () {
      expect(const Cip13UriFormat().build("cardano", address, {}), address);
    });
  });
}
