import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:fixnum/fixnum.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as path;
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/balance.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/address.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/transaction.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/utxo.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/v2/transaction_v2.dart';
import 'package:stackwallet/models/node_model.dart';
import 'package:stackwallet/services/node_service.dart';
import 'package:stackwallet/utilities/amount/amount.dart';
import 'package:stackwallet/utilities/flutter_secure_storage_interface.dart';
import 'package:stackwallet/utilities/prefs.dart';
import 'package:stackwallet/utilities/stack_file_system.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/models/tx_data.dart';
import 'package:stackwallet/wallets/wallet/impl/zcash_wallet.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_account_session.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_memo.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_orchard_migration.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_pending_send_store.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_send.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_wallet_persistence.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_wallet_state.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_wallet_state_controller.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

import '../support/isar_test_utils.dart';
import 'support/xelis_test_fakes.dart';
import 'support/zcash_test_coins.dart';

/// Secrets that run [beforeMnemonicRead], and wait for it, before a read of
/// the mnemonic.
final class _MnemonicReadHook extends MemorySecrets {
  Future<void> Function()? beforeMnemonicRead;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #read &&
        (invocation.namedArguments[#key] as String).endsWith('_mnemonic')) {
      final before = beforeMnemonicRead;
      if (before != null) {
        return () async {
          await before();
          return await (super.noSuchMethod(invocation) as Future<String?>);
        }();
      }
    }
    return super.noSuchMethod(invocation);
  }
}

final class SendNodes extends Fake implements NodeService {
  @override
  NodeModel? getPrimaryNodeFor({required CryptoCurrency currency}) => NodeModel(
    host: 'https://send.example',
    port: 443,
    name: 'send',
    id: 'send',
    useSSL: true,
    enabled: true,
    coinName: currency.identifier,
    isFailover: false,
    isDown: false,
    torEnabled: false,
    clearnetEnabled: true,
    isPrimary: true,
  );
}

final class SendClient
    implements
        ZcashLightwalletdSyncClient,
        ZcashLightwalletdTransparentClient,
        ZcashLightwalletdSendClient {
  SendClient({this.chainName = 'main', this.treeState});

  final String chainName;
  final zcash.TreeState? treeState;
  final List<Uint8List> submitted = [];
  bool failTip = false;
  int tipHeightCalls = 0;
  Completer<void>? nextTipHeightEntered;
  Future<void>? nextTipHeightGate;
  Completer<void>? nextCloseEntered;
  Future<void>? nextCloseGate;

  @override
  Future<void> close() async {
    final entered = nextCloseEntered;
    final gate = nextCloseGate;
    nextCloseEntered = null;
    nextCloseGate = null;
    entered?.complete();
    if (gate != null) await gate;
  }

  @override
  Future<String?> getBlockHash(int height) async => null;

  @override
  Future<zcash.ZcashLightwalletdScanSource> getBlockRange(int start, int end) =>
      throw StateError('caught-up fixture must not request blocks');

  @override
  Future<zcash.LightdInfo> getInfo() async =>
      zcash.LightdInfo(chainName: chainName);

  @override
  Future<int> getTipHeight() async {
    tipHeightCalls++;
    if (failTip) throw StateError('fresh chain tip unavailable');
    final entered = nextTipHeightEntered;
    final gate = nextTipHeightGate;
    nextTipHeightEntered = null;
    nextTipHeightGate = null;
    entered?.complete();
    if (gate != null) await gate;
    return 42;
  }

  @override
  Future<ZcashTransparentActivityResult> getTransparentAddressActivity(
    List<String> addresses, {
    required int startHeight,
    required int chainHeight,
  }) async => ZcashTransparentActivityResult.empty;

  @override
  Future<zcash.ZcashTransparentRefresh> getTransparentRefresh(
    zcash.ZcashTransparentState state, {
    int maxRangeSize = 1000,
    int? maxUtxos,
    Set<String> knownSpentOutpoints = const {},
  }) async => zcash.ZcashTransparentRefresh(
    network: state.network,
    accountFingerprint: state.accountFingerprint,
    queriedAddresses: state.addresses,
    chainHeight: 42,
    chainTipHash: '44' * 32,
    canonicalBlockHashes: {42: '44' * 32},
    unspentOutputs: const [],
    observedSpends: const [],
  );

  @override
  Future<zcash.TreeState> getTreeState(int height) async =>
      treeState ??
      zcash.TreeState(
        hash: List.filled(32, '00').join(),
        height: height,
        time: 1,
      );

  @override
  Future<ZcashSubmissionAcknowledgement> submitTransaction(
    Uint8List transaction,
  ) async {
    submitted.add(Uint8List.fromList(transaction));
    return const ZcashSubmissionAcknowledgement(errorCode: 0, errorMessage: '');
  }
}

final class FixturePreparedSend extends ZcashPreparedWalletSend {
  FixturePreparedSend({
    required super.sessionGeneration,
    required String requestedAddress,
    zcash.ProposalOutputPool preparedOutputPool =
        zcash.ProposalOutputPool.ironwood,
  }) : super(
         encodedRecipient: requestedAddress,
         actualOutputPool: preparedOutputPool,
         memo: Uint8List.fromList([0x68, 0x69]),
       );

  @override
  int get amountZatoshis => 40000;
  @override
  int get changeZatoshis => 50000;
  @override
  int get expiryHeight => 83;
  @override
  int get feeZatoshis => 10000;
  @override
  int get inputZatoshis => 100000;
  @override
  String get transactionHex => '00ff10';
  @override
  String get txid => List.filled(32, '11').join();
}

final class FixturePreparedBatch extends ZcashPreparedWalletSend {
  FixturePreparedBatch({
    required super.sessionGeneration,
    required String requestedAddress,
    required List<ZcashSendPayment> payments,
  }) : _outputs = [
         for (final payment in payments)
           (
             encodedRecipient: payment.recipient,
             amountZatoshis: payment.amountZatoshis,
             memo: payment.memo,
           ),
       ],
       super(
         encodedRecipient: requestedAddress,
         actualOutputPool: zcash.ProposalOutputPool.ironwood,
         memo: payments.first.memo,
       );

  final List<ZcashPreparedPaymentOutput> _outputs;

  @override
  List<ZcashPreparedPaymentOutput> get paymentOutputs => _outputs;
  @override
  int get amountZatoshis =>
      _outputs.fold(0, (sum, output) => sum + output.amountZatoshis);
  @override
  int get changeZatoshis => 10000;
  @override
  int get expiryHeight => 83;
  @override
  int get feeZatoshis => 10000;
  @override
  int get inputZatoshis => 100000;
  @override
  String get transactionHex => '00ff20';
  @override
  String get txid => List.filled(32, '22').join();
}

final class RecordingSendService implements ZcashWalletSendService {
  RecordingSendService({
    this.preparedOutputPool = zcash.ProposalOutputPool.ironwood,
  });

  final zcash.ProposalOutputPool preparedOutputPool;
  ZcashSendPreparationRequest? request;
  ZcashPreparedWalletSend? broadcastPrepared;

  /// Run as the preparation starts, as the reading of witnesses would.
  Future<void> Function(ZcashSendPreparationRequest request)? whilePreparing;

  @override
  Future<ZcashPreparedWalletSend> prepare(
    ZcashSendPreparationRequest request,
  ) async {
    this.request = request;
    await whilePreparing?.call(request);
    if (request.payments.length > 1) {
      return FixturePreparedBatch(
        sessionGeneration: request.sessionGeneration,
        requestedAddress: request.payments.first.recipient,
        payments: request.payments,
      );
    }
    return FixturePreparedSend(
      sessionGeneration: request.sessionGeneration,
      requestedAddress: request.payments.single.recipient,
      preparedOutputPool: preparedOutputPool,
    );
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
    broadcastPrepared = prepared;
    await persist();
    await submit(prepared.transactionHex);
  }
}

/// A [RecordingSendService] that reports a refusal of the node as the
/// backend does for a payment to one recipient, with what the node answered
/// as its cause.
final class _WrappingSendService extends RecordingSendService {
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
    try {
      await super.broadcast(
        prepared: prepared,
        pendingSends: pendingSends,
        chainHeight: chainHeight,
        persist: persist,
        submit: submit,
      );
    } on ZcashBroadcastRejectedException catch (refusal) {
      throw zcash.IronwoodBroadcastException(
        zcash.IronwoodBroadcastRefusal.rejected,
        'the node rejected this payment',
        cause: refusal,
      );
    }
  }
}

final class ParameterResolvingSendService implements ZcashWalletSendService {
  @override
  Future<ZcashPreparedWalletSend> prepare(
    ZcashSendPreparationRequest request,
  ) async {
    await request.resolveSaplingProvingParameters();
    return FixturePreparedSend(
      sessionGeneration: request.sessionGeneration,
      requestedAddress: request.payments.single.recipient,
    );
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
  }) => throw StateError('parameter fixture must not reach broadcast');
}

final class UnusedScanExecutor implements ZcashScanExecutor {
  @override
  Future<zcash.ZcashScanResult> scan(zcash.ScanInputEnvelope envelope) =>
      throw StateError('routing refusal must happen before scanning');
}

final class AnchorScanExecutor implements ZcashScanExecutor {
  @override
  Future<zcash.ZcashScanResult> scan(zcash.ScanInputEnvelope envelope) async =>
      zcash.ZcashScanResult(
        scannedBlocks: 0,
        discoveredNotes: 0,
        totalValue: 0,
        notes: const [],
        saplingAnchor: 'aa' * 32,
        ironwoodAnchor: 'bb' * 32,
      );
}

final class RecordingSpendMaterialProvider
    implements ZcashIronwoodSpendMaterialProvider {
  int calls = 0;

  @override
  Future<zcash.ZcashSpendMaterial> acquire({
    required ZcashSendPreparationRequest request,
    required List<zcash.ZcashScannedNote> candidates,
    required int anchorHeight,
  }) async {
    calls++;
    throw StateError('required Sapling must not inspect Ironwood material');
  }
}

final class FixtureSpendMaterialProvider
    implements ZcashIronwoodSpendMaterialProvider {
  /// The anchor heights it was asked for.
  final List<int> anchors = [];

  @override
  Future<zcash.ZcashSpendMaterial> acquire({
    required ZcashSendPreparationRequest request,
    required List<zcash.ZcashScannedNote> candidates,
    required int anchorHeight,
  }) async {
    anchors.add(anchorHeight);
    return _material(request, candidates, anchorHeight);
  }

  static zcash.ZcashSpendMaterial _material(
    ZcashSendPreparationRequest request,
    List<zcash.ZcashScannedNote> candidates,
    int anchorHeight,
  ) => zcash.ZcashSpendMaterial.verified(
    accountFingerprint: request.state.accountFingerprint,
    pool: 'ironwood',
    anchorHeight: anchorHeight,
    anchorBlockHash: '44' * 32,
    scan: zcash.ZcashScanResult(
      scannedBlocks: 1,
      discoveredNotes: candidates.length,
      totalValue: candidates.fold(0, (sum, note) => sum + note.value),
      // With a witness each, as an acquisition returns them. The wallet's
      // own notes have one only where its sync has kept it.
      notes: [
        for (final note in candidates)
          zcash.ZcashScannedNote(
            height: note.height,
            tx: note.tx,
            output: note.output,
            value: note.value,
            pool: note.pool,
            nullifier: note.nullifier,
            commitmentPosition: note.commitmentPosition,
            isChange: note.isChange,
            witness: note.witness ?? 'aa',
            recipient: note.recipient,
            rseed: note.rseed,
            rcm: note.rcm,
            rho: note.rho,
            noteVersion: note.noteVersion,
            blockHash: note.blockHash,
          ),
      ],
      scannedHeightRange: zcash.CompactBlockScanRange(
        start: candidates
            .map((note) => note.height)
            .reduce((left, right) => left < right ? left : right),
        end: anchorHeight,
      ),
      ironwoodAnchor: 'cc' * 32,
    ),
  );
}

/// Prepares, while [holdNotes] is set, a send from the notes of
/// [_ironwoodFundedState] in place of the wallet's own, as the wallet's
/// service does: it holds its notes in the pending sends of the request.
final class _NotesHoldingSendService extends RecordingSendService {
  bool holdNotes = true;

  /// The send it prepared last while [holdNotes] was set.
  ZcashPreparedWalletSend? held;

  @override
  Future<ZcashPreparedWalletSend> prepare(
    ZcashSendPreparationRequest request,
  ) async {
    if (!holdNotes) return super.prepare(request);
    this.request = request;
    await whilePreparing?.call(request);
    final seed = zcash.nativeMnemonicToSeed(
      'abandon abandon abandon abandon abandon abandon abandon abandon '
      'abandon abandon abandon about',
    );
    final address = await zcash.deriveAddress(
      seedHex: seed.seedHex,
      network: zcash.ZcashNetwork.regtest,
    );
    return held =
        await ZcashProductionWalletSendService(
          spendMaterialProvider: FixtureSpendMaterialProvider(),
          ironwoodPaymentBackend: FixtureIronwoodPaymentBackend(),
        ).prepare(
          ZcashSendPreparationRequest(
            network: zcash.ZcashNetwork.regtest,
            sessionGeneration: request.sessionGeneration,
            state: _ironwoodFundedState(),
            pendingSends: request.pendingSends,
            syncClient: SendClient(chainName: 'test'),
            scanExecutor: UnusedScanExecutor(),
            seedHex: seed.seedHex,
            payments: [
              ZcashSendPayment(recipient: address.ua, amountZatoshis: 20000),
            ],
            targetHeight: 43,
            expiryHeight: 83,
            resolveSaplingProvingParameters: () =>
                throw StateError('Ironwood outputs need no Sapling parameters'),
            regtestNu63ActivationHeight: 40,
          ),
        );
  }
}

final class FixtureIronwoodPaymentBackend
    implements zcash.IronwoodPaymentBackend {
  FixtureIronwoodPaymentBackend({this.zip317 = false});

  /// Charges what the native builder does, and not a fixed 10000: 5000
  /// zatoshis for each Ironwood action, with a minimum of two, for a
  /// transparent output, and for each of the two padded Sapling outputs.
  final bool zip317;
  final List<zcash.IronwoodPaymentNativeRequest> builds = [];

  int _fee(zcash.IronwoodPaymentNativeRequest request) {
    if (!zip317) return 10000;
    final spends = request.ironwoodSpends.length;
    final outputs = request.outputs.fold<int>(
      0,
      (sum, output) => sum + (output.address.startsWith('t') ? 1 : 2),
    );
    return 5000 * ((spends < 2 ? 2 : spends) + outputs);
  }

  @override
  zcash.IronwoodFeeQuote quote(zcash.IronwoodPaymentNativeRequest request) {
    final input = request.ironwoodSpends.fold<int>(
      0,
      (sum, spend) => sum + spend.valueZatoshis,
    );
    final nonIronwood = request.outputs.fold<int>(
      0,
      (sum, output) => sum + output.valueZatoshis,
    );
    return zcash.IronwoodFeeQuote(
      network: zcash.ZcashAddressNetwork.regtest,
      feeZatoshis: _fee(request),
      feeRule: 'zip317',
      consensusBranchId: 'nu6.3',
      totalInputZatoshis: input,
      nonIronwoodOutputZatoshis: nonIronwood,
      maxIronwoodOutputZatoshis: input - nonIronwood - _fee(request),
      ironwoodSpends: request.ironwoodSpends.length,
      orchardSpends: 0,
      saplingSpends: 0,
      transparentInputs: 0,
    );
  }

  @override
  zcash.IronwoodBuildResult build(zcash.IronwoodPaymentNativeRequest request) {
    builds.add(request);
    final input = request.ironwoodSpends.fold<int>(
      0,
      (sum, spend) => sum + spend.valueZatoshis,
    );
    final nonIronwood = request.outputs.fold<int>(
      0,
      (sum, output) => sum + output.valueZatoshis,
    );
    final transparent = request.outputs.where(
      (output) => output.address.startsWith('t'),
    );
    final sapling = request.outputs.where(
      (output) => output.address.startsWith('z'),
    );
    final ironwoodPayment =
        request.ironwoodOutput.valueZatoshis! +
        request.additionalIronwoodOutputs.fold<int>(
          0,
          (sum, output) => sum + output.valueZatoshis!,
        );
    final hasIronwoodChange = request.ironwoodChangeZatoshis != null;
    return zcash.IronwoodBuildResult(
      network: zcash.ZcashAddressNetwork.regtest,
      transactionHex: 'ff' * 20,
      txid: 'ee' * 32,
      version: 'v6',
      expiryHeight: request.expiryHeight!,
      feeZatoshis: _fee(request),
      feeRule: 'zip317',
      proofValidity: 'real',
      ironwoodAnchor: request.anchorHex,
      ironwoodAnchorSource: 'anchor',
      vin: 0,
      vout: transparent.length,
      saplingOutputs: sapling.isEmpty ? 0 : 2,
      ironwoodActions:
          request.ironwoodSpends.length +
          1 +
          request.additionalIronwoodOutputs.length +
          (hasIronwoodChange ? 1 : 0),
      ironwoodSpends: request.ironwoodSpends.length,
      ironwoodOutputs:
          1 +
          request.additionalIronwoodOutputs.length +
          (hasIronwoodChange ? 1 : 0),
      ironwoodChangeOutputs: hasIronwoodChange ? 1 : 0,
      totalInputZatoshis: input,
      ironwoodInputZatoshis: input,
      ironwoodChangeZatoshis: request.ironwoodChangeZatoshis ?? 0,
      nonIronwoodOutputZatoshis: nonIronwood,
      ironwoodOutputZatoshis: ironwoodPayment,
      rng: 'system',
    );
  }
}

final class FixtureParameterSource implements zcash.SaplingParameterSource {
  const FixtureParameterSource(this.bytes);

  final Map<String, List<int>> bytes;

  @override
  Stream<List<int>> open(zcash.SaplingParameterArtifact artifact) =>
      Stream.value(bytes[artifact.fileName]!);
}

/// A chain of empty blocks, with a tree state for each.
final class MoveChainClient extends SendClient {
  MoveChainClient() : super(chainName: 'test');

  /// A height whose block differs each time it is served.
  int? unstableHeight;

  /// A height whose trees differ each time they are served.
  int? unstableTreeHeight;

  /// Whether the Ironwood tree has notes.
  bool ironwoodNotes = true;

  /// Whether the server reports an Orchard tree.
  bool orchardTree = false;

  /// The heights whose trees were asked for.
  final List<int> treeHeights = [];
  int _served = 0;
  int _trees = 0;
  final List<(int, int)> ranges = [];

  static String hashOf(int height, [int salt = 0]) =>
      (height * 256 + salt).toRadixString(16).padLeft(64, '0');

  static List<int> _bytes(String hex) => [
    for (var i = 0; i < hex.length; i += 2)
      int.parse(hex.substring(i, i + 2), radix: 16),
  ];

  @override
  Future<zcash.ZcashLightwalletdScanSource> getBlockRange(
    int start,
    int end,
  ) async {
    ranges.add((start, end));
    final salt = _served++;
    return zcash.ZcashLightwalletdScanSource([
      for (var height = start; height <= end; height++)
        zcash.CompactBlock()
          ..height = Int64(height)
          ..time = 1700000000 + height
          ..hash = _bytes(
            hashOf(height, height == unstableHeight && salt > 0 ? 1 : 0),
          )
          ..prevHash = _bytes(hashOf(height - 1)),
    ]);
  }

  @override
  Future<zcash.TreeState> getTreeState(int height) async {
    final version = height == unstableTreeHeight ? '-${_trees++}' : '';
    treeHeights.add(height);
    return zcash.TreeState(
      hash: zcash.reverseTxidByteOrder(hashOf(height)),
      height: height,
      time: 1,
      sapling: zcash.ShieldedTree(finalState: 'sapling-tree-$height$version'),
      orchard: orchardTree
          ? zcash.ShieldedTree(finalState: 'orchard-tree-$height$version')
          : null,
      ironwood: ironwoodNotes
          ? zcash.ShieldedTree(finalState: 'ironwood-tree-$height')
          : null,
    );
  }
}

/// A [MoveChainClient] whose server reports one complete subtree of the
/// Sapling tree.
final class SubtreeChainClient extends MoveChainClient
    implements ZcashLightwalletdSubtreeClient {
  SubtreeChainClient({required this.completedAt});

  static const root =
      'dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd';

  final int completedAt;
  final List<String> asked = [];

  @override
  Future<List<zcash.ZcashSubtreeRoot>> getSubtreeRoots(String pool) async {
    asked.add(pool);
    return [
      zcash.ZcashSubtreeRoot(rootHex: root, completingHeight: completedAt),
    ];
  }
}

/// Answers a witness scan with [notes] and [spends], and a scan of no blocks
/// with the roots of the trees it starts from, and the witnesses it is given
/// with subtree roots completed.
final class WitnessScanExecutor implements ZcashScanExecutor {
  WitnessScanExecutor({
    required this.notes,
    this.spends = const [],
    this.treeSaplingRoot = _saplingRoot,
    this.pool = 'sapling',
  });

  /// The pool whose notes are witnessed: `sapling` or `orchard`.
  final String pool;

  static const completedWitness = 'c0';
  static const _saplingRoot =
      'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
  static const _ironwoodRoot =
      'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';

  final List<zcash.ZcashScannedNote> notes;
  final List<zcash.ZcashObservedSpend> spends;

  /// The root of the node's tree of [pool] at the anchor.
  final String treeSaplingRoot;
  final List<zcash.ScanInputEnvelope> envelopes = [];

  @override
  Future<zcash.ZcashScanResult> scan(zcash.ScanInputEnvelope envelope) async {
    envelopes.add(envelope);
    if (envelope.blocks.isEmpty) {
      return zcash.ZcashScanResult(
        scannedBlocks: 0,
        discoveredNotes: 0,
        totalValue: 0,
        notes: const [],
        saplingAnchor: pool == 'sapling' ? treeSaplingRoot : null,
        orchardAnchor: pool == 'orchard' ? treeSaplingRoot : null,
        ironwoodAnchor: envelope.priorIronwoodFrontier == null
            ? null
            : _ironwoodRoot,
        advancedWitnesses: envelope.subtreeRoots == null
            ? null
            : zcash.ZcashTrackedWitnesses.forPool(pool, {
                for (final id
                    in envelope.trackedWitnesses?.forPoolNamed(pool).keys ??
                        <String>[])
                  id: completedWitness,
              }),
      );
    }
    // Each note is found by the piece that holds its block, and its
    // witness is advanced by the pieces after it.
    final range = envelope.range!;
    final found = [
      for (final note in notes)
        if (range.start <= note.height && note.height <= range.end) note,
    ];
    return zcash.ZcashScanResult(
      scannedBlocks: envelope.blocks.length,
      discoveredNotes: found.length,
      totalValue: found.fold(0, (sum, note) => sum + note.value),
      notes: found,
      spends: [
        for (final spend in spends)
          if (range.start <= spend.height && spend.height <= range.end) spend,
      ],
      scannedHeightRange: range,
      saplingAnchor: pool == 'sapling' ? _saplingRoot : null,
      orchardAnchor: pool == 'orchard' ? _saplingRoot : null,
      advancedWitnesses: zcash.ZcashTrackedWitnesses.forPool(pool, {
        for (final id
            in envelope.trackedWitnesses?.forPoolNamed(pool).keys ?? <String>[])
          id: 'ad${range.end.toRadixString(16).padLeft(2, '0')}',
      }),
    );
  }
}

/// Prices and builds a transaction that spends Sapling notes as ZIP 317
/// does: 5000 zatoshis for each note, for two at least, and 10000 for the
/// Ironwood output.
final class SaplingMoveBackend implements zcash.IronwoodPaymentBackend {
  final List<zcash.IronwoodPaymentNativeRequest> quotes = [];
  final List<zcash.IronwoodPaymentNativeRequest> builds = [];

  static int _fee(zcash.IronwoodPaymentNativeRequest request) =>
      5000 * max<int>(request.saplingSpends.length, 2) + 10000;

  static int _input(zcash.IronwoodPaymentNativeRequest request) =>
      request.saplingSpends.fold(0, (sum, spend) => sum + spend.valueZatoshis);

  static int _change(zcash.IronwoodPaymentNativeRequest request) =>
      request.outputs.fold(0, (sum, output) => sum + output.valueZatoshis);

  @override
  zcash.IronwoodFeeQuote quote(zcash.IronwoodPaymentNativeRequest request) {
    quotes.add(request);
    return zcash.IronwoodFeeQuote(
      network: zcash.ZcashAddressNetwork.regtest,
      feeZatoshis: _fee(request),
      feeRule: 'zip317',
      consensusBranchId: 'nu6.3',
      totalInputZatoshis: _input(request),
      nonIronwoodOutputZatoshis: _change(request),
      maxIronwoodOutputZatoshis:
          _input(request) - _change(request) - _fee(request),
      ironwoodSpends: 0,
      orchardSpends: 0,
      saplingSpends: request.saplingSpends.length,
      transparentInputs: 0,
    );
  }

  @override
  zcash.IronwoodBuildResult build(zcash.IronwoodPaymentNativeRequest request) {
    builds.add(request);
    return zcash.IronwoodBuildResult(
      network: zcash.ZcashAddressNetwork.regtest,
      transactionHex: 'ab' * 20,
      txid: 'cd' * 32,
      version: 'v6',
      expiryHeight: request.expiryHeight!,
      feeZatoshis: _fee(request),
      feeRule: 'zip317',
      proofValidity: 'real',
      ironwoodAnchor: request.anchorHex,
      ironwoodAnchorSource: 'anchor',
      vin: 0,
      vout: 0,
      saplingSpends: request.saplingSpends.length,
      // The builder pads the Sapling outputs to two.
      saplingOutputs: 2,
      ironwoodActions: 2,
      totalInputZatoshis: _input(request),
      saplingInputZatoshis: _input(request),
      nonIronwoodOutputZatoshis: _change(request),
      ironwoodOutputZatoshis: request.ironwoodOutput.valueZatoshis!,
      rng: 'system',
    );
  }
}

/// A send service whose prepared transaction is a move of one transparent
/// coin, and whose broadcast is the production one.
final class TransparentMoveSendService implements ZcashWalletSendService {
  static const coinTxid =
      '5151515151515151515151515151515151515151515151515151515151515151';

  /// The coin that the prepared move spends.
  ({String txid, int index}) coin = (txid: coinTxid, index: 1);

  final List<ZcashSendPreparationRequest> requests = [];

  /// Runs while a move is prepared, as the reading of blocks for witnesses.
  void Function(ZcashSendPreparationRequest request)? whilePreparing;

  @override
  Future<ZcashPreparedWalletSend> prepare(
    ZcashSendPreparationRequest request,
  ) async {
    requests.add(request);
    whilePreparing?.call(request);
    return ZcashPreparedTransparentMove(
      prepared: zcash.ShieldingPreparedSend(
        destination: zcash.ShieldingDestination.ironwood,
        selection: zcash.TransparentInputSelection(
          coins: [
            zcash.TrackedTransparentCoin(
              utxo: zcash.AddressUtxo(
                address: 't1fixture',
                txid: coin.txid,
                outputIndex: coin.index,
                script: '51',
                satoshis: 50000,
                height: 40,
              ),
              isCoinbase: false,
              status: zcash.TransparentCoinStatus.spendable,
              spendableAtHeight: 40,
            ),
          ],
          amountZatoshis: 40000,
          feeZatoshis: 10000,
          changeZatoshis: 0,
          spendsCoinbase: false,
        ),
        transactionHex: '00ff20',
        txid: '77' * 32,
        feeZatoshis: 10000,
        shieldedZatoshis: 40000,
      ),
      expiryHeight: request.targetHeight + 40,
      sessionGeneration: request.sessionGeneration,
      encodedRecipient: request.unifiedAddress!,
    );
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
  }) => const ZcashProductionWalletSendService().broadcast(
    prepared: prepared,
    pendingSends: pendingSends,
    chainHeight: chainHeight,
    persist: persist,
    submit: submit,
  );
}

/// A [MoveChainClient] whose Ironwood tree is there and has no notes, as a
/// server reports it after NU6.3 and before the first Ironwood note.
final class EmptyIronwoodChainClient extends MoveChainClient {
  @override
  Future<zcash.TreeState> getTreeState(int height) async {
    final state = await super.getTreeState(height);
    return zcash.TreeState(
      hash: state.hash,
      height: state.height,
      time: state.time,
      sapling: state.sapling,
      orchard: state.orchard,
      ironwood: const zcash.ShieldedTree(finalState: ''),
    );
  }
}

/// A send service whose payments the wallet's Ironwood funds do not cover.
final class _ShortSendService implements ZcashWalletSendService {
  @override
  Future<ZcashPreparedWalletSend> prepare(
    ZcashSendPreparationRequest request,
  ) async => throw zcash.IronwoodSelectionException(
    zcash.IronwoodSelectionRefusal.insufficientFunds,
    'this wallet has no Ironwood notes that are free to spend',
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A node that hands out transactions by their id.
final class MemoClient extends SendClient
    implements ZcashLightwalletdTransactionClient {
  MemoClient({super.chainName});

  final List<String> asked = [];
  bool fail = false;

  @override
  Future<String> getTransactionHex(String txid) async {
    asked.add(txid);
    if (fail) throw StateError('the node has no such transaction');
    return 'c0ffee';
  }
}

/// A node that refuses every transaction while [refuse] is set, and gives
/// no answer to one while [lose] is.
final class RefusingSendClient extends SendClient {
  RefusingSendClient({super.chainName});

  bool refuse = false;
  bool lose = false;
  bool unsent = false;

  /// What it says when it refuses.
  String refusal = 'refused';

  /// How many transactions it was handed, whatever it answered.
  int attempts = 0;

  /// Runs as it is handed a transaction.
  void Function()? onSubmit;

  @override
  Future<ZcashSubmissionAcknowledgement> submitTransaction(
    Uint8List transaction,
  ) async {
    attempts++;
    onSubmit?.call();
    if (lose) throw StateError('the connection was lost');
    if (unsent) throw const ZcashNotSubmittedException('nothing was sent');
    return refuse
        ? ZcashSubmissionAcknowledgement(errorCode: -26, errorMessage: refusal)
        : super.submitTransaction(transaction);
  }
}

/// A [RefusingSendClient] that counts the syncs of the wallet's transparent
/// coins, which every sync makes, and those after a transaction was handed
/// to it.
final class _CountingSendClient extends RefusingSendClient {
  _CountingSendClient() : super(chainName: 'test');

  int transparentRefreshes = 0;
  int transparentRefreshesAfterSubmit = 0;

  /// Called as the node is asked for its tip.
  void Function()? onTipHeight;

  @override
  Future<int> getTipHeight() {
    onTipHeight?.call();
    return super.getTipHeight();
  }

  @override
  Future<zcash.ZcashTransparentRefresh> getTransparentRefresh(
    zcash.ZcashTransparentState state, {
    int maxRangeSize = 1000,
    int? maxUtxos,
    Set<String> knownSpentOutpoints = const {},
  }) {
    transparentRefreshes++;
    if (attempts > 0) transparentRefreshesAfterSubmit++;
    return super.getTransparentRefresh(
      state,
      maxRangeSize: maxRangeSize,
      maxUtxos: maxUtxos,
      knownSpentOutpoints: knownSpentOutpoints,
    );
  }
}

/// Builds the steps of a migration as transactions of their own, `0e01`,
/// `0e02` and so on, and tells what it built in [calls].
final class _MigrationBuilder implements ZcashOrchardMigrationBuilder {
  final List<String> calls = [];
  final List<List<int>> outputs = [];

  /// Whether a step cannot be built yet, or fails.
  bool notYet = false;
  bool fail = false;
  int _built = 0;

  /// Called as a step is built, as a build that takes a while.
  void Function()? onBuild;

  ZcashBuiltMigrationStep _next(ZcashMigrationBuildRequest request) {
    onBuild?.call();
    if (notYet) throw const ZcashMigrationNotYetException('not yet');
    if (fail) throw StateError('the prover failed');
    final count = (++_built).toRadixString(16).padLeft(2, '0');
    return (
      txid: 'e1$count' * 16,
      transactionHex: '0e$count',
      feeZatoshis: 0,
      expiryHeight: request.expiryHeight,
    );
  }

  @override
  Future<ZcashBuiltMigrationStep> buildPreparation(
    ZcashMigrationBuildRequest request, {
    required List<zcash.ZcashScannedNote> notes,
    required List<int> outputs,
  }) async {
    final built = _next(request);
    calls.add(
      'preparation ${notes.map((note) => note.nullifier).join(' ')} '
      'at ${request.broadcastHeight}',
    );
    this.outputs.add(outputs);
    return built;
  }

  @override
  Future<ZcashBuiltMigrationStep> buildTransfer(
    ZcashMigrationBuildRequest request, {
    required zcash.ZcashScannedNote note,
    required int denominationZatoshis,
  }) async {
    final built = _next(request);
    calls.add(
      'transfer of $denominationZatoshis from ${note.nullifier} '
      'at ${request.broadcastHeight}',
    );
    return built;
  }
}

/// The settings of a session that uses Tor.
final class _TorPrefs extends SessionPrefs {
  @override
  bool get useTor => true;
}

/// Settings whose Tor the test switches on.
final class _SwitchedTorPrefs extends SessionPrefs {
  bool tor = false;

  @override
  bool get useTor => tor;
}

/// A node whose answer for the wallet's transparent addresses lists [coins],
/// mined in block 40, on the first of them.
final class _CoinSendClient extends RefusingSendClient {
  List<({String txid, int index, int value})> coins = [];

  @override
  Future<zcash.ZcashTransparentRefresh> getTransparentRefresh(
    zcash.ZcashTransparentState state, {
    int maxRangeSize = 1000,
    int? maxUtxos,
    Set<String> knownSpentOutpoints = const {},
  }) async => zcash.ZcashTransparentRefresh(
    network: state.network,
    accountFingerprint: state.accountFingerprint,
    queriedAddresses: state.addresses,
    chainHeight: 42,
    // The hash of the tree state the wallet starts from.
    chainTipHash: '00' * 32,
    canonicalBlockHashes: {40: '22' * 32, 42: '00' * 32},
    unspentOutputs: [
      for (final coin in coins)
        zcash.ZcashTransparentOutputObservation(
          address: state.addresses.first,
          protocolTxid: coin.txid,
          outputIndex: coin.index,
          scriptHex: '51',
          valueZatoshis: coin.value,
          minedHeight: 40,
          blockHash: '22' * 32,
          blockTime: 1700000000,
          isCoinbase: false,
        ),
    ],
    observedSpends: const [],
  );
}

/// A [TransparentMoveSendService] that says when the move reaches its
/// submission.
final class _ArmingMoveSendService extends TransparentMoveSendService {
  void Function()? onSubmitting;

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
  }) => super.broadcast(
    prepared: prepared,
    pendingSends: pendingSends,
    chainHeight: chainHeight,
    persist: persist,
    submit: (transactionHex) {
      onSubmitting?.call();
      return submit(transactionHex);
    },
  );
}

