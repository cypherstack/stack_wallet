import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/app_config.dart';
import 'package:stackwallet/utilities/payment_uri/payment_uri.dart';

void main() {
  test("every coin of the app has the format of its scheme", () {
    for (final coin in AppConfig.coins) {
      expect(
        PaymentUriFormat.forScheme(coin.uriScheme).runtimeType,
        isNot(GenericUriFormat),
        reason: coin.identifier,
      );
    }
  });

  test("a scheme is found whatever its case", () {
    expect(PaymentUriFormat.forScheme("BITCOIN"), isA<Bip21UriFormat>());
  });
}
