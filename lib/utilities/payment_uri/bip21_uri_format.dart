part of 'payment_uri.dart';

/// BIP 21, replaced by BIP 321, and the coins that took it with their own
/// scheme: https://github.com/bitcoin/bips/blob/master/bip-0321.mediawiki
class Bip21UriFormat extends GenericUriFormat {
  const Bip21UriFormat();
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
