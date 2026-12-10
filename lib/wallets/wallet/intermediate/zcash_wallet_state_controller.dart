import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

import '../../../models/balance.dart';
import '../../../models/isar/models/blockchain_data/transaction.dart';
import '../../../models/isar/models/blockchain_data/v2/input_v2.dart';
import '../../../models/isar/models/blockchain_data/v2/output_v2.dart';
import '../../../models/isar/models/blockchain_data/v2/transaction_v2.dart';
import '../../../utilities/amount/amount.dart';
import 'zcash_account_session.dart';
import 'zcash_transparent_receiver_discovery.dart';
import 'zcash_wallet_state.dart';

/// The transparent refresh of [state]. The outputs in [knownSpentOutpoints]
/// have their spends in the history the refresh read by address, so their
/// blocks need not be read.
typedef ZcashTransparentRefreshCallback =
    Future<zcash.ZcashTransparentRefresh> Function(
      zcash.ZcashTransparentState state,
      Set<String> knownSpentOutpoints,
    );

typedef ZcashTransparentActivityCallback =
    Future<ZcashTransparentActivityResult> Function(
      List<String> addresses,
      int startHeight,
      int chainHeight,
    );

class ZcashRecoveryLimitException implements Exception {
  const ZcashRecoveryLimitException({
    required this.attempts,
    required this.cause,
  });

  final int attempts;
  final Object cause;

  @override
  String toString() =>
      'ZcashRecoveryLimitException: refused another recovery after '
      '$attempts attempts in one refresh: $cause';
}

/// The node answers for a chain that ends well below what this wallet has
/// scanned: it is still syncing, or it is stuck.
class ZcashNodeBehindException implements Exception {
  const ZcashNodeBehindException({
    required this.nodeHeight,
    required this.walletHeight,
  });

  final int nodeHeight;
  final int walletHeight;

  @override
  String toString() =>
      'The node is at block $nodeHeight, and this wallet has synced to block '
      '$walletHeight. Try again later, or use another node.';
}

/// How many blocks below the tip a send takes its anchor from. A
/// transaction built on the tree of the tip block can never be mined once
/// that block is replaced, and its notes then stay held until it expires.
/// A note is spendable once it is this many blocks below the tip.
const zcashAnchorDepth = 3;

class ZcashWalletSnapshot {
  const ZcashWalletSnapshot({
    required this.chainHeight,
    required this.balance,
    required this.history,
    this.blockTimes = const {},
    this.transparentAddresses = const {},
    this.spendableNotes = const {},
    this.spendableIronwood,
    this.unanchoredNotes = const {},
    this.transparentCoins = const {},
    this.saplingNotes = const {},
    this.ironwoodReceived = const {},
    this.orchardNotes = const {},
  });

  /// What each transaction paid to the wallet's Ironwood notes, by protocol
  /// txid: the part of a transfer from Orchard that was moved, which the
  /// history adds up with the Orchard change.
  final Map<String, int> ironwoodReceived;

  /// The [ironwoodReceived] of [state].
  static Map<String, int> ironwoodReceivedOf(zcash.ZcashWalletSyncState state) {
    final mined = state.minedHistory;
    if (mined != null) {
      return {
        for (final row in mined.entries)
          if ((row.ironwoodReceived ?? 0) > 0)
            row.protocolTxid: row.ironwoodReceived!,
      };
    }
    final received = <String, int>{};
    for (final note in state.ironwood.notes) {
      received[note.tx] = (received[note.tx] ?? 0) + note.value;
    }
    return received;
  }

  /// The nullifiers of the wallet's unspent Orchard notes. A transfer from
  /// Orchard that is not mined spends one of them, and one whose note is
  /// gone from here was spent by another transaction.
  final Set<String> orchardNotes;

  /// The [orchardNotes] of [state].
  static Set<String> orchardNotesOf(zcash.ZcashWalletSyncState state) {
    final spent = {for (final spend in state.orchard.spends) spend.nullifier};
    return {
      for (final note in state.orchard.notes)
        if (note.nullifier != null && !spent.contains(note.nullifier))
          note.nullifier!,
    };
  }

  /// What [saved] holds of the wallet.
  factory ZcashWalletSnapshot.of(ZcashPersistedWalletState saved) {
    final state = saved.syncState;
    return ZcashWalletSnapshot(
      chainHeight: saved.observedChainHeight,
      balance: state.balance(),
      history: state.history(),
      blockTimes: saved.blockTimes,
      transparentAddresses: state.transparent.addresses.toSet(),
      spendableNotes: spendableNotesOf(state),
      spendableIronwood: saved.spendableIronwood,
      unanchoredNotes: unanchoredNotesOf(state, saved.observedChainHeight),
      transparentCoins: transparentCoinsOf(state),
      saplingNotes: saplingNotesOf(state),
      ironwoodReceived: ironwoodReceivedOf(state),
      orchardNotes: orchardNotesOf(state),
    );
  }

  /// The [spendableNotes] of [state].
  static Map<String, int> spendableNotesOf(zcash.ZcashWalletSyncState state) {
    final spent = {for (final spend in state.ironwood.spends) spend.nullifier};
    return {
      for (final note in state.ironwood.notes)
        if (note.nullifier != null &&
            note.commitmentPosition != null &&
            !spent.contains(note.nullifier))
          note.nullifier!: note.value,
    };
  }

  final int chainHeight;
  final zcash.ZcashAccountBalance balance;
  final zcash.ZcashTransactionHistory history;

  /// The header time, in seconds, of the blocks that hold the wallet's
  /// shielded transactions, by height.
  final Map<int, int> blockTimes;

  /// The transparent addresses the wallet watches: those it shows, and
  /// those its scan of the gap limit found used.
  final Set<String> transparentAddresses;

  /// The value of each note a send can spend, by nullifier: the unspent
  /// Ironwood notes. Funds of the other pools count towards the total only.
  ///
  final Map<String, int> spendableNotes;

  /// The upstream four-confirmation balance excludes pending spends, locks
  /// and uneconomic notes. Stack additionally tracks local reservations.
  final int? spendableIronwood;

  /// The nullifiers of the [spendableNotes] that are above the anchor of a
  /// send prepared now, see [zcashAnchorDepth]. They are pending until the
  /// chain has grown past them.
  final Set<String> unanchoredNotes;

  /// The value of each unspent Sapling note, by nullifier. A send cannot
  /// spend them. A move to Ironwood can, and while it is not mined its
  /// record names them.
  final Map<String, int> saplingNotes;

  /// The [saplingNotes] of [state].
  static Map<String, int> saplingNotesOf(zcash.ZcashWalletSyncState state) {
    final spent = {for (final spend in state.sapling.spends) spend.nullifier};
    return {
      for (final note in state.sapling.notes)
        if (note.nullifier != null && !spent.contains(note.nullifier))
          note.nullifier!: note.value,
    };
  }

  /// The wallet's unspent transparent coins, as `txid:index`. A move that
  /// is not mined spends some of them, and one whose coins are gone from
  /// here was spent by another transaction.
  final Set<String> transparentCoins;

  /// The [transparentCoins] of [state].
  static Set<String> transparentCoinsOf(zcash.ZcashWalletSyncState state) => {
    for (final coin in state.transparent.unspentOutputs)
      '${coin.txid}:${coin.outputIndex}',
  };

  /// The [unanchoredNotes] of [state] at [chainHeight].
  static Set<String> unanchoredNotesOf(
    zcash.ZcashWalletSyncState state,
    int chainHeight, {
    int anchorDepth = zcashAnchorDepth,
  }) => {
    for (final note in state.ironwood.notes)
      if (note.nullifier != null && note.height > chainHeight - anchorDepth)
        note.nullifier!,
  };
}

