part of 'payment_uri.dart';

/// Cardano, CIP-13: https://cips.cardano.org/cip/CIP-13
///
/// `web+cardano:<address>?amount=<ADA>` requests a payment, its amount in
/// decimal ADA. `cardano:<address>?...`, as older Stack Wallet versions
/// wrote, is read as before.
class Cip13UriFormat extends GenericUriFormat {
  const Cip13UriFormat();

  @override
  bool get writesMessage => false;

  @override
  PaymentUriData parse(String uri, {required bool allowMultipleRecipients}) {
    final parsed = Uri.parse(uri);
    if (parsed.scheme.toLowerCase() != "web+cardano") {
      return super.parse(uri, allowMultipleRecipients: allowMultipleRecipients);
    }
    // `web+cardano://<authority>` gives other requests than a payment.
    if (parsed.hasAuthority) {
      if (parsed.host == "stake") {
        throw const PaymentUriRefusal(
          "This request asks to delegate to a stake pool, which this wallet "
          "cannot do",
        );
      }
      throw FormatException("Not a CIP-13 payment request: $uri");
    }

    final address = parsed.path.trim();
    if (address.isEmpty) {
      throw const FormatException("Payment URI without an address");
    }
    final amounts = parsed.queryParametersAll["amount"];
    if (amounts != null && amounts.length > 1) {
      throw const FormatException("Parameter given more than once: amount");
    }
    final amount = amounts?.single;
    return PaymentUriData(
      scheme: "cardano",
      recipients: [
        PaymentUriRecipient(
          address: address,
          amount: amount == null
              ? null
              : _normalizeAmount(amount) ??
                    (throw FormatException("Invalid amount: $amount")),
        ),
      ],
      additionalParams: const {},
    );
  }

  /// CIP-13 gives a payment only its amount: a note is not written. An
  /// address alone is written bare, as Cardano wallets show it; Yoroi reads
  /// a payment without an amount as one for 0 ADA.
  @override
  String build(String scheme, String address, Map<String, String> params) {
    final amount = _filterParams(params)["amount"];
    return amount == null
        ? address
        : "web+cardano:$address?${_query({"amount": amount})}";
  }
}
