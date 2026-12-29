import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

// The error of a failed lightwalletd call, from the grpc that zcash uses.
// ignore: depend_on_referenced_packages
import 'package:grpc/grpc.dart' show GrpcError;
import 'package:convert/convert.dart' show hex;
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

import 'zcash_account_session.dart';
import 'zcash_database_delivery.dart';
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

  Set<String> get outpoints => const {};
  String? get token => null;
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

/// A single-use authorization on this open wallet. Only the native delivery
/// transaction can extract it. The UI receives display details and a digest.
final class ZcashWalletProposal extends ZcashPreparedWalletSend {
  ZcashWalletProposal({
    required this.token,
    required this.txid,
    required this.inputZatoshis,
    required this.changeZatoshis,
    required this.amountZatoshis,
    required this.feeZatoshis,
    required this.expiryHeight,
    required this.nullifiers,
    required this.outpoints,
    required this.outputs,
    required super.sessionGeneration,
  }) : super(
         encodedRecipient: outputs.first.address!,
         actualOutputPool: outputs.first.pool,
         memo: _memo(outputs.first),
       ) {
    requireValueConservation();
  }

  @override
  final String token;
  final List<zcash.ZcashWalletPayment> outputs;
  final Set<String> nullifiers;
  @override
  final Set<String> outpoints;
  @override
  final String txid;
  @override
  final int inputZatoshis;
  @override
  final int changeZatoshis;
  @override
  final int amountZatoshis;
  @override
  final int feeZatoshis;
  @override
  final int expiryHeight;
  @override
  String get transactionHex => '';

  static Uint8List? _memo(zcash.ZcashWalletPayment output) =>
      output.memoHex == null
      ? null
      : Uint8List.fromList(hex.decode(output.memoHex!));

  @override
  List<ZcashPreparedPaymentOutput> get paymentOutputs => [
    for (final output in outputs)
      (
        encodedRecipient: output.address!,
        amountZatoshis: output.amountZatoshis,
        memo: _memo(output),
      ),
  ];

  Future<void> discard(ZcashDatabaseCall invoke) async {
    await invoke({
      'op': 'delivery',
      'action': 'discard',
      'txid': txid,
      'token': token,
    });
  }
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
  ZcashSendPreparationRequest({
    required this.network,
    required this.sessionGeneration,
    required this.state,
    required this.pendingSends,
    required this.database,
    required this.seedHex,
    required this.payments,
    required this.targetHeight,
    this._expiryHeight,
    required this.resolveSaplingProvingParameters,
    this.sendAll = false,
    this.regtestNu63ActivationHeight,
    this.onSyncProgress,
    this.onProving,
    this.cancellation,
  });

  final zcash.ZcashNetwork network;
  final int sessionGeneration;
  final zcash.ZcashWalletSyncState state;

  /// The sends of the wallet, whose notes are not free while a block can
  /// still hold them.
  final List<zcash.ZcashWalletSend> pendingSends;
  final ZcashDatabaseCall database;
  final String seedHex;
  final List<ZcashSendPayment> payments;
  final int targetHeight;
  final int? _expiryHeight;
  int get expiryHeight => _expiryHeight ?? fees.expiryHeight;

  late final fees = zcash.NativeZcashFees(
    network: network.ffiLabel,
    targetHeight: targetHeight,
    regtestNu63ActivationHeight: regtestNu63ActivationHeight,
  );

  final Future<zcash.SaplingProvingParameters> Function()
  resolveSaplingProvingParameters;

  /// Max pays the selected notes less the fee only when the requested
  /// amount still matches the wallet's economic balance after refresh.
  final bool sendAll;
  final int? regtestNu63ActivationHeight;

  /// New blocks scanned while the caller waits for the shared sync.
  final void Function(int scannedBlocks, int totalBlocks)? onSyncProgress;

  /// Told when the transaction is built and proved, which takes about a
  /// second for each note it spends and reports nothing as it goes.
  final void Function()? onProving;

