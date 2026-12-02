import 'dart:convert';

import 'package:grin_native/grin_native.dart';

import '../../../../models/isar/models/blockchain_data/transaction.dart';
import '../../../../models/isar/models/blockchain_data/v2/input_v2.dart';
import '../../../../models/isar/models/blockchain_data/v2/output_v2.dart';
import '../../../../models/isar/models/blockchain_data/v2/transaction_v2.dart';
import '../../../../utilities/amount/amount.dart';

/// The Stack txid of a Grin log entry: the slate id, or a log id based one
/// for entries without a slate (coinbase, and outputs found by a scan).
///
/// Log ids start again from zero in a wallet created again from its
/// mnemonic, so the log based txid includes [logEpoch], the tag of the
/// native wallet the entry belongs to.
String grinTxid(GrinTxLogEntry entry, {required String? logEpoch}) {
  final slateId = entry.slateId;
  if (slateId != null) return slateId;
  final id = logEpoch == null ? "${entry.id}" : "${logEpoch}_${entry.id}";
  return entry.type == GrinTxType.confirmedCoinbase
      ? "grin_cb_$id"
      : "grin_log_$id";
}

bool _isSendType(GrinTxType type) =>
    type == GrinTxType.txSent || type == GrinTxType.txSentCancelled;

bool _isReceiveType(GrinTxType type) =>
    type == GrinTxType.txReceived ||
    type == GrinTxType.txReceivedCancelled ||
    type == GrinTxType.confirmedCoinbase;

/// Turns the Grin log into Stack transactions.
///
/// Entries are grouped by txid. A self-send logs a send and a receive with
/// one slate id; they become a single row, because txid and walletId are a
/// unique index. [storedHeights] holds the heights already stored by txid,
/// which a confirmed entry keeps when the library no longer reports one,
/// and the kernel heights looked up for entries the library has no height
/// for. [chainHeight] is used for a confirmed entry with no height at all
/// and no kernel to look up, such as funds found by a scan. One with a
/// kernel stays unconfirmed until its kernel height is known: the chain
/// height when it was first seen can be far above the block it is in.
/// [estimateBlockTime] dates the entries a scan found (see [_timestamp]).
List<TransactionV2> mapGrinTransactions({
  required List<GrinTxLogEntry> entries,
  required String walletId,
  required String? ownAddress,
  required Map<String, int?> storedHeights,
  required int chainHeight,
  required int fractionDigits,
  required String? logEpoch,
  int Function(int height)? estimateBlockTime,
}) {
  final groups = <String, List<GrinTxLogEntry>>{};
  for (final entry in entries) {
    groups
        .putIfAbsent(grinTxid(entry, logEpoch: logEpoch), () => [])
        .add(entry);
  }

  return [
    for (final MapEntry(key: txid, value: group) in groups.entries)
      _mapGroup(
        txid: txid,
        group: _withoutSuperseded(group),
        walletId: walletId,
        ownAddress: ownAddress,
        storedHeight: storedHeights[txid],
        chainHeight: chainHeight,
        fractionDigits: fractionDigits,
        estimateBlockTime: estimateBlockTime,
      ),
  ];
}

/// When [entry] happened, in seconds since the epoch.
///
/// The log dates an entry when the wallet wrote it. A restored wallet's
/// scan writes every entry it finds, without a slate, at the time of the
/// restore. A live wallet logs one without a slate, such as a coinbase,
/// soon after its block, so one logged more than a day after its block's
/// estimated time was found by a scan and takes that time instead.
int _timestamp(
  GrinTxLogEntry entry,
  int? height,
  int Function(int height)? estimateBlockTime,
) {
  final logged = entry.creationTime.millisecondsSinceEpoch ~/ 1000;
  if (entry.slateId != null || height == null || estimateBlockTime == null) {
    return logged;
  }
  final mined = estimateBlockTime(height);
  return logged - mined > 86400 ? mined : logged;
}

/// Drops a cancelled entry that a later entry of the same direction
/// replaced, so each direction counts once.
///
/// The library refuses an S1 that the wallet already received, unless that
/// receive was cancelled. Receiving it again then logs another entry under
/// the same slate id. Only a live entry holds funds; with none, the latest
/// cancelled one stands for the transaction.
List<GrinTxLogEntry> _withoutSuperseded(List<GrinTxLogEntry> group) {
  if (group.length < 2) return group;
  bool replaced(GrinTxLogEntry e) {
    final live = switch (e.type) {
      GrinTxType.txSentCancelled => GrinTxType.txSent,
      GrinTxType.txReceivedCancelled => GrinTxType.txReceived,
      _ => null,
    };
    if (live == null) return false;
    return group.any(
      (other) =>
          other.type == live || (other.type == e.type && other.id > e.id),
    );
  }

  return [
    for (final e in group)
      if (!replaced(e)) e,
  ];
}