/// Secrets that run [beforePendingRead], and wait for it, before a read of
/// the key of the pending-send file.
final class _PendingKeyAsyncHook extends MemorySecrets {
  Future<void> Function()? beforePendingRead;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #read &&
        (invocation.namedArguments[#key] as String).contains('pending')) {
      final before = beforePendingRead;
      if (before != null) {
        return () async {
          await before();
          return await (super.noSuchMethod(invocation) as Future<String?>);
        }();
      }
    }
    return super.noSuchMethod(invocation);
  }
}

void main() {
  listZcashCoins();
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(initializeTestIsar);
  late Directory root;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('stack_zcash_send_');
    StackFileSystem.setDesktopOverrideDir(root.path);
  });
  tearDownAll(() => root.delete(recursive: true));

  setUp(() async {
    await MainDB.instance.initMainDB();
    addTearDown(() async {
      if (MainDB.instance.isar.isOpen) await MainDB.instance.isar.close();
    });
  });

  test('a send expires 40 blocks of 75 seconds after its block, which are '
      '120 blocks once NU7 has activated', () {
    const main = zcash.ZcashConsensusNetwork.mainnet;
    const testnet = zcash.ZcashConsensusNetwork.testnet;
    expect(zcashExpiryHeight(main, 3000000), 3000040);
    expect(zcashExpiryHeight(main, 3543404), 3543444);
    expect(zcashExpiryHeight(main, 3543405), 3543525);
    expect(zcashExpiryHeight(testnet, 4465025), 4465065);
    expect(zcashExpiryHeight(testnet, 4465026), 4465146);
    // Regtest has no NU7 height.
    expect(
      zcashExpiryHeight(zcash.ZcashConsensusNetwork.regtest, 4000000),
      4000040,
    );
  });

  test('a refusal that says the node has the transaction is told from '
      'any other', () {
    bool hasIt(String message) => ZcashProductionWalletSendService.nodeHasIt(
      ZcashBroadcastRejectedException(errorCode: -26, message: message),
    );
    // zebrad, for its mempool, its download queue and its state.
    expect(hasIt('transaction already exists in mempool'), isTrue);
    expect(
      hasIt('transaction dropped because it is already queued for download'),
      isTrue,
    );
    expect(hasIt('transaction is already in state'), isTrue);
    // zcashd.
    expect(hasIt('18: txn-already-in-mempool'), isTrue);
    expect(hasIt('transaction already in block chain'), isTrue);
    expect(hasIt('18: txn-already-known'), isTrue);
    // A conflict is not a copy.
    expect(
      hasIt(
        'transaction rejected because another transaction in the mempool '
        'has already spent some of its inputs',
      ),
      isFalse,
    );
    expect(hasIt('bad-txns-expired'), isFalse);
  });

  test('a send the node took is handed to it again every ten blocks until a '
      'block holds it or it expires', () {
    Map<String, Object?> record(String txid, String state) => {
      'pending_send_version': 3,
      'transaction': '00',
      'txid': txid,
      'selected_nullifiers': [txid.substring(0, 2) * 32],
      'source_pool': 'ironwood',
      'recipient': 'uregtest1destination',
      'actual_destination_pool': 'ironwood',
      'amount_zatoshis': 1000000,
      'fee_zatoshis': 10000,
      'expiry_height': 141,
      'created_height': 100,
      'broadcast_state': state,
      'payment_outputs': [
        {
          'encoded_recipient': 'uregtest1destination',
          'receiver_address': 'uregtest1destination',
          'actual_destination_pool': 'ironwood',
          'amount_zatoshis': 1000000,
        },
      ],
    };
    final taken = 'aa' * 32;
    final mined = 'bb' * 32;
    final unanswered = 'cc' * 32;
    final pending = zcash.IronwoodPendingSendState.fromJson({
      'pending_send_state_version': 2,
      'records': [
        record(taken, 'acknowledged'),
        record(mined, 'acknowledged'),
        record(unanswered, 'indeterminate'),
      ],
    });
    List<String> due(int height, [Map<String, int> handedAt = const {}]) =>
        ZcashProductionWalletSendService.sendsToHandAgain(
          pending,
          mined: {mined},
          chainHeight: height,
          handedAt: handedAt,
        ).map((record) => record.txid).toList();

    // Ten blocks after it was made, and not before. One a block holds, and
    // one whose submission had no answer, which a refresh sends anyway, are
    // not.
    expect(due(109), isEmpty);
    expect(due(110), [taken]);
    // Then ten blocks after it was last handed over.
    expect(due(119, {taken: 110}), isEmpty);
    expect(due(120, {taken: 110}), [taken]);
    // Not once it has expired.
    expect(due(141, {taken: 130}), isEmpty);
  });

  test('the fee estimate counts the notes a payment would spend', () {
    int fee(List<int> notes, int amount) =>
        ZcashWallet.estimateZip317Fee(notes, BigInt.from(amount));

    // Two actions are the minimum, whatever the wallet holds.
    expect(fee([], 40000), 10000);
    expect(fee([100000], 40000), 10000);
    expect(fee([30000, 30000], 40000), 10000);
    // The largest notes go first, and each one past the second is an action.
    expect(fee([20000, 100000, 20000], 40000), 10000);
    expect(fee([20000, 20000, 20000, 20000], 40000), 15000);
    expect(fee([20000, 20000, 20000, 20000], 46000), 20000);
    // Not enough funds: the fee of spending every note.
    expect(fee([20000, 20000, 20000], 90000), 15000);
  });

  test('the fee estimate counts what the recipient adds to the '
      'transaction', () async {
    int fee(List<int> notes, int amount, zcash.ProposalOutputPool pool) =>
        ZcashWallet.estimateZip317Fee(notes, BigInt.from(amount), [pool]);

    // A transparent recipient is one more action and a Sapling one two.
    expect(fee([100000], 40000, zcash.ProposalOutputPool.ironwood), 10000);
    expect(fee([100000], 40000, zcash.ProposalOutputPool.transparent), 15000);
    expect(fee([100000], 40000, zcash.ProposalOutputPool.sapling), 20000);
    // The notes have to cover the larger fee as well.
    expect(
      fee([20000, 20000, 20000], 28000, zcash.ProposalOutputPool.ironwood),
      10000,
    );
    expect(
      fee([20000, 20000, 20000], 28000, zcash.ProposalOutputPool.transparent),
      20000,
    );

    // The wallet estimates by the address the form holds.
    final wallet = await _wallet(
      SendClient(),
      RecordingSendService(),
      'fee-by-recipient',
    );
    final seed = zcash.nativeMnemonicToSeed(
      'abandon abandon abandon abandon abandon abandon abandon abandon '
      'abandon abandon abandon about',
    );
    final address = await zcash.deriveAddress(
      seedHex: seed.seedHex,
      network: zcash.ZcashNetwork.mainnet,
    );
    final amount = Amount(rawValue: BigInt.from(40000), fractionDigits: 8);
    Future<int> to(List<String>? recipients) async =>
        (await wallet.estimateFeeTo(recipients, amount)).raw.toInt();
    expect(await to([address.ua]), 10000);
    expect(await to([address.transparentAddress!]), 15000);
    expect(await to([address.saplingAddress!]), 20000);
    // No address yet, or one that cannot be read: a shielded recipient.
    expect(await to(null), 10000);
    expect(await to([]), 10000);
    expect(await to(['']), 10000);
    expect(await to(['not an address']), 10000);
    // A batch counts each of its recipients: five transparent ones are
    // five actions more than the two of the notes and the change.
    expect(await to(List.filled(5, address.transparentAddress!)), 35000);
    // Two Sapling recipients are the two outputs of their bundle, and the
    // change and three Ironwood recipients four actions.
    expect(
      await to([
        address.saplingAddress!,
        address.saplingAddress!,
        address.ua,
        address.ua,
        address.ua,
      ]),
      30000,
    );
    expect(
      (await wallet.estimateFeeFor(amount, BigInt.zero)).raw.toInt(),
      10000,
    );
  });

  test('a wallet closed while a restore connects to the node closes at once, '
      'and the restore stops', () async {
    final client = SendClient();
    final wallet = await _wallet(
      client,
      RecordingSendService(),
      'restore-exit',
    );
    // The node takes its time to answer, as one through Tor can.
    final reached = Completer<void>();
    client
      ..nextTipHeightEntered = reached
      ..nextTipHeightGate = Completer<void>().future;
    final restoring = expectLater(
      wallet.recover(isRescan: false),
      throwsStateError,
    );
    await reached.future;
    await wallet.exit().timeout(const Duration(seconds: 5));
    await restoring;
  });

  test('prepare and confirm preserve one exact backend artifact', () async {
    final client = SendClient();
    final service = RecordingSendService();
    final wallet = await _wallet(client, service, 'exact-artifact');
    final address = (await wallet.getCurrentReceivingAddress())!.value;

    final prepared = await wallet.prepareSend(
      txData: TxData(
        recipients: [
          TxRecipient(
            address: address,
            amount: Amount(rawValue: BigInt.from(40000), fractionDigits: 8),
            isChange: false,
            addressType: AddressType.zcashUnified,
          ),
        ],
        memo: 'hi',
      ),
    );

    expect(prepared.raw, '00ff10');
    expect(prepared.txid, List.filled(32, '11').join());
    expect(prepared.fee!.raw, BigInt.from(10000));
    expect(service.request!.payments.single.memo, [0x68, 0x69]);
    expect(service.request!.payments.single.amountZatoshis, 40000);
    expect(service.request!.targetHeight, 43);

    final reviewed = prepared.copyWith(note: 'local-only review note');
    final confirmed = await wallet.confirmSend(txData: reviewed);

    expect(confirmed.txid, prepared.txid);
    expect(service.broadcastPrepared, isA<FixturePreparedSend>());
    expect(client.submitted, [
      Uint8List.fromList([0, 255, 16]),
    ]);
    await wallet.exit();
  });

  test('the memo of a received transaction is read from the node once, and '
      'kept in the wallet\'s file and out of the database', () async {
    final client = MemoClient();
    final secrets = MemorySecrets();
    final wallet = await _wallet(
      client,
      RecordingSendService(),
      'memo-read',
      secureStorage: secrets,
    );
    final requests = <ZcashMemoRequest>[];
    wallet.configureMemoReader((request) async {
      requests.add(request);
      return ['thanks', 'and again'];
    });
    final txid = 'AB' * 32;
    // The transaction's row, as the wallet's history keeps it.
    await MainDB.instance.updateOrPutTransactionV2s([
      TransactionV2(
        walletId: wallet.walletId,
        blockHash: null,
        hash: 'ab' * 32,
        txid: 'ab' * 32,
        timestamp: 1,
        height: 40,
        inputs: const [],
        outputs: const [],
        version: 5,
        type: TransactionType.incoming,
        subType: TransactionSubType.none,
        otherData: null,
      ),
    ]);

    // Nothing is asked for a transaction that no block holds.
    expect(await wallet.memoOf(txid), isNull);
    expect(client.asked, isEmpty);

    expect(await wallet.memoOf(txid, minedHeight: 40), 'thanks\n\nand again');
    expect(client.asked, ['ab' * 32]);
    expect(requests.single.transactionHex, 'c0ffee');
    expect(requests.single.network, zcash.ZcashNetwork.mainnet);
    expect(requests.single.minedHeight, 40);
    expect(requests.single.ufvk, startsWith('uview1'));

    // Asked again, it comes from what the wallet holds.
    expect(await wallet.memoOf(txid, minedHeight: 40), 'thanks\n\nand again');
    expect(client.asked, hasLength(1));
    await wallet.exit();

    // And after the wallet is opened again, from its file.
    final reopened = await Wallet.load(
      walletId: wallet.walletId,
      mainDB: MainDB.instance,
      secureStorageInterface: secrets,
      nodeService: SendNodes(),
      prefs: SessionPrefs(),
    ) as ZcashWallet;
    reopened.configureAccountSessionFactory(
      (network) =>
          ZcashAccountSession(network: network, clientFactory: (_) => client),
    );
    reopened.configureMemoReader((_) => fail('the memo is on file'));
    await reopened.init();
    expect(await reopened.memoOf(txid, minedHeight: 40), 'thanks\n\nand again');
    expect(client.asked, hasLength(1));

    // The file is encrypted, and the database holds no memo.
    final file = File(
      path.join(
        (await StackFileSystem.applicationRootDirectory()).path,
        'zcash',
        '${wallet.walletId}.pending',
      ),
    );
    expect(await file.readAsString(), isNot(contains('thanks')));
    final rows = await MainDB.instance.isar.transactionV2s
        .where()
        .walletIdEqualTo(wallet.walletId)
        .findAll();
    expect(rows.map((row) => row.txid), ['ab' * 32]);
    expect('${rows.single}', isNot(contains('thanks')));
    expect('${rows.single}', isNot(contains('again')));
    await reopened.exit();
  });

  test('a memo is read once for details opened twice at once', () async {
    final client = MemoClient();
    final wallet = await _wallet(client, RecordingSendService(), 'memo-once');
    final read = Completer<List<String>>();
    var reads = 0;
    wallet.configureMemoReader((_) {
      reads++;
      return read.future;
    });
    final txid = 'ef' * 32;

    final first = wallet.memoOf(txid, minedHeight: 40);
    final second = wallet.memoOf(txid.toUpperCase(), minedHeight: 40);
    // Until the transaction has been handed out and the read has begun.
    while (reads == 0) {
      await Future<void>.delayed(Duration.zero);
    }
    read.complete(['thanks']);
    expect(await first, 'thanks');
    expect(await second, 'thanks');
    expect(reads, 1);
    expect(client.asked, hasLength(1));
    await wallet.exit();
  });

  test('a memo that cannot be kept in the file is kept until the wallet is '
      'closed', () async {
    final client = MemoClient();
    final secrets = MemorySecrets();
    final wallet = await _wallet(
      client,
      RecordingSendService(),
      'memo-unsaved',
      secureStorage: secrets,
    );
    wallet.configureMemoReader((_) async => ['thanks']);
    // The file's key cannot be written, so neither can the file.
    secrets.failingKey = zcashPendingSendKey(wallet.walletId);
    final txid = '12' * 32;

    expect(await wallet.memoOf(txid, minedHeight: 40), 'thanks');
    expect(await wallet.memoOf(txid, minedHeight: 40), 'thanks');
    expect(client.asked, hasLength(1));
    await wallet.exit();
  });

  test('a memo from the chain is shown without the characters that would '
      'hide or reorder its text', () async {
    final client = MemoClient();
    final wallet = await _wallet(client, RecordingSendService(), 'memo-clean');
    wallet.configureMemoReader(
      (_) async => [
        // A right-to-left override, as in a name that ends "exe.txt".
        'invoice\u202Etxt.exe',
        // The same, with a zero-width space and a byte order mark.
        'invoice\u200B\u202Etxt.exe\uFEFF',
        // Nothing but an isolate and a control character.
        '\u2066\u0007',
        'and\r\nmore',
      ],
    );

    expect(
      await wallet.memoOf('34' * 32, minedHeight: 40),
      'invoicetxt.exe\n\nand\nmore',
    );
    await wallet.exit();
  });

  test('a transaction without a memo is not asked for twice, and one the '
      'node does not hand out is asked for again', () async {
    final client = MemoClient();
    final wallet = await _wallet(client, RecordingSendService(), 'memo-none');
    wallet.configureMemoReader((_) async => const []);
    final txid = 'cd' * 32;

    client.fail = true;
    expect(await wallet.memoOf(txid, minedHeight: 40), isNull);
    expect(await wallet.memoOf(txid, minedHeight: 40), isNull);
    expect(client.asked, hasLength(2));

    client.fail = false;
    expect(await wallet.memoOf(txid, minedHeight: 40), isNull);
    expect(await wallet.memoOf(txid, minedHeight: 40), isNull);
    expect(client.asked, hasLength(3));
    await wallet.exit();
  });

  test('the memo of a payment the wallet made comes from the send on file, '
      'without the node', () async {
    final client = MemoClient();
    final secrets = MemorySecrets();
    final wallet = await _wallet(
      client,
      RecordingSendService(),
      'memo-sent',
      secureStorage: secrets,
    );
    wallet.configureMemoReader((_) => fail('the send is on file'));
    final metadata = zcash.deriveNativeAccountMetadata(
      seedHex: zcash
          .nativeMnemonicToSeed(
            'abandon abandon abandon abandon abandon abandon abandon abandon '
            'abandon abandon abandon about',
          )
          .seedHex,
      network: zcash.ZcashNetwork.mainnet,
    );
    Map<String, Object?> record(String txid, String? memoHex) => {
      'pending_send_version': 3,
      'transaction': '00',
      'txid': txid,
      'selected_nullifiers': [txid],
      'source_pool': 'ironwood',
      'recipient': 'u1destination',
      'actual_destination_pool': 'ironwood',
      'amount_zatoshis': 1000000,
      'fee_zatoshis': 10000,
      'expiry_height': 200,
      'created_height': 30,
      'broadcast_state': 'acknowledged',
      'payment_outputs': [
        {
          'encoded_recipient': 'u1destination',
          'receiver_address': 'u1destination',
          'actual_destination_pool': 'ironwood',
          'amount_zatoshis': 1000000,
          'memo': ?memoHex,
        },
      ],
    };
    final withMemo = '11' * 32;
    final without = '22' * 32;
    await ZcashEncryptedPendingSendStore(
      path: path.join(
        (await StackFileSystem.applicationRootDirectory()).path,
        'zcash',
        '${wallet.walletId}.pending',
      ),
      walletId: wallet.walletId,
      network: zcash.ZcashNetwork.mainnet.ffiLabel,
      accountFingerprint: metadata.fingerprint,
      secureStorage: secrets,
    ).save(
      zcash.IronwoodPendingSendState.fromJson({
        'pending_send_state_version': 2,
        'records': [
          // "for bob", as the wallet hands it to the backend.
          record(withMemo, '666f7220626f62'),
          record(without, null),
        ],
      }),
    );

    // Mined or not: the wallet knows what it sent.
    expect(await wallet.memoOf(withMemo), 'for bob');
    expect(await wallet.memoOf(withMemo, minedHeight: 40), 'for bob');
    expect(await wallet.memoOf(without, minedHeight: 40), isNull);
    expect(client.asked, isEmpty);
    await wallet.exit();
  });

  test('a move of the wallet is not asked of the node for its memo', () async {
    final client = MemoClient();
    final secrets = MemorySecrets();
    final wallet = await _wallet(
      client,
      RecordingSendService(),
      'memo-move',
      secureStorage: secrets,
    );
    wallet.configureMemoReader((_) => fail('a move has no memo'));
    final metadata = zcash.deriveNativeAccountMetadata(
      seedHex: zcash
          .nativeMnemonicToSeed(
            'abandon abandon abandon abandon abandon abandon abandon abandon '
            'abandon abandon abandon about',
          )
          .seedHex,
      network: zcash.ZcashNetwork.mainnet,
    );
    // A step of a migration, which went to the node on a circuit of its own,
    // and a move of transparent coins.
    await ZcashEncryptedPendingSendStore(
      path: path.join(
        (await StackFileSystem.applicationRootDirectory()).path,
        'zcash',
        '${wallet.walletId}.pending',
      ),
      walletId: wallet.walletId,
      network: zcash.ZcashNetwork.mainnet.ffiLabel,
      accountFingerprint: metadata.fingerprint,
      secureStorage: secrets,
    ).updateMoves((moves) {
      moves['cd' * 32] = const ZcashMoveRecord(
        feeZatoshis: 15000,
        expiryHeight: 100,
        movedZatoshis: 100000000,
        pool: 'orchard',
      );
      moves['ce' * 32] = const ZcashMoveRecord(
        feeZatoshis: 15000,
        expiryHeight: 100,
        movedZatoshis: 85000,
      );
    });

    expect(await wallet.memoOf('cd' * 32, minedHeight: 40), isNull);
    expect(await wallet.memoOf('CE' * 32, minedHeight: 40), isNull);
    expect(client.asked, isEmpty);
    await wallet.exit();
  });

  test('a step of a migration that a restored wallet has no record of is not '
      'asked of the node for its memo', () async {
    // Two Orchard notes of 0.1 ZEC from block 20. In block 40 a ZIP 318
    // preparation spent one and paid two notes of the wallet, less its fee,
    // and in block 41 a transfer moved the other to Ironwood.
    const fingerprint = 'fixture-account';
    final preparation = 'e1' * 32;
    final transfer = 'e2' * 32;
    const half = (10000000 - zcash.zip318PreparationFeeZatoshis) ~/ 2;
    zcash.ZcashScannedNote note(
      String pool,
      String tx,
      int height,
      int output,
      int value,
      int position,
    ) => zcash.ZcashScannedNote(
      height: height,
      tx: tx,
      output: output,
      value: value,
      pool: pool,
      nullifier: '${pool == 'orchard' ? 'a' : 'b'}$position' * 32,
      commitmentPosition: position,
      recipient: 'uregtest1-wallet-$pool-note',
      rseed: '11' * 32,
      rho: '22' * 32,
      noteVersion: pool == 'orchard' ? 'v2' : 'v3',
    );
    zcash.ZcashObservedSpend spend(String tx, int height, String nullifier) =>
        zcash.ZcashObservedSpend(
          height: height,
          tx: tx,
          pool: 'orchard',
          nullifier: nullifier,
          index: 0,
        );
    final first = note('orchard', 'e0' * 32, 20, 0, 10000000, 0);
    final second = note('orchard', 'e0' * 32, 20, 1, 10000000, 1);
    final state = zcash.ZcashWalletSyncState.atBirthday(
      cursor: zcash.ZcashLightwalletdSyncCursor.origin(height: 1),
      network: zcash.ZcashAddressNetwork.regtest,
      accountFingerprint: fingerprint,
    );
    state.orchard.apply(
      zcash.ZcashScanResult(
        scannedBlocks: 22,
        discoveredNotes: 4,
        totalValue: 20000000 + 2 * half,
        notes: [
          first,
          second,
          note('orchard', preparation, 40, 0, half, 2),
          note('orchard', preparation, 40, 1, half, 3),
        ],
        spends: [
          spend(preparation, 40, first.nullifier!),
          spend(transfer, 41, second.nullifier!),
        ],
        scannedHeightRange: const zcash.CompactBlockScanRange(
          start: 20,
          end: 41,
        ),
        orchardAnchor: 'cc' * 32,
      ),
      accountFingerprint: fingerprint,
    );
    state.ironwood.apply(
      zcash.ZcashScanResult(
        scannedBlocks: 22,
        discoveredNotes: 1,
        totalValue: 10000000 - zcash.zip318TransferFeeZatoshis,
        notes: [
          note(
            'ironwood',
            transfer,
            41,
            0,
            10000000 - zcash.zip318TransferFeeZatoshis,
            0,
          ),
        ],
        scannedHeightRange: const zcash.CompactBlockScanRange(
          start: 20,
          end: 41,
        ),
        ironwoodAnchor: 'cc' * 32,
      ),
      accountFingerprint: fingerprint,
    );
    final client = MemoClient(chainName: 'test');
    final (wallet, _) = await _orchardWallet(
      'memo-restored-steps',
      RecordingSendService(),
      client,
      state: state,
    );
    wallet.configureMemoReader((_) => fail('a step has no memo'));

    expect(await wallet.memoOf(preparation, minedHeight: 40), isNull);
    expect(await wallet.memoOf(transfer, minedHeight: 41), isNull);
    expect(client.asked, isEmpty);
    await wallet.exit();
  });

  test('the wallet counts its Sapling and transparent addresses as its own, '
      'with its Unified Address', () async {
    final wallet = await _wallet(
      SendClient(),
      RecordingSendService(),
      'own-addresses',
    );
    final state = _ironwoodFundedState();
    final own = await wallet.ownAddresses(
      ZcashWalletSnapshot(
        chainHeight: 42,
        balance: state.balance(),
        history: state.history(),
        // Found used by the scan of the gap limit.
        transparentAddresses: const {'t1Watched'},
      ),
    );

    // What a send pays to any of them is listed as a transfer to self, and
    // stays in the balance.
    expect(own, hasLength(4));
    expect(own, contains((await wallet.getCurrentReceivingAddress())!.value));
    expect(own.where((address) => address.startsWith('zs1')), hasLength(1));
    expect(own.where((address) => address.startsWith('t1')), hasLength(2));
    expect(own, contains('t1Watched'));
    await wallet.exit();
  });

  test('a payment to a Sapling address fetches the Sapling parameters '
      'before it takes the send lock', () async {
    final fetching = Completer<void>();
    final fetched = Completer<zcash.SaplingProvingParameters>();
    final wallet = await _wallet(
      SendClient(),
      RecordingSendService(),
      'sapling-parameters-first',
      saplingParameterResolver: () {
        fetching.complete();
        return fetched.future;
      },
      spendable: 50000,
    );
    final seed = zcash.nativeMnemonicToSeed(
      'abandon abandon abandon abandon abandon abandon abandon abandon '
      'abandon abandon abandon about',
    );
    final address = await zcash.deriveAddress(
      seedHex: seed.seedHex,
      network: zcash.ZcashNetwork.mainnet,
    );
    TxData payment(String to, AddressType type) => TxData(
      recipients: [
        TxRecipient(
          address: to,
          amount: Amount(rawValue: BigInt.from(40000), fractionDigits: 8),
          isChange: false,
          addressType: type,
        ),
      ],
    );

    // A payment to a Unified Address has no Sapling output: no download.
    await wallet.prepareSend(
      txData: payment(address.ua, AddressType.zcashUnified),
    );
    expect(fetching.isCompleted, isFalse);

    final preparing = wallet.prepareSend(
      txData: payment(address.saplingAddress!, AddressType.zcashSapling),
    );
    await fetching.future;

    // The download can take minutes. It does not hold the send lock, which
    // closing the wallet needs.
    await wallet.exit().timeout(const Duration(seconds: 1));
    fetched.completeError(StateError('the download failed'));
    await expectLater(preparing, throwsStateError);
  });

  test('a send of everything to a Sapling address fetches the Sapling '
      'parameters before it takes the send lock', () async {
    final fetching = Completer<void>();
    final fetched = Completer<zcash.SaplingProvingParameters>();
    final wallet = await _wallet(
      SendClient(),
      ParameterResolvingSendService(),
      'sapling-parameters-first-send-all',
      saplingParameterResolver: () {
        fetching.complete();
        return fetched.future;
      },
      spendable: 50000,
    );
    final seed = zcash.nativeMnemonicToSeed(
      'abandon abandon abandon abandon abandon abandon abandon abandon '
      'abandon abandon abandon about',
    );
    final address = await zcash.deriveAddress(
      seedHex: seed.seedHex,
      network: zcash.ZcashNetwork.mainnet,
    );

    // The whole spendable balance: its fee comes out of the amount.
    final preparing = wallet.prepareSend(
      txData: TxData(
        recipients: [
          TxRecipient(
            address: address.saplingAddress!,
            amount: Amount(rawValue: BigInt.from(50000), fractionDigits: 8),
            isChange: false,
            addressType: AddressType.zcashSapling,
          ),
        ],
      ),
    );
    await fetching.future;

    await wallet.exit().timeout(const Duration(seconds: 1));
    fetched.completeError(StateError('the download failed'));
    await expectLater(preparing, throwsStateError);
  });

  // 40000 is more than the wallet holds, and 25000 more than it can pay with
  // the smallest fee there is.
  for (final amount in [40000, 25000]) {
    test('a payment of $amount that the wallet cannot spend with its fee '
        'does not wait for the Sapling parameters', () async {
      var fetches = 0;
      final service = RecordingSendService();
      final wallet = await _wallet(
        SendClient(),
        service,
        'sapling-parameters-unaffordable-$amount',
        saplingParameterResolver: () {
          fetches++;
          return Completer<zcash.SaplingProvingParameters>().future;
        },
        spendable: 30000,
      );
      final seed = zcash.nativeMnemonicToSeed(
        'abandon abandon abandon abandon abandon abandon abandon abandon '
        'abandon abandon abandon about',
      );
      final address = await zcash.deriveAddress(
        seedHex: seed.seedHex,
        network: zcash.ZcashNetwork.mainnet,
      );

      // The preparation goes on to the send, which refuses what the wallet
      // cannot pay for, with no download of 52 MB before that.
      await wallet
          .prepareSend(
            txData: TxData(
              recipients: [
                TxRecipient(
                  address: address.saplingAddress!,
                  amount: Amount(
                    rawValue: BigInt.from(amount),
                    fractionDigits: 8,
                  ),
                  isChange: false,
                  addressType: AddressType.zcashSapling,
                ),
              ],
            ),
          )
          .timeout(const Duration(seconds: 5));
      expect(fetches, 0);
      expect(service.request, isNotNull);
    });
  }

  test('a payment the notes cannot cover is refused before their witnesses '
      'are read and before the Sapling parameters are loaded', () async {
    final seed = zcash.nativeMnemonicToSeed(
      'abandon abandon abandon abandon abandon abandon abandon abandon '
      'abandon abandon abandon about',
    );
    final address = await zcash.deriveAddress(
      seedHex: seed.seedHex,
      network: zcash.ZcashNetwork.regtest,
    );
    // It fails the test when it is asked for the material of a spend.
    final material = RecordingSpendMaterialProvider();
    await expectLater(
      ZcashProductionWalletSendService(
        spendMaterialProvider: material,
        ironwoodPaymentBackend: FixtureIronwoodPaymentBackend(),
      ).prepare(
        ZcashSendPreparationRequest(
          network: zcash.ZcashNetwork.regtest,
          sessionGeneration: 1,
          // One note of 100000 zatoshis.
          state: _ironwoodFundedState(),
          pendingSends: zcash.IronwoodPendingSendState(),
          syncClient: SendClient(chainName: 'test'),
          scanExecutor: UnusedScanExecutor(),
          seedHex: seed.seedHex,
          payments: [
            ZcashSendPayment(
              recipient: address.saplingAddress!,
              amountZatoshis: 95000,
            ),
          ],
          targetHeight: 43,
          expiryHeight: 83,
          resolveSaplingProvingParameters: () =>
              fail('a send that is refused needs no Sapling parameters'),
          regtestNu63ActivationHeight: 40,
        ),
      ),
      throwsA(
        isA<zcash.IronwoodSelectionException>().having(
          (error) => error.refusal,
          'refusal',
          zcash.IronwoodSelectionRefusal.insufficientFunds,
        ),
      ),
    );
    expect(material.calls, 0);
  });

  test('a payment that waits for the Sapling parameters shows their '
      'download, and Cancel stops the wait', () async {
    final fetching = Completer<void>();
    final received = ValueNotifier<int?>(null);
    final wallet = await _wallet(
      SendClient(),
      RecordingSendService(),
      'sapling-parameters-progress',
      saplingParameterResolver: () {
        fetching.complete();
        received.value = 0;
        // A download that is not done before the user stops waiting.
        return Completer<zcash.SaplingProvingParameters>().future;
      },
      saplingReceived: received,
      spendable: 50000,
    );
    final seed = zcash.nativeMnemonicToSeed(
      'abandon abandon abandon abandon abandon abandon abandon abandon '
      'abandon abandon abandon about',
    );
    final address = await zcash.deriveAddress(
      seedHex: seed.seedHex,
      network: zcash.ZcashNetwork.mainnet,
    );

    final preparing = wallet.prepareSend(
      txData: TxData(
        recipients: [
          TxRecipient(
            address: address.saplingAddress!,
            amount: Amount(rawValue: BigInt.from(40000), fractionDigits: 8),
            isChange: false,
            addressType: AddressType.zcashSapling,
          ),
        ],
      ),
    );
    await fetching.future;
    expect(
      wallet.preparationProgress.value,
      'Downloading the Sapling parameters: 0 of 52 MB',
    );
    received.value = 26000000;
    expect(
      wallet.preparationProgress.value,
      'Downloading the Sapling parameters: 26 of 52 MB',
    );

    wallet.cancelPreparation();
    await expectLater(
      preparing,
      throwsA(isA<ZcashPreparationCancelledException>()),
    );
    expect(wallet.preparationProgress.value, isNull);
    // The download goes on, and shows nothing once no send waits for it.
    received.value = 39000000;
    expect(wallet.preparationProgress.value, isNull);
    await wallet.exit();
  });

  test('a download that a send reaches only once it has its heights is '
      'shown as well, and Cancel stops the wait', () async {
    final fetching = Completer<void>();
    final received = ValueNotifier<int?>(null);
    final wallet = await _wallet(
      SendClient(),
      ParameterResolvingSendService(),
      'sapling-parameters-in-send',
      saplingParameterResolver: () {
        fetching.complete();
        received.value = 13000000;
        return Completer<zcash.SaplingProvingParameters>().future;
      },
      saplingReceived: received,
      spendable: 50000,
    );
    final address = (await wallet.getCurrentReceivingAddress())!.value;

    final preparing = wallet.prepareSend(
      txData: TxData(
        recipients: [
          TxRecipient(
            address: address,
            amount: Amount(rawValue: BigInt.from(40000), fractionDigits: 8),
            isChange: false,
            addressType: AddressType.zcashUnified,
          ),
        ],
      ),
    );
    await fetching.future;
    expect(
      wallet.preparationProgress.value,
      'Downloading the Sapling parameters: 13 of 52 MB',
    );
    wallet.cancelPreparation();
    await expectLater(
      preparing,
      throwsA(isA<ZcashPreparationCancelledException>()),
    );
    expect(wallet.preparationProgress.value, isNull);
    await wallet.exit();
  });

  test('wallet surfaces a missing Sapling parameter source', () async {
    final wallet = await _wallet(
      SendClient(),
      ParameterResolvingSendService(),
      'sapling-parameters-required',
      saplingParameterResolver: () async {
        throw const ZcashSaplingParametersUnavailableException();
      },
    );
    final address = (await wallet.getCurrentReceivingAddress())!.value;

    await expectLater(
      wallet.prepareSend(
        txData: TxData(
          recipients: [
            TxRecipient(
              address: address,
              amount: Amount(rawValue: BigInt.from(40000), fractionDigits: 8),
              isChange: false,
              addressType: AddressType.zcashUnified,
            ),
          ],
        ),
      ),
      throwsA(isA<ZcashSaplingParametersUnavailableException>()),
    );
    await wallet.exit();
  });

  test('a wallet that was closed prepares a send once it is opened '
      'again', () async {
    final client = SendClient();
    final service = RecordingSendService();
    final wallet = await _wallet(client, service, 'reopened');
    final address = (await wallet.getCurrentReceivingAddress())!.value;
    final txData = TxData(
      recipients: [
        TxRecipient(
          address: address,
          amount: Amount(rawValue: BigInt.from(40000), fractionDigits: 8),
          isChange: false,
          addressType: AddressType.zcashUnified,
        ),
      ],
    );

    // Leaving the wallet's view closes it when it is not kept syncing. A
    // trade or an order paid from it later opens it again first.
    expect(wallet.isClosed, isFalse);
    await wallet.exit();
    expect(wallet.isClosed, isTrue);
    await expectLater(wallet.prepareSend(txData: txData), throwsStateError);
    expect(service.request, isNull);

    await wallet.init();
    expect(wallet.isClosed, isFalse);
    final prepared = await wallet.prepareSend(txData: txData);
    expect(prepared.txid, List.filled(32, '11').join());
    expect(service.request!.payments.single.amountZatoshis, 40000);
    await wallet.exit();
  });

  test(
    'confirmation refreshes chain state immediately before broadcast',
    () async {
      final client = SendClient();
      final service = RecordingSendService();
      final wallet = await _wallet(client, service, 'confirm-tip');
      final address = (await wallet.getCurrentReceivingAddress())!.value;
      final prepared = await wallet.prepareSend(
        txData: TxData(
          recipients: [
            TxRecipient(
              address: address,
              amount: Amount(rawValue: BigInt.from(40000), fractionDigits: 8),
              isChange: false,
              addressType: AddressType.zcashUnified,
            ),
          ],
        ),
      );
      final callsBeforeConfirmation = client.tipHeightCalls;
      client.failTip = true;

      await expectLater(
        wallet.confirmSend(txData: prepared),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('fresh chain tip unavailable'),
          ),
        ),
      );
      expect(client.tipHeightCalls, callsBeforeConfirmation + 1);
      expect(service.broadcastPrepared, isNull);
      expect(client.submitted, isEmpty);
      client.failTip = false;
      await wallet.cancelSend(txData: prepared);
      await wallet.exit();
    },
  );

  test(
    'confirmation refuses a node replacement during its final refresh',
    () async {
      final client = SendClient();
      final service = RecordingSendService();
      final wallet = await _wallet(client, service, 'confirm-node-race');
      final address = (await wallet.getCurrentReceivingAddress())!.value;
      final prepared = await wallet.prepareSend(
        txData: TxData(
          recipients: [
            TxRecipient(
              address: address,
              amount: Amount(rawValue: BigInt.from(40000), fractionDigits: 8),
              isChange: false,
              addressType: AddressType.zcashUnified,
            ),
          ],
        ),
      );
      final refreshEntered = Completer<void>();
      final releaseRefresh = Completer<void>();
      client.nextTipHeightEntered = refreshEntered;
      client.nextTipHeightGate = releaseRefresh.future;

      final confirmation = wallet.confirmSend(txData: prepared);
      await refreshEntered.future;
      await wallet.updateNode();
      releaseRefresh.complete();

      await expectLater(
        confirmation,
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('node changed after preparation'),
          ),
        ),
      );
      expect(service.broadcastPrepared, isNull);
      expect(client.submitted, isEmpty);
      await wallet.cancelSend(txData: prepared);
      await wallet.exit();
    },
  );

  test('a send cancelled while it is saved is released and not '
      'returned', () async {
    final client = SendClient();
    final service = _NotesHoldingSendService();
    final secrets = _PendingKeyReadHook();
    final wallet = await _wallet(
      client,
      service,
      'cancelled-while-saved',
      secureStorage: secrets,
    );
    final txData = TxData(
      recipients: [
        TxRecipient(
          address: (await wallet.getCurrentReceivingAddress())!.value,
          amount: Amount(rawValue: BigInt.from(40000), fractionDigits: 8),
          isChange: false,
          addressType: AddressType.zcashUnified,
        ),
      ],
    );
    // The save of the built send reads the file's key: Cancel comes then.
    service.whilePreparing = (_) async {
      secrets.onPendingKeyRead = () {
        secrets.onPendingKeyRead = null;
        wallet.cancelPreparation();
      };
    };
    await expectLater(
      wallet.prepareSend(txData: txData),
      throwsA(isA<ZcashPreparationCancelledException>()),
    );
    expect(secrets.onPendingKeyRead, isNull);
    // The send was saved with its notes, and the file holds them no more.
    expect(service.held, isNotNull);
    final metadata = zcash.deriveNativeAccountMetadata(
      seedHex: zcash
          .nativeMnemonicToSeed(
            'abandon abandon abandon abandon abandon abandon abandon abandon '
            'abandon abandon abandon about',
          )
          .seedHex,
      network: zcash.ZcashNetwork.mainnet,
    );
    final onFile = await ZcashEncryptedPendingSendStore(
      path: path.join(
        (await StackFileSystem.applicationRootDirectory()).path,
        'zcash',
        '${wallet.walletId}.pending',
      ),
      walletId: wallet.walletId,
      network: zcash.ZcashNetwork.mainnet.ffiLabel,
      accountFingerprint: metadata.fingerprint,
      secureStorage: secrets,
    ).load();
    expect(onFile.records, isEmpty);

    service.whilePreparing = null;
    service.holdNotes = false;
    final prepared = await wallet.prepareSend(txData: txData);
    await wallet.cancelSend(txData: prepared);
    await wallet.exit();
  });

  test('a send shows what it has read for witnesses, and one that is '
      'cancelled stops waiting for its refresh and holds no notes', () async {
    final client = SendClient();
    final service = RecordingSendService();
    final wallet = await _wallet(client, service, 'preparation-progress');
    final address = (await wallet.getCurrentReceivingAddress())!.value;
    final txData = TxData(
      recipients: [
        TxRecipient(
          address: address,
          amount: Amount(rawValue: BigInt.from(40000), fractionDigits: 8),
          isChange: false,
          addressType: AddressType.zcashUnified,
        ),
      ],
    );

    // Cancelled while its refresh waits for the node: the send gives up at
    // once, and the refresh goes on without it.
    final refreshEntered = Completer<void>();
    final releaseRefresh = Completer<void>();
    client.nextTipHeightEntered = refreshEntered;
    client.nextTipHeightGate = releaseRefresh.future;
    final waiting = wallet.prepareSend(txData: txData);
    await refreshEntered.future;
    wallet.cancelPreparation();
    await expectLater(
      waiting,
      throwsA(isA<ZcashPreparationCancelledException>()),
    );
    expect(service.request, isNull);
    releaseRefresh.complete();

    // Its reading is shown while it goes on, and a cancel stops it at the
    // next piece of blocks.
    final shown = <String?>[];
    void show() => shown.add(wallet.preparationProgress.value);
    wallet.preparationProgress.addListener(show);
    service.whilePreparing = (request) async {
      request.onWitnessProgress!(500, 2000);
      wallet.cancelPreparation();
      request.onWitnessProgress!(1000, 2000);
    };
    await expectLater(
      wallet.prepareSend(txData: txData),
      throwsA(isA<ZcashPreparationCancelledException>()),
    );
    expect(shown, ['Read 500 of 2000 blocks', null]);

    // Its proof is shown, and a cancel stops the wait for it at once: the
    // proof goes on and is thrown away, and the next send does not wait
    // for it.
    shown.clear();
    final proofStarted = Completer<void>();
    final finishProof = Completer<void>();
    var proofKept = false;
    service.whilePreparing = (request) async {
      await proving(request, () {
        proofStarted.complete();
        return finishProof.future;
      });
      proofKept = true;
    };
    final proved = wallet.prepareSend(txData: txData);
    await proofStarted.future;
    expect(wallet.preparationProgress.value, 'Proving the transaction');
    wallet.cancelPreparation();
    await expectLater(
      proved,
      throwsA(isA<ZcashPreparationCancelledException>()),
    );
    expect(shown, ['Proving the transaction', null]);

    // A send cancelled once the transaction is built is not kept either.
    service.whilePreparing = (_) async => wallet.cancelPreparation();
    await expectLater(
      wallet.prepareSend(txData: txData),
      throwsA(isA<ZcashPreparationCancelledException>()),
    );
    finishProof.complete();
    await pumpEventQueue();
    expect(proofKept, isFalse);

    // The next send is prepared as if none of them had been asked for.
    service.whilePreparing = null;
    final prepared = await wallet.prepareSend(txData: txData);
    expect(prepared.txid, isNotNull);
    await wallet.cancelSend(txData: prepared);
    wallet.preparationProgress.removeListener(show);
    await wallet.exit();
  });

  test('a send prepared while the node changes is refused at confirmation '
      'and submits nothing', () async {
    final client = SendClient();
    final service = RecordingSendService();
    final secrets = _MnemonicReadHook();
    final wallet = await _wallet(
      client,
      service,
      'prepare-node-change',
      secureStorage: secrets,
    );
    final address = (await wallet.getCurrentReceivingAddress())!.value;
    // The node changes as the mnemonic is read for the preparation.
    secrets.beforeMnemonicRead = () async {
      secrets.beforeMnemonicRead = null;
      await wallet.updateNode();
    };
    final prepared = await wallet.prepareSend(
      txData: TxData(
        recipients: [
          TxRecipient(
            address: address,
            amount: Amount(rawValue: BigInt.from(40000), fractionDigits: 8),
            isChange: false,
            addressType: AddressType.zcashUnified,
          ),
        ],
      ),
    );
    await expectLater(
      wallet.confirmSend(txData: prepared),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          contains('node changed after preparation'),
        ),
      ),
    );
    expect(service.broadcastPrepared, isNull);
    expect(client.submitted, isEmpty);
    await wallet.exit();
  });

  test('ordered repeated recipients are kept and a changed one is '
      'refused', () async {
    final client = SendClient();
    final service = RecordingSendService();
    final wallet = await _wallet(client, service, 'exact-batch-artifact');
    final address = (await wallet.getCurrentReceivingAddress())!.value;
    TxRecipient recipient(int zatoshis) => TxRecipient(
      address: address,
      amount: Amount(rawValue: BigInt.from(zatoshis), fractionDigits: 8),
      isChange: false,
      addressType: AddressType.zcashUnified,
    );
    // One memo cannot say which recipient it is for.
    await expectLater(
      wallet.prepareSend(
        txData: TxData(
          recipients: [recipient(40000), recipient(40000)],
          memo: 'for both',
        ),
      ),
      throwsArgumentError,
    );
    expect(service.request, isNull);

    final prepared = await wallet.prepareSend(
      txData: TxData(recipients: [recipient(40000), recipient(40000)]),
    );

    expect(service.request!.payments.map((p) => p.recipient), [
      address,
      address,
    ]);
    expect(service.request!.payments.map((p) => p.memo), [null, null]);

    final altered = prepared.copyWith(
      recipients: [prepared.recipients!.first, recipient(40001)],
    );
    await expectLater(
      wallet.confirmSend(txData: altered),
      throwsA(isA<ZcashSendNotSentException>()),
    );
    await wallet.confirmSend(txData: prepared);
    expect(client.submitted.single, Uint8List.fromList([0, 255, 32]));
    await wallet.exit();
  });

  test('the log of a payment to one recipient that the node refuses says '
      'what the node answered', () async {
    final client = RefusingSendClient()
      ..refuse = true
      ..refusal = 'bad-txns-orchard-duplicate-nullifier';
    final wallet = await _wallet(
      client,
      _WrappingSendService(),
      'refusal-logged',
    );
    final prepared = await wallet.prepareSend(
      txData: TxData(
        recipients: [
          TxRecipient(
            address: (await wallet.getCurrentReceivingAddress())!.value,
            amount: Amount(rawValue: BigInt.from(40000), fractionDigits: 8),
            isChange: false,
            addressType: AddressType.zcashUnified,
          ),
        ],
      ),
    );
    final logged = StringBuffer();
    await runZoned(
      () => expectLater(
        wallet.confirmSend(txData: prepared),
        throwsA(isA<zcash.IronwoodBroadcastException>()),
      ),
      zoneSpecification: ZoneSpecification(
        print: (self, parent, zone, line) => logged.writeln(line),
      ),
    );
    expect('$logged', contains('bad-txns-orchard-duplicate-nullifier'));
    await wallet.exit();
  });

  test('a ZIP 321 request with a memo is previewed with that memo', () async {
    final service = RecordingSendService();
    final wallet = await _wallet(SendClient(), service, 'zip321-memo');
    final address = (await wallet.getCurrentReceivingAddress())!.value;

    final prepared = await wallet.prepareSend(
      txData: TxData(
        recipients: [
          TxRecipient(
            address: 'zcash:$address?memo=aGk',
            amount: Amount(rawValue: BigInt.from(40000), fractionDigits: 8),
            isChange: false,
            addressType: AddressType.zcashUnified,
          ),
        ],
      ),
    );

    expect(service.request!.payments.single.memo, [0x68, 0x69]);
    expect(prepared.memo, 'hi');
    await wallet.cancelSend(txData: prepared);
    await wallet.exit();
  });

  test('confirmation refuses a memo other than the one prepared', () async {
    final service = RecordingSendService();
    final wallet = await _wallet(SendClient(), service, 'memo-mismatch');
    final address = (await wallet.getCurrentReceivingAddress())!.value;
    final prepared = await wallet.prepareSend(
      txData: TxData(
        recipients: [
          TxRecipient(
            address: address,
            amount: Amount(rawValue: BigInt.from(40000), fractionDigits: 8),
            isChange: false,
            addressType: AddressType.zcashUnified,
          ),
        ],
        memo: 'hi',
      ),
    );

    await expectLater(
      wallet.confirmSend(txData: prepared.copyWith(memo: 'other')),
      throwsA(isA<ZcashSendNotSentException>()),
    );
    expect(service.broadcastPrepared, isNull);
    await wallet.cancelSend(txData: prepared);
    await wallet.exit();
  });

  test(
    'confirmation refuses any replacement of prepared transaction bytes',
    () async {
      final service = RecordingSendService();
      final wallet = await _wallet(SendClient(), service, 'mismatch');
      final address = (await wallet.getCurrentReceivingAddress())!.value;
      final prepared = await wallet.prepareSend(
        txData: TxData(
          recipients: [
            TxRecipient(
              address: address,
              amount: Amount(rawValue: BigInt.from(40000), fractionDigits: 8),
              isChange: false,
              addressType: AddressType.zcashUnified,
            ),
          ],
        ),
      );

      await expectLater(
        wallet.confirmSend(txData: prepared.copyWith(raw: 'ff')),
        throwsA(isA<ZcashSendNotSentException>()),
      );
      await expectLater(
        wallet.confirmSend(
          txData: prepared.copyWith(
            recipients: [
              prepared.recipients!.single.copyWith(
                address: 'u1review-tampered',
              ),
            ],
          ),
        ),
        throwsA(isA<ZcashSendNotSentException>()),
      );
      expect(service.broadcastPrepared, isNull);
      await wallet.cancelSend(txData: prepared);
      await wallet.exit();
    },
  );

  test(
    'production routing refuses memo bytes for actual transparent output',
    () async {
      const phrase =
          'abandon abandon abandon abandon abandon abandon abandon abandon '
          'abandon abandon abandon about';
      final seed = zcash.nativeMnemonicToSeed(phrase);
      final address = await zcash.deriveAddress(
        seedHex: seed.seedHex,
        network: zcash.ZcashNetwork.mainnet,
      );
      final state = zcash.ZcashWalletSyncState.atBirthday(
        cursor: zcash.ZcashLightwalletdSyncCursor.origin(height: 1),
        network: zcash.ZcashAddressNetwork.mainnet,
        accountFingerprint: 'fixture-account',
      );

      await expectLater(
        const ZcashProductionWalletSendService().prepare(
          ZcashSendPreparationRequest(
            network: zcash.ZcashNetwork.mainnet,
            sessionGeneration: 1,
            state: state,
            pendingSends: zcash.IronwoodPendingSendState(),
            syncClient: SendClient(),
            scanExecutor: UnusedScanExecutor(),
            seedHex: seed.seedHex,
            payments: [
              ZcashSendPayment(
                recipient: address.transparentAddress!,
                amountZatoshis: 40000,
                memo: Uint8List.fromList([0, 255, 1]),
              ),
            ],
            targetHeight: 43,
            expiryHeight: 83,
            resolveSaplingProvingParameters: () =>
                throw StateError('must not resolve proving parameters'),
          ),
        ),
        throwsA(
          isA<zcash.ProposalRoutingException>().having(
            (e) => e.refusal,
            'refusal',
            zcash.ProposalRoutingRefusal.transparentMemo,
          ),
        ),
      );
    },
  );

  test('a wallet without Ironwood notes reports insufficient funds for a '
      'transparent payment', () async {
    const phrase =
        'abandon abandon abandon abandon abandon abandon abandon abandon '
        'abandon abandon abandon about';
    final seed = zcash.nativeMnemonicToSeed(phrase);
    final address = await zcash.deriveAddress(
      seedHex: seed.seedHex,
      network: zcash.ZcashNetwork.mainnet,
    );
    final state = zcash.ZcashWalletSyncState.atBirthday(
      cursor: zcash.ZcashLightwalletdSyncCursor.origin(height: 1),
      network: zcash.ZcashAddressNetwork.mainnet,
      accountFingerprint: 'fixture-account',
    );

    await expectLater(
      const ZcashProductionWalletSendService().prepare(
        ZcashSendPreparationRequest(
          network: zcash.ZcashNetwork.mainnet,
          sessionGeneration: 1,
          state: state,
          pendingSends: zcash.IronwoodPendingSendState(),
          syncClient: SendClient(),
          scanExecutor: UnusedScanExecutor(),
          seedHex: seed.seedHex,
          payments: [
            ZcashSendPayment(
              recipient: address.transparentAddress!,
              amountZatoshis: 40000,
            ),
          ],
          targetHeight: 43,
          expiryHeight: 83,
          resolveSaplingProvingParameters: () =>
              fail('a transparent payment needs no Sapling parameters'),
        ),
      ),
      throwsA(
        isA<zcash.IronwoodSelectionException>().having(
          (error) => error.refusal,
          'refusal',
          zcash.IronwoodSelectionRefusal.insufficientFunds,
        ),
      ),
    );
  });

  test('production prepares and durably reserves Ironwood payments to every '
      'ordinary destination pool', () async {
    const phrase =
        'abandon abandon abandon abandon abandon abandon abandon abandon '
        'abandon abandon abandon about';
    final seed = zcash.nativeMnemonicToSeed(phrase);
    final address = await zcash.deriveAddress(
      seedHex: seed.seedHex,
      network: zcash.ZcashNetwork.regtest,
    );
    final parameterRoot = await Directory.systemTemp.createTemp(
      'stack_zcash_routed_params_',
    );
    addTearDown(() => parameterRoot.delete(recursive: true));
    final spendBytes = [1, 2, 3];
    final outputBytes = [4, 5, 6];
    final manifest = zcash.SaplingParameterManifest(
      version: 'fixture-v1',
      spend: zcash.SaplingParameterArtifact(
        fileName: 'spend.params',
        expectedBytes: spendBytes.length,
        sha256Hex: sha256.convert(spendBytes).toString(),
      ),
      output: zcash.SaplingParameterArtifact(
        fileName: 'output.params',
        expectedBytes: outputBytes.length,
        sha256Hex: sha256.convert(outputBytes).toString(),
      ),
    );
    final parameters =
        await zcash.SaplingProvingParameterCache(
          cacheRoot: parameterRoot,
          manifest: manifest,
        ).resolve(
          source: FixtureParameterSource({
            manifest.spend.fileName: spendBytes,
            manifest.output.fileName: outputBytes,
          }),
        );
    var provingParameterResolutions = 0;

    for (final destination in [
      (
        address: address.ua,
        pool: zcash.ProposalOutputPool.ironwood,
        pendingPool: zcash.IronwoodDestinationPool.ironwood,
      ),
      (
        address: address.saplingAddress!,
        pool: zcash.ProposalOutputPool.sapling,
        pendingPool: zcash.IronwoodDestinationPool.sapling,
      ),
      (
        address: address.transparentAddress!,
        pool: zcash.ProposalOutputPool.transparent,
        pendingPool: zcash.IronwoodDestinationPool.transparent,
      ),
    ]) {
      final state = _ironwoodFundedState();
      final pending = zcash.IronwoodPendingSendState();
      final backend = FixtureIronwoodPaymentBackend();
      final prepared =
          await ZcashProductionWalletSendService(
            spendMaterialProvider: FixtureSpendMaterialProvider(),
            ironwoodPaymentBackend: backend,
          ).prepare(
            ZcashSendPreparationRequest(
              network: zcash.ZcashNetwork.regtest,
              sessionGeneration: 1,
              state: state,
              pendingSends: pending,
              syncClient: SendClient(chainName: 'test'),
              scanExecutor: UnusedScanExecutor(),
              seedHex: seed.seedHex,
              payments: [
                ZcashSendPayment(
                  recipient: destination.address,
                  amountZatoshis: 40000,
                ),
              ],
              targetHeight: 43,
              expiryHeight: 83,
              resolveSaplingProvingParameters: () async {
                provingParameterResolutions++;
                return parameters;
              },
              regtestNu63ActivationHeight: 40,
            ),
          );

      expect(prepared, isA<ZcashPreparedIronwoodSend>());
      expect(prepared.actualOutputPool, destination.pool);
      expect(prepared.encodedRecipient, destination.address);
      expect(pending.records, hasLength(1));
      expect(pending.records.single.recipient, destination.address);
      expect(
        pending.records.single.actualDestinationPool,
        destination.pendingPool,
      );
      expect(pending.records.single.amountZatoshis, 40000);
      expect(pending.records.single.feeZatoshis, 10000);
      final build = backend.builds.single;
      expect(
        build.provingParameters != null,
        destination.pool == zcash.ProposalOutputPool.sapling,
      );
      if (destination.pool == zcash.ProposalOutputPool.ironwood) {
        expect(build.outputs, isEmpty);
        expect(build.ironwoodOutput.address, destination.address);
      } else {
        expect(build.outputs.single.address, destination.address);
        // The change, to the wallet's internal address.
        expect(build.ironwoodOutput.isInternal, isTrue);
        expect(build.ironwoodOutput.address, isNull);
      }
    }

    expect(provingParameterResolutions, 1);
  });

  test('a send of everything pays what the notes hold less its fee, to '
      'each pool', () async {
    const phrase =
        'abandon abandon abandon abandon abandon abandon abandon abandon '
        'abandon abandon abandon about';
    final seed = zcash.nativeMnemonicToSeed(phrase);
    final address = await zcash.deriveAddress(
      seedHex: seed.seedHex,
      network: zcash.ZcashNetwork.regtest,
    );
    Future<
      ({
        ZcashPreparedWalletSend prepared,
        zcash.IronwoodPaymentNativeRequest build,
        zcash.IronwoodPendingSendState pending,
      })
    >
    sendAll(
      String recipient,
      List<int> notes, {
      int? asked,
      int maxSpendNotes = 50,
    }) async {
      final pending = zcash.IronwoodPendingSendState();
      final backend = FixtureIronwoodPaymentBackend(zip317: true);
      final prepared =
          await ZcashProductionWalletSendService(
            maxSpendNotes: maxSpendNotes,
            spendMaterialProvider: FixtureSpendMaterialProvider(),
            ironwoodPaymentBackend: backend,
          ).prepare(
            ZcashSendPreparationRequest(
              network: zcash.ZcashNetwork.regtest,
              sessionGeneration: 1,
              state: _ironwoodFundedState(values: notes),
              pendingSends: pending,
              syncClient: SendClient(chainName: 'test'),
              scanExecutor: UnusedScanExecutor(),
              seedHex: seed.seedHex,
              payments: [
                ZcashSendPayment(
                  recipient: recipient,
                  // What the form asked for, the balance: replaced.
                  amountZatoshis:
                      asked ?? notes.fold(0, (sum, note) => sum + note),
                ),
              ],
              targetHeight: 43,
              expiryHeight: 83,
              resolveSaplingProvingParameters: _fixtureSaplingParameters,
              sendAll: true,
              regtestNu63ActivationHeight: 40,
            ),
          );
      return (
        prepared: prepared,
        build: backend.builds.single,
        pending: pending,
      );
    }

    // Three notes are three actions. The fourth holds less than the 5000
    // zatoshis it would cost to spend, and stays.
    const notes = [100000, 30000, 20000, 4000];
    for (final (recipient, fee) in [
      (address.ua, 15000),
      (address.transparentAddress!, 20000),
      (address.saplingAddress!, 25000),
    ]) {
      final sent = await sendAll(recipient, notes);
      expect(sent.prepared.feeZatoshis, fee);
      expect(sent.prepared.amountZatoshis, 150000 - fee);
      expect(sent.prepared.changeZatoshis, 0);
      expect(sent.prepared.encodedRecipient, recipient);
      expect(sent.build.ironwoodSpends, hasLength(3));
      expect(sent.pending.records.single.selectedNullifiers, hasLength(3));
      if (recipient == address.ua) {
        expect(sent.build.ironwoodOutput.valueZatoshis, 135000);
        expect(sent.build.ironwoodChangeZatoshis, isNull);
      } else {
        // Nothing is left to shield.
        expect(sent.build.outputs.single.valueZatoshis, 150000 - fee);
        expect(sent.build.ironwoodOutput.valueZatoshis, 0);
      }
    }

    // Two actions are the minimum, so a second note costs nothing to spend,
    // however small.
    final two = await sendAll(address.ua, [100000, 300]);
    expect(two.prepared.feeZatoshis, 10000);
    expect(two.prepared.amountZatoshis, 90300);
    expect(two.build.ironwoodSpends, hasLength(2));

    await expectLater(
      sendAll(address.transparentAddress!, [15000]),
      throwsA(
        isA<zcash.IronwoodSelectionException>().having(
          (error) => error.refusal,
          'refusal',
          zcash.IronwoodSelectionRefusal.insufficientFunds,
        ),
      ),
    );

    // The balance the form took the amount from was out of date. With more
    // free by now, the payment is of what was asked, and no more.
    final more = await sendAll(address.ua, [100000, 30000], asked: 100000);
    expect(more.prepared.amountZatoshis, 100000);
    expect(more.prepared.changeZatoshis, 30000 - more.prepared.feeZatoshis);
    // With less free, it is refused, and not paid short.
    await expectLater(
      sendAll(address.ua, [100000, 30000], asked: 200000),
      throwsA(
        isA<zcash.IronwoodSelectionException>().having(
          (error) => error.refusal,
          'refusal',
          zcash.IronwoodSelectionRefusal.insufficientFunds,
        ),
      ),
    );

    // Funds in more notes than one transaction spends cannot all be sent
    // at once. It is refused with what can be, and not paid short.
    const many = [50000, 40000, 30000, 20000, 10000];
    await expectLater(
      sendAll(address.ua, many, maxSpendNotes: 3),
      throwsA(
        isA<ZcashTooManyNotesException>()
            .having((error) => error.notes, 'notes', 5)
            .having((error) => error.maximum, 'maximum', 3)
            .having((error) => error.sendableZatoshis, 'sendable', 105000)
            .having(
              (error) => '$error',
              'what the user is told',
              'The funds of this wallet are in 5 notes, and one transaction '
                  'spends 3 at most. Send 105000 zatoshis first, which is '
                  'what the 3 largest hold after the fee, and then the rest.',
            )
            .having(
              (error) => error.describe('0.00105 TAZ'),
              'with the amount as the views format it',
              contains('Send 0.00105 TAZ first'),
            ),
      ),
    );
    // Notes that a send of everything leaves are not counted: with them,
    // three notes are worth spending, and one transaction spends them.
    final withDust = await sendAll(address.ua, [
      50000,
      40000,
      30000,
      5000,
      4000,
    ], maxSpendNotes: 3);
    expect(withDust.prepared.amountZatoshis, 105000);
    expect(withDust.build.ironwoodSpends, hasLength(3));
    // Four of them are too many for it, and what it can send is a send of
    // the three largest.
    await expectLater(
      sendAll(address.ua, [
        50000,
        40000,
        30000,
        20000,
        5000,
        4000,
      ], maxSpendNotes: 3),
      throwsA(
        isA<ZcashTooManyNotesException>()
            .having((error) => error.notes, 'notes', 4)
            .having((error) => error.sendableZatoshis, 'sendable', 105000),
      ),
    );
    // That amount is a send of the three largest, with nothing left of them.
    final first = await sendAll(
      address.ua,
      many,
      asked: 105000,
      maxSpendNotes: 3,
    );
    expect(first.prepared.amountZatoshis, 105000);
    expect(first.prepared.feeZatoshis, 15000);
    expect(first.prepared.changeZatoshis, 0);
    expect(first.build.ironwoodSpends, hasLength(3));

    // An amount the wallet holds, in more notes than one transaction spends,
    // is refused with what can be sent, and not as funds that are short. So
    // is one the largest notes hold, but not with the fee of spending them.
    for (final asked in [120000, 108000]) {
      await expectLater(
        sendAll(address.ua, many, asked: asked, maxSpendNotes: 3),
        throwsA(
          isA<ZcashTooManyNotesException>()
              .having((error) => error.notes, 'notes', 5)
              .having((error) => error.maximum, 'maximum', 3)
              .having((error) => error.sendableZatoshis, 'sendable', 105000),
        ),
      );
    }
    // One the notes do not hold with the fee of spending them all is short.
    await expectLater(
      sendAll(address.ua, many, asked: 130000, maxSpendNotes: 3),
      throwsA(
        isA<zcash.IronwoodSelectionException>().having(
          (error) => error.refusal,
          'refusal',
          zcash.IronwoodSelectionRefusal.insufficientFunds,
        ),
      ),
    );
  });

  test('a batch the largest notes cannot pay, in notes the wallet holds, '
      'is refused with what one transaction can send', () async {
    const phrase =
        'abandon abandon abandon abandon abandon abandon abandon abandon '
        'abandon abandon abandon about';
    final seed = zcash.nativeMnemonicToSeed(phrase);
    final address = await zcash.deriveAddress(
      seedHex: seed.seedHex,
      network: zcash.ZcashNetwork.regtest,
    );
    Future<ZcashPreparedWalletSend> batch(int each) =>
        ZcashProductionWalletSendService(
          maxSpendNotes: 3,
          spendMaterialProvider: FixtureSpendMaterialProvider(),
          ironwoodPaymentBackend: FixtureIronwoodPaymentBackend(zip317: true),
        ).prepare(
          ZcashSendPreparationRequest(
            network: zcash.ZcashNetwork.regtest,
            sessionGeneration: 1,
            state: _ironwoodFundedState(
              values: [100000, 100000, 100000, 100000, 100000],
            ),
            pendingSends: zcash.IronwoodPendingSendState(),
            syncClient: SendClient(chainName: 'test'),
            scanExecutor: UnusedScanExecutor(),
            seedHex: seed.seedHex,
            payments: [
              ZcashSendPayment(
                recipient: address.transparentAddress!,
                amountZatoshis: each,
              ),
              ZcashSendPayment(recipient: address.ua, amountZatoshis: each),
            ],
            targetHeight: 43,
            expiryHeight: 83,
            resolveSaplingProvingParameters: _fixtureSaplingParameters,
            regtestNu63ActivationHeight: 40,
          ),
        );

    // The three largest notes hold 300000, and paying a transparent and an
    // Ironwood recipient from them costs four actions: 280000 is left. The
    // five notes would pay it.
    await expectLater(
      batch(150000),
      throwsA(
        isA<ZcashTooManyNotesException>()
            .having((error) => error.notes, 'notes', 5)
            .having((error) => error.maximum, 'maximum', 3)
            .having((error) => error.sendableZatoshis, 'sendable', 280000)
            .having(
              (error) => '$error',
              'what the user is told',
              'The funds of this wallet are in 5 notes, and one transaction '
                  'spends 3 at most, which hold 280000 zatoshis after the '
                  'fee. Pay these recipients in separate sends.',
            ),
      ),
    );
    // More than the five notes hold is short.
    await expectLater(
      batch(250000),
      throwsA(isA<zcash.IronwoodSelectionException>()),
    );
  });

  test('the fee of a payment counts an action for each recipient', () {
    const transparent = zcash.ProposalOutputPool.transparent;
    const sapling = zcash.ProposalOutputPool.sapling;
    const ironwood = zcash.ProposalOutputPool.ironwood;
    int fee(int notes, List<zcash.ProposalOutputPool> pools) =>
        ZcashProductionWalletSendService.paymentFee(notes, pools);
    // Two Ironwood actions, for the notes and the change, and one for each
    // transparent recipient.
    expect(fee(2, [transparent, transparent]), 20000);
    // The change and two recipients in Ironwood.
    expect(fee(2, [ironwood, ironwood]), 15000);
    expect(fee(1, [ironwood]), 10000);
    // Sapling recipients come in a bundle of two outputs at least.
    expect(fee(1, [sapling]), 20000);
    expect(fee(1, [sapling, sapling, sapling]), 25000);
    // A send of everything has no change.
    for (final pool in [transparent, sapling, ironwood]) {
      expect(
        ZcashProductionWalletSendService.paymentFee(3, [pool], change: false),
        ZcashProductionWalletSendService.sendAllFee(3, pool),
      );
    }
  });

  test('a payment of the whole spendable balance is a send of '
      'everything', () async {
    final service = RecordingSendService();
    final wallet = await _wallet(SendClient(), service, 'send-all');
    final address = (await wallet.getCurrentReceivingAddress())!.value;
    Amount zatoshis(int value) =>
        Amount(rawValue: BigInt.from(value), fractionDigits: 8);
    await wallet.info.updateBalance(
      newBalance: Balance(
        total: zatoshis(90000),
        spendable: zatoshis(70000),
        blockedTotal: zatoshis(0),
        pendingSpendable: zatoshis(20000),
      ),
      isar: MainDB.instance.isar,
    );
    Future<bool> preparedAsSendAll(List<int> amounts) async {
      await wallet.prepareSend(
        txData: TxData(
          recipients: [
            for (final amount in amounts)
              TxRecipient(
                address: address,
                amount: zatoshis(amount),
                isChange: false,
                addressType: AddressType.zcashUnified,
              ),
          ],
        ),
      );
      return service.request!.sendAll;
    }

    expect(await preparedAsSendAll([70000]), isTrue);
    expect(await preparedAsSendAll([69999]), isFalse);
    // The total, which counts funds that cannot be spent yet, is not it.
    expect(await preparedAsSendAll([90000]), isFalse);
    expect(await preparedAsSendAll([35000, 35000]), isFalse);
    await wallet.exit();
  });

  test('a payment of a set amount that would pay less is refused, and what '
      'it prepared is released', () async {
    final client = SendClient();
    final service = RecordingSendService();
    final wallet = await _wallet(client, service, 'pays-exactly');
    final address = (await wallet.getCurrentReceivingAddress())!.value;
    Amount zatoshis(int value) =>
        Amount(rawValue: BigInt.from(value), fractionDigits: 8);
    TxData payment(int value) => TxData(
      recipients: [
        TxRecipient(
          address: address,
          amount: zatoshis(value),
          isChange: false,
          addressType: AddressType.zcashUnified,
        ),
      ],
    );

    // The fixture's send pays 40000 zatoshis, whatever was asked.
    final exact = await wallet.prepareSend(txData: payment(40000));
    await wallet.checkPaysExactly(exact, zatoshis(40000));

    final short = await wallet.prepareSend(txData: payment(50000));
    await expectLater(
      wallet.checkPaysExactly(short, zatoshis(50000)),
      throwsA(
        isA<ZcashAmountShortException>().having(
          (error) => '$error',
          'what the user is told',
          contains('leaves nothing for the fee'),
        ),
      ),
    );
    // It can no longer be sent.
    await expectLater(
      wallet.confirmSend(txData: short),
      throwsA(isA<ZcashSendNotSentException>()),
    );
    expect(client.submitted, isEmpty);
    await wallet.exit();
  });

  test('routed payment broadcast preserves restart, rejection, and '
      'indeterminate reservation semantics', () async {
    final acknowledged = await _prepareTransparentIronwoodPayment();
    final restored = zcash.IronwoodPendingSendState.fromJson(
      acknowledged.pending.toJson(),
    );
    var persisted = 0;
    await acknowledged.service.broadcast(
      prepared: acknowledged.prepared,
      pendingSends: restored,
      chainHeight: 43,
      persist: () async {
        persisted++;
      },
      submit: (_) async =>
          const ZcashSubmissionAcknowledgement(errorCode: 0, errorMessage: ''),
    );
    expect(persisted, 1);
    expect(
      restored.records.single.broadcastState,
      zcash.IronwoodPendingBroadcastState.acknowledged,
    );

    final rejected = await _prepareTransparentIronwoodPayment();
    await expectLater(
      rejected.service.broadcast(
        prepared: rejected.prepared,
        pendingSends: rejected.pending,
        chainHeight: 43,
        persist: () async {},
        submit: (_) async => throw const ZcashBroadcastRejectedException(
          errorCode: -26,
          message: 'consensus rejected',
        ),
      ),
      throwsA(
        isA<zcash.IronwoodBroadcastException>().having(
          (error) => error.refusal,
          'refusal',
          zcash.IronwoodBroadcastRefusal.rejected,
        ),
      ),
    );
    expect(rejected.pending.records, isEmpty);

    final indeterminate = await _prepareTransparentIronwoodPayment();
    await expectLater(
      indeterminate.service.broadcast(
        prepared: indeterminate.prepared,
        pendingSends: indeterminate.pending,
        chainHeight: 43,
        persist: () async {},
        submit: (_) async => throw StateError('connection closed'),
      ),
      throwsA(
        isA<zcash.IronwoodBroadcastException>().having(
          (error) => error.refusal,
          'refusal',
          zcash.IronwoodBroadcastRefusal.undetermined,
        ),
      ),
    );
    expect(
      indeterminate.pending.records.single.broadcastState,
      zcash.IronwoodPendingBroadcastState.indeterminate,
    );
  });

  test(
    'a send anchors below the tip and spends only notes that deep',
    () async {
      // The tip is block 42 and the anchor three blocks below it.
      final provider = FixtureSpendMaterialProvider();
      await _prepareTransparentIronwoodPayment(provider: provider);
      expect(provider.anchors, [39]);

      // A note in block 40 is not in the tree of block 39.
      await expectLater(
        _prepareTransparentIronwoodPayment(provider: provider, noteHeight: 40),
        throwsA(
          isA<zcash.IronwoodSelectionException>().having(
            (e) => e.refusal,
            'refusal',
            zcash.IronwoodSelectionRefusal.insufficientFunds,
          ),
        ),
      );
      expect(provider.anchors, [39]);
    },
  );

  test('a node that refuses a resubmitted send does not free its '
      'notes', () async {
    // A refusal that does not say the node has it, as one over the notes
    // the first submission spent.
    const refusal = ZcashBroadcastRejectedException(
      errorCode: -26,
      message: 'bad-txns-nullifier-spent',
    );
    Future<void> submit(
      ZcashWalletSendService service,
      ZcashPreparedWalletSend prepared,
      zcash.IronwoodPendingSendState pending,
      Object error,
    ) => service.broadcast(
      prepared: prepared,
      pendingSends: pending,
      chainHeight: 43,
      persist: () async {},
      submit: (_) async => throw error,
    );

    final single = await _prepareTransparentIronwoodPayment();
    final batch = await _prepareMultiIronwoodPayment();
    for (final (service, prepared, pending) in [
      (single.service, single.prepared, single.pending),
      (const ZcashProductionWalletSendService(), batch.prepared, batch.pending),
    ]) {
      // The first submission ends without an answer: the node may have it.
      await expectLater(
        submit(service, prepared, pending, StateError('connection closed')),
        throwsA(anything),
      );
      expect(
        pending.records.single.broadcastState,
        zcash.IronwoodPendingBroadcastState.indeterminate,
      );

      // A node that has the transaction refuses the copy. Freeing the notes
      // on that answer would let a second payment be built.
      await expectLater(
        submit(service, prepared, pending, refusal),
        throwsA(anything),
      );
      expect(
        pending.records.single.broadcastState,
        zcash.IronwoodPendingBroadcastState.indeterminate,
      );
      expect(pending.reservedNullifiersAt(43), isNotEmpty);

      // One that says it has it answers for the first submission.
      await submit(
        service,
        prepared,
        pending,
        const ZcashBroadcastRejectedException(
          errorCode: -27,
          message: 'transaction already in block chain',
        ),
      );
      expect(
        pending.records.single.broadcastState,
        zcash.IronwoodPendingBroadcastState.acknowledged,
      );
      expect(pending.reservedNullifiersAt(43), isNotEmpty);
    }

    // The refusal of a first submission does free them.
    final refused = await _prepareMultiIronwoodPayment();
    await expectLater(
      submit(
        const ZcashProductionWalletSendService(),
        refused.prepared,
        refused.pending,
        refusal,
      ),
      throwsA(isA<ZcashBroadcastRejectedException>()),
    );
    expect(refused.pending.records, isEmpty);
  });

  test('a send that never left the wallet frees its notes', () async {
    const notSubmitted = ZcashNotSubmittedException(
      'The Zcash node changed after preparation; prepare again',
    );
    // The wallet refuses at the moment of submission, or the record of the
    // submission cannot be stored before it.
    for (final recordFails in [false, true]) {
      final single = await _prepareTransparentIronwoodPayment();
      final batch = await _prepareMultiIronwoodPayment();
      for (final (service, prepared, pending) in [
        (single.service, single.prepared, single.pending),
        (
          const ZcashProductionWalletSendService(),
          batch.prepared,
          batch.pending,
        ),
      ]) {
        var submissions = 0;
        await expectLater(
          service.broadcast(
            prepared: prepared,
            pendingSends: pending,
            chainHeight: 43,
            persist: () async {
              if (recordFails) throw StateError('disk full');
            },
            submit: (_) async {
              submissions++;
              throw notSubmitted;
            },
          ),
          throwsA(
            isA<ZcashNotSubmittedException>().having(
              (error) => error.message,
              'message',
              contains(recordFails ? 'disk full' : 'node changed'),
            ),
          ),
        );
        expect(submissions, recordFails ? 0 : 1);
        expect(pending.records, isEmpty);
        expect(pending.reservedNullifiersAt(43), isEmpty);
      }
    }

    // After a submission without an answer the node may have the send, so
    // a later refusal by the wallet does not free its notes.
    final single = await _prepareTransparentIronwoodPayment();
    final batch = await _prepareMultiIronwoodPayment();
    for (final (service, prepared, pending) in [
      (single.service, single.prepared, single.pending),
      (const ZcashProductionWalletSendService(), batch.prepared, batch.pending),
    ]) {
      for (final Object error in [
        StateError('connection closed'),
        notSubmitted,
      ]) {
        await expectLater(
          service.broadcast(
            prepared: prepared,
            pendingSends: pending,
            chainHeight: 43,
            persist: () async {},
            submit: (_) async => throw error,
          ),
          throwsA(anything),
        );
        expect(
          pending.records.single.broadcastState,
          zcash.IronwoodPendingBroadcastState.indeterminate,
        );
      }
      expect(pending.reservedNullifiersAt(43), isNotEmpty);
    }
  });

  test(
    'confirmed history omits plaintext shielded recipients and memos',
    () async {
      final fixture = await _prepareMultiIronwoodPayment();
      final record = fixture.pending.records.single;
      final state = fixture.state;
      state.ironwood.apply(
        zcash.ZcashScanResult(
          scannedBlocks: 3,
          discoveredNotes: 0,
          totalValue: 0,
          notes: const [],
          spends: [
            zcash.ZcashObservedSpend(
              height: 43,
              tx: zcash.reverseTxidByteOrder(record.txid),
              pool: 'ironwood',
              nullifier: 'bb' * 32,
              index: 0,
            ),
          ],
          scannedHeightRange: const zcash.CompactBlockScanRange(
            start: 41,
            end: 43,
          ),
          ironwoodAnchor: 'dd' * 32,
        ),
        accountFingerprint: state.accountFingerprint,
      );

      final history = const ZcashStackStateMapper(walletId: 'history-wallet')
          .transactions(state.history(), pendingSends: fixture.pending);
      final transaction = history.singleWhere(
        (transaction) => transaction.txid == record.txid,
      );
      final external = transaction.outputs.where(
        (output) => !output.walletOwns,
      );
      expect(external, hasLength(1));
      expect(external.single.addresses, isEmpty);
      expect(external.single.value, BigInt.from(40000));
      final metadata =
          jsonDecode(transaction.otherData!) as Map<String, dynamic>;
      expect(metadata, isNot(contains('zcashPaymentOutputs')));
    },
  );

  test('pending sends that do not load stop every refresh and send until a '
      'rescan sets them aside', () async {
    final wallet = await _wallet(
      SendClient(),
      RecordingSendService(),
      'unreadable-pending',
    );
    final txData = TxData(
      recipients: [
        TxRecipient(
          address: (await wallet.getCurrentReceivingAddress())!.value,
          amount: Amount(rawValue: BigInt.from(40000), fractionDigits: 8),
          isChange: false,
          addressType: AddressType.zcashUnified,
        ),
      ],
    );
    await wallet.cancelSend(txData: await wallet.prepareSend(txData: txData));
    final file = File(
      path.join(
        (await StackFileSystem.applicationRootDirectory()).path,
        'zcash',
        '${wallet.walletId}.pending',
      ),
    );
    const corrupt = '{"version": 1, "ciphertext": "AAAA"}';
    file.writeAsStringSync(corrupt);

    await expectLater(
      wallet.updateTransactions(),
      throwsA(
        isA<ZcashStatePersistenceException>().having(
          (error) => error.message,
          'message',
          endsWith('A rescan of the wallet sets the file aside'),
        ),
      ),
    );
    await expectLater(
      wallet.prepareSend(txData: txData),
      throwsA(isA<ZcashStatePersistenceException>()),
    );

    await wallet.recover(isRescan: true);
    await wallet.refresh();
    // Kept as it was, and an empty file in its place.
    expect(File('${file.path}.unreadable').readAsStringSync(), corrupt);
    await wallet.updateTransactions();
    await wallet.cancelSend(txData: await wallet.prepareSend(txData: txData));
    expect(file.readAsStringSync(), isNot(corrupt));
    await wallet.exit();
  });

  for (final (scenario, name) in [
    (
      'left prepared',
      'a new send frees the notes of one that was only prepared before a '
          'restart',
    ),
    (
      'left submitting',
      'a new send keeps the notes of one that was being submitted before a '
          'restart, and a refresh submits it again',
    ),
    (
      'left submitting, node has it',
      'a send that was being submitted before a restart is not handed to '
          'the node again once the node says it has it',
    ),
    (
      'no answer',
      'a send the node gave no answer to is reported as that, and a refresh '
          'submits it again once it is no longer the prepared one',
    ),
    (
      'no answer, confirmed again',
      'a send the node gave no answer to is sent when it is confirmed again '
          'and the node says it has it, also when what it answered was not '
          'saved',
    ),
    (
      'no answer, node changed',
      'a send the node gave no answer to, confirmed again after the node '
          'changed, is still told as one that may have been sent, and once '
          'a node took it as sent',
    ),
    (
      'answer not saved',
      'a send the node took is sent when what the node answered cannot be '
          'saved, and a refresh hands it to the node again',
    ),
    (
      'no answer, then no sync or a refusal',
      'a send the node gave no answer to, confirmed again while the node '
          'cannot be synced with or refuses the copy, is still told as one '
          'that may have been sent',
    ),
    (
      'taken, then expired',
      'a send the node took that expired before a block held it, confirmed '
          'again after the node changed, is told as not sent',
    ),
    (
      'no answer, node changed during the sync',
      'a send the node gave no answer to, confirmed again while Tor or the '
          'node changes during the sync of that confirmation, is still told '
          'as one that may have been sent',
    ),
    (
      'taken, then expired, no refresh',
      'a send the node took that expired before a block held it, confirmed '
          'again with no refresh since it was sent, is told as not sent from '
          'the tip the sync of its confirmation read',
    ),
  ]) {
    test(name, () async {
      final secrets = MemorySecrets();
      final original = await _wallet(
        SendClient(chainName: 'test'),
        RecordingSendService(),
        'restart-user-flow-$scenario',
        coin: Zcash.regtest(),
        secureStorage: secrets,
        restoreHeight: 1,
      );
      final walletId = original.walletId;
      await original.exit();

      const phrase =
          'abandon abandon abandon abandon abandon abandon abandon abandon '
          'abandon abandon abandon about';
      final seed = zcash.nativeMnemonicToSeed(phrase);
      final metadata = zcash.deriveNativeAccountMetadata(
        seedHex: seed.seedHex,
        network: zcash.ZcashNetwork.regtest,
      );
      final fixture = await _prepareMultiIronwoodPayment();
      const coveredRange = zcash.CompactBlockScanRange(start: 39, end: 40);
      const emptyCoveredScan = zcash.ZcashScanResult(
        scannedBlocks: 2,
        discoveredNotes: 0,
        totalValue: 0,
        notes: [],
        scannedHeightRange: coveredRange,
      );
      fixture.state.sapling.apply(
        emptyCoveredScan,
        accountFingerprint: fixture.state.accountFingerprint,
      );
      fixture.state.orchard.apply(
        emptyCoveredScan,
        accountFingerprint: fixture.state.accountFingerprint,
      );
      const caughtUpScan = zcash.ZcashScanResult(
        scannedBlocks: 2,
        discoveredNotes: 0,
        totalValue: 0,
        notes: [],
        scannedHeightRange: zcash.CompactBlockScanRange(start: 41, end: 42),
      );
      fixture.state.sapling.apply(
        caughtUpScan,
        accountFingerprint: fixture.state.accountFingerprint,
      );
      fixture.state.orchard.apply(
        caughtUpScan,
        accountFingerprint: fixture.state.accountFingerprint,
      );
      fixture.state.ironwood.apply(
        caughtUpScan,
        accountFingerprint: fixture.state.accountFingerprint,
      );
      if (scenario == 'left submitting' ||
          scenario == 'left submitting, node has it') {
        // The wallet closed while the node had not answered.
        fixture.pending.markSubmitting(fixture.pending.records.single.txid);
      }
      final alignedState = zcash.ZcashWalletSyncState(
        // The persisted fixture is caught up through height 42, the tip of
        // the node.
        cursor: zcash.ZcashLightwalletdSyncCursor.origin(height: 43),
        network: fixture.state.network,
        accountFingerprint: fixture.state.accountFingerprint,
        sapling: fixture.state.sapling,
        orchard: fixture.state.orchard,
        ironwood: fixture.state.ironwood,
        transparent: fixture.state.transparent,
      );
      final reboundState = ZcashPersistedWalletState(
        syncState: _withAccountFingerprint(alignedState, metadata.fingerprint),
        observedChainHeight: 42,
      );
      final root = await StackFileSystem.applicationRootDirectory();
      final stateStore = ZcashEncryptedWalletStateStore(
        path: path.join(root.path, 'zcash', '$walletId.state'),
        walletId: walletId,
        network: zcash.ZcashAddressNetwork.regtest.name,
        accountFingerprint: metadata.fingerprint,
        secureStorage: secrets,
      );
      final pendingStore = ZcashEncryptedPendingSendStore(
        path: path.join(root.path, 'zcash', '$walletId.pending'),
        walletId: walletId,
        network: zcash.ZcashAddressNetwork.regtest.name,
        accountFingerprint: metadata.fingerprint,
        secureStorage: secrets,
      );
      await stateStore.save(reboundState);
      await pendingStore.save(fixture.pending);

      final restored = await Wallet.load(
        walletId: walletId,
        mainDB: MainDB.instance,
        secureStorageInterface: secrets,
        nodeService: SendNodes(),
        prefs: SessionPrefs(),
      ) as ZcashWallet;
      final client = RefusingSendClient(chainName: 'test');
      restored.configureAccountSessionFactory(
        (network) =>
            ZcashAccountSession(network: network, clientFactory: (_) => client),
      );
      restored.configureRegtestConsensus(nu63ActivationHeight: 130);
      if (scenario == 'no answer' ||
          scenario == 'no answer, confirmed again' ||
          scenario == 'no answer, node changed' ||
          scenario == 'no answer, then no sync or a refusal' ||
          scenario == 'taken, then expired' ||
          scenario == 'taken, then expired, no refresh' ||
          scenario == 'no answer, node changed during the sync' ||
          scenario == 'answer not saved') {
        restored.configureSendService(
          ZcashProductionWalletSendService(
            spendMaterialProvider: FixtureSpendMaterialProvider(),
            ironwoodPaymentBackend: FixtureIronwoodPaymentBackend(),
          ),
        );
        await restored.init();
        final prepared = await restored.prepareSend(
          txData: TxData(
            recipients: [
              TxRecipient(
                address: (await restored.getCurrentReceivingAddress())!.value,
                amount: Amount(rawValue: BigInt.from(40000), fractionDigits: 8),
                isChange: false,
                addressType: AddressType.zcashUnified,
              ),
            ],
          ),
        );
        Future<zcash.IronwoodPendingBroadcastState> onFile() async =>
            (await pendingStore.load()).records
                .singleWhere((record) => record.txid == prepared.txid)
                .broadcastState;

        if (scenario == 'answer not saved') {
          // The node takes it, and the file cannot be written after that.
          final blocker = Directory('${pendingStore.path}.tmp');
          client.onSubmit = blocker.createSync;
          await restored.confirmSend(txData: prepared);
          client.onSubmit = null;
          blocker.deleteSync();
          expect(client.attempts, 1);
          // The file says it was being submitted, as before it left.
          expect(
            await onFile(),
            zcash.IronwoodPendingBroadcastState.submitting,
          );

          // The next refresh hands it to the node again, and it keeps its
          // notes.
          await restored.updateTransactions();
          expect(client.attempts, 2);
          expect(
            await onFile(),
            zcash.IronwoodPendingBroadcastState.acknowledged,
          );
          expect(
            (await pendingStore.load()).reservedNullifiersAt(42),
            isNotEmpty,
          );
          expect(
            await MainDB.instance.isar.transactionV2s
                .where()
                .walletIdEqualTo(walletId)
                .txidProperty()
                .findAll(),
            contains(prepared.txid),
          );
          await restored.exit();
          return;
        }

        if (scenario == 'no answer, node changed during the sync') {
          client.lose = true;
          final unanswered = throwsA(
            isA<ZcashSendUnansweredException>().having(
              (error) => '$error',
              'what the user is told',
              contains('Do not send it again'),
            ),
          );
          await expectLater(restored.confirmSend(txData: prepared), unanswered);
          // The node is replaced, as when Tor connects, while the sync of
          // the next confirmation reads the tip, and that sync ends as the
          // connection to the old node is closed.
          final syncing = client.nextTipHeightEntered = Completer<void>();
          final syncGate = Completer<void>();
          client.nextTipHeightGate = syncGate.future;
          final again = restored.confirmSend(txData: prepared);
          await syncing.future;
          final closing = client.nextCloseEntered = Completer<void>();
          final closeGate = Completer<void>();
          client.nextCloseGate = closeGate.future;
          final replaced = restored.updateNode();
          await closing.future;
          syncGate.complete();
          await expectLater(again, unanswered);
          closeGate.complete();
          await replaced;
          expect(client.attempts, 1);
          await restored.exit();
          return;
        }

        if (scenario == 'no answer, node changed') {
          client.lose = true;
          final unanswered = throwsA(
            isA<ZcashSendUnansweredException>().having(
              (error) => '$error',
              'what the user is told',
              contains('Do not send it again'),
            ),
          );
          await expectLater(restored.confirmSend(txData: prepared), unanswered);
          // The node is replaced, as when Tor connects again: what was
          // prepared is not for this connection.
          await restored.updateNode();
          await expectLater(restored.confirmSend(txData: prepared), unanswered);
          expect(client.attempts, 1);
          // A refresh hands it to the node, which takes it.
          client.lose = false;
          await restored.updateTransactions();
          expect(client.attempts, 2);
          final sent = await restored.confirmSend(txData: prepared);
          expect(sent.txid, prepared.txid);
          expect(client.attempts, 2);
          await restored.exit();
          return;
        }

        if (scenario == 'no answer, then no sync or a refusal') {
          client.lose = true;
          final unanswered = throwsA(isA<ZcashSendUnansweredException>());
          await expectLater(restored.confirmSend(txData: prepared), unanswered);
          // The sync before the copy fails.
          client
            ..lose = false
            ..failTip = true;
          await expectLater(restored.confirmSend(txData: prepared), unanswered);
          expect(client.attempts, 1);
          // The node refuses the copy, and not because it has it: a node
          // still starting refuses every transaction.
          client
            ..failTip = false
            ..refuse = true
            ..refusal = 'bad-txns-spend-description-invalid';
          await expectLater(restored.confirmSend(txData: prepared), unanswered);
          expect(client.attempts, 2);
          expect(
            await onFile(),
            zcash.IronwoodPendingBroadcastState.indeterminate,
          );
          await restored.exit();
          return;
        }

        if (scenario == 'taken, then expired') {
          await restored.confirmSend(txData: prepared);
          expect(client.attempts, 1);
          expect(
            await onFile(),
            zcash.IronwoodPendingBroadcastState.acknowledged,
          );
          // The chain passes its expiry, and no block holds it. The tip of
          // the fixture stays at 42, so the send is made to expire at 40.
          final json = (await pendingStore.load()).toJson();
          for (final record in json['records']! as List<Object?>) {
            record as Map<String, Object?>;
            if (record['txid'] == prepared.txid) {
              record
                ..['created_height'] = 30
                ..['expiry_height'] = 40;
            }
          }
          await pendingStore.save(
            zcash.IronwoodPendingSendState.fromJson(json),
          );
          await restored.updateTransactions();
          await restored.updateNode();
          await expectLater(
            restored.confirmSend(txData: prepared),
            throwsA(
              isA<ZcashSendNotSentException>().having(
                (error) => error.expired,
                'expired',
                isTrue,
              ),
            ),
          );
          expect(client.attempts, 1);
          await restored.exit();
          return;
        }

        if (scenario == 'taken, then expired, no refresh') {
          await restored.confirmSend(txData: prepared);
          expect(client.attempts, 1);
          // The chain passes its expiry, and no block holds it. No refresh
          // runs before the user confirms it again: the tip the wallet knows
          // is the one the sync of its confirmation read. The tip of the
          // fixture stays at 42, so the send is made to expire at 40.
          final json = (await pendingStore.load()).toJson();
          for (final record in json['records']! as List<Object?>) {
            record as Map<String, Object?>;
            if (record['txid'] == prepared.txid) {
              record
                ..['created_height'] = 30
                ..['expiry_height'] = 40;
            }
          }
          await pendingStore.save(
            zcash.IronwoodPendingSendState.fromJson(json),
          );
          final expired = throwsA(
            isA<ZcashSendNotSentException>().having(
              (error) => error.expired,
              'expired',
              isTrue,
            ),
          );
          await expectLater(restored.confirmSend(txData: prepared), expired);
          await expectLater(restored.confirmSend(txData: prepared), expired);
          expect(client.attempts, 1);
          await restored.exit();
          return;
        }

        if (scenario == 'no answer, confirmed again') {
          // No answer, and the file cannot be written after the send left:
          // the file says it was being submitted.
          final blocker = Directory('${pendingStore.path}.tmp');
          client
            ..lose = true
            ..onSubmit = blocker.createSync;
          await expectLater(
            restored.confirmSend(txData: prepared),
            throwsA(isA<ZcashSendUnansweredException>()),
          );
          client
            ..lose = false
            ..onSubmit = null;
          blocker.deleteSync();
          expect(
            await onFile(),
            zcash.IronwoodPendingBroadcastState.submitting,
          );
          // Confirmed again, it goes again as a copy. The node has it from
          // the first time, and says so: it is sent.
          client
            ..refuse = true
            ..refusal = 'transaction already exists in mempool';
          final sent = await restored.confirmSend(txData: prepared);
          expect(sent.txid, prepared.txid);
          expect(client.attempts, 2);
          expect(
            await onFile(),
            zcash.IronwoodPendingBroadcastState.acknowledged,
          );
          // It is no longer prepared, and a refresh does not hand it over.
          await restored.updateTransactions();
          expect(client.attempts, 2);
          await restored.exit();
          return;
        }

        client.lose = true;
        await expectLater(
          restored.confirmSend(txData: prepared),
          throwsA(
            isA<ZcashSendUnansweredException>()
                .having((error) => error.expiryHeight, 'expiryHeight', 83)
                .having(
                  (error) => '$error',
                  'what the user is told',
                  contains('Do not send it again'),
                ),
          ),
        );
        expect(client.attempts, 1);
        expect(
          await onFile(),
          zcash.IronwoodPendingBroadcastState.indeterminate,
        );

        // The next refresh hands it to the node again, as the user was told,
        // also while a confirmation view holds it: a trade's view does not
        // let it go.
        client.lose = false;
        await restored.updateTransactions();
        expect(client.attempts, 2);
        expect(
          await onFile(),
          zcash.IronwoodPendingBroadcastState.acknowledged,
        );
        expect(
          client.submitted.single
              .map((value) => value.toRadixString(16).padLeft(2, '0'))
              .join(),
          prepared.raw,
        );

        // Confirming it again says it is sent, and hands nothing over.
        await restored.confirmSend(txData: prepared);
        expect(client.attempts, 2);
        await restored.exit();
        return;
      }
      // The user prepares another send.
      restored.configureSendService(RecordingSendService());
      await restored.init();
      await restored.prepareSend(
        txData: TxData(
          recipients: [
            TxRecipient(
              address: (await restored.getCurrentReceivingAddress())!.value,
              amount: Amount(rawValue: BigInt.from(40000), fractionDigits: 8),
              isChange: false,
              addressType: AddressType.zcashUnified,
            ),
          ],
        ),
      );
      final left = (await pendingStore.load()).records;
      if (scenario == 'left prepared') {
        // It never left the wallet.
        expect(left, isEmpty);
      } else {
        // It may have reached the node.
        expect(left.single.txid, fixture.prepared.txid);
        expect(
          left.single.broadcastState,
          zcash.IronwoodPendingBroadcastState.indeterminate,
        );

        Future<zcash.IronwoodPendingBroadcastState> afterRefresh() async {
          await restored.updateTransactions();
          return (await pendingStore.load()).records
              .singleWhere((record) => record.txid == fixture.prepared.txid)
              .broadcastState;
        }

        // A refresh hands it to the node again. Without an answer it is as
        // it was, and the next refresh tries again.
        client.lose = true;
        expect(
          await afterRefresh(),
          zcash.IronwoodPendingBroadcastState.indeterminate,
        );
        expect(client.attempts, 1);
        client.lose = false;
        client.refuse = true;
        if (scenario == 'left submitting') {
          // A refusal does not say the node has it: a node that is still
          // starting refuses every transaction, and takes it later.
          client.refusal = 'mempool is not active';
          expect(
            await afterRefresh(),
            zcash.IronwoodPendingBroadcastState.indeterminate,
          );
          expect(client.attempts, 2);
          client.refuse = false;
          expect(
            await afterRefresh(),
            zcash.IronwoodPendingBroadcastState.acknowledged,
          );
          expect(
            client.submitted.single
                .map((value) => value.toRadixString(16).padLeft(2, '0'))
                .join(),
            fixture.prepared.transactionHex,
          );
          expect(client.attempts, 3);
          // Taken: it is not handed over again.
          await afterRefresh();
          expect(client.attempts, 3);
        } else {
          // A node that has it says so: it is not asked about again.
          client.refusal = 'transaction already exists in mempool';
          expect(
            await afterRefresh(),
            zcash.IronwoodPendingBroadcastState.acknowledged,
          );
          expect(client.attempts, 2);
          await afterRefresh();
          expect(client.attempts, 2);
        }
      }
      await restored.exit();
    });
  }

  group('moving funds to Ironwood', () {
    const phrase =
        'abandon abandon abandon abandon abandon abandon abandon abandon '
        'abandon abandon abandon about';
    late zcash.UnifiedAddressSet address;
    late String seedHex;

    late zcash.SaplingProvingParameters parameters;

    setUp(() async {
      final spend = [1, 2, 3];
      final output = [4, 5, 6];
      final manifest = zcash.SaplingParameterManifest(
        version: 'fixture-v1',
        spend: zcash.SaplingParameterArtifact(
          fileName: 'spend.params',
          expectedBytes: spend.length,
          sha256Hex: sha256.convert(spend).toString(),
        ),
        output: zcash.SaplingParameterArtifact(
          fileName: 'output.params',
          expectedBytes: output.length,
          sha256Hex: sha256.convert(output).toString(),
        ),
      );
      parameters =
          await zcash.SaplingProvingParameterCache(
            cacheRoot: Directory(path.join(root.path, 'move_parameters')),
            manifest: manifest,
          ).resolve(
            source: FixtureParameterSource({
              manifest.spend.fileName: spend,
              manifest.output.fileName: output,
            }),
          );
      seedHex = zcash.nativeMnemonicToSeed(phrase).seedHex;
      address = await zcash.deriveAddress(
        seedHex: seedHex,
        network: zcash.ZcashNetwork.regtest,
      );
    });

    ZcashSendPreparationRequest request({
      required zcash.ZcashWalletSyncState state,
      required zcash.IronwoodPendingSendState pending,
      required ZcashMovablePool pool,
      SendClient? client,
      ZcashScanExecutor? scanExecutor,
      Set<String> unavailableOutpoints = const {},
      int tip = 42 + zcashAnchorDepth,
      void Function(int scannedBlocks, int totalBlocks)? onWitnessProgress,
    }) => ZcashSendPreparationRequest(
      network: zcash.ZcashNetwork.regtest,
      sessionGeneration: 1,
      state: state,
      pendingSends: pending,
      syncClient: client ?? MoveChainClient(),
      scanExecutor: scanExecutor ?? UnusedScanExecutor(),
      seedHex: seedHex,
      unifiedAddress: address.ua,
      payments: const [],
      // The tip is block 45, so a move anchors to block 42.
      targetHeight: tip + 1,
      expiryHeight: tip + 41,
      resolveSaplingProvingParameters: () async => parameters,
      regtestNu63ActivationHeight: 40,
      moveFrom: pool,
      saplingChangeAddress: address.saplingAddress,
      unavailableOutpoints: unavailableOutpoints,
      onWitnessProgress: onWitnessProgress,
    );

    test('a move from Sapling witnesses the notes with a scan since the '
        'oldest one and moves all of them but the fee', () async {
      final state = _saplingFundedState();
      final pending = zcash.IronwoodPendingSendState();
      final client = MoveChainClient();
      final scans = WitnessScanExecutor(
        notes: [for (final note in state.sapling.notes) _witnessed(note)],
      );
      final backend = SaplingMoveBackend();
      final service = ZcashProductionWalletSendService(
        ironwoodPaymentBackend: backend,
        witnessChunkBlocks: 2,
      );

      final progress = <(int, int)>[];
      final prepared = await service.prepare(
        request(
          state: state,
          pending: pending,
          pool: ZcashMovablePool.sapling,
          client: client,
          scanExecutor: scans,
          onWitnessProgress: (scanned, total) => progress.add((scanned, total)),
        ),
      );

      // The blocks from the oldest note to the anchor, two at a time, then
      // the anchor block again to see that it did not change.
      expect(client.ranges, [(40, 41), (42, 42), (42, 42)]);
      // What is read of them is reported after each piece.
      expect(progress, [(2, 3), (3, 3)]);
      final envelope = scans.envelopes.first;
      expect(envelope.includeSaplingWitnesses, isTrue);
      expect(envelope.includeOrchardWitnesses, isFalse);
      expect(envelope.range!.start, 40);
      expect(envelope.range!.end, 41);
      expect(envelope.priorSaplingFrontier, 'sapling-tree-39');
      // The second piece continues the witnesses of the first.
      expect(scans.envelopes[1].priorSaplingFrontier, 'sapling-tree-41');
      expect(scans.envelopes[1].trackedWitnesses!.sapling, hasLength(2));
      // Then the roots of the node's trees at the anchor, to compare.
      expect(scans.envelopes, hasLength(3));
      expect(scans.envelopes.last.blocks, isEmpty);
      expect(scans.envelopes.last.priorSaplingFrontier, 'sapling-tree-42');
      expect(scans.envelopes.last.priorIronwoodFrontier, 'ironwood-tree-42');

      // Two notes of 60000 and 30000 pay a 20000 fee and leave nothing.
      // The note of 5000 would cost what it holds and stays.
      expect(prepared, isA<ZcashPreparedSaplingMove>());
      expect(prepared.encodedRecipient, address.ua);
      expect(prepared.actualOutputPool, zcash.ProposalOutputPool.ironwood);
      expect(prepared.feeZatoshis, 20000);
      expect(prepared.amountZatoshis, 70000);
      expect(prepared.changeZatoshis, 0);
      final build = backend.builds.single;
      expect(
        build.saplingSpends.map((spend) => spend.valueZatoshis),
        unorderedEquals([60000, 30000]),
      );
      expect(build.ironwoodSpends, isEmpty);
      expect(build.anchorHex, 'bb' * 32);
      expect(build.saplingSpends.first.anchorHex, 'aa' * 32);
      // The witnesses are the ones the last piece ended on.
      expect(
        build.saplingSpends.map((spend) => spend.witnessHex),
        everyElement('ad2a'),
      );
      expect(build.outputs, isEmpty);
      expect(build.ironwoodOutput.valueZatoshis, 70000);
      // To the internal address, as ZIP 318 asks of a migration, and quoted
      // with it.
      expect(backend.quotes, isNotEmpty);
      for (final request in [...backend.quotes, build]) {
        expect(request.ironwoodOutput.isInternal, isTrue);
      }

      // The notes are held by the transaction.
      final record = pending.records.single;
      expect(record.sourcePool, zcash.ShieldedPendingSourcePool.sapling);
      expect(record.selectedNullifiers, {
        for (final note in state.sapling.notes)
          if (note.value > 5000) note.nullifier!,
      });
      // A transaction that was prepared and not submitted holds its notes
      // against another preparation, and is not counted as holding them
      // when the funds are shown: the next preparation releases it.
      expect(
        ZcashProductionWalletSendService.movableSaplingNotes(
          state,
          pending,
          45,
          holdPrepared: false,
        ).map((note) => note.value),
        [60000, 30000],
      );
      expect(
        ZcashProductionWalletSendService.movableSaplingNotes(
          state,
          pending,
          45,
        ),
        isEmpty,
      );
      // A note above the anchor of a move is not offered: with the tip at
      // block 43 the anchor is block 40, and the note of 30000 is in 41.
      expect(
        ZcashProductionWalletSendService.movableSaplingNotes(
          state,
          null,
          43,
        ).map((note) => note.value),
        [60000],
      );
      await expectLater(
        service.prepare(
          request(
            state: state,
            pending: pending,
            pool: ZcashMovablePool.sapling,
            client: client,
            scanExecutor: scans,
          ),
        ),
        throwsA(isA<ZcashMoveException>()),
      );
    });

    test('a move from Sapling that is stopped while it reads blocks reads no '
        'more of them and holds no notes', () async {
      final state = _saplingFundedState();
      final pending = zcash.IronwoodPendingSendState();
      final client = MoveChainClient();
      final scans = WitnessScanExecutor(
        notes: [for (final note in state.sapling.notes) _witnessed(note)],
      );
      final backend = SaplingMoveBackend();
      final cancellation = ZcashPreparationCancellation();

      await expectLater(
        ZcashProductionWalletSendService(
          ironwoodPaymentBackend: backend,
          witnessChunkBlocks: 2,
        ).prepare(
          request(
            state: state,
            pending: pending,
            pool: ZcashMovablePool.sapling,
            client: client,
            scanExecutor: scans,
            // Cancelled during the first piece, as the wallet checks it.
            onWitnessProgress: (_, _) => (cancellation..cancel()).check(),
          ),
        ),
        throwsA(isA<ZcashPreparationCancelledException>()),
      );

      expect(client.ranges, [(40, 41)]);
      expect(scans.envelopes, hasLength(1));
      expect(backend.builds, isEmpty);
      expect(pending.records, isEmpty);
    });

    test('a move of old Sapling notes reads the blocks of their subtree and '
        'completes the witnesses from the roots of the later ones', () async {
      final state = _saplingFundedState();
      // The subtree of the notes was completed by block 41. The tip is
      // block 65, so the move anchors to block 62.
      final client = SubtreeChainClient(completedAt: 41);
      final scans = WitnessScanExecutor(
        notes: [for (final note in state.sapling.notes) _witnessed(note)],
      );
      final backend = SaplingMoveBackend();

      await ZcashProductionWalletSendService(
        ironwoodPaymentBackend: backend,
        witnessChunkBlocks: 2,
      ).prepare(
        request(
          state: state,
          pending: zcash.IronwoodPendingSendState(),
          pool: ZcashMovablePool.sapling,
          client: client,
          scanExecutor: scans,
          tip: 65,
        ),
      );

      // The blocks of the subtree, then the anchor block, and that once
      // more to see that it did not change.
      expect(client.asked, ['sapling']);
      expect(client.ranges, [(40, 41), (62, 62), (62, 62)]);
      final boundary = scans.envelopes.last;
      expect(boundary.blocks, isEmpty);
      expect(boundary.priorSaplingFrontier, 'sapling-tree-62');
      expect(boundary.subtreeRoots!.toJson(), {
        'sapling': [SubtreeChainClient.root],
      });
      expect(boundary.trackedWitnesses!.sapling.values, ['33' * 40, '33' * 40]);
      expect(
        backend.builds.single.saplingSpends.map((spend) => spend.witnessHex),
        everyElement(WitnessScanExecutor.completedWitness),
      );
      expect(backend.builds.single.saplingSpends.first.anchorHex, 'aa' * 32);
    });

    test('a move from Sapling is refused when the scan does not witness a '
        'note, finds it spent, or the chain changes', () async {
      final state = _saplingFundedState();
      final notes = [
        for (final note in state.sapling.notes)
          if (note.value > 5000) note,
      ];
      Matcher refuses(String reason) => throwsA(
        isA<zcash.ZcashModelException>().having(
          (e) => e.message,
          'message',
          contains(reason),
        ),
      );
      final backend = SaplingMoveBackend();
      Future<ZcashPreparedWalletSend> move(
        WitnessScanExecutor scans, {
        MoveChainClient? client,
      }) =>
          ZcashProductionWalletSendService(ironwoodPaymentBackend: backend)
              .prepare(
                request(
                  state: state,
                  pending: zcash.IronwoodPendingSendState(),
                  pool: ZcashMovablePool.sapling,
                  client: client,
                  scanExecutor: scans,
                ),
              );
      final witnessed = [for (final note in notes) _witnessed(note)];

      // A note without its witness.
      await expectLater(
        move(WitnessScanExecutor(notes: [witnessed.first, notes.last])),
        refuses('missing its witness'),
      );
      // A note the scan does not find.
      await expectLater(
        move(WitnessScanExecutor(notes: [witnessed.first])),
        refuses('does not exactly match'),
      );
      // A note of another value at the same place.
      await expectLater(
        move(
          WitnessScanExecutor(
            notes: [witnessed.first, _witnessed(notes.last, value: 1)],
          ),
        ),
        refuses('does not exactly match'),
      );
      // A note that a block of the range spends.
      await expectLater(
        move(
          WitnessScanExecutor(
            notes: witnessed,
            spends: [
              zcash.ZcashObservedSpend(
                height: 42,
                tx: 'ee' * 32,
                pool: 'sapling',
                nullifier: notes.first.nullifier!,
                index: 0,
              ),
            ],
          ),
        ),
        refuses('was spent in the continuous range'),
      );
      // The anchor block is another one when it is fetched again.
      await expectLater(
        move(
          WitnessScanExecutor(notes: witnessed),
          client: MoveChainClient()..unstableHeight = 42,
        ),
        throwsA(isA<zcash.ZcashChainReorgException>()),
      );
      // So are the trees at the anchor.
      await expectLater(
        move(
          WitnessScanExecutor(notes: witnessed),
          client: MoveChainClient()..unstableTreeHeight = 42,
        ),
        throwsA(isA<zcash.ZcashChainReorgException>()),
      );
      // The scan ends on a Sapling root that is not the node's.
      await expectLater(
        move(WitnessScanExecutor(notes: witnessed, treeSaplingRoot: 'dd' * 32)),
        refuses('not the exact root independently derived'),
      );
      expect(backend.builds, isEmpty);

      // An Ironwood tree without notes has the root of an empty tree.
      await move(
        WitnessScanExecutor(notes: witnessed),
        client: MoveChainClient()..ironwoodNotes = false,
      );
      expect(
        backend.builds.single.anchorHex,
        zcash.orchardFamilyEmptyTreeRootHex,
      );
    });

    test('a move of transparent coins spends the mature coins that no '
        'submitted move holds', () async {
      final state = _transparentFundedState(seedHex);
      final free = ZcashProductionWalletSendService.movableTransparentCoins(
        state,
        const {},
        42,
      );
      // The coinbase output is not mature at height 42, and the coin of 5000
      // would cost what it holds.
      expect(free.map((coin) => coin.valueZatoshis), [50000, 30000]);
      final held = '${free.first.txid}:${free.first.outputIndex}';

      zcash.TransparentCoinSet? offered;
      String? frontier;
      final service = ZcashProductionWalletSendService(
        transparentMoveBuilder:
            ({required request, required coins, required ironwoodFrontier}) {
              offered = coins;
              frontier = ironwoodFrontier;
              return (
                prepared: zcash.ShieldingPreparedSend(
                  destination: zcash.ShieldingDestination.ironwood,
                  selection: zcash.TransparentInputSelection(
                    coins: coins.spendable,
                    amountZatoshis: coins.spendableZatoshis - 10000,
                    feeZatoshis: 10000,
                    changeZatoshis: 0,
                    spendsCoinbase: false,
                  ),
                  transactionHex: '00ff30',
                  txid: '88' * 32,
                  feeZatoshis: 10000,
                  shieldedZatoshis: coins.spendableZatoshis - 10000,
                ),
                // The builder's default from NU7 on.
                expiryHeight: request.targetHeight + 120,
              );
            },
      );
      final pending = zcash.IronwoodPendingSendState();

      final prepared = await service.prepare(
        request(
          state: state,
          pending: pending,
          pool: ZcashMovablePool.transparent,
          unavailableOutpoints: {held},
        ),
      );

      expect(offered!.spendable.map((coin) => coin.satoshis), [30000]);
      expect(frontier, 'ironwood-tree-42');
      expect(prepared, isA<ZcashPreparedTransparentMove>());
      expect(prepared.encodedRecipient, address.ua);
      expect(prepared.amountZatoshis, 20000);
      expect(prepared.feeZatoshis, 10000);
      // The expiry the builder read from the transaction.
      expect(prepared.expiryHeight, 163 + zcashAnchorDepth);
      // A transparent move has no pending record.
      expect(pending.records, isEmpty);

      // Nothing left to move: refused before a transaction is built.
      offered = null;
      await expectLater(
        service.prepare(
          request(
            state: state,
            pending: pending,
            pool: ZcashMovablePool.transparent,
            unavailableOutpoints: {
              for (final coin in free) '${coin.txid}:${coin.outputIndex}',
            },
          ),
        ),
        throwsA(isA<ZcashMoveException>()),
      );
      expect(offered, isNull);

      // While the Ironwood tree has no notes there is no tree to pass on.
      await service.prepare(
        request(
          state: state,
          pending: pending,
          pool: ZcashMovablePool.transparent,
          client: MoveChainClient()..ironwoodNotes = false,
        ),
      );
      expect(frontier, isNull);
    });

    test('a move of chosen transparent coins moves all of them and no other, '
        'or is refused', () async {
      final state = _transparentFundedState(seedHex);
      final pending = zcash.IronwoodPendingSendState();
      // The coins by their value: 50000, 30000, one of 5000 that would cost
      // what it holds, and a coinbase output of 70000 that is not mature.
      final coins = {
        for (final coin in state.transparent.unspentOutputs)
          coin.valueZatoshis: '${coin.txid}:${coin.outputIndex}',
      };
      zcash.TransparentCoinSet? offered;
      // The builder refuses a selection short of its fee as the backend's
      // does, for the test of that refusal.
      Object? builderRefusal;
      ZcashProductionWalletSendService service({int maxSpendNotes = 50}) =>
          ZcashProductionWalletSendService(
            maxSpendNotes: maxSpendNotes,
            transparentMoveBuilder:
                ({
                  required request,
                  required coins,
                  required ironwoodFrontier,
                }) {
                  offered = coins;
                  if (builderRefusal != null) throw builderRefusal;
                  return (
                    prepared: zcash.ShieldingPreparedSend(
                      destination: zcash.ShieldingDestination.ironwood,
                      selection: zcash.TransparentInputSelection(
                        coins: coins.spendable,
                        amountZatoshis: coins.spendableZatoshis - 10000,
                        feeZatoshis: 10000,
                        changeZatoshis: 0,
                        spendsCoinbase: false,
                      ),
                      transactionHex: '00ff31',
                      txid: '89' * 32,
                      feeZatoshis: 10000,
                      shieldedZatoshis: coins.spendableZatoshis - 10000,
                    ),
                    expiryHeight: request.targetHeight + 40,
                  );
                },
          );
      ZcashSendPreparationRequest chosen(
        Set<String> outpoints, {
        Set<String> unavailable = const {},
      }) {
        final whole = request(
          state: state,
          pending: pending,
          pool: ZcashMovablePool.transparent,
          unavailableOutpoints: unavailable,
        );
        return ZcashSendPreparationRequest(
          network: whole.network,
          sessionGeneration: whole.sessionGeneration,
          state: whole.state,
          pendingSends: whole.pendingSends,
          syncClient: whole.syncClient,
          scanExecutor: whole.scanExecutor,
          seedHex: whole.seedHex,
          payments: whole.payments,
          targetHeight: whole.targetHeight,
          expiryHeight: whole.expiryHeight,
          resolveSaplingProvingParameters:
              whole.resolveSaplingProvingParameters,
          regtestNu63ActivationHeight: whole.regtestNu63ActivationHeight,
          moveFrom: whole.moveFrom,
          unifiedAddress: whole.unifiedAddress,
          moveOnlyOutpoints: outpoints,
          unavailableOutpoints: whole.unavailableOutpoints,
        );
      }

      Matcher refuses(String reason) => throwsA(
        isA<ZcashMoveException>().having(
          (e) => e.message,
          'message',
          contains(reason),
        ),
      );

      // The smaller coin alone: the larger one stays where it is.
      final one = await service().prepare(chosen({coins[30000]!}));
      expect(offered!.spendable.map((coin) => coin.satoshis), [30000]);
      expect(one.amountZatoshis, 20000);

      // Both of them.
      await service().prepare(chosen({coins[50000]!, coins[30000]!}));
      expect(offered!.spendable.map((coin) => coin.satoshis).toSet(), {
        50000,
        30000,
      });

      // A move never moves less than was chosen, and names each coin that
      // refuses it, with why: a coinbase output that is not mature,
      Matcher names(List<ZcashUnmovableCoin> unmovable, String message) =>
          throwsA(
            isA<ZcashUnmovableCoinsException>()
                .having((e) => e.coins, 'coins', unmovable)
                .having(
                  (e) => e.describe((zatoshis) => '${zatoshis / 1e8} ZEC'),
                  'describe',
                  message,
                ),
          );
      offered = null;
      await expectLater(
        service().prepare(chosen({coins[30000]!, coins[70000]!})),
        names(
          [
            (
              outpoint: coins[70000]!,
              valueZatoshis: 70000,
              reason:
                  'it is a mining reward, which can be moved from block 140',
            ),
          ],
          'A chosen coin cannot be moved now:\n'
          'The coin of 0.0007 ZEC: it is a mining reward, which can be moved '
          'from block 140.',
        ),
      );
      // a coin that a move or a freeze holds,
      await expectLater(
        service().prepare(
          chosen({coins[50000]!, coins[30000]!}, unavailable: {coins[50000]!}),
        ),
        names(
          [
            (
              outpoint: coins[50000]!,
              valueZatoshis: 50000,
              reason: 'it is frozen, or part of a move that may still be mined',
            ),
          ],
          'A chosen coin cannot be moved now:\n'
          'The coin of 0.0005 ZEC: it is frozen, or part of a move that may '
          'still be mined.',
        ),
      );
      // one that would cost what it holds, and one the wallet does not
      // have.
      await expectLater(
        service().prepare(
          chosen({coins[30000]!, coins[5000]!, '${'ab' * 32}:0'}),
        ),
        names(
          [
            (
              outpoint: coins[5000]!,
              valueZatoshis: 5000,
              reason: 'it holds no more than the fee of its own move',
            ),
            (
              outpoint: '${'ab' * 32}:0',
              valueZatoshis: null,
              reason: 'the wallet does not hold it unspent as of its last sync',
            ),
          ],
          'These chosen coins cannot be moved now:\n'
          'The coin of 0.00005 ZEC: it holds no more than the fee of its own '
          'move.\n'
          'The coin ${'ab' * 32}:0: the wallet does not hold it unspent as of '
          'its last sync.',
        ),
      );
      // More coins than a transaction moves.
      await expectLater(
        service(maxSpendNotes: 1)
            .prepare(chosen({coins[50000]!, coins[30000]!})),
        refuses('at most 1 coins'),
      );
      expect(offered, isNull);

      // Chosen coins that do not cover the fee of their move are told as
      // such, and not as all of the wallet's transparent funds.
      builderRefusal = zcash.TransparentSelectionException(
        zcash.TransparentSelectionRefusal.insufficientFunds,
        'short of the fee',
      );
      await expectLater(
        service().prepare(chosen({coins[30000]!})),
        refuses(
          'The chosen coins do not cover the fee of moving them. Choose '
          'more of them.',
        ),
      );
    });

    test('funds that could not pay the fee of their move are not offered', () {
      int movable(ZcashMovablePool pool, List<int> values, {int max = 50}) =>
          ZcashProductionWalletSendService.movableZatoshis(
            pool,
            values,
            maxInputs: max,
          );

      // One transparent coin costs 15000 to move, two cost 20000.
      expect(movable(ZcashMovablePool.transparent, []), 0);
      expect(movable(ZcashMovablePool.transparent, [15000]), 0);
      expect(movable(ZcashMovablePool.transparent, [15001]), 15001);
      expect(movable(ZcashMovablePool.transparent, [10000, 10000]), 0);
      expect(movable(ZcashMovablePool.transparent, [10001, 10000]), 20001);
      // Up to two Sapling notes cost 20000.
      expect(movable(ZcashMovablePool.sapling, [20000]), 0);
      expect(movable(ZcashMovablePool.sapling, [20001]), 20001);
      expect(movable(ZcashMovablePool.sapling, [10000, 10000]), 0);
      expect(movable(ZcashMovablePool.sapling, [10001, 10000]), 20001);
      expect(movable(ZcashMovablePool.sapling, [9000, 9000, 9000]), 27000);
      expect(movable(ZcashMovablePool.sapling, [8000, 8000, 8000]), 0);
      // The first move decides, and what later moves take is counted.
      expect(
        movable(ZcashMovablePool.transparent, [20000, 9000, 9000], max: 1),
        38000,
      );
      expect(
        movable(ZcashMovablePool.transparent, [15000, 9000, 9000], max: 1),
        0,
      );
    });

    test('a payment that Ironwood funds waiting for confirmations would '
        'cover is refused with them, and not with the funds outside '
        'Ironwood', () async {
      final secrets = MemorySecrets();
      final service = RecordingSendService();
      final wallet = await _wallet(
        SendClient(chainName: 'test'),
        service,
        'pending-ironwood',
        coin: Zcash.regtest(),
        secureStorage: secrets,
      );
      // The wallet's transparent coins, which a move would bring to 60000
      // or more, as a sync stores them. The send finds no Ironwood note
      // free to spend.
      final state = _transparentFundedState(
        zcash
            .nativeMnemonicToSeed(
              'abandon abandon abandon abandon abandon abandon abandon '
              'abandon abandon abandon abandon about',
            )
            .seedHex,
      );
      final root = await StackFileSystem.applicationRootDirectory();
      service.whilePreparing = (_) async {
        await ZcashEncryptedWalletStateStore(
          path: path.join(root.path, 'zcash', '${wallet.walletId}.state'),
          walletId: wallet.walletId,
          network: zcash.ZcashAddressNetwork.regtest.name,
          accountFingerprint: state.accountFingerprint,
          secureStorage: secrets,
        ).save(
          ZcashPersistedWalletState(syncState: state, observedChainHeight: 42),
        );
        throw zcash.IronwoodSelectionException(
          zcash.IronwoodSelectionRefusal.insufficientFunds,
          'this wallet has no Ironwood notes that are free to spend',
        );
      };
      Amount amount(int zatoshis) =>
          Amount(rawValue: BigInt.from(zatoshis), fractionDigits: 8);
      Future<void> pending(int zatoshis) => wallet.info.updateBalance(
        newBalance: Balance(
          total: amount(80000 + zatoshis),
          spendable: amount(0),
          blockedTotal: amount(80000),
          pendingSpendable: amount(zatoshis),
        ),
        isar: MainDB.instance.isar,
      );
      final payment = TxData(
        recipients: [
          TxRecipient(
            address: (await wallet.getCurrentReceivingAddress())!.value,
            amount: amount(30000),
            isChange: false,
            addressType: AddressType.zcashUnified,
          ),
        ],
      );

      // The change of a send, 50000, waits for its confirmations, and covers
      // the payment and its fee: the user is told to wait for them.
      await pending(50000);
      await expectLater(
        wallet.prepareSend(txData: payment),
        throwsA(isA<zcash.IronwoodSelectionException>()),
      );
      // Without it, the coins are named, which a move would bring.
      await pending(0);
      await expectLater(
        wallet.prepareSend(txData: payment),
        throwsA(isA<ZcashFundsOutsideIronwoodException>()),
      );
      await wallet.exit();
    });

    test('a payment the funds do not cover says to wait for confirmations '
        'only when some funds wait for them', () async {
      final service = RecordingSendService()
        ..whilePreparing = (_) async => throw zcash.IronwoodSelectionException(
          zcash.IronwoodSelectionRefusal.insufficientFunds,
          'this wallet has no Ironwood notes that are free to spend',
        );
      final wallet = await _wallet(
        SendClient(chainName: 'test'),
        service,
        'short-ironwood',
        coin: Zcash.regtest(),
      );
      Amount amount(int zatoshis) =>
          Amount(rawValue: BigInt.from(zatoshis), fractionDigits: 8);
      Future<void> hold({required int spendable, required int pending}) =>
          wallet.info.updateBalance(
            newBalance: Balance(
              total: amount(spendable + pending),
              spendable: amount(spendable),
              blockedTotal: amount(0),
              pendingSpendable: amount(pending),
            ),
            isar: MainDB.instance.isar,
          );
      final payment = TxData(
        recipients: [
          TxRecipient(
            address: (await wallet.getCurrentReceivingAddress())!.value,
            amount: amount(30000),
            isChange: false,
            addressType: AddressType.zcashUnified,
          ),
        ],
      );
      Future<String> refusal() async {
        try {
          await wallet.prepareSend(txData: payment);
        } catch (error) {
          expect(error, isA<zcash.IronwoodSelectionException>());
          return zcashErrorText(error, (zatoshis) => '$zatoshis zatoshis');
        }
        fail('the payment was not refused');
      }

      const short =
          'The funds this wallet can spend now do not cover the amount and '
          'its fee.';
      const waiting =
          '$short Funds received lately, the change of a send among them, '
          'can be spent once they have 4 confirmations.';
      // The wallet holds nothing, and nothing waits for confirmations.
      await hold(spendable: 0, pending: 0);
      expect(await refusal(), short);
      // What it shows as spendable would cover the payment with the smallest
      // fee, and the send needs a larger one.
      await hold(spendable: 45000, pending: 0);
      expect(await refusal(), short);
      // Funds wait for confirmations, which would cover it or not.
      await hold(spendable: 0, pending: 50000);
      expect(await refusal(), waiting);
      await hold(spendable: 0, pending: 10000);
      expect(await refusal(), waiting);
      await wallet.exit();
    });

    test('funds outside Ironwood are named for a send they would cover '
        'once their moves and the send have paid their fees', () {
      int moved(ZcashMovablePool pool, List<int> values, {int max = 50}) =>
          ZcashProductionWalletSendService.movedZatoshis(
            pool,
            values,
            maxInputs: max,
          );
      bool covers(
        Map<ZcashMovablePool, List<int>> movable, {
        required int spendable,
        required int asked,
      }) => ZcashProductionWalletSendService.movesWouldCover(
        movable: movable,
        spendableZatoshis: spendable,
        askedZatoshis: asked,
      );

      // A transparent coin of 100000 arrives as 85000, two Sapling notes of
      // 50000 as 80000.
      expect(moved(ZcashMovablePool.transparent, [100000]), 85000);
      expect(moved(ZcashMovablePool.sapling, [50000, 50000]), 80000);
      expect(moved(ZcashMovablePool.transparent, [15000]), 0);
      // Each move pays its own fee, and one that could not pay it brings
      // nothing.
      expect(
        moved(ZcashMovablePool.transparent, [40000, 30000, 9000], max: 1),
        25000 + 15000,
      );

      // The send pays at least 10000 of its own.
      const outside = {
        ZcashMovablePool.transparent: [100000],
        ZcashMovablePool.sapling: <int>[],
      };
      expect(covers(outside, spendable: 20000, asked: 95000), isTrue);
      expect(covers(outside, spendable: 20000, asked: 95001), isFalse);
      // A payment the gross funds would cover, but their fees not.
      expect(covers(outside, spendable: 0, asked: 100000), isFalse);
      expect(
        covers(
          const {
            ZcashMovablePool.transparent: [15000],
          },
          spendable: 1000000,
          asked: 0,
        ),
        isFalse,
      );
    });

    test('coin control lists the transparent coins of the wallet, keeps a '
        'frozen one out of every move and moves the chosen ones', () async {
      final secrets = MemorySecrets();
      final service = TransparentMoveSendService();
      final wallet = await _wallet(
        RefusingSendClient(chainName: 'test'),
        service,
        'coin-control',
        coin: Zcash.regtest(),
        secureStorage: secrets,
      );
      // The state of the wallet as a sync stores it, at a tip of 42: coins
      // of 50000, 30000 and 5000 from block 40, and a coinbase output of
      // 70000 from block 41.
      final state = _transparentFundedState(
        zcash
            .nativeMnemonicToSeed(
              'abandon abandon abandon abandon abandon abandon abandon '
              'abandon abandon abandon abandon about',
            )
            .seedHex,
      );
      final root = await StackFileSystem.applicationRootDirectory();
      final file = path.join(root.path, 'zcash', '${wallet.walletId}.state');
      final store = ZcashEncryptedWalletStateStore(
        path: file,
        walletId: wallet.walletId,
        network: zcash.ZcashAddressNetwork.regtest.name,
        accountFingerprint: state.accountFingerprint,
        secureStorage: secrets,
      );
      Future<void> synced() => store.save(
        ZcashPersistedWalletState(syncState: state, observedChainHeight: 42),
      );
      Future<List<UTXO>> listed() async =>
          (await MainDB.instance.getUTXOs(wallet.walletId).findAll())
            ..sort((left, right) => right.value.compareTo(left.value));
      Future<BigInt> movable() async =>
          (await wallet.movableFunds())[ZcashMovablePool.transparent]!.raw;
      String outpoint(UTXO coin) => '${coin.txid}:${coin.vout}';

      await synced();
      expect(await wallet.updateUTXOs(), isTrue);
      var coins = await listed();
      expect(coins.map((coin) => coin.value), [70000, 50000, 30000, 5000]);
      expect(coins.map((coin) => coin.isCoinbase), [true, false, false, false]);
      expect(coins.map((coin) => coin.address).toSet(), {
        state.transparent.unspentOutputs.first.address,
      });
      expect(coins.map((coin) => coin.getConfirmations(42)), [2, 3, 3, 3]);
      expect(coins.where((coin) => coin.isBlocked), isEmpty);
      // The two that are mature and worth their move can be moved.
      expect(await movable(), BigInt.from(80000));

      // The user freezes the coin of 30000. It stays frozen when the coins
      // are listed again, and is not counted with what can be moved.
      await MainDB.instance.putUTXOs([coins[2].copyWith(isBlocked: true)]);
      expect(await wallet.updateUTXOs(), isFalse);
      coins = await listed();
      expect(coins.map((coin) => coin.isBlocked), [false, false, true, false]);
      expect(await movable(), BigInt.from(50000));

      // A state that has not read the transparent addresses through the
      // tip, as after a rescan, holds none of the coins. They are not
      // listed from it: the rows stay, and the freeze with them.
      await store.save(
        ZcashPersistedWalletState(
          syncState: zcash.ZcashWalletSyncState.atBirthday(
            cursor: zcash.ZcashLightwalletdSyncCursor.origin(height: 1),
            network: zcash.ZcashAddressNetwork.regtest,
            accountFingerprint: state.accountFingerprint,
          ),
          observedChainHeight: 42,
        ),
      );
      expect(await wallet.updateUTXOs(), isFalse);
      expect((await listed()).map((coin) => coin.isBlocked), [
        false,
        false,
        true,
        false,
      ]);

      // The moves sync with the node of the fixture, which has none of
      // these coins: the wallet starts from a state of its own for them.
      await File(file).delete();

      // A move of the transparent funds leaves it where it is.
      await wallet.prepareMoveToIronwood(ZcashMovablePool.transparent);
      expect(service.requests.last.unavailableOutpoints, {outpoint(coins[2])});
      expect(service.requests.last.moveOnlyOutpoints, isNull);

      // A move of the coins chosen in coin control names them.
      service.coin = (txid: coins[1].txid, index: coins[1].vout);
      final move = await wallet.prepareCoinMoveToIronwood({outpoint(coins[1])});
      expect(service.requests.last.moveFrom, ZcashMovablePool.transparent);
      expect(service.requests.last.moveOnlyOutpoints, {outpoint(coins[1])});
      expect(service.requests.last.payments, isEmpty);
      expect(service.requests.last.unavailableOutpoints, {outpoint(coins[2])});
      expect(
        move.recipients!.single.address,
        (await wallet.getCurrentReceivingAddress())!.value,
      );

      // Once it is handed to the node its coin is on its way out, and is no
      // longer listed. The frozen coin still is.
      await wallet.confirmSend(txData: move);
      await synced();
      await wallet.updateUTXOs();
      coins = await listed();
      expect(coins.map((coin) => coin.value), [70000, 30000, 5000]);
      expect(coins.map((coin) => coin.isBlocked), [false, true, false]);
      await wallet.exit();
    });

    test('the wallet prepares a move to its own address and holds the coins '
        'of a transparent move that may have reached the node', () async {
      final client = RefusingSendClient();
      final service = TransparentMoveSendService();
      final wallet = await _wallet(client, service, 'transparent-move');
      final own = (await wallet.getCurrentReceivingAddress())!.value;
      const outpoint = '${TransparentMoveSendService.coinTxid}:1';

      // A move the node refuses holds nothing.
      client.refuse = true;
      final refused = await wallet.prepareMoveToIronwood(
        ZcashMovablePool.transparent,
      );
      expect(service.requests.single.moveFrom, ZcashMovablePool.transparent);
      expect(service.requests.single.payments, isEmpty);
      expect(service.requests.single.saplingChangeAddress, isNull);
      expect(refused.recipients!.single.address, own);
      expect(refused.recipients!.single.amount.raw, BigInt.from(40000));
      expect(refused.fee!.raw, BigInt.from(10000));
      await expectLater(
        wallet.confirmSend(txData: refused),
        throwsA(isA<ZcashBroadcastRejectedException>()),
      );
      client.refuse = false;
      // It is no longer the prepared transaction.
      await expectLater(
        wallet.confirmSend(txData: refused),
        throwsA(
          isA<ZcashSendNotSentException>().having(
            (e) => e.toString(),
            'text',
            'This transaction can no longer be sent. Go back and prepare it '
                'again.',
          ),
        ),
      );

      // Nor does one that never left the wallet.
      client.unsent = true;
      final unsent = await wallet.prepareMoveToIronwood(
        ZcashMovablePool.transparent,
      );
      expect(service.requests.last.unavailableOutpoints, isEmpty);
      await expectLater(
        wallet.confirmSend(txData: unsent),
        throwsA(isA<ZcashNotSubmittedException>()),
      );
      client.unsent = false;

      // A submission without an answer may have reached the node: the move
      // holds its coins.
      client.lose = true;
      final lost = await wallet.prepareMoveToIronwood(
        ZcashMovablePool.transparent,
      );
      expect(service.requests.last.unavailableOutpoints, isEmpty);
      // The user is told that the wallet sends it again, as for a send.
      final unanswered = isA<ZcashSendUnansweredException>().having(
        (error) => error.expiryHeight,
        'expiryHeight',
        83,
      );
      await expectLater(wallet.confirmSend(txData: lost), throwsA(unanswered));
      // It stays prepared: confirming it again submits it again.
      await expectLater(wallet.confirmSend(txData: lost), throwsA(unanswered));
      expect(client.attempts, 4);
      client.lose = false;
      // While the confirmation view holds it, a refresh leaves it there.
      await wallet.updateTransactions();
      expect(client.attempts, 4);
      // The user leaves the view, and the next refresh hands it to the node
      // again. A refusal leaves it to the refresh after, until the node
      // takes it.
      await wallet.cancelSend(txData: lost);
      client.refuse = true;
      await wallet.updateTransactions();
      expect(client.attempts, 5);
      client.refuse = false;
      await wallet.updateTransactions();
      expect(client.attempts, 6);
      expect(client.submitted.single, Uint8List.fromList([0, 255, 32]));
      await wallet.updateTransactions();
      expect(client.attempts, 6);
      final again = await wallet.prepareMoveToIronwood(
        ZcashMovablePool.transparent,
      );
      expect(service.requests.last.unavailableOutpoints, {outpoint});

      // The fixture prepares the same transaction again. Confirmed once the
      // node took it, it is sent, and the node is handed nothing more,
      // whatever it would answer: its coins stay held.
      client.refuse = true;
      await wallet.confirmSend(txData: again);
      expect(client.attempts, 6);
      client.refuse = false;
      await wallet.prepareMoveToIronwood(ZcashMovablePool.transparent);
      expect(service.requests.last.unavailableOutpoints, {outpoint});
      await wallet.exit();
    });

    test('a move whose node changes while its record is written is not '
        'submitted and frees its coins', () async {
      final client = RefusingSendClient();
      final service = _ArmingMoveSendService();
      final secrets = _PendingKeyAsyncHook();
      final wallet = await _wallet(
        client,
        service,
        'move-node-change-record',
        secureStorage: secrets,
      );
      final prepared = await wallet.prepareMoveToIronwood(
        ZcashMovablePool.transparent,
      );
      const outpoint = '${TransparentMoveSendService.coinTxid}:1';
      // The node changes as the record of the move is read for its write.
      service.onSubmitting = () => secrets.beforePendingRead = () async {
        secrets.beforePendingRead = null;
        await wallet.updateNode();
      };

      await expectLater(
        wallet.confirmSend(txData: prepared),
        throwsA(isA<ZcashNotSubmittedException>()),
      );
      expect(client.attempts, 0);
      expect(client.submitted, isEmpty);
      // The record of the move is gone: its coin is free.
      await wallet.prepareMoveToIronwood(ZcashMovablePool.transparent);
      expect(service.requests.last.unavailableOutpoints, isNot({outpoint}));
      expect(service.requests.last.unavailableOutpoints, isEmpty);
      await wallet.exit();
    });

    test('a move without an answer that a block holds is sent when it is '
        'confirmed again after the node changed', () async {
      final client = _CoinSendClient();
      final service = TransparentMoveSendService();
      final wallet = await _wallet(client, service, 'move-mined-again');
      client.lose = true;
      final lost = await wallet.prepareMoveToIronwood(
        ZcashMovablePool.transparent,
      );
      await expectLater(
        wallet.confirmSend(txData: lost),
        throwsA(isA<ZcashSendUnansweredException>()),
      );
      client.lose = false;
      // A block holds it, and the history lists it.
      client.coins = [(txid: lost.txid!, index: 0, value: 40000)];
      await wallet.updateNode();
      await wallet.updateTransactions();
      final sent = await wallet.confirmSend(txData: lost);
      expect(sent.txid, lost.txid);
      expect(client.attempts, 1);
      await wallet.exit();
    });

    test('a move confirmed again after a submission without an answer is '
        'sent when the node says it has it', () async {
      final client = RefusingSendClient();
      final service = TransparentMoveSendService();
      final wallet = await _wallet(client, service, 'move-again');

      client.lose = true;
      final lost = await wallet.prepareMoveToIronwood(
        ZcashMovablePool.transparent,
      );
      await expectLater(
        wallet.confirmSend(txData: lost),
        throwsA(isA<ZcashSendUnansweredException>()),
      );
      client.lose = false;

      // The first submission reached the node, which refuses the copy and
      // says why: the move is sent, and not refused.
      client
        ..refuse = true
        ..refusal = 'transaction already exists in mempool';
      final confirmed = await wallet.confirmSend(txData: lost);
      expect(confirmed.txid, lost.txid);
      final handed = client.attempts;
      // It is no longer prepared: confirmed once more it is told as sent,
      // and neither that nor a refresh hands it over again.
      expect((await wallet.confirmSend(txData: lost)).txid, lost.txid);
      await wallet.updateTransactions();
      expect(client.attempts, handed);
      await wallet.exit();
    });

    test('a move a refresh hands to the node again is not handed over once '
        'more when the node says it has it', () async {
      final client = RefusingSendClient();
      final wallet = await _wallet(
        client,
        TransparentMoveSendService(),
        'move-refreshed-has-it',
      );

      client.lose = true;
      final lost = await wallet.prepareMoveToIronwood(
        ZcashMovablePool.transparent,
      );
      await expectLater(
        wallet.confirmSend(txData: lost),
        throwsA(isA<ZcashSendUnansweredException>()),
      );
      await wallet.cancelSend(txData: lost);
      client
        ..lose = false
        ..refuse = true
        ..refusal = 'transaction already exists in mempool';
      await wallet.updateTransactions();
      expect(client.attempts, 2);
      await wallet.updateTransactions();
      expect(client.attempts, 2);
      await wallet.exit();
    });

    test('the wallet reports the blocks a move reads and drops a move that '
        'was cancelled', () async {
      final client = RefusingSendClient();
      final service = TransparentMoveSendService();
      final wallet = await _wallet(client, service, 'cancelled-move');

      // What the preparation reports reaches the caller.
      final progress = <(int, int)>[];
      service.whilePreparing = (request) =>
          request.onWitnessProgress!(1000, 4000);
      final kept = await wallet.prepareMoveToIronwood(
        ZcashMovablePool.transparent,
        onWitnessProgress: (scanned, total) => progress.add((scanned, total)),
        cancellation: ZcashPreparationCancellation(),
      );
      expect(progress, [(1000, 4000)]);

      // Cancelled before it started: nothing is prepared, and the move
      // prepared before stays the prepared one.
      await expectLater(
        wallet.prepareMoveToIronwood(
          ZcashMovablePool.transparent,
          cancellation: ZcashPreparationCancellation()..cancel(),
        ),
        throwsA(isA<ZcashPreparationCancelledException>()),
      );
      expect(service.requests, hasLength(1));

      // Cancelled while blocks are read: the reading is stopped where it
      // reports, and nothing is told to the caller any more.
      final reading = ZcashPreparationCancellation();
      service.whilePreparing = (request) {
        reading.cancel();
        request.onWitnessProgress!(2000, 4000);
        fail('the move went on');
      };
      await expectLater(
        wallet.prepareMoveToIronwood(
          ZcashMovablePool.transparent,
          onWitnessProgress: (scanned, total) => progress.add((scanned, total)),
          cancellation: reading,
        ),
        throwsA(isA<ZcashPreparationCancelledException>()),
      );
      expect(progress, [(1000, 4000)]);

      // Cancelled after the last block, while the transaction is proved: it
      // is prepared all the same, and dropped.
      final proving = ZcashPreparationCancellation();
      service.whilePreparing = (_) => proving.cancel();
      await expectLater(
        wallet.prepareMoveToIronwood(
          ZcashMovablePool.transparent,
          cancellation: proving,
        ),
        throwsA(isA<ZcashPreparationCancelledException>()),
      );
      expect(service.requests, hasLength(3));
      // The fixture prepares the same transaction each time: the first one
      // would be taken for it if it were still held.
      await expectLater(
        wallet.confirmSend(txData: kept),
        throwsA(
          isA<ZcashSendNotSentException>().having(
            (e) => e.toString(),
            'text',
            'This transaction can no longer be sent. Go back and prepare it '
                'again.',
          ),
        ),
      );
      expect(client.attempts, 0);

      // Its proof is shown as a send's is.
      final shown = <String?>[];
      void show() => shown.add(wallet.preparationProgress.value);
      wallet.preparationProgress.addListener(show);
      service.whilePreparing = (request) => request.onProving!();
      await wallet.prepareMoveToIronwood(ZcashMovablePool.transparent);
      wallet.preparationProgress.removeListener(show);
      expect(shown, ['Proving the transaction', null]);
      await wallet.exit();
    });

    test('a move whose coins another transaction spent leaves the balance '
        'and the history', () async {
      final client = _CoinSendClient();
      final wallet = await _wallet(
        client,
        TransparentMoveSendService(),
        'move-spent-elsewhere',
      );
      Future<Balance> balance() async {
        await wallet.updateBalance();
        return wallet.info.cachedBalance;
      }

      Future<List<String>> history() => MainDB.instance.isar.transactionV2s
          .where()
          .walletIdEqualTo(wallet.walletId)
          .txidProperty()
          .findAll();

      // The wallet holds the coin of the move.
      client.coins = [
        (txid: TransparentMoveSendService.coinTxid, index: 1, value: 50000),
      ];
      await wallet.updateTransactions();
      final move = await wallet.prepareMoveToIronwood(
        ZcashMovablePool.transparent,
      );
      await wallet.confirmSend(txData: move);
      await wallet.updateTransactions();
      // While no block holds it, the fee leaves the total and what it moves
      // is pending.
      var moving = await balance();
      expect(moving.total.raw, BigInt.from(40000));
      expect(moving.pendingSpendable.raw, BigInt.from(40000));
      expect(moving.blockedTotal.raw, BigInt.zero);
      expect(await history(), contains(move.txid));

      // Another transaction spends the coin, from another wallet of the same
      // seed: the move is never mined.
      client.coins = [];
      await wallet.updateTransactions();
      moving = await balance();
      expect(moving.total.raw, BigInt.zero);
      expect(moving.pendingSpendable.raw, BigInt.zero);
      expect(moving.blockedTotal.raw, BigInt.zero);
      expect(await history(), isNot(contains(move.txid)));
      await wallet.exit();
    });

    test('a send and a move that expired before a block held them stay '
        'listed, as expired', () async {
      final secrets = MemorySecrets();
      final wallet = await _wallet(
        SendClient(),
        RecordingSendService(),
        'expired-listed',
        secureStorage: secrets,
      );
      final metadata = zcash.deriveNativeAccountMetadata(
        seedHex: zcash.nativeMnemonicToSeed(phrase).seedHex,
        network: zcash.ZcashNetwork.mainnet,
      );
      final store = ZcashEncryptedPendingSendStore(
        path: path.join(
          (await StackFileSystem.applicationRootDirectory()).path,
          'zcash',
          '${wallet.walletId}.pending',
        ),
        walletId: wallet.walletId,
        network: zcash.ZcashNetwork.mainnet.ffiLabel,
        accountFingerprint: metadata.fingerprint,
        secureStorage: secrets,
      );
      final sendTxid = 'aa' * 32;
      final moveTxid = '77' * 32;
      // Both could be mined up to block 41. The chain is at 42.
      await store.save(
        zcash.IronwoodPendingSendState.fromJson({
          'pending_send_state_version': 2,
          'records': [
            {
              'pending_send_version': 3,
              'transaction': '00',
              'txid': sendTxid,
              'selected_nullifiers': ['11' * 32],
              'source_pool': 'ironwood',
              'recipient': 'u1destination',
              'actual_destination_pool': 'ironwood',
              'amount_zatoshis': 40000,
              'fee_zatoshis': 10000,
              'expiry_height': 42,
              'created_height': 1,
              'broadcast_state': 'indeterminate',
              'payment_outputs': [
                {
                  'encoded_recipient': 'u1destination',
                  'receiver_address': 'u1destination',
                  'actual_destination_pool': 'ironwood',
                  'amount_zatoshis': 40000,
                },
              ],
            },
          ],
        }),
      );
      await store.updateMoves(
        (moves) => moves[moveTxid] = const ZcashMoveRecord(
          feeZatoshis: 10000,
          expiryHeight: 42,
          movedZatoshis: 40000,
        ),
      );
      Future<Map<String, TransactionV2>> listed() async => {
        for (final row
            in await MainDB.instance.isar.transactionV2s
                .where()
                .walletIdEqualTo(wallet.walletId)
                .findAll())
          row.txid: row,
      };

      await wallet.updateTransactions();
      var rows = await listed();
      expect(rows.keys.toSet(), {sendTxid, moveTxid});
      expect(rows.values.map((row) => row.isExpired), everyElement(isTrue));
      final times = {for (final row in rows.values) row.txid: row.timestamp};

      // A send clears what an earlier one left behind, and a refresh
      // follows: they stay, from when they were first listed.
      await wallet.cancelSend(
        txData: await wallet.prepareSend(
          txData: TxData(
            recipients: [
              TxRecipient(
                address: (await wallet.getCurrentReceivingAddress())!.value,
                amount: Amount(rawValue: BigInt.from(40000), fractionDigits: 8),
                isChange: false,
                addressType: AddressType.zcashUnified,
              ),
            ],
          ),
        ),
      );
      await wallet.updateTransactions();
      rows = await listed();
      expect({for (final row in rows.values) row.txid: row.timestamp}, times);
      expect(rows.values.map((row) => row.isExpired), everyElement(isTrue));
      expect((await store.load()).records.single.txid, sendTxid);
      await wallet.exit();
    });

    test('a cancelled move stops waiting for the download and the refresh, '
        'and leaves the send lock to the next one', () async {
      final client = RefusingSendClient();
      final service = TransparentMoveSendService();
      final download = Completer<zcash.SaplingProvingParameters>();
      final wallet = await _wallet(
        client,
        service,
        'cancelled-move-waits',
        saplingParameterResolver: () => download.future,
      );

      // Waiting for the parameters: it stops at once, and the download
      // goes on. The timeouts are for a wait that never ends, and leave a
      // loaded machine its time.
      final waitingForDownload = ZcashPreparationCancellation();
      final first = wallet.prepareMoveToIronwood(
        ZcashMovablePool.sapling,
        cancellation: waitingForDownload,
      );
      waitingForDownload.cancel();
      await expectLater(
        first.timeout(const Duration(seconds: 10)),
        throwsA(isA<ZcashPreparationCancelledException>()),
      );
      expect(service.requests, isEmpty);

      // Waiting for a refresh under the send lock: it stops at once, the
      // refresh goes on, and the next move takes the lock without waiting
      // for the cancelled one.
      final entered = Completer<void>();
      final release = Completer<void>();
      client
        ..nextTipHeightEntered = entered
        ..nextTipHeightGate = release.future;
      final waitingForRefresh = ZcashPreparationCancellation();
      final second = wallet.prepareMoveToIronwood(
        ZcashMovablePool.transparent,
        cancellation: waitingForRefresh,
      );
      await entered.future.timeout(const Duration(seconds: 10));
      waitingForRefresh.cancel();
      await expectLater(
        second.timeout(const Duration(seconds: 10)),
        throwsA(isA<ZcashPreparationCancelledException>()),
      );
      expect(service.requests, isEmpty);
      final third = wallet.prepareMoveToIronwood(ZcashMovablePool.transparent);
      release.complete();
      await third.timeout(const Duration(seconds: 10));
      expect(service.requests, hasLength(1));
      download.completeError(StateError('not needed'));
      await wallet.exit();
    });

    test('a move from Sapling fetches the Sapling parameters before it '
        'takes the send lock', () async {
      final fetching = Completer<void>();
      final fetched = Completer<zcash.SaplingProvingParameters>();
      final service = TransparentMoveSendService();
      final wallet = await _wallet(
        SendClient(),
        service,
        'sapling-move-parameters-first',
        saplingParameterResolver: () {
          fetching.complete();
          return fetched.future;
        },
      );

      // A move of transparent coins has no Sapling part: no download.
      await wallet.prepareMoveToIronwood(ZcashMovablePool.transparent);
      expect(fetching.isCompleted, isFalse);

      final preparing = wallet.prepareMoveToIronwood(ZcashMovablePool.sapling);
      await fetching.future;
      await wallet.exit().timeout(const Duration(seconds: 1));
      fetched.completeError(StateError('the download failed'));
      await expectLater(preparing, throwsStateError);
      expect(service.requests, hasLength(1));
    });

    group('a step of a ZIP 318 migration', () {
      const activation = 40;
      final zip318 = zcash.Zip318Parameters.forNetwork(
        zcash.ZcashConsensusNetwork.regtest,
        regtestNu63ActivationHeight: activation,
      );

      zcash.IronwoodBuildResult built(
        zcash.Zip318TransferPlan plan, {
        int? fee,
      }) => zcash.IronwoodBuildResult(
        network: zcash.ZcashAddressNetwork.regtest,
        transactionHex: '0a0b',
        txid: 'ab' * 32,
        version: 'v6',
        expiryHeight: plan.expiryHeight,
        feeZatoshis: fee ?? plan.feeZatoshis,
        feeRule: 'zip317',
        proofValidity: 'real',
        ironwoodAnchor: plan.ironwoodAnchorHex,
        ironwoodAnchorSource: 'anchor',
        vin: 0,
        vout: 0,
        ironwoodActions: 1,
        totalInputZatoshis: plan.funding.note.value,
        nonIronwoodOutputZatoshis: 0,
        ironwoodOutputZatoshis: plan.ironwoodOutputZatoshis,
        rng: 'os',
      );

      ZcashMigrationBuildRequest buildRequest({
        required zcash.ZcashWalletSyncState state,
        required ZcashLightwalletdSyncClient client,
        required ZcashScanExecutor scanExecutor,
        int tip = 500,
        int broadcast = 450,
        int? expiry,
        void Function(int scannedBlocks, int totalBlocks)? onWitnessProgress,
      }) => ZcashMigrationBuildRequest(
        network: zcash.ZcashNetwork.regtest,
        state: state,
        syncClient: client,
        scanExecutor: scanExecutor,
        seedHex: '00' * 64,
        chainHeight: tip,
        broadcastHeight: broadcast,
        expiryHeight:
            expiry ??
            zcash.Zip318Schedule.canonicalExpiryHeight(broadcast, zip318),
        regtestNu63ActivationHeight: activation,
        onWitnessProgress: onWitnessProgress,
      );

      test('a transfer is anchored at a shared boundary, witnessed there and '
          'built to its schedule from one note of exactly its amount and '
          'fee', () async {
        // The note of 1 ZEC and its fee, from block 21.
        final state = _orchardFundedState(secondNote: 100015000);
        final note = state.orchard.notes[1];
        final client = MoveChainClient()..orchardTree = true;
        final scans = WitnessScanExecutor(
          notes: [_witnessed(note)],
          pool: 'orchard',
        );
        final plans = <zcash.Zip318TransferPlan>[];
        final read = <(int, int)>[];
        final step =
            await ZcashNativeOrchardMigrationBuilder(
              witnessChunkBlocks: 100,
              random: Random(7),
              transferBuilder: (plan) {
                plans.add(plan);
                return built(plan);
              },
            ).buildTransfer(
              buildRequest(
                state: state,
                client: client,
                scanExecutor: scans,
                onWitnessProgress: (scanned, total) =>
                    read.add((scanned, total)),
              ),
              note: note,
              denominationZatoshis: 100000000,
            );

        // At block 500 the boundaries are 144, 288 and 432. The newest is
        // never used, so the anchor is one of the other two.
        final plan = plans.single;
        expect(plan.anchorHeight, anyOf(144, 288));
        final blocks = plan.anchorHeight - 21 + 1;
        expect(read.first, (100, blocks));
        expect(read.last, (blocks, blocks));
        expect(client.treeHeights.first, plan.anchorHeight);
        // The note is found again from its block, and the scan ends at the
        // anchor, not at the tip.
        expect(client.ranges.first.$1, 21);
        expect(
          client.ranges.every((range) => range.$2 <= plan.anchorHeight),
          isTrue,
        );
        final envelope = scans.envelopes.first;
        expect(envelope.includeOrchardWitnesses, isTrue);
        expect(envelope.includeSaplingWitnesses, isFalse);

        // One note in, all of it to Ironwood but the fee, no change.
        expect(plan.funding.note.nullifier, note.nullifier);
        expect(plan.funding.note.witness, isNotNull);
        expect(plan.orchardAnchorHex, 'aa' * 32);
        expect(plan.ironwoodAnchorHex, 'bb' * 32);
        expect(plan.ironwoodOutputZatoshis, 100000000);
        expect(plan.orchardChangeZatoshis, isNull);
        // To the wallet's internal Ironwood address, as ZIP 318 asks.
        expect(plan.recipientAddress, isNull);
        expect(plan.targetHeight, 501);
        expect(
          plan.expiryHeight,
          zcash.Zip318Schedule.canonicalExpiryHeight(450, zip318),
        );
        expect(step.txid, 'ab' * 32);
        expect(step.transactionHex, '0a0b');
        expect(step.feeZatoshis, 15000);
      });

      test('an Ironwood tree without notes anchors the output at the empty '
          'root', () async {
        final state = _orchardFundedState(secondNote: 100015000);
        final plans = <zcash.Zip318TransferPlan>[];
        await ZcashNativeOrchardMigrationBuilder(
          random: Random(7),
          transferBuilder: (plan) {
            plans.add(plan);
            return built(plan);
          },
        ).buildTransfer(
          buildRequest(
            state: state,
            client: EmptyIronwoodChainClient()..orchardTree = true,
            scanExecutor: WitnessScanExecutor(
              notes: [_witnessed(state.orchard.notes[1])],
              pool: 'orchard',
            ),
          ),
          note: state.orchard.notes[1],
          denominationZatoshis: 100000000,
        );
        expect(
          plans.single.ironwoodAnchorHex,
          zcash.orchardFamilyEmptyTreeRootHex,
        );
      });

      test('a transfer waits for an anchor boundary, and is refused from a '
          'note of another amount and when it is not built to its '
          'schedule', () async {
        final state = _orchardFundedState(secondNote: 100015000);
        final exact = state.orchard.notes[1];
        var builds = 0;
        Future<ZcashBuiltMigrationStep> build({
          zcash.ZcashScannedNote? note,
          int tip = 500,
          int broadcast = 450,
          int? fee,
          bool orchardTree = true,
        }) {
          final funding = note ?? exact;
          return ZcashNativeOrchardMigrationBuilder(
            random: Random(7),
            transferBuilder: (plan) {
              builds++;
              return built(plan, fee: fee);
            },
          ).buildTransfer(
            buildRequest(
              state: state,
              client: MoveChainClient()..orchardTree = orchardTree,
              scanExecutor: WitnessScanExecutor(
                notes: [_witnessed(funding)],
                pool: 'orchard',
              ),
              tip: tip,
              broadcast: broadcast,
            ),
            note: funding,
            denominationZatoshis: 100000000,
          );
        }

        // At block 200 the only boundary is the newest one, which is never
        // used: the transfer waits.
        await expectLater(
          build(tip: 200, broadcast: 150),
          throwsA(isA<ZcashMigrationNotYetException>()),
        );
        // A note that holds more than the amount and its fee funds no
        // transfer: ZIP 318 spends one note of exactly that.
        await expectLater(
          build(note: state.orchard.notes.first),
          throwsStateError,
        );
        expect(builds, 0);
        // A builder that charges another fee.
        await expectLater(build(fee: 20000), throwsStateError);
        expect(builds, 1);
      });

      test('a preparation spends its notes at the usual depth below the tip '
          'into the amounts of its plan, in 16 actions', () async {
        final state = _orchardFundedState();
        final notes = state.orchard.notes.take(2).toList();
        final client = MoveChainClient()..orchardTree = true;
        final scans = WitnessScanExecutor(
          notes: [for (final note in notes) _witnessed(note)],
          pool: 'orchard',
        );
        final asked =
            <
              ({
                int targetHeight,
                int expiryHeight,
                List<zcash.ZcashScannedNote> notes,
                String anchorHex,
                List<int> outputs,
              })
            >[];
        zcash.Zip318PreparationBuildResult result(
          ({
            int targetHeight,
            int expiryHeight,
            List<zcash.ZcashScannedNote> notes,
            String anchorHex,
            List<int> outputs,
          })
          request, {
          int fee = 80000,
          int actions = 16,
        }) {
          asked.add(request);
          return zcash.Zip318PreparationBuildResult(
            transactionHex: '0b0c',
            txid: 'bc' * 32,
            expiryHeight: request.expiryHeight,
            feeZatoshis: fee,
            orchardActions: actions,
          );
        }

        const outputs = [200015000, 100015000, 70450500];
        final step =
            await ZcashNativeOrchardMigrationBuilder(preparationBuilder: result)
                .buildPreparation(
                  buildRequest(
                    state: state,
                    client: client,
                    scanExecutor: scans,
                    tip: 100,
                    broadcast: 100,
                  ),
                  notes: notes,
                  outputs: outputs,
                );
        final request = asked.single;
        // Anchored where a send would be, three blocks below the tip, and
        // read no further.
        expect(client.treeHeights.last, 100 - zcashAnchorDepth);
        expect(
          client.ranges.every((range) => range.$2 <= 100 - zcashAnchorDepth),
          isTrue,
        );
        expect(request.anchorHex, 'aa' * 32);
        expect(request.targetHeight, 101);
        expect(
          request.expiryHeight,
          zcash.Zip318Schedule.canonicalExpiryHeight(100, zip318),
        );
        expect(request.notes.map((note) => note.nullifier), [
          for (final note in notes) note.nullifier,
        ]);
        expect(request.notes.every((note) => note.witness != null), isTrue);
        expect(request.outputs, outputs);
        expect(step.txid, 'bc' * 32);
        expect(step.feeZatoshis, 80000);

        // A note younger than the anchor waits.
        await expectLater(
          ZcashNativeOrchardMigrationBuilder(preparationBuilder: result)
              .buildPreparation(
                buildRequest(
                  state: state,
                  client: MoveChainClient()..orchardTree = true,
                  scanExecutor: scans,
                  tip: 21 + zcashAnchorDepth - 1,
                  broadcast: 21,
                ),
                notes: notes,
                outputs: outputs,
              ),
          throwsA(isA<ZcashMigrationNotYetException>()),
        );
        // One that is not built to its plan is refused.
        for (final wrong in [
          (fee: 15000, actions: 16),
          (fee: 80000, actions: 2),
        ]) {
          await expectLater(
            ZcashNativeOrchardMigrationBuilder(
              preparationBuilder: (request) =>
                  result(request, fee: wrong.fee, actions: wrong.actions),
            ).buildPreparation(
              buildRequest(
                state: state,
                client: MoveChainClient()..orchardTree = true,
                scanExecutor: scans,
                tip: 100,
                broadcast: 100,
              ),
              notes: notes,
              outputs: outputs,
            ),
            throwsStateError,
          );
        }
      });
    });

    group('the wallet migrates its Orchard funds', () {
      /// A plan for the notes of [_orchardFundedState] with a second note of
      /// 1 ZEC and its fee: one preparation splits the note of 3.7006 ZEC
      /// at block 40, a transfer of 2 ZEC from it at block 41, one of 1 ZEC
      /// from the second note as it is at block 41, and one of 0.5 ZEC from
      /// the preparation at block 45.
      zcash.Zip318MigrationPlan plan({
        required String network,
        required List<int> noteValues,
        required int tipHeight,
        int? regtestNu63ActivationHeight,
      }) => zcash.Zip318MigrationPlan.fromJson({
        'transfers': [
          {
            'denomination_zatoshis': 200000000,
            'funding_zatoshis': 200015000,
            'broadcast_height': 41,
            'expiry_height': 144,
          },
          {
            'denomination_zatoshis': 50000000,
            'funding_zatoshis': 50015000,
            'broadcast_height': 45,
            'expiry_height': 144,
          },
          {
            'denomination_zatoshis': 100000000,
            'funding_zatoshis': 100015000,
            'broadcast_height': 41,
            'expiry_height': 144,
          },
        ],
        'preparation': [
          [
            {
              'broadcast_height': 40,
              'expiry_height': 144,
              'inputs': [
                {'wallet': 0, 'value_zatoshis': 370060500},
              ],
              'outputs': [
                {'kind': 'funding', 'value_zatoshis': 200015000},
                {'kind': 'funding', 'value_zatoshis': 50015000},
                {'kind': 'change', 'value_zatoshis': 119950500},
              ],
            },
          ],
        ],
        'direct_funding': [
          {'wallet': 1},
        ],
        'residual_zatoshis': 119950500,
        'transfer_fee_zatoshis': 15000,
        'preparation_fee_zatoshis': 80000,
        'migrated_zatoshis': 350000000,
      });

      /// A wallet of [_orchardFundedState] whose migrations are planned by
      /// [plan] and built by [builder], whose broadcasts start as soon as a
      /// sync ends, and whose connections are told in [endpoints]. One
      /// without a [migration] has synced once since it was opened, unless
      /// [synced] says otherwise.
      Future<(ZcashWallet, ZcashEncryptedPendingSendStore)> migrating(
        String id,
        SendClient client, {
        required _MigrationBuilder builder,
        zcash.ZcashWalletSyncState? state,
        ZcashMigrationRecord? migration,
        List<ZcashEndpoint>? endpoints,
        Prefs? prefs,
        List<List<int>>? planned,
        bool? synced,
        zcash.Zip318MigrationPlan Function()? planner,
      }) async {
        final opened = await _orchardWallet(
          id,
          RecordingSendService(),
          client,
          state: state ?? _orchardFundedState(secondNote: 100015000),
          migration: migration,
          endpoints: endpoints,
          prefs: prefs,
        );
        opened.$1
          ..configureRoute((_) => null)
          ..configureOrchardMigration(
            builder: builder,
            planner:
                ({
                  required String network,
                  required List<int> noteValues,
                  required int tipHeight,
                  int? regtestNu63ActivationHeight,
                }) {
                  planned?.add([
                    tipHeight,
                    regtestNu63ActivationHeight ?? -1,
                    ...noteValues,
                  ]);
                  return planner?.call() ??
                      plan(
                        network: network,
                        noteValues: noteValues,
                        tipHeight: tipHeight,
                      );
                },
            random: Random(5),
            timing: (fromSync: 0, toSync: 0, coolDown: 0),
          );
        // A plan waits for a sync since the wallet was opened. Without a
        // migration, that sync follows none.
        if (synced ?? migration == null) await opened.$1.refresh();
        return opened;
      }

      Future<ZcashMigrationRecord?> settled(
        ZcashEncryptedPendingSendStore store,
        bool Function(ZcashMigrationRecord? record) done,
      ) async {
        for (var i = 0; i < 200; i++) {
          final record = await store.loadOrchardMigration();
          if (done(record)) return record;
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        fail('the migration did not get there');
      }

      test('a migration is planned from the last sync, without one, and '
          'starts once it is confirmed', () async {
        final client = _CountingSendClient();
        final planned = <List<int>>[];
        final (wallet, store) = await migrating(
          'migration-plan',
          client,
          builder: _MigrationBuilder(),
          planned: planned,
        );
        final notes = _orchardFundedState(secondNote: 100015000).orchard.notes;
        final status = await wallet.orchardMigration();
        expect(status.orchardZatoshis, 370060500 + 100015000);
        expect(status.record, isNull);
        expect(status.chainHeight, 42);

        final tips = client.tipHeightCalls;
        final syncs = client.transparentRefreshes;
        final proposal = await wallet.proposeOrchardMigration();
        expect(client.tipHeightCalls, tips);
        expect(client.transparentRefreshes, syncs);
        // From the largest note down, at the tip of the last sync.
        expect(planned.single, [42, 30, 370060500, 100015000, 0]);
        expect(proposal.orchardZatoshis, 470075500);
        expect(proposal.migratedZatoshis, 350000000);
        expect(proposal.feeZatoshis, 125000);
        expect(proposal.remainingZatoshis, 470075500 - 350000000 - 125000);
        final steps = proposal.record.steps;
        expect(steps.map((step) => step.kind), [
          ZcashMigrationStepKind.preparation,
          ZcashMigrationStepKind.transfer,
          ZcashMigrationStepKind.transfer,
          ZcashMigrationStepKind.transfer,
        ]);
        expect(steps.first.inputs.single.nullifier, notes.first.nullifier);
        expect(steps.first.outputs, [200015000, 50015000, 119950500]);
        expect(steps.map((step) => step.broadcastHeight), [40, 41, 41, 45]);
        // Nothing is kept until the user agrees.
        expect(await store.loadOrchardMigration(), isNull);

        await wallet.startOrchardMigration(proposal);
        final started = (await store.loadOrchardMigration())!;
        // What became due while the user read it moves later with the rest.
        expect(started.steps.map((step) => step.broadcastHeight), [
          42,
          43,
          43,
          47,
        ]);
        expect(started.shiftedBlocks, isNull);
        expect(
          started.steps.every(
            (step) => step.state == ZcashMigrationStepState.planned,
          ),
          isTrue,
        );
        expect(client.submitted, isEmpty);
        await expectLater(
          wallet.proposeOrchardMigration(),
          throwsA(
            isA<ZcashMoveException>().having(
              (e) => e.message,
              'message',
              'A migration is under way.',
            ),
          ),
        );
        await wallet.exit();
      });

      test('Plan waits for a sync since the wallet was opened, and for a '
          'sync under way, as after a restore', () async {
        final client = _CountingSendClient();
        final planned = <List<int>>[];
        final (wallet, _) = await migrating(
          'migration-plan-unsynced',
          client,
          builder: _MigrationBuilder(),
          planned: planned,
          synced: false,
        );
        Matcher refused(String message) => throwsA(
          isA<ZcashMoveException>().having(
            (e) => e.message,
            'message',
            message,
          ),
        );
        await expectLater(
          wallet.proposeOrchardMigration(),
          refused(
            'The wallet has not synced since it was opened. Try again once it '
            'has.',
          ),
        );
        expect(planned, isEmpty);
        await wallet.refresh();
        await wallet.refreshMutex.acquire();
        await expectLater(
          wallet.proposeOrchardMigration(),
          refused(
            'The wallet is syncing or sending. Try again once it is done.',
          ),
        );
        wallet.refreshMutex.release();
        await wallet.proposeOrchardMigration();
        expect(planned, hasLength(1));
        await wallet.exit();
      });

      test('Plan says so when the Orchard notes are too many and too small '
          'to gather into a transfer', () async {
        final (wallet, _) = await migrating(
          'migration-unfundable',
          _CountingSendClient(),
          builder: _MigrationBuilder(),
          planner: () => throw StateError(
            'unfundable_split: the Orchard notes cannot fund any transfer of '
            'the balance',
          ),
        );
        await expectLater(
          wallet.proposeOrchardMigration(),
          throwsA(
            isA<ZcashMoveException>().having(
              (e) => e.message,
              'message',
              startsWith(
                'The Orchard funds are spread over too many small notes',
              ),
            ),
          ),
        );
        await wallet.exit();
      });

      test('a sync builds the step that is due and hands nothing to the '
          'node, and a broadcast after it sends it over a connection of its '
          'own', () async {
        final client = _CountingSendClient();
        final builder = _MigrationBuilder();
        final endpoints = <ZcashEndpoint>[];
        final (wallet, store) = await migrating(
          'migration-build',
          client,
          builder: builder,
          endpoints: endpoints,
        );
        await wallet.startOrchardMigration(
          await wallet.proposeOrchardMigration(),
        );
        final notes = _orchardFundedState(secondNote: 100015000).orchard.notes;

        // Holding the refresh lock keeps the broadcast from starting.
        await wallet.refresh();
        final built = (await store.loadOrchardMigration())!;
        expect(builder.calls, ['preparation ${notes.first.nullifier} at 42']);
        expect(builder.outputs.single, [200015000, 50015000, 119950500]);
        final preparation = built.steps.first;
        expect(preparation.state, ZcashMigrationStepState.built);
        expect(preparation.txid, 'e101' * 16);
        expect(preparation.spends, [notes.first.nullifier]);
        expect(
          built.steps
              .skip(1)
              .every((step) => step.state == ZcashMigrationStepState.planned),
          isTrue,
        );
        // The broadcast comes after the sync, alone.
        final sent = await settled(
          store,
          (record) => record!.steps.first.answered,
        );
        expect(sent!.steps.first.state, ZcashMigrationStepState.sent);
        expect(client.submitted, hasLength(1));
        expect(client.submitted.single, [0x0e, 0x01]);
        final moves = await store.loadMoves();
        expect(moves.keys, [preparation.txid]);
        expect(moves.values.single.pool, 'orchard');
        expect(moves.values.single.movedZatoshis, 0);
        expect(moves.values.single.feeZatoshis, 80000);
        // Over a connection of its own, which no other connection shares a
        // circuit with when it goes through Tor.
        final broadcast = endpoints.last;
        expect(broadcast.isolation, matches(RegExp(r'^[0-9a-f]{32}$')));
        expect(
          endpoints.where((endpoint) => endpoint.isolation != null),
          hasLength(1),
        );
        // It reads the node's tip to check it is on the right chain, and
        // nothing of the wallet's.
        expect(client.transparentRefreshesAfterSubmit, 0);
        await wallet.exit();
      });

      test('a broadcast that finds a sync under way waits for it', () async {
        final client = _CountingSendClient();
        final (wallet, store) = await migrating(
          'migration-wait',
          client,
          builder: _MigrationBuilder(),
        );
        await wallet.startOrchardMigration(
          await wallet.proposeOrchardMigration(),
        );
        await wallet.refresh();
        // A sync, or another broadcast, holds the lock.
        await wallet.refreshMutex.acquire();
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(client.submitted, isEmpty);
        expect(
          (await store.loadOrchardMigration())!.steps.first.state,
          ZcashMigrationStepState.built,
        );
        wallet.refreshMutex.release();
        await settled(store, (record) => record!.steps.first.answered);
        expect(client.submitted, hasLength(1));
        await wallet.exit();
      });

      test('with Tor on, a broadcast waits for Tor', () async {
        final client = _CountingSendClient();
        final (wallet, store) = await migrating(
          'migration-tor',
          client,
          builder: _MigrationBuilder(),
          prefs: _TorPrefs(),
        );
        await wallet.startOrchardMigration(
          await wallet.proposeOrchardMigration(),
        );
        await wallet.refresh();
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(client.submitted, isEmpty);
        // Send now says why it sent nothing.
        await expectLater(
          wallet.sendOrchardMigrationNow(),
          throwsA(
            isA<ZcashMoveException>().having(
              (e) => e.message,
              'message',
              'Tor is not connected. The transaction is sent through Tor once '
                  'it is.',
            ),
          ),
        );
        expect(client.submitted, isEmpty);
        expect(
          (await store.loadOrchardMigration())!.steps.first.state,
          ZcashMigrationStepState.built,
        );
        await wallet.exit();
      });

      test('with the app set to sync on Wi-Fi only, a broadcast waits for '
          'Wi-Fi', () async {
        var onWifi = true;
        final client = _CountingSendClient();
        final (wallet, store) = await migrating(
          'migration-wifi',
          client,
          builder: _MigrationBuilder(),
          prefs: SessionPrefs()..wifiOnly = true,
          synced: false,
        );
        wallet.configureWifi(() async => onWifi);
        await wallet.refresh();
        await wallet.startOrchardMigration(
          await wallet.proposeOrchardMigration(),
        );
        // The device leaves Wi-Fi after a sync, before the broadcast that
        // follows it.
        await wallet.refresh();
        onWifi = false;
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(client.submitted, isEmpty);
        // Send now says why it sent nothing.
        await expectLater(
          wallet.sendOrchardMigrationNow(),
          throwsA(
            isA<ZcashMoveException>().having(
              (e) => e.message,
              'message',
              'This app is set to sync on Wi-Fi only. The transaction is sent '
                  'once the device is on Wi-Fi.',
            ),
          ),
        );
        expect(client.submitted, isEmpty);
        expect(
          (await store.loadOrchardMigration())!.steps.first.state,
          ZcashMigrationStepState.built,
        );

        // Back on Wi-Fi, the broadcast follows the next sync.
        onWifi = true;
        await wallet.refresh();
        await settled(store, (record) => record!.steps.first.answered);
        expect(client.submitted, hasLength(1));
        await wallet.exit();
      });

      test('a device that leaves Wi-Fi while the connection for the broadcast '
          'is made sends nothing, and the step stays due', () async {
        var onWifi = true;
        final client = _CountingSendClient();
        final endpoints = <ZcashEndpoint>[];
        var watching = true;
        // The connection of the broadcast is the one made with an isolation.
        // The device leaves Wi-Fi as that connection checks the node's tip.
        client.onTipHeight = () {
          if (watching && endpoints.any((e) => e.isolation != null)) {
            onWifi = false;
          }
        };
        final (wallet, store) = await migrating(
          'migration-wifi-leaves',
          client,
          builder: _MigrationBuilder(),
          endpoints: endpoints,
          prefs: SessionPrefs()..wifiOnly = true,
          synced: false,
        );
        wallet.configureWifi(() async => onWifi);
        await wallet.refresh();
        await wallet.startOrchardMigration(
          await wallet.proposeOrchardMigration(),
        );
        await wallet.refresh();
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(onWifi, isFalse);
        expect(client.submitted, isEmpty);
        expect(await store.loadMoves(), isEmpty);
        expect(
          (await store.loadOrchardMigration())!.steps.first.state,
          ZcashMigrationStepState.built,
        );

        // A broadcast the user asked for is told why.
        onWifi = true;
        await expectLater(
          wallet.sendOrchardMigrationNow(),
          throwsA(
            isA<ZcashMoveException>().having(
              (e) => e.message,
              'message',
              contains('the device left Wi-Fi while it was being sent'),
            ),
          ),
        );
        expect(onWifi, isFalse);
        expect(client.submitted, isEmpty);
        expect(await store.loadMoves(), isEmpty);
        expect(
          (await store.loadOrchardMigration())!.steps.first.state,
          ZcashMigrationStepState.built,
        );

        // Back on Wi-Fi, the next broadcast sends it once.
        watching = false;
        onWifi = true;
        await wallet.refresh();
        await settled(store, (record) => record!.steps.first.answered);
        expect(client.submitted, hasLength(1));
        await wallet.exit();
      });

      test('a step the node refuses at once was not sent, and is planned '
          'again for a new time', () async {
        final client = _CountingSendClient()
          ..refuse = true
          ..refusal = 'bad-txns-orchard-anchor';
        final (wallet, store) = await migrating(
          'migration-refused',
          client,
          builder: _MigrationBuilder(),
        );
        await wallet.startOrchardMigration(
          await wallet.proposeOrchardMigration(),
        );
        await wallet.refresh();
        final refused = (await settled(
          store,
          (record) =>
              record!.steps.first.state == ZcashMigrationStepState.refused,
        ))!;
        expect(refused.steps.first.failure, 'bad-txns-orchard-anchor');
        expect(await store.loadMoves(), isEmpty);
        expect((await wallet.orchardMigration()).stepsToRetry, 1);

        await wallet.retryOrchardMigration();
        final again = (await store.loadOrchardMigration())!.steps.first;
        expect(again.state, ZcashMigrationStepState.planned);
        expect(again.txid, isNull);
        expect(again.broadcastHeight, greaterThanOrEqualTo(42));
        expect(
          again.expiryHeight,
          zcash.Zip318Schedule.canonicalExpiryHeight(
            again.broadcastHeight,
            zcash.Zip318Parameters.forNetwork(
              zcash.ZcashConsensusNetwork.regtest,
              regtestNu63ActivationHeight: 30,
            ),
          ),
        );
        await wallet.exit();
      });

      test(
        'a step sent without an answer is not handed over by a sync, and '
        'is sent again by a broadcast until the node says it has it',
        () async {
          final client = _CountingSendClient()..lose = true;
          final (wallet, store) = await migrating(
            'migration-unanswered',
            client,
            builder: _MigrationBuilder(),
          );
          await wallet.startOrchardMigration(
            await wallet.proposeOrchardMigration(),
          );
          await wallet.refresh();
          await settled(store, (_) => client.attempts == 1);
          final unanswered = (await store.loadOrchardMigration())!.steps.first;
          expect(unanswered.state, ZcashMigrationStepState.sent);
          expect(unanswered.answered, isFalse);
          expect((await wallet.orchardMigration()).unanswered, isNotNull);
          // It is listed until a block holds it or it expires.
          expect((await store.loadMoves()).keys, [unanswered.txid]);

          // A sync does not hand it to the node.
          client.lose = false;
          await wallet.refreshMutex.protect(() async {
            await wallet.updateChainHeight();
            await wallet.updateTransactions();
          });
          expect(client.attempts, 1);

          // A copy the node refuses for another reason stays sent, and the
          // record and Send now say what the node said.
          client
            ..refuse = true
            ..refusal = 'bad-txns-orchard-anchor';
          await expectLater(
            wallet.sendOrchardMigrationNow(),
            throwsA(
              isA<ZcashMoveException>().having(
                (e) => e.message,
                'message',
                'The node refused a copy of the transaction: '
                    'bad-txns-orchard-anchor. A node may have the one sent '
                    'before: the wallet sends it again a while after its next '
                    'sync.',
              ),
            ),
          );
          expect(client.attempts, 2);
          final copy = (await store.loadOrchardMigration())!.steps.first;
          expect(copy.state, ZcashMigrationStepState.sent);
          expect(copy.answered, isFalse);
          expect(copy.failure, 'bad-txns-orchard-anchor');

          // The node got it the first time, and says so.
          client.refusal = 'transaction already exists in mempool';
          await wallet.sendOrchardMigrationNow();
          expect(client.attempts, 3);
          final answered = (await store.loadOrchardMigration())!.steps.first;
          expect(answered.state, ZcashMigrationStepState.sent);
          expect(answered.answered, isTrue);
          expect(answered.failure, isNull);
          await wallet.exit();
        },
      );

      test('a step a node took that no block holds is handed to a node '
          'again ten blocks after, by a broadcast, also once the migration '
          'is stopped', () async {
        final notes = _orchardFundedState(secondNote: 100015000).orchard.notes;
        ZcashMigrationRecord taken({required bool stopped}) =>
            ZcashMigrationRecord(
              steps: [
                ZcashMigrationStep(
                  kind: ZcashMigrationStepKind.preparation,
                  broadcastHeight: 30,
                  expiryHeight: 144,
                  inputs: [
                    ZcashMigrationInput.note(
                      nullifier: notes.first.nullifier!,
                      valueZatoshis: 370060500,
                    ),
                  ],
                  outputs: const [200015000],
                  state: ZcashMigrationStepState.sent,
                  txid: 'e1ff' * 16,
                  transactionHex: '0eff',
                  spends: [notes.first.nullifier!],
                  answered: true,
                  handedHeight: 32,
                ),
              ],
              plannedAtHeight: 20,
              residualZatoshis: 0,
              stopped: stopped,
            );
        final client = _CountingSendClient();
        final (wallet, store) = await migrating(
          'migration-hand-again',
          client,
          builder: _MigrationBuilder(),
          migration: taken(stopped: false),
        );
        // Handed over at block 32, and the tip is 42.
        await wallet.refresh();
        final again = (await settled(
          store,
          (record) => record!.steps.single.handedHeight == 42,
        ))!.steps.single;
        expect(client.submitted.single, [0x0e, 0xff]);
        expect(again.state, ZcashMigrationStepState.sent);
        expect(again.answered, isTrue);
        // Not again until ten blocks after that.
        await wallet.refresh();
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(client.attempts, 1);

        // A node that refuses the copy, as one does that holds another
        // transaction of the same notes, leaves it as it was.
        client
          ..refuse = true
          ..refusal = 'bad-txns-orchard-duplicate-nullifier';
        await store.saveOrchardMigration(taken(stopped: true));
        await wallet.refresh();
        final stopped = (await settled(
          store,
          (record) => record!.steps.single.handedHeight == 42,
        ))!;
        expect(client.attempts, 2);
        expect(stopped.stopped, isTrue);
        expect(stopped.steps.single.state, ZcashMigrationStepState.sent);
        expect(stopped.steps.single.answered, isTrue);
        await wallet.exit();
      });

      test('Send now waits for the first sync since the wallet was opened, '
          'which moves what was due while it was closed', () async {
        final client = _CountingSendClient();
        final (wallet, store) = await migrating(
          'migration-send-now-open',
          client,
          builder: _MigrationBuilder(),
        );
        await wallet.startOrchardMigration(
          await wallet.proposeOrchardMigration(),
        );
        await wallet.refresh();
        await settled(store, (record) => record!.steps.first.answered);
        await wallet.exit();

        await wallet.init();
        await expectLater(
          wallet.sendOrchardMigrationNow(),
          throwsA(
            isA<ZcashMoveException>().having(
              (e) => e.message,
              'message',
              'The wallet has not synced lately. Try again once it has.',
            ),
          ),
        );
        expect(client.attempts, 1);
        await wallet.exit();
      });

      test('a broadcast long after its sync, as when the app slept, hands the '
          'node nothing, and Send now asks for a sync first', () async {
        final client = _CountingSendClient();
        final (wallet, store) = await migrating(
          'migration-slept',
          client,
          builder: _MigrationBuilder(),
        );
        var now = DateTime(2026, 12, 10, 12);
        wallet.configureOrchardMigration(clock: () => now);
        await wallet.startOrchardMigration(
          await wallet.proposeOrchardMigration(),
        );
        // The sync builds the step, and its broadcast waits while the
        // refresh lock is held, until the app wakes six minutes later.
        await wallet.refresh();
        await wallet.refreshMutex.acquire();
        now = now.add(const Duration(minutes: 6));
        wallet.refreshMutex.release();
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(client.attempts, 0);
        expect(
          (await store.loadOrchardMigration())!.steps.first.state,
          ZcashMigrationStepState.built,
        );
        await expectLater(
          wallet.sendOrchardMigrationNow(),
          throwsA(
            isA<ZcashMoveException>().having(
              (e) => e.message,
              'message',
              'The wallet has not synced lately. Try again once it has.',
            ),
          ),
        );
        expect(client.attempts, 0);
        // The next sync hands it over.
        await wallet.refresh();
        await settled(store, (record) => record!.steps.first.answered);
        expect(client.attempts, 1);
        await wallet.exit();
      });

      test('a step that expired is planned again by the next sync, and one a '
          'node refused waits for the user', () async {
        final notes = _orchardFundedState(secondNote: 100015000).orchard.notes;
        final client = _CountingSendClient();
        final (wallet, store) = await migrating(
          'migration-expired',
          client,
          builder: _MigrationBuilder()..notYet = true,
          migration: ZcashMigrationRecord(
            steps: [
              ZcashMigrationStep(
                kind: ZcashMigrationStepKind.preparation,
                broadcastHeight: 30,
                expiryHeight: 40,
                inputs: [
                  ZcashMigrationInput.note(
                    nullifier: notes.first.nullifier!,
                    valueZatoshis: 370060500,
                  ),
                ],
                outputs: const [200015000],
                state: ZcashMigrationStepState.sent,
                txid: 'e1ff' * 16,
                transactionHex: '0eff',
                spends: [notes.first.nullifier!],
                answered: true,
                handedHeight: 30,
              ),
              const ZcashMigrationStep(
                kind: ZcashMigrationStepKind.transfer,
                broadcastHeight: 31,
                expiryHeight: 144,
                denominationZatoshis: 100000000,
                fundingZatoshis: 100015000,
                state: ZcashMigrationStepState.refused,
                failure: 'bad-txns-orchard-anchor',
              ),
            ],
            plannedAtHeight: 20,
            residualZatoshis: 0,
          ),
        );
        // The tip is 42: the preparation expired at 40 without a block.
        await wallet.refresh();
        final record = (await store.loadOrchardMigration())!;
        final again = record.steps.first;
        expect(again.state, ZcashMigrationStepState.planned);
        expect(again.txid, isNull);
        expect(again.broadcastHeight, greaterThanOrEqualTo(42));
        expect(record.steps.last.state, ZcashMigrationStepState.refused);
        expect((await wallet.orchardMigration()).stepsToRetry, 1);
        expect(client.attempts, 0);
        await wallet.exit();
      });

      test('a step whose build takes minutes is sent by the broadcast after '
          'it', () async {
        final client = _CountingSendClient();
        final builder = _MigrationBuilder();
        final (wallet, store) = await migrating(
          'migration-slow-build',
          client,
          builder: builder,
        );
        var now = DateTime(2026, 12, 10, 12);
        var awake = Duration.zero;
        wallet.configureOrchardMigration(clock: () => now, awake: () => awake);
        builder.onBuild = () {
          now = now.add(const Duration(minutes: 6));
          awake += const Duration(minutes: 6);
        };
        await wallet.startOrchardMigration(
          await wallet.proposeOrchardMigration(),
        );
        await wallet.refresh();
        await settled(store, (record) => record!.steps.first.answered);
        expect(client.attempts, 1);
        await wallet.exit();
      });

      test('a step whose build the device slept through is not sent until a '
          'sync after it', () async {
        final client = _CountingSendClient();
        final builder = _MigrationBuilder();
        final (wallet, store) = await migrating(
          'migration-slept-build',
          client,
          builder: builder,
        );
        var now = DateTime(2026, 12, 10, 12);
        var awake = Duration.zero;
        wallet.configureOrchardMigration(clock: () => now, awake: () => awake);
        // Two minutes of proving, and three hours asleep.
        builder.onBuild = () {
          now = now.add(const Duration(hours: 3, minutes: 2));
          awake += const Duration(minutes: 2);
        };
        await wallet.startOrchardMigration(
          await wallet.proposeOrchardMigration(),
        );
        await wallet.refresh();
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(
          (await store.loadOrchardMigration())!.steps.first.state,
          ZcashMigrationStepState.built,
        );
        expect(client.attempts, 0);
        await expectLater(
          wallet.sendOrchardMigrationNow(),
          throwsA(
            isA<ZcashMoveException>().having(
              (e) => e.message,
              'message',
              'The wallet has not synced lately. Try again once it has.',
            ),
          ),
        );
        // A sync after it, which keeps what was built, and then it is sent.
        builder.onBuild = null;
        await wallet.refresh();
        final sent = await settled(
          store,
          (record) => record!.steps.first.answered,
        );
        expect(client.attempts, 1);
        expect(builder.calls, hasLength(1));
        expect(sent!.steps.first.txid, 'e101' * 16);
        await wallet.exit();
      });

      test('Send now says why the node cannot be reached when Tor is on and '
          'the route is refused for another reason', () async {
        final client = _CountingSendClient();
        final (wallet, store) = await migrating(
          'migration-clearnet-node',
          client,
          builder: _MigrationBuilder(),
          prefs: _TorPrefs(),
        );
        await wallet.startOrchardMigration(
          await wallet.proposeOrchardMigration(),
        );
        await wallet.refresh();
        await wallet.refreshMutex.acquire();
        wallet.configureRoute(
          (_) => throw const ZcashNodeSettingsException(
            'This node is set to be reached only without Tor, and Tor is on.',
          ),
        );
        wallet.refreshMutex.release();
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await expectLater(
          wallet.sendOrchardMigrationNow(),
          throwsA(
            isA<ZcashMoveException>().having(
              (e) => e.message,
              'message',
              'The node cannot be reached the way the settings allow: This '
                  'node is set to be reached only without Tor, and Tor is on.',
            ),
          ),
        );
        expect(client.attempts, 0);
        await wallet.exit();
      });

      test('Send now hands a step over no sooner after the sync than a '
          'broadcast of its own time', () async {
        final client = _CountingSendClient();
        final (wallet, store) = await migrating(
          'migration-send-now-gap',
          client,
          builder: _MigrationBuilder(),
        );
        await wallet.startOrchardMigration(
          await wallet.proposeOrchardMigration(),
        );
        // A broadcast of its own time waits a second after a sync, and the
        // refresh lock held after the sync keeps it from starting.
        wallet.configureOrchardMigration(
          timing: (fromSync: 1, toSync: 1, coolDown: 0),
        );
        await wallet.refreshMutex.protect(() async {
          await wallet.updateChainHeight();
          await wallet.updateTransactions();
          await wallet.updateBalance();
        });
        final watch = Stopwatch()..start();
        final sent = wallet.sendOrchardMigrationNow();
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(client.attempts, 0);
        await sent;
        expect(watch.elapsed, greaterThan(const Duration(milliseconds: 800)));
        expect(client.attempts, 1);
        expect(
          (await store.loadOrchardMigration())!.steps.first.answered,
          isTrue,
        );
        await wallet.exit();
      });

      test('a broadcast of its own time waits its time after a refresh that '
          'failed, as after a sync', () async {
        final client = _CountingSendClient();
        final (wallet, store) = await migrating(
          'migration-failed-refresh',
          client,
          builder: _MigrationBuilder(),
        );
        var now = DateTime.now();
        wallet.configureOrchardMigration(
          clock: () => now,
          timing: (fromSync: 1, toSync: 1, coolDown: 0),
        );
        await wallet.startOrchardMigration(
          await wallet.proposeOrchardMigration(),
        );
        final watch = Stopwatch()..start();
        await wallet.refresh();
        // Its broadcast is due a second after the sync. Before then, a
        // refresh reaches the node and fails.
        now = now.add(const Duration(minutes: 1));
        client.failTip = true;
        await wallet.refresh();
        client.failTip = false;
        await Future<void>.delayed(
          const Duration(milliseconds: 1500) - watch.elapsed,
        );
        expect(client.attempts, 0);
        await settled(store, (record) => record!.steps.first.answered);
        expect(client.attempts, 1);
        await wallet.exit();
      });

      test('Send now waits its time after a refresh that failed, as after a '
          'sync: the node saw it', () async {
        final client = _CountingSendClient();
        final (wallet, store) = await migrating(
          'migration-send-now-failed-refresh',
          client,
          builder: _MigrationBuilder(),
        );
        var now = DateTime.now();
        // No broadcast of its own time comes during the test.
        wallet.configureOrchardMigration(
          clock: () => now,
          timing: (fromSync: 100, toSync: 100, coolDown: 0),
        );
        await wallet.startOrchardMigration(
          await wallet.proposeOrchardMigration(),
        );
        await wallet.refresh();
        expect(
          (await store.loadOrchardMigration())!.steps.first.state,
          ZcashMigrationStepState.built,
        );
        // A minute on, a refresh reaches the node and fails.
        now = now.add(const Duration(minutes: 1));
        client.failTip = true;
        await wallet.refresh();
        client.failTip = false;
        wallet.configureOrchardMigration(
          timing: (fromSync: 1, toSync: 1, coolDown: 0),
        );
        final watch = Stopwatch()..start();
        final sent = wallet.sendOrchardMigrationNow();
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(client.attempts, 0);
        await sent;
        expect(watch.elapsed, greaterThan(const Duration(milliseconds: 800)));
        expect(client.attempts, 1);
        await wallet.exit();
      });

      test('Send now says why the node refused a step', () async {
        final client = _CountingSendClient()
          ..refuse = true
          ..refusal = 'bad-txns-orchard-anchor';
        final (wallet, store) = await migrating(
          'migration-send-now-refused',
          client,
          builder: _MigrationBuilder(),
        );
        var now = DateTime.now();
        wallet.configureOrchardMigration(
          clock: () => now,
          timing: (fromSync: 30, toSync: 30, coolDown: 0),
        );
        await wallet.startOrchardMigration(
          await wallet.proposeOrchardMigration(),
        );
        await wallet.refresh();
        now = now.add(const Duration(seconds: 31));
        await expectLater(
          wallet.sendOrchardMigrationNow(),
          throwsA(
            isA<ZcashMoveException>().having(
              (e) => e.message,
              'message',
              'The node refused the transaction: bad-txns-orchard-anchor. It '
                  'can be planned again for a new time.',
            ),
          ),
        );
        final step = (await store.loadOrchardMigration())!.steps.first;
        expect(step.state, ZcashMigrationStepState.refused);
        expect(step.failure, 'bad-txns-orchard-anchor');
        await wallet.exit();
      });

      test('Send now says so when the node cannot be reached', () async {
        final client = _CountingSendClient();
        final (wallet, store) = await migrating(
          'migration-unreachable',
          client,
          builder: _MigrationBuilder(),
        );
        await wallet.startOrchardMigration(
          await wallet.proposeOrchardMigration(),
        );
        await wallet.refresh();
        await wallet.refreshMutex.acquire();
        client.failTip = true;
        wallet.refreshMutex.release();
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await expectLater(
          wallet.sendOrchardMigrationNow(),
          throwsA(
            isA<ZcashMoveException>().having(
              (e) => e.message,
              'message',
              'The node could not be reached. The wallet tries again a while '
                  'after its next sync.',
            ),
          ),
        );
        expect(client.attempts, 0);
        expect(
          (await store.loadOrchardMigration())!.steps.first.state,
          ZcashMigrationStepState.built,
        );
        await wallet.exit();
      });

      test('a step is not handed to a node the old way when Tor is switched on '
          'while its connection is made', () async {
        final client = _CountingSendClient();
        final prefs = _SwitchedTorPrefs();
        final (wallet, store) = await migrating(
          'migration-route-change',
          client,
          builder: _MigrationBuilder(),
          prefs: prefs,
        );
        await wallet.startOrchardMigration(
          await wallet.proposeOrchardMigration(),
        );
        await wallet.refresh();
        await wallet.refreshMutex.acquire();
        final reached = Completer<void>();
        final release = Completer<void>();
        client
          ..nextTipHeightEntered = reached
          ..nextTipHeightGate = release.future;
        wallet.refreshMutex.release();
        await reached.future;
        // Tor is turned on: the route the broadcast chose goes around it.
        prefs.tor = true;
        release.complete();
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(client.attempts, 0);
        expect(
          (await store.loadOrchardMigration())!.steps.first.state,
          ZcashMigrationStepState.built,
        );
        expect(await store.loadMoves(), isEmpty);
        await wallet.exit();
      });

      test('the notice that the schedule moved later is cleared once the '
          'first step after the move is sent', () async {
        final client = _CountingSendClient();
        final (wallet, store) = await migrating(
          'migration-shift-notice',
          client,
          builder: _MigrationBuilder(),
        );
        await wallet.startOrchardMigration(
          await wallet.proposeOrchardMigration(),
        );
        await store.saveOrchardMigration(
          (await store.loadOrchardMigration())!.copyWith(
            shiftedBlocks: () => 300,
          ),
        );
        await wallet.refresh();
        final sent = (await settled(
          store,
          (record) => record!.steps.first.answered,
        ))!;
        expect(sent.shiftedBlocks, isNull);
        await wallet.exit();
      });

      test('a wallet closed while a broadcast reaches the node hands it '
          'nothing, and writes nothing once it is closed', () async {
        final client = _CountingSendClient();
        final (wallet, store) = await migrating(
          'migration-exit',
          client,
          builder: _MigrationBuilder(),
        );
        await wallet.startOrchardMigration(
          await wallet.proposeOrchardMigration(),
        );
        // The sync builds the step, and the broadcast after it waits while
        // the refresh lock is held.
        await wallet.refresh();
        await wallet.refreshMutex.acquire();
        expect(
          (await store.loadOrchardMigration())!.steps.first.state,
          ZcashMigrationStepState.built,
        );
        // The broadcast's connection reads the node's tip, and stays there.
        final reached = Completer<void>();
        final release = Completer<void>();
        client
          ..nextTipHeightEntered = reached
          ..nextTipHeightGate = release.future;
        wallet.refreshMutex.release();
        await reached.future;

        final exited = wallet.exit();
        await Future<void>.delayed(const Duration(milliseconds: 50));
        release.complete();
        await exited;
        expect(client.attempts, 0);
        expect(
          (await store.loadOrchardMigration())!.steps.first.state,
          ZcashMigrationStepState.built,
        );
        expect(await store.loadMoves(), isEmpty);
      });

      test('a step that cannot be built yet waits, and one that fails says '
          'why and is tried again at the next sync', () async {
        final builder = _MigrationBuilder()..notYet = true;
        final (wallet, store) = await migrating(
          'migration-not-yet',
          _CountingSendClient(),
          builder: builder,
        );
        await wallet.startOrchardMigration(
          await wallet.proposeOrchardMigration(),
        );
        await wallet.refresh();
        var first = (await store.loadOrchardMigration())!.steps.first;
        expect(first.state, ZcashMigrationStepState.planned);
        expect(first.failure, isNull);

        builder
          ..notYet = false
          ..fail = true;
        await wallet.refresh();
        first = (await store.loadOrchardMigration())!.steps.first;
        expect(first.state, ZcashMigrationStepState.planned);
        expect(first.failure, 'The prover failed');
        expect(
          (await wallet.orchardMigration()).next?.failure,
          'The prover failed',
        );

        builder.fail = false;
        await wallet.refresh();
        first = (await store.loadOrchardMigration())!.steps.first;
        expect(first.state, isNot(ZcashMigrationStepState.planned));
        await wallet.exit();
      });

      test('a preparation spends the note an earlier one made, found by its '
          'transaction, and a transfer is funded by a note of exactly its '
          'amount and fee', () async {
        // The preparation of the note of 3.7006 ZEC is mined, in the
        // transaction of block 38, and made a note of 2.00015 ZEC. A second
        // preparation, still to come, spends that note: the transfer of 2
        // ZEC, due as early, waits until it is mined. The builder gives a
        // step's txid in the byte order nodes show, the reverse of the order
        // the scan gives the note's.
        final state = _orchardFundedState(firstSpent: true, change: 200015000);
        final notes = state.orchard.notes;
        final builder = _MigrationBuilder();
        final expiry = zcash.Zip318Schedule.canonicalExpiryHeight(
          42,
          zcash.Zip318Parameters.forNetwork(
            zcash.ZcashConsensusNetwork.regtest,
            regtestNu63ActivationHeight: 30,
          ),
        );
        ZcashMigrationRecord record({required bool secondPreparation}) =>
            ZcashMigrationRecord(
              steps: [
                ZcashMigrationStep(
                  kind: ZcashMigrationStepKind.preparation,
                  broadcastHeight: 30,
                  expiryHeight: 144,
                  inputs: [
                    ZcashMigrationInput.note(
                      nullifier: notes.first.nullifier!,
                      valueZatoshis: 370060500,
                    ),
                  ],
                  outputs: const [200015000],
                  state: ZcashMigrationStepState.mined,
                  txid: zcash.reverseTxidByteOrder(_changeTx),
                  spends: [notes.first.nullifier!],
                  answered: true,
                  minedHeight: 38,
                ),
                if (secondPreparation)
                  ZcashMigrationStep(
                    kind: ZcashMigrationStepKind.preparation,
                    broadcastHeight: 41,
                    expiryHeight: expiry,
                    inputs: const [
                      ZcashMigrationInput.prior(
                        step: 0,
                        valueZatoshis: 200015000,
                      ),
                    ],
                    outputs: const [100015000, 100015000],
                  ),
                ZcashMigrationStep(
                  kind: ZcashMigrationStepKind.transfer,
                  broadcastHeight: 41,
                  expiryHeight: expiry,
                  denominationZatoshis: 200000000,
                  fundingZatoshis: 200015000,
                ),
              ],
              plannedAtHeight: 20,
              residualZatoshis: 0,
            );

        var (wallet, store) = await migrating(
          'migration-funding-left',
          _CountingSendClient(),
          builder: builder,
          state: state,
          migration: record(secondPreparation: true),
        );
        await wallet.refresh();
        // The preparation goes first, with the note it spends from the
        // transaction of the one before it.
        expect(builder.calls, ['preparation ${notes.last.nullifier} at 42']);
        await wallet.exit();

        (wallet, store) = await migrating(
          'migration-funding',
          _CountingSendClient(),
          builder: builder..calls.clear(),
          state: _orchardFundedState(firstSpent: true, change: 200015000),
          migration: record(secondPreparation: false),
        );
        await wallet.refresh();
        expect(builder.calls, [
          'transfer of 200000000 from ${notes.last.nullifier} at 42',
        ]);
        final transfer = (await store.loadOrchardMigration())!.steps.last;
        expect(transfer.state, isNot(ZcashMigrationStepState.planned));
        // It was due at block 41, and is sent at 42 with the expiry every
        // wallet gives a transaction sent then.
        expect(transfer.broadcastHeight, 42);
        expect(transfer.expiryHeight, expiry);
        await wallet.exit();
      });

      test('a spend outside the migration stops it, and a new plan is made '
          'from what is left, without a sync', () async {
        // The note of 3.7006 ZEC, which the preparation spends, was spent
        // by another wallet of the same seed.
        final planned = <List<int>>[];
        final client = _CountingSendClient();
        final builder = _MigrationBuilder();
        final full = _orchardFundedState(secondNote: 100015000).orchard.notes;
        final (wallet, store) = await migrating(
          'migration-outside',
          client,
          builder: builder,
          state: _orchardFundedState(
            firstSpent: true,
            change: 900000,
            secondNote: 100015000,
          ),
          migration: ZcashMigrationRecord(
            steps: [
              ZcashMigrationStep(
                kind: ZcashMigrationStepKind.preparation,
                broadcastHeight: 50,
                expiryHeight: 144,
                inputs: [
                  ZcashMigrationInput.note(
                    nullifier: full.first.nullifier!,
                    valueZatoshis: 370060500,
                  ),
                ],
                outputs: const [200015000],
              ),
            ],
            plannedAtHeight: 20,
            residualZatoshis: 0,
          ),
          planned: planned,
        );
        await wallet.refresh();
        final stopped = (await store.loadOrchardMigration())!;
        expect(stopped.outsideSpend, isTrue);
        expect(stopped.steps.single.state, ZcashMigrationStepState.invalid);
        expect(builder.calls, isEmpty);

        final syncs = client.transparentRefreshes;
        final proposal = await wallet.proposeOrchardMigration();
        expect(client.transparentRefreshes, syncs);
        expect(planned.single.skip(2), [100015000, 900000, 0]);
        await wallet.startOrchardMigration(proposal);
        expect((await store.loadOrchardMigration())!.outsideSpend, isFalse);
        await wallet.exit();
      });

      test('a stop drops what was not sent, and keeps a step that was until '
          'it is mined or expires', () async {
        final (wallet, store) = await migrating(
          'migration-stop',
          _CountingSendClient(),
          builder: _MigrationBuilder(),
        );
        final proposal = await wallet.proposeOrchardMigration();
        await wallet.startOrchardMigration(proposal);
        await wallet.stopOrchardMigration();
        expect(await store.loadOrchardMigration(), isNull);

        await wallet.startOrchardMigration(
          await wallet.proposeOrchardMigration(),
        );
        await wallet.refresh();
        await settled(store, (record) => record!.steps.first.answered);
        await wallet.stopOrchardMigration();
        final kept = (await store.loadOrchardMigration())!;
        expect(kept.stopped, isTrue);
        expect(kept.steps.single.state, ZcashMigrationStepState.sent);
        await expectLater(
          wallet.proposeOrchardMigration(),
          throwsA(
            isA<ZcashMoveException>().having(
              (e) => e.message,
              'message',
              contains('may still be mined, until block'),
            ),
          ),
        );
        // Nothing more is built or sent.
        await wallet.refresh();
        expect(
          (await store.loadOrchardMigration())!.steps.single.state,
          ZcashMigrationStepState.sent,
        );
        await wallet.exit();
      });

      test('a migration whose steps are all mined is done', () async {
        final notes = _orchardFundedState(secondNote: 100015000).orchard.notes;
        final (wallet, store) = await migrating(
          'migration-done',
          _CountingSendClient(),
          builder: _MigrationBuilder(),
          migration: ZcashMigrationRecord(
            steps: [
              ZcashMigrationStep(
                kind: ZcashMigrationStepKind.transfer,
                broadcastHeight: 30,
                expiryHeight: 144,
                denominationZatoshis: 100000000,
                fundingZatoshis: 100015000,
                state: ZcashMigrationStepState.mined,
                txid: 'e1' * 32,
                spends: [notes[1].nullifier!],
                answered: true,
                minedHeight: 35,
              ),
            ],
            plannedAtHeight: 20,
            residualZatoshis: 0,
          ),
        );
        await wallet.refresh();
        expect(await store.loadOrchardMigration(), isNull);
        await wallet.exit();
      });

      test('a payment that the Ironwood funds do not cover and the Orchard '
          'funds would is refused with what the other pools hold', () async {
        final (wallet, _) = await _orchardWallet(
          'orchard-outside',
          _ShortSendService(),
          RefusingSendClient(chainName: 'test'),
          state: _orchardFundedState(),
        );
        final own = (await wallet.getCurrentReceivingAddress())!.value;
        TxData payment(int zatoshis) => TxData(
          recipients: [
            TxRecipient(
              address: own,
              amount: Amount(
                rawValue: BigInt.from(zatoshis),
                fractionDigits: 8,
              ),
              isChange: false,
              addressType: AddressType.zcashUnified,
            ),
          ],
        );
        // 3.7056 ZEC is in Orchard, and none of it is Ironwood's: the user
        // is told to move it, and not to wait for confirmations.
        await expectLater(
          wallet.prepareSend(txData: payment(100000000)),
          throwsA(
            isA<ZcashFundsOutsideIronwoodException>().having(
              (error) => error.outsideZatoshis,
              'outside',
              370560500,
            ),
          ),
        );
        // More than they hold is short, and so is what they hold less than
        // the fees of their migration and of the send.
        for (final zatoshis in [400000000, 370500000]) {
          await expectLater(
            wallet.prepareSend(txData: payment(zatoshis)),
            throwsA(isA<zcash.IronwoodSelectionException>()),
          );
        }
        await wallet.exit();
      });

      test('a transfer whose note another transaction spent leaves the '
          'balance', () async {
        // The note of 3.7006 ZEC was spent in block 38, by another wallet of
        // the same seed, and 2.70045 ZEC of change is in the wallet.
        final (wallet, store) = await _orchardWallet(
          'orchard-spent-elsewhere',
          RecordingSendService(),
          RefusingSendClient(chainName: 'test'),
          state: _orchardFundedState(firstSpent: true, change: 270045500),
        );
        final notes = _orchardFundedState().orchard.notes;
        ZcashMoveRecord transfer(String note, int moved) =>
            ZcashMoveRecord.fromJson({
              'fee': 15000,
              'expiry': 69120,
              'moved': moved,
              'pool': 'orchard',
              'note': note,
            });
        await store.updateMoves((moves) {
          // A transfer of the spent note, which is never mined,
          moves['dd' * 32] = transfer(notes[0].nullifier!, 100000000);
          // and one of the note of 0.005 ZEC, which still may be.
          moves['dc' * 32] = transfer(notes[1].nullifier!, 200000);
        });

        await wallet.updateBalance();
        final balance = wallet.info.cachedBalance;
        expect(balance.total.raw, BigInt.from(500000 + 270045500 - 15000));
        expect(balance.pendingSpendable.raw, BigInt.from(200000));
        await wallet.exit();
      });
    });
  });
}