class ZcashStackStateMapper {
  const ZcashStackStateMapper({required this.walletId});

  static const _fractionDigits = 8;
  static const unknownTimestampSentinel = 0;
  static const unknownVersionSentinel = -1;

  /// [TransactionV2.otherData] key: the value pools a transaction touched.
  static const poolsKey = 'zcashPools';

  /// [TransactionV2.otherData] key: set when the fee of a transaction is not
  /// known, as for one the wallet received. Its stored fee of 0 is then not
  /// a fee to show.
  static const feeUnknownKey = 'zcashFeeUnknown';

  /// Whether the fee of [tx] is not known, see [feeUnknownKey].
  static bool isFeeUnknown(TransactionV2 tx) {
    final otherData = tx.otherData;
    if (otherData == null) return false;
    final decoded = jsonDecode(otherData);
    return decoded is Map && decoded[feeUnknownKey] == true;
  }

  final String walletId;

  /// The balance of [snapshot] after the wallet's own sends that are not
  /// mined, see [unminedSends].
  ///
  /// The scanned state still counts the notes such a send spends. They leave
  /// the spendable balance, the fee and what is paid to others leave the
  /// total, and the rest is pending until a block holds it: the change, and
  /// what the send pays to [ownAddresses], the wallet's own.
  ///
  /// A note above the anchor of a send, see [zcashAnchorDepth], is pending
  /// too.
  ///
  /// [unminedMoves] are the recorded moves whose coins the state still
  /// counts. One that no block of the history holds spends them: its fee
  /// leaves the total, and what it moves is pending. One that a block holds
  /// already counts in Ironwood, and its coins were read before that block,
  /// as while the node's answer for them is behind: they leave the total.
  Balance balance(
    ZcashWalletSnapshot snapshot, {
    List<zcash.ZcashWalletSend> pendingSends = const [],
    Set<String> ownAddresses = const {},
    List<ZcashUnminedMove> unminedMoves = const [],
  }) {
    Amount amount(int value) =>
        Amount(rawValue: BigInt.from(value), fractionDigits: _fractionDigits);

    var total = snapshot.balance.totalZatoshis;
    var spendable = snapshot.spendableNotes.values.fold(
      0,
      (sum, value) => sum + value,
    );
    var pendingChange = 0;
    for (final nullifier in snapshot.unanchoredNotes) {
      final young = snapshot.spendableNotes[nullifier] ?? 0;
      spendable -= young;
      pendingChange += young;
    }
    final unmined = unminedSends(
      snapshot.history,
      pendingSends,
      snapshot.chainHeight,
    );
    for (final record in unmined) {
      // A move from Sapling spends notes that were never spendable: what it
      // moves goes from the rest of the total to pending.
      final fromSapling = record.source == zcash.ZcashSendSource.sapling;
      final source = fromSapling
          ? snapshot.saplingNotes
          : snapshot.spendableNotes;
      var notes = 0;
      // Those of its notes that are still counted as spendable. A note that
      // a reorganisation moved above the anchor is pending already.
      var held = 0;
      for (final nullifier in record.nullifiers) {
        final value = source[nullifier] ?? 0;
        notes += value;
        if (!fromSapling && !snapshot.unanchoredNotes.contains(nullifier)) {
          held += value;
        }
      }
      // Its notes are spent or unknown to this state: nothing to adjust.
      if (notes < record.amountZatoshis + record.feeZatoshis) continue;
      // What it pays to the wallet's own addresses stays in the total. Only
      // what it pays to Ironwood will be spendable: a payment to the
      // wallet's own Sapling or transparent address is not pending.
      var leaving = record.feeZatoshis;
      var stays = 0;
      for (final output in record.payments) {
        if (!_isOwn(output, ownAddresses)) {
          leaving += output.amountZatoshis;
        } else if (output.pool != zcash.ProposalOutputPool.ironwood) {
          stays += output.amountZatoshis;
        }
      }
      total -= leaving;
      spendable -= held;
      pendingChange += (fromSapling ? notes : held) - leaving - stays;
    }
    final mined = {
      for (final entry in snapshot.history.entries) entry.txid.toLowerCase(),
    };
    for (final move in unminedMoves) {
      if (mined.contains(move.txid.toLowerCase())) {
        total -= move.movedZatoshis + move.feeZatoshis;
        continue;
      }
      total -= move.feeZatoshis;
      pendingChange += move.movedZatoshis;
    }
    // The database already excludes submitted inputs. Intersect the
    // resulting limits after accounting for the local holds once.
    final available = snapshot.spendableIronwood;
    if (available != null && spendable > available) spendable = available;
    return Balance(
      total: amount(total),
      spendable: amount(spendable),
      blockedTotal: amount(total - spendable - pendingChange),
      pendingSpendable: amount(pendingChange),
    );
  }

  /// The wallet's own sends that were submitted and that no block of
  /// [history] holds, as long as one still could at [chainHeight].
  static List<zcash.ZcashWalletSend> unminedSends(
    zcash.ZcashTransactionHistory history,
    List<zcash.ZcashWalletSend> pendingSends,
    int chainHeight,
  ) {
    final mined = {
      for (final entry in history.entries) entry.txid.toLowerCase(),
    };
    return [
      for (final record in pendingSends)
        if (!mined.contains(record.txid.toLowerCase()) &&
            !record.isExpiredAt(chainHeight))
          record,
    ];
  }

  /// The wallet's own sends that were submitted and that no block of
  /// [history] holds, and none can any more at [chainHeight]. They stay
  /// listed, as expired, and count for nothing in the balance.
  static List<zcash.ZcashWalletSend> expiredSends(
    zcash.ZcashTransactionHistory history,
    List<zcash.ZcashWalletSend> pendingSends,
    int chainHeight,
  ) {
    final mined = {
      for (final entry in history.entries) entry.txid.toLowerCase(),
    };
    return [
      for (final record in pendingSends)
        if (!mined.contains(record.txid.toLowerCase()) &&
            record.isExpiredAt(chainHeight))
          record,
    ];
  }

  /// [row], of a transaction that can no longer be mined, marked so that
  /// the history says it expired.
  static TransactionV2 _expired(TransactionV2 row) => row.copyWith(
    otherData: jsonEncode({
      ...(jsonDecode(row.otherData!) as Map<String, dynamic>),
      TxV2OdKeys.isExpired: true,
    }),
  );

