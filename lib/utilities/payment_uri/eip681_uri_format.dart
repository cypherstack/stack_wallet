part of 'payment_uri.dart';

/// Ethereum and its tokens, EIP-681: https://eips.ethereum.org/EIPS/eip-681
///
/// `ethereum:[pay-]<address>[@<chain ID>][/<function>]?<parameters>`. A
/// request without a function pays ether, its `value` in wei. A `transfer`
/// request pays the token at its address to the `address` parameter, the
/// `uint256` parameter in the token's base units.
class Eip681UriFormat extends GenericUriFormat {
  const Eip681UriFormat();

  @override
  bool get writesMessage => false;

  @override
  bool get namesTokens => true;

  /// The chain of Ethereum's main network, the only one this wallet pays on.
  static const _mainnet = "1";

  @override
  PaymentUriData parse(String uri, {required bool allowMultipleRecipients}) {
    final parsed = Uri.parse(uri);
    var path = parsed.path;
    if (path.startsWith("pay-")) {
      path = path.substring(4);
    }
    final slash = path.indexOf("/");
    final function = slash < 0 ? null : path.substring(slash + 1);
    final target = slash < 0 ? path : path.substring(0, slash);
    final at = target.indexOf("@");
    final targetAddress = (at < 0 ? target : target.substring(0, at)).trim();
    final chainId = at < 0 ? null : target.substring(at + 1);

    if (targetAddress.isEmpty) {
      throw const FormatException("Payment URI without an address");
    }
    if (chainId != null && chainId != _mainnet) {
      throw PaymentUriRefusal(
        "This payment request is for another network (chain ID $chainId)",
      );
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

    final PaymentUriRecipient recipient;
    final String? token;
    switch (function) {
      case null:
        final value = single("value");
        // Stack Wallet wrote the amount in ether.
        final amount = single("amount");
        if (value != null && amount != null) {
          throw const FormatException("Payment URI with two amounts");
        }
        recipient = PaymentUriRecipient(
          address: targetAddress,
          amount: amount == null
              ? null
              : _normalizeAmount(amount) ??
                    (throw FormatException("Invalid amount: $amount")),
          amountInBaseUnits: value == null ? null : _integer(value),
          label: single("label"),
        );
        token = null;
      case "transfer":
        final payee = single("address")?.trim();
        if (payee == null || payee.isEmpty) {
          throw const FormatException("Token transfer without an address");
        }
        final amount = single("uint256");
        recipient = PaymentUriRecipient(
          address: payee,
          amountInBaseUnits: amount == null ? null : _integer(amount),
        );
        token = targetAddress;
      default:
        throw PaymentUriRefusal(
          "This payment request calls \"$function\", which this wallet "
          "cannot do",
        );
    }

    final params = _filterParams({
      for (final key in values.keys)
        if (key != "amount") key: single(key)!,
    });
    return PaymentUriData(
      scheme: parsed.scheme.toLowerCase(),
      recipients: [recipient],
      message: params["message"],
      additionalParams: params,
      token: token,
    );
  }

  static final _number = RegExp(r"^\+?(\d*)(?:\.(\d+))?(?:[eE](\d+))?$");

  /// The integer an EIP-681 `number` writes, as `2.014e18`.
  static BigInt _integer(String number) {
    final match = _number.firstMatch(number.trim());
    final whole = match?.group(1) ?? "";
    final fraction = match?.group(2) ?? "";
    if (match == null || whole.isEmpty && fraction.isEmpty) {
      throw FormatException("Invalid number: $number");
    }
    final exponent = int.parse(match.group(3) ?? "0") - fraction.length;
    final digits = BigInt.parse("$whole$fraction");
    if (exponent >= 0) {
      return digits * BigInt.from(10).pow(exponent);
    }
    final divisor = BigInt.from(10).pow(-exponent);
    // Only integers are allowed.
    if (digits % divisor != BigInt.zero) {
      throw FormatException("Not an integer: $number");
    }
    return digits ~/ divisor;
  }

  /// EIP-681 has no note: it is not written.
  @override
  String build(String scheme, String address, Map<String, String> params) {
    final amount = _filterParams(params)["amount"];
    return "$scheme:$address${amount == null ? "" : "?value=${amount}e18"}";
  }

  @override
  String buildTokenPayment(
    String scheme,
    String address, {
    required PaymentUriToken token,
    String? amount,
  }) {
    final query = {
      "address": address,
      if (amount != null && amount.isNotEmpty)
        "uint256": "${amount}e${token.decimals}",
    };
    return "$scheme:${token.address}/transfer?${_query(query)}";
  }
}
