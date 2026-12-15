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

  /// The largest `value` or `uint256`.
  static final _maxUint256 = (BigInt.one << 256) - BigInt.one;

  /// The integer an EIP-681 `number` writes, as `2.014e18`, at most
  /// [_maxUint256].
  static BigInt _integer(String number) {
    final match = _number.firstMatch(number.trim());
    final whole = match?.group(1) ?? "";
    final fraction = match?.group(2) ?? "";
    if (match == null || whole.isEmpty && fraction.isEmpty) {
      throw FormatException("Invalid number: $number");
    }
    final digits = "$whole$fraction".replaceFirst(RegExp(r"^0+"), "");
    final significant = digits.replaceFirst(RegExp(r"0+$"), "");
    if (significant.isEmpty) {
      return BigInt.zero;
    }
    final exponent =
        int.tryParse(match.group(3) ?? "0") ??
        (throw FormatException("Number too large: $number"));
    // A uint256 has at most 78 digits, which the number's digits and
    // exponent give: checked before the power of ten is taken, which a large
    // exponent makes too slow to compute.
    if (exponent > 78 + fraction.length - digits.length) {
      throw FormatException("Number too large: $number");
    }
    // The number is [significant] times ten to [power].
    final power =
        exponent - fraction.length + digits.length - significant.length;
    if (power < 0) {
      throw FormatException("Not an integer: $number");
    }
    final integer = BigInt.parse(significant) * BigInt.from(10).pow(power);
    if (integer > _maxUint256) {
      throw FormatException("Number too large: $number");
    }
    return integer;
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