  /// The scanned [history] as Stack transactions, followed by the wallet's
  /// own sends that were submitted and that no block holds: those that may
  /// still be mined at [chainHeight], and those that expired, as such.
  ///
  /// [timestamps] is keyed by txid. Shielded history carries no block time,
  /// and a send that is not mined has none: the caller supplies both.
  ///
  /// A send that pays [ownAddresses] only, as a move of funds to Ironwood
  /// does, is a transfer to self. [moveFees] has the fee of each move of
  /// transparent coins, by txid: the wallet has no other record of them.
  /// [moveAmounts] has what each move brought to Ironwood.
  /// A transfer from Orchard that the wallet has no record of, as in a
  /// wallet restored from its phrase, is known by its shape: it spends
  /// Orchard notes, pays notes of the wallet only, Ironwood among them, and
  /// what it spends less what comes back is the fee of a ZIP 318
  /// transfer. [ironwoodReceived] has what each transaction paid to
  /// Ironwood, by protocol txid, which is what such a transfer moved. So is
  /// a note preparation of a migration: from NU6.3, at
  /// [nu63ActivationHeight], it spends Orchard notes and pays Orchard notes
  /// of the wallet only, and what it spends less what comes back is the
  /// fee of a ZIP 318 preparation.
  /// Those of [unminedMoves] that [history] does not hold are listed as not
  /// confirmed.
  /// Those of [expiredMoves] that it does not hold are listed as expired.
  List<TransactionV2> transactions(
    zcash.ZcashTransactionHistory history, {
    List<zcash.ZcashWalletSend> pendingSends = const [],
    Map<String, int> timestamps = const {},
    int? chainHeight,
    Set<String> ownAddresses = const {},
    List<ZcashUnminedMove> expiredMoves = const [],
    Map<String, int> moveFees = const {},
    Map<String, int> moveAmounts = const {},
    List<ZcashUnminedMove> unminedMoves = const [],
    Map<String, int> ironwoodReceived = const {},
    int? nu63ActivationHeight,
    String network = 'regtest',
  }) {
    final mined = {
      for (final entry in history.entries) entry.txid.toLowerCase(),
    };
    final pendingByTxid = {
      for (final record in pendingSends) record.txid.toLowerCase(): record,
    };
    return [
      for (final entry in history.entries)
        _transaction(
          entry,
          pendingByTxid[entry.txid.toLowerCase()],
          timestamps[entry.txid],
          ownAddresses,
          moveFees[entry.txid.toLowerCase()],
          moveAmounts[entry.txid.toLowerCase()],
          ironwoodReceived[entry.protocolTxid],
          nu63ActivationHeight,
          network,
        ),
      if (chainHeight != null)
        for (final record in expiredSends(history, pendingSends, chainHeight))
          _expired(_unminedSend(record, timestamps[record.txid], ownAddresses)),
      if (chainHeight != null)
        for (final record in unminedSends(history, pendingSends, chainHeight))
          _unminedSend(record, timestamps[record.txid], ownAddresses),
      for (final move in unminedMoves)
        if (!mined.contains(move.txid)) _unminedMove(move, timestamps),
      for (final move in expiredMoves)
        if (!mined.contains(move.txid))
          _expired(_unminedMove(move, timestamps)),
    ];
  }

  /// A move to the wallet's own Ironwood receiver that no block holds yet.
  TransactionV2 _unminedMove(ZcashUnminedMove move, Map<String, int> times) =>
      TransactionV2(
        walletId: walletId,
        blockHash: null,
        hash: move.txid,
        txid: move.txid,
        timestamp: times[move.txid] ?? unknownTimestampSentinel,
        height: null,
        inputs: [_input(move.movedZatoshis + move.feeZatoshis)],
        outputs: [_output(move.movedZatoshis, walletOwns: true)],
        version: unknownVersionSentinel,
        type: TransactionType.sentToSelf,
        subType: TransactionSubType.none,
        otherData: _otherData(
          feeZatoshis: move.feeZatoshis,
          pools: [move.pool],
        ),
      );

  /// Whether [payment] is to one of [addresses], the wallet's own, or to its
  /// internal address, which the database does not name.
  static bool _isOwn(zcash.ZcashWalletPayment payment, Set<String> addresses) =>
      payment.address == null || addresses.contains(payment.address);

  TransactionV2 _transaction(
    zcash.ZcashHistoryEntry entry,
    zcash.ZcashWalletSend? pending,
    int? timestamp,
    Set<String> ownAddresses,
    int? moveFee,
    int? moveAmount,
    int? ironwoodReceived,
    int? nu63ActivationHeight,
    String network,
  ) {
    if (pending == null && moveFee == null && moveAmount == null) {
      if (isUnrecordedOrchardTransfer(
        entry,
        ironwoodReceived,
        network: network,
      )) {
        moveFee = entry.feeZatoshis ?? -entry.netZatoshis;
        moveAmount =
            entry.poolCrossingValue ??
            entry.ironwoodReceived ??
            ironwoodReceived;
      } else if (isUnrecordedOrchardPreparation(
        entry,
        nu63ActivationHeight,
        network: network,
      )) {
        moveFee = entry.feeZatoshis ?? -entry.netZatoshis;
      }
    }
    // Compact history can lack the fee. When the wallet has no local
    // record either, the displayed amount includes that unknown fee.
    final feeZatoshis = entry.feeZatoshis ?? pending?.feeZatoshis ?? moveFee;
    // A move whose coins were read before the block that holds it, as while
    // the node's answer for them is behind: the history has only what it
    // brought to Ironwood, and the coins it spent are what it moved and its
    // fee.
    final spentZatoshis =
        moveFee != null &&
            entry.spentZatoshis == 0 &&
            entry.receivedZatoshis > 0
        ? entry.receivedZatoshis + moveFee
        : entry.spentZatoshis;
    final externalZatoshis = pending == null
        ? spentZatoshis - entry.receivedZatoshis - (feeZatoshis ?? 0)
        : _paidToOthers(pending, ownAddresses);
    // All that was spent came back, less a fee that is known.
    final toSelf =
        spentZatoshis > 0 &&
        entry.unvaluedSpends == 0 &&
        entry.receivedZatoshis > 0 &&
        feeZatoshis != null &&
        externalZatoshis <= 0;
    return TransactionV2(
      walletId: walletId,
      blockHash: entry.blockHash,
      hash: entry.txid,
      txid: entry.txid,
      timestamp: entry.timestamp ?? timestamp ?? unknownTimestampSentinel,
      height: entry.height,
      inputs: [if (spentZatoshis > 0) _input(spentZatoshis)],
      // Exact shielded recipients, per-output values, and memos remain only in
      // the encrypted wallet database. MainDB is not
      // encrypted, so its durable history contains one address-free aggregate
      // output instead of privacy-sensitive ZIP-321 payment details.
      outputs: [
        if (entry.isOutgoing && externalZatoshis > 0)
          _output(externalZatoshis, walletOwns: false),
        // What the wallet sent to itself, not the change with it.
        if (toSelf && pending != null)
          _output(pending.amountZatoshis, walletOwns: true)
        // What a recorded move moved, not the change with it either.
        else if (toSelf && moveAmount != null)
          _output(moveAmount, walletOwns: true)
        else if (entry.receivedZatoshis > 0)
          _output(entry.receivedZatoshis, walletOwns: true),
      ],
      version: unknownVersionSentinel,
      type: toSelf
          ? TransactionType.sentToSelf
          : entry.isOutgoing
          ? TransactionType.outgoing
          : TransactionType.incoming,
      subType: TransactionSubType.none,
      otherData: _otherData(
        feeZatoshis: feeZatoshis,
        pools: entry.pools.toList()..sort(),
      ),
    );
  }

  /// Whether [entry], which paid [ironwoodReceived] to the wallet's Ironwood
  /// notes, has the shape of a ZIP 318 transfer from Orchard to the wallet's
  /// own Ironwood receiver. See [transactions].
  static bool isUnrecordedOrchardTransfer(
    zcash.ZcashHistoryEntry entry,
    int? ironwoodReceived, {
    String network = 'regtest',
  }) {
    // ZIP 318 classification is append-only. An unrecognized code, like
    // zero, supplies no evidence for releasing the memo privacy guard.
    switch (entry.zip318Kind) {
      case 3:
        return true;
      case 1 || 2:
        return false;
    }
    return (entry.ironwoodReceived ?? ironwoodReceived ?? 0) > 0 &&
        entry.unvaluedSpends == 0 &&
        entry.pools.contains('orchard') &&
        entry.pools.every((pool) => pool == 'orchard' || pool == 'ironwood') &&
        _paysMigrationFee(entry, network, preparation: false);
  }

