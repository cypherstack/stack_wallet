import 'dart:async';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

import 'zcash_account_session.dart';
import 'zcash_pending_send_store.dart';
import 'zcash_wallet_state_controller.dart';

typedef ZcashPreparedPaymentOutput = ({
  String encodedRecipient,
  int amountZatoshis,
  Uint8List? memo,
});

abstract class ZcashPreparedWalletSend {
  const ZcashPreparedWalletSend({
    required this.sessionGeneration,
    required this.encodedRecipient,
    required this.actualOutputPool,
    required this.memo,
  });

  final int sessionGeneration;
  final String encodedRecipient;
  final zcash.ProposalOutputPool actualOutputPool;
  final Uint8List? memo;

  String get transactionHex;
  String get txid;
  int get amountZatoshis;
  int get feeZatoshis;
  int get inputZatoshis;
  int get changeZatoshis;
  int get expiryHeight;

  List<ZcashPreparedPaymentOutput> get paymentOutputs => [
    (
      encodedRecipient: encodedRecipient,
      amountZatoshis: amountZatoshis,
      memo: memo,
    ),
  ];

  void requireValueConservation() {
    if (inputZatoshis != amountZatoshis + feeZatoshis + changeZatoshis) {
      throw StateError(
        'Prepared Zcash transaction does not conserve value: '
        '$inputZatoshis != $amountZatoshis + $feeZatoshis + $changeZatoshis',
      );
    }
  }
}

final class ZcashPreparedIronwoodSend extends ZcashPreparedWalletSend {
  ZcashPreparedIronwoodSend({
    required this.prepared,
    required super.sessionGeneration,
    required super.encodedRecipient,
    required super.actualOutputPool,
    required super.memo,
  }) {
    requireValueConservation();
  }

  final zcash.IronwoodPreparedPayment prepared;

  @override
  String get transactionHex => prepared.transactionHex;
  @override
  String get txid => prepared.txid;
  @override
  int get amountZatoshis => prepared.plan.amountZatoshis;
  @override
  int get feeZatoshis => prepared.plan.feeZatoshis;
  @override
  int get inputZatoshis => prepared.plan.inputZatoshis;
  @override
  int get changeZatoshis => prepared.plan.changeZatoshis;
  @override
  int get expiryHeight => prepared.expiryHeight;
}

final class ZcashPreparedIronwoodBatch extends ZcashPreparedWalletSend {
  ZcashPreparedIronwoodBatch({
    required this.prepared,
    required super.sessionGeneration,
  }) : outputs = List.unmodifiable(prepared.plan.outputs),
       super(
         encodedRecipient: prepared.plan.outputs.first.encodedAddress,
         actualOutputPool: prepared.plan.outputs.first.actualOutputPool,
         memo: prepared.plan.outputs.first.memo,
       ) {
    requireValueConservation();
  }

  final zcash.IronwoodPreparedPayments prepared;
  final List<zcash.ProposalOutput> outputs;

  @override
  List<ZcashPreparedPaymentOutput> get paymentOutputs => [
    for (final output in outputs)
      (
        encodedRecipient: output.encodedAddress,
        amountZatoshis: output.amountZatoshis,
        memo: output.memo,
      ),
  ];

  @override
  String get transactionHex => prepared.transactionHex;
  @override
  String get txid => prepared.txid;
  @override
  int get amountZatoshis => prepared.plan.amountZatoshis;
  @override
  int get feeZatoshis => prepared.plan.feeZatoshis;
  @override
  int get inputZatoshis => prepared.plan.inputZatoshis;
  @override
  int get changeZatoshis => prepared.plan.changeZatoshis;
  @override
  int get expiryHeight => prepared.expiryHeight;
}

/// Sapling notes moved to the wallet's own Ironwood receiver.
final class ZcashPreparedSaplingMove extends ZcashPreparedWalletSend {
  ZcashPreparedSaplingMove({
    required this.prepared,
    required super.sessionGeneration,
  }) : super(
         encodedRecipient: prepared.plan.output.encodedAddress,
         actualOutputPool: prepared.plan.output.actualOutputPool,
         memo: null,
       ) {
    requireValueConservation();
  }

  final zcash.SaplingPreparedPayment prepared;

  @override
  String get transactionHex => prepared.transactionHex;
  @override
  String get txid => prepared.txid;
  @override
  int get amountZatoshis => prepared.plan.amountZatoshis;
  @override
  int get feeZatoshis => prepared.plan.feeZatoshis;
  @override
  int get inputZatoshis => prepared.plan.inputZatoshis;
  @override
  int get changeZatoshis => prepared.plan.changeZatoshis;
  @override
  int get expiryHeight => prepared.expiryHeight;
}

/// Transparent coins moved to the wallet's own Ironwood receiver.
final class ZcashPreparedTransparentMove extends ZcashPreparedWalletSend {
  ZcashPreparedTransparentMove({
    required this.prepared,
    required this.expiryHeight,
    required super.sessionGeneration,
    required super.encodedRecipient,
  }) : super(actualOutputPool: zcash.ProposalOutputPool.ironwood, memo: null) {
    requireValueConservation();
  }

  final zcash.ShieldingPreparedSend prepared;

  @override
  final int expiryHeight;

  /// The coins the transaction spends, as `txid:index`.
  Set<String> get outpoints => {
    for (final coin in prepared.selection.coins) coin.outpoint,
  };

  @override
  String get transactionHex => prepared.transactionHex;
  @override
  String get txid => prepared.txid;
  @override
  int get amountZatoshis => prepared.shieldedZatoshis;
  @override
  int get feeZatoshis => prepared.feeZatoshis;
  @override
  int get inputZatoshis => prepared.selection.inputZatoshis;
  @override
  int get changeZatoshis => prepared.selection.changeZatoshis;
}

/// One transfer of Orchard funds to the wallet's own Ironwood receiver, in
/// the shape ZIP 318 gives it: one Orchard note in, one of the canonical
/// denominations out to Ironwood, and the rest back to Orchard.
final class ZcashPreparedOrchardTransfer extends ZcashPreparedWalletSend {
  ZcashPreparedOrchardTransfer({
    required this.transfer,
    required this.transactionHex,
    required this.txid,
    required this.noteZatoshis,
    required super.sessionGeneration,
    required super.encodedRecipient,
  }) : super(actualOutputPool: zcash.ProposalOutputPool.ironwood, memo: null) {
    requireValueConservation();
  }

  /// The schedule the transaction was built to. A transfer that was handed
  /// to a node before carries its transaction, which is then this one.
  final ZcashOrchardTransferRecord transfer;

  /// What the Orchard note it spends holds.
  final int noteZatoshis;

  /// Whether a node may have this transaction already.
  bool get isResubmission => transfer.wasSubmitted;

  @override
  final String transactionHex;
  @override
  final String txid;
  @override
  int get amountZatoshis => transfer.denominationZatoshis;
  @override
  int get feeZatoshis => transfer.feeZatoshis;
  @override
  int get inputZatoshis => noteZatoshis;
  @override
  int get changeZatoshis =>
      noteZatoshis - transfer.denominationZatoshis - transfer.feeZatoshis;
  @override
  int get expiryHeight => transfer.expiryHeight;
}

