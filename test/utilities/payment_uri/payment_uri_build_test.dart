import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/utilities/payment_uri/payment_uri.dart';

void main() {
  const address = "bc1qu58svs9983e2vuyqh7gq7ratf8k5qehz5k0cn5";
  String build(String message) => const GenericUriFormat().buildPayment(
    "bitcoin",
    address,
    amount: "1.5",
    message: message,
  );

  test("a request writes a space as %20 and encodes separators", () {
    final uri = build("Rent & May+June=100% #2; ü");

    expect(
      uri,
      "bitcoin:$address?amount=1.5"
      "&message=Rent%20%26%20May%2BJune%3D100%25%20%232%3B%20%C3%BC",
    );
    expect(PaymentUriFormat.read(uri)?.message, "Rent & May+June=100% #2; ü");
  });

  test("a request leaves the characters a query allows as written", () {
    final uri = build("Hi, 5:30? a/b @c \$d (e)!*'~");

    expect(
      uri,
      "bitcoin:$address?amount=1.5&message=Hi,%205:30?%20a/b%20@c%20\$d%20(e)!*'~",
    );
    expect(PaymentUriFormat.read(uri)?.message, "Hi, 5:30? a/b @c \$d (e)!*'~");
  });
}