  /// Whether [entry] has the shape of a ZIP 318 note preparation: from
  /// NU6.3, at [nu63ActivationHeight], an Orchard bundle pays only the
  /// addresses its notes were spent from, and a preparation pays the
  /// wallet's own Orchard notes, less the fee of its 16 actions. See
  /// [transactions].
  static bool isUnrecordedOrchardPreparation(
    zcash.ZcashHistoryEntry entry,
    int? nu63ActivationHeight, {
    String network = 'regtest',
  }) {
    switch (entry.zip318Kind) {
      case 2:
        return true;
      case 1 || 3:
        return false;
    }
    return nu63ActivationHeight != null &&
        entry.height >= nu63ActivationHeight &&
        entry.unvaluedSpends == 0 &&
        entry.receivedZatoshis > 0 &&
        entry.pools.length == 1 &&
        entry.pools.contains('orchard') &&
        _paysMigrationFee(entry, network, preparation: true);
  }

  // A step signed before the reduction can still be mined at the old fee.
  // Only query the native rate for a candidate with a smaller difference.
  static bool _paysMigrationFee(
    zcash.ZcashHistoryEntry entry,
    String network, {
    required bool preparation,
  }) {
    final paid = -entry.netZatoshis;
    final legacy = preparation
        ? zcash.zip318PreparationFeeZatoshis
        : zcash.zip318TransferFeeZatoshis;
    if (paid <= 0 ||
        paid > legacy ||
        entry.height <= 0 ||
        entry.height > 0xffffffff) {
      return false;
    }
    if (paid == legacy) return true;
    final fees = zcash.NativeZcashFees(
      network: network,
      targetHeight: entry.height,
    );
    return paid == (preparation ? fees.preparation : fees.transfer);
  }

  /// A submitted send that no block contains yet. Its change is not known
  /// until it is mined, so the row carries the payment and the fee only.
  TransactionV2 _unminedSend(
    zcash.ZcashWalletSend record,
    int? timestamp,
    Set<String> ownAddresses,
  ) {
    final paymentZatoshis = record.amountZatoshis;
    final toSelf = record.payments.every(
      (payment) => _isOwn(payment, ownAddresses),
    );
    // A send that pays the wallet as well as others: what it pays the wallet
    // is received, and not sent.
    final externalZatoshis = _paidToOthers(record, ownAddresses);
    final ownZatoshis = paymentZatoshis - externalZatoshis;
    return TransactionV2(
      walletId: walletId,
      blockHash: null,
      hash: record.txid,
      txid: record.txid,
      timestamp: timestamp ?? unknownTimestampSentinel,
      height: null,
      inputs: [_input(paymentZatoshis + record.feeZatoshis)],
      outputs: [
        if (externalZatoshis > 0) _output(externalZatoshis, walletOwns: false),
        if (ownZatoshis > 0) _output(ownZatoshis, walletOwns: true),
      ],
      version: unknownVersionSentinel,
      type: toSelf ? TransactionType.sentToSelf : TransactionType.outgoing,
      subType: TransactionSubType.none,
      otherData: _otherData(
        feeZatoshis: record.feeZatoshis,
        pools: [record.source.name],
      ),
    );
  }

  /// What [record] pays, leaving out what it pays to [own] addresses.
  static int _paidToOthers(zcash.ZcashWalletSend record, Set<String> own) =>
      record.payments
          .where((payment) => !_isOwn(payment, own))
          .fold(0, (total, payment) => total + payment.amountZatoshis);

  static InputV2 _input(int zatoshis) =>
      InputV2.isarCantDoRequiredInDefaultConstructor(
        scriptSigHex: null,
        scriptSigAsm: null,
        sequence: null,
        outpoint: null,
        addresses: const [],
        valueStringSats: zatoshis.toString(),
        witness: null,
        innerRedeemScriptAsm: null,
        coinbase: null,
        walletOwns: true,
      );

  static OutputV2 _output(int zatoshis, {required bool walletOwns}) =>
      OutputV2.isarCantDoRequiredInDefaultConstructor(
        scriptPubKeyHex: '',
        valueStringSats: zatoshis.toString(),
        addresses: const [],
        walletOwns: walletOwns,
      );

  static String _otherData({
    required int? feeZatoshis,
    required List<String> pools,
  }) => jsonEncode({
    // Always set: without it TransactionV2 derives the fee from inputs and
    // outputs, which a received transaction does not have.
    TxV2OdKeys.overrideFee: Amount(
      rawValue: BigInt.from(feeZatoshis ?? 0),
      fractionDigits: _fractionDigits,
    ).toJsonString(),
    poolsKey: pools,
    if (feeZatoshis == null) feeUnknownKey: true,
  });
}

/// A move to Ironwood that was handed to a node and may still be mined, as
/// the wallet recorded it.
typedef ZcashUnminedMove = ({
  String txid,
  int movedZatoshis,
  int feeZatoshis,
  String pool,
});

/// The times to store for the history of [snapshot] and for sends and
/// [unminedMoves] that are not mined, by txid, for
/// [ZcashStackStateMapper.transactions].
///
/// Shielded history carries no block time: it comes from the block times the
/// scan kept. A send or a move that is not mined keeps the time [stored] for
/// it, which is [now] the first time it is listed.
Map<String, int> zcashHistoryTimestamps({
  required ZcashWalletSnapshot snapshot,
  required List<zcash.ZcashWalletSend> pendingSends,
  required Map<String, TransactionV2> stored,
  required int now,
  List<ZcashUnminedMove> unminedMoves = const [],
}) {
  final timestamps = <String, int>{};
  // A send that expired before a block held it keeps its time as well.
  for (final record in ZcashStackStateMapper.expiredSends(
    snapshot.history,
    pendingSends,
    snapshot.chainHeight,
  )) {
    final row = stored[record.txid];
    timestamps[record.txid] = row != null && row.height == null
        ? row.timestamp
        : now;
  }
  final unmined = ZcashStackStateMapper.unminedSends(
    snapshot.history,
    pendingSends,
    snapshot.chainHeight,
  );
  for (final txid in [
    for (final record in unmined) record.txid,
    for (final move in unminedMoves) move.txid,
  ]) {
    final row = stored[txid];
    timestamps[txid] = row != null && row.height == null ? row.timestamp : now;
  }
  for (final entry in snapshot.history.entries) {
    final time = entry.timestamp ?? snapshot.blockTimes[entry.height];
    if (time != null) timestamps[entry.txid] = time;
  }
  return timestamps;
}

class _ZcashTransparentHistoryDiscovery {
  const _ZcashTransparentHistoryDiscovery({
    required this.transactions,
    required this.frontiers,
  });

  final List<ZcashAuthenticatedTransparentTransaction> transactions;
  final Map<String, int> frontiers;
}

Map<String, Object?> _prior(zcash.TreeState state) => {
  'height': state.height,
  'hash': state.hash,
  'sapling_tree': ?state.sapling?.finalState,
  'orchard_tree': ?state.orchard?.finalState,
  'ironwood_tree': ?state.ironwood?.finalState,
};

class ZcashWalletStateController {
  static const maximumRecoveryCyclesPerRefresh = 2;

  /// How many times one refresh syncs to the tip while blocks keep arriving
  /// between its shielded and its transparent pass.
  static const maximumTipRounds = 4;

  /// How far below this wallet's position a node may answer and the refresh
  /// still ends well. A server in front of several nodes answers from one
  /// that is a block behind now and then: there is nothing new to read, and
  /// the next refresh reads on.
  static const maximumNodeLag = 3;

  ZcashWalletStateController._(
    this._store,
    this._saved,
    this._source,
    this._ufvk,
    this._onProgress,
    this._rangeSize,
    this._refreshTransparent,
    this._transparentActivity,
    this._transparentDiscovery,
    this._accountMetadata,
    this._viewingKeys,
    this._birthdayHeight,
    this._saplingActivationHeight,

    this._loadBirthdayTreeState,
  );

