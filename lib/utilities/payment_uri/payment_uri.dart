import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'package:solana/solana.dart' show Ed25519HDPublicKey;
import 'package:zcash_flutter/zcash_flutter.dart' as zcash show parseZcashUri;

import '../../app_config.dart';
import '../amount/amount.dart';
import '../../wallets/crypto_currency/crypto_currency.dart';
import '../logger.dart';

part 'bip21_uri_format.dart';
part 'cip13_uri_format.dart';
part 'eip681_uri_format.dart';
part 'monero_uri_format.dart';
part 'nano_uri_format.dart';
part 'no_spec_uri_format.dart';
part 'sep7_uri_format.dart';
part 'solana_pay_uri_format.dart';
part 'zip321_uri_format.dart';

/// How payment requests are written as URIs, after the spec a scheme names.
abstract class PaymentUriFormat {
  const PaymentUriFormat();

  /// The format of [scheme]. The swap views read requests for coins the app
  /// does not hold, so it does not depend on the app's coins, except for
  /// Zcash: only an app that holds it has the library that reads ZIP 321.
  static PaymentUriFormat forScheme(String scheme) =>
      switch (scheme.toLowerCase()) {
        "bitcoin" ||
        "litecoin" ||
        "dogecoin" ||
        "dash" ||
        "particl" ||
        "namecoin" ||
        "peercoin" ||
        "fact0rn" => const Bip21UriFormat(),
        "firo" => const FiroUriFormat(),
        "bitcoincash" ||
        "bchtest" ||
        "ecash" ||
        "ectest" => const CashAddrUriFormat(),
        "monero" => const MoneroUriFormat(),
        "wownero" => const WowneroUriFormat(),
        "salvium" => const SalviumUriFormat(),
        "ethereum" => const Eip681UriFormat(),
        "solana" => const SolanaPayUriFormat(),
        "stellar" || "web+stellar" => const Sep7UriFormat(),
        "cardano" || "web+cardano" => const Cip13UriFormat(),
        "nano" || "ban" => const NanoUriFormat(),
        "zcash" when _coinForScheme("zcash") != null => const Zip321UriFormat(),
        "epic" ||
        "grin" ||
        "mimblewimblecoin" ||
        "tezos" ||
        "xelis" => const NoSpecUriFormat(),
        "xel" || "http" || "https" || "mailto" => const _NotARequest(),
        _ => const GenericUriFormat(),
      };

  /// Reads the payment request [uri], or returns null when it is none.
  ///
  /// Requests for several recipients are only read when
  /// [allowMultipleRecipients] is true, so callers that handle a single
  /// address never drop recipients.
  static PaymentUriData? read(
    String uri, {
    Logging? logging,
    bool allowMultipleRecipients = false,
  }) => readOrRefuse(
    uri,
    logging: logging,
    allowMultipleRecipients: allowMultipleRecipients,
  ).request;

  /// As [read], with the reason a request is refused when it is one this
  /// wallet cannot pay.
  static PaymentRequestRead readOrRefuse(
    String uri, {
    Logging? logging,
    bool allowMultipleRecipients = false,
  }) {
    const none = (request: null, refusal: null);
    final parsed = Uri.tryParse(uri);
    // A plain address is passed here too.
    if (parsed == null || !parsed.hasScheme) {
      return none;
    }
    final format = forScheme(parsed.scheme);
    if (!format.isRequest(parsed)) {
      return none;
    }
    try {
      return (
        request: format.parse(
          uri,
          allowMultipleRecipients: allowMultipleRecipients,
        ),
        refusal: null,
      );
    } on PaymentUriRefusal catch (e) {
      if (kDebugMode) {
        logging?.i("Refused payment URI: $uri", error: e);
      }
      return (request: null, refusal: e.reason);
    } catch (e, s) {
      if (kDebugMode) {
        logging?.i("Invalid payment URI: $uri", error: e, stackTrace: s);
      }
      return none;
    }
  }

  /// Whether [uri] is a payment request, not an address that starts with
  /// what reads as a scheme.
  bool isRequest(Uri uri) => true;