/// Three unspent Sapling notes, of 60000 at height 40 and of 30000 and 5000
/// at height 41, as a sync stores them: without witnesses.
zcash.ZcashWalletSyncState _saplingFundedState() {
  const fingerprint = 'fixture-account';
  final state = zcash.ZcashWalletSyncState.atBirthday(
    cursor: zcash.ZcashLightwalletdSyncCursor.origin(height: 1),
    network: zcash.ZcashAddressNetwork.regtest,
    accountFingerprint: fingerprint,
  );
  zcash.ZcashScannedNote note(int height, String tx, int value, int position) =>
      zcash.ZcashScannedNote(
        height: height,
        tx: tx * 32,
        output: 0,
        value: value,
        pool: 'sapling',
        nullifier: '${tx}00' * 16,
        commitmentPosition: position,
        recipient: 'zregtestsapling1-wallet-note',
        rseed: '11' * 32,
      );
  state.sapling.apply(
    zcash.ZcashScanResult(
      scannedBlocks: 2,
      discoveredNotes: 3,
      totalValue: 95000,
      notes: [
        note(40, 'a1', 60000, 0),
        note(41, 'a2', 30000, 1),
        note(41, 'a3', 5000, 2),
      ],
      scannedHeightRange: const zcash.CompactBlockScanRange(start: 40, end: 41),
      saplingAnchor: 'cc' * 32,
    ),
    accountFingerprint: fingerprint,
  );
  return state;
}

