import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/utilities/payment_uri/payment_uri.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';

/// With the examples of SEP-0007.
void main() {
  const destination =
      "GCALNQQBXAPZ2WIRSDDBMSTAKCUH5SG6U76YBFLQLIXJTF7FE5AX7AOO";
  const pay = "web+stellar:pay?destination=$destination";
  PaymentUriData? read(String uri) => PaymentUriFormat.read(uri);
  String? refusal(String uri) => PaymentUriFormat.readOrRefuse(uri).refusal;

  test("a payment gives its destination, amount, memo and message", () {
    final request = read(
      "$pay&amount=120.1234567&memo=skdjfasf&memo_type=MEMO_TEXT"
      "&msg=pay%20me%20with%20lumens",
    );

    expect(request?.scheme, "stellar");
    expect(request?.address, destination);
    expect(request?.amount, "120.1234567");
    expect(request?.additionalParams["memo"], "skdjfasf");
    expect(request?.message, "pay me with lumens");
    expect(request?.network, CryptoCurrencyNetwork.main);
  });

  test("a payment on the test network names it", () {
    final request = read(
      "$pay&network_passphrase=Test%20SDF%20Network%20%3B%20September%202015",
    );

    expect(request?.network, CryptoCurrencyNetwork.test);
  });

  test("a memo without a type is text", () {
    expect(read("$pay&memo=abc")?.additionalParams["memo"], "abc");
  });

  test("a memo of type text as Stellar's wallet SDK writes it is read", () {
    expect(
      read("$pay&memo=abc&memo_type=text")?.additionalParams["memo"],
      "abc",
    );
    expect(
      PaymentUriFormat.readOrRefuse("$pay&memo=1&memo_type=id").refusal,
      "This payment request needs a memo of type ID, which this wallet "
      "cannot send",
    );
  });

  test("a request of older Stack Wallet versions is read", () {
    final request = read("stellar:$destination?amount=1&memo=abc");

    expect((request?.address, request?.amount), (destination, "1"));
    expect(request?.additionalParams["memo"], "abc");
  });

  for (final (why, uri, reason) in [
    (
      "another asset",
      "$pay&amount=120.123&asset_code=USD&asset_issuer=GCRCUE2C5TBNIPYHMEP7NK"
          "5RWTT2WBSZ75CMARH7GDOHDDCQH3XANFOB&memo=hasysda987fs"
          "&memo_type=MEMO_TEXT",
      "This payment request is for USD, not XLM",
    ),
    (
      "a memo of type ID",
      "$pay&memo=123&memo_type=MEMO_ID",
      "This payment request needs a memo of type ID, which this wallet "
          "cannot send",
    ),
    (
      "a callback",
      "$pay&callback=url%3Ahttps%3A%2F%2FsomeSigningService.com%2Fa",
      "This payment request asks for the signed payment to be sent to a "
          "website, which this wallet cannot do",
    ),
    (
      "a transaction to sign",
      "web+stellar:tx?xdr=AAAA",
      "This payment request asks to sign a transaction, which this wallet "
          "cannot do",
    ),
    (
      "an unknown network",
      "$pay&network_passphrase=Other",
      "This payment request is for another network",
    ),
    (
      "a signature",
      "$pay&amount=120.1234567&memo=skdjfasf&memo_type=MEMO_TEXT"
          "&msg=pay%20me%20with%20lumens&origin_domain=someDomain.com"
          "&signature=tbsLtlK%2FfouvRWk2UWFP47yHYeI1g1NEC%2FfEQvuXG6V8P%2BbeLx"
          "plYbOVtTk1g94Wp97cHZ3pVJy%2FtZNYobl3Cw%3D%3D",
      "This payment request is signed by its website, which this wallet "
          "cannot check",
    ),
    (
      "an origin without a signature",
      "$pay&origin_domain=someDomain.com",
      "This payment request is signed by its website, which this wallet "
          "cannot check",
    ),
  ]) {
    test("a request for $why is refused", () {
      expect(read(uri), isNull);
      expect(refusal(uri), reason);
    });
  }

  for (final (why, uri) in [
    ("without a destination", "web+stellar:pay?amount=1"),
    ("with two amounts", "$pay&amount=1&amount=2"),
    ("of an unknown operation", "web+stellar:other?destination=$destination"),
  ]) {
    test("a request $why is invalid", () {
      expect(read(uri), isNull, reason: uri);
      expect(refusal(uri), isNull, reason: uri);
    });
  }

  group("a request is written", () {
    test("with a long message cut between characters", () {
      // The cut at 300 UTF-16 code units falls inside the emoji.
      final message = "${"a" * 299}\u{1F600}${"b" * 10}";
      final uri = const Sep7UriFormat().buildPayment(
        "stellar",
        destination,
        message: message,
      );

      expect(read(uri)?.message, "${"a" * 299}\u{1F600}");
    });

    test("as a SEP-0007 payment", () {
      final uri = const Sep7UriFormat().buildPayment(
        "stellar",
        destination,
        amount: "120.5",
        message: "pay me",
      );

      expect(uri, "$pay&amount=120.5&msg=pay%20me");
      final request = read(uri);
      expect((request?.address, request?.amount), (destination, "120.5"));
      expect(request?.message, "pay me");
    });

    test("for an account alone as the bare account", () {
      expect(
        const Sep7UriFormat().build("stellar", destination, {}),
        destination,
      );
    });

    test("with its message cut to the 300 characters SEP-0007 allows", () {
      final uri = const Sep7UriFormat().buildPayment(
        "stellar",
        destination,
        message: "m" * 301,
      );

      expect(read(uri)?.message, "m" * 300);
    });

    test("on the test network, naming it", () {
      final uri = const Sep7UriFormat().buildPayment(
        "stellar",
        destination,
        amount: "1",
        network: CryptoCurrencyNetwork.test,
      );

      expect(
        uri,
        "$pay&amount=1"
        "&network_passphrase=Test%20SDF%20Network%20%3B%20September%202015",
      );
      expect(read(uri)?.network, CryptoCurrencyNetwork.test);
    });
  });
}