/// A pool whose funds [ZcashSendPreparationRequest.moveFrom] moves to
/// Ironwood, the one pool the wallet pays from. Sapling and transparent
/// funds move in one transaction. Orchard funds move in the transfers of
/// ZIP 318, one transaction for each.
enum ZcashMovablePool { sapling, transparent, orchard }

class ZcashSendPayment {
  const ZcashSendPayment({
    required this.recipient,
    required this.amountZatoshis,
    this.memo,
  });

  final String recipient;
  final int amountZatoshis;
  final Uint8List? memo;
}

class ZcashSendPreparationRequest {
  const ZcashSendPreparationRequest({
    required this.network,
    required this.sessionGeneration,
    required this.state,
    required this.pendingSends,
    required this.syncClient,
    required this.scanExecutor,
    required this.seedHex,
    required this.ironwoodChangeAddress,
    required this.payments,
    required this.targetHeight,
    required this.expiryHeight,
    required this.resolveSaplingProvingParameters,
    this.sendAll = false,
    this.regtestNu63ActivationHeight,
    this.moveFrom,
    this.saplingChangeAddress,
    this.unavailableOutpoints = const {},
    this.orchardTransfer,
    this.onWitnessProgress,
  });

  final zcash.ZcashNetwork network;
  final int sessionGeneration;
  final zcash.ZcashWalletSyncState state;
  final zcash.IronwoodPendingSendState pendingSends;
  final ZcashLightwalletdSyncClient syncClient;
  final ZcashScanExecutor scanExecutor;
  final String seedHex;
  final String ironwoodChangeAddress;
  final List<ZcashSendPayment> payments;
  final int targetHeight;
  final int expiryHeight;
  final Future<zcash.SaplingProvingParameters> Function()
  resolveSaplingProvingParameters;

  /// The one payment is meant to take everything that is free to spend. If
  /// its amount is exactly what the free notes hold, it is replaced by that
  /// less the fee of spending them. If it is not, the wallet's balance was
  /// out of date, and the payment is prepared as any other.
  final bool sendAll;
  final int? regtestNu63ActivationHeight;

  /// Told how many of the blocks a move reads for the witnesses of its notes
  /// have been read, after each piece of them. The wallet keeps witnesses
  /// for its Ironwood notes only. What it throws stops the move there.
  final void Function(int scannedBlocks, int totalBlocks)? onWitnessProgress;

  /// When set, the request has no [payments]: it moves what the wallet
  /// holds in this pool to [ironwoodChangeAddress], less the fee.
  final ZcashMovablePool? moveFrom;

  /// Where a move from Sapling returns what it does not move.
  final String? saplingChangeAddress;

  /// Transparent coins, as `txid:index`, that a move which may still be
  /// mined already spends.
  final Set<String> unavailableOutpoints;

  /// The transfer a move from Orchard builds, as it was scheduled.
  final ZcashOrchardTransferRecord? orchardTransfer;
}

/// Builds and proves the transfer of [plan] with the request's seed.
typedef ZcashOrchardTransferBuilder =
    FutureOr<zcash.IronwoodBuildResult> Function({
      required ZcashSendPreparationRequest request,
      required zcash.Zip318TransferPlan plan,
    });

/// Builds the transaction that moves [coins] to the Ironwood receiver of
/// [ZcashSendPreparationRequest.ironwoodChangeAddress]. [ironwoodFrontier] is
/// the Ironwood tree at the block before the target height, null while that
/// tree has no notes.
typedef ZcashTransparentMoveBuilder =
    FutureOr<zcash.ShieldingPreparedSend> Function({
      required ZcashSendPreparationRequest request,
      required zcash.TransparentCoinSet coins,
      required String? ironwoodFrontier,
    });

/// A move cannot be made as asked. [message] is shown to the user.
class ZcashMoveException implements Exception {
  const ZcashMoveException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// A move was stopped by the one who asked for it.
class ZcashMoveCancelledException implements Exception {
  const ZcashMoveCancelledException();

  @override
  String toString() => 'The move was cancelled.';
}

/// Stops a move that its caller no longer waits for.
final class ZcashMoveCancellation {
  bool _cancelled = false;

  bool get isCancelled => _cancelled;

  void cancel() => _cancelled = true;

  /// Throws [ZcashMoveCancelledException] once [cancel] was called.
  void check() {
    if (_cancelled) throw const ZcashMoveCancelledException();
  }
}

abstract interface class ZcashIronwoodSpendMaterialProvider {
  /// The witnesses of [candidates] at [anchorHeight].
  Future<zcash.ZcashSpendMaterial> acquire({
    required ZcashSendPreparationRequest request,
    required List<zcash.ZcashScannedNote> candidates,
    required int anchorHeight,
  });
}

final class ZcashNativeIronwoodSpendMaterialProvider
    implements ZcashIronwoodSpendMaterialProvider {
  const ZcashNativeIronwoodSpendMaterialProvider({
    this.chunkBlocks = zcash.defaultSpendMaterialChunkBlocks,
  });

  /// How many blocks are downloaded and scanned at once, by a send whose
  /// notes the wallet has kept no witnesses for: it scans the blocks since
  /// its oldest note again. The wallet keeps them as it syncs, at the
  /// anchor of a send prepared after a refresh, and such a send reads the
  /// anchor block only.
  final int chunkBlocks;

  @override
  Future<zcash.ZcashSpendMaterial> acquire({
    required ZcashSendPreparationRequest request,
    required List<zcash.ZcashScannedNote> candidates,
    required int anchorHeight,
  }) => zcash.acquireNativeSpendMaterial(
    wallet: request.state,
    request: zcash.ZcashSpendMaterialRequest.ironwood(
      accountFingerprint: request.state.accountFingerprint,
      notes: candidates,
      anchorHeight: anchorHeight,
    ),
    source: _StackSpendMaterialSource(
      network: request.network.ffiLabel,
      client: request.syncClient,
      scanExecutor: request.scanExecutor,
    ),
    chunkBlocks: chunkBlocks,
  );
}

/// A send of everything that one transaction cannot make: the funds are in
/// more notes than a transaction spends.
class ZcashTooManyNotesException implements Exception {
  const ZcashTooManyNotesException({
    required this.notes,
    required this.maximum,
    required this.sendableZatoshis,
  });

  /// How many notes are free to spend.
  final int notes;

  /// How many of them one transaction spends.
  final int maximum;

  /// What a send of the [maximum] largest notes pays, after its fee.
  final int sendableZatoshis;

  @override
  String toString() {
    final whole = sendableZatoshis ~/ 100000000;
    final fraction = (sendableZatoshis % 100000000)
        .toString()
        .padLeft(8, '0')
        .replaceFirst(RegExp(r'0+$'), '');
    final amount = fraction.isEmpty ? '$whole' : '$whole.$fraction';
    return 'The funds of this wallet are in $notes notes, and one '
        'transaction spends $maximum at most. Send $amount ZEC first, which '
        'is what the $maximum largest hold after the fee, and then the rest.';
  }
}

abstract interface class ZcashWalletSendService {
  Future<ZcashPreparedWalletSend> prepare(ZcashSendPreparationRequest request);