/// [note] as a witness scan returns it, or with another [value].
zcash.ZcashScannedNote _witnessed(zcash.ZcashScannedNote note, {int? value}) =>
    zcash.ZcashScannedNote(
      height: note.height,
      tx: note.tx,
      output: note.output,
      value: value ?? note.value,
      pool: note.pool,
      nullifier: note.nullifier,
      commitmentPosition: note.commitmentPosition,
      recipient: note.recipient,
      rseed: note.rseed,
      rho: note.rho,
      noteVersion: note.noteVersion,
      witness: '33' * 40,
    );

/// Transparent coins of 50000, 30000 and 5000 from height 40, and a
/// coinbase output of 70000 from height 41, as of height 42.
zcash.ZcashWalletSyncState _transparentFundedState(String seedHex) {
  final account = zcash.deriveNativeAccountMetadata(
    seedHex: seedHex,
    network: zcash.ZcashNetwork.regtest,
  );
  final viewingKeys = zcash.deriveNativeViewingKeys(
    seedHex: seedHex,
    network: zcash.ZcashNetwork.regtest,
  );
  final own = viewingKeys.transparent.defaultExternalAddress!;
  zcash.ZcashTransparentOutputObservation coin(
    String tx,
    int value, {
    int height = 40,
    bool coinbase = false,
  }) => zcash.ZcashTransparentOutputObservation(
    address: own,
    protocolTxid: tx * 32,
    outputIndex: 0,
    scriptHex: '51',
    valueZatoshis: value,
    minedHeight: height,
    blockHash: '22' * 32,
    blockTime: 1700000000,
    isCoinbase: coinbase,
  );
  final transparent =
      zcash.ZcashTransparentState.fromAccount(
        account: account,
        viewingKeys: viewingKeys,
      )..applyRefresh(
        zcash.ZcashTransparentRefresh(
          network: zcash.ZcashAddressNetwork.regtest,
          accountFingerprint: account.fingerprint,
          queriedAddresses: [own],
          chainHeight: 42,
          chainTipHash: '99' * 32,
          canonicalBlockHashes: {40: '22' * 32, 41: '22' * 32, 42: '99' * 32},
          unspentOutputs: [
            coin('b1', 50000),
            coin('b2', 30000),
            coin('b4', 5000),
            coin('b3', 70000, height: 41, coinbase: true),
          ],
          observedSpends: const [],
        ),
      );
  return zcash.ZcashWalletSyncState.atBirthday(
    cursor: zcash.ZcashLightwalletdSyncCursor.origin(height: 1),
    network: zcash.ZcashAddressNetwork.regtest,
    accountFingerprint: account.fingerprint,
    transparent: transparent,
  );
}

