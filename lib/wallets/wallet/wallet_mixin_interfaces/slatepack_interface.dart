import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:isar_community/isar.dart';

import '../../../models/isar/models/blockchain_data/transaction.dart';
import '../../../models/isar/models/blockchain_data/v2/transaction_v2.dart';
import '../../../models/slatepack_models.dart';
import '../../../utilities/amount/amount.dart';
import '../../../utilities/enums/slatepack_method.dart';
import '../../../utilities/slatepack_terms.dart';
import '../../../utilities/logger.dart';
import '../../crypto_currency/crypto_currency.dart';
import '../../models/tx_data.dart';
import '../wallet.dart';

String _normalizeSlateId(String slateId) => slateId.trim().toLowerCase();

/// Slatepack exchange shared by the Mimblewimble coins. The slatepack
/// screens talk to this instead of a concrete wallet type.
mixin SlatepackInterface<T extends CryptoCurrency> on Wallet<T> {
  final Map<
    String,
    ({Amount amount, Amount fee, bool isSend, bool isCancelled})
  >
  _pendingSlateTransactions = {};
  final Set<String> _cancelledSlateIds = {};

  /// Methods the send and receive screens offer. The first is the default.
  List<SlatepackMethod> get supportedMethods;

  /// Whether a slate send can carry a participant message.
  bool get supportsOnChainNote;

  /// Whether this wallet can encrypt slatepacks to another wallet's address.
  bool get supportsSlatepackEncryption => false;

  /// Whether send/receive should offer a method selector.
  bool get hasSlatepackMethodToggle =>
      supportedMethods.length > 1 &&
      supportedMethods.contains(SlatepackMethod.slatepack);

  /// "slate" or "slatepack" wording for this coin.
  SlatepackTerms get slatepackTerms => SlatepackTerms.slatepack;

  /// Durable per-slate metadata owned by the concrete wallet. Existing relay
  /// address/commit data and the manual-send ownership marker share this map.
  @protected
  Map<dynamic, dynamic> get slatepackTransactionMetadata => const {};

  /// Persists [metadata] without requiring a native history refresh.
  @protected
  Future<void> updateSlatepackTransactionMetadata(
    Map<dynamic, dynamic> metadata,
  ) async {}

  /// Decode [armored] without changing wallet state.
  Future<SlatepackDecodeResult> decodeSlatepack(String armored);

  /// Reject text that is clearly not this coin's slate format before doing
  /// native work. Epic's JSON slates need no additional framing check.
  @protected
  void checkSlatepackFormat(String armored) {}

  /// Decode [armored] and work out its state without changing the wallet.
  /// Throws when the text cannot be decoded at all.
  Future<SlateInspection> inspectSlatepack(String armored) async {
    final text = armored.trim();
    if (text.isEmpty) {
      throw Exception("No ${slatepackTerms.noun} entered");
    }

    checkSlatepackFormat(text);
    final decoded = await decodeSlatepack(text);
    if (!decoded.success || decoded.slateJson == null) {
      if (decoded.failure == SlatepackDecodeFailure.walletUnavailable) {
        throw Exception(
          "This ${slatepackTerms.noun} could not be read because the wallet "
          "could not be opened. Try again.",
        );
      }
      final encryptionCause = supportsSlatepackEncryption
          ? ", incomplete, or encrypted for another wallet"
          : " or incomplete";
      throw Exception(
        "This ${slatepackTerms.noun} could not be decoded. It may be damaged"
        "$encryptionCause.",
      );
    }

    final dynamic json;
    try {
      json = jsonDecode(decoded.slateJson!);
    } on FormatException {
      final encryptionCause = supportsSlatepackEncryption
          ? ", incomplete, or encrypted for another wallet"
          : " or incomplete";
      throw Exception(
        "This ${slatepackTerms.noun} could not be decoded. It may be damaged"
        "$encryptionCause.",
      );
    }
    if (json is! Map) {
      throw Exception("Not a ${slatepackTerms.noun}");
    }

    final inspection = inspectSlateJson(
      json,
      fractionDigits: cryptoCurrency.fractionDigits,
      slateJson: decoded.slateJson!,
      isEncrypted: decoded.wasEncrypted ?? false,
      senderAddress: decoded.senderAddress,
      recipientAddress: decoded.recipientAddress,
    );
    Logging.instance.d("Inspected ${slatepackTerms.noun}: $inspection");
    return inspection;
  }

  /// Amount, fee and status of this wallet's transaction for [slateId], or
  /// null when the wallet has none. `isSend` is true for a send this wallet
  /// started, which is the only kind it can finalize. A cancelled send must
  /// not be finalized.
  Future<({Amount amount, Amount fee, bool isSend, bool isCancelled})?>
  localTxForSlate(String slateId) async {
    final id = _normalizeSlateId(slateId);
    if (id.isEmpty) return null;

    final inMemory = _pendingSlateTransactions[id];
    ({Amount amount, Amount fee, bool isSend, bool isCancelled})? pending;
    try {
      pending = pendingSlateSendMatching(
        slatepackTransactionMetadata,
        id,
        fractionDigits: cryptoCurrency.fractionDigits,
      );
    } catch (e, s) {
      Logging.instance.w(
        "Could not read local slate metadata for $slateId",
        error: e,
        stackTrace: s,
      );
    }

    TransactionV2? tx;
    Object? dbError;
    StackTrace? dbStackTrace;
    try {
      if (!mainDB.isar.isOpen) {
        dbError = StateError('Local transaction database is unavailable');
      } else {
        tx = localSlateTransaction(
          await mainDB.isar.transactionV2s
              .where()
              .walletIdEqualTo(walletId)
              .filter()
              .otherDataContains(id, caseSensitive: false)
              .findAll(),
          id,
        );
      }
    } catch (e, s) {
      dbError = e;
      dbStackTrace = s;
      Logging.instance.w(
        "Could not query local transactions for slate $slateId",
        error: e,
        stackTrace: s,
      );
    }

    if (tx == null) {
      final fallback = inMemory ?? pending;
      if (fallback != null) {
        return (
          amount: fallback.amount,
          fee: fallback.fee,
          isSend: fallback.isSend,
          isCancelled: fallback.isCancelled || _cancelledSlateIds.contains(id),
        );
      }
      if (dbError != null) {
        if (dbStackTrace != null) {
          Error.throwWithStackTrace(dbError, dbStackTrace);
        }
        throw dbError;
      }
      return null;
    }

    final digits = cryptoCurrency.fractionDigits;
    final isSend =
        tx.type == TransactionType.outgoing ||
        tx.type == TransactionType.sentToSelf;
    final Amount amount;
    if (tx.type == TransactionType.sentToSelf) {
      final sentAmount = tx.getAmountSentFromThisWallet(
        fractionDigits: digits,
        subtractFee: true,
      );
      amount =
          inMemory?.amount ??
          pending?.amount ??
          (sentAmount.raw > BigInt.zero
              ? sentAmount
              : tx.getAmountReceivedInThisWallet(fractionDigits: digits));
    } else {
      amount = isSend
          ? tx.getAmountSentFromThisWallet(
              fractionDigits: digits,
              subtractFee: true,
            )
          : tx.getAmountReceivedInThisWallet(fractionDigits: digits);
    }
    final txFee = tx.getFee(fractionDigits: digits);
    final fee =
        tx.type == TransactionType.sentToSelf && txFee.raw == BigInt.zero
        ? (inMemory?.fee ?? pending?.fee ?? txFee)
        : txFee;
    return (
      amount: amount,
      fee: fee,
      isSend: isSend,
      isCancelled:
          tx.isCancelled ||
          _cancelledSlateIds.contains(id) ||
          (isSend &&
              (inMemory?.isCancelled == true || pending?.isCancelled == true)),
    );
  }

  ({String key, Map<dynamic, dynamic>? entry}) _findMetadataEntry(
    Map<dynamic, dynamic> metadata,
    String rawSlateId,
    String normalizedId,
  ) {
    for (final entry in metadata.entries) {
      if (entry.key != null &&
          _normalizeSlateId(entry.key.toString()) == normalizedId &&
          entry.value is Map) {
        return (
          key: entry.key.toString(),
          entry: entry.value as Map<dynamic, dynamic>,
        );
      }
    }
    return (key: rawSlateId.trim(), entry: null);
  }

  /// Persists ownership as soon as an S1 is created, before a refresh can
  /// copy the native transaction into Isar.
  @protected
  Future<void> rememberPendingSlateSend(SlatepackResult result) async {
    final rawSlateId = result.slateId;
    final amount = result.amount;
    final fee = result.fee;
    if (rawSlateId == null || amount == null || fee == null) {
      return;
    }
    final id = _normalizeSlateId(rawSlateId);
    if (id.isEmpty) return;

    _pendingSlateTransactions[id] = (
      amount: amount,
      fee: fee,
      isSend: true,
      isCancelled: false,
    );

    try {
      final metadata = Map<dynamic, dynamic>.from(slatepackTransactionMetadata);
      final match = _findMetadataEntry(metadata, rawSlateId, id);
      final entry = match.entry != null
          ? Map<String, dynamic>.from(match.entry!)
          : <String, dynamic>{};
      entry.addAll({
        'amount': amount.raw.toString(),
        'fee': fee.raw.toString(),
        'isSend': true,
        'isCancelled': false,
      });
      metadata[match.key] = entry;
      await updateSlatepackTransactionMetadata(metadata);
    } catch (e, s) {
      Logging.instance.w(
        "Could not persist ownership for slate $rawSlateId",
        error: e,
        stackTrace: s,
      );
    }
  }

  /// Records a pending S1 receive immediately in memory so re-importing the S1
  /// or importing our own S2 is blocked before the next wallet refresh.
  @protected
  void rememberPendingSlateReceive(SlatepackResult result) {
    final rawSlateId = result.slateId;
    if (rawSlateId == null) return;
    final id = _normalizeSlateId(rawSlateId);
    if (id.isEmpty) return;

    _pendingSlateTransactions[id] = (
      amount:
          result.amount ??
          Amount.zeroWith(fractionDigits: cryptoCurrency.fractionDigits),
      fee:
          result.fee ??
          Amount.zeroWith(fractionDigits: cryptoCurrency.fractionDigits),
      isSend: false,
      isCancelled: false,
    );
  }

  @protected
  Future<void> rememberPendingSlateCancelled(String slateId) async {
    final id = _normalizeSlateId(slateId);
    if (id.isEmpty) return;

    _cancelledSlateIds.add(id);

    final inMemory = _pendingSlateTransactions[id];
    if (inMemory != null) {
      _pendingSlateTransactions[id] = (
        amount: inMemory.amount,
        fee: inMemory.fee,
        isSend: inMemory.isSend,
        isCancelled: true,
      );
    }

    try {
      final metadata = Map<dynamic, dynamic>.from(slatepackTransactionMetadata);
      final match = _findMetadataEntry(metadata, slateId, id);
      final pending =
          inMemory ??
          pendingSlateSendMatching(
            metadata,
            id,
            fractionDigits: cryptoCurrency.fractionDigits,
          );
      if (pending == null) return;

      _pendingSlateTransactions[id] = (
        amount: pending.amount,
        fee: pending.fee,
        isSend: pending.isSend,
        isCancelled: true,
      );

      // Only persist sends (or updates to existing entries);
      // pendingSlateSendMatching reads send metadata, while receives persist in
      // Isar.
      if (!pending.isSend && match.entry == null) return;

      final entry = match.entry != null
          ? Map<String, dynamic>.from(match.entry!)
          : <String, dynamic>{
              'amount': pending.amount.raw.toString(),
              'fee': pending.fee.raw.toString(),
              'isSend': pending.isSend,
            };
      entry['isCancelled'] = true;
      metadata[match.key] = entry;
      await updateSlatepackTransactionMetadata(metadata);
    } catch (e, s) {
      Logging.instance.w(
        "Could not persist cancellation for slate $slateId",
        error: e,
        stackTrace: s,
      );
    }
  }

  /// State, id, amount and fee for a native slate JSON result.
  @protected
  SlateInspection? inspectSlateJsonString(String? slateJson) {
    if (slateJson == null) return null;
    try {
      final dynamic json = jsonDecode(slateJson);
      if (json is! Map) return null;
      return inspectSlateJson(
        json,
        fractionDigits: cryptoCurrency.fractionDigits,
        slateJson: slateJson,
      );
    } catch (_) {
      return null;
    }
  }

  /// Start a send (S1). [message] is dropped when [supportsOnChainNote] is
  /// false. [recipientAddress] encrypts the slatepack to that address where
  /// the coin supports it.
  Future<SlatepackResult> createSlatepack({
    required Amount amount,
    String? recipientAddress,
    String? message,
  });

  /// Answer an S1 with an S2.
  Future<SlatepackResult> receiveSlatepack(SlateInspection inspection);

  /// Finalize an S2 from the recipient and post it.
  Future<FinalizeResult> finalizeSlatepack(SlateInspection inspection);

  /// Returns an empty String on success, error message on failure.
  Future<String> cancelPendingTransactionAndPost(String slateId);
}

