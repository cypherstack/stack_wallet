import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/utilities/payment_uri/payment_uri.dart';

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
}