  final ZcashEncryptedWalletStateStore _store;
  ZcashPersistedWalletState _saved;
  zcash.ZcashWalletSyncState get _state => _saved.syncState;
  final ZcashSyncDataSource _source;
  final String _ufvk;
  final void Function(int scannedThrough, int chainHeight)? _onProgress;
  final int _rangeSize;
  final ZcashTransparentRefreshCallback? _refreshTransparent;
  final ZcashTransparentActivityCallback? _transparentActivity;
  final ZcashTransparentReceiverDiscovery? _transparentDiscovery;
  final zcash.ZcashAccountMetadata? _accountMetadata;
  final zcash.ZcashViewingKeys? _viewingKeys;
  final int _birthdayHeight;
  final int? _saplingActivationHeight;
  final Future<zcash.TreeState> Function(int height) _loadBirthdayTreeState;

  Future<ZcashWalletSnapshot>? _refreshInFlight;

  /// Ends the wait for [_refreshInFlight]: see [close].
  Completer<ZcashWalletSnapshot>? _refreshEnd;
  static Future<ZcashWalletStateController> open({
    required ZcashEncryptedWalletStateStore store,
    required String accountFingerprint,
    required String network,
    required int birthdayHeight,
    required Future<zcash.TreeState> Function(int height) loadBirthdayTreeState,

    /// Where the chain's Sapling pool begins, when it is known. A wallet born
    /// there or before can hold nothing older, and scans from there.
    int? saplingActivationHeight,
    required String ufvk,
    required ZcashSyncDataSource source,
    void Function(int scannedThrough, int chainHeight)? onProgress,
    int rangeSize = 100,
    zcash.ZcashAccountMetadata? accountMetadata,
    zcash.ZcashViewingKeys? viewingKeys,
    Iterable<zcash.ZcashTransparentReceiver> additionalTransparentReceivers =
        const [],
    ZcashTransparentRefreshCallback? refreshTransparent,
    ZcashTransparentActivityCallback? transparentActivity,
    ZcashTransparentReceiverDiscovery? transparentDiscovery,

    /// Throws when the wallet no longer wants its state stored. Called
    /// before each write.
    void Function()? requireOpen,
  }) async {
    if (rangeSize < 1) throw ArgumentError.value(rangeSize, 'rangeSize');
    if (birthdayHeight < 1) {
      throw ArgumentError.value(
        birthdayHeight,
        'birthdayHeight',
        'must leave a preceding tree-state height',
      );
    }
    if ((accountMetadata == null) != (viewingKeys == null)) {
      throw ArgumentError(
        'accountMetadata and viewingKeys must be supplied together',
      );
    }
    if (transparentDiscovery != null &&
        (accountMetadata == null ||
            viewingKeys == null ||
            transparentActivity == null)) {
      throw ArgumentError(
        'transparent discovery requires account viewing material and an '
        'activity source',
      );
    }
    if (store.accountFingerprint != accountFingerprint ||
        store.network != network) {
      throw const ZcashStatePersistenceException(
        'wallet-state store context does not match the requested account',
      );
    }

    final startHeight =
        saplingActivationHeight != null &&
            birthdayHeight < saplingActivationHeight
        ? saplingActivationHeight
        : birthdayHeight;
    var persisted = await store.load();
    if (persisted == null) {
      // After a rescan the database still has the account and its birthday.
      final birthday = await store.birthday();
      if (birthday != null && birthday != startHeight) {
        throw const ZcashStatePersistenceException(
          'wallet state has another restore height',
        );
      }
      // At pool activation the first compact block supplies the hash of its
      // parent, and `_refresh` writes the account. An earlier tree state does
      // not exist on the server.
      final tree =
          birthday != null || startHeight <= (saplingActivationHeight ?? 0)
          ? null
          : await _treeStateAt(startHeight - 1, loadBirthdayTreeState);
      final state = zcash.ZcashWalletSyncState.atBirthday(
        nextHeight: startHeight,
        network: zcash.ZcashAddressNetwork.fromJson(network),
        accountFingerprint: accountFingerprint,
        transparent: accountMetadata == null || viewingKeys == null
            ? null
            : zcash.ZcashTransparentState.fromAccount(
                account: accountMetadata,
                viewingKeys: viewingKeys,
                additionalReceivers: additionalTransparentReceivers,
              ),
      );
      persisted = ZcashPersistedWalletState(
        syncState: state,
        observedChainHeight: startHeight - 1,
      );
      requireOpen?.call();
      await store.save(
        persisted,
        command: tree == null
            ? const {'op': 'write'}
            : {'op': 'initialize', 'ufvk': ufvk, 'birthday': _prior(tree)},
      );
    }
    if (persisted.syncState.accountFingerprint != accountFingerprint) {
      throw const ZcashStatePersistenceException(
        'wallet state belongs to a different account',
      );
    }
    if (persisted.syncState.nextHeight < birthdayHeight) {
      throw const ZcashStatePersistenceException(
        'wallet state precedes the validated restore height',
      );
    }
    if (accountMetadata != null && viewingKeys != null) {
      if (accountMetadata.fingerprint != accountFingerprint) {
        throw const ZcashStatePersistenceException(
          'native account metadata does not match the wallet fingerprint',
        );
      }
      persisted.syncState.transparent.registerAccountReceivers(
        account: accountMetadata,
        viewingKeys: viewingKeys,
        additionalReceivers: additionalTransparentReceivers,
      );
      requireOpen?.call();
    }

    return ZcashWalletStateController._(
      store,
      persisted,
      source,
      ufvk,
      onProgress,
      rangeSize,
      refreshTransparent,
      transparentActivity,
      transparentDiscovery,
      accountMetadata,
      viewingKeys,
      startHeight,
      saplingActivationHeight,
      loadBirthdayTreeState,
    );
  }

  int get observedChainHeight => _saved.observedChainHeight;
  ZcashWalletSnapshot get snapshot => ZcashWalletSnapshot.of(_saved);

  /// See [ZcashWalletSnapshot.spendableNotes].
  Map<String, int> get spendableNotes =>
      ZcashWalletSnapshot.spendableNotesOf(_state);

  /// See [ZcashWalletSnapshot.unanchoredNotes].
  Set<String> get unanchoredNotes =>
      ZcashWalletSnapshot.unanchoredNotesOf(_state, observedChainHeight);

  /// Whether the last sync reached the tip, and none has begun since.
  bool get synced => _synced;
  bool _synced = false;

  Future<ZcashWalletSnapshot> refresh() {
    final active = _refreshInFlight;
    if (active != null) return active;

    _synced = false;
    final end = _refreshEnd = Completer<ZcashWalletSnapshot>();
    final synced = _refresh().then((snapshot) {
      _synced = true;
      return snapshot;
    });
    final future = Future.any([synced, end.future]);
    _refreshInFlight = future;
    future.whenComplete(() {
      if (identical(_refreshInFlight, future)) {
        _refreshInFlight = null;
        _refreshEnd = null;
      }
    }).ignore();
    return future;
  }

