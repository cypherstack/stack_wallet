import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/utilities/payment_uri/payment_uri.dart';

void main() {
  const recipient = "mvines9iiHiQTysrwkJjGf2gb9Ex9jXJX8ns3qwf2kN";
  const mint = "EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v";
  PaymentUriData? read(String uri) => PaymentUriFormat.read(uri);

  test("a transfer request gives its token, amount, label, message and "
      "memo", () {
    final request = read(
      "solana:$recipient?amount=0.01&spl-token=$mint&label=Michael"
      "&message=Thanks%20for%20all%20the%20fish&memo=OrderId12345",
    );

    expect(request?.address, recipient);
    expect(request?.token, mint);
    expect(request?.amount, "0.01");
    expect(request?.label, "Michael");
    expect(request?.message, "Thanks for all the fish");
    expect(request?.additionalParams["memo"], "OrderId12345");
  });

  test("a transfer request without a token is for SOL", () {
    expect(read("solana:$recipient?amount=1")?.token, isNull);
  });

  for (final link in [
    "https://example.com/solana-pay",
    "https%3A%2F%2Fexample.com%2Fsolana-pay%3Forder%3D12345",
  ]) {
    test("a transaction request is refused: $link", () {
      expect(
        PaymentUriFormat.readOrRefuse("solana:$link").refusal,
        "This payment request asks a website for the transaction to sign, "
        "which this wallet cannot do",
      );
    });
  }

  for (final key in ["amount", "memo", "spl-token"]) {
    test("a request with two ${key}s is invalid", () {
      expect(read("solana:$recipient?$key=1&$key=2"), isNull);
    });
  }

  test("a request gives its references in their order", () {
    const first = "82ZJ7nbGpixjeDCmEhUcmwXYfvurzAgGdtSMuHnUgyny";
    const second = "9WzDXwBbmkg8ZTbNMqUxvQRAyrZzDsGYdLVL9zYtAWWM";
    final request = read(
      "solana:$recipient?amount=1&reference=$first&reference=$second",
    );

    expect(request?.references, [first, second]);
  });

  test("a request pays its address, not an address parameter", () {
    expect(
      read("solana:$recipient?amount=1&address=$mint")?.address,
      recipient,
    );
  });

  test("a request with a reference that is not 32 bytes is invalid", () {
    expect(read("solana:$recipient?amount=1&reference=abc"), isNull);
  });

  test("a request for a token is written with its mint", () {
    final uri = const SolanaPayUriFormat().buildTokenPayment(
      "solana",
      recipient,
      token: (address: mint, decimals: 6),
      amount: "0.01",
    );

    expect(uri, "solana:$recipient?amount=0.01&spl-token=$mint");
    final request = read(uri);
    expect((request?.token, request?.amount), (mint, "0.01"));
  });
}
