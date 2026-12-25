part of 'payment_uri.dart';

/// Zcash, ZIP 321: https://zips.z.cash/zip-0321
///
/// A request goes through the ZIP 321 parser of the Zcash package, with
/// each of its recipients and its memo.
class Zip321UriFormat extends GenericUriFormat {
  const Zip321UriFormat();

  /// A request that is not valid is not read, as ZIP 321 asks. One that holds
  /// what the send form cannot take is refused with the reason: a required
  /// parameter, several recipients where the caller takes one, a memo with
  /// several recipients, or a memo that is not text.
  @override
  PaymentUriData parse(String uri, {required bool allowMultipleRecipients}) {
    final request = zcash.parseZcashUri(uri);
    if (request == null) {
      // The Zcash package reads no required parameter.
      if (_requiredParam(uri) case final name?) {
        throw PaymentUriRefusal(
          "This payment request needs \"$name\", which this wallet does not "
          "support",
        );
      }
      throw const FormatException("Not a valid ZIP 321 payment request");
    }
    final payments = request.payments;
    if (payments.length > 1) {
      if (!allowMultipleRecipients) {
        throw const PaymentUriRefusal(
          "This payment request pays several recipients, which cannot be sent "
          "from here",
        );
      }
      if (payments.any((payment) => payment.memo != null)) {
        throw const PaymentUriRefusal(
          "This payment request has a memo for one of several recipients, "
          "which this wallet cannot send",
        );
      }
    }
    final memo = payments.first.memo;
    return PaymentUriData(
      scheme: "zcash",
      recipients: [
        for (final payment in payments)
          PaymentUriRecipient(
            address: payment.address,
            amount: payment.amountZatoshis == null
                ? null
                : Amount(
                    rawValue: payment.amountZatoshis!,
                    fractionDigits: 8,
                  ).decimal.toString(),
            label: payment.label,
          ),
      ],
      message: payments.first.message,
      additionalParams: {if (memo != null) "memo": _memoText(memo)},
    );
  }

  /// ZIP 321 allows fewer characters in a value than a query does, so each
  /// character outside the unreserved ones is percent-encoded.
  @override
  String build(String scheme, String address, Map<String, String> params) {
    final filteredParams = _filterParams(params);
    var uriString = "$scheme:$address";
    if (filteredParams.isNotEmpty) {
      // A space is written as a plus in a query, which ZIP 321 reads as a
      // plus. A plus of the text is written as %2B, so each one left is a
      // space.
      uriString += Uri(queryParameters: filteredParams)
          .toString()
          .replaceAll("+", "%20");
    }
    return uriString;
  }

  static String _memoText(List<int> memo) {
    try {
      return utf8.decode(memo);
    } on FormatException {
      throw const PaymentUriRefusal(
        "This payment request has a memo that is not text, which this wallet "
        "cannot send",
      );
    }
  }

  /// The name of the first required parameter of [uri], as `foo` for
  /// `req-foo` or `req-foo.1`, or null when it has none.
  static String? _requiredParam(String uri) {
    final query = uri.indexOf("?");
    if (query < 0) {
      return null;
    }
    for (final part in uri.substring(query + 1).split("&")) {
      final match = _requiredName.firstMatch(part.split("=").first);
      if (match != null) {
        return match[1];
      }
    }
    return null;
  }

  /// A required parameter in ZIP 321's grammar, with or without an index.
  static final _requiredName = RegExp(
    r"^req-([A-Za-z][A-Za-z0-9+-]*)(?:\.[1-9][0-9]{0,3})?$",
  );
}
