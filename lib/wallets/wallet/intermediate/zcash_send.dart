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
    this.moveFrom,
    this.moveOnlyOutpoints,
    this.unifiedAddress,
    this.unavailableOutpoints = const {},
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

  /// When set, the request has no [payments]: it moves what the wallet
  /// holds in this pool, less the fee, to its internal Ironwood address, as
  /// ZIP 318 asks of a migration. The move's records name [unifiedAddress]
  /// as its recipient.
  final ZcashMovablePool? moveFrom;

  /// When set, a move of transparent funds moves these coins and no other,
  /// each a `txid:index`: the ones the user chose in coin control. A coin
  /// of them that cannot be moved refuses the move.
  final Set<String>? moveOnlyOutpoints;

  /// The wallet's Unified Address, which a move needs: its records name it
  /// as the recipient of the move, which pays the wallet's internal address
  /// that no view shows.
  final String? unifiedAddress;

  /// Transparent coins, as `txid:index`, that a move which may still be
  /// mined already spends.
  final Set<String> unavailableOutpoints;
}

class ZcashMoveException implements Exception {
  const ZcashMoveException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// A migration that was signed although its start failed, or may have been:
/// the next sync goes on with it.
class ZcashMigrationStartedException extends ZcashMoveException {
  const ZcashMigrationStartedException()
    : super(
        'The wallet was interrupted while the migration was started. If it '
        'started, it goes on with the next sync, and is shown here. Stop it '
        'here if you do not want it.',
      );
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

/// A send that the wallet's Ironwood funds do not cover and its funds in
/// other pools would: a send spends Ironwood funds only, and those funds
/// have to be moved to Ironwood first.
class ZcashFundsOutsideIronwoodException implements Exception {
  const ZcashFundsOutsideIronwoodException(
    this.outsideZatoshis, {
    this.feeShort,
  });

  final ZcashFeeShortException? feeShort;

  /// What the wallet can move to Ironwood from its other pools.
  final int outsideZatoshis;

  /// What the user is told, with [amount], which is [outsideZatoshis] as
  /// the views format an amount of the wallet's coin.
  String describe(String amount) =>
      'This wallet holds $amount in other pools, which a send cannot '
      'spend. Move those funds to Ironwood first, from Migrate in the '
      "wallet's menu.";

  /// Names no amount: the send views write the error they catch to the log.
  @override
  String toString() => describe('funds');
}

/// A send that the notes the wallet can spend now do not cover.
class ZcashNotesShortException extends zcash.IronwoodSelectionException {
  ZcashNotesShortException(String message, this.coveredWith, {this.feeShort})
    : super(zcash.IronwoodSelectionRefusal.insufficientFunds, message);

  final ZcashFeeShortException? feeShort;