/// Key in [TxData.otherData] that records the selected slatepack transport.
const kSlatepackMethodKey = "transactionMethod";

String slatepackMethodOtherData(SlatepackMethod method, {String? existing}) {
  final data = <String, dynamic>{};
  if (existing != null) {
    try {
      final decoded = jsonDecode(existing);
      if (decoded is Map) {
        data.addAll(decoded.cast<String, dynamic>());
      }
    } catch (_) {}
  }
  data[kSlatepackMethodKey] = method.name;
  return jsonEncode(data);
}

extension SlatepackTxData on TxData {
  SlatepackMethod? get slatepackMethod {
    if (otherData == null) return null;
    try {
      final decoded = jsonDecode(otherData!);
      if (decoded is Map) {
        return SlatepackMethod.fromName(
          decoded[kSlatepackMethodKey] as String?,
        );
      }
    } catch (_) {}
    return null;
  }

  bool get isSlatepackSend => slatepackMethod == SlatepackMethod.slatepack;
}

/// Reads the small durable record written when a wallet creates an S1.
@visibleForTesting
({Amount amount, Amount fee, bool isSend, bool isCancelled})?
pendingSlateSendMatching(
  Map<dynamic, dynamic> metadata,
  String slateId, {
  required int fractionDigits,
}) {
  final target = _normalizeSlateId(slateId);
  if (target.isEmpty) return null;

  Map<dynamic, dynamic>? raw;
  for (final entry in metadata.entries) {
    if (entry.key != null &&
        _normalizeSlateId(entry.key.toString()) == target &&
        entry.value is Map) {
      raw = entry.value as Map<dynamic, dynamic>;
      break;
    }
  }
  if (raw == null || raw['isSend'] != true) return null;

  final amount = BigInt.tryParse(raw['amount']?.toString() ?? '');
  final fee = BigInt.tryParse(raw['fee']?.toString() ?? '');
  if (amount == null || fee == null) return null;

  return (
    amount: Amount(rawValue: amount, fractionDigits: fractionDigits),
    fee: Amount(rawValue: fee, fractionDigits: fractionDigits),
    isSend: true,
    isCancelled: raw['isCancelled'] == true,
  );
}