  /// Once cancelled, the preparation stops waiting for its proof, which
  /// goes on off the UI isolate and is thrown away: nothing of it is kept.
  final ZcashPreparationCancellation? cancellation;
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
  /// nothing of the preparation's, such as the download of parameters or a
  /// refresh that other callers share.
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

/// A prepared payment differs from what the user asked to pay.
class ZcashAmountShortException implements Exception {
  const ZcashAmountShortException();

  @override
  String toString() =>
      'The prepared payment does not match the requested amount. '
      'Nothing was sent.';
}

/// The payment fits, but the fee would leave the recipient short.
class ZcashFeeShortException extends zcash.IronwoodSelectionException {
  ZcashFeeShortException(this.shortfallZatoshis)
    : super(
        zcash.IronwoodSelectionRefusal.insufficientFunds,
        'The balance covers the payment but not its fee.',
      );

  final int shortfallZatoshis;

  String describe(String amount) =>
      'The payment and network fee exceed the available funds by $amount.';

  @override
  String toString() => message;
}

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

  /// Names no amount: the send views write the error they catch to the log.
  @override
  String toString() => describe('a smaller amount');
}

/// What the user is told of [error], of a send or of the wallet's node.
/// [amount] words zatoshis as the views show an amount of the wallet's coin.
///
/// The errors of the Zcash backend name their class and count in zatoshis.
/// The refusals a user runs into, and the failures to reach the node, are
/// worded here, and the others are shown without the name of their class.
String zcashErrorText(Object error, String Function(int zatoshis) amount) {
  if (error is ZcashFeeShortException) {
    return error.describe(amount(error.shortfallZatoshis));
  }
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
    required int chainHeight,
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

  /// Those of [sends] that a node took, which no block holds (their
  /// txids are not in [mined]) and one still can at [chainHeight], and that
  /// were last handed to a node [handAgainAfterBlocks] blocks ago or more:
  /// at the height [handedAt] has for them, by lower-case txid, or else at
  /// the height they were made at.
  static List<zcash.ZcashWalletSend> sendsToHandAgain(
    List<zcash.ZcashWalletSend> sends, {
    required Set<String> mined,
    required int chainHeight,
    Map<String, int> handedAt = const {},
  }) => [
    for (final send in sends)
      if (send.accepted &&
          !send.isExpiredAt(chainHeight) &&
          !mined.contains(send.txid.toLowerCase()) &&
          chainHeight -
                  (handedAt[send.txid.toLowerCase()] ?? send.createdHeight) >=
              handAgainAfterBlocks)
        send,
  ];

  const ZcashProductionWalletSendService({
    this.maxSpendNotes = 50,
    this.anchorDepth = zcashAnchorDepth,
  });

  final int maxSpendNotes;
  final int anchorDepth;

  @override
  Future<void> broadcast({
    required ZcashPreparedWalletSend prepared,
    required int chainHeight,
    required Future<ZcashSubmissionAcknowledgement> Function(
      String transactionHex,
    )
    submit,
  }) async {
    if (chainHeight >= prepared.expiryHeight) {
      throw const ZcashNotSubmittedException(
        'This transaction can no longer be mined. Prepare it again.',
      );
    }
    // The wallet's database records the submission before any byte leaves,
    // and then what the node answered: see [submitZcashDelivery].
    try {
      await submit(prepared.transactionHex);
    } on ZcashBroadcastRejectedException catch (refusal) {
      // A node that has it, from a submission whose answer was lost, refuses
      // the copy and says so: it is sent.
      if (!nodeHasIt(refusal)) rethrow;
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
          fees: request.fees,
        ),
    ];
    return _prepareIronwood(request, outputs);
  }

  /// Quote the padded bundles once. Each input beyond the actions the
  /// Ironwood bundle already pays for adds one marginal fee.
  static int Function(int) paymentFee(
    zcash.NativeZcashFees fees,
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
    final quote = zcash.NativeZcashFees(
      network: fees.network,
      targetHeight: fees.targetHeight,
      ironwoodInputs: 1,
      ironwoodOutputs: ironwood,
      saplingOutputs: sapling,
      transparentOutputs: transparent,
    );
    return (notes) =>
        quote.fee + max(0, notes - quote.ironwoodActions) * quote.marginal;
  }

  /// The recipient pool for the same target and expiry as the fee estimate.
  static zcash.ProposalOutputPool outputPool({
    required zcash.ZcashNetwork network,
    required String recipient,
    required zcash.NativeZcashFees fees,
  }) => _resolveOutput(
    network: network,
    payment: ZcashSendPayment(recipient: recipient, amountZatoshis: 1),
    targetHeight: fees.targetHeight,
    expiryHeight: fees.expiryHeight,
    fees: fees,
  ).actualOutputPool;

  static zcash.ProposalOutput _resolveOutput({
    required zcash.ZcashNetwork network,
    required ZcashSendPayment payment,
    required int targetHeight,
    required int expiryHeight,
    zcash.NativeZcashFees? fees,
  }) {
    final (:metadata, :inventory) = zcash.decodePaymentAddress(
      address: payment.recipient,
      network: network,
    );
    final output = zcash.resolveProposalOutput(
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
    // ZIP 219 closes Sapling to deposits. A move out still pays Ironwood.
    if (output.actualOutputPool == zcash.ProposalOutputPool.sapling) {
      final quote =
          fees ??
          zcash.NativeZcashFees(
            network: network.ffiLabel,
            targetHeight: targetHeight,
          );
      if (quote.saplingDepositsClosed) {
        throw const zcash.ProposalRoutingException(
          zcash.ProposalRoutingRefusal.noSupportedReceiver,
          'Sapling deposits are closed. Ask for an Ironwood address.',
        );
      }
    }
    return output;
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
    final reserved = {
      for (final send in request.pendingSends)
        if (send.source == zcash.ZcashSendSource.ironwood &&
            !send.isExpiredAt(request.targetHeight - 1))
          ...send.nullifiers,
    };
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
    final fees = request.fees;
    // WalletDb excludes notes worth at most the marginal fee from the
    // displayed balance. A second input is still free under ZIP 317.
    final economic = candidates.takeWhile((n) => n.value > fees.marginal);
    final free = economic.fold(0, (total, note) => total + note.value);
    final worthSpending = min(candidates.length, max(2, economic.length));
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
    final sendAll =
        request.sendAll && request.payments.single.amountZatoshis == free;
    if (sendAll) {
      if (candidates.length > worthSpending) {
        candidates.removeRange(worthSpending, candidates.length);
      }
      final held = candidates.fold(0, (total, note) => total + note.value);
      final fee = paymentFee(fees, [
        outputs.single.actualOutputPool,
      ], change: false)(candidates.length);
      if (held <= fee) {
        throw zcash.IronwoodSelectionException(
          zcash.IronwoodSelectionRefusal.insufficientFunds,
          'the notes that are free to spend do not cover the fee of '
          'spending them',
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
          fees: request.fees,
        ),
      ];
    } else {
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
        final fee = paymentFee(fees, pools, change: outputs.length != 1);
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
      final payment = outputs.fold(
        0,
        (total, output) => total + output.amountZatoshis,
      );
      // The largest notes hold the most for their number, and each note
      // spent can only raise the fee. A payment that no run of them covers
      // with the fee of spending that many is one no choice of notes covers.
      final fee = paymentFee(fees, [
        for (final output in outputs) output.actualOutputPool,
      ], change: false);
      var held = 0;
      var shortfall = payment + fee(1);
      for (final (index, note) in candidates.indexed) {
        held += note.value;
        shortfall = min(shortfall, payment + fee(index + 1) - held);
        if (shortfall <= 0) break;
      }
      if (shortfall > 0) {
        if (held >= payment) throw ZcashFeeShortException(shortfall);
        throw zcash.IronwoodSelectionException(
          zcash.IronwoodSelectionRefusal.insufficientFunds,
          'the notes that are free to spend do not cover the payment and '
          'its fee',
        );
      }
    }

    return _propose(
      request,
      notes: candidates,
      payments: outputs,
      sendAll: sendAll,
    );
  }

  Future<ZcashWalletProposal> _propose(
    ZcashSendPreparationRequest request, {
    List<zcash.ZcashScannedNote> notes = const [],
    List<zcash.ZcashTransparentOutput> coins = const [],
    List<zcash.ProposalOutput> payments = const [],
    bool sendAll = false,
  }) async {
    final candidates = {for (final n in notes) n.nullifier!: n.value};
    final chosen = {
      for (final c in coins) '${c.txid}:${c.outputIndex}': c.valueZatoshis,
    };
    final outputs = [
      for (final payment in payments)
        zcash.ZcashWalletPayment(
          address: payment.encodedAddress,
          pool: payment.actualOutputPool,
          amountZatoshis: payment.amountZatoshis,
          memoHex: switch (payment.memo) {
            null => null,
            final memo => hex.encode(memo),
          },
        ),
    ];
    final params =
        payments.any(
          (p) => p.actualOutputPool == zcash.ProposalOutputPool.sapling,
        )
        ? await request.resolveSaplingProvingParameters()
        : null;
    final tip = request.targetHeight - 1;
    request.cancellation?.check();
    request.onProving?.call();
    final work = request.database({
      'op': 'delivery',
      'action': 'prepare',
      'tip': tip,
      'expiry': request.expiryHeight,
      'source': 'ironwood',
      'send_all': sendAll,
      'payments': [
        for (final p in outputs)
          {
            'address': p.address,
            'pool': p.pool.name,
            'amount': p.amountZatoshis,
            'memo': ?p.memoHex,
          },
      ],
      'nullifiers': candidates.keys.toList(),
      'outpoints': chosen.keys.toList(),
      'seed': request.seedHex,
      'spend_params': ?params?.spendParamsPath,
      'output_params': ?params?.outputParamsPath,
    });
    final Map<String, Object?> reply;
    try {
      reply = await (request.cancellation?.stopWaitingFor(work) ?? work);
    } on ZcashPreparationCancelledException {
      // A slow signer may finish after a later preparation. Only discard
      // its own authorization, never the later one.
      work
          .then(
            (row) => request.database({
              'op': 'delivery',
              'action': 'discard',
              'txid': row['txid'],
              'token': row['token'],
            }),
          )
          .ignore();
      rethrow;
    }
    try {
      final nfs = (reply['nullifiers'] as List).cast<String>();
      final outpoints = (reply['outpoints'] as List).cast<String>();
      final amount = reply['amount']! as int;
      final fee = reply['fee']! as int;
      final change = reply['change']! as int;
      if (reply['expiry'] != request.expiryHeight ||
          nfs.toSet().length != nfs.length ||
          !candidates.keys.toSet().containsAll(nfs) ||
          (sendAll && nfs.length != candidates.length) ||
          outpoints.length != chosen.length ||
          !outpoints.toSet().containsAll(chosen.keys) ||
          sendAll && change != 0 ||
          amount <= 0 ||
          fee < 0 ||
          change < 0 ||
          amount != outputs.fold<int>(0, (sum, p) => sum + p.amountZatoshis)) {
        throw StateError('Zcash proposal differs from the reviewed request');
      }
      final proposal = ZcashWalletProposal(
        token: reply['token']! as String,
        txid: reply['txid']! as String,
        inputZatoshis:
            nfs.fold<int>(0, (sum, nf) => sum + candidates[nf]!) +
            chosen.values.fold<int>(0, (sum, v) => sum + v),
        amountZatoshis: amount,
        feeZatoshis: fee,
        changeZatoshis: change,
        expiryHeight: request.expiryHeight,
        outputs: List.unmodifiable(outputs),
        nullifiers: Set.unmodifiable(nfs),
        outpoints: Set.unmodifiable(outpoints),
        sessionGeneration: request.sessionGeneration,
      );
      if (reply['input'] != proposal.inputZatoshis) {
        throw StateError('Zcash proposal input amount changed');
      }
      return proposal;
    } catch (_) {
      await request.database({
        'op': 'delivery',
        'action': 'discard',
        'txid': reply['txid'],
        'token': reply['token'],
      });
      rethrow;
    }
  }
}