  /// Whether a request names the token it pays, so that one naming none pays
  /// the chain's own coin.
  bool get namesTokens => false;

  /// Whether a request is written with its note.
  bool get writesMessage => true;

  /// Reads [uri], a URI with a scheme of this format. Throws a
  /// [FormatException] when it is not a valid request.
  PaymentUriData parse(String uri, {required bool allowMultipleRecipients});

  /// Writes a request to [address] with [params].
  String build(String scheme, String address, Map<String, String> params);

  /// Writes a request to [address] for [amount] with [message], on
  /// [network].
  String buildPayment(
    String scheme,
    String address, {
    String? amount,
    String? message,
    CryptoCurrencyNetwork network = CryptoCurrencyNetwork.main,
  });

  /// Writes a request to [address] for [amount] of [token], in whole units.
  String buildTokenPayment(
    String scheme,
    String address, {
    required PaymentUriToken token,
    String? amount,
  }) => throw UnsupportedError("$runtimeType writes no token requests");
}

/// A token a payment request is for: its contract or mint, and its decimals.
typedef PaymentUriToken = ({String address, int decimals});

/// A payment request, or the reason it is refused when this wallet can read
/// it but cannot pay it.
typedef PaymentRequestRead = ({PaymentUriData? request, String? refusal});

/// Thrown for a payment request this wallet cannot pay, with the [reason] to
/// show.
class PaymentUriRefusal implements Exception {
  const PaymentUriRefusal(this.reason);

  final String reason;

  @override
  String toString() => "PaymentUriRefusal: $reason";
}

/// The parameters read from and written to a request.
const _recognizedParams = {
  'amount',
  'label',
  'message',
  'tx_amount', // For Monero/Wownero.
  'tx_payment_id',
  'recipient_name',
  'tx_description',
  'op_return', // For Rosen Bridge and other OP_RETURN protocols.
  'memo', // Stellar SEP-0007.
  'dt', // XRP destination tag.
  'destination_tag',
};

/// Parsed parameters as a map, plus the values of the amount and label
/// parameters as lists: one per recipient for a Monero URI's `;` lists, else
/// a single value; null when the parameter is absent.
typedef _ParsedParams = ({
  Map<String, String> params,
  List<String>? amounts,
  List<String>? labels,
});

/// `scheme:address?parameters`, with the parameters of [_recognizedParams].
/// The format of schemes without one of their own.
class GenericUriFormat extends PaymentUriFormat {
  const GenericUriFormat();

  /// The parameters written for the amount and the message of a request.
  String get amountParam => "amount";
  String get messageParam => "message";

  @override
  PaymentUriData parse(String uri, {required bool allowMultipleRecipients}) {
    final parsed = Uri.parse(uri);
    final scheme = parsed.scheme.toLowerCase();
    final parts = _readParts(uri, parsed);
    final query = _parseQueryParameters(parts.values);

    final params = <String, String>{...query.params, ..._extraParams(parsed)};
    // The recipient is the address the URI's path gives, never a parameter.
    final address = parts.address.trim();
    if (address.isEmpty) {
      throw const FormatException("Payment URI without an address");
    }
    final filteredParams = _filterParams(params);

    return PaymentUriData(
      scheme: scheme,
      recipients: _readRecipients(
        scheme: scheme,
        address: address,
        params: filteredParams,
        amounts: query.amounts,
        labels: query.labels,
        allowMultipleRecipients: allowMultipleRecipients,
      ),
      message: filteredParams['message'] ?? filteredParams['tx_description'],
      paymentId: filteredParams['tx_payment_id'],
      additionalParams: filteredParams,
    );
  }

  /// Older names of the parameters read, which are one parameter with them.
  static const _aliases = {
    "tx_amount": "amount",
    "tx_description": "message",
    "recipient_name": "label",
  };

