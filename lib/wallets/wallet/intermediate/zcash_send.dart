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

/// A pool whose funds [ZcashSendPreparationRequest.moveFrom] moves to
/// Ironwood, the one pool the wallet pays from.
enum ZcashMovablePool { sapling, transparent }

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
    this.moveFrom,
    this.moveOnlyOutpoints,
    this.saplingChangeAddress,
    this.unifiedAddress,
    this.unavailableOutpoints = const {},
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
  /// read, after each piece of them, when the wallet kept none for them: it
  /// keeps witnesses for its Ironwood notes only. What it throws stops the
  /// preparation there.
  final void Function(int scannedBlocks, int totalBlocks)? onWitnessProgress;

  /// Told when the transaction is built and proved, which takes about a
  /// second for each note it spends and reports nothing as it goes.
  final void Function()? onProving;

  /// Once cancelled, the preparation stops waiting for its proof, which
  /// goes on off the UI isolate and is thrown away: nothing of it is kept.
  final ZcashPreparationCancellation? cancellation;

  /// When set, the request has no [payments]: it moves what the wallet
  /// holds in this pool, less the fee, to its internal Ironwood address, as
  /// ZIP 318 asks of a migration. The move's records name [unifiedAddress]
  /// as its recipient.
  final ZcashMovablePool? moveFrom;

  /// When set, a move of transparent funds moves these coins and no other,
  /// each a `txid:index`: the ones the user chose in coin control. A coin
  /// of them that cannot be moved refuses the move.
  final Set<String>? moveOnlyOutpoints;

  /// Where a move from Sapling returns what it does not move.
  final String? saplingChangeAddress;

  /// The wallet's Unified Address, which a move needs: its records name it
  /// as the recipient of the move, which pays the wallet's internal address
  /// that no view shows.
  final String? unifiedAddress;

  /// Transparent coins, as `txid:index`, that a move which may still be
  /// mined already spends.
  final Set<String> unavailableOutpoints;
}

/// Builds the transaction that moves [coins] to the wallet's internal Ironwood
/// address. [ironwoodFrontier] is the Ironwood tree at the block before the
/// target height, null while that tree has no notes.
typedef ZcashTransparentMoveBuilder =
    FutureOr<ZcashBuiltTransparentMove> Function({
      required ZcashSendPreparationRequest request,
      required zcash.TransparentCoinSet coins,
      required String? ironwoodFrontier,
    });

/// A move of transparent coins as a [ZcashTransparentMoveBuilder] built
/// it, with the height its transaction expires at. The backend's result
/// leaves that out, and the builder sets it to its own default, which
/// depends on the network upgrade: it is read from the transaction.
typedef ZcashBuiltTransparentMove = ({
  zcash.ShieldingPreparedSend prepared,
  int expiryHeight,
});

/// A move cannot be made as asked. [message] is shown to the user.
class ZcashMoveException implements Exception {
  const ZcashMoveException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// A chosen coin that a move cannot take now, with why. [valueZatoshis] is
/// null for a coin the wallet does not hold.
typedef ZcashUnmovableCoin = ({
  String outpoint,
  int? valueZatoshis,
  String reason,
});

/// Coins the user chose that a move cannot take now. A move of chosen coins
/// moves all of them or none, so that it never moves less than was shown.
class ZcashUnmovableCoinsException extends ZcashMoveException {
  ZcashUnmovableCoinsException(this.coins)
    : super(_describe(coins, (zatoshis) => '$zatoshis zatoshis'));

  final List<ZcashUnmovableCoin> coins;

  /// What the user is told, each coin named by its amount as [amount]
  /// words it, as coin control shows it.
  String describe(String Function(int zatoshis) amount) =>
      _describe(coins, amount);

  static String _describe(
    List<ZcashUnmovableCoin> coins,
    String Function(int zatoshis) amount,
  ) => [
    coins.length == 1
        ? 'A chosen coin cannot be moved now:'
        : 'These chosen coins cannot be moved now:',
    for (final coin in coins)
      switch (coin.valueZatoshis) {
        null => 'The coin ${coin.outpoint}: ${coin.reason}.',
        final value => 'The coin of ${amount(value)}: ${coin.reason}.',
      },
  ].join('\n');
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

/// A send that the wallet's Ironwood funds do not cover and its funds in
/// other pools would: a send spends Ironwood funds only, and those funds
/// have to be moved to Ironwood first.
class ZcashFundsOutsideIronwoodException implements Exception {
  const ZcashFundsOutsideIronwoodException(this.outsideZatoshis);

