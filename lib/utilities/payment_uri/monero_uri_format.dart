part of 'payment_uri.dart';

/// Monero's URI scheme: https://github.com/monero-project/monero/blob/master/docs/URI_SCHEME.md
class MoneroUriFormat extends GenericUriFormat {
  const MoneroUriFormat();

  @override
  String get amountParam => "tx_amount";

  @override
  String get messageParam => "tx_description";

  @override
  ({String address, Map<String, List<String>> values}) _readParts(
    String uri,
    Uri parsed,
  ) {
    // Monero addresses can contain '?' which Uri.parse interprets as query
    // start.
    final start = parsed.scheme.length + 1;
    final addressEnd = uri.indexOf('?', start);
    return (
      address: addressEnd != -1
          ? uri.substring(start, addressEnd)
          : uri.substring(start),
      // Monero URIs may list a value per recipient, separated by `;`. Split
      // the still percent-encoded query before decoding each value, so that
      // a `%3B` within a name is a `;` in it, not a separator.
      values: _splitQueryLists(parsed.query),
    );
  }

  @override
  Map<String, String> _extraParams(Uri uri) => {
    if (uri.fragment.isNotEmpty)
      "tx_description": Uri.decodeComponent(uri.fragment),
  };

  @override
  List<PaymentUriRecipient> _readRecipients({
    required String scheme,
    required String address,
    required Map<String, String> params,
    required List<String>? amounts,
    required List<String>? labels,
    required bool allowMultipleRecipients,
  }) {
    final recipients = _parseMoneroRecipients(
      address: address,
      amounts: amounts,
      labels: labels,
    );
    if (recipients.length > 1 && !allowMultipleRecipients) {
      throw const PaymentUriRefusal(
        "This payment request pays several recipients, which cannot be sent "
        "from here",
      );
    }
    return recipients;
  }

  /// Splits a still percent-encoded [query] (as `Uri.query` returns it) into
  /// its parameters, each with its `;` separated values decoded one by one.
  static Map<String, List<String>> _splitQueryLists(String query) {
    final Map<String, List<String>> result = {};
    for (final pair in query.split('&')) {
      final split = pair.indexOf('=');
      final key = split < 0 ? pair : pair.substring(0, split);
      if (key.isEmpty) {
        continue;
      }
      final value = split < 0 ? '' : pair.substring(split + 1);
      result[Uri.decodeQueryComponent(key)] = [
        for (final e in value.split(';')) Uri.decodeQueryComponent(e),
      ];
    }
    return result;
  }

  /// Splits a Monero URI's `;` separated addresses into individual
  /// recipients, each with its amount and name from [amounts] and [labels].
  static List<PaymentUriRecipient> _parseMoneroRecipients({
    required String address,
    required List<String>? amounts,
    required List<String>? labels,
  }) {
    final addresses = address.split(';').map((e) => e.trim()).toList();
    if (addresses.length == 1) {
      if (amounts != null && amounts.length > 1) {
        throw FormatException(
          "Invalid payment URI amount: ${amounts.join(';')}",
        );
      }
      return [
        PaymentUriRecipient(
          address: address,
          amount: amounts?.single,
          label: labels?.join(';'),
        ),
      ];
    }

    if (addresses.contains("")) {
      throw FormatException("Empty address in payment URI: $address");
    }

    if (amounts == null || amounts.length != addresses.length) {
      throw const FormatException(
        "Payment URI must have one amount per recipient",
      );
    }

    if (labels != null && labels.length != addresses.length) {
      throw const FormatException(
        "Payment URI must have one name per recipient",
      );
    }

    return [
      for (int i = 0; i < addresses.length; i++)
        PaymentUriRecipient(
          address: addresses[i],
          amount: amounts[i],
          label: labels?[i].isNotEmpty == true ? labels![i] : null,
        ),
    ];
  }
}

/// Monero's URI scheme with the `wownero` scheme. Requests are written with
/// Monero's parameter names and read as in [GenericUriFormat].
class WowneroUriFormat extends GenericUriFormat {
  const WowneroUriFormat();

  @override
  String get amountParam => "tx_amount";

  @override
  String get messageParam => "tx_description";
}

/// Monero's URI scheme with the `salvium` scheme, which Salvium's wallets
/// write and read. Requests are written and read as in [GenericUriFormat].
class SalviumUriFormat extends GenericUriFormat {
  const SalviumUriFormat();
}