  Future<void> broadcast({
    required ZcashPreparedWalletSend prepared,
    required zcash.IronwoodPendingSendState pendingSends,
    required int chainHeight,
    required Future<void> Function() persist,
    required Future<ZcashSubmissionAcknowledgement> Function(
      String transactionHex,
    )
    submit,
  });
}

final class ZcashProductionWalletSendService implements ZcashWalletSendService {
  /// Whether [refusal] says that the node has the transaction, in its
  /// mempool or in a block: what zebrad and zcashd answer to a copy.
  @visibleForTesting
  static bool nodeHasIt(ZcashBroadcastRejectedException refusal) =>
      RegExp(r'already[ -](exists|in|queued|known)')
          .hasMatch(refusal.message.toLowerCase());

  const ZcashProductionWalletSendService({
    this.maxSpendNotes = 50,
    this.anchorDepth = zcashAnchorDepth,
    this.spendMaterialProvider =
        const ZcashNativeIronwoodSpendMaterialProvider(),
    this.ironwoodPaymentBackend,
    this.witnessChunkBlocks = zcash.defaultSpendMaterialChunkBlocks,
    this.transparentMoveBuilder = buildNativeTransparentMove,
    this.orchardTransferBuilder = buildNativeOrchardTransfer,
    this.random,
  });

  final int maxSpendNotes;

  /// See [zcashAnchorDepth].
  final int anchorDepth;
  final ZcashIronwoodSpendMaterialProvider spendMaterialProvider;
  final zcash.IronwoodPaymentBackend? ironwoodPaymentBackend;

  /// How many blocks a move from Sapling downloads and scans at once to
  /// witness its notes.
  final int witnessChunkBlocks;

  final ZcashTransparentMoveBuilder transparentMoveBuilder;

  final ZcashOrchardTransferBuilder orchardTransferBuilder;

  /// What the anchor of a transfer from Orchard is drawn with. A secure
  /// source when null.
  final Random? random;

  /// What ZIP 317 charges for each input of a transaction. A note or coin
  /// that holds no more costs as much to move as it is worth, so a move
  /// leaves it where it is.
  static const feePerInputZatoshis = 5000;

  /// The fee ZIP 317 sets for a move of [inputs] notes or coins from [pool]:
  /// [feePerInputZatoshis] for each of them, of which a Sapling transaction
  /// pays for two at least, and for the two actions of the Ironwood output.
  static int moveFeeZatoshis(ZcashMovablePool pool, int inputs) =>
      feePerInputZatoshis *
      (2 +
          switch (pool) {
            ZcashMovablePool.sapling => inputs < 2 ? 2 : inputs,
            ZcashMovablePool.transparent => inputs,
            // One Orchard action spends the note and makes its change.
            ZcashMovablePool.orchard => 1,
          });

  /// What moves from [pool] can take of [values], the worth of each of its
  /// movable notes or coins, largest first: all of it, or nothing when the
  /// first move, of the [maxInputs] largest, could not pay its fee.
  static int movableZatoshis(
    ZcashMovablePool pool,
    List<int> values, {
    int maxInputs = 50,
  }) {
    final first = values.take(maxInputs);
    final needed = moveFeeZatoshis(pool, first.length);
    final held = first.fold(0, (sum, value) => sum + value);
    return held > needed ? values.fold(0, (sum, value) => sum + value) : 0;
  }

  @override
  Future<void> broadcast({
    required ZcashPreparedWalletSend prepared,
    required zcash.IronwoodPendingSendState pendingSends,
    required int chainHeight,
    required Future<void> Function() persist,
    required Future<ZcashSubmissionAcknowledgement> Function(
      String transactionHex,
    )
    submit,
  }) async {
    // A send whose earlier submission has no known outcome may already be in
    // the node's mempool or in a block, and the node then refuses the copy.
    // Only the refusal of a first submission says the notes are free.
    final resubmission = pendingSends.records.any(
      (record) =>
          record.txid.toLowerCase() == prepared.txid.toLowerCase() &&
          record.broadcastState ==
              zcash.IronwoodPendingBroadcastState.indeterminate,
    );
    void refused() => resubmission
        ? pendingSends.markIndeterminate(prepared.txid)
        : pendingSends.releaseRejected(prepared.txid);
    // The record of the submission is stored before any byte leaves. When
    // that fails, nothing was submitted.
    Future<void> recorded() async {
      try {
        await persist();
      } on Object catch (error) {
        throw ZcashNotSubmittedException(
          'The send could not be recorded before it was submitted: $error',
        );
      }
    }

    // Submits a transaction the backend has no broadcast call for, keeping
    // its record in step with what the node answered.
    Future<void> submitTracked() async {
      pendingSends.markSubmitting(prepared.txid);
      try {
        await recorded();
        await submit(prepared.transactionHex);
        pendingSends.markAcknowledged(prepared.txid);
      } on ZcashBroadcastRejectedException {
        refused();
        rethrow;
      } on ZcashNotSubmittedException {
        // It never left the wallet, which frees its notes as a refusal does.
        refused();
        rethrow;
      } on Object {
        pendingSends.markIndeterminate(prepared.txid);
        rethrow;
      }
    }

    switch (prepared) {
      case ZcashPreparedIronwoodSend():
        ZcashNotSubmittedException? notSubmitted;
        try {
          await zcash.broadcastIronwoodPayment(
            payment: prepared.prepared,
            chainHeight: chainHeight,
            pendingSends: pendingSends,
            isRejection: (error) =>
                !resubmission &&
                (error is ZcashBroadcastRejectedException ||
                    error is ZcashNotSubmittedException),
            submit: (transactionHex) async {
              try {
                await recorded();
                await submit(transactionHex);
              } on ZcashNotSubmittedException catch (error) {
                notSubmitted = error;
                rethrow;
              }
              return '';
            },
          );
        } on zcash.IronwoodBroadcastException {
          // Reported as what it is, and not as a node's refusal.
          if (notSubmitted case final error?) throw error;
          rethrow;
        }
      case ZcashPreparedIronwoodBatch():
        pendingSends.requireBroadcastablePayments(
          prepared.prepared,
          chainHeight: chainHeight,
        );
        await submitTracked();
      case ZcashPreparedSaplingMove():
        pendingSends.requireBroadcastableSaplingPayment(
          prepared.prepared,
          chainHeight: chainHeight,
        );
        await submitTracked();
      case ZcashPreparedTransparentMove():
        // It has no pending record: a node refuses a second transaction that
        // spends the same coins, and the wallet holds them back meanwhile.
        if (chainHeight >= prepared.expiryHeight) {
          throw const ZcashMoveException(
            'This transaction can no longer be mined. Prepare it again.',
          );
        }
        await submit(prepared.transactionHex);
      case ZcashPreparedOrchardTransfer():
        // It has no pending record either: the wallet keeps the transfer
        // with its schedule.
        if (chainHeight >= prepared.expiryHeight) {
          throw const ZcashMoveException(
            'This transfer can no longer be mined. It will be scheduled '
            'again.',
          );
        }
        if (chainHeight < prepared.transfer.broadcastHeight) {
          throw StateError('An Orchard transfer was prepared ahead of time');
        }
        try {
          await submit(prepared.transactionHex);
        } on ZcashBroadcastRejectedException catch (refusal) {
          // A node that was handed the transaction before refuses the copy
          // when it still has it, or has mined it, and says so. Any other
          // refusal is one: the transfer was not sent.
          if (!prepared.isResubmission || !nodeHasIt(refusal)) rethrow;
        }
      default:
        throw StateError('Unknown Zcash prepared-send artifact');
    }
  }

