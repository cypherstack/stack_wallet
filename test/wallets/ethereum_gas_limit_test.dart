import "package:flutter_test/flutter_test.dart";
import "package:stackwallet/utilities/eth_commons.dart";

void main() {
  test("a plain payment to an account in use keeps 21,000", () {
    expect(gasLimitFromEstimate(BigInt.from(21000)), 21000);
  });

  test("a payment that creates the recipient's account gets a margin", () {
    expect(gasLimitFromEstimate(BigInt.from(204600)), 245520);
  });

  test("a custom limit can raise the estimate but not go below it", () {
    final estimate = BigInt.from(204600);

    expect(gasLimitFromEstimate(estimate, custom: 21000), 245520);
    expect(gasLimitFromEstimate(estimate, custom: 300000), 300000);
  });

  test("a token transfer keeps at least the token minimum", () {
    int limit(int estimate) => gasLimitFromEstimate(
      BigInt.from(estimate),
      minimum: kEthereumTokenMinGasLimit,
    );

    expect(limit(46000), kEthereumTokenMinGasLimit);
    expect(limit(152225), 182670);
  });
}