  Future<ZcashWalletSnapshot> _refresh() async {
    final check = _requireOpen;
    check();
    if (_reloadRequired) await _reload();
    check();

    // A rejected batch or a reorg must start from the last committed
    // checkpoint on the next attempt.
    _reloadRequired = true;
    var rewinds = 0;
    var restarted = false;
    var rounds = 0;
    var progress = 0.0;
    _ZcashTransparentHistoryDiscovery? discovery;

    // The blocks of the node part from the wallet's at [height].
    Future<void> recover(int height, int birthday, int scanned) async {
      if (rewinds >= maximumRecoveryCyclesPerRefresh ||
          (restarted && scanned < birthday)) {
        throw ZcashRecoveryLimitException(
          attempts: rewinds,
          cause: StateError('another chain from block $height'),
        );
      }
      // A second attempt goes below what the first one settled on.
      await _rewind(
        min(height - 1, scanned) - 10 * rewinds++,
        birthday - 1,
        check,
      );
      restarted = _state.nextHeight == birthday;
      discovery = null;
    }

    while (true) {
      check();
      final (height: tip, hash: tipHash) = await _source.getTip();
      check();
      final next = await _nextRange(tip, check);
      var reached = next.scanned;
      var hash = next.hash;
      if (reached - tip > maximumNodeLag) {
        throw ZcashNodeBehindException(nodeHeight: tip, walletHeight: reached);
      }
      final command = <String, Object?>{'op': 'write'};
      if (next.range case (final start, final end)?) {
        final range = await _source.getBlockRange(start, end);
        check();
        if (range.blocks.length != end - start + 1) {
          throw StateError('Incomplete Zcash block range');
        }
        // The scan finds this too. The transparent refresh comes before the
        // last one, and has to be of the same chain.
        if (hash != null && _parentOf(range) != hash) {
          await recover(start, next.birthday, reached);
          continue;
        }
        // The database has the tree state of the birthday.
        final tree = start == next.birthday
            ? null
            : await _treeStateAt(start - 1, _source.getTreeState);
        check();
        final done = (end - next.birthday + 1) / (tip - next.birthday + 1);
        if (done > progress) {
          progress = done;
          _onProgress?.call(end, tip);
          check();
        }
        command.addAll({
          'op': 'scan',
          if (tree != null) 'prior': _prior(tree),
          'blocks': [
            for (final b in range.blocks) base64Encode(b.writeToBuffer()),
          ],
        });
        if (end < tip) {
          final reorg = await _save(command);
          if (reorg != null) await recover(reorg, next.birthday, reached);
          continue;
        }
        reached = end;
        hash = range.lastBlockHash;
      } else if (reached == tip && hash != null && hash != tipHash) {
        // The node can replace its last blocks without a higher tip. The block
        // decides, since a server may name its tip without a usable hash.
        final served = await _source.getBlockHash(tip);
        check();
        if (served != null && served != hash) {
          await recover(tip, next.birthday, reached);
          continue;
        }
      }

      final transparent = _state.transparent;
      if (transparent.addresses.isNotEmpty && reached == tip) {
        final refreshTransparent = _refreshTransparent;
        if (refreshTransparent == null) {
          throw StateError(
            'transparent receivers require lightwalletd transparent refresh',
          );
        }
        final found = await _discoverTransparentReceivers(tip, discovery);
        discovery = found;
        check();
        var refresh = await refreshTransparent(
          transparent,
          transparentOutpointsSpentIn(found.transactions),
        );
        check();
        if (refresh.chainHeight != tip ||
            (hash != null && refresh.chainTipHash != hash)) {
          if (++rounds < maximumTipRounds) {
            // The shielded range remains usable. A transparent answer
            // from another tip never advances the address frontiers.
            if (command['op'] == 'scan') {
              final reorg = await _save(command);
              if (reorg != null) {
                await recover(reorg, next.birthday, next.scanned);
              }
            }
            continue;
          }
          if (tip - refresh.chainHeight > maximumNodeLag) {
            throw ZcashNodeBehindException(
              nodeHeight: refresh.chainHeight,
              walletHeight: tip,
            );
          }
          if (refresh.chainHeight - tip > maximumNodeLag) {
            throw StateError('Inconsistent Zcash chain tips');
          }
        } else {
          refresh = mergeAuthenticatedTransparentHistory(
            state: transparent,
            refresh: refresh,
            transactions: found.transactions,
            firstHeight: _birthdayHeight,
            readThrough: _saved.transparentHistoryFrontiers,
          );
          transparent.applyRefresh(refresh);
          // WalletDb refuses a transaction that does nothing to the wallet,
          // which a spend of a coin from before the birthday is.
          final changing = {
            for (final output in transparent.outputs) ...[
              output.protocolTxid,
              ?output.spendingProtocolTxid,
            ],
          };
          final authenticated = [
            for (final tx in found.transactions)
              if (changing.contains(
                zcash.reverseTxidByteOrder(
                  normalizeZcashTransactionId(tx.summary.txid),
                ),
              ))
                tx,
          ];
          if (authenticated.isNotEmpty) {
            command['transparent_transactions'] = [
              for (final tx in authenticated)
                {
                  'height': tx.height,
                  'block_hash': tx.blockHash,
                  'txid': tx.summary.txid,
                  'hex': tx.rawTransactionHex,
                },
            ];
          }
          _saved = _saved.copyWith(
            transparentHistoryFrontiers: found.frontiers,
          );
        }
      }
      check();
      final reorg = await _save(command, observed: reached);
      if (reorg != null) {
        // The transparent refresh was of the chain that was not stored.
        await _reload();
        await recover(reorg, next.birthday, next.scanned);
        continue;
      }
      check();
      await _reload();
      _reloadRequired = false;
      check();
      return snapshot;
    }
  }

  bool _reloadRequired = false;

  Future<void> _reload() async {
    final saved = await _store.load();
    _requireOpen();
    if (saved == null) {
      throw const ZcashStatePersistenceException('missing wallet checkpoint');
    }
    _saved = saved;
  }

  Future<int?> _save(Map<String, Object?> command, {int? observed}) async {
    _requireOpen();
    _saved = _saved.copyWith(observedChainHeight: observed);
    return _store.save(_saved, command: command);
  }

  /// What the database wants scanned next on a chain that ends at [tip].
  Future<({int birthday, int scanned, String? hash, (int, int)? range})>
  _nextRange(int tip, void Function() check) async {
    var next = await _store.invoke({
      'op': 'next',
      'tip': tip,
      'limit': _rangeSize,
    });
    check();
    if (next['birthday'] == null) {
      if (tip < _birthdayHeight) {
        return (
          birthday: _birthdayHeight,
          scanned: _birthdayHeight - 1,
          hash: null,
          range: null,
        );
      }
      final prior = await _birthday(_birthdayHeight);
      check();
      await _store.invoke({
        'op': 'initialize',
        'ufvk': _ufvk,
        'birthday': prior,
      });
      check();
      next = await _store.invoke({
        'op': 'next',
        'tip': tip,
        'limit': _rangeSize,
      });
      check();
    }
    final birthday = next['birthday'] as int;
    final start = next['start'] as int?;
    return (
      birthday: birthday,
      scanned: next['scanned'] as int? ?? birthday - 1,
      hash: next['hash'] as String?,
      range: start == null ? null : (start, next['end'] as int),
    );
  }

  /// Takes the wallet back to the last block at or below [from] that the node
  /// has too. The database holds the hash of every block it scanned. When all
  /// of them were replaced, the wallet starts at its birthday again, with the
  /// tree state that the block before it has now.
  Future<void> _rewind(int from, int lowest, void Function() check) async {
    Future<bool> shared(int height) async {
      if (height == lowest) return true;
      check();
      final served = await _source.getBlockHash(height);
      check();
      return served != null && served == await _store.blockHash(height);
    }

    var parted = from + 1;
    var height = max(from, lowest);
    for (var step = 1; !await shared(height); step *= 2) {
      parted = height;
      height = max(height - step, lowest);
    }
    while (parted - height > 1) {
      final middle = (parted + height) ~/ 2;
      if (await shared(middle)) {
        height = middle;
      } else {
        parted = middle;
      }
    }
    final prior = height == lowest
        ? await _birthday(lowest + 1)
        : _prior(await _treeStateAt(height, _source.getTreeState));
    check();
    await _save({
      'op': 'rewind',
      'height': height,
      'prior': prior,
    }, observed: height);
    await _reload();
  }

