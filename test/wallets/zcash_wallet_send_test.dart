import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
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

/// A node that refuses every transaction while [refuse] is set, and gives
/// no answer to one while [lose] is.
final class RefusingSendClient extends SendClient {
  RefusingSendClient({super.chainName});

  bool refuse = false;
  bool lose = false;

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