  @override
  Future<ZcashPreparedWalletSend> prepare(
    ZcashSendPreparationRequest request,
  ) async {
    switch (request.moveFrom) {
      case ZcashMovablePool.sapling:
        return _prepareSaplingMove(request);
      case ZcashMovablePool.transparent:
        return _prepareTransparentMove(request);
      case ZcashMovablePool.orchard:
        return _prepareOrchardTransfer(request);
      case null:
        break;
    }
    if (request.sendAll && request.payments.length != 1) {
      throw ArgumentError('Sending everything takes a single recipient');
    }
    final outputs = [
      for (final payment in request.payments)
        _resolveOutput(
          network: request.network,
          payment: payment,
          targetHeight: request.targetHeight,
          expiryHeight: request.expiryHeight,
        ),
    ];
    return _prepareIronwood(request, outputs);
  }

  /// The ZIP 317 fee of paying one recipient in [pool] from [notes] Ironwood
  /// notes without change: 5000 zatoshis for each action. The Ironwood
  /// bundle has an action for each note and at least two, a transparent
  /// recipient adds one, and a Sapling recipient two, the padded outputs of
  /// its bundle. The builder quotes the fee again and refuses a send whose
  /// fee differs.
  @visibleForTesting
  static int sendAllFee(int notes, zcash.ProposalOutputPool pool) =>
      5000 *
      (max(2, notes) +
          switch (pool) {
            zcash.ProposalOutputPool.transparent => 1,
            zcash.ProposalOutputPool.sapling => 2,
            _ => 0,
          });

  /// How many of [notes], largest first, cover [paymentZatoshis] to
  /// [outputCount] recipients and the fee of spending that many notes. All of
  /// them when they do not: the planner then reports what is missing.
  static int _notesCovering(
    List<zcash.ZcashScannedNote> notes,
    int paymentZatoshis,
    int outputCount,
  ) {
    var value = 0;
    for (var count = 1; count <= notes.length; count++) {
      value += notes[count - 1].value;
      // ZIP 317 charges 5000 zatoshis for each action. An upper bound: an
      // action for each note, for each recipient and for the change, and two
      // more for the padding a bundle may add.
      final feeBound = 5000 * (count + outputCount + 3);
      if (value >= paymentZatoshis + feeBound) return count;
    }
    return notes.length;
  }

  /// Whether a payment to [recipient], in a transaction that targets
  /// [targetHeight], has a Sapling output. Such a transaction is proven with
  /// the Sapling parameters.
  static bool paysSapling({
    required zcash.ZcashNetwork network,
    required String recipient,
    required int targetHeight,
  }) =>
      _resolveOutput(
        network: network,
        payment: ZcashSendPayment(recipient: recipient, amountZatoshis: 1),
        targetHeight: targetHeight,
        expiryHeight: targetHeight,
      ).actualOutputPool ==
      zcash.ProposalOutputPool.sapling;

  static zcash.ProposalOutput _resolveOutput({
    required zcash.ZcashNetwork network,
    required ZcashSendPayment payment,
    required int targetHeight,
    required int expiryHeight,
  }) {
    final metadata = zcash.decodeNativeAddress(
      address: payment.recipient,
      network: network,
    );
    final inventory =
        metadata.receiverType == zcash.ZcashAddressReceiverType.unified
        ? zcash.inventoryUnifiedAddressReceivers(
            address: payment.recipient,
            network: network,
          )
        : null;
    return zcash.resolveProposalOutput(
      recipient: zcash.ProposalRecipient(
        address: payment.recipient,
        amountZatoshis: payment.amountZatoshis,
        memo: payment.memo,
      ),
      address: metadata,
      unifiedReceivers: inventory,
      network: zcash.ZcashAddressNetwork.fromJson(network.ffiLabel),
      targetHeight: targetHeight,
      transactionExpiryHeight: expiryHeight,
      currentUnixTime: DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000,
    );
  }

  /// Builds and proves off the UI isolate, which a proof would block for
  /// about a second for each note it spends. A test's backend, which is not
  /// a value, builds in place.
  Future<T> _proved<T>(
    T Function([zcash.IronwoodPaymentBackend? backend]) build,
  ) async {
    final backend = ironwoodPaymentBackend;
    return backend == null ? Isolate.run(build) : build(backend);
  }

  /// Funds [outputs] from the wallet's Ironwood notes, the one pool a
  /// payment spends from.
  Future<ZcashPreparedWalletSend> _prepareIronwood(
    ZcashSendPreparationRequest request,
    List<zcash.ProposalOutput> outputs,
  ) async {
    final spent = {
      for (final spend in request.state.ironwood.spends) spend.nullifier,
    };
    // A reservation lasts while its transaction can still be mined, which
    // includes the block being built on the current tip.
    final reserved = request.pendingSends.reservedNullifiersAt(
      request.targetHeight - 1,
    );
    // The tree the notes are spent from is the one some blocks below the
    // tip, and holds the notes up to there.
    final anchorHeight = request.targetHeight - 1 - anchorDepth;
    final candidates = <zcash.ZcashScannedNote>[
      for (final note in request.state.ironwood.notes)
        if (note.nullifier != null &&
            note.commitmentPosition != null &&
            note.height <= anchorHeight &&
            !spent.contains(note.nullifier) &&
            !reserved.contains(note.nullifier))
          note,
    ]..sort((left, right) => right.value.compareTo(left.value));
    final free = candidates.fold(0, (total, note) => total + note.value);
    final freeNotes = candidates.length;
    if (candidates.length > maxSpendNotes) {
      candidates.removeRange(maxSpendNotes, candidates.length);
    }
    if (candidates.isEmpty) {
      throw zcash.IronwoodSelectionException(
        zcash.IronwoodSelectionRefusal.insufficientFunds,
        'this wallet has no Ironwood notes that are free to spend',
      );
    }
    if (request.sendAll && request.payments.single.amountZatoshis == free) {
      // Beyond the two actions every send has, a note costs 5000 zatoshis
      // to spend: one that holds no more than that stays.
      while (candidates.length > 2 && candidates.last.value <= 5000) {
        candidates.removeLast();
      }
      final held = candidates.fold(0, (total, note) => total + note.value);
      final fee = sendAllFee(
        candidates.length,
        outputs.single.actualOutputPool,
      );
      if (held <= fee) {
        throw zcash.IronwoodSelectionException(
          zcash.IronwoodSelectionRefusal.insufficientFunds,
          'the notes that are free to spend hold $held zatoshis, which does '
          'not cover the fee of $fee',
        );
      }
      if (freeNotes > maxSpendNotes) {
        // One transaction cannot send everything. Paying what the largest
        // notes hold would be a payment of less than was asked for, with
        // nothing that says why: the user is told what can be sent.
        throw ZcashTooManyNotesException(
          notes: freeNotes,
          maximum: maxSpendNotes,
          sendableZatoshis: held - fee,
        );
      }
      final payment = request.payments.single;
      outputs = [
        _resolveOutput(
          network: request.network,
          payment: ZcashSendPayment(
            recipient: payment.recipient,
            amountZatoshis: held - fee,
            memo: payment.memo,
          ),
          targetHeight: request.targetHeight,
          expiryHeight: request.expiryHeight,
        ),
      ];
    } else {
      // Spending a note needs the blocks since it was received, so offer
      // the planner the largest notes that cover the payment, not every
      // note.
      final needed = _notesCovering(
        candidates,
        outputs.fold(0, (total, output) => total + output.amountZatoshis),
        outputs.length,
      );
      candidates.removeRange(needed, candidates.length);
    }

    final material = await spendMaterialProvider.acquire(
      request: request,
      candidates: candidates,
      anchorHeight: anchorHeight,
    );
    final provingParameters =
        outputs.any(
          (output) =>
              output.actualOutputPool == zcash.ProposalOutputPool.sapling,
        )
        ? await request.resolveSaplingProvingParameters()
        : null;
    final build = _IronwoodBuild(
      network: request.network,
      scan: material.scan,
      outputs: outputs,
      ironwoodChangeAddress: request.ironwoodChangeAddress,
      targetHeight: request.targetHeight,
      expiryHeight: request.expiryHeight,
      seedHex: request.seedHex,
      reservations: request.pendingSends,
      maxNotes: maxSpendNotes,
      provingParameters: provingParameters,
      regtestNu63ActivationHeight: request.regtestNu63ActivationHeight,
    );
    if (outputs.length > 1) {
      final prepared = await _proved(build.payments);
      request.pendingSends.addPreparedPayments(
        prepared,
        createdHeight: request.targetHeight - 1,
      );
      return ZcashPreparedIronwoodBatch(
        prepared: prepared,
        sessionGeneration: request.sessionGeneration,
      );
    }
    final output = outputs.single;
    final prepared = await _proved(build.payment);
    request.pendingSends.addPreparedPayment(
      prepared,
      createdHeight: request.targetHeight - 1,
    );
    return ZcashPreparedIronwoodSend(
      prepared: prepared,
      sessionGeneration: request.sessionGeneration,
      encodedRecipient: output.encodedAddress,
      actualOutputPool: output.actualOutputPool,
      memo: output.memo,
    );
  }