/// Inspect Epic/MWC slate JSON without invoking either native wallet.
@visibleForTesting
SlateInspection inspectSlateJson(
  Map<dynamic, dynamic> json, {
  required int fractionDigits,
  String slateJson = '',
  bool isEncrypted = false,
  String? senderAddress,
  String? recipientAddress,
}) {
  final rawId = json['id'];
  final slateId = rawId is String ? rawId.trim() : '';
  var state = SlateState.fromCode(json['sta']?.toString());
  final dynamic participants = json['participant_data'];
  if (state == SlateState.unknown &&
      participants is List &&
      participants.isNotEmpty) {
    var signed = 0;
    var allMaps = true;
    for (final dynamic participant in participants) {
      if (participant is! Map) {
        allMaps = false;
        break;
      }
      final dynamic sig = participant['part_sig'];
      if (sig is String && sig.isNotEmpty) signed++;
    }
    if (allMaps) {
      if (signed == 0) {
        state = SlateState.s1;
      } else if (signed == 1) {
        state = SlateState.s2;
      } else if (signed >= participants.length) {
        state = SlateState.s3;
      }
    }
  }
  if (slateId.isEmpty) {
    state = SlateState.unknown;
  }

  Amount? parseAmount(dynamic raw) {
    final value = BigInt.tryParse(raw?.toString() ?? "");
    if (value == null || value < BigInt.zero) return null;
    final isResponse = state == SlateState.s2 || state == SlateState.i2;
    if (isResponse && value == BigInt.zero) return null;
    return Amount(rawValue: value, fractionDigits: fractionDigits);
  }

  final parsedTtl = int.tryParse(
    (json['ttl_cutoff_height'] ?? json['ttl'] ?? '').toString(),
  );

  return SlateInspection(
    state: state,
    slateId: slateId,
    slateJson: slateJson,
    amount: parseAmount(json['amount'] ?? json['amt']),
    fee: parseAmount(json['fee']),
    senderAddress: senderAddress,
    recipientAddress: recipientAddress,
    isEncrypted: isEncrypted,
    ttlCutoffHeight: parsedTtl != null && parsedTtl > 0 ? parsedTtl : null,
  );
}

