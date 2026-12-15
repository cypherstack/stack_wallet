import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/utilities/payment_uri/payment_uri.dart';

/// With the examples of EIP-681.
void main() {
  const address = "0xfb6916095ca1df60bb79Ce92ce3ea74c37c5d359";
  const unicorn = "0x89205a3a3b2a69de6dbf7f01ed13b2108b2c43e7";
  const payee = "0x8e23ee67d1332ad560396262c48ffbb01f93d052";
  PaymentUriData? read(String uri) => PaymentUriFormat.read(uri);
  String? refusal(String uri) => PaymentUriFormat.readOrRefuse(uri).refusal;

  test("a request for ether gives its value in wei", () {
    final request = read("ethereum:$address?value=2.014e18");

    expect(request?.address, address);
    expect(request?.token, isNull);
    expect(
      request?.recipients.single.amountInBaseUnits,
      BigInt.parse("2014000000000000000"),
    );
    expect(request?.amountFor(18)?.decimal.toString(), "2.014");
  });

  test("a token transfer pays its address parameter in base units", () {
    final request = read("ethereum:$unicorn/transfer?address=$payee&uint256=1");

    expect(request?.address, payee);
    expect(request?.token, unicorn);
    expect(request?.recipients.single.amountInBaseUnits, BigInt.one);
  });

  for (final (form, uri) in [
    ("pay- prefix", "ethereum:pay-$address?value=1e18"),
    ("chain of the main network", "ethereum:$address@1?value=1e18"),
    ("plain number", "ethereum:$address?value=1000000000000000000"),
    ("number with decimals", "ethereum:$address?value=1.000e18"),
    ("number without a whole part", "ethereum:$address?value=.1e19"),
    ("number with trailing zeros", "ethereum:$address?value=10.0e17"),
  ]) {
    test("a request with a $form is read", () {
      expect(
        read(uri)?.recipients.single.amountInBaseUnits,
        BigInt.parse("1000000000000000000"),
        reason: uri,
      );
    });
  }

  test(
    "a request of older Stack Wallet versions gives its amount in ether",
    () {
      final request = read("ethereum:$address?amount=1.5&message=Rent");

      expect((request?.amount, request?.message), ("1.5", "Rent"));
    },
  );

  test("a request for the largest uint256 is read", () {
    final max = (BigInt.one << 256) - BigInt.one;

    expect(
      read("ethereum:$address?value=$max")?.recipients.single.amountInBaseUnits,
      max,
    );
  });

  test("a request without an amount gives its address", () {
    final request = read("ethereum:$address");

    expect((request?.address, request?.hasAmount), (address, false));
  });

  for (final (why, uri, reason) in [
    (
      "another network",
      "ethereum:$address@137?value=1e18",
      "This payment request is for another network (chain ID 137)",
    ),
    (
      "a function other than a transfer",
      "ethereum:$unicorn/approve?address=$payee&uint256=1",
      "This payment request calls \"approve\", which this wallet cannot do",
    ),
  ]) {
    test("a request for $why is refused", () {
      expect(read(uri), isNull);
      expect(refusal(uri), reason);
    });
  }

  for (final (why, uri) in [
    ("an amount that is not an integer", "ethereum:$address?value=1.5"),
    ("a negative amount", "ethereum:$address?value=-1e18"),
    ("two amounts", "ethereum:$address?value=1e18&amount=1"),
    ("a value given twice", "ethereum:$address?value=1&value=1"),
    ("a transfer without a payee", "ethereum:$unicorn/transfer?uint256=1"),
    ("no address", "ethereum:?value=1"),
    ("an amount above uint256", "ethereum:$address?value=${BigInt.one << 256}"),
    ("an exponent above uint256", "ethereum:$address?value=1e78"),
    ("an exponent too large to compute", "ethereum:$address?value=1e999999999"),
    (
      "an exponent beyond any integer",
      "ethereum:$address?value=1e99999999999999999999",
    ),
    (
      "a token amount above uint256",
      "ethereum:$unicorn/transfer?address=$payee&uint256=2e77",
    ),
  ]) {
    test("a request with $why is invalid", () {
      expect(read(uri), isNull, reason: uri);
      expect(refusal(uri), isNull, reason: uri);
    });
  }

  group("a request is written", () {
    const usdt = (
      address: "0xdac17f958d2ee523a2206206994597c13d831ec7",
      decimals: 6,
    );

    test("for ether with its value in wei, without a note", () {
      final uri = const Eip681UriFormat().buildPayment(
        "ethereum",
        address,
        amount: "1.5",
        message: "Rent",
      );

      expect(uri, "ethereum:$address?value=1.5e18");
      expect(read(uri)?.amountFor(18)?.decimal.toString(), "1.5");
      expect(const Eip681UriFormat().writesMessage, isFalse);
    });

    test("for an address alone as the address", () {
      expect(
        const Eip681UriFormat().build("ethereum", address, {}),
        "ethereum:$address",
      );
    });

    test("for a token as a transfer of its base units", () {
      final uri = const Eip681UriFormat().buildTokenPayment(
        "ethereum",
        address,
        token: usdt,
        amount: "2.5",
      );

      expect(
        uri,
        "ethereum:${usdt.address}/transfer?address=$address&uint256=2.5e6",
      );
      final request = read(uri);
      expect((request?.address, request?.token), (address, usdt.address));
      expect(request?.amountFor(6)?.decimal.toString(), "2.5");
    });

    test("for a token without an amount, naming the token and payee", () {
      expect(
        const Eip681UriFormat().buildTokenPayment(
          "ethereum",
          address,
          token: usdt,
        ),
        "ethereum:${usdt.address}/transfer?address=$address",
      );
    });
  });
}
