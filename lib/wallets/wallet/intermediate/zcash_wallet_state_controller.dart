import 'dart:convert';
import 'dart:isolate';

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

abstract interface class ZcashScanExecutor {
  Future<zcash.ZcashScanResult> scan(zcash.ScanInputEnvelope envelope);
}

typedef ZcashNativeScanRequest = (String ufvk, String network, String envelope);
typedef ZcashNativeScanWorker = Future<String> Function(
  ZcashNativeScanRequest request,
);

/// Runs the synchronous native compact-block scanner outside Flutter's owner
/// isolate. Only strings cross the isolate boundary; native bindings are
/// opened in the worker and the result is parsed back on the owner isolate.
class ZcashNativeIsolateScanExecutor implements ZcashScanExecutor {
  const ZcashNativeIsolateScanExecutor({
    required this.ufvk,
    required this.network,
    this.worker = _runNativeScanIsolate,
  });

  final String ufvk;
  final String network;
  final ZcashNativeScanWorker worker;

  @override
  Future<zcash.ZcashScanResult> scan(zcash.ScanInputEnvelope envelope) async {
    final raw = await worker((ufvk, network, envelope.encode()));
    return zcash.ZcashScanResult.fromRawJson(
      raw,
      context: 'scan_compact_blocks/stack_wallet_isolate',
      redactSensitive: [ufvk],
      // The scanner reports the account's Orchard notes on every network.
      // The backend parses them only on request, and a scan that refused
      // one would stop the wallet at that block for good. They count
      // towards the total and cannot be spent.
      allowExperimentalOrchardNotes: true,
    );
  }
}

Future<String> _runNativeScanIsolate(ZcashNativeScanRequest request) =>
    Isolate.run(() => _scanNativeRaw(request));

String _scanNativeRaw(ZcashNativeScanRequest request) => zcash
    .ZcashFfiBindings
    .instance
    .scanCompactBlocksRaw(request.$1, request.$2, request.$3);

abstract interface class ZcashSyncSession {
  /// Scans to the chain tip, or to a reorganization. [onAdvanced] is awaited
  /// after each scanned range that leaves more to scan.
  Future<zcash.ZcashSyncOutcome> syncToTip({
    Future<void> Function()? onAdvanced,
  });
}

/// The header time, in seconds, of scanned blocks by height.
///
/// A scan result does not carry block times, and asking a server for the
/// blocks of the wallet's transactions would tell it which those are. The
/// sync records the time of every block it scans here, and the wallet state
/// keeps those of the blocks that hold its transactions.
final class ZcashBlockTimes {
  final _times = <int, int>{};

  int? operator [](int height) => _times[height];

  void record(zcash.ZcashLightwalletdScanSource range) {
    for (final block in range.blocks) {
      _times[block.height.toInt()] = block.time;
    }
  }

  void restore(Map<int, int> times) => _times.addAll(times);

  void retainHeights(Set<int> heights) =>
      _times.removeWhere((height, _) => !heights.contains(height));

  void clear() => _times.clear();

  Map<int, int> toMap() => Map.of(_times);
}

abstract interface class ZcashReorgRecoverableSyncSession
    implements ZcashSyncSession {
  Future<void> resumeFrom(zcash.ZcashReorgRecovery recovery);
}

/// A session that keeps the witnesses of the wallet's Ironwood notes at the
/// anchor of a send, see [zcashAnchorDepth], so that a send reads no blocks
/// to make them.
abstract interface class ZcashWitnessKeepingSession
    implements ZcashSyncSession {
  /// Brings the witnesses to the anchor of a send prepared now. To call
  /// when the sync has caught up. [onAdvanced] is awaited after each piece
  /// of the blocks it reads.
  ///
  /// It fails only when the sync was cancelled: a send makes the witnesses
  /// it does not find.
  Future<void> keepWitnesses({Future<void> Function()? onAdvanced});
}

typedef ZcashSyncSessionFactory = ZcashSyncSession Function(
  zcash.ZcashWalletSyncState state,
  ZcashScanExecutor scanExecutor,
);

typedef ZcashTransparentRefreshCallback =
    Future<zcash.ZcashTransparentRefresh> Function(
      zcash.ZcashTransparentState state,
    );

typedef ZcashTransparentActivityCallback =
    Future<ZcashTransparentActivityResult> Function(
      List<String> addresses,
      int startHeight,
      int chainHeight,
    );