  /// The address of [uri] and the values of its query parameters.
  ({String address, Map<String, List<String>> values}) _readParts(
    String uri,
    Uri parsed,
  ) {
    final values = parsed.queryParametersAll;
    // A parameter read may not be given twice, in any case or name.
    final given = <String>{};
    for (final MapEntry(:key, value: keyValues) in values.entries) {
      final name = key.toLowerCase();
      if (_recognizedParams.contains(name) &&
          (keyValues.length > 1 || !given.add(_aliases[name] ?? name))) {
        throw FormatException("Parameter given more than once: $name");
      }
    }
    return (
      address: parsed.path,
      values: values.map((key, value) => MapEntry(key, [value.last])),
    );
  }

  /// Parameters [uri] holds outside its query.
  Map<String, String> _extraParams(Uri uri) => const {};

  List<PaymentUriRecipient> _readRecipients({
    required String scheme,
    required String address,
    required Map<String, String> params,
    required List<String>? amounts,
    required List<String>? labels,
    required bool allowMultipleRecipients,
  }) => [
    PaymentUriRecipient(
      address: address,
      amount: params['amount'] ?? params['tx_amount'],
      label: params['label'] ?? params['recipient_name'],
    ),
  ];

  @override
  String build(String scheme, String address, Map<String, String> params) {
    // Filter unrecognized parameters.
    final filteredParams = _filterParams(params);
    String uriString;

    // cashaddrs strike again
    if (address.startsWith("$scheme:")) {
      uriString = address;
    } else {
      uriString = "$scheme:$address";
    }

    if (filteredParams.isNotEmpty) {
      uriString += "?${_query(filteredParams)}";
    }

    return uriString;
  }

  @override
  String buildPayment(
    String scheme,
    String address, {
    String? amount,
    String? message,
    CryptoCurrencyNetwork network = CryptoCurrencyNetwork.main,
  }) => build(scheme, address, {
    if (amount != null && amount.isNotEmpty) amountParam: amount,
    if (message != null && message.isNotEmpty) messageParam: message,
  });
}

/// [params] percent-encoded as RFC 3986 writes a query: a space as `%20`,
/// as the `+` of HTML forms is a plus sign to RFC 3986 readers.
String _query(Map<String, String> params) => [
  for (final MapEntry(:key, :value) in params.entries)
    "${_encodeQueryValue(key)}=${_encodeQueryValue(value)}",
].join("&");

/// Characters RFC 3986 allows in a query, left as they are: readers such as
/// Firo-QT show `%2C` and the like as written. `+`, `&`, `=`, `#`, `%` and
/// `;`, which a reader may take as a separator, are encoded.
final _queryCharacter = RegExp(r"[A-Za-z0-9\-._~!$'()*,:@/?]");

String _encodeQueryValue(String value) => [
  for (final byte in utf8.encode(value))
    byte < 0x80 && _queryCharacter.hasMatch(String.fromCharCode(byte))
        ? String.fromCharCode(byte)
        : "%${byte.toRadixString(16).toUpperCase().padLeft(2, "0")}",
].join();

/// Return only recognized parameters.
Map<String, String> _filterParams(Map<String, String> params) {
  return Map.fromEntries(
    params.entries.where(
      (entry) => _recognizedParams.contains(entry.key.toLowerCase()),
    ),
  );
}

/// Helper method to parse and normalize query parameters, each given as its
/// list of values: one per recipient for a Monero URI's lists, else one.
_ParsedParams _parseQueryParameters(Map<String, List<String>> params) {
  final Map<String, String> result = {};
  List<String>? amounts;
  List<String>? labels;
  for (final MapEntry(:key, value: values) in params.entries) {
    final lowerKey = key.toLowerCase();
    final value = values.join(';');
    if (_recognizedParams.contains(lowerKey)) {
      switch (lowerKey) {
        case 'amount':
        case 'tx_amount':
          amounts = [
            for (final e in values)
              _normalizeAmount(e) ??
                  (throw FormatException("Invalid payment URI amount: $value")),
          ];
          result['amount'] = amounts.join(';');
          break;
        case 'label':
        case 'recipient_name':
          labels = values;
          result['label'] = value;
          break;
        case 'message':
        case 'tx_description':
          result['message'] = value;
          break;
        case 'tx_payment_id':
          result['tx_payment_id'] = value;
          break;
        default:
          result[lowerKey] = value;
      }
    } else {
      // Include unrecognized parameters as-is.
      result[key] = value;
    }
  }
  return (params: result, amounts: amounts, labels: labels);
}