  /// The Sapling notes of [state] that are worth moving, not spent, and not
  /// held by a transaction of [pendingSends] that may still be mined at
  /// [chainHeight], largest first.
  ///
  /// Without [holdPrepared], a transaction that was prepared and never
  /// submitted holds nothing: the next preparation releases it.
  ///
  /// A move spends from the tree [anchorDepth] blocks below the tip, as a
  /// send does, so a note above that is left out.
  static List<zcash.ZcashScannedNote> movableSaplingNotes(
    zcash.ZcashWalletSyncState state,
    zcash.IronwoodPendingSendState? pendingSends,
    int chainHeight, {
    bool holdPrepared = true,
    int anchorDepth = zcashAnchorDepth,
  }) {
    final spent = {for (final spend in state.sapling.spends) spend.nullifier};
    final reserved = {
      for (final record
          in pendingSends?.records ?? const <zcash.IronwoodPendingSendRecord>[])
        if (record.sourcePool == zcash.ShieldedPendingSourcePool.sapling &&
            !record.isExpiredAt(chainHeight) &&
            (holdPrepared ||
                record.broadcastState !=
                    zcash.IronwoodPendingBroadcastState.prepared))
          ...record.selectedNullifiers,
    };
    return [
      for (final note in state.sapling.notes)
        if (note.nullifier != null &&
            note.commitmentPosition != null &&
            note.value > feePerInputZatoshis &&
            note.height <= chainHeight - anchorDepth &&
            !spent.contains(note.nullifier) &&
            !reserved.contains(note.nullifier))
          note,
    ]..sort((left, right) => right.value.compareTo(left.value));
  }

  /// The transparent coins of [state] that are worth moving, can be spent
  /// at [chainHeight] and are not among [unavailable], largest first.
  static List<zcash.ZcashTransparentOutput> movableTransparentCoins(
    zcash.ZcashWalletSyncState state,
    Set<String> unavailable,
    int chainHeight,
  ) {
    final outputs = {
      for (final output in state.transparent.unspentOutputs)
        '${output.txid}:${output.outputIndex}': output,
    };
    final coins = zcash.TransparentCoinSet.fromUtxos(
      utxos: outputs.values.map((output) => output.utxo),
      chainHeight: chainHeight,
      coinbaseOutpoints: {
        for (final entry in outputs.entries)
          if (entry.value.isCoinbase) entry.key,
      },
    );
    return [
      for (final coin in coins.spendable)
        if (!unavailable.contains(coin.outpoint) &&
            outputs[coin.outpoint]!.valueZatoshis > feePerInputZatoshis)
          outputs[coin.outpoint]!,
    ]..sort((left, right) => right.valueZatoshis.compareTo(left.valueZatoshis));
  }

  /// Moves the wallet's Sapling notes, the largest [maxSpendNotes] of them,
  /// to its Ironwood receiver.
  Future<ZcashPreparedWalletSend> _prepareSaplingMove(
    ZcashSendPreparationRequest request,
  ) async {
    final changeAddress = request.saplingChangeAddress;
    if (changeAddress == null || changeAddress.isEmpty) {
      throw StateError('A move from Sapling needs a Sapling change address');
    }
    final chainHeight = request.targetHeight - 1;
    final anchorHeight = chainHeight - anchorDepth;
    final notes = movableSaplingNotes(
      request.state,
      request.pendingSends,
      chainHeight,
      anchorDepth: anchorDepth,
    );
    if (notes.length > maxSpendNotes) {
      notes.removeRange(maxSpendNotes, notes.length);
    }
    if (notes.isEmpty) {
      throw const ZcashMoveException(
        'This wallet has no Sapling funds that are free to move.',
      );
    }
    // The wallet keeps witnesses for its Ironwood notes only. The backend
    // scans the blocks since the oldest note again, a piece at a time, finds
    // each note again, unspent, and ties the roots it ends on to the node's
    // trees at the anchor.
    final material = await zcash.acquireNativeSpendMaterial(
      wallet: request.state,
      request: zcash.ZcashSpendMaterialRequest.forPool(
        pool: 'sapling',
        accountFingerprint: request.state.accountFingerprint,
        notes: notes,
        anchorHeight: anchorHeight,
      ),
      source: _StackSpendMaterialSource(
        network: request.network.ffiLabel,
        client: request.syncClient,
        scanExecutor: request.scanExecutor,
      ),
      chunkBlocks: witnessChunkBlocks,
      onProgress: request.onWitnessProgress,
    );
    // The transaction names a root of the Ironwood tree for its output. A
    // tree without notes has none in the node's tree state.
    final ironwoodAnchor =
        material.scan.ironwoodAnchor ?? zcash.orchardFamilyEmptyTreeRootHex;
    final scan = zcash.ZcashScanResult(
      scannedBlocks: material.scan.scannedBlocks,
      discoveredNotes: material.scan.discoveredNotes,
      totalValue: material.scan.totalValue,
      notes: material.scan.notes,
      scannedHeightRange: material.scan.scannedHeightRange,
      saplingAnchor: material.anchor,
      ironwoodAnchor: ironwoodAnchor,
    );
    final provingParameters = await request.resolveSaplingProvingParameters();
    final prepared = await _proved(
      _SaplingMoveBuild(
        network: request.network,
        scan: scan,
        anchorHex: material.anchor,
        ironwoodAnchorHex: ironwoodAnchor,
        ironwoodAddress: request.ironwoodChangeAddress,
        saplingChangeAddress: changeAddress,
        targetHeight: request.targetHeight,
        expiryHeight: request.expiryHeight,
        seedHex: request.seedHex,
        reservations: request.pendingSends,
        maxNotes: maxSpendNotes,
        provingParameters: provingParameters,
        regtestNu63ActivationHeight: request.regtestNu63ActivationHeight,
      ).prepared,
    );
    request.pendingSends.addPreparedSaplingPayment(
      prepared,
      createdHeight: chainHeight,
    );
    return ZcashPreparedSaplingMove(
      prepared: prepared,
      sessionGeneration: request.sessionGeneration,
    );
  }