  /// What the wallet can move to Ironwood from its other pools.
  final int outsideZatoshis;

  /// What the user is told, with [amount], which is [outsideZatoshis] as
  /// the views format an amount of the wallet's coin.
  String describe(String amount) =>
      'This wallet holds $amount in other pools, which a send cannot '
      'spend. Move those funds to Ironwood first, from Migrate in the '
      "wallet's menu.";

  @override
  String toString() => describe('$outsideZatoshis zatoshis');
}

/// A send that the funds the wallet can spend now do not cover, while none
/// of its funds wait for confirmations: the user is not told to wait.
class ZcashFundsShortException extends zcash.IronwoodSelectionException {
  ZcashFundsShortException(String message)
    : super(zcash.IronwoodSelectionRefusal.insufficientFunds, message);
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
  if (error is ZcashFundsOutsideIronwoodException) {
    return error.describe(amount(error.outsideZatoshis));
  }
  if (error is zcash.IronwoodSelectionException &&
      error.refusal == zcash.IronwoodSelectionRefusal.insufficientFunds) {
    const short =
        'The funds this wallet can spend now do not cover the amount and its '
        'fee.';
    if (error is ZcashFundsShortException) return short;
    return '$short Funds received lately, the change of a send among them, '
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
    this.witnessChunkBlocks = zcash.defaultSpendMaterialChunkBlocks,
    this.transparentMoveBuilder = buildNativeTransparentMove,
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

  /// What the moves of [movableZatoshis] of [values] bring to Ironwood once
  /// each has paid its fee: each moves the [maxInputs] largest that are
  /// left. A move that could not pay its fee brings nothing.
  static int movedZatoshis(
    ZcashMovablePool pool,
    List<int> values, {
    int maxInputs = 50,
  }) {
    if (movableZatoshis(pool, values, maxInputs: maxInputs) == 0) return 0;
    var moved = 0;
    for (var start = 0; start < values.length; start += maxInputs) {
      final move = values.skip(start).take(maxInputs).toList();
      final held = move.fold(0, (sum, value) => sum + value);
      final left = held - moveFeeZatoshis(pool, move.length);
      if (left > 0) moved += left;
    }
    return moved;
  }

  /// Whether moving the funds of every pool in [movable], the worth of each
  /// of their notes or coins, largest first, to Ironwood would let the
  /// wallet pay [askedZatoshis] with [spendableZatoshis] it can spend now:
  /// what the moves bring after their fees, with [alsoMovedZatoshis] that a
  /// migration of Orchard funds would bring, covers the rest of the payment
  /// and the smallest fee a send pays.
  static bool movesWouldCover({
    required Map<ZcashMovablePool, List<int>> movable,
    int alsoMovedZatoshis = 0,
    required int spendableZatoshis,
    required int askedZatoshis,
  }) {
    final moved = movable.entries.fold(
      alsoMovedZatoshis,
      (sum, entry) => sum + movedZatoshis(entry.key, entry.value),
    );
    return moved > 0 &&
        spendableZatoshis + moved >= askedZatoshis + smallestFeeZatoshis;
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
      default:
        throw StateError('Unknown Zcash prepared-send artifact');
    }
  }