/// Sapling proving parameters of a few bytes, for a backend that proves
/// nothing.
Future<zcash.SaplingProvingParameters> _fixtureSaplingParameters() async {
  final root = await Directory.systemTemp.createTemp('stack_zcash_params_');
  addTearDown(() => root.delete(recursive: true));
  const spendBytes = [1, 2, 3];
  const outputBytes = [4, 5, 6];
  final manifest = zcash.SaplingParameterManifest(
    version: 'fixture-v1',
    spend: zcash.SaplingParameterArtifact(
      fileName: 'spend.params',
      expectedBytes: spendBytes.length,
      sha256Hex: sha256.convert(spendBytes).toString(),
    ),
    output: zcash.SaplingParameterArtifact(
      fileName: 'output.params',
      expectedBytes: outputBytes.length,
      sha256Hex: sha256.convert(outputBytes).toString(),
    ),
  );
  return zcash.SaplingProvingParameterCache(
    cacheRoot: root,
    manifest: manifest,
  ).resolve(
    source: FixtureParameterSource({
      manifest.spend.fileName: spendBytes,
      manifest.output.fileName: outputBytes,
    }),
  );
}

zcash.ZcashWalletSyncState _ironwoodFundedState({
  int noteHeight = 39,
  List<int> values = const [100000],
}) {
  const fingerprint = 'fixture-account';
  final state = zcash.ZcashWalletSyncState.atBirthday(
    cursor: zcash.ZcashLightwalletdSyncCursor.origin(height: 1),
    network: zcash.ZcashAddressNetwork.regtest,
    accountFingerprint: fingerprint,
  );
  state.ironwood.apply(
    zcash.ZcashScanResult(
      scannedBlocks: 2,
      discoveredNotes: values.length,
      totalValue: values.fold(0, (sum, value) => sum + value),
      notes: [
        for (final (index, value) in values.indexed)
          zcash.ZcashScannedNote(
            // 39 is deep enough for the anchor of a send prepared at height
            // 42.
            height: noteHeight,
            tx: 'aa' * 32,
            output: index,
            value: value,
            pool: 'ironwood',
            nullifier: index == 0
                ? 'bb' * 32
                : '${'b0' * 31}${index.toRadixString(16).padLeft(2, '0')}',
            commitmentPosition: index,
            recipient: 'uregtest1-wallet-note',
            rseed: '11' * 32,
            rho: '22' * 32,
            noteVersion: 'v3',
            witness: '33' * 40,
          ),
      ],
      scannedHeightRange: const zcash.CompactBlockScanRange(start: 39, end: 40),
      ironwoodAnchor: 'cc' * 32,
    ),
    accountFingerprint: fingerprint,
  );
  return state;
}