  /// Moves the wallet's transparent coins, the largest [maxSpendNotes] of
  /// them, to its Ironwood receiver.
  Future<ZcashPreparedWalletSend> _prepareTransparentMove(
    ZcashSendPreparationRequest request,
  ) async {
    final chainHeight = request.targetHeight - 1;
    final outputs = movableTransparentCoins(
      request.state,
      request.unavailableOutpoints,
      chainHeight,
    );
    if (outputs.length > maxSpendNotes) {
      outputs.removeRange(maxSpendNotes, outputs.length);
    }
    if (outputs.isEmpty) {
      throw const ZcashMoveException(
        'This wallet has no transparent funds that are free to move.',
      );
    }
    // The transaction names a root of the Ironwood tree. As for a send, it
    // is the one some blocks below the tip.
    final frontier = (await request.syncClient.getTreeState(
      chainHeight - anchorDepth,
    )).ironwood?.finalState;
    final zcash.ShieldingPreparedSend prepared;
    try {
      prepared = await transparentMoveBuilder(
        request: request,
        coins: zcash.TransparentCoinSet.fromUtxos(
          utxos: outputs.map((output) => output.utxo),
          chainHeight: chainHeight,
          coinbaseOutpoints: {
            for (final output in outputs)
              if (output.isCoinbase) '${output.txid}:${output.outputIndex}',
          },
        ),
        ironwoodFrontier: (frontier ?? '').isEmpty ? null : frontier,
      );
    } on zcash.TransparentSelectionException catch (e) {
      if (e.refusal == zcash.TransparentSelectionRefusal.insufficientFunds) {
        throw const ZcashMoveException(
          'The transparent funds of this wallet do not cover the fee of '
          'moving them.',
        );
      }
      rethrow;
    }
    return ZcashPreparedTransparentMove(
      prepared: prepared,
      // The builder sets the expiry itself, to its default.
      expiryHeight: request.targetHeight + 40,
      sessionGeneration: request.sessionGeneration,
      encodedRecipient: request.ironwoodChangeAddress,
    );
  }

  /// The fee of one transfer from Orchard.
  static const orchardTransferFeeZatoshis = zcash.zip318TransferFeeZatoshis;

  /// The parameters of ZIP 318 on [network]. On regtest the height NU6.3
  /// activates at is the node's.
  static zcash.Zip318Parameters orchardTransferParameters(
    zcash.ZcashNetwork network,
    int? regtestNu63ActivationHeight,
  ) => zcash.Zip318Parameters.forNetwork(
    zcash.ZcashConsensusNetwork.fromJson(network.ffiLabel),
    regtestNu63ActivationHeight: regtestNu63ActivationHeight,
  );

  /// The Orchard notes of [state] that are not spent, largest first.
  static List<zcash.ZcashScannedNote> unspentOrchardNotes(
    zcash.ZcashWalletSyncState state,
  ) {
    final spent = {for (final spend in state.orchard.spends) spend.nullifier};
    return [
      for (final note in state.orchard.notes)
        if (note.nullifier != null && !spent.contains(note.nullifier)) note,
    ]..sort((left, right) => right.value.compareTo(left.value));
  }

  /// The denominations the transfers of ZIP 318 move out of a note of
  /// [noteZatoshis], each transfer paying its fee from the same note. What
  /// is left is less than the smallest denomination and its fee.
  static List<int> orchardTransferParts(int noteZatoshis) =>
      const zcash.Zip318Denominations()
          .decomposeFunded(noteZatoshis, orchardTransferFeeZatoshis)
          .parts;

  /// Draws the next transfer of the Orchard funds of [state]: one
  /// denomination of its largest note, and the height it is sent at, which
  /// ZIP 318 puts a random number of blocks after the first anchor boundary
  /// the note can use. Null when no note funds a transfer.
  static ZcashOrchardTransferRecord? scheduleOrchardTransfer({
    required zcash.ZcashWalletSyncState state,
    required int chainHeight,
    required zcash.Zip318Parameters parameters,
    required Random random,
  }) {
    for (final note in unspentOrchardNotes(state)) {
      final parts = orchardTransferParts(note.value);
      if (parts.isEmpty) continue;
      final scheduled = zcash.Zip318Schedule.plan(
        decomposition: zcash.Zip318Decomposition(
          parts: [parts[random.nextInt(parts.length)]],
          residualZatoshis: 0,
          parameters: parameters,
        ),
        startHeight: chainHeight,
        canonicalFeeZatoshis: orchardTransferFeeZatoshis,
        fundingNoteHeight: note.height,
        rng: random,
        parameters: parameters,
      ).transfers.single;
      return ZcashOrchardTransferRecord(
        noteNullifier: note.nullifier!,
        denominationZatoshis: scheduled.denominationZatoshis,
        feeZatoshis: scheduled.feeZatoshis,
        broadcastHeight: scheduled.broadcastHeight,
        expiryHeight: scheduled.expiryHeight,
      );
    }
    return null;
  }