String? _normalizeAmount(String amount) {
  final trimmed = amount.trim();
  return RegExp(r'^(\d+(\.\d+)?|\.\d+)$').hasMatch(trimmed) ? trimmed : null;
}

/// The coin of this app whose scheme is [scheme].
CryptoCurrency? _coinForScheme(String scheme) {
  if (AppConfig.coins.map((e) => e.uriScheme).toSet().contains(scheme)) {
    return AppConfig.coins.firstWhere((e) => e.uriScheme == scheme);
  } else {
    return null;
  }
}

class PaymentUriRecipient {
  final String address;

  /// The amount in whole units, as the request gives it.
  final String? amount;

  /// The amount in the smallest unit of the asset, for a request that gives
  /// it so.
  final BigInt? amountInBaseUnits;
  final String? label;

  const PaymentUriRecipient({
    required this.address,
    this.amount,
    this.amountInBaseUnits,
    this.label,
  });

  bool get hasAmount => amount != null || amountInBaseUnits != null;

  /// The amount for an asset of [fractionDigits] decimals, or null when there
  /// is none, or it has more decimals than the asset.
  Amount? amountFor(int fractionDigits) {
    final baseUnits = amountInBaseUnits;
    if (baseUnits != null) {
      return Amount(rawValue: baseUnits, fractionDigits: fractionDigits);
    }
    final amount = this.amount;
    return amount == null
        ? null
        : Amount.tryParseCanonicalAmount(
            amount,
            fractionDigits: fractionDigits,
          );
  }

  @override
  String toString() =>
      "PaymentUriRecipient { "
      "address: $address, "
      "amount: $amount, "
      "amountInBaseUnits: $amountInBaseUnits, "
      "label: $label"
      " }";
}

class PaymentUriData {
  final String? scheme;

  /// Always contains at least one recipient.
  final List<PaymentUriRecipient> recipients;
  final String? message;
  final String? paymentId; // Specific to Monero.
  final Map<String, String> additionalParams;

  /// The token the request pays, by its contract or mint, or null for the
  /// chain's own coin when its format names tokens.
  final String? token;

  /// The network the request is for, when it names one.
  final CryptoCurrencyNetwork? network;

  /// The keys a Solana Pay transfer must hold, by which the payee finds it.
  final List<String> references;

  String get address => recipients.first.address;
  String? get amount => recipients.first.amount;
  String? get label => recipients.first.label;

  bool get hasAmount => recipients.first.hasAmount;

  /// The amount of the first recipient for an asset of [fractionDigits]
  /// decimals.
  Amount? amountFor(int fractionDigits) =>
      recipients.first.amountFor(fractionDigits);

  bool get isMultiRecipient => recipients.length > 1;

  CryptoCurrency? get coin => _coinForScheme(
    scheme ?? "", // empty will just return null
  );

  String? get memo {
    for (final value in [
      paymentId,
      additionalParams["memo"],
      additionalParams["dt"],
      additionalParams["destination_tag"],
    ]) {
      if (value?.isNotEmpty == true) {
        return value;
      }
    }
    return null;
  }

  PaymentUriData({
    required this.recipients,
    this.scheme,
    this.message,
    this.paymentId,
    required this.additionalParams,
    this.token,
    this.network,
    this.references = const [],
  });

  @override
  String toString() =>
      "PaymentUriData { "
      "coin: $coin, "
      "recipients: $recipients, "
      "scheme: $scheme, "
      "message: $message, "
      "paymentId: $paymentId, "
      "additionalParams: $additionalParams, "
      "token: $token, "
      "network: $network, "
      "references: $references"
      " }";
}
