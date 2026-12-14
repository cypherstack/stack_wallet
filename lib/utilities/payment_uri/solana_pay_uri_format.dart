part of 'payment_uri.dart';

/// Solana and its tokens, Solana Pay transfer requests:
/// https://solana.com/docs/tools/solana-pay/specification/version1-1
class SolanaPayUriFormat extends GenericUriFormat {
  const SolanaPayUriFormat();

  @override
  bool get namesTokens => true;

  @override
  PaymentUriData parse(String uri, {required bool allowMultipleRecipients}) {
    final parsed = Uri.parse(uri);
    // A transaction request gives a link to ask for the transaction to sign.
    final path = parsed.path.toLowerCase();
    if (path.startsWith("https:") || path.startsWith("https%3a")) {
      throw const PaymentUriRefusal(
        "This payment request asks a website for the transaction to sign, "
        "which this wallet cannot do",
      );
    }
    final values = parsed.queryParametersAll;
    // The keys the transfer must hold, by which the payee finds the payment:
    // each is 32 bytes in base58.
    final references = values["reference"] ?? const <String>[];
    for (final reference in references) {
      try {
        Ed25519HDPublicKey.fromBase58(reference);
      } catch (_) {
        throw FormatException("Invalid Solana Pay reference: $reference");
      }
    }
    // Each parameter this wallet reads is given at most once.
    for (final key in ["amount", "label", "message", "memo", "spl-token"]) {
      if ((values[key]?.length ?? 0) > 1) {
        throw FormatException("Parameter given more than once: $key");
      }
    }

    final request = super.parse(
      uri,
      allowMultipleRecipients: allowMultipleRecipients,
    );
    return PaymentUriData(
      scheme: request.scheme,
      recipients: request.recipients,
      message: request.message,
      paymentId: request.paymentId,
      additionalParams: request.additionalParams,
      // The mint of the token to pay, or none for SOL.
      token: values["spl-token"]?.single,
      references: references,
    );
  }

  @override
  String buildTokenPayment(
    String scheme,
    String address, {
    required PaymentUriToken token,
    String? amount,
  }) {
    final query = {
      if (amount != null && amount.isNotEmpty) "amount": amount,
      "spl-token": token.address,
    };
    return "$scheme:$address?${_query(query)}";
  }
}