Future<
  ({
    ZcashProductionWalletSendService service,
    zcash.IronwoodPendingSendState pending,
    ZcashPreparedWalletSend prepared,
  })
>
_prepareTransparentIronwoodPayment({
  FixtureSpendMaterialProvider? provider,
  int noteHeight = 39,
}) async {
  const phrase =
      'abandon abandon abandon abandon abandon abandon abandon abandon '
      'abandon abandon abandon about';
  final seed = zcash.nativeMnemonicToSeed(phrase);
  final address = await zcash.deriveAddress(
    seedHex: seed.seedHex,
    network: zcash.ZcashNetwork.regtest,
  );
  final pending = zcash.IronwoodPendingSendState();
  final service = ZcashProductionWalletSendService(
    spendMaterialProvider: provider ?? FixtureSpendMaterialProvider(),
    ironwoodPaymentBackend: FixtureIronwoodPaymentBackend(),
  );
  final prepared = await service.prepare(
    ZcashSendPreparationRequest(
      network: zcash.ZcashNetwork.regtest,
      sessionGeneration: 1,
      state: _ironwoodFundedState(noteHeight: noteHeight),
      pendingSends: pending,
      syncClient: SendClient(chainName: 'test'),
      scanExecutor: UnusedScanExecutor(),
      seedHex: seed.seedHex,
      payments: [
        ZcashSendPayment(
          recipient: address.transparentAddress!,
          amountZatoshis: 40000,
        ),
      ],
      targetHeight: 43,
      expiryHeight: 83,
      resolveSaplingProvingParameters: () =>
          throw StateError('transparent output needs no Sapling parameters'),
      regtestNu63ActivationHeight: 40,
    ),
  );
  return (service: service, pending: pending, prepared: prepared);
}