class ZcashReorgDetectedException implements Exception {
  const ZcashReorgDetectedException(this.outcome);

  final zcash.ZcashSyncReorged outcome;

  @override
  String toString() =>
      'ZcashReorgDetectedException: chain reorganized; persisted state was not '
      'advanced';
}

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

class ZcashRecoveryCancelledException implements Exception {
  const ZcashRecoveryCancelledException();

  @override
  String toString() => 'Zcash wallet recovery was cancelled';
}

/// Cooperative cancellation checked after external async boundaries in a
/// recovery refresh. Native scanning may finish off-isolate, but its result is
/// rejected before it can be persisted or projected into Stack.
final class ZcashRecoveryCancellationToken {
  var _cancelled = false;

  bool get isCancelled => _cancelled;

  void cancel() => _cancelled = true;

  void throwIfCancelled() {
    if (_cancelled) throw const ZcashRecoveryCancelledException();
  }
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
    this.spendableNotes = const {},
    this.unanchoredNotes = const {},
    this.saplingNotes = const {},
  });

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

  /// The value of each note a send can spend, by nullifier: the unspent
  /// Ironwood notes. Funds of the other pools count towards the total only.
  ///
  /// The backend's own spendable count is not used. It wants each note's
  /// witness, which the wallet keeps only up to the anchor of a send, and
  /// which a send makes when it does not find it.
  final Map<String, int> spendableNotes;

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
  Balance balance(
    ZcashWalletSnapshot snapshot, {
    zcash.IronwoodPendingSendState? pendingSends,
    Set<String> ownAddresses = const {},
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
      final fromSapling =
          record.sourcePool == zcash.ShieldedPendingSourcePool.sapling;
      final source = fromSapling
          ? snapshot.saplingNotes
          : snapshot.spendableNotes;
      var notes = 0;
      // Those of its notes that are still counted as spendable. A note that
      // a reorganisation moved above the anchor is pending already.
      var held = 0;
      for (final nullifier in record.selectedNullifiers) {
        final value = source[nullifier] ?? 0;
        notes += value;
        if (!fromSapling && !snapshot.unanchoredNotes.contains(nullifier)) {
          held += value;
        }
      }
      // Its notes are spent or unknown to this state: nothing to adjust.
      if (notes < _paymentTotal(record) + record.feeZatoshis) continue;
      final leaving =
          record.feeZatoshis +
          record.paymentOutputs
              .where(
                (output) => !ownAddresses.contains(output.encodedRecipient),
              )
              .fold<int>(0, (sum, output) => sum + output.amountZatoshis);
      total -= leaving;
      spendable -= held;
      pendingChange += (fromSapling ? notes : held) - leaving;
    }
    return Balance(
      total: amount(total),
      spendable: amount(spendable),
      blockedTotal: amount(total - spendable - pendingChange),
      pendingSpendable: amount(pendingChange),
    );
  }

  /// The wallet's own sends that were submitted and that no block of
  /// [history] holds, as long as one still could at [chainHeight].
  static List<zcash.IronwoodPendingSendRecord> unminedSends(
    zcash.ZcashTransactionHistory history,
    zcash.IronwoodPendingSendState? pendingSends,
    int chainHeight,
  ) {
    if (pendingSends == null) return const [];
    final mined = {
      for (final entry in history.entries) entry.txid.toLowerCase(),
    };
    return [
      for (final record in pendingSends.records)
        if (!mined.contains(record.txid.toLowerCase()) &&
            !record.isExpiredAt(chainHeight) &&
            record.broadcastState !=
                zcash.IronwoodPendingBroadcastState.prepared)
          record,
    ];
  }

  /// The scanned [history] as Stack transactions, followed by the wallet's
  /// own sends that were submitted and are neither mined nor expired at
  /// [chainHeight].
  ///
  /// [timestamps] is keyed by txid. Shielded history carries no block time,
  /// and a send that is not mined has none: the caller supplies both.
  ///
  /// A send that pays [ownAddresses] only, as a move of funds to Ironwood
  /// does, is a transfer to self. [moveFees] has the fee of each move of
  /// transparent coins, by txid: the wallet has no other record of them.
  /// [moveAmounts] has what each move brought to Ironwood: a transfer from
  /// Orchard also returns change to Orchard, which is not what was moved.
  /// Those of [unminedMoves] that [history] does not hold are listed as not
  /// confirmed.
  List<TransactionV2> transactions(
    zcash.ZcashTransactionHistory history, {
    zcash.IronwoodPendingSendState? pendingSends,
    Map<String, int> timestamps = const {},
    int? chainHeight,
    Set<String> ownAddresses = const {},
    Map<String, int> moveFees = const {},
    Map<String, int> moveAmounts = const {},
    List<ZcashUnminedMove> unminedMoves = const [],
  }) {
    final mined = {
      for (final entry in history.entries) entry.txid.toLowerCase(),
    };
    final pendingByTxid = {
      for (final record
          in pendingSends?.records ?? const <zcash.IronwoodPendingSendRecord>[])
        record.txid.toLowerCase(): record,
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
        ),
      if (chainHeight != null)
        for (final record in unminedSends(history, pendingSends, chainHeight))
          _unminedSend(record, timestamps[record.txid], ownAddresses),
      for (final move in unminedMoves)
        if (!mined.contains(move.txid)) _unminedMove(move, timestamps),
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

  static bool _paysOnly(
    zcash.IronwoodPendingSendRecord record,
    Set<String> addresses,
  ) => record.paymentOutputs.every(
    (output) => addresses.contains(output.encodedRecipient),
  );

  TransactionV2 _transaction(
    zcash.ZcashHistoryEntry entry,
    zcash.IronwoodPendingSendRecord? pending,
    int? timestamp,
    Set<String> ownAddresses,
    int? moveFee,
    int? moveAmount,
  ) {
    // The scan reports a fee only for transparent activity, and the wallet's
    // own sends and moves record theirs. When none does, the amount of a
    // send includes its fee.
    final feeZatoshis = entry.feeZatoshis ?? pending?.feeZatoshis ?? moveFee;
    final externalZatoshis = pending == null
        ? entry.spentZatoshis - entry.receivedZatoshis - (feeZatoshis ?? 0)
        : _paysOnly(pending, ownAddresses)
        ? 0
        : _paymentTotal(pending);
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
      timestamp: entry.timestamp ?? timestamp ?? unknownTimestampSentinel,
      height: entry.height,
      inputs: [if (entry.spentZatoshis > 0) _input(entry.spentZatoshis)],
      // Exact shielded recipients, per-output values, and memos remain only in
      // the authenticated encrypted pending-send store. MainDB is not
      // encrypted, so its durable history contains one address-free aggregate
      // output instead of privacy-sensitive ZIP-321 payment details.
      outputs: [
        if (entry.isOutgoing && externalZatoshis > 0)
          _output(externalZatoshis, walletOwns: false),
        // What the wallet sent to itself, not the change with it.
        if (toSelf && pending != null)
          _output(_paymentTotal(pending), walletOwns: true)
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

  /// A submitted send that no block contains yet. Its change is not known
  /// until it is mined, so the row carries the payment and the fee only.
  TransactionV2 _unminedSend(
    zcash.IronwoodPendingSendRecord record,
    int? timestamp,
    Set<String> ownAddresses,
  ) {
    final paymentZatoshis = _paymentTotal(record);
    final toSelf = _paysOnly(record, ownAddresses);
    return TransactionV2(
      walletId: walletId,
      blockHash: null,
      hash: record.txid,
      txid: record.txid,
      timestamp: timestamp ?? unknownTimestampSentinel,
      height: null,
      inputs: [_input(paymentZatoshis + record.feeZatoshis)],
      outputs: [_output(paymentZatoshis, walletOwns: toSelf)],
      version: unknownVersionSentinel,
      type: toSelf ? TransactionType.sentToSelf : TransactionType.outgoing,
      subType: TransactionSubType.none,
      otherData: _otherData(
        feeZatoshis: record.feeZatoshis,
        pools: [record.sourcePool.name],
      ),
    );
  }

  static int _paymentTotal(zcash.IronwoodPendingSendRecord record) => record
      .paymentOutputs
      .fold(0, (total, output) => total + output.amountZatoshis);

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
  required zcash.IronwoodPendingSendState? pendingSends,
  required Map<String, TransactionV2> stored,
  required int now,
  List<ZcashUnminedMove> unminedMoves = const [],
}) {
  final timestamps = <String, int>{};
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
    this._state,
    this._sync,
    this._observedChainHeight,
    this._refreshTransparent,
    this._transparentActivity,
    this._transparentDiscovery,
    this._accountMetadata,
    this._viewingKeys,
    this._birthdayHeight,
    Map<String, int> transparentHistoryFrontiers,
    this._loadBirthdayTreeState,
    this._scanExecutor,
    this._openSync,
    this._blockTimes,
  ) : _transparentHistoryFrontiers = Map.of(transparentHistoryFrontiers);

  /// How many scanned ranges pass between saves of a sync in progress, so
  /// that a long scan that is interrupted resumes near where it stopped.
  static const checkpointRanges = 10;

  final ZcashEncryptedWalletStateStore _store;
  zcash.ZcashWalletSyncState _state;
  ZcashSyncSession _sync;
  int _observedChainHeight;
  final ZcashTransparentRefreshCallback? _refreshTransparent;
  final ZcashTransparentActivityCallback? _transparentActivity;
  final ZcashTransparentReceiverDiscovery? _transparentDiscovery;
  final zcash.ZcashAccountMetadata? _accountMetadata;
  final zcash.ZcashViewingKeys? _viewingKeys;
  final int _birthdayHeight;
  final Future<zcash.TreeState> Function(int height) _loadBirthdayTreeState;
  final ZcashScanExecutor _scanExecutor;
  final ZcashSyncSessionFactory _openSync;
  final ZcashBlockTimes _blockTimes;
  Map<String, int> _transparentHistoryFrontiers;
  Future<ZcashWalletSnapshot>? _refreshInFlight;

  static Future<ZcashWalletStateController> open({
    required ZcashEncryptedWalletStateStore store,
    required String accountFingerprint,
    required String network,
    required int birthdayHeight,
    required Future<zcash.TreeState> Function(int height) loadBirthdayTreeState,
    required ZcashScanExecutor scanExecutor,
    required ZcashSyncSessionFactory openSync,
    zcash.ZcashAccountMetadata? accountMetadata,
    zcash.ZcashViewingKeys? viewingKeys,
    Iterable<zcash.ZcashTransparentReceiver> additionalTransparentReceivers =
        const [],
    ZcashTransparentRefreshCallback? refreshTransparent,
    ZcashTransparentActivityCallback? transparentActivity,
    ZcashTransparentReceiverDiscovery? transparentDiscovery,
    ZcashBlockTimes? blockTimes,

    /// Throws when the wallet no longer wants its state stored. Called
    /// before each write.
    void Function()? requireOpen,
  }) async {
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

    var persisted = await store.load();
    if (persisted == null) {
      final treeState = await loadBirthdayTreeState(birthdayHeight - 1);
      if (treeState.height != birthdayHeight - 1) {
        throw StateError(
          'birthday tree state height ${treeState.height} does not precede '
          'restore height $birthdayHeight',
        );
      }
      final state = zcash.ZcashWalletSyncState.atBirthday(
        cursor: zcash.ZcashLightwalletdSyncCursor.fromTreeState(treeState),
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
        observedChainHeight: treeState.height,
      );
      requireOpen?.call();
      await store.save(persisted);
    }
    if (persisted.syncState.accountFingerprint != accountFingerprint) {
      throw const ZcashStatePersistenceException(
        'wallet state belongs to a different account',
      );
    }
    if (persisted.syncState.cursor.nextHeight < birthdayHeight) {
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
      await store.save(persisted);
    }
    final sync = openSync(persisted.syncState, scanExecutor);
    final times = (blockTimes ?? ZcashBlockTimes())
      ..clear()
      ..restore(persisted.blockTimes);
    return ZcashWalletStateController._(
      store,
      persisted.syncState,
      sync,
      persisted.observedChainHeight,
      refreshTransparent,
      transparentActivity,
      transparentDiscovery,
      accountMetadata,
      viewingKeys,
      birthdayHeight,
      persisted.transparentHistoryFrontiers,
      loadBirthdayTreeState,
      scanExecutor,
      openSync,
      times,
    );
  }

  ZcashWalletSnapshot get snapshot => ZcashWalletSnapshot(
    chainHeight: _observedChainHeight,
    balance: _state.balance(),
    history: _state.history(),
    blockTimes: _blockTimes.toMap(),
    spendableNotes: spendableNotes,
    unanchoredNotes: unanchoredNotes,
    saplingNotes: ZcashWalletSnapshot.saplingNotesOf(_state),
  );

  /// See [ZcashWalletSnapshot.spendableNotes].
  Map<String, int> get spendableNotes =>
      ZcashWalletSnapshot.spendableNotesOf(_state);

  /// See [ZcashWalletSnapshot.unanchoredNotes].
  Set<String> get unanchoredNotes =>
      ZcashWalletSnapshot.unanchoredNotesOf(_state, _observedChainHeight);

  Future<ZcashWalletSnapshot> refresh({
    ZcashRecoveryCancellationToken? cancellation,
  }) {
    final active = _refreshInFlight;
    if (active != null) return active;
    final future = _refresh(cancellation);
    _refreshInFlight = future;
    future.whenComplete(() {
      if (identical(_refreshInFlight, future)) _refreshInFlight = null;
    }).ignore();
    return future;
  }

  Future<ZcashWalletSnapshot> _refresh(
    ZcashRecoveryCancellationToken? cancellation,
  ) async {
    cancellation?.throwIfCancelled();
    late int caughtUpHeight;
    var recoveryCycles = 0;
    var restartedFromBirthday = false;
    var ranges = 0;
    // The shielded and the transparent pass each ask the node for its tip.
    // A block that arrives between them sends the sync round again.
    // What the transparent pass of an earlier round found, for the round
    // that follows a new block: it reads on from there.
    _ZcashTransparentHistoryDiscovery? found;
    var foundAfterCycles = 0;
    tipLoop:
    for (var round = 1; ; round++) {
      var nodeBehind = false;
      syncLoop:
      while (true) {
        final zcash.ZcashSyncOutcome outcome;
        try {
          outcome = await _sync.syncToTip(
            onAdvanced: () async {
              if (++ranges % checkpointRanges == 0) {
                await _saveState(cancellation);
              }
            },
          );
          cancellation?.throwIfCancelled();
        } on zcash.ZcashReorgTooDeepException catch (error) {
          if (restartedFromBirthday ||
              recoveryCycles >= maximumRecoveryCyclesPerRefresh) {
            throw ZcashRecoveryLimitException(
              attempts: recoveryCycles,
              cause: error,
            );
          }
          recoveryCycles++;
          restartedFromBirthday = true;
          await _restartFromBirthday(cancellation);
          cancellation?.throwIfCancelled();
          continue syncLoop;
        }
        switch (outcome) {
          case zcash.ZcashSyncCaughtUp(:final chainHeight):
            final scannedThrough = _state.cursor.nextHeight - 1;
            if (scannedThrough - chainHeight > maximumNodeLag) {
              throw ZcashNodeBehindException(
                nodeHeight: chainHeight,
                walletHeight: scannedThrough,
              );
            }
            // A node a little behind has nothing new: the wallet stays
            // where it is.
            nodeBehind = chainHeight < scannedThrough;
            caughtUpHeight = nodeBehind ? scannedThrough : chainHeight;
            break syncLoop;
          case zcash.ZcashSyncReorged(:final recovery):
            if (recoveryCycles >= maximumRecoveryCyclesPerRefresh) {
              throw ZcashRecoveryLimitException(
                attempts: recoveryCycles,
                cause: outcome,
              );
            }
            recoveryCycles++;
            if (recovery.forkHeight < _birthdayHeight - 1) {
              if (restartedFromBirthday) {
                throw ZcashRecoveryLimitException(
                  attempts: recoveryCycles,
                  cause: outcome,
                );
              }
              restartedFromBirthday = true;
              await _restartFromBirthday(cancellation);
              cancellation?.throwIfCancelled();
              continue syncLoop;
            }
            final sync = _sync;
            if (sync is! ZcashReorgRecoverableSyncSession) {
              throw ZcashReorgDetectedException(outcome);
            }
            _state.sapling.rollbackTo(recovery.forkHeight);
            _state.orchard.rollbackTo(recovery.forkHeight);
            _state.ironwood.rollbackTo(recovery.forkHeight);
            // Witnesses rooted above the fork are of the other chain.
            if ((_state.witnessedThrough ?? 0) > recovery.forkHeight) {
              _state.forgetIronwoodWitnesses();
            }
            final transparentHeight = _state.transparent.refreshedThroughHeight;
            if (transparentHeight != null &&
                transparentHeight > recovery.forkHeight) {
              _state.transparent.rollbackTo(
                height: recovery.forkHeight,
                blockHash: recovery.forkBlockHash,
              );
            } else if (transparentHeight == recovery.forkHeight &&
                _state.transparent.refreshedThroughBlockHash !=
                    recovery.forkBlockHash) {
              throw StateError(
                'transparent state disagrees with the authenticated reorg '
                'fork',
              );
            }
            cancellation?.throwIfCancelled();
            await sync.resumeFrom(recovery);
            cancellation?.throwIfCancelled();
            _observedChainHeight = recovery.forkHeight;
            final rewindHeight = recovery.forkHeight;
            _transparentHistoryFrontiers = {
              for (final entry in _transparentHistoryFrontiers.entries)
                entry.key: entry.value > rewindHeight
                    ? rewindHeight
                    : entry.value,
            };
            await _saveState(cancellation);
            continue syncLoop;
          case zcash.ZcashSyncAdvanced():
            throw StateError(
              'syncToTip returned before reaching a terminal state',
            );
        }
      }
      final refreshTransparent = _refreshTransparent;
      if (_state.transparent.addresses.isNotEmpty && !nodeBehind) {
        if (refreshTransparent == null) {
          throw StateError(
            'transparent receivers require lightwalletd transparent refresh',
          );
        }
        // A reorganisation since then rewound what an earlier round found.
        if (foundAfterCycles != recoveryCycles) found = null;
        final transparentHistory = await _discoverTransparentReceivers(
          caughtUpHeight,
          cancellation,
          found,
        );
        found = transparentHistory;
        foundAfterCycles = recoveryCycles;
        cancellation?.throwIfCancelled();
        var refresh = await refreshTransparent(_state.transparent);
        cancellation?.throwIfCancelled();
        refresh = mergeAuthenticatedTransparentHistory(
          state: _state.transparent,
          refresh: refresh,
          transactions: transparentHistory.transactions,
        );
        if (refresh.chainHeight != caughtUpHeight) {
          // A block arrived since the shielded pass, or this answer came
          // from a node that is behind: the round runs again.
          if (round < maximumTipRounds) continue tipLoop;
          if (refresh.chainHeight > caughtUpHeight) {
            throw StateError(
              'shielded sync reached $caughtUpHeight while transparent '
              'refresh reached ${refresh.chainHeight}',
            );
          }
          if (caughtUpHeight - refresh.chainHeight > maximumNodeLag) {
            throw ZcashNodeBehindException(
              nodeHeight: refresh.chainHeight,
              walletHeight: caughtUpHeight,
            );
          }
          // The transparent state stays where it was, and the next refresh
          // reads on from there.
          break tipLoop;
        }
        _state.transparent.applyRefresh(refresh);
        // The queried ranges become durable only after their transactions and
        // canonical blocks have passed merge validation and state application.
        _transparentHistoryFrontiers = transparentHistory.frontiers;
      }
      break tipLoop;
    }
    cancellation?.throwIfCancelled();
    _observedChainHeight = caughtUpHeight;
    final sync = _sync;
    if (sync is ZcashWitnessKeepingSession) {
      // After a restore this reads the blocks since the oldest unspent
      // note again, so what it has done is saved as it goes.
      await sync.keepWitnesses(onAdvanced: () => _saveState(cancellation));
      cancellation?.throwIfCancelled();
    }
    await _saveState(cancellation);
    cancellation?.throwIfCancelled();
    return snapshot;
  }

  Future<void> _restartFromBirthday(
    ZcashRecoveryCancellationToken? cancellation,
  ) async {
    final retainedReceivers = _state.transparent.receivers;
    final treeState = await _loadBirthdayTreeState(_birthdayHeight - 1);
    cancellation?.throwIfCancelled();
    if (treeState.height != _birthdayHeight - 1) {
      throw StateError(
        'birthday tree state height ${treeState.height} does not precede '
        'restore height $_birthdayHeight',
      );
    }
    final account = _accountMetadata;
    final viewingKeys = _viewingKeys;
    final defaultAddress = viewingKeys?.transparent.defaultExternalAddress;
    final state = zcash.ZcashWalletSyncState.atBirthday(
      cursor: zcash.ZcashLightwalletdSyncCursor.fromTreeState(treeState),
      network: zcash.ZcashAddressNetwork.fromJson(_store.network),
      accountFingerprint: _store.accountFingerprint,
      transparent: account == null || viewingKeys == null
          ? null
          : zcash.ZcashTransparentState.fromAccount(
              account: account,
              viewingKeys: viewingKeys,
              additionalReceivers: retainedReceivers.where(
                (receiver) => receiver.address != defaultAddress,
              ),
            ),
    );
    final sync = _openSync(state, _scanExecutor);
    final replacement = ZcashPersistedWalletState(
      syncState: state,
      observedChainHeight: treeState.height,
    );
    // The encrypted store replaces its file by atomic rename. Keep both the
    // durable and in-memory checkpoints on the old chain until the complete
    // birthday state and its new sync session have been validated and saved.
    cancellation?.throwIfCancelled();
    _requireOpen();
    await _store.save(replacement);
    cancellation?.throwIfCancelled();
    _state = state;
    _sync = sync;
    _observedChainHeight = treeState.height;
    _transparentHistoryFrontiers = {};
    _blockTimes.clear();
  }

  /// The transparent transactions since the stored frontiers, or since
  /// [found], which an earlier round of the same refresh read: a round that
  /// follows a new block then reads that block only, and not the whole
  /// history again.
  Future<_ZcashTransparentHistoryDiscovery> _discoverTransparentReceivers(
    int chainHeight,
    ZcashRecoveryCancellationToken? cancellation, [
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
        frontiers: _transparentHistoryFrontiers,
      );
    }

    // Keep progress speculative until the enclosing refresh authenticates and
    // applies every result, then persist it atomically with the wallet state.
    final nextFrontiers = Map<String, int>.of(
      found?.frontiers ?? _transparentHistoryFrontiers,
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
      cancellation,
    );
    cancellation?.throwIfCancelled();
    _validateTransparentActivity(
      initialActivity.activeAddresses,
      knownByAddress.keys.toSet(),
    );
    final activeAddresses = initialActivity.activeAddresses.toSet();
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
        if (transactions.length > 10000) {
          throw StateError(
            'transparent history exceeds the bounded 10000-transaction limit',
          );
        }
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

      cancellation?.throwIfCancelled();
      _state.transparent.registerAccountReceivers(
        account: account,
        viewingKeys: viewingKeys,
        additionalReceivers: additions,
      );
      for (final receiver in additions) {
        knownByAddress[receiver.address] = receiver;
      }
      await _saveState(cancellation);
      final additionalActivity = await _loadTransparentActivity(
        activity,
        additions.map((receiver) => receiver.address).toList(growable: false),
        chainHeight,
        nextFrontiers,
        cancellation,
      );
      cancellation?.throwIfCancelled();
      _validateTransparentActivity(
        additionalActivity.activeAddresses,
        additions.map((receiver) => receiver.address).toSet(),
      );
      activeAddresses.addAll(additionalActivity.activeAddresses);
      recordTransactions(additionalActivity.transactions);
    }
  }

  Future<ZcashTransparentActivityResult> _loadTransparentActivity(
    ZcashTransparentActivityCallback activity,
    List<String> addresses,
    int chainHeight,
    Map<String, int> nextFrontiers,
    ZcashRecoveryCancellationToken? cancellation,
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
      cancellation?.throwIfCancelled();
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
  /// deleted wallet's files are gone.
  void close() => _closed = true;

  bool _closed = false;

  void _requireOpen() {
    if (_closed) throw StateError('This Zcash wallet state is closed');
  }

  Future<void> _saveState(ZcashRecoveryCancellationToken? cancellation) async {
    cancellation?.throwIfCancelled();
    _requireOpen();
    _blockTimes.retainHeights({
      for (final entry in _state.history().entries) entry.height,
    });
    await _store.save(
      ZcashPersistedWalletState(
        syncState: _state,
        observedChainHeight: _observedChainHeight,
        transparentHistoryFrontiers: _transparentHistoryFrontiers,
        blockTimes: _blockTimes.toMap(),
      ),
    );
    cancellation?.throwIfCancelled();
  }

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

zcash.ZcashTransparentRefresh mergeAuthenticatedTransparentHistory({
  required zcash.ZcashTransparentState state,
  required zcash.ZcashTransparentRefresh refresh,
  required List<ZcashAuthenticatedTransparentTransaction> transactions,
}) {
  if (transactions.isEmpty) return refresh;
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
  final persistedOwnedOutputs = {
    for (final output in state.outputs) output.outpoint: output,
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

  final unspentOutpoints = {
    for (final output in refresh.unspentOutputs) output.outpoint,
  };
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
    unspentOutputs: refresh.unspentOutputs,
    historicalOutputs: historicalOutputs,
    observedSpends: spends.values.toList(growable: false),
  );
}

ZcashSyncSession openZcashSyncSession({
  required zcash.ZcashWalletSyncState state,
  required ZcashSyncDataSource source,
  required ZcashScanExecutor scanExecutor,
  required String network,
  void Function()? checkCancellation,
  ZcashBlockTimes? blockTimes,
  int rangeSize = 100,

  /// Told after each scanned range the height the scan has reached and the
  /// height of the chain: how far a long scan is.
  void Function(int scannedThrough, int chainHeight)? onProgress,

  /// Told how many of the blocks that are read again for the witnesses of
  /// the wallet's notes have been read.
  void Function(int scannedBlocks, int totalBlocks)? onWitnessProgress,

  /// Told why the witnesses could not be brought to the anchor of a send.
  void Function(Object error, StackTrace stackTrace)? onWitnessFailure,
}) {
  int? chainHeight;
  Future<T> checked<T>(Future<T> Function() operation) async {
    checkCancellation?.call();
    final result = await operation();
    checkCancellation?.call();
    return result;
  }

  return _ZcashChainSyncSession(
    state.syncThrough(
      chainTip: () async {
        final height = await checked(source.getTipHeight);
        chainHeight = height;
        return height;
      },
      fetchRange: (start, end) => checked(() async {
        final range = await source.getBlockRange(start, end);
        blockTimes?.record(range);
        return range;
      }),
      fetchTreeState: (height) => checked(() => source.getTreeState(height)),
      servedBlockHashAt: (height) => checked(() => source.getBlockHash(height)),
      scan: (envelope) => checked(() => scanExecutor.scan(envelope)),
      network: network,
      rangeSize: rangeSize,
    ),
    source,
    checkCancellation,
    onProgress == null
        ? null
        : (scannedThrough) {
            final height = chainHeight;
            if (height != null) onProgress(scannedThrough, height);
          },
    ({onAdvanced}) async {
      try {
        await state.keepIronwoodWitnesses(
          fetchRange: (start, end) =>
              checked(() => source.getBlockRange(start, end)),
          fetchTreeState: (height) =>
              checked(() => source.getTreeState(height)),
          scan: (envelope) => checked(() => scanExecutor.scan(envelope)),
          depth: zcashAnchorDepth,
          onAdvanced: onAdvanced,
          onProgress: onWitnessProgress,
        );
      } catch (error, stackTrace) {
        // A cancelled sync ends here, as it would anywhere else.
        checkCancellation?.call();
        onWitnessFailure?.call(error, stackTrace);
      }
    },
  );
}

class _ZcashChainSyncSession
    implements ZcashReorgRecoverableSyncSession, ZcashWitnessKeepingSession {
  const _ZcashChainSyncSession(
    this._sync,
    this._source,
    this._checkCancellation,
    this._onScanned,
    this._keepWitnesses,
  );

  final Future<void> Function({Future<void> Function()? onAdvanced})
  _keepWitnesses;

  @override
  Future<void> keepWitnesses({Future<void> Function()? onAdvanced}) =>
      _keepWitnesses(onAdvanced: onAdvanced);

  final zcash.ZcashChainSync _sync;
  final ZcashSyncDataSource _source;
  final void Function()? _checkCancellation;
  final void Function(int scannedThrough)? _onScanned;

  @override
  Future<zcash.ZcashSyncOutcome> syncToTip({
    Future<void> Function()? onAdvanced,
  }) async {
    while (true) {
      final outcome = await _sync.step();
      if (outcome is! zcash.ZcashSyncAdvanced) return outcome;
      _onScanned?.call(outcome.range.end);
      await onAdvanced?.call();
    }
  }

  @override
  Future<void> resumeFrom(zcash.ZcashReorgRecovery recovery) async {
    _checkCancellation?.call();
    final treeState = await _source.getTreeState(recovery.forkHeight);
    _checkCancellation?.call();
    _sync.resumeFrom(recovery: recovery, treeState: treeState);
    _checkCancellation?.call();
  }
}
