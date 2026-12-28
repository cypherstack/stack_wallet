import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/utilities/payment_uri/payment_uri.dart';

void main() {
  const nano =
      "nano_1ipx847tk8o46pwxt5qjdbncjqcbwcc1rrmqnkztrfjy5k7z4imsrata9est";
  const banano =
      "ban_1ka1ium4pfue3uxtntqsrib8mumxgazsjf58gidh1xeo5te3whsq8z476goo";
  PaymentUriData? read(String uri) => PaymentUriFormat.read(uri);

  test("an amount is in raw units", () {
    final request = read(
      "nano:$nano?amount=10000000000000000000000000000&label=Developer%20Fund",
    );

    expect(request?.address, nano);
    expect(request?.label, "Developer Fund");
    expect(
      request?.recipients.single.amountInBaseUnits,
      BigInt.parse("10000000000000000000000000000"),
    );
    expect(request?.amountFor(30)?.decimal.toString(), "0.01");
  });

  test("a Banano amount is in raw units", () {
    final request = read("ban:$banano?amount=100000000000000000000000000000");

    expect(request?.amountFor(29)?.decimal.toString(), "1");
  });

  test("an amount with a decimal point is in whole coins", () {
    final request = read("nano:$nano?amount=1.5&message=Rent");

    expect(request?.amount, "1.5");
    expect(request?.amountFor(30)?.decimal.toString(), "1.5");
    expect(request?.message, "Rent");
  });

  test("a link gives its address from where a URI's host is", () {
    final request = read("nano://$nano?amount=1000000000000000000000000");

    expect(request?.address, nano);
    expect(request?.amountFor(30)?.decimal.toString(), "0.000001");
  });

  test("a request is written in raw units", () {
    for (final (scheme, address, decimals) in [
      ("nano", nano, 30),
      ("ban", banano, 29),
    ]) {
      final uri = const NanoUriFormat().buildPayment(
        scheme,
        address,
        amount: "0.01",
        message: "Rent",
      );

      expect(
        uri,
        "$scheme:$address?amount=1${"0" * (decimals - 2)}&message=Rent",
      );
      expect(read(uri)?.amountFor(decimals)?.decimal.toString(), "0.01");
    }
  });
}
