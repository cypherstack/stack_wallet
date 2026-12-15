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
    // start. A description may follow a `#` without a query.
    final start = parsed.scheme.length + 1;
    final addressEnd = uri.indexOf(RegExp("[?#]"), start);
    // Monero URIs may list a value per recipient, separated by `;`. Split
    // the still percent-encoded query before decoding each value, so that a
    // `%3B` within a name is a `;` in it, not a separator.
    final values = _splitQueryLists(parsed.query);
    // Monero's wallet stopped sending long payment IDs: an integrated
    // address holds the ID instead.
    if (values.containsKey("tx_payment_id")) {
      throw const PaymentUriRefusal(
        "This payment request has a payment ID, which this wallet cannot send",
      );
    }
    return (
      address: addressEnd != -1
          ? uri.substring(start, addressEnd)
          : uri.substring(start),
      values: values,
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

  /// Monero's name of each parameter older Stack Wallet versions wrote under
  /// another.
  static const _moneroNames = {
    "amount": "tx_amount",
    "message": "tx_description",
    "label": "recipient_name",
  };

  /// Splits a still percent-encoded [query] (as `Uri.query` returns it) into
  /// its parameters, keyed in lower case, each with its `;` separated values
  /// decoded one by one. Monero's wallet refuses a parameter given twice,
  /// and a parameter and its older name are one parameter.
  static Map<String, List<String>> _splitQueryLists(String query) {
    final Map<String, List<String>> result = {};
    final given = <String>{};
    for (final pair in query.split('&')) {
      final split = pair.indexOf('=');
      final key = split < 0 ? pair : pair.substring(0, split);
      if (key.isEmpty) {
        continue;
      }
      final value = split < 0 ? '' : pair.substring(split + 1);
      final decodedKey = Uri.decodeQueryComponent(key).toLowerCase();
      if (!given.add(_moneroNames[decodedKey] ?? decodedKey)) {
        throw FormatException("Parameter given more than once: $decodedKey");
      }
      result[decodedKey] = [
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

/// Monero's URI scheme with the `wownero` scheme.
class WowneroUriFormat extends MoneroUriFormat {
  const WowneroUriFormat();
}

/// Monero's URI scheme with the `salvium` scheme, which Salvium's wallets
/// write and read.
class SalviumUriFormat extends MoneroUriFormat {
  const SalviumUriFormat();
}