  /// Whether they would cover it together with notes of the given values.
  final bool Function(List<int> more) coveredWith;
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
  if (error is ZcashFundsOutsideIronwoodException) {
    final move = error.describe(amount(error.outsideZatoshis));
    final fee = error.feeShort;
    return fee == null
        ? move
        : '$move ${fee.describe(amount(fee.shortfallZatoshis))}';
  }
  if (error is zcash.IronwoodSelectionException &&
      error.refusal == zcash.IronwoodSelectionRefusal.insufficientFunds) {
    final fee = error is ZcashNotesShortException ? error.feeShort : null;
    final short = fee == null
        ? 'The funds this wallet can spend now do not cover the amount and its '
              'fee.'
        : fee.describe(amount(fee.shortfallZatoshis));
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

  /// The balance worth offering, and the notes that reach Ironwood after
  /// fees, moving the largest inputs first. Only the last batch can be
  /// shorter.
  static ({int available, List<int> moved}) moveAmounts(
    ZcashMovablePool pool,
    List<int> values, {
    required zcash.NativeZcashFees fees,
    int maxInputs = 50,
  }) {
    final quotes = <int, int>{};
    final moved = <int>[];
    for (var start = 0; start < values.length; start += maxInputs) {
      final count = min(maxInputs, values.length - start);
      final fee = quotes.putIfAbsent(
        count,
        () => zcash.NativeZcashFees(
          network: fees.network,
          targetHeight: fees.targetHeight,
          saplingInputs: pool == ZcashMovablePool.sapling ? count : 0,
          transparentInputs: pool == ZcashMovablePool.transparent ? count : 0,
          ironwoodOutputs: 1,
        ).fee,
      );
      final held = values
          .getRange(start, start + count)
          .reduce((a, b) => a + b);
      if (start == 0 && held <= fee) return (available: 0, moved: const []);
      if (held > fee) moved.add(held - fee);
    }
    return (available: values.fold(0, (sum, v) => sum + v), moved: moved);
  }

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
      throw const ZcashMoveException(
        'This transaction can no longer be mined. Prepare it again.',
      );
    }
    if (prepared.outpoints.isNotEmpty) {
      // A move of transparent coins has a record of the wallet's own, which
      // [submit] keeps.
      await submit(prepared.transactionHex);
      return;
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
    final asked = outputs.fold(
      0,
      (total, output) => total + output.amountZatoshis,
    );
    final pools = [for (final output in outputs) output.actualOutputPool];
    // The largest notes hold the most for their number, and each note
    // spent can only raise the fee. A payment that no run of them covers
    // with the fee of spending that many is one no choice of notes covers.
    int shortfallWith(List<int> more) {
      final values = [for (final note in candidates) note.value, ...more]
        ..sort((left, right) => right.compareTo(left));
      final fee = paymentFee(fees, pools, change: false);
      var held = 0;
      var shortfall = asked + fee(1);
      for (final (index, value) in values.take(maxSpendNotes).indexed) {
        held += value;
        shortfall = min(shortfall, asked + fee(index + 1) - held);
        if (shortfall <= 0) break;
      }
      return shortfall;
    }

    bool coveredWith(List<int> more) => shortfallWith(more) <= 0;

    if (candidates.isEmpty) {
      throw ZcashNotesShortException(
        'this wallet has no Ironwood notes that are free to spend',
        coveredWith,
      );
    }
    final sendAll =
        request.sendAll && request.payments.single.amountZatoshis == free;
    if (sendAll) {
      if (candidates.length > worthSpending) {
        candidates.removeRange(worthSpending, candidates.length);
      }
      final held = candidates.fold(0, (total, note) => total + note.value);
      final fee = paymentFee(fees, pools, change: false)(candidates.length);
      if (held <= fee) {
        throw ZcashNotesShortException(
          'the notes that are free to spend do not cover the fee of '
          'spending them',
          coveredWith,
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
      final shortfall = shortfallWith(const []);
      if (shortfall > 0) {
        final held = candidates.fold(0, (total, note) => total + note.value);
        throw ZcashNotesShortException(
          'the notes that are free to spend do not cover the payment and '
          'its fee',
          coveredWith,
          feeShort: held >= asked ? ZcashFeeShortException(shortfall) : null,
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

  /// The Sapling notes of [state] that are worth moving, not spent, and not
  /// held by a transaction of [pendingSends] that may still be mined at
  /// [chainHeight], largest first.
  ///
  /// A move spends from the tree [anchorDepth] blocks below the tip, as a
  /// send does, so a note above that is left out.
  static List<zcash.ZcashScannedNote> movableSaplingNotes(
    zcash.ZcashWalletSyncState state,
    List<zcash.ZcashWalletSend> pendingSends,
    int chainHeight, {
    int anchorDepth = zcashAnchorDepth,
  }) {
    final spent = {for (final spend in state.sapling.spends) spend.nullifier};
    final reserved = {
      for (final send in pendingSends)
        if (send.source == zcash.ZcashSendSource.sapling &&
            !send.isExpiredAt(chainHeight))
          ...send.nullifiers,
    };
    final marginal = zcash.NativeZcashFees(
      network: state.network.name,
      targetHeight: chainHeight + 1,
    ).marginal;
    return [
      for (final note in state.sapling.notes)
        if (note.nullifier != null &&
            note.commitmentPosition != null &&
            note.value > marginal &&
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
    final marginal = zcash.NativeZcashFees(
      network: state.network.name,
      targetHeight: chainHeight + 1,
    ).marginal;
    return [
      for (final coin in coins.spendable)
        if (!unavailable.contains(coin.outpoint) &&
            outputs[coin.outpoint]!.valueZatoshis > marginal)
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
    final chainHeight = request.targetHeight - 1;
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
    final fee = zcash.NativeZcashFees(
      network: request.network.ffiLabel,
      targetHeight: request.targetHeight,
      regtestNu63ActivationHeight: request.regtestNu63ActivationHeight,
      saplingInputs: notes.length,
      ironwoodOutputs: 1,
    ).fee;
    final total = notes.fold(0, (sum, note) => sum + note.value);
    if (total <= fee) {
      throw ZcashMoveException(
        'The Sapling funds of this wallet do not cover the $fee zatoshi fee '
        'of moving them.',
      );
    }
    return _propose(request, notes: notes);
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
    final total = outputs.fold(0, (sum, coin) => sum + coin.valueZatoshis);
    final fee = zcash.NativeZcashFees(
      network: request.network.ffiLabel,
      targetHeight: request.targetHeight,
      regtestNu63ActivationHeight: request.regtestNu63ActivationHeight,
      transparentInputs: outputs.length,
      ironwoodOutputs: 1,
    ).fee;
    if (total <= fee) {
      throw ZcashMoveException(
        chosen != null
            ? 'The chosen coins do not cover the fee of moving them. '
                  'Choose more of them.'
            : 'The transparent funds of this wallet do not cover the fee '
                  'of moving them.',
      );
    }
    return _propose(request, coins: outputs);
  }

  Future<ZcashWalletProposal> _propose(
    ZcashSendPreparationRequest request, {
    List<zcash.ZcashScannedNote> notes = const [],
    List<zcash.ZcashTransparentOutput> coins = const [],
    List<zcash.ProposalOutput> payments = const [],
    bool sendAll = false,
  }) async {
    final move = request.moveFrom;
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
        move == ZcashMovablePool.sapling ||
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
      'source': move?.name ?? 'ironwood',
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
          ((move != null || sendAll) && nfs.length != candidates.length) ||
          outpoints.length != chosen.length ||
          !outpoints.toSet().containsAll(chosen.keys) ||
          (move != null || sendAll) && change != 0 ||
          amount <= 0 ||
          fee < 0 ||
          change < 0 ||
          (move == null &&
              amount !=
                  outputs.fold<int>(0, (sum, p) => sum + p.amountZatoshis))) {
        throw StateError('Zcash proposal differs from the reviewed request');
      }
      if (move != null) {
        outputs.add(
          zcash.ZcashWalletPayment(
            address: request.unifiedAddress,
            pool: zcash.ProposalOutputPool.ironwood,
            amountZatoshis: amount,
          ),
        );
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

/// A migration transaction the wallet cannot build yet, and builds at a
/// later sync: a note it spends needs more confirmations, or no anchor
/// boundary of ZIP 318 holds it yet.
class ZcashMigrationNotYetException implements Exception {
  const ZcashMigrationNotYetException(this.message);

  final String message;

  @override
  String toString() => message;
}
