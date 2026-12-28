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

/// The spendable balance changed after a send of all of it was estimated.
/// Nothing was created or locked; the send needs a new estimate.
class SlatepackSendAllChangedException implements Exception {
  const SlatepackSendAllChangedException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Slatepack exchange shared by the Mimblewimble coins. The slatepack
/// screens talk to this instead of a concrete wallet type.
mixin SlatepackInterface<T extends CryptoCurrency> on Wallet<T> {
  final Map<
    String,
    ({Amount amount, Amount fee, bool isSend, bool isCancelled})
  >
  _pendingSlateTransactions = {};
  final Set<String> _cancelledSlateIds = {};

  // WalletInfo updates replace the persisted Isar object, so a wallet's
  // already-open `info` instance may continue to expose the previous value.
  // Keep results observed by this process authoritative until the wallet is
  // reopened and reads the durable copy.
  final Map<String, SlateBroadcastStatus> _observedBroadcastStatuses = {};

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

  bool get supportsInvoices => false;

  bool get supportsPaymentProofs => false;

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
  Future<SlatepackDecodeResult> decodeSlatepack(String armored) =>
      throw UnsupportedError("decodeSlatepack");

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
      pending = pendingSlateTransactionMatching(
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
  Future<void> rememberPendingSlateSend(SlatepackResult result) =>
      _rememberPendingSlateTransaction(result, isSend: true);

  /// Records an S2 or issued I1 durably, before native history is copied
  /// into Isar. These are receives from this wallet's point of view. Wallets
  /// that only need the in-memory guard use [rememberPendingSlateReceive].
  @protected
  Future<void> persistPendingSlateReceive(SlatepackResult result) =>
      _rememberPendingSlateTransaction(result, isSend: false);

  Future<void> _rememberPendingSlateTransaction(
    SlatepackResult result, {
    required bool isSend,
  }) async {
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
      isSend: isSend,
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
        'isSend': isSend,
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
          pendingSlateTransactionMatching(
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

      // Only persist sends (or updates to existing entries). Receives are
      // only in this map when the wallet persisted them; otherwise they
      // persist in Isar.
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

  /// Persists the result of a finalize/repost broadcast without refreshing
  /// native history. A failed broadcast records the chain height and time:
  /// the node may have taken the transaction without answering, so details
  /// offer Cancel only once it has had time to confirm.
  @protected
  Future<void> rememberSlateBroadcastStatus(
    String? slateId,
    bool? posted,
  ) async {
    if (slateId == null || posted == null) return;
    final id = _normalizeSlateId(slateId);
    if (id.isEmpty) return;

    final status = posted
        ? (posted: true, failedHeight: null, failedAt: null)
        : (
            posted: false,
            failedHeight: info.cachedChainHeight,
            failedAt: DateTime.now(),
          );
    _observedBroadcastStatuses[id] = status;

    try {
      final metadata = Map<dynamic, dynamic>.from(slatepackTransactionMetadata);
      final match = _findMetadataEntry(metadata, slateId, id);
      final entry = match.entry != null
          ? Map<String, dynamic>.from(match.entry!)
          : <String, dynamic>{};
      entry['broadcastPosted'] = posted;
      if (posted) {
        entry.remove('broadcastFailedHeight');
        entry.remove('broadcastFailedAt');
      } else {
        entry['broadcastFailedHeight'] = status.failedHeight;
        entry['broadcastFailedAt'] = status.failedAt!.millisecondsSinceEpoch;
      }
      metadata[match.key] = entry;
      await updateSlatepackTransactionMetadata(metadata);
    } catch (e, s) {
      Logging.instance.w(
        "Could not persist broadcast status for slate $slateId",
        error: e,
        stackTrace: s,
      );
    }
  }

  @protected
  bool? slateBroadcastStatus(String? slateId) =>
      slateBroadcast(slateId)?.posted;

  /// The last broadcast result for [slateId] that this wallet recorded.
  @protected
  SlateBroadcastStatus? slateBroadcast(String? slateId) {
    if (slateId == null) return null;
    final id = _normalizeSlateId(slateId);
    if (id.isEmpty) return null;
    final observed = _observedBroadcastStatuses[id];
    if (observed != null) return observed;
    try {
      final raw = _findMetadataEntry(
        slatepackTransactionMetadata,
        slateId,
        id,
      ).entry;
      final posted = raw?['broadcastPosted'];
      if (posted is! bool) return null;
      final height = raw!['broadcastFailedHeight'];
      final at = raw['broadcastFailedAt'];
      return (
        posted: posted,
        failedHeight: height is int ? height : null,
        failedAt: at is int ? DateTime.fromMillisecondsSinceEpoch(at) : null,
      );
    } catch (_) {
      return null;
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

  /// Whether [createSlatepackSendAll] can send the whole spendable balance
  /// with the fee taken out of the amount.
  bool get supportsSlatepackSendAll => false;

  /// What the recipient gets, and the fee, when the whole spendable balance
  /// is sent.
  Future<({Amount amount, Amount fee})> estimateSlatepackSendAll() =>
      throw UnsupportedError("send all");

  /// Starts a send (S1) of the whole spendable balance. When the [amount]
  /// or [fee] would come out different from the ones
  /// [estimateSlatepackSendAll] gave, nothing is locked and this throws
  /// [SlatepackSendAllChangedException].
  Future<SlatepackResult> createSlatepackSendAll({
    required Amount amount,
    required Amount fee,
    String? recipientAddress,
  }) => throw UnsupportedError("send all");

  /// Answer an S1 with an S2.
  Future<SlatepackResult> receiveSlatepack(SlateInspection inspection);

  /// Finalize an S2 from the recipient and post it.
  Future<FinalizeResult> finalizeSlatepack(SlateInspection inspection);

  /// Returns an empty String on success, error message on failure.
  Future<String> cancelPendingTransactionAndPost(String slateId);

  /// The stored S1 or I1 for an unfinished transaction, to show again.
  Future<String?> pendingSlatepackFor(String txid) async => null;

  bool get supportsRepost => false;

  Future<void> repost(String txid) => throw UnsupportedError("repost");

  /// Whether [txid] is finalized, stored and unconfirmed, so it can be
  /// posted again.
  Future<bool> canRepost(String txid) async => false;

  Future<SlatepackResult> issueInvoice({
    required Amount amount,
    String? payerAddress,
  }) => throw UnsupportedError("invoices");

  Future<SlatepackResult> processInvoice(
    String i1, {
    required Amount confirmedAmount,
  }) => throw UnsupportedError("invoices");

  Future<FinalizeResult> finalizeInvoice(String i2) =>
      throw UnsupportedError("invoices");

  Future<String> exportPaymentProof(String txid) =>
      throw UnsupportedError("proofs");

  /// Checks a payment proof (JSON) through the wallet's node.
  Future<PaymentProofCheck> verifyPaymentProof(String proofJson) =>
      throw UnsupportedError("proofs");

  /// A slatepack send can name a recipient address to encrypt to.
  bool get supportsSlatepackRecipient => false;

  /// Returns the manual-slate recipient represented by a direct-send address.
  ///
  /// Most wallets keep their manual and direct transports disjoint. Grin
  /// addresses are also Slatepack encryption recipients, though, so entering
  /// one on the Address tab must use the same no-estimate, no-confirmation
  /// manual flow as the Slatepack tab.
  String? manualSlatepackRecipientForAddress(String address) => null;

  /// Hint for the address field of a direct send, if the coin wants one.
  String? get directSendAddressHint => null;

  /// The receive QR code holds the bare address instead of a URI.
  bool get receiveQrIsRawAddress => false;

  /// Shown under the receive address.
  String? get receiveAddressNote => null;

  /// Funds held by unfinished transactions, when the coin reports them.
  Amount? get amountLocked => null;

  /// What has to be asked or refused before a direct send to [address].
  SlatepackHttpPolicy httpSendPolicy(String address) =>
      const SlatepackHttpPolicy();

  /// Slatepack details of [tx], or null when there are none to show.
  SlatepackTxInfo? slatepackTxInfo(TransactionV2 tx) => null;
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

/// Reads the small durable record written when a wallet creates or answers a
/// Slatepack before native history reaches Isar.
@visibleForTesting
({Amount amount, Amount fee, bool isSend, bool isCancelled})?
pendingSlateTransactionMatching(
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
  if (raw == null || raw['isSend'] is! bool) return null;

  final amount = BigInt.tryParse(raw['amount']?.toString() ?? '');
  final fee = BigInt.tryParse(raw['fee']?.toString() ?? '');
  if (amount == null || fee == null) return null;

  return (
    amount: Amount(rawValue: amount, fractionDigits: fractionDigits),
    fee: Amount(rawValue: fee, fractionDigits: fractionDigits),
    isSend: raw['isSend'] as bool,
    isCancelled: raw['isCancelled'] == true,
  );
}

/// Backwards-compatible send-only view used by cancellation handling.
@visibleForTesting
({Amount amount, Amount fee, bool isSend, bool isCancelled})?
pendingSlateSendMatching(
  Map<dynamic, dynamic> metadata,
  String slateId, {
  required int fractionDigits,
}) {
  final pending = pendingSlateTransactionMatching(
    metadata,
    slateId,
    fractionDigits: fractionDigits,
  );
  return pending?.isSend == true ? pending : null;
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