  /// Builds the transfer of [ZcashSendPreparationRequest.orchardTransfer].
  ///
  /// ZIP 318 anchors a transfer at a boundary every wallet shares, a
  /// multiple of 144 blocks that is one to four boundaries old, so that the
  /// anchor does not say when this wallet last synced. The note is witnessed
  /// at that height.
  Future<ZcashPreparedWalletSend> _prepareOrchardTransfer(
    ZcashSendPreparationRequest request,
  ) async {
    final transfer = request.orchardTransfer;
    if (transfer == null) {
      throw StateError('A transfer from Orchard needs its schedule');
    }
    final chainHeight = request.targetHeight - 1;
    final note = unspentOrchardNotes(request.state)
        .where((note) => note.nullifier == transfer.noteNullifier)
        .firstOrNull;
    if (note == null) {
      throw const ZcashMoveException(
        'The Orchard note of this transfer is no longer in the wallet.',
      );
    }
    final parameters = orchardTransferParameters(
      request.network,
      request.regtestNu63ActivationHeight,
    );
    final scheduled = zcash.Zip318ScheduledTransfer(
      denominationZatoshis: transfer.denominationZatoshis,
      feeZatoshis: transfer.feeZatoshis,
      broadcastHeight: transfer.broadcastHeight,
      expiryHeight: transfer.expiryHeight,
    );
    final zcash.Zip318BoundaryAnchors anchors;
    try {
      anchors = await zcash.Zip318BoundaryAnchors.draw(
        fundingNoteHeight: note.height,
        observedTipHeight: chainHeight,
        broadcastHeight: transfer.broadcastHeight,
        fetch: request.syncClient.getTreeState,
        rng: random ?? Random.secure(),
        parameters: parameters,
      );
    } on zcash.ZcashModelException catch (e) {
      throw ZcashMoveException(
        'This transfer cannot be anchored now: ${e.message}',
      );
    }
    final zcash.Zip318TransferPlan plan;
    try {
      // The wallet keeps witnesses for its Ironwood notes only. As for a
      // move from Sapling, the backend scans the blocks since the note again,
      // finds it again, unspent, and ties the roots it ends on to the node's
      // trees at the anchor.
      final material = await zcash.acquireNativeSpendMaterial(
        wallet: request.state,
        request: zcash.ZcashSpendMaterialRequest.forPool(
          pool: 'orchard',
          accountFingerprint: request.state.accountFingerprint,
          notes: [note],
          anchorHeight: anchors.boundaryHeight,
        ),
        source: _StackSpendMaterialSource(
          network: request.network.ffiLabel,
          client: request.syncClient,
          scanExecutor: request.scanExecutor,
        ),
        chunkBlocks: witnessChunkBlocks,
        onProgress: request.onWitnessProgress,
      );
      plan = zcash.Zip318TransferPlan.forTransfer(
        transfer: scheduled,
        funding: zcash.Zip318FundingSelection.select(
          transfer: scheduled,
          notes: material.notes,
        ),
        anchorHeight: anchors.boundaryHeight,
        orchardAnchorHex: material.anchor,
        // A tree without notes has no root in the node's tree state.
        ironwoodAnchorHex:
            material.scan.ironwoodAnchor ?? zcash.orchardFamilyEmptyTreeRootHex,
        observedTipHeight: chainHeight,
        recipientAddress: request.ironwoodChangeAddress,
        parameters: parameters,
      );
      plan.checkDueAt(chainHeight);
    } on zcash.Zip318PlanException catch (e) {
      throw ZcashMoveException(
        'This transfer cannot be made now: ${e.message}',
      );
    }
    final built = await orchardTransferBuilder(request: request, plan: plan);
    if (built.feeZatoshis != transfer.feeZatoshis ||
        built.expiryHeight != transfer.expiryHeight) {
      throw StateError(
        'The Orchard transfer was not built to its schedule: fee '
        '${built.feeZatoshis}, expiry ${built.expiryHeight}',
      );
    }
    return ZcashPreparedOrchardTransfer(
      transfer: transfer,
      transactionHex: built.transactionHex,
      txid: built.txid,
      noteZatoshis: note.value,
      sessionGeneration: request.sessionGeneration,
      encodedRecipient: request.ironwoodChangeAddress,
    );
  }

  /// The native [ZcashOrchardTransferBuilder], which proves off the UI
  /// isolate.
  static Future<zcash.IronwoodBuildResult> buildNativeOrchardTransfer({
    required ZcashSendPreparationRequest request,
    required zcash.Zip318TransferPlan plan,
  }) => Isolate.run(
    _OrchardTransferBuild(
      network: request.network.ffiLabel,
      plan: plan,
      seedHex: request.seedHex,
      regtestNu63ActivationHeight: request.regtestNu63ActivationHeight,
    ).built,
  );

  /// The native [ZcashTransparentMoveBuilder]: signs with the keys of the
  /// receivers the coins were found on, derived from the request's seed, and
  /// proves the Ironwood output off the UI isolate.
  static Future<zcash.ShieldingPreparedSend> buildNativeTransparentMove({
    required ZcashSendPreparationRequest request,
    required zcash.TransparentCoinSet coins,
    required String? ironwoodFrontier,
  }) => Isolate.run(
    _TransparentMoveBuild(
      network: request.network,
      receivers: request.state.transparent.receivers.toList(),
      coins: coins,
      ironwoodAddress: request.ironwoodChangeAddress,
      ironwoodFrontier: ironwoodFrontier,
      targetHeight: request.targetHeight,
      seedHex: request.seedHex,
      regtestNu63ActivationHeight: request.regtestNu63ActivationHeight,
    ).prepared,
  );
}

/// What the backend builds and proves a transfer from Orchard from: values
/// only, as [_IronwoodBuild].
final class _OrchardTransferBuild {
  const _OrchardTransferBuild({
    required this.network,
    required this.plan,
    required this.seedHex,
    required this.regtestNu63ActivationHeight,
  });

  final String network;
  final zcash.Zip318TransferPlan plan;
  final String seedHex;
  final int? regtestNu63ActivationHeight;

  zcash.IronwoodBuildResult built() => zcash.buildNativeZip318Transfer(
    network: network,
    plan: plan,
    seedHex: seedHex,
    regtestNu63ActivationHeight: regtestNu63ActivationHeight,
    now: DateTime.now().toUtc(),
  );
}

/// What the backend signs and proves a move of transparent coins from:
/// values only, as [_IronwoodBuild].
final class _TransparentMoveBuild {
  const _TransparentMoveBuild({
    required this.network,
    required this.receivers,
    required this.coins,
    required this.ironwoodAddress,
    required this.ironwoodFrontier,
    required this.targetHeight,
    required this.seedHex,
    required this.regtestNu63ActivationHeight,
  });

  final zcash.ZcashNetwork network;
  final List<zcash.ZcashTransparentReceiver> receivers;
  final zcash.TransparentCoinSet coins;
  final String ironwoodAddress;
  final String? ironwoodFrontier;
  final int targetHeight;
  final String seedHex;
  final int? regtestNu63ActivationHeight;

  zcash.ShieldingPreparedSend prepared() {
    final receivers = {
      for (final receiver in this.receivers) receiver.address: receiver,
    };
    final keys = <String, zcash.ZcashTransparentSpendingKey>{};
    try {
      return zcash.prepareNativeShieldingSend(
        network: network,
        destination: zcash.ShieldingDestination.ironwood,
        coins: coins,
        toAddress: ironwoodAddress,
        targetHeight: targetHeight,
        signingKeyForCoin: (coin) {
          final receiver = receivers[coin.utxo.address];
          if (receiver == null) {
            throw StateError('A transparent coin is on no known receiver');
          }
          final key = keys.putIfAbsent(receiver.address, () {
            final derived = zcash.deriveNativeTransparentSpendingKey(
              seedHex: seedHex,
              network: network,
              childIndex: receiver.childIndex,
              scope:
                  receiver.scope == zcash.ZcashTransparentReceiverScope.external
                  ? zcash.ZcashTransparentKeyScope.external
                  : zcash.ZcashTransparentKeyScope.internal,
            );
            if (derived.address != receiver.address) {
              derived.destroy();
              throw StateError(
                'The derived transparent key does not own the coin',
              );
            }
            return derived;
          });
          return key.secretKeyHex;
        },
        ironwoodAnchor: switch (ironwoodFrontier) {
          null => const zcash.IronwoodAnchorSource.anchor(
            zcash.orchardFamilyEmptyTreeRootHex,
          ),
          final frontier => zcash.IronwoodAnchorSource.tree(frontier),
        },
        seedHex: seedHex,
        regtestNu63ActivationHeight: regtestNu63ActivationHeight,
        now: DateTime.now().toUtc(),
        allowExperimentalBuild: true,
      );
    } finally {
      for (final key in keys.values) {
        key.destroy();
      }
    }
  }
}

/// What the backend builds and proves a send from: values only, so that the
/// build can be handed to another isolate.
final class _IronwoodBuild {
  const _IronwoodBuild({
    required this.network,
    required this.scan,
    required this.outputs,
    required this.ironwoodChangeAddress,
    required this.targetHeight,
    required this.expiryHeight,
    required this.seedHex,
    required this.reservations,
    required this.maxNotes,
    required this.provingParameters,
    required this.regtestNu63ActivationHeight,
  });

