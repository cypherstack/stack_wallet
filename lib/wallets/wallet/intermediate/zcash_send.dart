import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

// The error of a failed lightwalletd call, from the grpc that zcash uses.
// ignore: depend_on_referenced_packages
import 'package:grpc/grpc.dart' show GrpcError;
import 'package:meta/meta.dart';
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

import 'zcash_account_session.dart';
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
    required this.payments,
    required this.targetHeight,
    required this.expiryHeight,
    required this.resolveSaplingProvingParameters,
    this.sendAll = false,
    this.regtestNu63ActivationHeight,
    this.onWitnessProgress,
    this.onProving,
    this.cancellation,
  });

  final zcash.ZcashNetwork network;
  final int sessionGeneration;
  final zcash.ZcashWalletSyncState state;
  final zcash.IronwoodPendingSendState pendingSends;
  final ZcashLightwalletdSyncClient syncClient;
  final ZcashScanExecutor scanExecutor;
  final String seedHex;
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

  /// Told how many of the blocks read for the witnesses of the notes are
  /// read, after each piece of them, when the wallet kept none for them.
  /// What it throws stops the preparation there.
  final void Function(int scannedBlocks, int totalBlocks)? onWitnessProgress;

  /// Told when the transaction is built and proved, which takes about a
  /// second for each note it spends and reports nothing as it goes.
  final void Function()? onProving;

  /// Once cancelled, the preparation stops waiting for its proof, which
  /// goes on off the UI isolate and is thrown away: nothing of it is kept.
  final ZcashPreparationCancellation? cancellation;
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
    onProgress: request.onWitnessProgress,
  );
}

/// What [prove] gives, with [request] told that the proof is under way.
/// A cancelled request stops waiting for it.
Future<T> proving<T>(
  ZcashSendPreparationRequest request,
  Future<T> Function() prove,
) {
  request.cancellation?.check();
  request.onProving?.call();
  final proof = prove();
  return request.cancellation?.stopWaitingFor(proof) ?? proof;
}

/// A preparation was stopped by the one who asked for it.
class ZcashPreparationCancelledException implements Exception {
  const ZcashPreparationCancelledException();

  @override
  String toString() => 'The transaction was cancelled.';
}

/// Stops a preparation that its caller no longer waits for.
final class ZcashPreparationCancellation {
  final _cancelled = Completer<void>();

  bool get isCancelled => _cancelled.isCompleted;

  void cancel() {
    if (!_cancelled.isCompleted) _cancelled.complete();
  }

  /// Throws [ZcashPreparationCancelledException] once [cancel] was called.
  void check() {
    if (isCancelled) throw const ZcashPreparationCancelledException();
  }

  /// What [work] gives, or [ZcashPreparationCancelledException] as soon as
  /// [cancel] is called, while [work] goes on. Only for work that changes
  /// nothing of the preparation's, such as a refresh that other callers
  /// share.
  Future<T> stopWaitingFor<T>(Future<T> work) {
    if (isCancelled) {
      work.ignore();
      throw const ZcashPreparationCancelledException();
    }
    return Future.any([
      work,
      _cancelled.future.then<T>(
        (_) => throw const ZcashPreparationCancelledException(),
      ),
    ]);
  }
}

/// The most bytes a memo holds, as UTF-8 text.
const zcashMemoMaxBytes = zcash.maxMemoLengthBytes;

/// What the user is told of a memo to a transparent address, which cannot
/// take one.
const zcashTransparentMemoRefusal =
    'A transparent address cannot take a memo. Send without the memo, or to '
    'a shielded address.';

/// A payment of a set amount, as a trade or an order asks, that the wallet
/// would make as a send of everything: the amount is the whole spendable
/// balance, and the fee of the send would come out of it.
class ZcashAmountShortException implements Exception {
  const ZcashAmountShortException();

  @override
  String toString() =>
      'The amount is the whole spendable balance of this wallet, which '
      'leaves nothing for the fee. Add funds to the wallet first.';
}

/// A send that one transaction cannot make, of everything or of an amount
/// the wallet holds: the funds are in more notes than a transaction spends.
class ZcashTooManyNotesException implements Exception {
  const ZcashTooManyNotesException({
    required this.notes,
    required this.maximum,
    required this.sendableZatoshis,
    this.recipients = 1,
  });

