part of 'payment_uri.dart';

/// Nano and Banano, whose `nano` and `ban` URIs give amounts in raw units:
/// `nano:<address>?amount=<raw>&label=<label>&message=<message>`. A link,
/// as the Nano standard asks for one, is written `nano://<address>?...`.
class NanoUriFormat extends GenericUriFormat {
  const NanoUriFormat();

  @override
  ({String address, Map<String, List<String>> values}) _readParts(
    String uri,
    Uri parsed,
  ) {
    final parts = super._readParts(uri, parsed);
    // A link puts the address where a URI's host is.
    return parsed.hasAuthority
        ? (address: parsed.host, values: parts.values)
        : parts;
  }

  @override
  List<PaymentUriRecipient> _readRecipients({
    required String scheme,
    required String address,
    required Map<String, String> params,
    required List<String>? amounts,
    required List<String>? labels,
    required bool allowMultipleRecipients,
  }) => [
    for (final recipient in super._readRecipients(
      scheme: scheme,
      address: address,
      params: params,
      amounts: amounts,
      labels: labels,
      allowMultipleRecipients: allowMultipleRecipients,
    ))
      _inRaw(recipient),
  ];

  /// A raw amount is a whole number; an amount with a decimal point is in
  /// whole coins, as older Stack Wallet versions wrote it.
  static PaymentUriRecipient _inRaw(PaymentUriRecipient recipient) {
    final amount = recipient.amount;
    if (amount == null || amount.contains(".")) {
      return recipient;
    }
    return PaymentUriRecipient(
      address: recipient.address,
      amountInBaseUnits: BigInt.parse(amount),
      label: recipient.label,
    );
  }

  /// The decimals of a raw unit, by scheme.
  static const _decimals = {"nano": 30, "ban": 29};

  @override
  String buildPayment(
    String scheme,
    String address, {
    String? amount,
    String? message,
    CryptoCurrencyNetwork network = CryptoCurrencyNetwork.main,
  }) {
    final decimals = _decimals[scheme.toLowerCase()];
    final raw = amount == null || amount.isEmpty || decimals == null
        ? null
        : Amount.tryParseCanonicalAmount(amount, fractionDigits: decimals)?.raw;
    return super.buildPayment(
      scheme,
      address,
      amount: raw?.toString() ?? amount,
      message: message,
    );
  }
}
