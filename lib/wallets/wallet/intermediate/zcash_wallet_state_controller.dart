import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:convert/convert.dart' show hex;
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

import '../../../models/balance.dart';
import '../../../models/isar/models/blockchain_data/transaction.dart';
import '../../../models/isar/models/blockchain_data/v2/input_v2.dart';
import '../../../models/isar/models/blockchain_data/v2/output_v2.dart';
import '../../../models/isar/models/blockchain_data/v2/transaction_v2.dart';
import '../../../utilities/amount/amount.dart';
import '../../models/account_activity.dart';
import 'zcash_account_session.dart';
import 'zcash_wallet_state.dart';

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

  /// The value of each note a send can spend, by nullifier: the unspent
  /// Ironwood notes. Funds of the other pools count towards the total only.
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

  /// The value of each unspent transparent coin, as `txid:index`. A send
  /// cannot spend them. A move to Ironwood can, and while it is not mined
  /// its record names them.
  final Map<String, int> transparentCoins;

  /// The [transparentCoins] of [state].
  static Map<String, int> transparentCoinsOf(
    zcash.ZcashWalletSyncState state,
  ) => {
    for (final coin in state.transparent) coin.outpoint: coin.valueZatoshis,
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
  /// what the send pays to the wallet's own addresses.
  ///
  /// A note above the anchor of a send, see [zcashAnchorDepth], is pending
  /// too.
  ///
  /// [unminedMoves] are the recorded moves from Orchard that no block holds,
  /// whose notes the state still counts: the fee of one leaves the total,
  /// and what it moves is pending.
  Balance balance(
    ZcashWalletSnapshot snapshot, {
    List<zcash.ZcashWalletSend> pendingSends = const [],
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
      // A move to Ironwood spends funds that were never spendable: what it
      // moves goes from the rest of the total to pending.
      final source = switch (record.source) {
        zcash.ZcashSendSource.ironwood => snapshot.spendableNotes,
        zcash.ZcashSendSource.sapling => snapshot.saplingNotes,
        zcash.ZcashSendSource.transparent => snapshot.transparentCoins,
      };
      final isMove = record.source != zcash.ZcashSendSource.ironwood;
      var inputs = 0;
      // Those of its notes that are still counted as spendable. A note that
      // a reorganisation moved above the anchor is pending already.
      var held = 0;
      for (final input in {...record.nullifiers, ...record.outpoints}) {
        final value = source[input] ?? 0;
        inputs += value;
        if (!isMove && !snapshot.unanchoredNotes.contains(input)) {
          held += value;
        }
      }
      // Its inputs are spent or unknown to this state: nothing to adjust.
      if (inputs < record.amountZatoshis + record.feeZatoshis) continue;
      // What it pays to the wallet's own addresses stays in the total. Only
      // what it pays to Ironwood will be spendable: a payment to the
      // wallet's own Sapling or transparent address is not pending.
      var leaving = record.feeZatoshis;
      var stays = 0;
      for (final output in record.payments) {
        if (!output.own) {
          leaving += output.amountZatoshis;
        } else if (output.pool != zcash.ProposalOutputPool.ironwood) {
          stays += output.amountZatoshis;
        }
      }
      total -= leaving;
      spendable -= held;
      pendingChange += (isMove ? inputs : held) - leaving - stays;
    }
    for (final move in unminedMoves) {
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
  /// [timestamps] is keyed by txid. A send that is not mined has no time: the
  /// caller supplies it.
  ///
  /// A send that pays the wallet's own addresses only, as a move of funds to
  /// Ironwood does, is a transfer to self. [moveFees] has the fee of each
  /// recorded move from Orchard, by txid, and [moveAmounts] what it brought
  /// to Ironwood: the wallet has no other record of them.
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
          moveFees[entry.txid.toLowerCase()],
          moveAmounts[entry.txid.toLowerCase()],
          ironwoodReceived[entry.protocolTxid],
          nu63ActivationHeight,
          network,
        ),
      if (chainHeight != null)
        for (final record in expiredSends(history, pendingSends, chainHeight))
          _expired(_unminedSend(record, timestamps[record.txid])),
      if (chainHeight != null)
        for (final record in unminedSends(history, pendingSends, chainHeight))
          _unminedSend(record, timestamps[record.txid]),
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
          pools: const ['orchard'],
        ),
      );

  TransactionV2 _transaction(
    zcash.ZcashHistoryEntry entry,
    zcash.ZcashWalletSend? pending,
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
    final externalZatoshis = pending == null
        ? entry.spentZatoshis - entry.receivedZatoshis - (feeZatoshis ?? 0)
        : _paidToOthers(pending);
    // All that was spent came back, less a fee that is known.
    final toSelf =
        entry.spentZatoshis > 0 &&
        entry.unvaluedSpends == 0 &&
        entry.receivedZatoshis > 0 &&
        feeZatoshis != null &&
        externalZatoshis <= 0;
    return TransactionV2(
      walletId: walletId,
      blockHash: entry.blockHash,
      hash: entry.txid,
      txid: entry.txid,
      timestamp: entry.timestamp ?? unknownTimestampSentinel,
      height: entry.height,
      inputs: [if (entry.spentZatoshis > 0) _input(entry.spentZatoshis)],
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
  TransactionV2 _unminedSend(zcash.ZcashWalletSend record, int? timestamp) {
    final paymentZatoshis = record.amountZatoshis;
    final toSelf = record.payments.every((payment) => payment.own);
    // A send that pays the wallet as well as others: what it pays the wallet
    // is received, and not sent.
    final externalZatoshis = _paidToOthers(record);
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

  /// What [record] pays, leaving out what it pays to the wallet itself.
  static int _paidToOthers(zcash.ZcashWalletSend record) => record.payments
      .where((payment) => !payment.own)
      .fold(0, (total, payment) => total + payment.amountZatoshis);

  /// WalletDb reports one row per involved account. An own transfer is one
  /// wallet movement with only the sender's fee, even when it spans accounts.
  static List<TransactionV2> combineAccounts(
    Map<int, List<TransactionV2>> accounts,
  ) {
    final byHash = <String, Map<int, TransactionV2>>{};
    for (final entry in accounts.entries) {
      for (final row in entry.value) {
        (byHash[row.txid] ??= {})[entry.key] = row;
      }
    }
    return byHash.values.map((rows) {
      final activity = <String, Map<String, Object>>{};
      var row = rows.values.first;
      var external = BigInt.zero;
      var internal = BigInt.zero;
      for (final entry in rows.entries) {
        final tx = entry.value;
        final incoming = tx.type == TransactionType.incoming;
        final fee = incoming
            ? BigInt.zero
            : tx.getFee(fractionDigits: _fractionDigits).raw;
        final paid = tx.outputs
            .where((o) => !o.walletOwns)
            .fold(BigInt.zero, (sum, v) => sum + v.value);
        final received = incoming
            ? tx
                  .getAmountReceivedInThisWallet(
                    fractionDigits: _fractionDigits,
                  )
                  .raw
            : BigInt.zero;
        // Zcash uses synthetic Stack rows. Multiple account rows collapse
        // to one output and, when a sibling paid, one input below.
        activity[entry.key.toString()] = {
          ...AccountActivity(credit: received, debit: paid, fee: fee).toJson(),
          'inputIndices': rows.length > 1
              ? [if (!incoming) 0]
              : [
                  for (final item in tx.inputs.indexed)
                    if (item.$2.walletOwns) item.$1,
                ],
          'outputIndices': rows.length > 1
              ? [if (incoming) 0]
              : [
                  for (final item in tx.outputs.indexed)
                    if (item.$2.walletOwns) item.$1,
                ],
        };
        if (!incoming) row = tx;
        external += paid;
        internal += received;
      }
      if (rows.length > 1) {
        final remaining = external - internal;
        final outgoing = remaining > BigInt.zero;
        final transferred = remaining == BigInt.zero;
        final amount = transferred ? internal : remaining.abs();
        row = row.copyWith(
          type: outgoing
              ? TransactionType.outgoing
              : transferred
              ? TransactionType.sentToSelf
              : TransactionType.incoming,
          outputs: [_output(amount.toInt(), walletOwns: !outgoing)],
          inputs: outgoing || transferred
              ? [
                  _input(
                    amount.toInt() +
                        row.getFee(fractionDigits: _fractionDigits).raw.toInt(),
                  ),
                ]
              : [],
        );
      }
      return row.copyWith(
        otherData: jsonEncode({
          ...jsonDecode(row.otherData!) as Map,
          AccountActivity.key: activity,
        }),
      );
    }).toList();
  }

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

/// A move from Orchard to Ironwood that was handed to a node and may still be
/// mined, as the wallet recorded it.
typedef ZcashUnminedMove = ({String txid, int movedZatoshis, int feeZatoshis});

/// The times to show for the sends and [unminedMoves] that no block of
/// [snapshot] holds, by txid, for [ZcashStackStateMapper.transactions]: the
/// time [stored] for one, which is [now] the first time it is listed. One that
/// expired keeps its time as well.
Map<String, int> zcashHistoryTimestamps({
  required ZcashWalletSnapshot snapshot,
  required List<zcash.ZcashWalletSend> pendingSends,
  required Map<String, TransactionV2> stored,
  required int now,
  List<ZcashUnminedMove> unminedMoves = const [],
}) {
  final mined = {
    for (final entry in snapshot.history.entries) entry.txid.toLowerCase(),
  };
  return {
    for (final txid in [
      for (final record in pendingSends) record.txid,
      for (final move in unminedMoves) move.txid,
    ])
      if (!mined.contains(txid.toLowerCase()))
        txid: switch (stored[txid]) {
          final row? when row.height == null => row.timestamp,
          _ => now,
        },
  };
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
    this._birthdayHeight,
    this._saplingActivationHeight,
    this._loadBirthdayTreeState,
  );

  final ZcashEncryptedWalletStateStore _store;

  /// The wallet as of the last refresh that ended well.
  ZcashPersistedWalletState _saved;
  zcash.ZcashWalletSyncState get _state => _saved.syncState;
  final ZcashSyncDataSource _source;
  final String _ufvk;
  final void Function(int scannedThrough, int chainHeight)? _onProgress;
  final int _rangeSize;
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
    // At pool activation the first compact block supplies the hash of its
    // parent, and `_refresh` makes the account. An earlier tree state does
    // not exist on the server.
    if (persisted == null && startHeight > (saplingActivationHeight ?? 0)) {
      final tree = await _treeStateAt(startHeight - 1, loadBirthdayTreeState);
      requireOpen?.call();
      await store.initialize(ufvk: ufvk, birthday: _prior(tree));
      persisted = await store.load();
    }
    persisted ??= ZcashPersistedWalletState(
      syncState: zcash.ZcashWalletSyncState.atBirthday(
        nextHeight: startHeight,
        network: zcash.ZcashAddressNetwork.fromJson(network),
        accountFingerprint: accountFingerprint,
      ),
      spendableIronwood: 0,
    );
    final state = persisted.syncState;
    if ((state.sapling.coveredFrom ?? state.nextHeight) != startHeight) {
      throw const ZcashStatePersistenceException(
        'wallet state has another restore height',
      );
    }
    return ZcashWalletStateController._(
      store,
      persisted,
      source,
      ufvk,
      onProgress,
      rangeSize,
      startHeight,
      saplingActivationHeight,
      loadBirthdayTreeState,
    );
  }

  int get observedChainHeight => _saved.observedChainHeight;

  /// The tip that the last refresh scanned to, or null before the first one
  /// that ended well.
  int? get syncedHeight => _syncedHeight;
  int? _syncedHeight;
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

  /// Scans the blocks up to the tip. They are what the wallet reads its notes
  /// and its transparent coins from: the node is never asked about an address.
  Future<ZcashWalletSnapshot> _refresh() async {
    void check() {
      if (_closed) throw _closedError;
    }

    var rewinds = 0;
    var restarted = false;
    while (true) {
      check();
      final (height: tip, hash: tipHash) = await _source.getTip();
      check();
      final (:birthday, :scanned, :hash, :range) = await _nextRange(tip, check);
      check();
      // The wallet may have to scan again, see below. It must not end lower.
      final reached = max(scanned, observedChainHeight);
      if (reached - tip > maximumNodeLag) {
        throw ZcashNodeBehindException(nodeHeight: tip, walletHeight: reached);
      }
      int? parted;
      if (range case (final start, final end)?) {
        final served = await _source.getBlockRange(start, end);
        check();
        if (served.blocks.length != end - start + 1) {
          throw StateError('Incomplete Zcash block range');
        }
        // The database has the tree state of the birthday.
        final tree = start == birthday
            ? null
            : await _treeStateAt(start - 1, _source.getTreeState);
        check();
        _onProgress?.call(end, tip);
        check();
        final result = await _store.invoke({
          'op': 'scan',
          if (tree != null) 'prior': _prior(tree),
          'blocks': [
            for (final b in served.blocks) base64Encode(b.writeToBuffer()),
          ],
        });
        check();
        // Blocks that do not continue the chain of the wallet are not
        // stored, and the height they part at is told.
        parted = result['reorg'] as int?;
        // A block can bring an address into view that an older one pays too.
        // The database then wants all of them again.
        if (parted == null && result['scanned'] != tip) continue;
      } else if (scanned == tip && hash != null && hash != tipHash) {
        // The node can replace its last blocks without a higher tip. The block
        // decides, since a server may name its tip without a usable hash.
        final served = await _source.getBlockHash(tip);
        check();
        if (served != null && served != hash) parted = tip;
      }
      if (parted != null) {
        if (rewinds >= maximumRecoveryCyclesPerRefresh ||
            (restarted && scanned < birthday)) {
          throw ZcashRecoveryLimitException(
            attempts: rewinds,
            cause: StateError('another chain from block $parted'),
          );
        }
        // A second attempt goes below what the first one settled on.
        final from = min(parted - 1, scanned) - 10 * rewinds++;
        restarted = await _rewind(from, birthday - 1, check) < birthday;
        continue;
      }
      final saved = await _store.load();
      check();
      // Without an account the first block of the wallet is still to come.
      if (saved != null) _saved = saved;
      _syncedHeight = observedChainHeight;
      return snapshot;
    }
  }

  /// What the database wants scanned next on a chain that ends at [tip].
  Future<({int birthday, int scanned, String? hash, (int, int)? range})>
  _nextRange(int tip, void Function() check) async {
    Future<Map<String, Object?>> ask() => _store.invoke({
      'op': 'next',
      'tip': tip,
      'limit': _rangeSize,
    }, create: true);
    var next = await ask();
    if (next['birthday'] == null && tip >= _birthdayHeight) {
      check();
      final prior = await _birthday(_birthdayHeight);
      check();
      await _store.initialize(ufvk: _ufvk, birthday: prior);
      check();
      next = await ask();
    }
    final birthday = next['birthday'] as int? ?? _birthdayHeight;
    final start = next['start'] as int?;
    return (
      birthday: birthday,
      scanned: next['scanned'] as int? ?? birthday - 1,
      hash: next['hash'] as String?,
      range: start == null ? null : (start, next['end'] as int),
    );
  }

  /// Takes the wallet back to the last block at or below [from] that the node
  /// has too, and returns its height. The database holds the hash of every
  /// block it scanned. When all of them were replaced, the wallet starts at
  /// its birthday again, with the tree state that the block before it, at
  /// [lowest], has now.
  Future<int> _rewind(int from, int lowest, void Function() check) async {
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
    await _store.invoke({'op': 'rewind', 'height': height, 'prior': prior});
    return height;
  }

  /// The block before [birthday] with its trees, from the node. At Sapling
  /// activation the trees are empty, a node has no tree state from before it,
  /// and the first block names its parent.
  Future<Map<String, Object?>> _birthday(int birthday) async {
    if (birthday > (_saplingActivationHeight ?? 0)) {
      return _prior(await _treeStateAt(birthday - 1, _loadBirthdayTreeState));
    }
    final first = await _source.getBlockRange(birthday, birthday);
    final parent = hex.encode(first.blocks.first.prevHash);
    return {'height': birthday - 1, 'hash': zcash.reverseTxidByteOrder(parent)};
  }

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

  /// Stops this controller from scanning. A sync that is still running when
  /// its wallet closes would otherwise write the database again, after a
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
}