  /// The block before [birthday] with its trees, from the node. At Sapling
  /// activation the trees are empty, a node has no tree state from before it,
  /// and the first block names its parent.
  Future<Map<String, Object?>> _birthday(int birthday) async {
    if (birthday > (_saplingActivationHeight ?? 0)) {
      return _prior(await _treeStateAt(birthday - 1, _loadBirthdayTreeState));
    }
    final parent = _parentOf(await _source.getBlockRange(birthday, birthday));
    return {'height': birthday - 1, 'hash': zcash.reverseTxidByteOrder(parent)};
  }

  static String _parentOf(zcash.ZcashLightwalletdScanSource range) => [
    for (final byte in range.blocks.first.prevHash)
      byte.toRadixString(16).padLeft(2, '0'),
  ].join();

  static Future<zcash.TreeState> _treeStateAt(
    int height,
    Future<zcash.TreeState> Function(int height) load,
  ) async {
    final state = await load(height);
    if (state.height != height) {
      throw StateError(
        'The node answered with the tree state of block ${state.height} for '
        'block $height',
      );
    }
    return state;
  }

  /// The transparent transactions since the stored frontiers, or since
  /// [found], which an earlier round of the same refresh read: a round that
  /// follows a new block then reads that block only, and not the whole
  /// history again.
  Future<_ZcashTransparentHistoryDiscovery> _discoverTransparentReceivers(
    int chainHeight, [
    _ZcashTransparentHistoryDiscovery? found,
  ]) async {
    // What was read up to a height above this one is of no use here.
    if (found != null &&
        found.frontiers.values.any((height) => height > chainHeight)) {
      found = null;
    }
    final discover = _transparentDiscovery;
    final activity = _transparentActivity;
    final account = _accountMetadata;
    final viewingKeys = _viewingKeys;
    if (discover == null ||
        activity == null ||
        account == null ||
        viewingKeys == null) {
      return _ZcashTransparentHistoryDiscovery(
        transactions: const [],
        frontiers: _saved.transparentHistoryFrontiers,
      );
    }

    // Keep progress speculative until the enclosing refresh authenticates and
    // applies every result, then persist it atomically with the wallet state.
    final nextFrontiers = Map<String, int>.of(
      found?.frontiers ?? _saved.transparentHistoryFrontiers,
    );

    final knownByAddress = {
      for (final receiver in _state.transparent.receivers)
        receiver.address: receiver,
    };
    final initialActivity = await _loadTransparentActivity(
      activity,
      knownByAddress.keys.toList(growable: false),
      chainHeight,
      nextFrontiers,
    );
    _requireOpen();
    _validateTransparentActivity(
      initialActivity.activeAddresses,
      knownByAddress.keys.toSet(),
    );
    final activeAddresses = _paid(initialActivity);
    final transactions = <String, ZcashAuthenticatedTransparentTransaction>{};
    void recordTransactions(
      Iterable<ZcashAuthenticatedTransparentTransaction> additions,
    ) {
      for (final transaction in additions) {
        final existing = transactions[transaction.summary.txid];
        if (existing != null &&
            (existing.height != transaction.height ||
                existing.blockHash != transaction.blockHash)) {
          throw StateError(
            'lightwalletd returned conflicting authentication for one '
            'transparent transaction',
          );
        }
        transactions[transaction.summary.txid] = transaction;
      }
    }

    if (found != null) recordTransactions(found.transactions);
    recordTransactions(initialActivity.transactions);

    while (true) {
      final additions = <zcash.ZcashTransparentReceiver>[];
      for (final scope in zcash.ZcashTransparentReceiverScope.values) {
        final scoped =
            knownByAddress.values
                .where((receiver) => receiver.scope == scope)
                .toList()
              ..sort((a, b) => a.childIndex.compareTo(b.childIndex));
        var contiguousThrough = -1;
        for (final receiver in scoped) {
          if (receiver.childIndex != contiguousThrough + 1) break;
          contiguousThrough = receiver.childIndex;
        }
        final activeChildren = scoped
            .where((receiver) => activeAddresses.contains(receiver.address))
            .map((receiver) => receiver.childIndex);
        final highestActive = activeChildren.isEmpty
            ? -1
            : activeChildren.reduce((a, b) => a > b ? a : b);
        final requestedThrough =
            (highestActive < 0
                    ? discover.gapLimit - 1
                    : highestActive + discover.gapLimit)
                .clamp(0, discover.hardChildLimit - 1);
        if (requestedThrough > contiguousThrough) {
          additions.addAll(
            discover.deriveRange(
              scope,
              contiguousThrough + 1,
              requestedThrough + 1,
            ),
          );
        }
      }
      if (additions.isEmpty) {
        return _ZcashTransparentHistoryDiscovery(
          transactions: transactions.values.toList(growable: false),
          frontiers: Map.unmodifiable(nextFrontiers),
        );
      }

      _requireOpen();
      _state.transparent.registerAccountReceivers(
        account: account,
        viewingKeys: viewingKeys,
        additionalReceivers: additions,
      );
      for (final receiver in additions) {
        knownByAddress[receiver.address] = receiver;
      }
      final additionalActivity = await _loadTransparentActivity(
        activity,
        additions.map((receiver) => receiver.address).toList(growable: false),
        chainHeight,
        nextFrontiers,
      );
      _requireOpen();
      _validateTransparentActivity(
        additionalActivity.activeAddresses,
        additions.map((receiver) => receiver.address).toSet(),
      );
      activeAddresses.addAll(_paid(additionalActivity));
      recordTransactions(additionalActivity.transactions);
    }
  }

  Future<ZcashTransparentActivityResult> _loadTransparentActivity(
    ZcashTransparentActivityCallback activity,
    List<String> addresses,
    int chainHeight,
    Map<String, int> nextFrontiers,
  ) async {
    final byStartHeight = <int, List<String>>{};
    final initialFrontier = _birthdayHeight <= chainHeight
        ? _birthdayHeight - 1
        : chainHeight - 1;
    for (final address in addresses) {
      final frontier = nextFrontiers[address] ?? initialFrontier;
      if (frontier > chainHeight) {
        throw StateError(
          'transparent history frontier $frontier is above chain tip '
          '$chainHeight',
        );
      }
      final startHeight = frontier + 1;
      if (startHeight <= chainHeight) {
        (byStartHeight[startHeight] ??= []).add(address);
      }
    }

    final active = <String>{};
    final transactions = <ZcashAuthenticatedTransparentTransaction>[];
    for (final entry in byStartHeight.entries) {
      final result = await activity(entry.value, entry.key, chainHeight);
      _requireOpen();
      _validateTransparentActivity(result.activeAddresses, entry.value.toSet());
      active.addAll(result.activeAddresses);
      transactions.addAll(result.transactions);
      for (final address in entry.value) {
        nextFrontiers[address] = chainHeight;
      }
    }
    return ZcashTransparentActivityResult(
      activeAddresses: active,
      transactions: transactions,
    );
  }

  /// Stops this controller from saving. A sync that is still running when
  /// its wallet closes would otherwise write the state file again, after a
  /// deleted wallet's files are gone. What waits for that sync fails at once:
  /// the node can take long to answer, or never does.
  void close() {
    _closed = true;
    _refreshEnd?.completeError(_closedError);
    _refreshEnd = null;
  }

  bool _closed = false;
  static StateError get _closedError =>
      StateError('This Zcash wallet state is closed');

  void _requireOpen() {
    if (_closed) throw _closedError;
  }

  /// The addresses of [activity] that a transaction pays. The wallet
  /// database widens its receivers on a receipt only, so a transaction that
  /// spends from an address and pays it nothing widens none here: a deposit
  /// found past the database's receivers is one it cannot place, and it
  /// would refuse the scan that brings it.
  static Set<String> _paid(ZcashTransparentActivityResult activity) => {
    for (final transaction in activity.transactions)
      for (final output in transaction.summary.transparent.outputs)
        if (output.address case final address?
            when activity.activeAddresses.contains(address))
          address,
  };