/// Exact local transaction for [slateId]. Sends win for self-transfers; a
/// live record wins over a cancelled duplicate.
@visibleForTesting
TransactionV2? localSlateTransaction(
  Iterable<TransactionV2> candidates,
  String slateId,
) {
  final target = _normalizeSlateId(slateId);
  if (target.isEmpty) return null;

  TransactionV2? sendMatch;
  TransactionV2? receiveMatch;
  for (final tx in candidates) {
    final txSlateId = tx.slateId;
    if (txSlateId == null || _normalizeSlateId(txSlateId) != target) continue;
    final isSend =
        tx.type == TransactionType.outgoing ||
        tx.type == TransactionType.sentToSelf;
    if (isSend) {
      final upgradeFromSelf =
          sendMatch != null &&
          sendMatch.isCancelled == tx.isCancelled &&
          sendMatch.type == TransactionType.sentToSelf &&
          tx.type == TransactionType.outgoing;
      final preferLive =
          sendMatch != null && sendMatch.isCancelled && !tx.isCancelled;
      if (sendMatch == null || preferLive || upgradeFromSelf) {
        sendMatch = tx;
      }
    } else if (receiveMatch == null ||
        (receiveMatch.isCancelled && !tx.isCancelled)) {
      receiveMatch = tx;
    }
  }
  return sendMatch ?? receiveMatch;
}