Future<
  ({
    zcash.IronwoodPendingSendState pending,
    zcash.ZcashWalletSyncState state,
    ZcashPreparedWalletSend prepared,
    String address,
  })
>
_prepareMultiIronwoodPayment() async {
  const phrase =
      'abandon abandon abandon abandon abandon abandon abandon abandon '
      'abandon abandon abandon about';
  final seed = zcash.nativeMnemonicToSeed(phrase);
  final address = await zcash.deriveAddress(
    seedHex: seed.seedHex,
    network: zcash.ZcashNetwork.regtest,
  );
  final pending = zcash.IronwoodPendingSendState();
  final state = _ironwoodFundedState();
  final prepared =
      await ZcashProductionWalletSendService(
        spendMaterialProvider: FixtureSpendMaterialProvider(),
        ironwoodPaymentBackend: FixtureIronwoodPaymentBackend(),
      ).prepare(
        ZcashSendPreparationRequest(
          network: zcash.ZcashNetwork.regtest,
          sessionGeneration: 1,
          state: state,
          pendingSends: pending,
          syncClient: SendClient(chainName: 'test'),
          scanExecutor: UnusedScanExecutor(),
          seedHex: seed.seedHex,
          payments: [
            ZcashSendPayment(
              recipient: address.ua,
              amountZatoshis: 20000,
              memo: Uint8List.fromList([1]),
            ),
            ZcashSendPayment(
              recipient: address.ua,
              amountZatoshis: 20000,
              memo: Uint8List.fromList([2]),
            ),
          ],
          targetHeight: 43,
          expiryHeight: 83,
          resolveSaplingProvingParameters: () =>
              throw StateError('Ironwood outputs need no Sapling parameters'),
          regtestNu63ActivationHeight: 40,
        ),
      );
  return (
    pending: pending,
    state: state,
    prepared: prepared,
    address: address.ua,
  );
}