  final zcash.ZcashNetwork network;
  final zcash.ZcashScanResult scan;
  final List<zcash.ProposalOutput> outputs;
  final String ironwoodChangeAddress;
  final int targetHeight;
  final int expiryHeight;
  final String seedHex;
  final zcash.IronwoodPendingSendState reservations;
  final int maxNotes;
  final zcash.SaplingProvingParameters? provingParameters;
  final int? regtestNu63ActivationHeight;

  zcash.IronwoodPreparedPayment payment([
    zcash.IronwoodPaymentBackend? backend,
  ]) => zcash.prepareNativeIronwoodPayment(
    network: network,
    scan: scan,
    output: outputs.single,
    ironwoodChangeAddress: ironwoodChangeAddress,
    targetHeight: targetHeight,
    expiryHeight: expiryHeight,
    seedHex: seedHex,
    reservations: reservations,
    maxNotes: maxNotes,
    provingParameters: provingParameters,
    regtestNu63ActivationHeight: regtestNu63ActivationHeight,
    now: DateTime.now().toUtc(),
    allowExperimentalIronwoodBuild: true,
    backend: backend,
  );

  zcash.IronwoodPreparedPayments payments([
    zcash.IronwoodPaymentBackend? backend,
  ]) => zcash.prepareNativeIronwoodPayments(
    network: network,
    scan: scan,
    outputs: outputs,
    ironwoodChangeAddress: ironwoodChangeAddress,
    targetHeight: targetHeight,
    expiryHeight: expiryHeight,
    seedHex: seedHex,
    reservations: reservations,
    maxNotes: maxNotes,
    provingParameters: provingParameters,
    regtestNu63ActivationHeight: regtestNu63ActivationHeight,
    now: DateTime.now().toUtc(),
    allowExperimentalIronwoodBuild: true,
    backend: backend,
  );
}

/// What the backend builds and proves a move from Sapling from: values
/// only, as [_IronwoodBuild].
final class _SaplingMoveBuild {
  const _SaplingMoveBuild({
    required this.network,
    required this.scan,
    required this.anchorHex,
    required this.ironwoodAnchorHex,
    required this.ironwoodAddress,
    required this.saplingChangeAddress,
    required this.targetHeight,
    required this.expiryHeight,
    required this.seedHex,
    required this.reservations,
    required this.maxNotes,
    required this.provingParameters,
    required this.regtestNu63ActivationHeight,
  });

  final zcash.ZcashNetwork network;

  /// The notes to move, with their witnesses.
  final zcash.ZcashScanResult scan;

  /// The root of the Sapling tree the witnesses end on.
  final String anchorHex;
  final String ironwoodAnchorHex;
  final String ironwoodAddress;
  final String saplingChangeAddress;
  final int targetHeight;
  final int expiryHeight;
  final String seedHex;
  final zcash.IronwoodPendingSendState reservations;
  final int maxNotes;
  final zcash.SaplingProvingParameters provingParameters;
  final int? regtestNu63ActivationHeight;

  /// Throws a [ZcashMoveException] when the notes do not cover their fee.
  zcash.SaplingPreparedPayment prepared([
    zcash.IronwoodPaymentBackend? backend,
  ]) {
    // What all the notes pay in fees. The amount is the rest, so the planner
    // selects every note and the transaction has no change.
    final destination = ZcashProductionWalletSendService._resolveOutput(
      network: network,
      payment: ZcashSendPayment(recipient: ironwoodAddress, amountZatoshis: 1),
      targetHeight: targetHeight,
      expiryHeight: expiryHeight,
    );
    final saplingSpends = [
      for (final note in scan.notes)
        zcash.IronwoodBuildSpendNote.fromScannedNote(
          note,
          anchorHex: anchorHex,
        ),
    ];
    final ironwoodOutput = zcash.IronwoodBuildOutput(
      address: destination.receiverAddress,
    );
    final fee = backend != null
        ? backend
              .quote(
                zcash.IronwoodPaymentNativeRequest(
                  targetHeight: targetHeight,
                  expiryHeight: expiryHeight,
                  anchorHex: ironwoodAnchorHex,
                  saplingSpends: saplingSpends,
                  ironwoodSpends: const [],
                  outputs: const [],
                  ironwoodOutput: ironwoodOutput,
                  provingParameters: provingParameters,
                ),
              )
              .feeZatoshis
        : zcash
              .quoteNativeIronwoodFee(
                network: network,
                targetHeight: targetHeight,
                expiryHeight: expiryHeight,
                regtestNu63ActivationHeight: regtestNu63ActivationHeight,
                anchor: zcash.IronwoodAnchorSource.anchor(ironwoodAnchorHex),
                inputs: const [],
                outputs: const [],
                saplingSpends: saplingSpends,
                ironwoodOutput: ironwoodOutput,
                seedHex: seedHex,
                spendParamsPath: provingParameters.spendParamsPath,
                outputParamsPath: provingParameters.outputParamsPath,
                now: DateTime.now().toUtc(),
                allowExperimentalIronwoodBuild: true,
              )
              .feeZatoshis;
    final total = scan.notes.fold(0, (sum, note) => sum + note.value);
    if (total <= fee) {
      throw ZcashMoveException(
        'The Sapling funds of this wallet do not cover the $fee zatoshi fee '
        'of moving them.',
      );
    }
    return zcash.prepareNativeSaplingPayment(
      network: network,
      scan: scan,
      output: ZcashProductionWalletSendService._resolveOutput(
        network: network,
        payment: ZcashSendPayment(
          recipient: ironwoodAddress,
          amountZatoshis: total - fee,
        ),
        targetHeight: targetHeight,
        expiryHeight: expiryHeight,
      ),
      saplingChangeAddress: saplingChangeAddress,
      targetHeight: targetHeight,
      expiryHeight: expiryHeight,
      provingParameters: provingParameters,
      seedHex: seedHex,
      reservations: reservations,
      maxNotes: maxNotes,
      regtestNu63ActivationHeight: regtestNu63ActivationHeight,
      now: DateTime.now().toUtc(),
      allowExperimentalIronwoodBuild: true,
      backend: backend,
    );
  }
}

final class _StackSpendMaterialSource
    implements zcash.ZcashSpendMaterialSource, zcash.ZcashSubtreeRootSource {
  const _StackSpendMaterialSource({
    required this.network,
    required this.client,
    required this.scanExecutor,
  });

  @override
  final String network;
  final ZcashLightwalletdSyncClient client;
  final ZcashScanExecutor scanExecutor;

  @override
  Future<zcash.ZcashLightwalletdScanSource> fetchRange(int start, int end) =>
      client.getBlockRange(start, end);

  @override
  Future<zcash.TreeState> fetchTreeState(int height) =>
      client.getTreeState(height);

  /// None from a server that reports none: the acquisition then reads every
  /// block since the note.
  @override
  Future<List<zcash.ZcashSubtreeRoot>> fetchSubtreeRoots(String pool) async {
    final client = this.client;
    return client is ZcashLightwalletdSubtreeClient
        ? await (client as ZcashLightwalletdSubtreeClient).getSubtreeRoots(pool)
        : const [];
  }

  @override
  Future<zcash.ZcashScanResult> scan(zcash.ScanInputEnvelope input) =>
      scanExecutor.scan(input);
}