  static void _validateTransparentActivity(
    Set<String> active,
    Set<String> queried,
  ) {
    if (active.difference(queried).isNotEmpty) {
      throw StateError(
        'lightwalletd returned activity for an unqueried transparent address',
      );
    }
  }
}

/// The outpoints spent by [transactions], as the transparent state names
/// them.
Set<String> transparentOutpointsSpentIn(
  Iterable<ZcashAuthenticatedTransparentTransaction> transactions,
) {
  String spent(String txid) =>
      zcash.reverseTxidByteOrder(normalizeZcashTransactionId(txid));
  return {
    for (final transaction in transactions)
      for (final input in transaction.summary.transparent.inputs)
        '${spent(input.prevoutTxid)}:${input.prevoutIndex}',
  };
}

/// The history starts at [firstHeight], the wallet's birthday. A coin mined
/// before it is left out, as a shielded note from before it is, and a restore
/// from an earlier height finds both.
///
/// The history of each address in [readThrough] was read up to that height
/// before. A new receiver can bring a transaction from below it back, whose
/// coins the state has unless they were spent since.
zcash.ZcashTransparentRefresh mergeAuthenticatedTransparentHistory({
  required zcash.ZcashTransparentState state,
  required zcash.ZcashTransparentRefresh refresh,
  required List<ZcashAuthenticatedTransparentTransaction> transactions,
  int firstHeight = 0,
  Map<String, int> readThrough = const {},
}) {
  final canonicalHashes = {...refresh.canonicalBlockHashes};
  final byProtocolTxid = <String, ZcashAuthenticatedTransparentTransaction>{};
  for (final transaction in transactions) {
    if (transaction.summary.network != state.network ||
        transaction.height < 1 ||
        transaction.height > refresh.chainHeight) {
      throw StateError(
        'authenticated transparent transaction has invalid chain context',
      );
    }
    final existingHash = canonicalHashes[transaction.height];
    if (existingHash != null && existingHash != transaction.blockHash) {
      throw StateError(
        'transparent history conflicts with an authenticated canonical block',
      );
    }
    canonicalHashes[transaction.height] = transaction.blockHash;
    final protocolTxid = zcash.reverseTxidByteOrder(
      normalizeZcashTransactionId(transaction.summary.txid),
    );
    final existing = byProtocolTxid[protocolTxid];
    if (existing != null &&
        (existing.height != transaction.height ||
            existing.blockHash != transaction.blockHash)) {
      throw StateError(
        'transparent history authenticates one transaction twice differently',
      );
    }
    byProtocolTxid[protocolTxid] = transaction;
  }

  final persistedOwnedOutputs = {
    for (final output in state.outputs) output.outpoint: output,
  };
  final knownAddresses = state.addresses.toSet();
  final ownedOutputs =
      <
        String,
        ({
          zcash.ZcashTransparentOutputSummary output,
          ZcashAuthenticatedTransparentTransaction transaction,
        })
      >{};
  for (final entry in byProtocolTxid.entries) {
    for (final output in entry.value.summary.transparent.outputs) {
      if (output.address case final address?
          when knownAddresses.contains(address)) {
        final outpoint = '${entry.key}:${output.outputIndex}';
        if ((readThrough[address] ?? -1) >= entry.value.height &&
            !persistedOwnedOutputs.containsKey(outpoint)) {
          continue;
        }
        final existing = ownedOutputs[outpoint];
        if (existing != null &&
            (existing.output.address != output.address ||
                existing.output.scriptHex != output.scriptHex ||
                existing.output.valueZatoshis != output.valueZatoshis ||
                existing.transaction.height != entry.value.height ||
                existing.transaction.blockHash != entry.value.blockHash)) {
          throw StateError(
            'transparent history returned conflicting owned outpoint data',
          );
        }
        ownedOutputs[outpoint] = (output: output, transaction: entry.value);
      }
    }
  }

  final spends = <String, zcash.ZcashTransparentSpendObservation>{
    for (final spend in refresh.observedSpends) spend.spentOutpoint: spend,
  };
  // Only the raw address history is written to WalletDb. It must account
  // for every change reported independently by the transparent refresh.
  final expectedUnspent = {
    for (final output in state.unspentOutputs) output.outpoint,
    ...ownedOutputs.keys,
  };
  for (final entry in byProtocolTxid.entries) {
    for (final input in entry.value.summary.transparent.inputs) {
      final prevoutTxid = zcash.reverseTxidByteOrder(
        normalizeZcashTransactionId(input.prevoutTxid),
      );
      final outpoint = '$prevoutTxid:${input.prevoutIndex}';
      final persistedOutput = persistedOwnedOutputs[outpoint];
      if (!ownedOutputs.containsKey(outpoint) && persistedOutput == null) {
        continue;
      }
      expectedUnspent.remove(outpoint);
      final observed = zcash.ZcashTransparentSpendObservation(
        spentOutpoint: outpoint,
        spendingProtocolTxid: entry.key,
        spentHeight: entry.value.height,
        blockHash: entry.value.blockHash,
        blockTime: entry.value.blockTime,
        feeZatoshis: null,
      );
      if (persistedOutput?.spendingProtocolTxid case final spendingTxid?
          when spendingTxid != observed.spendingProtocolTxid ||
              persistedOutput!.spentHeight != observed.spentHeight ||
              persistedOutput.spentBlockHash != observed.blockHash) {
        throw StateError(
          'transparent history conflicts with the persisted spend for one '
          'outpoint',
        );
      }
      final existing = spends[outpoint];
      if (existing != null &&
          (existing.spendingProtocolTxid != observed.spendingProtocolTxid ||
              existing.spentHeight != observed.spentHeight ||
              existing.blockHash != observed.blockHash)) {
        throw StateError(
          'transparent history returned conflicting spends for one outpoint',
        );
      }
      spends[outpoint] = observed;
    }
  }

  final unspentOutputs = [
    for (final output in refresh.unspentOutputs)
      if (output.minedHeight >= firstHeight) output,
  ];
  final unspentOutpoints = {
    for (final output in unspentOutputs) output.outpoint,
  };
  if (expectedUnspent.length != unspentOutpoints.length ||
      !expectedUnspent.containsAll(unspentOutpoints)) {
    throw StateError('Transparent history and unspent outputs disagree');
  }
  final historicalOutputs = <zcash.ZcashTransparentOutputObservation>[];
  for (final entry in ownedOutputs.entries) {
    if (unspentOutpoints.contains(entry.key) ||
        !spends.containsKey(entry.key)) {
      continue;
    }
    final output = entry.value.output;
    final transaction = entry.value.transaction;
    historicalOutputs.add(
      zcash.ZcashTransparentOutputObservation(
        address: output.address!,
        protocolTxid: zcash.reverseTxidByteOrder(
          normalizeZcashTransactionId(transaction.summary.txid),
        ),
        outputIndex: output.outputIndex,
        scriptHex: output.scriptHex,
        valueZatoshis: output.valueZatoshis,
        minedHeight: transaction.height,
        blockHash: transaction.blockHash,
        blockTime: transaction.blockTime,
        isCoinbase: transaction.summary.transparent.isCoinbase,
      ),
    );
  }
  return zcash.ZcashTransparentRefresh(
    network: refresh.network,
    accountFingerprint: refresh.accountFingerprint,
    queriedAddresses: refresh.queriedAddresses,
    chainHeight: refresh.chainHeight,
    chainTipHash: refresh.chainTipHash,
    canonicalBlockHashes: canonicalHashes,
    unspentOutputs: unspentOutputs,
    historicalOutputs: historicalOutputs,
    observedSpends: spends.values.toList(growable: false),
  );
}