/// [state] as the account with [fingerprint] would hold it, so a fixture
/// scanned for a placeholder account can be stored for a real wallet.
zcash.ZcashWalletSyncState _withAccountFingerprint(
  zcash.ZcashWalletSyncState state,
  String fingerprint,
) {
  final json = state.toJson();
  json['account_fingerprint'] = fingerprint;
  for (final field in ['sapling', 'orchard', 'ironwood', 'transparent']) {
    final store = (json[field] as Map).cast<String, Object?>();
    if (store['account_fingerprint'] != null) {
      store['account_fingerprint'] = fingerprint;
    }
    json[field] = store;
  }
  return zcash.ZcashWalletSyncState.fromJson(json);
}

Future<ZcashWallet> _wallet(
  SendClient client,
  ZcashWalletSendService service,
  String id, {
  Zcash? coin,
  SecureStorageInterface? secureStorage,
  int restoreHeight = 43,
  ZcashSaplingParameterResolver? saplingParameterResolver,
  ValueListenable<int?>? saplingReceived,
  int? spendable,
}) async {
  final currency = coin ?? Zcash(CryptoCurrencyNetwork.main);
  final wallet = await Wallet.create(
    walletInfo: WalletInfo(
      walletId: 'zcash-send-$id',
      name: 'Zcash send fixture',
      mainAddressType: AddressType.zcashUnified,
      coinName: currency.identifier,
      restoreHeight: restoreHeight,
    ),
    mainDB: MainDB.instance,
    secureStorageInterface: secureStorage ?? MemorySecrets(),
    nodeService: SendNodes(),
    prefs: SessionPrefs(),
    mnemonic:
        'abandon abandon abandon abandon abandon abandon abandon abandon '
        'abandon abandon abandon about',
    mnemonicPassphrase: '',
  ) as ZcashWallet;
  wallet.configureAccountSessionFactory(
    (network) =>
        ZcashAccountSession(network: network, clientFactory: (_) => client),
  );
  wallet.configureSendService(service);
  if (saplingParameterResolver != null) {
    wallet.configureSaplingParameterResolver(
      saplingParameterResolver,
      received: saplingReceived,
      totalBytes: saplingReceived == null ? null : 52000000,
    );
  }
  if (currency.nativeNetwork == zcash.ZcashNetwork.regtest) {
    wallet.configureRegtestConsensus(nu63ActivationHeight: 130);
  }
  await wallet.init(isRestore: true);
  if (spendable != null) {
    // What the send form shows as the balance the wallet can spend.
    final funds = Amount(rawValue: BigInt.from(spendable), fractionDigits: 8);
    await wallet.info.updateBalance(
      newBalance: Balance(
        total: funds,
        spendable: funds,
        blockedTotal: Amount(rawValue: BigInt.zero, fractionDigits: 8),
        pendingSpendable: Amount(rawValue: BigInt.zero, fractionDigits: 8),
      ),
      isar: MainDB.instance.isar,
    );
  }
  return wallet;
}

/// Unspent Orchard notes as a sync stores them, without witnesses: one of
/// 3.7006 ZEC from block 20, and one of 0.005 ZEC and one of nothing from
/// block 21. With [firstSpent], the first was spent in block 38, where a
/// note of [change] took its place when one is given, in the transaction
/// [_changeTx].
zcash.ZcashWalletSyncState _orchardFundedState({
  bool firstSpent = false,
  int? change,
  int secondNote = 500000,
}) {
  const fingerprint = 'fixture-account';
  final state = zcash.ZcashWalletSyncState.atBirthday(
    cursor: zcash.ZcashLightwalletdSyncCursor.origin(height: 1),
    network: zcash.ZcashAddressNetwork.regtest,
    accountFingerprint: fingerprint,
  );
  zcash.ZcashScannedNote note(
    int height,
    String tx,
    int value,
    int position, {
    String? txid,
  }) => zcash.ZcashScannedNote(
    height: height,
    tx: txid ?? tx * 32,
    output: 0,
    value: value,
    pool: 'orchard',
    nullifier: '${tx}00' * 16,
    commitmentPosition: position,
    recipient: 'uregtest1-wallet-orchard-note',
    rseed: '11' * 32,
    rho: '22' * 32,
    noteVersion: 'v2',
  );
  state.orchard.apply(
    zcash.ZcashScanResult(
      scannedBlocks: 2,
      discoveredNotes: 3,
      totalValue: 370060500 + secondNote,
      notes: [
        note(20, 'b1', 370060500, 0),
        note(21, 'b2', secondNote, 1),
        note(21, 'b3', 0, 2),
      ],
      scannedHeightRange: const zcash.CompactBlockScanRange(start: 20, end: 21),
      orchardAnchor: 'cc' * 32,
    ),
    accountFingerprint: fingerprint,
  );
  if (firstSpent) {
    state.orchard.apply(
      zcash.ZcashScanResult(
        scannedBlocks: 17,
        discoveredNotes: change == null ? 0 : 1,
        totalValue: change ?? 0,
        notes: [if (change != null) note(38, 'b4', change, 3, txid: _changeTx)],
        spends: [
          zcash.ZcashObservedSpend(
            height: 38,
            tx: 'b5' * 32,
            pool: 'orchard',
            nullifier: 'b100' * 16,
            index: 0,
          ),
        ],
        scannedHeightRange: const zcash.CompactBlockScanRange(
          start: 22,
          end: 38,
        ),
        orchardAnchor: 'cd' * 32,
      ),
      accountFingerprint: fingerprint,
    );
  }
  return state;
}

/// The transaction of block 38 in [_orchardFundedState], in the byte order
/// a scan reads it in. Unlike a txid of one repeated byte, it does not read
/// the same in the order nodes show.
const _changeTx =
    '0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20';

/// A regtest wallet whose stored state is [state], synced to block 42, the
/// tip of its node, and whose stored migration of Orchard funds is
/// [migration]. With the store its moves are kept in. Each connection it
/// makes is told in [endpoints].
Future<(ZcashWallet, ZcashEncryptedPendingSendStore)> _orchardWallet(
  String id,
  ZcashWalletSendService service,
  SendClient client, {
  required zcash.ZcashWalletSyncState state,
  ZcashMigrationRecord? migration,
  List<ZcashEndpoint>? endpoints,
  Prefs? prefs,
}) async {
  final secrets = MemorySecrets();
  final original = await _wallet(
    SendClient(chainName: 'test'),
    RecordingSendService(),
    id,
    coin: Zcash.regtest(),
    secureStorage: secrets,
    restoreHeight: 1,
  );
  final walletId = original.walletId;
  await original.exit();

  final metadata = zcash.deriveNativeAccountMetadata(
    seedHex: zcash
        .nativeMnemonicToSeed(
          'abandon abandon abandon abandon abandon abandon abandon abandon '
          'abandon abandon abandon about',
        )
        .seedHex,
    network: zcash.ZcashNetwork.regtest,
  );
  // Every pool is scanned from the block of the first note through the tip.
  const covered = zcash.ZcashScanResult(
    scannedBlocks: 23,
    discoveredNotes: 0,
    totalValue: 0,
    notes: [],
    scannedHeightRange: zcash.CompactBlockScanRange(start: 20, end: 42),
  );
  final orchardEnd = state.orchard.coveredThrough ?? 0;
  state.sapling.apply(covered, accountFingerprint: state.accountFingerprint);
  state.ironwood.apply(covered, accountFingerprint: state.accountFingerprint);
  state.orchard.apply(
    zcash.ZcashScanResult(
      scannedBlocks: 42 - orchardEnd,
      discoveredNotes: 0,
      totalValue: 0,
      notes: const [],
      scannedHeightRange: zcash.CompactBlockScanRange(
        start: orchardEnd + 1,
        end: 42,
      ),
    ),
    accountFingerprint: state.accountFingerprint,
  );
  final root = await StackFileSystem.applicationRootDirectory();
  await ZcashEncryptedWalletStateStore(
    path: path.join(root.path, 'zcash', '$walletId.state'),
    walletId: walletId,
    network: zcash.ZcashAddressNetwork.regtest.name,
    accountFingerprint: metadata.fingerprint,
    secureStorage: secrets,
  ).save(
    ZcashPersistedWalletState(
      syncState: _withAccountFingerprint(
        zcash.ZcashWalletSyncState(
          cursor: zcash.ZcashLightwalletdSyncCursor.origin(height: 43),
          network: state.network,
          accountFingerprint: state.accountFingerprint,
          sapling: state.sapling,
          orchard: state.orchard,
          ironwood: state.ironwood,
          transparent: state.transparent,
        ),
        metadata.fingerprint,
      ),
      observedChainHeight: 42,
    ),
  );
  final store = ZcashEncryptedPendingSendStore(
    path: path.join(root.path, 'zcash', '$walletId.pending'),
    walletId: walletId,
    network: zcash.ZcashAddressNetwork.regtest.name,
    accountFingerprint: metadata.fingerprint,
    secureStorage: secrets,
  );
  if (migration != null) await store.saveOrchardMigration(migration);

  final wallet = await Wallet.load(
    walletId: walletId,
    mainDB: MainDB.instance,
    secureStorageInterface: secrets,
    nodeService: SendNodes(),
    prefs: prefs ?? SessionPrefs(),
  ) as ZcashWallet;
  wallet.configureAccountSessionFactory(
    (network) => ZcashAccountSession(
      network: network,
      clientFactory: (endpoint) {
        endpoints?.add(endpoint);
        return client;
      },
    ),
  );
  // The Orchard notes are from before NU6.3, and the spend is after it.
  wallet.configureRegtestConsensus(nu63ActivationHeight: 30);
  wallet.configureSendService(service);
  // The stored state is read without the node.
  await wallet.init();
  return (wallet, store);
}

/// Runs [onPendingKeyRead] when the key of a pending-send file is read.
final class _PendingKeyReadHook extends MemorySecrets {
  void Function()? onPendingKeyRead;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #read &&
        (invocation.namedArguments[#key] as String).contains('pending')) {
      onPendingKeyRead?.call();
    }
    return super.noSuchMethod(invocation);
  }
}