TransactionV2 _mapGroup({
  required String txid,
  required List<GrinTxLogEntry> group,
  required String walletId,
  required String? ownAddress,
  required int? storedHeight,
  required int chainHeight,
  required int fractionDigits,
  required int Function(int height)? estimateBlockTime,
}) {
  final sent = group.where((e) => _isSendType(e.type)).firstOrNull;
  final received = group.where((e) => _isReceiveType(e.type)).firstOrNull;
  final primary = sent ?? received ?? group.first;
  final selfSend = sent != null && received != null;

  final debited = group.fold(BigInt.zero, (p, e) => p + e.amountDebited);
  final credited = group.fold(BigInt.zero, (p, e) => p + e.amountCredited);
  final fee = sent?.fee ?? primary.fee ?? BigInt.zero;
  final counterparty = group
      .map((e) => e.counterpartyAddress)
      .whereType<String>()
      .firstOrNull;

  final TransactionType type;
  if (selfSend) {
    final toSelf = counterparty == null || counterparty == ownAddress;
    type = toSelf
        ? TransactionType.sentToSelf
        : (credited > debited
              ? TransactionType.incoming
              : TransactionType.outgoing);
  } else {
    type = switch (primary.type) {
      GrinTxType.txReceived ||
      GrinTxType.confirmedCoinbase ||
      GrinTxType.txReceivedCancelled => TransactionType.incoming,
      GrinTxType.txSent ||
      GrinTxType.txSentCancelled => TransactionType.outgoing,
      GrinTxType.txReverted =>
        primary.netAmount > BigInt.zero
            ? TransactionType.incoming
            : TransactionType.outgoing,
      GrinTxType.unknown => TransactionType.unknown,
    };
  }

  final isCoinbase = primary.type == GrinTxType.confirmedCoinbase;
  // A self-send is cancelled once both halves are: a half that is not may
  // still hold outputs, and the row has to stay cancellable for it.
  final cancelled = group.every((e) => e.type.isCancelled);
  final reverted = group.any((e) => e.type == GrinTxType.txReverted);
  final confirmed = group.every((e) => e.confirmed) && !cancelled && !reverted;

  final kernelExcess = group
      .map((e) => e.kernelExcess)
      .whereType<String>()
      .firstOrNull;

  int? height;
  if (confirmed) {
    height =
        group.map((e) => e.confirmedHeight).whereType<int>().firstOrNull ??
        storedHeight ??
        (chainHeight > 0 && kernelExcess == null ? chainHeight : null);
  }

  final inputs = <InputV2>[
    if (isCoinbase)
      InputV2.isarCantDoRequiredInDefaultConstructor(
        scriptSigHex: null,
        scriptSigAsm: null,
        sequence: null,
        outpoint: null,
        addresses: const [],
        valueStringSats: "0",
        witness: null,
        innerRedeemScriptAsm: null,
        coinbase: "grin",
        walletOwns: false,
      ),
    if (debited > BigInt.zero)
      InputV2.isarCantDoRequiredInDefaultConstructor(
        scriptSigHex: null,
        scriptSigAsm: null,
        sequence: null,
        outpoint: null,
        addresses: [?ownAddress],
        valueStringSats: debited.toString(),
        witness: null,
        innerRedeemScriptAsm: null,
        coinbase: null,
        walletOwns: true,
      ),
  ];

  final paid = debited - credited - fee;
  final outputs = <OutputV2>[
    if (credited > BigInt.zero)
      OutputV2.isarCantDoRequiredInDefaultConstructor(
        scriptPubKeyHex: "00",
        valueStringSats: credited.toString(),
        addresses: [?ownAddress],
        walletOwns: true,
      ),
    if (type == TransactionType.outgoing && paid > BigInt.zero)
      OutputV2.isarCantDoRequiredInDefaultConstructor(
        scriptPubKeyHex: "00",
        valueStringSats: paid.toString(),
        addresses: [?counterparty],
        walletOwns: false,
      ),
  ];

  // The library exports a proof only with both signatures and the kernel,
  // and from the row that holds it.
  final proofOwner = group
      .where(
        (e) =>
            e.paymentProof != null &&
            e.paymentProof!.receiverSignaturePresent &&
            e.paymentProof!.senderSignaturePresent &&
            e.kernelExcess != null,
      )
      .firstOrNull;
  final otherData = <String, dynamic>{
    TxV2OdKeys.isGrinTransaction: true,
    TxV2OdKeys.slateId: primary.slateId,
    TxV2OdKeys.isCancelled: cancelled,
    TxV2OdKeys.isReverted: reverted,
    TxV2OdKeys.grinLogIds: [for (final e in group) e.id],
    TxV2OdKeys.grinSlateState: primary.slateState?.wireName,
    TxV2OdKeys.grinHasStoredTx: group.any((e) => e.hasStoredTx),
    TxV2OdKeys.grinKernelExcess: kernelExcess,
    TxV2OdKeys.grinTtlCutoff: primary.ttlCutoffHeight,
    TxV2OdKeys.grinHasPaymentProof: proofOwner != null,
    TxV2OdKeys.grinPaymentProofLogId: proofOwner?.id,
    TxV2OdKeys.counterpartyAddress: counterparty,
    TxV2OdKeys.overrideFee: Amount(
      rawValue: fee,
      fractionDigits: fractionDigits,
    ).toJsonString(),
  };

  return TransactionV2(
    walletId: walletId,
    blockHash: null,
    hash: kernelExcess ?? txid,
    txid: txid,
    timestamp: _timestamp(primary, height, estimateBlockTime),
    height: height,
    inputs: List.unmodifiable(inputs),
    outputs: List.unmodifiable(outputs),
    version: 0,
    type: type,
    subType: TransactionSubType.none,
    otherData: jsonEncode(otherData),
  );
}