  /// How many recipients the send pays.
  final int recipients;

  /// How many notes are free to spend.
  final int notes;

  /// How many of them one transaction spends.
  final int maximum;

  /// What a send of the [maximum] largest notes pays, after its fee.
  final int sendableZatoshis;

  /// What the user is told, with [amount], which is [sendableZatoshis] as
  /// the views format an amount of the wallet's coin.
  String describe(String amount) => recipients > 1
      ? 'The funds of this wallet are in $notes notes, and one transaction '
            'spends $maximum at most, which hold $amount after the fee. Pay '
            'these recipients in separate sends.'
      : 'The funds of this wallet are in $notes notes, and one transaction '
            'spends $maximum at most. Send $amount first, which is what the '
            '$maximum largest hold after the fee, and then the rest.';

  @override
  String toString() => describe('$sendableZatoshis zatoshis');
}

/// What the user is told of [error], of a send or of the wallet's node.
/// [amount] words zatoshis as the views show an amount of the wallet's coin.
///
/// The errors of the Zcash backend name their class and count in zatoshis.
/// The refusals a user runs into, and the failures to reach the node, are
/// worded here, and the others are shown without the name of their class.
String zcashErrorText(Object error, String Function(int zatoshis) amount) {
  if (error is ZcashTooManyNotesException) {
    return error.describe(amount(error.sendableZatoshis));
  }
  if (error is zcash.IronwoodSelectionException &&
      error.refusal == zcash.IronwoodSelectionRefusal.insufficientFunds) {
    return 'The funds this wallet can spend now do not cover the amount and '
        'its fee. Funds received lately, the change of a send among them, '
        'can be spent once they have ${zcashAnchorDepth + 1} confirmations.';
  }
  if (error is zcash.ProposalRoutingException &&
      error.refusal == zcash.ProposalRoutingRefusal.transparentMemo) {
    return zcashTransparentMemoRefusal;
  }
  if (error is ZcashTorNotConnectedException) {
    return 'Tor is not connected, and the Tor killswitch is on. Connect Tor, '
        'or turn the killswitch off, in the Tor settings.';
  }
  if (error is ZcashNodeSettingsException) return error.message;
  if (error is ZcashBroadcastRejectedException) {
    return error.message.isEmpty
        ? 'The node refused the transaction.'
        : 'The node refused the transaction: ${error.message}';
  }
  // The broadcast of a payment to one recipient wraps the node's refusal.
  if (error is zcash.IronwoodBroadcastException &&
      error.refusal == zcash.IronwoodBroadcastRefusal.rejected &&
      error.cause is ZcashBroadcastRejectedException) {
    return zcashErrorText(error.cause!, amount);
  }
  if (error is ZcashNetworkMismatchException) {
    return 'The node is on another Zcash network than this wallet. Choose '
        'another node in the settings.';
  }
  if (error is ZcashReadinessTimeoutException ||
      error is TimeoutException ||
      error is SocketException ||
      error is GrpcError ||
      error is zcash.LightwalletdClientException ||
      error is zcash.Socks5Exception) {
    return 'The wallet could not reach its node, or the node did not answer '
        'as it should. Check the internet connection, Tor if it is on, and '
        'the node in the settings, then try again.';
  }
  final text = error.toString();
  // The name of the error's class, or what Dart writes for a StateError or
  // an ArgumentError in its place.
  final name = RegExp(
    r'^(?:(?:[A-Z]\w*)?(?:Exception|Error)|Bad state'
    r'|Invalid argument(?:\(s\))?(?: \([^)]*\))?): ',
  ).firstMatch(text);
  if (name == null || name.end == text.length) return text;
  final message = text
      .substring(name.end)
      // A whole number of zatoshis. One too large to be an amount is left
      // as it is written.
      .replaceAllMapped(RegExp(r'(?<![\d.])(\d+) zatoshis\b'), (match) {
        final zatoshis = int.tryParse(match[1]!);
        return zatoshis == null ? match[0]! : amount(zatoshis);
      });
  return message[0].toUpperCase() + message.substring(1);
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
  static bool nodeHasIt(ZcashBroadcastRejectedException refusal) =>
      RegExp(r'already[ -](exists|in|queued|known)')
          .hasMatch(refusal.message.toLowerCase());

  /// How many blocks a send that a node took may go without one holding it
  /// before it is handed to the node again: the node may have lost it, as
  /// on a restart, before it reached other nodes.
  static const handAgainAfterBlocks = 10;

  /// The sends of [pending] that a node took, which no block holds (their
  /// txids are not in [mined]) and one still can at [chainHeight], and that
  /// were last handed to a node [handAgainAfterBlocks] blocks ago or more:
  /// at the height [handedAt] has for them, by lower-case txid, or else at
  /// the height they were made at.
  static List<zcash.IronwoodPendingSendRecord> sendsToHandAgain(
    zcash.IronwoodPendingSendState pending, {
    required Set<String> mined,
    required int chainHeight,
    Map<String, int> handedAt = const {},
  }) => [
    for (final record in pending.records)
      if (record.broadcastState ==
              zcash.IronwoodPendingBroadcastState.acknowledged &&
          record.transactionHex.isNotEmpty &&
          !record.isExpiredAt(chainHeight) &&
          !mined.contains(record.txid.toLowerCase()) &&
          chainHeight -
                  (handedAt[record.txid.toLowerCase()] ??
                      record.createdHeight) >=
              handAgainAfterBlocks)
        record,
  ];

  const ZcashProductionWalletSendService({
    this.maxSpendNotes = 50,
    this.anchorDepth = zcashAnchorDepth,
    this.spendMaterialProvider =
        const ZcashNativeIronwoodSpendMaterialProvider(),
    this.ironwoodPaymentBackend,
  });

  final int maxSpendNotes;

  /// See [zcashAnchorDepth].
  final int anchorDepth;
  final ZcashIronwoodSpendMaterialProvider spendMaterialProvider;
  final zcash.IronwoodPaymentBackend? ironwoodPaymentBackend;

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
      } on ZcashBroadcastRejectedException catch (refusal) {
        // A node that has it, from a submission whose answer was lost,
        // refuses the copy and says so: it is sent.
        if (nodeHasIt(refusal)) {
          pendingSends.markAcknowledged(prepared.txid);
          return;
        }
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
              } on ZcashBroadcastRejectedException catch (refusal) {
                // A node that has it, from a submission whose answer was
                // lost, refuses the copy and says so: it is sent.
                if (!nodeHasIt(refusal)) rethrow;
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
      default:
        throw StateError('Unknown Zcash prepared-send artifact');
    }
  }

  @override
  Future<ZcashPreparedWalletSend> prepare(
    ZcashSendPreparationRequest request,
  ) async {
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

  /// The smallest fee ZIP 317 sets: 5000 zatoshis for each of the two
  /// actions that every transaction pays for.
  static const smallestFeeZatoshis = 10000;

  /// The ZIP 317 fee of paying one recipient in [pool] from [notes] Ironwood
  /// notes without change: 5000 zatoshis for each action. The Ironwood
  /// bundle has an action for each note and at least two, a transparent
  /// recipient adds one, and a Sapling recipient two, the padded outputs of
  /// its bundle. The builder quotes the fee again and refuses a send whose
  /// fee differs.
  @visibleForTesting
  static int sendAllFee(int notes, zcash.ProposalOutputPool pool) =>
      paymentFee(notes, [pool], change: false);

  /// The ZIP 317 fee of paying a recipient in each of [pools] from [notes]
  /// Ironwood notes, with [change] back to Ironwood: 5000 zatoshis for each
  /// action. The Ironwood bundle has an action for each note, recipient in
  /// it and change, and at least two; a transparent recipient adds one, and
  /// Sapling recipients one each, two at least.
  static int paymentFee(
    int notes,
    Iterable<zcash.ProposalOutputPool> pools, {
    bool change = true,
  }) {
    var ironwood = change ? 1 : 0;
    var transparent = 0;
    var sapling = 0;
    for (final pool in pools) {
      switch (pool) {
        case zcash.ProposalOutputPool.transparent:
          transparent++;
        case zcash.ProposalOutputPool.sapling:
          sapling++;
        default:
          ironwood++;
      }
    }
    return 5000 *
        (max(2, max(notes, ironwood)) +
            transparent +
            (sapling == 0 ? 0 : max(2, sapling)));
  }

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
      outputPool(
        network: network,
        recipient: recipient,
        targetHeight: targetHeight,
      ) ==
      zcash.ProposalOutputPool.sapling;

  /// The pool a payment to [recipient] is paid in, in a transaction that
  /// targets [targetHeight].
  static zcash.ProposalOutputPool outputPool({
    required zcash.ZcashNetwork network,
    required String recipient,
    required int targetHeight,
  }) => _resolveOutput(
    network: network,
    payment: ZcashSendPayment(recipient: recipient, amountZatoshis: 1),
    targetHeight: targetHeight,
    expiryHeight: targetHeight,
  ).actualOutputPool;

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
    ZcashSendPreparationRequest request,
    T Function([zcash.IronwoodPaymentBackend? backend]) build,
  ) {
    final backend = ironwoodPaymentBackend;
    return proving(
      request,
      backend == null
          ? () => Isolate.run(build)
          : () => Future.sync(() => build(backend)),
    );
  }

  /// Funds [outputs] from the wallet's Ironwood notes, the one pool this
  /// wallet spends from.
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
    // Beyond the two actions every send has, a note costs 5000 zatoshis to
    // spend: a send of everything leaves one that holds no more than that.
    var worthSpending = candidates.length;
    while (worthSpending > 2 && candidates[worthSpending - 1].value <= 5000) {
      worthSpending--;
    }
    final heldWorthSpending = candidates
        .take(worthSpending)
        .fold(0, (total, note) => total + note.value);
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
      if (candidates.length > worthSpending) {
        candidates.removeRange(worthSpending, candidates.length);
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
      if (worthSpending > maxSpendNotes) {
        // One transaction cannot send everything. Paying what the largest
        // notes hold would be a payment of less than was asked for, with
        // nothing that says why: the user is told what can be sent. The
        // notes a send of everything leaves are not counted.
        throw ZcashTooManyNotesException(
          notes: worthSpending,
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
      if (worthSpending > maxSpendNotes) {
        // The wallet holds the payment, in more notes than one transaction
        // spends. The user is told what can be sent, and not that the funds
        // are short.
        final largest = candidates.fold(0, (total, note) => total + note.value);
        final asked = outputs.fold(
          0,
          (total, output) => total + output.amountZatoshis,
        );
        final pools = [for (final output in outputs) output.actualOutputPool];
        // The largest notes pay for every one of them spent, change or not.
        int fee(int notes) => outputs.length == 1
            ? sendAllFee(notes, pools.single)
            : paymentFee(notes, pools);
        if (largest - fee(candidates.length) < asked &&
            heldWorthSpending - fee(worthSpending) >= asked) {
          throw ZcashTooManyNotesException(
            notes: worthSpending,
            maximum: maxSpendNotes,
            sendableZatoshis: largest - fee(candidates.length),
            recipients: outputs.length,
          );
        }
      }
      candidates.removeRange(needed, candidates.length);
      // What these notes cannot pay with the smallest fee there is, is
      // refused here: before the blocks of their witnesses are read, and
      // before the parameters of a Sapling recipient are downloaded. The
      // planner refuses what is short by less.
      final held = candidates.fold(0, (total, note) => total + note.value);
      final payment = outputs.fold(
        0,
        (total, output) => total + output.amountZatoshis,
      );
      if (held < payment + smallestFeeZatoshis) {
        throw zcash.IronwoodSelectionException(
          zcash.IronwoodSelectionRefusal.insufficientFunds,
          'the notes that are free to spend hold $held zatoshis, which does '
          'not cover $payment and its fee',
        );
      }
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
      targetHeight: request.targetHeight,
      expiryHeight: request.expiryHeight,
      seedHex: request.seedHex,
      reservations: request.pendingSends,
      maxNotes: maxSpendNotes,
      provingParameters: provingParameters,
      regtestNu63ActivationHeight: request.regtestNu63ActivationHeight,
    );
    if (outputs.length > 1) {
      final prepared = await _proved(request, build.payments);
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
    final prepared = await _proved(request, build.payment);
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
}

/// What the backend builds and proves a send from: values only, so that the
/// build can be handed to another isolate.
final class _IronwoodBuild {
  const _IronwoodBuild({
    required this.network,
    required this.scan,
    required this.outputs,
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
