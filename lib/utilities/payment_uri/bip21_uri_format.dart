part of 'payment_uri.dart';

/// BIP 21, replaced by BIP 321, and the coins that took it with their own
/// scheme: https://github.com/bitcoin/bips/blob/master/bip-0321.mediawiki
class Bip21UriFormat extends GenericUriFormat {
  const Bip21UriFormat();

  /// Parameters a request may give once. BIP 321 names `label`, `message` and
  /// `pop`, and its examples `amount`; the others are read as one value.
  static const _single = {..._recognizedParams, "pop"};

  /// The parameters a request may require, as `req-amount`: those this wallet
  /// reads, as Firo-QT does.
  static const _readRequired = {"amount", "label", "message", "op_return"};

  /// The payment instructions BIP 321 names, which a request may give in
  /// place of its address.
  static const _paymentInstructions = {
    "lightning",
    "lno",
    "pay",
    "sp",
    "bc",
    "tb",
  };

  /// An address of the bech32 alphabet in a QR code's upper case.
  static final _upperCaseBech32 = RegExp(r"^[A-Z0-9]+1[02-9AC-HJ-NP-Z]+$");

  @override
  ({String address, Map<String, List<String>> values}) _readParts(
    String uri,
    Uri parsed,
  ) {
    // Parameter keys are case-insensitive.
    final values = <String, List<String>>{};
    for (final MapEntry(key: name, value: keyValues)
        in parsed.queryParametersAll.entries) {
      var key = name.toLowerCase();
      // A required parameter this wallet does not read makes the request
      // invalid; one it reads is read as the parameter.
      if (key.startsWith("req-")) {
        key = key.substring(4);
        if (key == "pop") {
          throw const PaymentUriRefusal(
            "This payment request asks for a proof of payment, which this "
            "wallet cannot give",
          );
        }
        if (!_readRequired.contains(key)) {
          throw PaymentUriRefusal(
            "This payment request needs \"$key\", which this wallet does not "
            "support",
          );
        }
      }
      // An older name is the parameter it stands for: given with it, the
      // parameter is given twice.
      values
          .putIfAbsent(GenericUriFormat._aliases[key] ?? key, () => [])
          .addAll(keyValues);
    }
    for (final MapEntry(:key, value: keyValues) in values.entries) {
      if (keyValues.length > 1 && _single.contains(key)) {
        throw FormatException("Parameter given more than once: $key");
      }
    }
    final address = parsed.path;
    if (address.trim().isEmpty) {
      // BIP 321 leaves the address out of a request paid by other means,
      // which this wallet does not support.
      if (values.keys.any(_paymentInstructions.contains)) {
        throw const PaymentUriRefusal(
          "This payment request has no address: it is paid by means this "
          "wallet does not support, such as Lightning",
        );
      }
      throw const FormatException("Payment URI without an address");
    }
    return (
      address: _upperCaseBech32.hasMatch(address)
          ? address.toLowerCase()
          : address,
      values: values,
    );
  }
}

/// BIP 21 with the `bitcoin` scheme, which Bitcoin and Bitcoin SV share. A
/// Bitcoin SV request has an `sv` parameter, as in the examples of BIP 272:
/// https://github.com/moneybutton/bips/blob/master/bip-0272.mediawiki
///
/// It is read as a request of the scheme `bitcoinsv`, that of the coin.
class BitcoinUriFormat extends Bip21UriFormat {
  const BitcoinUriFormat();

  @override
  String _schemeOf(Uri uri) =>
      uri.queryParametersAll.keys.any((e) => e.toLowerCase() == "sv")
      ? "bitcoinsv"
      : super._schemeOf(uri);

  /// A Bitcoin SV address alone is written bare, which any Bitcoin SV wallet
  /// reads.
  @override
  String build(String scheme, String address, Map<String, String> params) {
    if (scheme != "bitcoinsv") {
      return super.build(scheme, address, params);
    }
    final query = _query(_filterParams(params));
    return query.isEmpty ? address : "bitcoin:$address?sv&$query";
  }
}

/// BIP 21 with the `firo` scheme. Firo-QT sends the message of a request to a
/// Spark address as its memo.
class FiroUriFormat extends Bip21UriFormat {
  const FiroUriFormat();
}

/// BIP 21 for coins whose cashaddr addresses start with the scheme, as
/// `bitcoincash:q...`.
class CashAddrUriFormat extends Bip21UriFormat {
  const CashAddrUriFormat();

  /// A cashaddr address alone reads as a URI without a query.
  @override
  bool isRequest(Uri uri) => uri.hasQuery;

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
      PaymentUriRecipient(
        address: "$scheme:${recipient.address}".toLowerCase(),
        amount: recipient.amount,
        label: recipient.label,
      ),
  ];
}
