part of 'payment_uri.dart';

/// Stellar, SEP-0007:
/// https://github.com/stellar/stellar-protocol/blob/master/ecosystem/sep-0007.md
///
/// `web+stellar:pay?destination=<account>&...` requests a payment.
/// `stellar:<account>?...`, as older Stack Wallet versions wrote, is read
/// as before. An account alone is written bare, as `G...`.
class Sep7UriFormat extends GenericUriFormat {
  const Sep7UriFormat();

  static const _networks = {
    "Public Global Stellar Network ; September 2015":
        CryptoCurrencyNetwork.main,
    "Test SDF Network ; September 2015": CryptoCurrencyNetwork.test,
  };

  @override
  PaymentUriData parse(String uri, {required bool allowMultipleRecipients}) {
    final parsed = Uri.parse(uri);
    if (parsed.scheme.toLowerCase() != "web+stellar") {
      return super.parse(uri, allowMultipleRecipients: allowMultipleRecipients);
    }

    switch (parsed.path) {
      case "pay":
        break;
      case "tx":
        throw const PaymentUriRefusal(
          "This payment request asks to sign a transaction, which this "
          "wallet cannot do",
        );
      default:
        throw FormatException("Unknown SEP-0007 operation: ${parsed.path}");
    }

    final values = parsed.queryParametersAll;
    String? single(String key) {
      final keyValues = values[key];
      if (keyValues == null) {
        return null;
      }
      if (keyValues.length > 1) {
        throw FormatException("Parameter given more than once: $key");
      }
      return keyValues.single;
    }

    final destination = single("destination")?.trim();
    if (destination == null || destination.isEmpty) {
      throw const FormatException("SEP-0007 payment without a destination");
    }

    final assetCode = single("asset_code");
    final assetIssuer = single("asset_issuer");
    if ((assetCode != null && assetCode.toUpperCase() != "XLM") ||
        assetIssuer != null) {
      throw PaymentUriRefusal(
        "This payment request is for ${assetCode ?? "another asset"}, "
        "not XLM",
      );
    }

    final memo = single("memo");
    // Stellar's wallet SDK writes `text` for `MEMO_TEXT`.
    final memoType = (single("memo_type") ?? "MEMO_TEXT").toUpperCase();
    final type = memoType.startsWith("MEMO_")
        ? memoType.substring(5)
        : memoType;
    if (memo != null && type != "TEXT") {
      throw PaymentUriRefusal(
        "This payment request needs a memo of type $type, which this wallet "
        "cannot send",
      );
    }

    if (single("callback") != null) {
      throw const PaymentUriRefusal(
        "This payment request asks for the signed payment to be sent to a "
        "website, which this wallet cannot do",
      );
    }

    // A request naming its origin may be signed only once its signature is
    // checked against the origin's key, which this wallet cannot do.
    if (single("origin_domain") != null) {
      throw const PaymentUriRefusal(
        "This payment request is signed by its website, which this wallet "
        "cannot check",
      );
    }

    final passphrase = single("network_passphrase");
    final network = passphrase == null
        ? CryptoCurrencyNetwork.main
        : _networks[passphrase];
    if (network == null) {
      throw const PaymentUriRefusal(
        "This payment request is for another network",
      );
    }

    final amount = single("amount");
    final message = single("msg");
    return PaymentUriData(
      scheme: "stellar",
      recipients: [
        PaymentUriRecipient(
          address: destination,
          amount: amount == null
              ? null
              : _normalizeAmount(amount) ??
                    (throw FormatException("Invalid amount: $amount")),
        ),
      ],
      message: message,
      additionalParams: {"memo": ?memo, "message": ?message},
      network: network,
    );
  }

  /// The longest `msg` SEP-0007 allows.
  static const _maxMessageLength = 300;

  @override
  String build(String scheme, String address, Map<String, String> params) {
    final filtered = _filterParams(params);
    return _request(
      address,
      amount: filtered["amount"],
      memo: filtered["memo"],
      message: filtered["message"],
    );
  }

  @override
  String buildPayment(
    String scheme,
    String address, {
    String? amount,
    String? message,
    CryptoCurrencyNetwork network = CryptoCurrencyNetwork.main,
  }) => _request(address, amount: amount, message: message, network: network);

  /// An account alone is written bare, as Stellar wallets show and read it,
  /// and a request as a SEP-0007 payment, naming a network other than the
  /// public one.
  String _request(
    String address, {
    String? amount,
    String? memo,
    String? message,
    CryptoCurrencyNetwork network = CryptoCurrencyNetwork.main,
  }) {
    final passphrase = network == CryptoCurrencyNetwork.main
        ? null
        : _networks.entries
              .where((e) => e.value == network)
              .map((e) => e.key)
              .firstOrNull;
    final query = {
      if (amount != null && amount.isNotEmpty) "amount": amount,
      if (memo != null && memo.isNotEmpty) "memo": memo,
      if (message != null && message.isNotEmpty)
        // Cut between characters: half of one would be written broken.
        "msg": String.fromCharCodes(message.runes.take(_maxMessageLength)),
    };
    if (query.isEmpty) {
      return address;
    }
    final payment = {
      "destination": address,
      ...query,
      "network_passphrase": ?passphrase,
    };
    return "web+stellar:pay?${_query(payment)}";
  }
}
