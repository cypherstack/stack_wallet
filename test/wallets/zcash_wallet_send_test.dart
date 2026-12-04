import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:fixnum/fixnum.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/balance.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/address.dart';
import 'package:stackwallet/models/node_model.dart';
import 'package:stackwallet/services/node_service.dart';
import 'package:stackwallet/utilities/amount/amount.dart';
import 'package:stackwallet/utilities/flutter_secure_storage_interface.dart';
import 'package:stackwallet/utilities/stack_file_system.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/models/tx_data.dart';
import 'package:stackwallet/wallets/wallet/impl/zcash_wallet.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_account_session.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_pending_send_store.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_send.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_wallet_state.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_wallet_state_controller.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

import '../support/isar_test_utils.dart';
import 'support/xelis_test_fakes.dart';
import 'support/zcash_test_coins.dart';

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

  @override
  Future<void> close() async {}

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
    int maxUtxos = 10000,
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

  @override
  Future<ZcashPreparedWalletSend> prepare(
    ZcashSendPreparationRequest request,
  ) async {
    this.request = request;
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
  final List<zcash.IronwoodPaymentNativeRequest> builds = [];

  static int _fee(zcash.IronwoodPaymentNativeRequest request) =>
      5000 * max<int>(request.saplingSpends.length, 2) + 10000;

  static int _input(zcash.IronwoodPaymentNativeRequest request) =>
      request.saplingSpends.fold(0, (sum, spend) => sum + spend.valueZatoshis);

  static int _change(zcash.IronwoodPaymentNativeRequest request) =>
      request.outputs.fold(0, (sum, output) => sum + output.valueZatoshis);

  @override
  zcash.IronwoodFeeQuote quote(zcash.IronwoodPaymentNativeRequest request) =>
      zcash.IronwoodFeeQuote(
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
        selection: const zcash.TransparentInputSelection(
          coins: [
            zcash.TrackedTransparentCoin(
              utxo: zcash.AddressUtxo(
                address: 't1fixture',
                txid: coinTxid,
                outputIndex: 1,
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
      encodedRecipient: request.ironwoodChangeAddress,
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

/// Builds each transfer from Orchard it is asked for as a transaction of
/// its own, `0a01`, `0a02` and so on, and broadcasts as the wallet does.
final class OrchardTransferSendService implements ZcashWalletSendService {
  final List<ZcashSendPreparationRequest> requests = [];

  @override
  Future<ZcashPreparedWalletSend> prepare(
    ZcashSendPreparationRequest request,
  ) async {
    requests.add(request);
    final transfer = request.orchardTransfer!;
    final count = requests.length.toRadixString(16).padLeft(2, '0');
    return ZcashPreparedOrchardTransfer(
      transfer: transfer,
      transactionHex: '0a$count',
      txid: 'c1$count' * 16,
      noteZatoshis: ZcashProductionWalletSendService.unspentOrchardNotes(
        request.state,
      ).firstWhere((note) => note.nullifier == transfer.noteNullifier).value,
      sessionGeneration: request.sessionGeneration,
      encodedRecipient: request.ironwoodChangeAddress,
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

  @override
  Future<ZcashSubmissionAcknowledgement> submitTransaction(
    Uint8List transaction,
  ) async {
    attempts++;
    if (lose) throw StateError('the connection was lost');
    if (unsent) throw const ZcashNotSubmittedException('nothing was sent');
    return refuse
        ? ZcashSubmissionAcknowledgement(errorCode: -26, errorMessage: refusal)
        : super.submitTransaction(transaction);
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
    expect(service.request!.ironwoodChangeAddress, address);

    final reviewed = prepared.copyWith(note: 'local-only review note');
    final confirmed = await wallet.confirmSend(txData: reviewed);

    expect(confirmed.txid, prepared.txid);
    expect(service.broadcastPrepared, isA<FixturePreparedSend>());
    expect(client.submitted, [
      Uint8List.fromList([0, 255, 16]),
    ]);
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
      throwsA(isA<StateError>()),
    );
    await wallet.confirmSend(txData: prepared);
    expect(client.submitted.single, Uint8List.fromList([0, 255, 32]));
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
        throwsA(isA<StateError>()),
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
        throwsA(isA<StateError>()),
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
            ironwoodChangeAddress: address.ua,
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
          ironwoodChangeAddress: address.ua,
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
              ironwoodChangeAddress: address.ua,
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
        expect(build.ironwoodOutput.address, address.ua);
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
              ironwoodChangeAddress: address.ua,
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
                  'spends 3 at most. Send 0.00105 ZEC first, which is what '
                  'the 3 largest hold after the fee, and then the rest.',
            ),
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
    const refusal = ZcashBroadcastRejectedException(
      errorCode: -27,
      message: 'transaction already in block chain',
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
      'a send that was being submitted before a restart stays as it is when '
          'the node refuses its copy',
    ),
    (
      'no answer',
      'a send the node gave no answer to is reported as that, and a refresh '
          'submits it again once it is no longer the prepared one',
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
      if (scenario == 'no answer') {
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

        // While the confirmation view holds it, a refresh leaves it there:
        // confirming again submits it.
        client.lose = false;
        await restored.updateTransactions();
        expect(client.attempts, 1);

        // The user leaves the view. The send is on file, and the next
        // refresh hands it to the node again, as they were told.
        await restored.cancelSend(txData: prepared);
        await restored.updateTransactions();
        expect(client.attempts, 2);
        expect(
          await onFile(),
          zcash.IronwoodPendingBroadcastState.acknowledged,
        );
        expect(
          client.submitted.single
              .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
              .join(),
          prepared.raw,
        );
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
        if (scenario == 'left submitting') {
          expect(
            await afterRefresh(),
            zcash.IronwoodPendingBroadcastState.acknowledged,
          );
          expect(
            client.submitted.single
                .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
                .join(),
            fixture.prepared.transactionHex,
          );
        } else {
          // A node refuses a transaction it has, and one it will never
          // take: the send is not asked about again.
          client.refuse = true;
          expect(
            await afterRefresh(),
            zcash.IronwoodPendingBroadcastState.indeterminate,
          );
        }
        expect(client.attempts, 2);
        await afterRefresh();
        expect(client.attempts, 2);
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
      ZcashOrchardTransferRecord? orchardTransfer,
      void Function(int scannedBlocks, int totalBlocks)? onWitnessProgress,
    }) => ZcashSendPreparationRequest(
      network: zcash.ZcashNetwork.regtest,
      sessionGeneration: 1,
      state: state,
      pendingSends: pending,
      syncClient: client ?? MoveChainClient(),
      scanExecutor: scanExecutor ?? UnusedScanExecutor(),
      seedHex: seedHex,
      ironwoodChangeAddress: address.ua,
      payments: const [],
      // The tip is block 45, so a move anchors to block 42.
      targetHeight: tip + 1,
      expiryHeight: tip + 41,
      resolveSaplingProvingParameters: () async => parameters,
      regtestNu63ActivationHeight: 40,
      moveFrom: pool,
      saplingChangeAddress: address.saplingAddress,
      unavailableOutpoints: unavailableOutpoints,
      orchardTransfer: orchardTransfer,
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
      final cancellation = ZcashMoveCancellation();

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
        throwsA(isA<ZcashMoveCancelledException>()),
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
              return zcash.ShieldingPreparedSend(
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
      expect(prepared.expiryHeight, 83 + zcashAnchorDepth);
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
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('exact prepared transaction artifact'),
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
      // again, once.
      await wallet.cancelSend(txData: lost);
      await wallet.updateTransactions();
      expect(client.attempts, 5);
      expect(client.submitted.single, Uint8List.fromList([0, 255, 32]));
      await wallet.updateTransactions();
      expect(client.attempts, 5);
      final again = await wallet.prepareMoveToIronwood(
        ZcashMovablePool.transparent,
      );
      expect(service.requests.last.unavailableOutpoints, {outpoint});

      // A refusal of the same transaction afterwards does not free them: the
      // node may refuse what it already has.
      client.refuse = true;
      await expectLater(
        wallet.confirmSend(txData: again),
        throwsA(isA<ZcashBroadcastRejectedException>()),
      );
      client.refuse = false;
      final accepted = await wallet.prepareMoveToIronwood(
        ZcashMovablePool.transparent,
      );
      expect(service.requests.last.unavailableOutpoints, {outpoint});

      // One that the node takes holds its coins too.
      await wallet.confirmSend(txData: accepted);
      expect(client.submitted, hasLength(2));
      expect(client.submitted.last, Uint8List.fromList([0, 255, 32]));
      await wallet.prepareMoveToIronwood(ZcashMovablePool.transparent);
      expect(service.requests.last.unavailableOutpoints, {outpoint});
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
        cancellation: ZcashMoveCancellation(),
      );
      expect(progress, [(1000, 4000)]);

      // Cancelled before it started: nothing is prepared, and the move
      // prepared before stays the prepared one.
      await expectLater(
        wallet.prepareMoveToIronwood(
          ZcashMovablePool.transparent,
          cancellation: ZcashMoveCancellation()..cancel(),
        ),
        throwsA(isA<ZcashMoveCancelledException>()),
      );
      expect(service.requests, hasLength(1));

      // Cancelled while blocks are read: the reading is stopped where it
      // reports, and nothing is told to the caller any more.
      final reading = ZcashMoveCancellation();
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
        throwsA(isA<ZcashMoveCancelledException>()),
      );
      expect(progress, [(1000, 4000)]);

      // Cancelled after the last block, while the transaction is proved: it
      // is prepared all the same, and dropped.
      final proving = ZcashMoveCancellation();
      service.whilePreparing = (_) => proving.cancel();
      await expectLater(
        wallet.prepareMoveToIronwood(
          ZcashMovablePool.transparent,
          cancellation: proving,
        ),
        throwsA(isA<ZcashMoveCancelledException>()),
      );
      expect(service.requests, hasLength(3));
      // The fixture prepares the same transaction each time: the first one
      // would be taken for it if it were still held.
      await expectLater(
        wallet.confirmSend(txData: kept),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('exact prepared transaction artifact'),
          ),
        ),
      );
      expect(client.attempts, 0);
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

    group('from Orchard', () {
      const activation = 40;
      final zip318 = zcash.Zip318Parameters.forNetwork(
        zcash.ZcashConsensusNetwork.regtest,
        regtestNu63ActivationHeight: activation,
      );

      /// The transfer of 2 ZEC out of the largest note of
      /// [_orchardFundedState], scheduled for block 450.
      ZcashOrchardTransferRecord scheduled(zcash.ZcashWalletSyncState state) =>
          ZcashOrchardTransferRecord(
            noteNullifier: state.orchard.notes.first.nullifier!,
            denominationZatoshis: 200000000,
            feeZatoshis: 15000,
            broadcastHeight: 450,
            expiryHeight: zcash.Zip318Schedule.canonicalExpiryHeight(
              450,
              zip318,
            ),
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

      test('the funds move in the denominations of ZIP 318, each transfer '
          'paying its fee from the same note', () {
        final state = _orchardFundedState();
        // The notes of 3.7006 ZEC and of 0.005 ZEC, and one without value.
        expect(
          ZcashProductionWalletSendService.unspentOrchardNotes(state)
              .map((note) => note.value),
          [370060500, 500000, 0],
        );
        // 2 + 1 + 0.5 + 0.2 ZEC and four fees of 15000 leave 500 zatoshis.
        expect(
          ZcashProductionWalletSendService.orchardTransferParts(370060500),
          [200000000, 100000000, 50000000, 20000000],
        );
        // One zatoshi less does not pay the fee of the last transfer.
        expect(
          ZcashProductionWalletSendService.orchardTransferParts(370059999),
          [200000000, 100000000, 50000000, 10000000, 5000000, 2000000, 2000000],
        );
        // Less than the smallest denomination and its fee moves nothing.
        expect(
          ZcashProductionWalletSendService.orchardTransferParts(1014999),
          isEmpty,
        );
        expect(ZcashProductionWalletSendService.orchardTransferParts(1015000), [
          1000000,
        ]);
        expect(
          ZcashProductionWalletSendService.moveFeeZatoshis(
            ZcashMovablePool.orchard,
            1,
          ),
          ZcashProductionWalletSendService.orchardTransferFeeZatoshis,
        );
        expect(
          ZcashProductionWalletSendService.orchardTransferFeeZatoshis,
          15000,
        );
      });

      test('the next transfer is one denomination of the largest note, sent '
          'a random time after the first boundary the note can anchor to', () {
        final state = _orchardFundedState();
        final denominations = <int>{};
        final heights = <int>{};
        for (var seed = 0; seed < 40; seed++) {
          // The chain is at block 120: the note of block 20 can anchor to
          // the boundary at 144 once the one at 288 exists.
          final next = ZcashProductionWalletSendService.scheduleOrchardTransfer(
            state: state,
            chainHeight: 120,
            parameters: zip318,
            random: Random(seed),
          )!;
          expect(next.noteNullifier, state.orchard.notes.first.nullifier);
          expect(next.feeZatoshis, 15000);
          expect(next.wasSubmitted, isFalse);
          expect(next.broadcastHeight, inInclusiveRange(288, 288 + 576));
          expect(
            next.expiryHeight,
            zcash.Zip318Schedule.canonicalExpiryHeight(
              next.broadcastHeight,
              zip318,
            ),
          );
          denominations.add(next.denominationZatoshis);
          heights.add(next.broadcastHeight);
        }
        // Any of the note's denominations, at differing heights.
        expect(denominations, {200000000, 100000000, 50000000, 20000000});
        expect(heights.length, greaterThan(10));

        // From a chain that is past those boundaries the wait starts now.
        final late = ZcashProductionWalletSendService.scheduleOrchardTransfer(
          state: state,
          chainHeight: 5000,
          parameters: zip318,
          random: Random(1),
        )!;
        expect(late.broadcastHeight, inInclusiveRange(5000, 5576));

        // Notes that fund no transfer schedule none.
        expect(
          ZcashProductionWalletSendService.scheduleOrchardTransfer(
            state: _orchardFundedState(firstSpent: true, change: 900000),
            chainHeight: 5000,
            parameters: zip318,
            random: Random(1),
          ),
          isNull,
        );
      });

      test('a transfer is anchored at a shared boundary, witnessed there and '
          'built to its schedule', () async {
        final state = _orchardFundedState();
        final note = state.orchard.notes.first;
        final transfer = scheduled(state);
        final client = MoveChainClient()..orchardTree = true;
        final scans = WitnessScanExecutor(
          notes: [_witnessed(note)],
          pool: 'orchard',
        );
        final plans = <zcash.Zip318TransferPlan>[];
        final read = <(int, int)>[];
        final service = ZcashProductionWalletSendService(
          witnessChunkBlocks: 100,
          random: Random(7),
          orchardTransferBuilder: ({required request, required plan}) {
            plans.add(plan);
            return built(plan);
          },
        );

        final prepared = await service.prepare(
          request(
            state: state,
            pending: zcash.IronwoodPendingSendState(),
            pool: ZcashMovablePool.orchard,
            client: client,
            scanExecutor: scans,
            tip: 500,
            orchardTransfer: transfer,
            onWitnessProgress: (scanned, total) => read.add((scanned, total)),
          ),
        );

        // At block 500 the boundaries are 144, 288 and 432. The newest is
        // never used, so the anchor is one of the other two.
        final plan = plans.single;
        expect(plan.anchorHeight, anyOf(144, 288));
        // What is read of the blocks from the note's, block 20, to the
        // anchor is reported after each piece of a hundred.
        final blocks = plan.anchorHeight - 20 + 1;
        expect(read.first, (100, blocks));
        expect(read.last, (blocks, blocks));
        expect(client.treeHeights.first, plan.anchorHeight);
        // The note is found again from its block, and the scan ends at the
        // anchor, not at the tip.
        expect(client.ranges.first.$1, 20);
        expect(client.ranges.last, (plan.anchorHeight, plan.anchorHeight));
        expect(
          client.ranges.every((range) => range.$2 <= plan.anchorHeight),
          isTrue,
        );
        final envelope = scans.envelopes.first;
        expect(envelope.includeOrchardWitnesses, isTrue);
        expect(envelope.includeSaplingWitnesses, isFalse);
        expect(envelope.priorOrchardFrontier, 'orchard-tree-19');
        expect(scans.envelopes.last.blocks, isEmpty);
        expect(
          scans.envelopes.last.priorOrchardFrontier,
          'orchard-tree-${plan.anchorHeight}',
        );

        // One note in, its denomination to Ironwood, the rest back.
        expect(plan.funding.note.nullifier, note.nullifier);
        expect(plan.funding.note.witness, isNotNull);
        expect(plan.orchardAnchorHex, 'aa' * 32);
        expect(plan.ironwoodAnchorHex, 'bb' * 32);
        expect(plan.ironwoodOutputZatoshis, 200000000);
        expect(plan.orchardChangeZatoshis, 370060500 - 200000000 - 15000);
        expect(plan.recipientAddress, address.ua);
        expect(plan.targetHeight, 501);
        expect(plan.expiryHeight, transfer.expiryHeight);

        final artifact = prepared as ZcashPreparedOrchardTransfer;
        expect(artifact.transfer, same(transfer));
        expect(artifact.isResubmission, isFalse);
        expect(artifact.transactionHex, '0a0b');
        expect(artifact.txid, 'ab' * 32);
        expect(artifact.amountZatoshis, 200000000);
        expect(artifact.feeZatoshis, 15000);
        expect(artifact.inputZatoshis, 370060500);
        expect(artifact.changeZatoshis, 370060500 - 200000000 - 15000);
        expect(artifact.encodedRecipient, address.ua);
        expect(artifact.actualOutputPool, zcash.ProposalOutputPool.ironwood);
        expect(artifact.expiryHeight, transfer.expiryHeight);
      });

      test('an Ironwood tree without notes anchors the output at the empty '
          'root', () async {
        final state = _orchardFundedState();
        final plans = <zcash.Zip318TransferPlan>[];
        await ZcashProductionWalletSendService(
          random: Random(7),
          orchardTransferBuilder: ({required request, required plan}) {
            plans.add(plan);
            return built(plan);
          },
        ).prepare(
          request(
            state: state,
            pending: zcash.IronwoodPendingSendState(),
            pool: ZcashMovablePool.orchard,
            client: EmptyIronwoodChainClient()..orchardTree = true,
            scanExecutor: WitnessScanExecutor(
              notes: [_witnessed(state.orchard.notes.first)],
              pool: 'orchard',
            ),
            tip: 500,
            orchardTransfer: scheduled(state),
          ),
        );
        expect(
          plans.single.ironwoodAnchorHex,
          zcash.orchardFamilyEmptyTreeRootHex,
        );
      });

      test(
        'a transfer is refused before its block, without an anchor, '
        'without its note, and when it is not built to its schedule',
        () async {
          final state = _orchardFundedState();
          final note = state.orchard.notes.first;
          var builds = 0;
          Future<ZcashPreparedWalletSend> prepare({
            zcash.ZcashWalletSyncState? from,
            int tip = 500,
            ZcashOrchardTransferRecord? transfer,
            int? fee,
            bool orchardTree = true,
          }) =>
              ZcashProductionWalletSendService(
                random: Random(7),
                orchardTransferBuilder: ({required request, required plan}) {
                  builds++;
                  return built(plan, fee: fee);
                },
              ).prepare(
                request(
                  state: from ?? state,
                  pending: zcash.IronwoodPendingSendState(),
                  pool: ZcashMovablePool.orchard,
                  client: MoveChainClient()..orchardTree = orchardTree,
                  scanExecutor: WitnessScanExecutor(
                    notes: [_witnessed(note)],
                    pool: 'orchard',
                  ),
                  tip: tip,
                  orchardTransfer: transfer ?? scheduled(state),
                ),
              );
          Matcher refused(String part) => throwsA(
            isA<ZcashMoveException>().having(
              (e) => e.message,
              'message',
              contains(part),
            ),
          );

          // One block before the block it was scheduled for.
          await expectLater(
            prepare(tip: 449),
            refused('scheduled for height 450 and the chain is at 449'),
          );
          // At block 200 the only boundary is the newest one, which is never
          // used.
          await expectLater(
            prepare(
              tip: 200,
              transfer: ZcashOrchardTransferRecord(
                noteNullifier: note.nullifier!,
                denominationZatoshis: 200000000,
                feeZatoshis: 15000,
                broadcastHeight: 150,
                expiryHeight: 69120,
              ),
            ),
            refused('cannot be anchored now'),
          );
          // A server without an Orchard tree at the boundary.
          await expectLater(
            prepare(orchardTree: false),
            refused('cannot be anchored now'),
          );
          // The note was spent.
          await expectLater(
            prepare(from: _orchardFundedState(firstSpent: true)),
            refused('no longer in the wallet'),
          );
          // A schedule that can no longer be mined.
          await expectLater(
            prepare(
              tip: 500,
              transfer: ZcashOrchardTransferRecord(
                noteNullifier: note.nullifier!,
                denominationZatoshis: 200000000,
                feeZatoshis: 15000,
                broadcastHeight: 450,
                expiryHeight: 480,
              ),
            ),
            refused('cannot be made now'),
          );
          // An amount the note does not hold.
          await expectLater(
            prepare(
              transfer: ZcashOrchardTransferRecord(
                noteNullifier: note.nullifier!,
                denominationZatoshis: 500000000,
                feeZatoshis: 15000,
                broadcastHeight: 450,
                expiryHeight: 69120,
              ),
            ),
            refused('cannot be made now'),
          );
          expect(builds, 0);
          // A builder that charges another fee.
          await expectLater(prepare(fee: 20000), throwsStateError);
          expect(builds, 1);
          // Without a schedule there is nothing to build.
          await expectLater(
            const ZcashProductionWalletSendService().prepare(
              request(
                state: state,
                pending: zcash.IronwoodPendingSendState(),
                pool: ZcashMovablePool.orchard,
              ),
            ),
            throwsStateError,
          );
        },
      );
    });

    group('the wallet moves its Orchard funds', () {
      const tx = 'c1';

      test('nothing is scheduled until it is asked for, and a scheduled '
          'transfer is refused until its block', () async {
        final service = OrchardTransferSendService();
        final (wallet, store) = await _orchardWallet(
          'orchard-schedule',
          service,
          RefusingSendClient(chainName: 'test'),
          state: _orchardFundedState(),
        );
        wallet.configureOrchardRandom(Random(3));

        // 3.7 ZEC move in four transfers: the rest is fees and dust.
        final funds = await wallet.movableFunds();
        expect(funds[ZcashMovablePool.orchard]!.raw, BigInt.from(370000000));
        final before = await wallet.orchardMigration();
        expect(before.movable.raw, BigInt.from(370000000));
        expect(before.transfersLeft, 4);
        expect(before.chainHeight, 42);
        expect(before.nextAmount, isNull);
        expect(before.nextIsDue, isFalse);
        expect(before.nextWait, isNull);
        expect(await store.loadOrchardTransfer(), isNull);

        // Scheduling draws the next transfer once and keeps it. The first
        // boundary above NU6.3 and the note is 144, and the transfer waits
        // for the one after it.
        final drawn = await wallet.orchardMigration(schedule: true);
        final record = (await store.loadOrchardTransfer())!;
        expect(record.broadcastHeight, greaterThanOrEqualTo(288));
        expect(record.wasSubmitted, isFalse);
        expect([
          200000000,
          100000000,
          50000000,
          20000000,
        ], contains(record.denominationZatoshis));
        expect(drawn.nextAmount!.raw, BigInt.from(record.denominationZatoshis));
        expect(drawn.nextHeight, record.broadcastHeight);
        expect(drawn.nextIsDue, isFalse);
        expect(drawn.nextWasSent, isFalse);
        expect(
          drawn.nextWait,
          Duration(seconds: (record.broadcastHeight - 42) * 75),
        );
        final again = await wallet.orchardMigration(schedule: true);
        expect(again.nextHeight, record.broadcastHeight);
        expect(again.nextAmount!.raw, drawn.nextAmount!.raw);

        // It is not built before its block.
        await expectLater(
          wallet.prepareMoveToIronwood(ZcashMovablePool.orchard),
          throwsA(
            isA<ZcashMoveException>().having(
              (e) => e.message,
              'message',
              'The next transfer is scheduled for block '
                  '${record.broadcastHeight}. The chain is at block 42.',
            ),
          ),
        );
        expect(service.requests, isEmpty);
        await wallet.exit();
      });

      test('a wallet without Orchard funds has nothing to schedule', () async {
        final service = OrchardTransferSendService();
        final (wallet, store) = await _orchardWallet(
          'orchard-none',
          service,
          RefusingSendClient(chainName: 'test'),
          state: _orchardFundedState(firstSpent: true, change: 900000),
        );
        final status = await wallet.orchardMigration(schedule: true);
        expect(status.transfersLeft, 0);
        expect(status.movable.raw, BigInt.zero);
        expect(status.nextAmount, isNull);
        expect(await store.loadOrchardTransfer(), isNull);
        await expectLater(
          wallet.prepareMoveToIronwood(ZcashMovablePool.orchard),
          throwsA(
            isA<ZcashMoveException>().having(
              (e) => e.message,
              'message',
              contains('no Orchard funds'),
            ),
          ),
        );
        expect(service.requests, isEmpty);
        await wallet.exit();
      });

      test('a transfer whose block has come is built, and one that may have '
          'reached the node is sent again as the same transaction', () async {
        final state = _orchardFundedState();
        final note = state.orchard.notes.first;
        final due = ZcashOrchardTransferRecord(
          noteNullifier: note.nullifier!,
          denominationZatoshis: 100000000,
          feeZatoshis: 15000,
          broadcastHeight: 40,
          expiryHeight: 69120,
        );
        final client = RefusingSendClient(chainName: 'test');
        final service = OrchardTransferSendService();
        final (wallet, store) = await _orchardWallet(
          'orchard-transfer',
          service,
          client,
          state: state,
          transfer: due,
        );
        final own = (await wallet.getCurrentReceivingAddress())!.value;

        final status = await wallet.orchardMigration();
        expect(status.nextAmount!.raw, BigInt.from(100000000));
        expect(status.nextHeight, 40);
        expect(status.nextIsDue, isTrue);
        expect(status.nextWait, isNull);

        // A transfer the node refuses the first time was never sent: the
        // schedule stays, and the next preparation builds it again.
        client.refuse = true;
        final refused = await wallet.prepareMoveToIronwood(
          ZcashMovablePool.orchard,
        );
        final request = service.requests.single;
        expect(request.moveFrom, ZcashMovablePool.orchard);
        expect(request.payments, isEmpty);
        expect(request.orchardTransfer!.noteNullifier, note.nullifier);
        expect(request.orchardTransfer!.denominationZatoshis, 100000000);
        expect(request.ironwoodChangeAddress, own);
        expect(refused.recipients!.single.address, own);
        expect(refused.recipients!.single.amount.raw, BigInt.from(100000000));
        expect(refused.fee!.raw, BigInt.from(15000));
        expect(refused.txid, '${tx}01' * 16);
        await expectLater(
          wallet.confirmSend(txData: refused),
          throwsA(isA<ZcashBroadcastRejectedException>()),
        );
        client.refuse = false;
        expect((await store.loadOrchardTransfer())!.wasSubmitted, isFalse);
        expect(await store.loadMoves(), isEmpty);
        expect((await wallet.orchardMigration()).nextWasSent, isFalse);
        // It is no longer the prepared transaction.
        await expectLater(
          wallet.confirmSend(txData: refused),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('exact prepared transaction artifact'),
            ),
          ),
        );

        // A submission without an answer may have reached the node. The
        // transfer is kept with its transaction.
        client.lose = true;
        final lost = await wallet.prepareMoveToIronwood(
          ZcashMovablePool.orchard,
        );
        expect(service.requests, hasLength(2));
        expect(lost.txid, '${tx}02' * 16);
        await expectLater(wallet.confirmSend(txData: lost), throwsStateError);
        client.lose = false;
        final kept = (await store.loadOrchardTransfer())!;
        expect(kept.txid, '${tx}02' * 16);
        expect(kept.transactionHex, '0a02');
        expect(kept.denominationZatoshis, 100000000);
        // It is recorded as a move, which lists it and keeps its fee.
        final move = (await store.loadMoves())['${tx}02' * 16]!;
        expect(move.pool, 'orchard');
        expect(move.movedZatoshis, 100000000);
        expect(move.feeZatoshis, 15000);
        expect(move.expiryHeight, 69120);
        expect(move.outpoints, isEmpty);
        expect((await wallet.orchardMigration()).nextWasSent, isTrue);
        expect((await wallet.orchardMigration()).nextIsDue, isTrue);

        // Preparing it again builds nothing: it is the same transaction.
        final resent = await wallet.prepareMoveToIronwood(
          ZcashMovablePool.orchard,
        );
        expect(service.requests, hasLength(2));
        expect(resent.txid, '${tx}02' * 16);
        expect(resent.raw, '0a02');
        expect(resent.recipients!.single.amount.raw, BigInt.from(100000000));
        expect(resent.fee!.raw, BigInt.from(15000));
        // A node that has it refuses the copy and says that it has it. That
        // is not a failure, and does not free the note.
        client.refuse = true;
        client.refusal = 'transaction already exists in mempool';
        await wallet.confirmSend(txData: resent);
        // Any other refusal is one: the transfer is not reported as sent,
        // and stays on file to be sent again.
        client.refusal = 'refused';
        final copy = await wallet.prepareMoveToIronwood(
          ZcashMovablePool.orchard,
        );
        expect(copy.txid, '${tx}02' * 16);
        await expectLater(
          wallet.confirmSend(txData: copy),
          throwsA(isA<ZcashBroadcastRejectedException>()),
        );
        expect((await wallet.orchardMigration()).nextWasSent, isTrue);
        client.refuse = false;
        expect((await store.loadOrchardTransfer())!.txid, '${tx}02' * 16);

        // A node that lost it takes it again.
        final third = await wallet.prepareMoveToIronwood(
          ZcashMovablePool.orchard,
        );
        expect(third.txid, '${tx}02' * 16);
        await wallet.confirmSend(txData: third);
        expect(client.submitted.single, Uint8List.fromList([10, 2]));
        expect(service.requests, hasLength(2));
        // Scheduling does not replace a transfer that is not mined.
        final waiting = await wallet.orchardMigration(schedule: true);
        expect(waiting.nextWasSent, isTrue);
        expect(waiting.nextAmount!.raw, BigInt.from(100000000));
        // A cancelled confirmation keeps the transfer too.
        final shown = await wallet.prepareMoveToIronwood(
          ZcashMovablePool.orchard,
        );
        await wallet.cancelSend(txData: shown);
        expect((await store.loadOrchardTransfer())!.txid, '${tx}02' * 16);
        await wallet.exit();
      });

      test('a transfer that never left the wallet stays scheduled and '
          'leaves no record', () async {
        final state = _orchardFundedState();
        final due = ZcashOrchardTransferRecord(
          noteNullifier: state.orchard.notes.first.nullifier!,
          denominationZatoshis: 100000000,
          feeZatoshis: 15000,
          broadcastHeight: 40,
          expiryHeight: 69120,
        );
        final client = RefusingSendClient(chainName: 'test')..unsent = true;
        final (wallet, store) = await _orchardWallet(
          'orchard-unsent',
          OrchardTransferSendService(),
          client,
          state: state,
          transfer: due,
        );

        final unsent = await wallet.prepareMoveToIronwood(
          ZcashMovablePool.orchard,
        );
        await expectLater(
          wallet.confirmSend(txData: unsent),
          throwsA(isA<ZcashNotSubmittedException>()),
        );
        expect((await store.loadOrchardTransfer())!.wasSubmitted, isFalse);
        expect(await store.loadMoves(), isEmpty);
        expect((await wallet.orchardMigration()).nextWasSent, isFalse);
        await wallet.exit();
      });

      test('once a transfer is mined the next is drawn from its change, and '
          'one that can no longer be mined is drawn again', () async {
        final spentNote = _orchardFundedState().orchard.notes.first;
        ZcashOrchardTransferRecord sent(int expiry) =>
            ZcashOrchardTransferRecord(
              noteNullifier: spentNote.nullifier!,
              denominationZatoshis: 100000000,
              feeZatoshis: 15000,
              broadcastHeight: 30,
              expiryHeight: expiry,
              txid: 'ee' * 32,
              transactionHex: '0a0b',
            );

        // The note of the stored transfer is spent, and its change of
        // 2.70045 ZEC is in the wallet.
        final mined = await _orchardWallet(
          'orchard-mined',
          OrchardTransferSendService(),
          RefusingSendClient(chainName: 'test'),
          state: _orchardFundedState(firstSpent: true, change: 270045500),
          transfer: sent(69120),
        );
        mined.$1.configureOrchardRandom(Random(5));
        final after = await mined.$1.orchardMigration();
        expect(after.nextAmount, isNull);
        // 2 + 0.5 + 0.2 ZEC and three fees leave 500 zatoshis of it.
        expect(after.transfersLeft, 3);
        expect(after.movable.raw, BigInt.from(270000000));
        final next = await mined.$1.orchardMigration(schedule: true);
        final record = (await mined.$2.loadOrchardTransfer())!;
        expect(record.noteNullifier, isNot(spentNote.nullifier));
        expect(record.wasSubmitted, isFalse);
        expect([
          200000000,
          50000000,
          20000000,
        ], contains(record.denominationZatoshis));
        expect(next.nextWasSent, isFalse);
        // The change is in block 38: its first boundary is 144.
        expect(record.broadcastHeight, greaterThanOrEqualTo(288));
        await mined.$1.exit();

        // A transfer that expired without being mined: its note is free.
        final expired = await _orchardWallet(
          'orchard-expired',
          OrchardTransferSendService(),
          RefusingSendClient(chainName: 'test'),
          state: _orchardFundedState(),
          transfer: sent(42),
        );
        expect((await expired.$1.orchardMigration()).nextAmount, isNull);
        final redrawn = await expired.$1.orchardMigration(schedule: true);
        final replaced = (await expired.$2.loadOrchardTransfer())!;
        expect(replaced.noteNullifier, spentNote.nullifier);
        expect(replaced.wasSubmitted, isFalse);
        expect(replaced.expiryHeight, greaterThan(42));
        expect(redrawn.nextWasSent, isFalse);
        await expired.$1.exit();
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
      ironwoodChangeAddress: address.ua,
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
          ironwoodChangeAddress: address.ua,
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
    wallet.configureSaplingParameterResolver(saplingParameterResolver);
  }
  if (currency.nativeNetwork == zcash.ZcashNetwork.regtest) {
    wallet.configureRegtestConsensus(nu63ActivationHeight: 130);
  }
  await wallet.init(isRestore: true);
  return wallet;
}

/// Unspent Orchard notes as a sync stores them, without witnesses: one of
/// 3.7006 ZEC from block 20, and one of 0.005 ZEC and one of nothing from
/// block 21. With [firstSpent], the first was spent in block 38, where a
/// note of [change] took its place when one is given.
zcash.ZcashWalletSyncState _orchardFundedState({
  bool firstSpent = false,
  int? change,
}) {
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
      totalValue: 370560500,
      notes: [
        note(20, 'b1', 370060500, 0),
        note(21, 'b2', 500000, 1),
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
        notes: [if (change != null) note(38, 'b4', change, 3)],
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

/// A regtest wallet whose stored state is [state], synced to block 42, the
/// tip of its node, and whose stored Orchard transfer is [transfer]. With
/// the store its transfers are kept in.
Future<(ZcashWallet, ZcashEncryptedPendingSendStore)> _orchardWallet(
  String id,
  ZcashWalletSendService service,
  SendClient client, {
  required zcash.ZcashWalletSyncState state,
  ZcashOrchardTransferRecord? transfer,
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
  if (transfer != null) await store.saveOrchardTransfer(transfer);

  final wallet = await Wallet.load(
    walletId: walletId,
    mainDB: MainDB.instance,
    secureStorageInterface: secrets,
    nodeService: SendNodes(),
    prefs: SessionPrefs(),
  ) as ZcashWallet;
  wallet.configureAccountSessionFactory(
    (network) =>
        ZcashAccountSession(network: network, clientFactory: (_) => client),
  );
  // The Orchard notes are from before NU6.3, and the spend is after it.
  wallet.configureRegtestConsensus(nu63ActivationHeight: 30);
  wallet.configureSendService(service);
  // The stored state is read without the node.
  await wallet.init();
  return (wallet, store);
}
