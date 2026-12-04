import 'dart:math';
import 'dart:typed_data';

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
    this.regtestNu63ActivationHeight,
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

  final int? regtestNu63ActivationHeight;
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
    if (candidates.length > maxSpendNotes) {
      candidates.removeRange(maxSpendNotes, candidates.length);
    }
    if (candidates.isEmpty) {
      throw zcash.IronwoodSelectionException(
        zcash.IronwoodSelectionRefusal.insufficientFunds,
        'this wallet has no Ironwood notes that are free to spend',
      );
    }
    return _propose(request, notes: candidates, payments: outputs);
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
    final reply = await work;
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