  @override
  Future<ZcashPreparedWalletSend> prepare(
    ZcashSendPreparationRequest request,
  ) async {
    if (request.moveFrom != null && (request.unifiedAddress ?? '').isEmpty) {
      throw StateError("A move needs the wallet's Unified Address");
    }
    switch (request.moveFrom) {
      case ZcashMovablePool.sapling:
        return _prepareSaplingMove(request);
      case ZcashMovablePool.transparent:
        return _prepareTransparentMove(request);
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

  /// The coin [outpoint] of [state], which [movableTransparentCoins] leaves
  /// out at [chainHeight], with why.
  static ZcashUnmovableCoin unmovableCoin(
    zcash.ZcashWalletSyncState state,
    Set<String> unavailable,
    int chainHeight,
    String outpoint,
  ) {
    final output = state.transparent.unspentOutputs
        .where((output) => '${output.txid}:${output.outputIndex}' == outpoint)
        .firstOrNull;
    if (output == null) {
      return (
        outpoint: outpoint,
        valueZatoshis: null,
        reason: 'the wallet does not hold it unspent as of its last sync',
      );
    }
    final coin = zcash.TransparentCoinSet.fromUtxos(
      utxos: [output.utxo],
      chainHeight: chainHeight,
      coinbaseOutpoints: {if (output.isCoinbase) outpoint},
    ).tracked.single;
    return (
      outpoint: outpoint,
      valueZatoshis: output.valueZatoshis,
      reason: unavailable.contains(outpoint)
          ? 'it is frozen, or part of a move that may still be mined'
          : coin.status == zcash.TransparentCoinStatus.immature
          ? 'it is a mining reward, which can be moved from block '
                '${coin.spendableAtHeight}'
          : 'it holds no more than the fee of its own move',
    );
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
      request,
      _SaplingMoveBuild(
        network: request.network,
        scan: scan,
        anchorHex: material.anchor,
        ironwoodAnchorHex: ironwoodAnchor,
        ironwoodAddress: request.unifiedAddress!,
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
  /// them, to its Ironwood receiver, or the coins of
  /// [ZcashSendPreparationRequest.moveOnlyOutpoints] when it names some.
  Future<ZcashPreparedWalletSend> _prepareTransparentMove(
    ZcashSendPreparationRequest request,
  ) async {
    final chainHeight = request.targetHeight - 1;
    final outputs = movableTransparentCoins(
      request.state,
      request.unavailableOutpoints,
      chainHeight,
    );
    final chosen = request.moveOnlyOutpoints;
    if (chosen != null) {
      // The user chose these coins: the move is of all of them or it is
      // not made, so that it never moves less than they were shown.
      outputs.retainWhere(
        (output) => chosen.contains('${output.txid}:${output.outputIndex}'),
      );
      if (chosen.length > maxSpendNotes) {
        throw ZcashMoveException(
          'One transaction moves at most $maxSpendNotes coins. Choose '
          'fewer of them.',
        );
      }
      final moved = {
        for (final output in outputs) '${output.txid}:${output.outputIndex}',
      };
      final refused = [
        for (final outpoint in chosen)
          if (!moved.contains(outpoint))
            unmovableCoin(
              request.state,
              request.unavailableOutpoints,
              chainHeight,
              outpoint,
            ),
      ];
      if (refused.isNotEmpty) throw ZcashUnmovableCoinsException(refused);
    }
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
    final ZcashBuiltTransparentMove built;
    try {
      built = await proving(
        request,
        () async => transparentMoveBuilder(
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
        ),
      );
    } on zcash.TransparentSelectionException catch (e) {
      if (e.refusal == zcash.TransparentSelectionRefusal.insufficientFunds) {
        throw ZcashMoveException(
          chosen != null
              ? 'The chosen coins do not cover the fee of moving them. '
                    'Choose more of them.'
              : 'The transparent funds of this wallet do not cover the fee '
                    'of moving them.',
        );
      }
      rethrow;
    }
    return ZcashPreparedTransparentMove(
      prepared: built.prepared,
      expiryHeight: built.expiryHeight,
      sessionGeneration: request.sessionGeneration,
      encodedRecipient: request.unifiedAddress!,
    );
  }

  /// The native [ZcashTransparentMoveBuilder]: signs with the keys of the
  /// receivers the coins were found on, derived from the request's seed, and
  /// proves the Ironwood output off the UI isolate.
  static Future<ZcashBuiltTransparentMove> buildNativeTransparentMove({
    required ZcashSendPreparationRequest request,
    required zcash.TransparentCoinSet coins,
    required String? ironwoodFrontier,
  }) => Isolate.run(
    _TransparentMoveBuild(
      network: request.network,
      receivers: request.state.transparent.receivers.toList(),
      coins: coins,
      ironwoodFrontier: ironwoodFrontier,
      targetHeight: request.targetHeight,
      seedHex: request.seedHex,
      regtestNu63ActivationHeight: request.regtestNu63ActivationHeight,
    ).built,
  );
}

/// What the backend signs and proves a move of transparent coins from:
/// values only, as [_IronwoodBuild].
final class _TransparentMoveBuild {
  const _TransparentMoveBuild({
    required this.network,
    required this.receivers,
    required this.coins,
    required this.ironwoodFrontier,
    required this.targetHeight,
    required this.seedHex,
    required this.regtestNu63ActivationHeight,
  });

  final zcash.ZcashNetwork network;
  final List<zcash.ZcashTransparentReceiver> receivers;
  final zcash.TransparentCoinSet coins;
  final String? ironwoodFrontier;
  final int targetHeight;
  final String seedHex;
  final int? regtestNu63ActivationHeight;

  ZcashBuiltTransparentMove built() {
    final prepared = _prepared();
    return (
      prepared: prepared,
      expiryHeight: zcash
          .decodeNativeTransaction(
            txHex: prepared.transactionHex,
            network: network,
          )
          .expiryHeight,
    );
  }

  zcash.ShieldingPreparedSend _prepared() {
    final receivers = {
      for (final receiver in this.receivers) receiver.address: receiver,
    };
    final keys = <String, zcash.ZcashTransparentSpendingKey>{};
    try {
      return zcash.prepareNativeShieldingSend(
        network: network,
        destination: zcash.ShieldingDestination.ironwood,
        coins: coins,
        toInternalAddress: true,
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

  /// The wallet's Unified Address, which the output is resolved and checked
  /// against. It pays the internal Ironwood address the seed derives.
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
    final saplingSpends = [
      for (final note in scan.notes)
        zcash.IronwoodBuildSpendNote.fromScannedNote(
          note,
          anchorHex: anchorHex,
        ),
    ];
    const ironwoodOutput = zcash.IronwoodBuildOutput.internal();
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
      toInternalAddress: true,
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

/// A migration transaction the wallet cannot build yet, and builds at a
/// later sync: a note it spends needs more confirmations, or no anchor
/// boundary of ZIP 318 holds it yet.
class ZcashMigrationNotYetException implements Exception {
  const ZcashMigrationNotYetException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// A transaction of a migration of Orchard funds, built and proved.
typedef ZcashBuiltMigrationStep = ({
  String txid,
  String transactionHex,
  int feeZatoshis,
  int expiryHeight,
});

/// What a transaction of a migration of Orchard funds is built from.
class ZcashMigrationBuildRequest {
  const ZcashMigrationBuildRequest({
    required this.network,
    required this.state,
    required this.syncClient,
    required this.scanExecutor,
    required this.seedHex,
    required this.chainHeight,
    required this.broadcastHeight,
    required this.expiryHeight,
    this.regtestNu63ActivationHeight,
    this.onWitnessProgress,
  });

  final zcash.ZcashNetwork network;
  final zcash.ZcashWalletSyncState state;
  final ZcashLightwalletdSyncClient syncClient;
  final ZcashScanExecutor scanExecutor;
  final String seedHex;

  /// The tip of the last sync. The transaction is built for the block after
  /// it.
  final int chainHeight;
  final int broadcastHeight;
  final int expiryHeight;
  final int? regtestNu63ActivationHeight;
  final void Function(int scannedBlocks, int totalBlocks)? onWitnessProgress;

  zcash.Zip318Parameters get parameters => zcash.Zip318Parameters.forNetwork(
    zcash.ZcashConsensusNetwork.fromJson(network.ffiLabel),
    regtestNu63ActivationHeight: regtestNu63ActivationHeight,
  );
}

/// Builds the transactions of a migration of Orchard funds to Ironwood.
abstract interface class ZcashOrchardMigrationBuilder {
  /// A note-preparation transaction: it spends [notes] and pays each of
  /// [outputs] to the wallet's internal Orchard address, in 16 Orchard
  /// actions. Throws a [ZcashMigrationNotYetException] while a note is too
  /// new to spend.
  Future<ZcashBuiltMigrationStep> buildPreparation(
    ZcashMigrationBuildRequest request, {
    required List<zcash.ZcashScannedNote> notes,
    required List<int> outputs,
  });

  /// A transfer: it spends [note], which holds [denominationZatoshis] and
  /// the transfer fee exactly, and pays the denomination to the wallet's
  /// internal Ironwood address. Throws a [ZcashMigrationNotYetException]
  /// while no anchor boundary holds the note.
  Future<ZcashBuiltMigrationStep> buildTransfer(
    ZcashMigrationBuildRequest request, {
    required zcash.ZcashScannedNote note,
    required int denominationZatoshis,
  });
}

final class ZcashNativeOrchardMigrationBuilder
    implements ZcashOrchardMigrationBuilder {
  const ZcashNativeOrchardMigrationBuilder({
    this.anchorDepth = zcashAnchorDepth,
    this.witnessChunkBlocks = zcash.defaultSpendMaterialChunkBlocks,
    this.random,
    @visibleForTesting this.preparationBuilder,
    @visibleForTesting this.transferBuilder,
  });

  /// Builds and proves a preparation in place of the backend, in tests.
  final zcash.Zip318PreparationBuildResult Function(
    ({
      int targetHeight,
      int expiryHeight,
      List<zcash.ZcashScannedNote> notes,
      String anchorHex,
      List<int> outputs,
    }),
  )?
  preparationBuilder;

  /// Builds and proves a transfer in place of the backend, in tests.
  final zcash.IronwoodBuildResult Function(zcash.Zip318TransferPlan plan)?
  transferBuilder;

  /// A preparation spends from the tree this many blocks below the tip,
  /// as a send does: ZIP 318 anchors it at the wallet's ordinary depth.
  final int anchorDepth;
  final int witnessChunkBlocks;

  /// What the anchor of a transfer is drawn with. A secure source when
  /// null.
  final Random? random;

  /// The witnesses of [notes] at [anchorHeight]. The wallet keeps witnesses
  /// for its Ironwood notes only: the backend scans the subtree of each note
  /// again, finds it again, unspent, and ties the roots it ends on to the
  /// node's trees at the anchor.
  Future<zcash.ZcashSpendMaterial> _material(
    ZcashMigrationBuildRequest request,
    List<zcash.ZcashScannedNote> notes,
    int anchorHeight,
  ) => zcash.acquireNativeSpendMaterial(
    wallet: request.state,
    request: zcash.ZcashSpendMaterialRequest.forPool(
      pool: 'orchard',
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

  @override
  Future<ZcashBuiltMigrationStep> buildPreparation(
    ZcashMigrationBuildRequest request, {
    required List<zcash.ZcashScannedNote> notes,
    required List<int> outputs,
  }) async {
    final anchorHeight = request.chainHeight - anchorDepth;
    if (notes.any((note) => note.height > anchorHeight)) {
      throw ZcashMigrationNotYetException(
        'a note of this preparation needs ${anchorDepth + 1} confirmations',
      );
    }
    final material = await _material(request, notes, anchorHeight);
    final wanted = {for (final note in notes) note.nullifier};
    final witnessed = [
      for (final note in material.notes)
        if (wanted.contains(note.nullifier)) note,
    ];
    if (witnessed.length != notes.length) {
      throw StateError('The notes of a preparation were not all witnessed');
    }
    final built = switch (preparationBuilder) {
      final build? => build((
        targetHeight: request.chainHeight + 1,
        expiryHeight: request.expiryHeight,
        notes: witnessed,
        anchorHex: material.anchor,
        outputs: outputs,
      )),
      null => await Isolate.run(
        _PreparationBuild(
          network: request.network.ffiLabel,
          targetHeight: request.chainHeight + 1,
          expiryHeight: request.expiryHeight,
          notes: witnessed,
          anchorHex: material.anchor,
          outputs: outputs,
          seedHex: request.seedHex,
          regtestNu63ActivationHeight: request.regtestNu63ActivationHeight,
        ).built,
      ),
    };
    if (built.feeZatoshis != zcash.zip318PreparationFeeZatoshis ||
        built.expiryHeight != request.expiryHeight ||
        built.orchardActions != zcash.zip318PreparationActions) {
      throw StateError('A preparation was not built to its schedule');
    }
    return (
      txid: built.txid,
      transactionHex: built.transactionHex,
      feeZatoshis: built.feeZatoshis,
      expiryHeight: built.expiryHeight,
    );
  }

  /// ZIP 318 anchors a transfer at a boundary every wallet shares, a
  /// multiple of 144 blocks that is one to four boundaries old, so that the
  /// anchor does not say when this wallet last synced. The note is
  /// witnessed at that height.
  @override
  Future<ZcashBuiltMigrationStep> buildTransfer(
    ZcashMigrationBuildRequest request, {
    required zcash.ZcashScannedNote note,
    required int denominationZatoshis,
  }) async {
    final parameters = request.parameters;
    final scheduled = zcash.Zip318ScheduledTransfer(
      denominationZatoshis: denominationZatoshis,
      feeZatoshis: zcash.zip318TransferFeeZatoshis,
      broadcastHeight: request.broadcastHeight,
      expiryHeight: request.expiryHeight,
    );
    final zcash.Zip318BoundaryAnchors anchors;
    try {
      anchors = await zcash.Zip318BoundaryAnchors.draw(
        fundingNoteHeight: note.height,
        observedTipHeight: request.chainHeight,
        broadcastHeight: request.broadcastHeight,
        fetch: request.syncClient.getTreeState,
        rng: random ?? Random.secure(),
        parameters: parameters,
      );
    } on zcash.ZcashModelException catch (e) {
      throw ZcashMigrationNotYetException(
        'no anchor boundary holds the note of this transfer yet: ${e.message}',
      );
    }
    final material = await _material(request, [note], anchors.boundaryHeight);
    final zcash.Zip318TransferPlan plan;
    try {
      plan = zcash.Zip318TransferPlan.forTransfer(
        transfer: scheduled,
        funding: zcash.Zip318FundingSelection.select(
          transfer: scheduled,
          notes: [
            for (final witnessed in material.notes)
              if (witnessed.nullifier == note.nullifier) witnessed,
          ],
          requireExact: true,
        ),
        anchorHeight: anchors.boundaryHeight,
        orchardAnchorHex: material.anchor,
        // A tree without notes has no root in the node's tree state.
        ironwoodAnchorHex:
            material.scan.ironwoodAnchor ?? zcash.orchardFamilyEmptyTreeRootHex,
        observedTipHeight: request.chainHeight,
        parameters: parameters,
      );
      plan.checkDueAt(request.chainHeight);
    } on zcash.Zip318PlanException catch (e) {
      throw StateError('A transfer could not be planned: ${e.message}');
    }
    final built = switch (transferBuilder) {
      final build? => build(plan),
      null => await Isolate.run(
        _TransferBuild(
          network: request.network.ffiLabel,
          plan: plan,
          seedHex: request.seedHex,
          regtestNu63ActivationHeight: request.regtestNu63ActivationHeight,
        ).built,
      ),
    };
    if (built.feeZatoshis != zcash.zip318TransferFeeZatoshis ||
        built.expiryHeight != request.expiryHeight) {
      throw StateError(
        'A transfer was not built to its schedule: fee ${built.feeZatoshis}, '
        'expiry ${built.expiryHeight}',
      );
    }
    return (
      txid: built.txid,
      transactionHex: built.transactionHex,
      feeZatoshis: built.feeZatoshis,
      expiryHeight: built.expiryHeight,
    );
  }
}

/// What the backend builds and proves a preparation from: values only, as
/// [_IronwoodBuild].
final class _PreparationBuild {
  const _PreparationBuild({
    required this.network,
    required this.targetHeight,
    required this.expiryHeight,
    required this.notes,
    required this.anchorHex,
    required this.outputs,
    required this.seedHex,
    required this.regtestNu63ActivationHeight,
  });

  final String network;
  final int targetHeight;
  final int expiryHeight;
  final List<zcash.ZcashScannedNote> notes;
  final String anchorHex;
  final List<int> outputs;
  final String seedHex;
  final int? regtestNu63ActivationHeight;

  zcash.Zip318PreparationBuildResult built() =>
      zcash.buildNativeZip318Preparation(
        network: network,
        targetHeight: targetHeight,
        expiryHeight: expiryHeight,
        notes: notes,
        anchorHex: anchorHex,
        outputZatoshis: outputs,
        seedHex: seedHex,
        regtestNu63ActivationHeight: regtestNu63ActivationHeight,
      );
}

/// What the backend builds and proves a transfer from Orchard from.
final class _TransferBuild {
  const _TransferBuild({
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
