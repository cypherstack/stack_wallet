import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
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
import 'package:stackwallet/services/event_bus/events/global/tor_connection_status_changed_event.dart';
import 'package:stackwallet/services/event_bus/global_event_bus.dart';
import 'package:stackwallet/utilities/amount/amount.dart';
import 'package:stackwallet/utilities/flutter_secure_storage_interface.dart';
import 'package:stackwallet/utilities/prefs.dart';
import 'package:stackwallet/utilities/stack_file_system.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/models/tx_data.dart';
import 'package:stackwallet/wallets/wallet/impl/zcash_wallet.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_account_session.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_database_delivery.dart';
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
import 'support/zcash_transparent_fixture.dart';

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
  int treeStateCalls = 0;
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
  Future<({int height, String hash})> getTip() async =>
      (height: await getTipHeight(), hash: '');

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
  Future<zcash.TreeState> getTreeState(int height) async {
    treeStateCalls++;
    return treeState ??
        zcash.TreeState(
          hash: List.filled(32, '00').join(),
          height: height,
          time: 1,
        );
  }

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

  /// Invoked at the start of preparation.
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
    required int chainHeight,
    required Future<ZcashSubmissionAcknowledgement> Function(
      String transactionHex,
    )
    submit,
  }) async {
    broadcastPrepared = prepared;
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
    required int chainHeight,
    required Future<ZcashSubmissionAcknowledgement> Function(
      String transactionHex,
    )
    submit,
  }) => throw StateError('parameter fixture must not reach broadcast');
}

/// The database returns a token and a summary. Only 'begin' returns wire
/// bytes, and from then on the send is recorded, as the native library does
/// in the transaction that hands them out.
final class _ProposalDatabase {
  _ProposalDatabase(this.state);
  final zcash.ZcashWalletSyncState state;
  final preparations = <Map<String, Object?>>[];

  /// The recorded sends, as `sends` answers them.
  final recorded = <Map<String, Object?>>[];
  final _reviewed = <Object?, Map<String, Object?>>{};
  final _refused = <Object?>{};
  bool _first = false;

  /// While set, it neither reads nor writes.
  bool failing = false;

  List<zcash.ZcashWalletSend> get sends =>
      zcash.ZcashWalletSend.listFromJson({'sends': recorded});

  Future<Map<String, Object?>> call(Map<String, Object?> request) async {
    if (failing) {
      throw const ZcashStatePersistenceException('no database');
    }
    if (request['op'] == 'sends') {
      return {
        'sends': [
          for (final send in recorded) {...send},
        ],
      };
    }
    final txid = request['txid'];
    final row = recorded.where((send) => send['txid'] == txid).firstOrNull;
    switch (request['action']) {
      case 'prepare':
        break;
      case 'begin':
        _first = request['retry'] == false;
        final reviewed = _reviewed.remove(txid);
        if (_first ? reviewed == null || row != null : row == null) {
          throw const ZcashStatePersistenceException('no authorization');
        }
        if (_first) recorded.add(reviewed!);
        return _fakeDelivery(request);
      case 'accepted':
        row!['accepted'] = true;
        return {};
      case 'refused':
        expect(_first, isTrue, reason: 'only a first attempt can be refused');
        recorded.remove(row);
        _refused.add(txid);
        return {};
      case 'status':
        return {
          'delivery_status': row == null
              ? (_refused.contains(txid) ? 'refused' : 'absent')
              : row['accepted'] == true
              ? 'accepted'
              : 'unknown',
        };
      case 'discard':
        // Its token is used up once the transaction was handed out.
        if (_reviewed.remove(txid) == null) {
          throw const ZcashStatePersistenceException('no authorization');
        }
        return {};
      default:
        return _fakeDelivery(request);
    }
    expect(request['op'], 'delivery');
    expect(request.keys, isNot(contains('witnesses')));
    expect(request.keys, isNot(contains('anchor')));
    preparations.add(request);
    final nullifiers = (request['nullifiers'] as List).cast<String>();
    final outpoints = (request['outpoints'] as List).cast<String>();
    final payments = (request['payments'] as List).cast<Map<String, Object?>>();
    final source = request['source'];
    final input = [
      for (final n in [...state.ironwood.notes, ...state.sapling.notes])
        if (nullifiers.contains(n.nullifier)) n.value,
      for (final c in state.transparent.unspentOutputs)
        if (outpoints.contains('${c.txid}:${c.outputIndex}')) c.valueZatoshis,
    ].fold<int>(0, (sum, v) => sum + v);
    final fee = zcash.NativeZcashFees(
      network: 'regtest',
      targetHeight: (request['tip']! as int) + 1,
      regtestNu63ActivationHeight: 40,
      ironwoodInputs: source == 'ironwood' ? nullifiers.length : 0,
      saplingInputs: source == 'sapling' ? nullifiers.length : 0,
      transparentInputs: outpoints.length,
      ironwoodOutputs:
          payments.where((p) => p['pool'] == 'ironwood').length +
          (request['send_all'] == true ? 0 : 1),
      transparentOutputs: payments
          .where((p) => p['pool'] == 'transparent')
          .length,
      saplingOutputs: payments.where((p) => p['pool'] == 'sapling').length,
    ).fee;
    final amount = payments.isEmpty
        ? input - fee
        : payments.fold<int>(0, (sum, p) => sum + (p['amount'] as int));
    if (source != 'transparent') {
      _reviewed['ee' * 32] = {
        'txid': 'ee' * 32,
        'accepted': false,
        'fee': fee,
        'expiry': request['expiry'],
        'created': request['tip'],
        'source': source,
        'nullifiers': nullifiers,
        'payments': [
          for (final payment in payments.reversed) {'memo': null, ...payment},
          if (payments.isEmpty)
            {
              'address': null,
              'pool': 'ironwood',
              'amount': amount,
              'memo': null,
            },
        ],
      };
    }
    return {
      'token': 'ab' * 32,
      'txid': 'ee' * 32,
      'input': input,
      'fee': fee,
      'amount': amount,
      'change': input - amount - fee,
      'expiry': request['expiry'],
      'nullifiers': nullifiers,
      'outpoints': outpoints,
    };
  }
}

/// Prepares, while [holdNotes] is set, a send from the notes of
/// [_ironwoodFundedState] in place of the wallet's own, as the wallet's
/// service does.
final class _NotesHoldingSendService extends RecordingSendService {
  bool holdNotes = true;
  int expiryHeight = 83;

  /// The send it prepared last while [holdNotes] was set.
  ZcashPreparedWalletSend? held;

  /// Runs once it was prepared.
  void Function()? onHeld;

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
    final state = _ironwoodFundedState();
    held = await const ZcashProductionWalletSendService().prepare(
      ZcashSendPreparationRequest(
        network: zcash.ZcashNetwork.regtest,
        sessionGeneration: request.sessionGeneration,
        state: state,
        pendingSends: request.pendingSends,
        database: _ProposalDatabase(state).call,
        seedHex: seed.seedHex,
        payments: [
          ZcashSendPayment(recipient: address.ua, amountZatoshis: 20000),
        ],
        targetHeight: 43,
        expiryHeight: expiryHeight,
        resolveSaplingProvingParameters: () =>
            throw StateError('Ironwood outputs need no Sapling parameters'),
        regtestNu63ActivationHeight: 40,
      ),
    );
    onHeld?.call();
    return held!;
  }

  @override
  Future<void> broadcast({
    required ZcashPreparedWalletSend prepared,
    required int chainHeight,
    required Future<ZcashSubmissionAcknowledgement> Function(
      String transactionHex,
    )
    submit,
  }) => const ZcashProductionWalletSendService().broadcast(
    prepared: prepared,
    chainHeight: chainHeight,
    submit: submit,
  );
}

final class FixtureParameterSource implements zcash.SaplingParameterSource {
  const FixtureParameterSource(this.bytes);

  final Map<String, List<int>> bytes;

  @override
  Stream<List<int>> open(zcash.SaplingParameterArtifact artifact) =>
      Stream.value(bytes[artifact.fileName]!);
}

final class _TransparentMove extends ZcashPreparedWalletSend {
  _TransparentMove({
    required super.sessionGeneration,
    required super.encodedRecipient,
    required this.expiryHeight,
    required this.outpoints,
    required this.transaction,
  }) : super(actualOutputPool: zcash.ProposalOutputPool.ironwood, memo: null);

  final ZcashAuthenticatedTransparentTransaction? transaction;
  @override
  final int expiryHeight;
  @override
  final Set<String> outpoints;
  @override
  String get transactionHex => transaction?.rawTransactionHex ?? '00ff20';
  @override
  String get txid => transaction?.summary.txid ?? '77' * 32;
  @override
  int get amountZatoshis => 40000;
  @override
  int get feeZatoshis => 10000;
  @override
  int get inputZatoshis => 50000;
  @override
  int get changeZatoshis => 0;
}

/// A send service whose prepared transaction is a move of one transparent
/// coin, and whose broadcast is the production one.
final class TransparentMoveSendService implements ZcashWalletSendService {
  static const coinTxid =
      '5151515151515151515151515151515151515151515151515151515151515151';

  /// The coin that the prepared move spends.
  ({String txid, int index}) coin = (txid: coinTxid, index: 1);
  ZcashAuthenticatedTransparentTransaction? transaction;

  final List<ZcashSendPreparationRequest> requests = [];

  /// Runs while a move is prepared.
  void Function(ZcashSendPreparationRequest request)? whilePreparing;

  @override
  Future<ZcashPreparedWalletSend> prepare(
    ZcashSendPreparationRequest request,
  ) async {
    requests.add(request);
    whilePreparing?.call(request);
    return _TransparentMove(
      transaction: transaction,
      outpoints: {'${coin.txid}:${coin.index}'},
      expiryHeight: request.targetHeight + 40,
      sessionGeneration: request.sessionGeneration,
      encodedRecipient: request.unifiedAddress!,
    );
  }

  @override
  Future<void> broadcast({
    required ZcashPreparedWalletSend prepared,
    required int chainHeight,
    required Future<ZcashSubmissionAcknowledgement> Function(
      String transactionHex,
    )
    submit,
  }) => const ZcashProductionWalletSendService().broadcast(
    prepared: prepared,
    chainHeight: chainHeight,
    submit: submit,
  );
}

/// A [TransparentMoveSendService] whose move is a proposal of the wallet's
/// database, which holds it until it is discarded or handed out.
final class _ProposedMoveSendService extends TransparentMoveSendService {
  static final token = 'ab' * 32;

  @override
  Future<ZcashPreparedWalletSend> prepare(
    ZcashSendPreparationRequest request,
  ) async {
    final move = await super.prepare(request);
    return ZcashWalletProposal(
      token: token,
      txid: move.txid,
      inputZatoshis: move.inputZatoshis,
      changeZatoshis: move.changeZatoshis,
      amountZatoshis: move.amountZatoshis,
      feeZatoshis: move.feeZatoshis,
      expiryHeight: move.expiryHeight,
      nullifiers: const {},
      outpoints: move.outpoints,
      outputs: [
        zcash.ZcashWalletPayment(
          address: move.encodedRecipient,
          amountZatoshis: move.amountZatoshis,
          memoHex: null,
          pool: move.actualOutputPool,
        ),
      ],
      sessionGeneration: move.sessionGeneration,
    );
  }
}

/// A node that hands out transactions by their id.
final class MemoClient extends SendClient
    implements ZcashLightwalletdTransactionClient {
  MemoClient({super.chainName});

  final List<String> asked = [];
  bool fail = false;
  Future<void> Function()? beforeReply;

  @override
  Future<String> getTransactionHex(String txid) async {
    asked.add(txid);
    await beforeReply?.call();
    if (fail) throw StateError('the node has no such transaction');
    return 'c0ffee';
  }
}

/// The memos request of a wallet database that saw transactions paying the
/// wallet [memos] in blocks, and has none of their bytes yet.
final class MemoDatabase {
  MemoDatabase(this.memos);

  final List<String> memos;
  final List<Map<String, Object?>> requests = [];
  final Set<String> _known = {};
  bool mined = true;

  Future<Map<String, Object?>> call(Map<String, Object?> request) async {
    requests.add(request);
    if (!mined) {
      return {'mined': false, 'known': false, 'memos': <Object?>[]};
    }
    final txid = request['txid']! as String;
    if (request['transaction'] != null) _known.add(txid);
    final known = _known.contains(txid);
    return {
      'mined': true,
      'known': known,
      'memos': [if (known) ...memos.map(_memoHex)],
    };
  }
}

String _memoHex(String memo) => [
  for (final byte in utf8.encode(memo)) byte.toRadixString(16).padLeft(2, '0'),
].join();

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
final class _CountingSendClient extends RefusingSendClient
    implements ZcashLightwalletdTransactionClient {
  _CountingSendClient() : super(chainName: 'test');

  /// The transactions the node was asked for.
  final List<String> asked = [];

  @override
  Future<String> getTransactionHex(String txid) async {
    asked.add(txid);
    return 'c0ffee';
  }

  @override
  Future<String?> getBlockHash(int height) async => '$height' * 32;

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

/// A proved snapshot for delivery tests. No signing or witness material.
ZcashMigrationRecord _handoff({
  String raw = '0e01',
  bool stopped = false,
  bool answered = false,
  int? handed,
}) {
  final txid = 'e101' * 16;
  final nf = 'b100' * 16;
  final sent = handed != null;
  return ZcashMigrationRecord(
    steps: [
      ZcashMigrationStep(
        kind: ZcashMigrationStepKind.preparation,
        broadcastHeight: 30,
        expiryHeight: 144,
        signedUntil: 144,
        feeZatoshis: 80000,
        txid: txid,
        transactionHex: raw,
        spends: [nf],
        state: sent
            ? ZcashMigrationStepState.sent
            : ZcashMigrationStepState.built,
        handedHeight: handed,
        answered: answered,
      ),
    ],
    plannedAtHeight: 20,
    residualZatoshis: 0,
    stopped: stopped,
    engine: {
      'state': {'version': 1},
      'action': 'wait',
      'tip': 42,
      'tipHash': '42' * 32,
      'order': [0],
      'rows': [
        {
          'id': 0,
          'kind': 'preparation',
          'height': 30,
          'expiry': 144,
          'until': 144,
          'amount': 0,
          'fee': 80000,
          'txid': txid,
          'state': sent ? 'broadcast' : 'proved',
          'spends': [nf],
        },
      ],
      'proofs': {
        txid: [39, '39' * 32],
      },
    },
  );
}

/// Only delivery acknowledgements are simulated. The real prover is
/// exercised in the private chain test.
final class _DeliveryEngine extends zcash.NativeZip318Engine {
  _DeliveryEngine({this.previewPlan})
    : super('regtest', regtestNu63ActivationHeight: 30);
  final zcash.Zip318MigrationPlan Function(List<int>)? previewPlan;
  void Function()? onAdvance;
  bool triedSigning = false;
  zcash.Zip318Update? active;
  bool cancelled = false;

  /// Whether it answers nothing, as while a send is handed to a node.
  bool unavailable = false;

  @override
  Future<zcash.Zip318Update?> current() async => unavailable
      ? throw const ZcashStatePersistenceException('no answer')
      : active;

  @override
  zcash.Zip318Preview preview(int tip, List<zcash.ZcashScannedNote> notes) =>
      previewPlan == null
      ? super.preview(tip, notes)
      : (
          plan: previewPlan!([for (final n in notes) n.value]),
          ticket: 'fixture',
        );

  @override
  Future<zcash.Zip318Update> apply(
    zcash.Zip318Operation operation, {
    required int tip,
    Map<String, Object?>? snapshot,
    String? ticket,
    String? seedHex,
    String? txid,
    int? rewind,
    int? respaceFrom,
  }) async {
    if (operation == zcash.Zip318Operation.commit) triedSigning = true;
    final row = ((snapshot!['rows'] as List).single as Map)
        .cast<String, Object?>();
    if (operation == zcash.Zip318Operation.advance) onAdvance?.call();
    final state = switch (operation) {
      zcash.Zip318Operation.broadcast => 'broadcast',
      zcash.Zip318Operation.advance ||
      zcash.Zip318Operation.refused ||
      zcash.Zip318Operation.cancel => row['state'],
      _ => throw StateError('Delivery tests cannot sign or prove'),
    };
    return zcash.Zip318Update(
      snapshot: {
        ...snapshot,
        'tip': tip,
        if (cancelled) 'status': 'cancelled',
        'id': 0,
        'action': state == 'proved' ? 'broadcast' : 'wait',
        'rows': [
          {...row, 'state': state},
        ],
      },
    );
  }
}

/// An engine that keeps the plan it signed, and answers nothing of use.
final class _CommittingEngine extends _DeliveryEngine {
  bool refuseCancel = false;

  @override
  Future<zcash.Zip318Update> apply(
    zcash.Zip318Operation operation, {
    required int tip,
    Map<String, Object?>? snapshot,
    String? ticket,
    String? seedHex,
    String? txid,
    int? rewind,
    int? respaceFrom,
  }) async {
    if (operation == zcash.Zip318Operation.cancel) {
      if (refuseCancel) throw StateError('locked');
      active = null;
      return zcash.Zip318Update(snapshot: snapshot!);
    }
    triedSigning = true;
    active = zcash.Zip318Update(
      snapshot: {..._handoff().engine!, 'residual': 0},
    );
    throw StateError('interrupted after it was signed');
  }
}

/// An engine whose only step waits for its proof.
final class _ProvingEngine extends _DeliveryEngine {
  int proofs = 0;

  @override
  Future<zcash.Zip318Update> apply(
    zcash.Zip318Operation operation, {
    required int tip,
    Map<String, Object?>? snapshot,
    String? ticket,
    String? seedHex,
    String? txid,
    int? rewind,
    int? respaceFrom,
  }) async {
    if (operation == zcash.Zip318Operation.prove) proofs++;
    final proved = proofs > 0;
    return zcash.Zip318Update(
      snapshot: {
        ...snapshot!,
        'tip': tip,
        'id': 0,
        'action': proved ? 'broadcast' : 'prove',
        'rows': [
          {
            ...((snapshot['rows']! as List).single as Map)
                .cast<String, Object?>(),
            'state': proved ? 'proved' : 'signed',
          },
        ],
      },
    );
  }
}

/// An engine whose work takes until [finish].
final class _SlowEngine extends _DeliveryEngine {
  final entered = Completer<void>();
  final release = Completer<void>();

  void finish() {
    if (!release.isCompleted) release.complete();
  }

  @override
  Future<zcash.Zip318Update> apply(
    zcash.Zip318Operation operation, {
    required int tip,
    Map<String, Object?>? snapshot,
    String? ticket,
    String? seedHex,
    String? txid,
    int? rewind,
    int? respaceFrom,
  }) async {
    if (!entered.isCompleted) entered.complete();
    await release.future;
    throw StateError('Delivery tests cannot sign or prove');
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

/// A deposit and an optional spend in the next block. A UTXO list alone
/// cannot establish either transaction in WalletDb.
final class _CoinSendClient extends RefusingSendClient {
  _CoinSendClient({int height = 2000000, int value = 50000, bool pair = false})
    : deposit = transparentTransfer({
        transparentReceiver(zcash.ZcashTransparentReceiverScope.external, 0):
            value,
        if (pair)
          transparentReceiver(zcash.ZcashTransparentReceiverScope.external, 1):
              value,
      }, height: height);

  final ZcashAuthenticatedTransparentTransaction deposit;
  ZcashAuthenticatedTransparentTransaction? spent;
  int get tip => (spent ?? deposit).height;

  ZcashAuthenticatedTransparentTransaction spend(int value) =>
      transparentTransfer(
        {null: value},
        prevout: deposit.summary.txid,
        height: deposit.height + 1,
        blockHash: '55' * 32,
      );

  @override
  Future<int> getTipHeight() async => tip;

  @override
  Future<zcash.TreeState> getTreeState(int height) async => zcash.TreeState(
    hash: height == spent?.height
        ? spent!.blockHash
        : height == deposit.height
        ? deposit.blockHash
        : '00' * 32,
    height: height,
    time: 1700000000,
  );

  @override
  Future<zcash.ZcashLightwalletdScanSource> getBlockRange(
    int start,
    int end,
  ) async {
    expect((start, end), (tip, tip));
    return transparentBlock(
      tip,
      (spent ?? deposit).blockHash,
      previous: spent == null ? null : deposit.blockHash,
    );
  }

  @override
  Future<ZcashTransparentActivityResult> getTransparentAddressActivity(
    List<String> addresses, {
    required int startHeight,
    required int chainHeight,
  }) async {
    final address = deposit.summary.transparent.outputs.first.address!;
    if (!addresses.contains(address)) {
      return ZcashTransparentActivityResult.empty;
    }
    return ZcashTransparentActivityResult(
      activeAddresses: {address},
      transactions: [if (deposit.height >= startHeight) deposit, ?spent],
    );
  }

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
    chainHeight: tip,
    chainTipHash: (spent ?? deposit).blockHash,
    canonicalBlockHashes: {
      deposit.height: deposit.blockHash,
      if (spent case final tx?) tx.height: tx.blockHash,
    },
    unspentOutputs: spent == null ? transparentOutputs(deposit) : const [],
    observedSpends: const [],
  );
}

/// A [_CoinSendClient] whose chain goes on, with blocks of nothing else.
final class _GrowingSendClient extends _CoinSendClient {
  int blocks = 0;

  int get _last => (spent ?? deposit).height;

  String _hash(int height) => switch (height) {
    _ when height == deposit.height => deposit.blockHash,
    _ when height == spent?.height => spent!.blockHash,
    _ when height < deposit.height => '00' * 32,
    // The same in either byte order.
    _ => (0x60 + height - deposit.height).toRadixString(16) * 32,
  };

  @override
  int get tip => deposit.height + blocks;

  @override
  Future<String?> getBlockHash(int height) async => _hash(height);

  @override
  Future<zcash.TreeState> getTreeState(int height) async =>
      zcash.TreeState(hash: _hash(height), height: height, time: 1700000000);

  @override
  Future<zcash.ZcashLightwalletdScanSource> getBlockRange(
    int start,
    int end,
  ) async {
    expect((start, end), (tip, tip));
    return transparentBlock(
      tip,
      _hash(tip),
      previous: tip == deposit.height ? null : _hash(tip - 1),
    );
  }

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
    chainHeight: tip,
    chainTipHash: _hash(tip),
    canonicalBlockHashes: {
      for (var height = deposit.height; height <= tip; height++)
        height: _hash(height),
    },
    unspentOutputs: spent == null || tip < _last
        ? transparentOutputs(deposit)
        : const [],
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
    required int chainHeight,
    required Future<ZcashSubmissionAcknowledgement> Function(
      String transactionHex,
    )
    submit,
  }) => super.broadcast(
    prepared: prepared,
    chainHeight: chainHeight,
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
        (invocation.namedArguments[#key] as String).startsWith(
          'zcash_wallet_db_key_',
        )) {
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
  listZcashCoins(saplingActivationHeight: 1);
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(initializeTestIsar);
  late Directory root;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('stack_zcash_send_');
    StackFileSystem.setDesktopOverrideDir(root.path);
  });
  tearDownAll(() => root.delete(recursive: true));

  setUp(() async {
    _FixtureStore.snapshots.clear();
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

  for (final scenario in [
    'first blocked',
    'last blocked',
    'rebroadcast first',
    'rebroadcast last',
    'rebroadcast timeout',
    'rebroadcast database failure',
    'timeout',
    'database failure',
  ]) {
    test('retry of two pending payments with $scenario', () async {
      final client = RefusingSendClient();
      final wallet = await _wallet(client, RecordingSendService(), scenario);
      addTearDown(wallet.exit);
      final first = '11' * 32;
      final second = '77' * 32;
      final blocked = switch (scenario) {
        'first blocked' || 'rebroadcast last' => first,
        'last blocked' || 'rebroadcast first' => second,
        _ => null,
      };
      final rows = [
        for (final id in [first, second])
          <String, Object?>{
            'txid': id,
            'accepted': scenario.startsWith('rebroadcast ') && id != blocked,
            'created': 32, // A send that was accepted is due at the tip, 42.
            'expiry': 73,
            'source': 'ironwood',
            'fee': 10000,
            'nullifiers': [id],
            'outpoints': <String>[],
            'payments': [
              {
                'amount': 40000,
                'pool': 'ironwood',
                'own': false,
                'address': 'destination',
              },
            ],
          },
      ];
      final begun = <String>[];
      wallet.deliveryOverride = (request) async {
        if (request['op'] == 'sends') return {'sends': rows};
        final id = request['txid'];
        if (request['action'] == 'begin') {
          begun.add(id! as String);
          if (scenario.endsWith('database failure') && id == first) {
            throw const ZcashStatePersistenceException('closed');
          }
          if (id == blocked) return {'replay_ineligible': true};
        }
        if (request['action'] == 'accepted') {
          rows.singleWhere((row) => row['txid'] == id)['accepted'] = true;
        }
        return _fakeDelivery(request);
      };
      client.lose = scenario.endsWith('timeout');
      await wallet.updateTransactions();
      if (blocked == null) {
        expect(begun, [first]);
        expect(client.attempts, client.lose ? 1 : 0);
        if (scenario.startsWith('rebroadcast ')) {
          // Even a failure before submission ends this pass. On the next
          // refresh the other accepted payment gets its turn.
          client.lose = false;
          begun.clear();
          await wallet.updateTransactions();
          expect(begun, [second]);
          expect(client.submitted.single, [0, 255, 32]);
        }
      } else {
        // The unanswered transaction goes ahead of a due rebroadcast
        // regardless of their order in the database.
        expect(
          begun,
          scenario == 'rebroadcast first' ? [second, first] : [first, second],
        );
        expect(
          client.submitted.single,
          blocked == first ? [0, 255, 32] : List.filled(20, 255),
        );
        expect(
          rows.singleWhere((row) => row['txid'] == blocked)['accepted'],
          isFalse,
        );
        // The unanswered payment is still pending. The other is not due again.
        begun.clear();
        await wallet.updateTransactions();
        expect(begun, [blocked]);
        expect(client.attempts, 1);
      }
    });
  }

  test('a send the node took is handed to it again every ten blocks until a '
      'block holds it or it expires', () {
    zcash.ZcashWalletSend send(String txid, {bool accepted = true}) =>
        zcash.ZcashWalletSend(
          txid: txid,
          accepted: accepted,
          source: zcash.ZcashSendSource.ironwood,
          nullifiers: {txid},
          payments: const [
            zcash.ZcashWalletPayment(
              address: 'uregtest1destination',
              pool: zcash.ProposalOutputPool.ironwood,
              amountZatoshis: 1000000,
            ),
          ],
          feeZatoshis: 10000,
          createdHeight: 100,
          expiryHeight: 141,
        );
    final taken = 'aa' * 32;
    final mined = 'bb' * 32;
    final unanswered = 'cc' * 32;
    final sends = [send(taken), send(mined), send(unanswered, accepted: false)];
    List<String> due(int height, [Map<String, int> handedAt = const {}]) =>
        ZcashProductionWalletSendService.sendsToHandAgain(
          sends,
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

  test(
    'NU8 refuses Sapling deposits before acquiring proving parameters',
    () async {
      final seed = zcash.nativeMnemonicToSeed(
        'abandon abandon abandon abandon abandon abandon abandon abandon '
        'abandon abandon abandon about',
      );
      for (final (network, activation) in [
        (zcash.ZcashNetwork.mainnet, 3685000),
        (zcash.ZcashNetwork.testnet, 4726000),
      ]) {
        final address = await zcash.deriveAddress(
          seedHex: seed.seedHex,
          network: network,
        );
        zcash.ProposalOutputPool pool(String recipient, int target) =>
            ZcashProductionWalletSendService.outputPool(
              network: network,
              recipient: recipient,
              fees: zcash.NativeZcashFees(
                network: network.ffiLabel,
                targetHeight: target,
              ),
            );
        expect(
          pool(address.saplingAddress!, activation - 1),
          zcash.ProposalOutputPool.sapling,
        );
        expect(
          () => pool(address.saplingAddress!, activation),
          throwsA(
            isA<zcash.ProposalRoutingException>().having(
              (e) => e.refusal,
              'refusal',
              zcash.ProposalRoutingRefusal.noSupportedReceiver,
            ),
          ),
        );
        expect(pool(address.ua, activation), zcash.ProposalOutputPool.ironwood);
      }
    },
  );

  test('the lower marginal fee changes the sendable amount and estimate', () {
    final fees = zcash.NativeZcashFees(network: 'main', targetHeight: 3590000);
    expect(
      ZcashWallet.estimateZip317Fee(
        [20000, 20000, 20000],
        BigInt.from(40000),
        fees,
      ),
      3000,
    );
    expect(
      ZcashProductionWalletSendService.paymentFee(fees, [
        zcash.ProposalOutputPool.transparent,
      ], change: false)(3),
      4000,
    );
  });

  test('the fee estimate counts the notes a payment would spend', () {
    int fee(List<int> notes, int amount) => ZcashWallet.estimateZip317Fee(
      notes,
      BigInt.from(amount),
      zcash.NativeZcashFees(network: 'main', targetHeight: 3589999),
    );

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
    // Max excludes uneconomic notes. A third note cannot pay its own fee.
    expect(fee([50000, 20000, 5000, 300], 70000), 10000);
  });

  test('the fee estimate counts what the recipient adds to the '
      'transaction', () async {
    int fee(List<int> notes, int amount, zcash.ProposalOutputPool pool) =>
        ZcashWallet.estimateZip317Fee(
          notes,
          BigInt.from(amount),
          zcash.NativeZcashFees(network: 'main', targetHeight: 3589999),
          [pool],
        );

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

  /// Lists in the history of [wallet] a payment it received in block 40, in
  /// the transaction [txid].
  Future<void> received(ZcashWallet wallet, String txid) async {
    final root = await StackFileSystem.applicationRootDirectory();
    final file = path.join(root.path, 'zcash', '${wallet.walletId}.db');
    _FixtureStore.snapshots[file] = ZcashPersistedWalletState(
      syncState: _ironwoodFundedState(noteHeight: 40, tx: txid),
      observedChainHeight: 40,
    );
    await MainDB.instance.updateOrPutTransactionV2s([
      TransactionV2(
        walletId: wallet.walletId,
        blockHash: null,
        hash: txid,
        txid: txid,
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
  }

  test('the node is not asked for the memo of a transaction that the history '
      'does not list', () async {
    final client = MemoClient();
    final wallet = await _wallet(client, RecordingSendService(), 'memo-step');
    await wallet.updateTransactions();
    final database = MemoDatabase(['thanks']);
    wallet.configureMemoReader(database.call);
    // A rescan empties the history and leaves the rows in Isar.
    await received(wallet, '78' * 32);
    _FixtureStore.snapshots.clear();
    expect(await wallet.memoOf('78' * 32, minedHeight: 40), isNull);
    expect(database.requests, hasLength(1));
    expect(client.asked, isEmpty);
    await wallet.exit();
  });

  test('the memo of a received transaction is read from the node once, and '
      'kept out of Isar', () async {
    final client = MemoClient();
    final secrets = MemorySecrets();
    final wallet = await _wallet(
      client,
      RecordingSendService(),
      'memo-read',
      secureStorage: secrets,
    );
    // Open the encrypted wallet as the sync populating history would.
    await wallet.updateTransactions();
    final database = MemoDatabase(['thanks', 'and again']);
    wallet.configureMemoReader(database.call);
    final txid = 'AB' * 32;
    await received(wallet, 'ab' * 32);

    // Nothing is asked for a transaction that no block holds.
    expect(await wallet.memoOf(txid), isNull);
    expect(client.asked, isEmpty);

    expect(await wallet.memoOf(txid, minedHeight: 40), 'thanks\n\nand again');
    expect(client.asked, ['ab' * 32]);
    final request = {'op': 'memos', 'txid': 'ab' * 32, 'height': 40};
    expect(database.requests, [
      request,
      {...request, 'transaction': 'c0ffee'},
    ]);

    // Asked again, it comes from the wallet's encrypted database. It is not
    // kept in memory, which the lock of the app does not clear.
    expect(await wallet.memoOf(txid, minedHeight: 40), 'thanks\n\nand again');
    expect(client.asked, hasLength(1));
    expect(database.requests.skip(2), [request]);
    await wallet.exit();

    // Also while the wallet is closed, as the details of a trade show it.
    // What is not on file is not asked for then.
    expect(await wallet.memoOf(txid, minedHeight: 40), 'thanks\n\nand again');
    expect(await wallet.memoOf('ba' * 32, minedHeight: 40), isNull);
    expect(client.asked, hasLength(1));
    // The file is closed again: opening it takes an exclusive lease.
    final root = await StackFileSystem.applicationRootDirectory();
    final opened = await zcash.accessWalletDatabase({
      'op': 'open',
      'path': path.join(root.path, 'zcash', '${wallet.walletId}.db'),
      'wallet': wallet.walletId,
      'network': 'main',
      'fingerprint': _mainnetFingerprint(),
    }, base64Decode(secrets.values[zcashWalletDatabaseKey(wallet.walletId)]!));
    await zcash.accessWalletDatabase({
      'op': 'close',
      'handle': opened['handle'],
    });

    // And after the wallet is opened again, from its database.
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
    reopened.configureMemoReader(database.call);
    await reopened.init();
    expect(await reopened.memoOf(txid, minedHeight: 40), 'thanks\n\nand again');
    expect(client.asked, hasLength(1));

    // Isar, which is not encrypted, holds no memo.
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
    await wallet.updateTransactions();
    final database = MemoDatabase(['thanks']);
    wallet.configureMemoReader(database.call);
    final txid = 'ef' * 32;
    await received(wallet, txid);

    final first = wallet.memoOf(txid, minedHeight: 40);
    final second = wallet.memoOf(txid.toUpperCase(), minedHeight: 40);
    expect(await first, 'thanks');
    expect(await second, 'thanks');
    expect(database.requests, hasLength(2));
    expect(client.asked, hasLength(1));
    await wallet.exit();
  });

  test('a transaction the wallet database does not have is not asked of the '
      'node for its memo', () async {
    final client = MemoClient();
    final wallet = await _wallet(client, RecordingSendService(), 'memo-alien');
    await wallet.updateTransactions();

    // The wallet's own database, which has scanned nothing.
    expect(await wallet.memoOf('12' * 32, minedHeight: 40), isNull);
    expect(client.asked, isEmpty);

    // It is looked for again, as a block may bring it.
    await received(wallet, '12' * 32);
    final database = MemoDatabase(['thanks']);
    wallet.configureMemoReader(database.call);
    expect(await wallet.memoOf('12' * 32, minedHeight: 40), 'thanks');
    await wallet.exit();
  });

  test('a wallet closed while the node hands out a transaction is not opened '
      'again for its memo', () async {
    final client = MemoClient();
    final wallet = await _wallet(client, RecordingSendService(), 'memo-exit');
    await wallet.updateTransactions();
    await received(wallet, '13' * 32);
    final database = MemoDatabase(['thanks']);
    wallet.configureMemoReader(database.call);
    client.beforeReply = wallet.exit;

    expect(await wallet.memoOf('13' * 32, minedHeight: 40), isNull);
    expect(client.asked, hasLength(1));
    expect(database.requests, hasLength(1));
  });

  test('the memo of a transaction that a rewind took out while the node handed '
      'it out is looked up again', () async {
    final client = MemoClient();
    final wallet = await _wallet(client, RecordingSendService(), 'memo-rewind');
    await wallet.updateTransactions();
    final database = MemoDatabase(['thanks']);
    wallet.configureMemoReader(database.call);
    await received(wallet, '14' * 32);
    client.beforeReply = () async => database.mined = false;
    expect(await wallet.memoOf('14' * 32, minedHeight: 40), isNull);
    expect(database.requests, hasLength(2));

    // A block holds it again.
    database.mined = true;
    client.beforeReply = null;
    expect(await wallet.memoOf('14' * 32, minedHeight: 40), 'thanks');
    await wallet.exit();
  });

  test('a memo from the chain is shown without the characters that would '
      'hide or reorder its text', () async {
    final client = MemoClient();
    final wallet = await _wallet(client, RecordingSendService(), 'memo-clean');
    await wallet.updateTransactions();
    wallet.configureMemoReader(
      MemoDatabase([
        // A right-to-left override, as in a name that ends "exe.txt".
        'invoice\u202Etxt.exe',
        // The same, with a zero-width space and a byte order mark.
        'invoice\u200B\u202Etxt.exe\uFEFF',
        // Nothing but an isolate and a control character.
        '\u2066\u0007',
        'and\r\nmore',
      ]).call,
    );

    await received(wallet, '34' * 32);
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
    await wallet.updateTransactions();
    wallet.configureMemoReader(MemoDatabase([]).call);
    final txid = 'cd' * 32;
    await received(wallet, txid);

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
    final wallet = await _wallet(client, RecordingSendService(), 'memo-sent');
    final database = MemoDatabase([]);
    wallet.configureMemoReader(database.call);
    final withMemo = '11' * 32;
    final without = '22' * 32;
    // The wallet's own address, paid without a memo, comes first.
    wallet.deliveryOverride = (request) async => request['op'] == 'sends'
        ? _sendsWithMemos({
            withMemo: [null, 'for bob'],
            without: [null],
          })
        : _fakeDelivery(request);

    // Mined or not: the wallet knows what it sent.
    expect(await wallet.memoOf(withMemo), 'for bob');
    expect(await wallet.memoOf(withMemo, minedHeight: 40), 'for bob');
    expect(await wallet.memoOf(without, minedHeight: 40), isNull);
    expect(database.requests, isEmpty);
    await wallet.exit();
  });

  test('the memos of a wallet that closes are read after a send it waits for, '
      'one at a time', () async {
    final service = RecordingSendService();
    final wallet = await _wallet(SendClient(), service, 'memo-closing');
    final address = (await wallet.getCurrentReceivingAddress())!.value;
    // Its exit waits for the send lock.
    final entered = Completer<void>();
    final finish = Completer<void>();
    service.whilePreparing = (_) {
      entered.complete();
      return finish.future;
    };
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
    await entered.future;
    final memos = {
      '11' * 32: ['for alice'],
      '22' * 32: ['for bob'],
    };
    var reading = 0;
    var most = 0;
    wallet.deliveryOverride = (request) async {
      if (request['op'] != 'sends') return _fakeDelivery(request);
      most = max(most, ++reading);
      await pumpEventQueue();
      reading--;
      return _sendsWithMemos(memos);
    };
    final closed = wallet.exit();
    final read = Future.wait(memos.keys.map(wallet.memoOf));
    await pumpEventQueue();
    expect(most, 0);
    finish.complete();
    await closed;
    await preparing;
    expect(await read, ['for alice', 'for bob']);
    expect(most, 1);
  });

  test('a wallet that is opened again while a memo of it is read keeps its '
      'database open', () async {
    final wallet = await _wallet(
      SendClient(),
      RecordingSendService(),
      'memo-reopened',
    );
    await wallet.updateTransactions();
    await wallet.exit();
    final entered = Completer<void>();
    final answer = Completer<void>();
    wallet.deliveryOverride = (request) async {
      if (!entered.isCompleted) entered.complete();
      await answer.future;
      return _sendsWithMemos({
        '11' * 32: ['for bob'],
      });
    };
    final memo = wallet.memoOf('11' * 32);
    await entered.future;
    await wallet.init();
    final migration = wallet.orchardMigration();
    answer.complete();
    expect(await memo, 'for bob');
    expect((await migration).unreadable, isFalse);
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
    final database = MemoDatabase([]);
    wallet.configureMemoReader(database.call);
    // A step of a migration, which went to the node on a circuit of its own,
    // and a move of transparent coins.
    await ZcashEncryptedPendingSendStore(
      path: path.join(
        (await StackFileSystem.applicationRootDirectory()).path,
        'zcash',
        '${wallet.walletId}.db',
      ),
      walletId: wallet.walletId,
      network: zcash.ZcashNetwork.mainnet.ffiLabel,
      accountFingerprint: _mainnetFingerprint(),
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
    expect(database.requests, isEmpty);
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
      nextHeight: 1,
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
    final database = MemoDatabase([]);
    wallet.configureMemoReader(database.call);
    // Whatever its row in Isar says it is.
    await wallet.updateTransactions();
    final rows = await MainDB.instance.isar.transactionV2s
        .where()
        .walletIdEqualTo(wallet.walletId)
        .findAll();
    await MainDB.instance.updateOrPutTransactionV2s([
      for (final row in rows)
        if (row.txid == transfer) row.copyWith(type: TransactionType.incoming),
    ]);

    expect(await wallet.memoOf(preparation, minedHeight: 40), isNull);
    expect(await wallet.memoOf(transfer, minedHeight: 41), isNull);
    expect(database.requests, hasLength(2));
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
        zcashSendAll: true,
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
  for (final amount in [40000, 30000, 25000]) {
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
          throw StateError('Unnecessary download');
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
      service.whilePreparing = (_) async => throw ZcashFeeShortException(1);
      await expectLater(
        wallet.prepareSend(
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
        ),
        throwsA(isA<ZcashFeeShortException>()),
      );
      expect(fetches, 0);
      expect(service.request, isNotNull);
    });
  }

  test(
    'insufficient notes stop preparation before proving or signing',
    () async {
      final seed = zcash.nativeMnemonicToSeed(
        'abandon abandon abandon abandon abandon abandon abandon abandon '
        'abandon abandon abandon about',
      );
      final address = await zcash.deriveAddress(
        seedHex: seed.seedHex,
        network: zcash.ZcashNetwork.regtest,
      );
      await expectLater(
        const ZcashProductionWalletSendService().prepare(
          ZcashSendPreparationRequest(
            network: zcash.ZcashNetwork.regtest,
            sessionGeneration: 1,
            // One note of 100000 zatoshis.
            state: _ironwoodFundedState(),
            pendingSends: const [],
            database: (_) => fail('must refuse before signing'),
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
    },
  );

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

      final confirmation = expectLater(
        wallet.confirmSend(txData: prepared),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('node changed after preparation'),
          ),
        ),
      );
      await refreshEntered.future;
      await wallet.updateNode();
      // It ends without the answer of the node it was asked of.
      await confirmation;
      releaseRefresh.complete();
      expect(service.broadcastPrepared, isNull);
      expect(client.submitted, isEmpty);
      await wallet.cancelSend(txData: prepared);
      await wallet.exit();
    },
  );

  test('a send cancelled as it was made is released and not '
      'returned', () async {
    final client = SendClient();
    final service = _NotesHoldingSendService();
    final wallet = await _wallet(client, service, 'cancelled-while-saved');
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
    final discarded = <Object?>[];
    wallet.deliveryOverride = (request) async {
      if (request['action'] == 'discard') discarded.add(request['token']);
      return _fakeDelivery(request);
    };
    service.onHeld = wallet.cancelPreparation;
    await expectLater(
      wallet.prepareSend(txData: txData),
      throwsA(isA<ZcashPreparationCancelledException>()),
    );
    // What was signed is gone. Nothing of it was recorded.
    expect(service.held, isNotNull);
    expect(discarded, [service.held!.token]);

    service.onHeld = null;
    service.holdNotes = false;
    final prepared = await wallet.prepareSend(txData: txData);
    await wallet.cancelSend(txData: prepared);
    await wallet.exit();
  });

  test('a send the user backs out of while it is confirmed is '
      'released', () async {
    final client = SendClient();
    final service = _NotesHoldingSendService();
    final wallet = await _wallet(client, service, 'cancelled-while-confirmed');
    final discarded = <Object?>[];
    wallet.deliveryOverride = (request) async {
      if (request['action'] == 'discard') discarded.add(request['token']);
      return _fakeDelivery(request);
    };
    final prepared = await wallet.prepareSend(
      txData: TxData(
        recipients: [
          TxRecipient(
            address: (await wallet.getCurrentReceivingAddress())!.value,
            amount: Amount(rawValue: BigInt.from(20000), fractionDigits: 8),
            isChange: false,
            addressType: AddressType.zcashUnified,
          ),
        ],
      ),
    );
    // Before it is handed over the wallet syncs, which waits for the node.
    final syncing = client.nextTipHeightEntered = Completer<void>();
    final answer = Completer<void>();
    client.nextTipHeightGate = answer.future;
    final confirming = expectLater(
      wallet.confirmSend(txData: prepared),
      throwsA(isA<ZcashNotSubmittedException>()),
    );
    await syncing.future;
    final cancelling = wallet.cancelSend(txData: prepared);
    answer.complete();
    await confirming;
    await cancelling;
    expect(client.submitted, isEmpty);
    expect(discarded, [service.held!.token]);
    await wallet.exit();
  });

  test('a send that expired before it was confirmed is released', () async {
    final client = SendClient();
    // The tip of the fixture is block 42.
    final service = _NotesHoldingSendService()..expiryHeight = 42;
    final wallet = await _wallet(client, service, 'expired-before-confirmed');
    final discarded = <Object?>[];
    wallet.deliveryOverride = (request) async {
      if (request['action'] == 'discard') discarded.add(request['token']);
      return _fakeDelivery(request);
    };
    final prepared = await wallet.prepareSend(
      txData: TxData(
        recipients: [
          TxRecipient(
            address: (await wallet.getCurrentReceivingAddress())!.value,
            amount: Amount(rawValue: BigInt.from(20000), fractionDigits: 8),
            isChange: false,
            addressType: AddressType.zcashUnified,
          ),
        ],
      ),
    );
    await expectLater(
      wallet.confirmSend(txData: prepared),
      throwsA(
        isA<ZcashSendNotSentException>().having(
          (error) => error.expired,
          'expired',
          isTrue,
        ),
      ),
    );
    expect(client.submitted, isEmpty);
    expect(discarded, [service.held!.token]);
    await wallet.exit();
  });

  test('a send shows what it has read during sync, and one that is '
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
      request.onSyncProgress!(500, 2000);
      wallet.cancelPreparation();
      request.onSyncProgress!(1000, 2000);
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

  test('a send is refused if the node changes or the app locks while it is '
      'prepared', () async {
    final client = SendClient();
    final replacement = SendClient();
    final service = RecordingSendService();
    final secrets = _MnemonicReadHook();
    final wallet = await _wallet(
      client,
      service,
      'prepare-node-change',
      secureStorage: secrets,
      replacement: replacement,
    );
    final address = (await wallet.getCurrentReceivingAddress())!.value;
    Future<void> refused() => expectLater(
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
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          contains('while the transaction was prepared'),
        ),
      ),
    );
    // The node changes as the mnemonic is read for the preparation.
    secrets.beforeMnemonicRead = () async {
      secrets.beforeMnemonicRead = null;
      await wallet.updateNode();
    };
    await refused();
    // The lock waits for the send that is under way.
    late final Future<void> locking;
    addTearDown(ZcashWallet.unlockApplication);
    service.whilePreparing = (_) async {
      locking = ZcashWallet.lockApplication();
    };
    await refused();
    await locking;
    expect(service.broadcastPrepared, isNull);
    expect(client.submitted, isEmpty);
    expect(replacement.tipHeightCalls, greaterThan(0));
    expect(replacement.submitted, isEmpty);
    await wallet.exit();
  });

  test(
    'a payment to several recipients refuses the memo of a URI among them',
    () async {
      final service = RecordingSendService();
      final wallet = await _wallet(SendClient(), service, 'review-batch-memo');
      addTearDown(wallet.exit);
      final address = (await wallet.getCurrentReceivingAddress())!.value;
      final request = TxData(
        recipients: [
          for (final target in [address, 'zcash:$address?memo=aGk'])
            TxRecipient(
              address: target,
              amount: Amount(rawValue: BigInt.from(40000), fractionDigits: 8),
              isChange: false,
              addressType: AddressType.zcashUnified,
            ),
        ],
      );
      try {
        final preview = await wallet.prepareSend(txData: request);
        expect(service.request!.payments.last.memo, [0x68, 0x69]);
        expect(preview.memo, isNull);
        await wallet.cancelSend(txData: preview);
        fail('A batch was prepared with a memo missing from the preview');
      } on ArgumentError {
        expect(service.request, isNull);
      }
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
      throwsA(isA<ZcashSendNotSentException>()),
    );
    await wallet.confirmSend(txData: prepared);
    expect(client.submitted.single, Uint8List.fromList([0, 255, 32]));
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
        nextHeight: 1,
        network: zcash.ZcashAddressNetwork.mainnet,
        accountFingerprint: 'fixture-account',
      );

      await expectLater(
        const ZcashProductionWalletSendService().prepare(
          ZcashSendPreparationRequest(
            network: zcash.ZcashNetwork.mainnet,
            sessionGeneration: 1,
            state: state,
            pendingSends: const [],
            database: (_) => fail('must refuse before signing'),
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
      nextHeight: 1,
      network: zcash.ZcashAddressNetwork.mainnet,
      accountFingerprint: 'fixture-account',
    );

    await expectLater(
      const ZcashProductionWalletSendService().prepare(
        ZcashSendPreparationRequest(
          network: zcash.ZcashNetwork.mainnet,
          sessionGeneration: 1,
          state: state,
          pendingSends: const [],
          database: (_) => fail('must refuse before signing'),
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

  test('production prepares Ironwood payments to every '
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
      (address: address.ua, pool: zcash.ProposalOutputPool.ironwood),
      (
        address: address.saplingAddress!,
        pool: zcash.ProposalOutputPool.sapling,
      ),
      (
        address: address.transparentAddress!,
        pool: zcash.ProposalOutputPool.transparent,
      ),
    ]) {
      final state = _ironwoodFundedState();
      final backend = _ProposalDatabase(state);
      final prepared = await const ZcashProductionWalletSendService().prepare(
        ZcashSendPreparationRequest(
          network: zcash.ZcashNetwork.regtest,
          sessionGeneration: 1,
          state: state,
          pendingSends: const [],
          database: backend.call,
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

      expect(prepared, isA<ZcashWalletProposal>());
      expect(prepared.transactionHex, isEmpty);
      expect(prepared.token, isNotNull);
      // Nothing is recorded, and no notes held, before it is submitted.
      expect(backend.sends, isEmpty);
      expect(prepared.actualOutputPool, destination.pool);
      expect(prepared.encodedRecipient, destination.address);
      expect(prepared.amountZatoshis, 40000);
      final build = backend.preparations.single;
      expect(
        build['spend_params'] != null,
        destination.pool == zcash.ProposalOutputPool.sapling,
      );
      expect(build['payments'], [
        {
          'address': destination.address,
          'pool': destination.pool.name,
          'amount': 40000,
        },
      ]);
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
    Future<({ZcashPreparedWalletSend prepared, Map<String, Object?> build})>
    sendAll(
      String recipient,
      List<int> notes, {
      int? asked,
      int maxSpendNotes = 50,
      bool sweep = true,
    }) async {
      final backend = _ProposalDatabase(_ironwoodFundedState(values: notes));
      final prepared =
          await ZcashProductionWalletSendService(maxSpendNotes: maxSpendNotes)
              .prepare(
                ZcashSendPreparationRequest(
                  network: zcash.ZcashNetwork.regtest,
                  sessionGeneration: 1,
                  state: backend.state,
                  pendingSends: const [],
                  database: backend.call,
                  seedHex: seed.seedHex,
                  payments: [
                    ZcashSendPayment(
                      recipient: recipient,
                      // What the form asked for, the balance: replaced.
                      amountZatoshis:
                          asked ??
                          notes
                              .where((value) => value > 5000)
                              .fold(0, (sum, note) => sum + note),
                    ),
                  ],
                  targetHeight: 43,
                  expiryHeight: 83,
                  resolveSaplingProvingParameters: _fixtureSaplingParameters,
                  sendAll: sweep,
                  regtestNu63ActivationHeight: 40,
                ),
              );
      return (prepared: prepared, build: backend.preparations.single);
    }

    // A fixed request cannot spend its fee. The second small note is
    // excluded from the balance but can contribute without another action.
    for (final (recipient, asked, gap) in [
      (address.ua, 100000, 9700),
      (address.transparentAddress!, 95000, 9700),
    ]) {
      await expectLater(
        sendAll(recipient, [100000, 300], asked: asked, sweep: false),
        throwsA(
          isA<ZcashNotesShortException>().having(
            (error) => error.feeShort?.shortfallZatoshis,
            'fee shortfall',
            gap,
          ),
        ),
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
      expect(sent.build['nullifiers'], hasLength(3));
      expect(sent.build['send_all'], isTrue);
      expect((sent.build['payments'] as List).single['amount'], 150000 - fee);
    }

    // Two actions are the minimum, so a second note costs nothing to spend,
    // however small.
    final two = await sendAll(address.ua, [100000, 300], asked: 100000);
    expect(two.prepared.feeZatoshis, 10000);
    expect(two.prepared.amountZatoshis, 90300);
    expect(two.build['nullifiers'], hasLength(2));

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
              (error) => error.describe('105000 zatoshis'),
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
    expect(withDust.build['nullifiers'], hasLength(3));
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
    expect(first.build['nullifiers'], hasLength(3));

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
        const ZcashProductionWalletSendService(maxSpendNotes: 3).prepare(
          ZcashSendPreparationRequest(
            network: zcash.ZcashNetwork.regtest,
            sessionGeneration: 1,
            state: _ironwoodFundedState(
              values: [100000, 100000, 100000, 100000, 100000],
            ),
            pendingSends: const [],
            database: (_) =>
                fail('the note cap must be enforced before signing'),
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
              (error) => error.describe('280000 zatoshis'),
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

  test('a payment its notes cover at the smallest fee, and not at the fee of '
      'spending them, is refused as insufficient before signing', () async {
    final seed = zcash.nativeMnemonicToSeed(
      'abandon abandon abandon abandon abandon abandon abandon abandon '
      'abandon abandon abandon about',
    );
    final address = await zcash.deriveAddress(
      seedHex: seed.seedHex,
      network: zcash.ZcashNetwork.regtest,
    );
    await expectLater(
      const ZcashProductionWalletSendService().prepare(
        ZcashSendPreparationRequest(
          network: zcash.ZcashNetwork.regtest,
          sessionGeneration: 1,
          // Three notes pay 290000 only together, and three notes cost a
          // fee of 15000 where the smallest fee is 10000.
          state: _ironwoodFundedState(values: const [100000, 100000, 100000]),
          pendingSends: const [],
          database: (_) => fail('must refuse before signing'),
          seedHex: seed.seedHex,
          payments: [
            ZcashSendPayment(recipient: address.ua, amountZatoshis: 290000),
          ],
          targetHeight: 43,
          expiryHeight: 83,
          resolveSaplingProvingParameters: () =>
              fail('a send that is refused needs no Sapling parameters'),
          regtestNu63ActivationHeight: 40,
        ),
      ),
      throwsA(
        isA<zcash.IronwoodSelectionException>()
            .having(
              (error) => error.refusal,
              'refusal',
              zcash.IronwoodSelectionRefusal.insufficientFunds,
            )
            // The send views write this to the log.
            .having(
              (error) => error.toString(),
              'text',
              allOf(isNot(contains('300000')), isNot(contains('290000'))),
            ),
      ),
    );
  });

  test('the fee of a payment counts an action for each recipient', () {
    const transparent = zcash.ProposalOutputPool.transparent;
    const sapling = zcash.ProposalOutputPool.sapling;
    const ironwood = zcash.ProposalOutputPool.ironwood;
    final fees = zcash.NativeZcashFees(network: 'main', targetHeight: 3589999);
    int fee(int notes, List<zcash.ProposalOutputPool> pools) =>
        ZcashProductionWalletSendService.paymentFee(fees, pools)(notes);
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
        ZcashProductionWalletSendService.paymentFee(fees, [
          pool,
        ], change: false)(3),
        pool == ironwood
            ? 15000
            : pool == sapling
            ? 25000
            : 20000,
      );
    }
  });

  for (final uri in [true, false]) {
    test(
      'a fixed payment of the whole balance stays exact with uri=$uri',
      () async {
        final service = RecordingSendService();
        final wallet = await _wallet(SendClient(), service, 'fixed-$uri');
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
        addTearDown(wallet.exit);
        final payment = TxData(
          recipients: [
            TxRecipient(
              address: uri ? 'zcash:$address?amount=0.0007' : address,
              amount: zatoshis(70000),
              isChange: false,
              addressType: AddressType.zcashUnified,
            ),
          ],
        );
        // This service returns only 40000. Do not show it for confirmation.
        await expectLater(
          wallet.prepareSend(txData: payment),
          throwsA(isA<ZcashAmountShortException>()),
        );
        expect(service.request!.sendAll, isFalse);
        if (uri) {
          await expectLater(
            wallet.prepareSend(txData: payment.copyWith(zcashSendAll: true)),
            throwsA(isA<ZcashAmountShortException>()),
          );
          expect(service.request!.sendAll, isFalse);
        }
      },
    );
  }

  test('only an explicit Send all can deduct the fee', () async {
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
    addTearDown(wallet.exit);
    final payment = TxData(
      zcashSendAll: true,
      recipients: [
        TxRecipient(
          address: address,
          amount: zatoshis(70000),
          isChange: false,
          addressType: AddressType.zcashUnified,
        ),
      ],
    );
    final all = await wallet.prepareSend(txData: payment.copyWith());
    expect(service.request!.sendAll, isTrue);
    expect(all.recipients!.single.amount, zatoshis(40000));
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

    final short = exact;
    await expectLater(
      wallet.checkPaysExactly(short, zatoshis(50000)),
      throwsA(
        isA<ZcashAmountShortException>().having(
          (error) => '$error',
          'what the user is told',
          contains('does not match the requested amount'),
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

  test('routed payment broadcast records what became of it', () async {
    final acknowledged = await _prepareTransparentIronwoodPayment();
    await _submit(acknowledged);
    expect(acknowledged.database.sends.single.accepted, isTrue);

    final rejected = await _prepareTransparentIronwoodPayment();
    await expectLater(
      _submit(
        rejected,
        error: const ZcashBroadcastRejectedException(
          errorCode: -26,
          message: 'consensus rejected',
        ),
      ),
      throwsA(isA<ZcashBroadcastRejectedException>()),
    );
    expect(rejected.database.sends, isEmpty);

    final indeterminate = await _prepareTransparentIronwoodPayment();
    await expectLater(
      _submit(indeterminate, error: StateError('connection closed')),
      throwsStateError,
    );
    expect(indeterminate.database.sends.single.accepted, isFalse);

    // One that no block can hold is not handed to the node at all.
    final expired = await _prepareTransparentIronwoodPayment();
    await expectLater(
      _submit(expired, chainHeight: expired.prepared.expiryHeight),
      throwsA(isA<ZcashMoveException>()),
    );
    expect(expired.database.sends, isEmpty);
  });

  test(
    'a send anchors below the tip and spends only notes that deep',
    () async {
      // The tip is block 42 and the anchor three blocks below it.
      final provider = _ProposalDatabase(_ironwoodFundedState());
      await _prepareTransparentIronwoodPayment(provider: provider);
      expect(provider.preparations.single['tip'], 42);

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
      expect(provider.preparations, hasLength(1));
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
    for (final fixture in [
      await _prepareTransparentIronwoodPayment(),
      await _prepareBatch(),
    ]) {
      final sends = fixture.database;
      // The first submission ends without an answer: the node may have it.
      await expectLater(
        _submit(fixture, error: StateError('connection closed')),
        throwsA(anything),
      );
      expect(sends.sends.single.accepted, isFalse);

      // A node that has the transaction refuses the copy. Freeing the notes
      // on that answer would let a second payment be built.
      await expectLater(
        _submit(fixture, error: refusal, retry: true),
        throwsA(anything),
      );
      expect(sends.sends.single.accepted, isFalse);
      await expectLater(_prepareAgain(fixture), _refusedForNotes);

      // One that says it has it answers for the first submission.
      await _submit(
        fixture,
        retry: true,
        error: const ZcashBroadcastRejectedException(
          errorCode: -27,
          message: 'transaction already in block chain',
        ),
      );
      expect(sends.sends.single.accepted, isTrue);
      await expectLater(_prepareAgain(fixture), _refusedForNotes);
    }

    // The refusal of a first submission does free them.
    final refused = await _prepareBatch();
    await expectLater(
      _submit(refused, error: refusal),
      throwsA(isA<ZcashBroadcastRejectedException>()),
    );
    expect(refused.database.sends, isEmpty);
    await _prepareAgain(refused);
  });

  test('a send that never left the wallet frees its notes', () async {
    const notSubmitted = ZcashNotSubmittedException(
      'The Zcash node changed after preparation; prepare again',
    );
    // The wallet refuses at the moment of submission, or the record of the
    // submission cannot be stored before it.
    for (final recordFails in [false, true]) {
      for (final fixture in [
        await _prepareTransparentIronwoodPayment(),
        await _prepareBatch(),
      ]) {
        var submissions = 0;
        await expectLater(
          _submit(
            fixture,
            error: notSubmitted,
            onSubmit: () => submissions++,
            recordFails: recordFails,
          ),
          throwsA(
            isA<ZcashNotSubmittedException>().having(
              (error) => error.message,
              'message',
              contains(recordFails ? 'no longer current' : 'node changed'),
            ),
          ),
        );
        expect(submissions, recordFails ? 0 : 1);
        expect(fixture.database.sends, isEmpty);
        await _prepareAgain(fixture);
      }
    }

    // After a submission without an answer the node may have the send, so
    // a later refusal by the wallet does not free its notes.
    for (final fixture in [
      await _prepareTransparentIronwoodPayment(),
      await _prepareBatch(),
    ]) {
      for (final (retry, error) in [
        (false, StateError('connection closed')),
        (true, notSubmitted),
      ]) {
        await expectLater(
          _submit(fixture, error: error, retry: retry),
          throwsA(anything),
        );
        expect(fixture.database.sends.single.accepted, isFalse);
      }
      await expectLater(_prepareAgain(fixture), _refusedForNotes);
    }
  });

  test(
    'confirmed history omits plaintext shielded recipients and memos',
    () async {
      final fixture = await _prepareMultiIronwoodPayment();
      await _submit((database: fixture.database, prepared: fixture.prepared));
      final record = fixture.database.sends.single;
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
        ),
        accountFingerprint: state.accountFingerprint,
      );

      final history = const ZcashStackStateMapper(walletId: 'history-wallet')
          .transactions(state.history(), pendingSends: fixture.database.sends);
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

  test('a rescan cannot discard unreadable pending sends', () async {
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
        '${wallet.walletId}.db',
      ),
    );
    const corrupt = '{"version": 1, "ciphertext": "AAAA"}';
    file.writeAsStringSync(corrupt);

    final unreadable = throwsA(isA<ZcashStatePersistenceException>());
    await expectLater(wallet.updateTransactions(), unreadable);
    await expectLater(wallet.prepareSend(txData: txData), unreadable);
    await expectLater(wallet.recover(isRescan: true), unreadable);
    expect(file.readAsStringSync(), corrupt);
    await expectLater(wallet.prepareSend(txData: txData), unreadable);
    await wallet.exit();
  });

  for (final (scenario, name) in [
    (
      'left prepared',
      'a new send frees the notes of one that was only prepared before a '
          'restart',
    ),
    (
      'accepted before crash',
      'an interrupted send the database says a node took is not handed over '
          'again',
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
      'no answer, then cancelled',
      'a send the node gave no answer to keeps its notes when it is '
          'cancelled, and a refresh submits it again',
    ),
    (
      'no answer, then another send',
      'a send the node gave no answer to keeps its notes when another is '
          'prepared, and a refresh submits it again',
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
      'no answer, database unreadable',
      'a send whose outcome the database cannot tell is told as one that may '
          'have been sent',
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
      final database = fixture.database;
      final interrupted =
          scenario == 'accepted before crash' ||
          scenario == 'left submitting' ||
          scenario == 'left submitting, node has it';
      if (interrupted) {
        // The wallet closed while the node had not answered, or as its
        // answer was recorded.
        await database({
          'op': 'delivery',
          'action': 'begin',
          'txid': fixture.prepared.txid,
          'retry': false,
        });
        if (scenario == 'accepted before crash') {
          database.recorded.single['accepted'] = true;
        }
      }
      final alignedState = zcash.ZcashWalletSyncState(
        // The persisted fixture is caught up through height 42, the tip of
        // the node.
        nextHeight: 43,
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
      final stateStore = _FixtureStore(
        path: path.join(root.path, 'zcash', '$walletId.db'),
        walletId: walletId,
        network: zcash.ZcashAddressNetwork.regtest.name,
        regtestNu63ActivationHeight: 130,
        accountFingerprint: metadata.fingerprint,
        secureStorage: secrets,
      );
      final pendingStore = ZcashEncryptedPendingSendStore(
        path: path.join(root.path, 'zcash', '$walletId.db'),
        walletId: walletId,
        network: zcash.ZcashAddressNetwork.regtest.name,
        regtestNu63ActivationHeight: 130,
        accountFingerprint: metadata.fingerprint,
        secureStorage: secrets,
      );
      await stateStore.save(reboundState);
      // Whether a node took the send [txid], and null when none may have it.
      bool? taken(String? txid) => database.sends
          .where((send) => send.txid == txid)
          .firstOrNull
          ?.accepted;

      final restored = await Wallet.load(
        walletId: walletId,
        mainDB: MainDB.instance,
        secureStorageInterface: secrets,
        nodeService: SendNodes(),
        prefs: SessionPrefs(),
      ) as ZcashWallet;
      final client = RefusingSendClient(chainName: 'test');
      restored.stateStoreOverride = _FixtureStore.wrap;
      restored.configureAccountSessionFactory(
        (network) =>
            ZcashAccountSession(network: network, clientFactory: (_) => client),
      );
      restored.configureRegtestConsensus(nu63ActivationHeight: 130);
      if (scenario == 'no answer' ||
          scenario == 'no answer, then cancelled' ||
          scenario == 'no answer, then another send' ||
          scenario == 'no answer, confirmed again' ||
          scenario == 'no answer, node changed' ||
          scenario == 'no answer, then no sync or a refusal' ||
          scenario == 'taken, then expired' ||
          scenario == 'taken, then expired, no refresh' ||
          scenario == 'no answer, node changed during the sync' ||
          scenario == 'no answer, database unreadable' ||
          scenario == 'answer not saved') {
        restored.deliveryOverride = database.call;
        restored.configureSendService(const ZcashProductionWalletSendService());
        await restored.init();
        final treeReads = client.treeStateCalls;
        final txData = TxData(
          recipients: [
            TxRecipient(
              address: (await restored.getCurrentReceivingAddress())!.value,
              amount: Amount(rawValue: BigInt.from(40000), fractionDigits: 8),
              isChange: false,
              addressType: AddressType.zcashUnified,
            ),
          ],
        );
        final prepared = await restored.prepareSend(txData: txData);
        expect(client.treeStateCalls, treeReads);
        // It is not recorded while it is reviewed.
        expect(taken(prepared.txid), isNull);

        if (scenario == 'answer not saved') {
          // The node takes it, and the database cannot be written after that.
          client.onSubmit = () => database.failing = true;
          await restored.confirmSend(txData: prepared);
          client.onSubmit = null;
          database.failing = false;
          expect(client.attempts, 1);
          // The database says it was being submitted, as before it left.
          expect(taken(prepared.txid), isFalse);

          // The next refresh hands it to the node again, and it keeps its
          // notes.
          await restored.updateTransactions();
          expect(client.attempts, 2);
          expect(taken(prepared.txid), isTrue);
          expect(database.sends.single.isExpiredAt(42), isFalse);
          expect(database.sends.single.nullifiers, isNotEmpty);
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

        if (scenario == 'no answer, database unreadable') {
          // The node refuses it, which the database cannot record: the wallet
          // does not know that it is free, and does not say so.
          client
            ..refuse = true
            ..onSubmit = () => database.failing = true;
          final unanswered = throwsA(isA<ZcashSendUnansweredException>());
          await expectLater(restored.confirmSend(txData: prepared), unanswered);
          // No balance or history is stored from half of what it knows.
          await expectLater(
            restored.updateTransactions(),
            throwsA(isA<ZcashStatePersistenceException>()),
          );
          await expectLater(
            restored.updateBalance(),
            throwsA(isA<ZcashStatePersistenceException>()),
          );
          client
            ..refuse = false
            ..onSubmit = null;
          database.failing = false;
          expect(taken(prepared.txid), isFalse);
          await restored.confirmSend(txData: prepared);
          expect(taken(prepared.txid), isTrue);
          expect(client.attempts, 2);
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
          expect(taken(prepared.txid), isFalse);
          await restored.exit();
          return;
        }

        if (scenario == 'taken, then expired') {
          await restored.confirmSend(txData: prepared);
          expect(client.attempts, 1);
          expect(taken(prepared.txid), isTrue);
          // The chain passes its expiry, and no block holds it. The tip of
          // the fixture stays at 42, so the send is made to expire at 40.
          database.recorded.single
            ..['created'] = 30
            ..['expiry'] = 40;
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
          database.recorded.single
            ..['created'] = 30
            ..['expiry'] = 40;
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
          // No answer, and neither the database nor the file can be read or
          // written after the send left.
          await pendingStore.updateMoves((_) {});
          final key = zcashWalletDatabaseKey(walletId);
          final original = secrets.values[key]!;
          client
            ..lose = true
            ..onSubmit = () {
              secrets.values.remove(key);
              database.failing = true;
            };
          await expectLater(
            restored.confirmSend(txData: prepared),
            throwsA(isA<ZcashSendUnansweredException>()),
          );
          client
            ..lose = false
            ..onSubmit = null;
          secrets.values[key] = original;
          database.failing = false;
          expect(taken(prepared.txid), isFalse);
          // Confirmed again, it goes again as a copy. The node has it from
          // the first time, and says so: it is sent.
          client
            ..refuse = true
            ..refusal = 'transaction already exists in mempool';
          final sent = await restored.confirmSend(txData: prepared);
          expect(sent.txid, prepared.txid);
          expect(client.attempts, 2);
          expect(taken(prepared.txid), isTrue);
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
        expect(taken(prepared.txid), isFalse);

        if (scenario == 'no answer, then cancelled' ||
            scenario == 'no answer, then another send') {
          final recorded = jsonEncode(database.recorded);
          if (scenario == 'no answer, then cancelled') {
            await restored.cancelSend(txData: prepared);
            expect(jsonEncode(database.recorded), recorded);
          }
          // Its notes are the only ones, and are not offered to another.
          await expectLater(
            restored.prepareSend(txData: txData),
            _refusedForNotes,
          );
          expect(jsonEncode(database.recorded), recorded);
          // It is no longer the prepared one, and may still be mined.
          client.lose = false;
          await restored.updateTransactions();
          expect(client.attempts, 2);
          expect(taken(prepared.txid), isTrue);
          await restored.exit();
          return;
        }

        // The next refresh hands it to the node again, as the user was told,
        // also while a confirmation view holds it: a trade's view does not
        // let it go.
        client.lose = false;
        await restored.updateTransactions();
        expect(client.attempts, 2);
        expect(taken(prepared.txid), isTrue);
        expect(
          client.submitted.single
              .map((value) => value.toRadixString(16).padLeft(2, '0'))
              .join(),
          'ff' * 20,
        );

        // Confirming it again says it is sent, and hands nothing over.
        await restored.confirmSend(txData: prepared);
        expect(client.attempts, 2);
        await restored.exit();
        return;
      }
      // The user prepares another send.
      final service = RecordingSendService();
      restored.deliveryOverride = database.call;
      restored.configureSendService(service);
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
      if (scenario == 'left prepared') {
        // It never left the wallet.
        expect(service.request!.pendingSends, isEmpty);
      } else {
        // It may have reached the node.
        final left = service.request!.pendingSends.single;
        expect(left.txid, fixture.prepared.txid);
        expect(left.isExpiredAt(42), isFalse);
        expect(
          left.nullifiers,
          (fixture.prepared as ZcashWalletProposal).nullifiers,
        );

        Future<bool?> afterRefresh() async {
          await restored.updateTransactions();
          return taken(fixture.prepared.txid);
        }

        if (scenario == 'accepted before crash') {
          expect(await afterRefresh(), isTrue);
          expect(client.attempts, 0);
          await restored.exit();
          return;
        }

        // A refresh hands it to the node again. Without an answer it is as
        // it was, and the next refresh tries again.
        client.lose = true;
        expect(await afterRefresh(), isFalse);
        expect(client.attempts, 1);
        client.lose = false;
        client.refuse = true;
        if (scenario == 'left submitting') {
          // A refusal does not say the node has it: a node that is still
          // starting refuses every transaction, and takes it later.
          client.refusal = 'mempool is not active';
          expect(await afterRefresh(), isFalse);
          expect(client.attempts, 2);
          client.refuse = false;
          expect(await afterRefresh(), isTrue);
          expect(
            client.submitted.single
                .map((value) => value.toRadixString(16).padLeft(2, '0'))
                .join(),
            'ff' * 20,
          );
          expect(client.attempts, 3);
          // Taken: it is not handed over again.
          await afterRefresh();
          expect(client.attempts, 3);
        } else {
          // A node that has it says so: it is not asked about again.
          client.refusal = 'transaction already exists in mempool';
          expect(await afterRefresh(), isTrue);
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
      List<zcash.ZcashWalletSend> pending = const [],
      required ZcashMovablePool pool,
      ZcashDatabaseCall? database,
      ZcashPreparationCancellation? cancellation,
      Set<String>? chosen,
      Set<String> unavailableOutpoints = const {},
      int tip = 42 + zcashAnchorDepth,
      void Function(int scannedBlocks, int totalBlocks)? onSyncProgress,
    }) => ZcashSendPreparationRequest(
      network: zcash.ZcashNetwork.regtest,
      sessionGeneration: 1,
      state: state,
      pendingSends: pending,
      database: database ?? _ProposalDatabase(state).call,
      cancellation: cancellation,
      moveOnlyOutpoints: chosen,
      seedHex: seedHex,
      unifiedAddress: address.ua,
      payments: const [],
      // The tip is block 45, so a move anchors to block 42.
      targetHeight: tip + 1,
      expiryHeight: tip + 41,
      resolveSaplingProvingParameters: () async => parameters,
      regtestNu63ActivationHeight: 40,
      moveFrom: pool,
      unavailableOutpoints: unavailableOutpoints,
      onSyncProgress: onSyncProgress,
    );

    test(
      'Sapling proposal spends eligible notes without reading node witnesses',
      () async {
        final state = _saplingFundedState();
        final backend = _ProposalDatabase(state);
        const service = ZcashProductionWalletSendService();
        final prepared = await service.prepare(
          request(
            state: state,
            pool: ZcashMovablePool.sapling,
            database: backend.call,
            onSyncProgress: (_, _) => fail('no witness reads'),
          ),
        );
        final build = backend.preparations.single;
        expect(build['source'], 'sapling');
        expect(build['payments'], isEmpty);
        expect(build['spend_params'], parameters.spendParamsPath);
        expect(build['output_params'], parameters.outputParamsPath);
        expect(prepared.transactionHex, isEmpty);

        // Two notes of 60000 and 30000 pay a 20000 fee and leave nothing.
        // The note of 5000 would cost what it holds and stays.
        expect(prepared, isA<ZcashWalletProposal>());
        expect(prepared.encodedRecipient, address.ua);
        expect(prepared.actualOutputPool, zcash.ProposalOutputPool.ironwood);
        expect(prepared.feeZatoshis, 20000);
        expect(prepared.amountZatoshis, 70000);
        expect(prepared.changeZatoshis, 0);
        expect((prepared as ZcashWalletProposal).nullifiers, hasLength(2));
        // While it is reviewed the notes count as funds that can be moved.
        List<int> movable(List<zcash.ZcashWalletSend> sends, int height) => [
          for (final note
              in ZcashProductionWalletSendService.movableSaplingNotes(
                state,
                sends,
                height,
              ))
            note.value,
        ];
        expect(movable(backend.sends, 45), [60000, 30000]);
        // Once it was submitted, they are held by the transaction.
        await _submit((database: backend, prepared: prepared), chainHeight: 45);
        final record = backend.sends.single;
        expect(record.source, zcash.ZcashSendSource.sapling);
        expect(record.nullifiers, {
          for (final note in state.sapling.notes)
            if (note.value > 5000) note.nullifier!,
        });
        expect(movable(backend.sends, 45), isEmpty);
        // Until no block can hold it.
        expect(movable(backend.sends, 86), [60000, 30000]);
        // A note above the anchor of a move is not offered: with the tip at
        // block 43 the anchor is block 40, and the note of 30000 is in 41.
        expect(movable(const [], 43), [60000]);
        await expectLater(
          service.prepare(
            request(
              state: state,
              pending: backend.sends,
              pool: ZcashMovablePool.sapling,
              database: backend.call,
            ),
          ),
          throwsA(isA<ZcashMoveException>()),
        );
      },
    );

    test(
      'cancelling a running proposal discards only the late authorization',
      () async {
        final state = _saplingFundedState();
        final cancel = ZcashPreparationCancellation();
        final started = Completer<void>();
        final finish = Completer<void>();
        final discarded = Completer<Map<String, Object?>>();
        final backend = _ProposalDatabase(state);
        final result = const ZcashProductionWalletSendService().prepare(
          request(
            state: state,
            pool: ZcashMovablePool.sapling,
            cancellation: cancel,
            database: (row) async {
              if (row['action'] == 'discard') {
                discarded.complete(row);
                return {};
              }
              started.complete();
              await finish.future;
              return backend.call(row);
            },
          ),
        );
        await started.future;
        cancel.cancel();
        await expectLater(
          result,
          throwsA(isA<ZcashPreparationCancelledException>()),
        );
        expect(discarded.isCompleted, isFalse);
        finish.complete();
        final discard = await discarded.future;
        expect(discard['token'], 'ab' * 32);
        expect(discard['txid'], 'ee' * 32);
        expect(backend.sends, isEmpty);
      },
    );

    test(
      'mismatched Sapling proposals are discarded before reserving notes',
      () async {
        final state = _saplingFundedState();
        for (final mismatch in [
          {
            'nullifiers': ['ff' * 32],
          },
          {
            'nullifiers': [state.sapling.notes.first.nullifier!],
          },
          {'expiry': 31},
          {'input': 90001},
          {'amount': 70001},
          {'change': 1},
          {
            'outpoints': ['unrelated:1'],
          },
        ]) {
          final backend = _ProposalDatabase(state);
          final actions = <Object?>[];
          await expectLater(
            const ZcashProductionWalletSendService().prepare(
              request(
                state: state,
                pool: ZcashMovablePool.sapling,
                database: (row) async {
                  actions.add(row['action']);
                  if (row['action'] == 'discard') return {};
                  return {...await backend.call(row), ...mismatch};
                },
              ),
            ),
            throwsStateError,
          );
          expect(actions, ['prepare', 'discard']);
          expect(backend.sends, isEmpty);
        }
      },
    );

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

      final backend = _ProposalDatabase(state);
      const service = ZcashProductionWalletSendService();

      final prepared = await service.prepare(
        request(
          state: state,
          pool: ZcashMovablePool.transparent,
          database: backend.call,
          unavailableOutpoints: {held},
        ),
      );

      final build = backend.preparations.single;
      expect(build['source'], 'transparent');
      expect(build['outpoints'], [
        '${free.last.txid}:${free.last.outputIndex}',
      ]);
      expect(build['payments'], isEmpty);
      expect(build['nullifiers'], isEmpty);
      expect(prepared, isA<ZcashWalletProposal>());
      expect(prepared.transactionHex, isEmpty);
      expect(prepared.encodedRecipient, address.ua);
      expect(prepared.amountZatoshis, 15000);
      expect(prepared.feeZatoshis, 15000);
      expect(prepared.expiryHeight, 83 + zcashAnchorDepth);

      // Nothing left to move: refused before a transaction is built.
      await expectLater(
        service.prepare(
          request(
            state: state,
            pool: ZcashMovablePool.transparent,
            database: backend.call,
            unavailableOutpoints: {
              for (final coin in free) '${coin.txid}:${coin.outputIndex}',
            },
          ),
        ),
        throwsA(isA<ZcashMoveException>()),
      );
      expect(backend.preparations, hasLength(1));
    });

    test('a move of chosen transparent coins moves all of them and no other, '
        'or is refused', () async {
      final state = _transparentFundedState(seedHex);
      // The coins by their value: 50000, 30000, one of 5000 that would cost
      // what it holds, and a coinbase output of 70000 that is not mature.
      final coins = {
        for (final coin in state.transparent.unspentOutputs)
          coin.valueZatoshis: '${coin.txid}:${coin.outputIndex}',
      };
      final database = _ProposalDatabase(state);
      ZcashProductionWalletSendService service({int maxSpendNotes = 50}) =>
          ZcashProductionWalletSendService(maxSpendNotes: maxSpendNotes);
      ZcashSendPreparationRequest chosen(
        Set<String> outpoints, {
        Set<String> unavailable = const {},
      }) => request(
        state: state,
        pool: ZcashMovablePool.transparent,
        database: database.call,
        chosen: outpoints,
        unavailableOutpoints: unavailable,
      );

      Matcher refuses(String reason) => throwsA(
        isA<ZcashMoveException>().having(
          (e) => e.message,
          'message',
          contains(reason),
        ),
      );

      // The smaller coin alone: the larger one stays where it is.
      final one = await service().prepare(chosen({coins[30000]!}));
      expect(database.preparations.single['outpoints'], [coins[30000]]);
      expect(one.amountZatoshis, 15000);
      expect(one.outpoints, {coins[30000]});

      // Both of them.
      await service().prepare(chosen({coins[50000]!, coins[30000]!}));
      expect(
        database.preparations.last['outpoints'],
        unorderedEquals([coins[50000], coins[30000]]),
      );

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
      database.preparations.clear();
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
      expect(database.preparations, isEmpty);

      // Chosen coins that do not cover the fee of their move are told as
      // such, and not as all of the wallet's transparent funds.
      final short = _transparentFundedState(seedHex, small: 6000);
      final tiny = short.transparent.unspentOutputs.singleWhere(
        (coin) => coin.valueZatoshis == 6000,
      );
      await expectLater(
        service().prepare(
          request(
            state: short,
            pool: ZcashMovablePool.transparent,
            chosen: {'${tiny.txid}:${tiny.outputIndex}'},
            database: (_) => fail('fee must be checked before signing'),
          ),
        ),
        refuses(
          'The chosen coins do not cover the fee of moving them. Choose '
          'more of them.',
        ),
      );
    });

    test('funds that could not pay the fee of their move are not offered', () {
      int movable(ZcashMovablePool pool, List<int> values, {int max = 50}) =>
          ZcashProductionWalletSendService.moveAmounts(
            pool,
            values,
            fees: zcash.NativeZcashFees(network: 'regtest', targetHeight: 42),
            maxInputs: max,
          ).available;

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

    test('a fee reduction makes smaller moves economical', () {
      final fees = zcash.NativeZcashFees(
        network: 'test',
        targetHeight: 4465026,
      );
      for (final pool in ZcashMovablePool.values) {
        final amount = ZcashProductionWalletSendService.moveAmounts(pool, [
          5000,
        ], fees: fees);
        expect(amount.available, 5000);
        expect(amount.moved, [
          if (pool == ZcashMovablePool.sapling) 1000 else 2000,
        ]);
      }
    });

    test(
      'a send refresh prices moves and estimates at the observed tip',
      () async {
        final client = _CoinSendClient(height: 3589999, value: 6000);
        final wallet = await _wallet(
          client,
          const ZcashProductionWalletSendService(),
          'fee-tip',
          restoreHeight: client.tip,
        );
        addTearDown(wallet.exit);
        await wallet.info.updateCachedChainHeight(
          newHeight: client.tip - 1,
          isar: MainDB.instance.isar,
        );
        final amount = Amount(rawValue: BigInt.from(1000), fractionDigits: 8);
        final payment = TxData(
          recipients: [
            TxRecipient(
              address: (await wallet.getCurrentReceivingAddress())!.value,
              amount: amount,
              isChange: false,
              addressType: AddressType.zcashUnified,
            ),
          ],
        );
        // The send refresh sees the reduction first. The coin covers the
        // 3000 move fee, the 2000 payment fee and the 1000 payment exactly.
        await expectLater(
          wallet.prepareSend(txData: payment),
          throwsA(isA<ZcashFundsOutsideIronwoodException>()),
        );
        final movable = await wallet.movableFunds();
        expect(movable[ZcashMovablePool.transparent]!.raw, BigInt.from(6000));
        expect(
          (await wallet.estimateFeeFor(amount, BigInt.zero)).raw,
          BigInt.from(2000),
        );
        expect((await wallet.fees).medium, BigInt.from(2000));
      },
    );

    test('a payment the notes do not cover is refused with what would: funds '
        'that wait for confirmations, or a move of the funds outside '
        'Ironwood', () async {
      final secrets = MemorySecrets();
      final service = RecordingSendService();
      final sends = <Map<String, Object?>>[];
      final wallet = await _wallet(
        SendClient(chainName: 'test'),
        service,
        'short-of-notes',
        coin: Zcash.regtest(),
        secureStorage: secrets,
        database: (request) async => request['op'] == 'sends'
            ? {'sends': sends}
            : _fakeDelivery(request),
        // What the last refresh left on file, which the refusal does not go
        // by.
        spendable: 1000000,
      );
      final seedHex = zcash
          .nativeMnemonicToSeed(
            'abandon abandon abandon abandon abandon abandon abandon abandon '
            'abandon abandon abandon about',
          )
          .seedHex;
      final root = await StackFileSystem.applicationRootDirectory();
      final address = (await wallet.getCurrentReceivingAddress())!.value;

      /// What the user is told of a payment of [asked]. The wallet holds
      /// [notes] that are free to spend, [young] ones that wait for
      /// confirmations, and transparent [coins].
      Future<String> refusal({
        List<int> notes = const [],
        List<int> young = const [],
        List<int> coins = const [],
        int asked = 30000,
      }) async {
        final state = _ironwoodFundedState(
          values: notes,
          young: young,
          onto: _transparentFundedState(seedHex, coins: coins),
        );
        service.whilePreparing = (request) async {
          await _FixtureStore(
            path: path.join(root.path, 'zcash', '${wallet.walletId}.db'),
            walletId: wallet.walletId,
            network: zcash.ZcashAddressNetwork.regtest.name,
            regtestNu63ActivationHeight: 130,
            accountFingerprint: state.accountFingerprint,
            secureStorage: secrets,
          ).save(
            ZcashPersistedWalletState(
              syncState: state,
              observedChainHeight: 42,
            ),
          );
          await const ZcashProductionWalletSendService().prepare(
            ZcashSendPreparationRequest(
              network: request.network,
              sessionGeneration: request.sessionGeneration,
              state: state,
              pendingSends: request.pendingSends,
              database: request.database,
              seedHex: request.seedHex,
              payments: request.payments,
              targetHeight: 43,
              expiryHeight: 83,
              resolveSaplingProvingParameters:
                  request.resolveSaplingProvingParameters,
              regtestNu63ActivationHeight: 40,
            ),
          );
        };
        try {
          await wallet.prepareSend(
            txData: TxData(
              recipients: [
                TxRecipient(
                  address: address,
                  amount: Amount(
                    rawValue: BigInt.from(asked),
                    fractionDigits: 8,
                  ),
                  isChange: false,
                  addressType: AddressType.zcashUnified,
                ),
              ],
            ),
          );
        } catch (error) {
          return zcashErrorText(error, (zatoshis) => '$zatoshis');
        }
        fail('the payment was not refused');
      }

      const short =
          'The funds this wallet can spend now do not cover the amount and '
          'its fee.';
      const waiting =
          '$short Funds received lately, the change of a send among them, '
          'can be spent once they have 4 confirmations.';
      final move = startsWith('This wallet holds');

      expect(await refusal(), short);
      // Funds that wait would cover the payment: no move is mined sooner.
      expect(await refusal(young: [50000], coins: [80000]), waiting);
      expect(await refusal(young: [10000], coins: [80000]), move);
      expect(await refusal(young: [10000]), waiting);
      // The notes cover the payment, and not the fee that so many cost.
      final small = List.filled(4, 11250);
      expect(await refusal(notes: small), contains('by 5000.'));
      expect(
        await refusal(notes: [30000], young: [20000]),
        allOf(contains('by 10000.'), contains('4 confirmations')),
      );
      expect(await refusal(notes: small, coins: [80000]), move);
      // Ten notes cost 50000, and one more, which a move for 15000 brings,
      // 55000: a coin worth less is no help.
      final ten = List.filled(10, 100000);
      expect(
        await refusal(notes: ten, coins: [39999], asked: 970000),
        contains('by 20000.'),
      );
      expect(await refusal(notes: ten, coins: [40000], asked: 970000), move);
      // A send was just made: it holds the note, and its change of 50000
      // waits, which the balance on file does not say yet.
      sends.add({
        'txid': 'ee' * 32,
        'accepted': true,
        'fee': 10000,
        'expiry': 83,
        'created': 42,
        'source': 'ironwood',
        'nullifiers': ['bb' * 32],
        'payments': [
          {
            'address': 'payee',
            'pool': 'ironwood',
            'amount': 40000,
            'memo': null,
          },
        ],
      });
      expect(await refusal(notes: [100000], coins: [80000]), waiting);
      await wallet.exit();
    });

    test('each move pays its own fee, and brings one note', () {
      List<int> moved(
        ZcashMovablePool pool,
        List<int> values, {
        int max = 50,
      }) => ZcashProductionWalletSendService.moveAmounts(
        pool,
        values,
        fees: zcash.NativeZcashFees(network: 'regtest', targetHeight: 42),
        maxInputs: max,
      ).moved;

      expect(moved(ZcashMovablePool.transparent, [100000]), [85000]);
      expect(moved(ZcashMovablePool.sapling, [50000, 50000]), [80000]);
      expect(moved(ZcashMovablePool.transparent, [15000]), isEmpty);
      // One that could not pay its fee brings nothing.
      expect(
        moved(ZcashMovablePool.transparent, [40000, 30000, 9000], max: 1),
        [25000, 15000],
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
      final seedHex = zcash
          .nativeMnemonicToSeed(
            'abandon abandon abandon abandon abandon abandon abandon '
            'abandon abandon abandon abandon about',
          )
          .seedHex;
      final state = _transparentFundedState(seedHex);
      final root = await StackFileSystem.applicationRootDirectory();
      final file = path.join(root.path, 'zcash', '${wallet.walletId}.db');
      final store = _FixtureStore(
        path: file,
        walletId: wallet.walletId,
        network: zcash.ZcashAddressNetwork.regtest.name,
        regtestNu63ActivationHeight: 130,
        accountFingerprint: state.accountFingerprint,
        secureStorage: secrets,
      );
      Future<void> synced() => store.save(
        ZcashPersistedWalletState(syncState: state, observedChainHeight: 42),
      );
      Future<List<UTXO>> listed() async => [
        for (final id in MainDB.instance.queryUTXOsSync(
          walletId: wallet.walletId,
          filter: CCFilter.all,
          sort: CCSortDescriptor.value,
          searchTerm: '',
          locale: 'en_US',
          cryptoCurrency: wallet.cryptoCurrency,
        ))
          MainDB.instance.isar.utxos.getSync(id)!,
      ];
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
            nextHeight: 43,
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
      await store.reset();

      // A move of the transparent funds leaves it where it is.
      await wallet.prepareMoveToIronwood(ZcashMovablePool.transparent);
      expect(service.requests.last.unavailableOutpoints, {outpoint(coins[2])});
      expect(service.requests.last.moveOnlyOutpoints, isNull);

      // A move of the coins chosen in coin control names them.
      await MainDB.instance.putUTXOs([coins[1].copyWith(name: 'savings')]);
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

      // No block holds the move before it expires: its coin is listed again,
      // with the name the user gave it.
      final expiry = service.requests.last.targetHeight + 40;
      await store.save(
        ZcashPersistedWalletState(
          syncState: _transparentFundedState(seedHex, tip: expiry),
          observedChainHeight: expiry,
        ),
      );
      await wallet.updateUTXOs();
      expect((await listed()).map((coin) => (coin.value, coin.name)), [
        (70000, ''),
        (50000, 'savings'),
        (30000, ''),
        (5000, ''),
      ]);
      await wallet.exit();
    });

    test('the wallet prepares a move to its own address and holds the coins '
        'of a transparent move that may have reached the node', () async {
      final client = _CoinSendClient();
      final service = TransparentMoveSendService()
        ..coin = (txid: client.deposit.summary.txid, index: 0);
      final wallet = await _wallet(
        client,
        service,
        'transparent-move',
        restoreHeight: client.tip,
      );
      final own = (await wallet.getCurrentReceivingAddress())!.value;
      final outpoint = '${service.coin.txid}:0';

      // A move the node refuses holds nothing.
      client.refuse = true;
      final refused = await wallet.prepareMoveToIronwood(
        ZcashMovablePool.transparent,
      );
      expect(service.requests.single.moveFrom, ZcashMovablePool.transparent);
      expect(service.requests.single.payments, isEmpty);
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
        client.tip + 41,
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

    test('a move the user backs out of while it is confirmed is '
        'released', () async {
      final client = SendClient();
      final wallet = await _wallet(
        client,
        _ProposedMoveSendService(),
        'move-cancelled-while-confirmed',
      );
      final discarded = <Object?>[];
      wallet.deliveryOverride = (request) async {
        if (request['action'] == 'discard') discarded.add(request['token']);
        return _fakeDelivery(request);
      };
      final prepared = await wallet.prepareMoveToIronwood(
        ZcashMovablePool.transparent,
      );
      final syncing = client.nextTipHeightEntered = Completer<void>();
      final answer = Completer<void>();
      client.nextTipHeightGate = answer.future;
      final confirming = expectLater(
        wallet.confirmSend(txData: prepared),
        throwsA(isA<ZcashNotSubmittedException>()),
      );
      await syncing.future;
      final cancelling = wallet.cancelSend(txData: prepared);
      answer.complete();
      await confirming;
      await cancelling;
      expect(client.submitted, isEmpty);
      expect(discarded, [_ProposedMoveSendService.token]);
      await wallet.exit();
    });

    for (final outcome in ['refused', 'absent']) {
      test(
        'an interrupted move with native status $outcome cannot be resent',
        () async {
          final client = RefusingSendClient()..lose = true;
          final service = TransparentMoveSendService();
          final wallet = await _wallet(
            client,
            service,
            'move-recovered-$outcome',
          );
          addTearDown(wallet.exit);
          final prepared = await wallet.prepareMoveToIronwood(
            ZcashMovablePool.transparent,
          );
          await expectLater(
            wallet.confirmSend(txData: prepared),
            throwsA(isA<ZcashSendUnansweredException>()),
          );
          // A fatal exit after the native refusal or before the first handoff
          // leaves the same stale, unanswered display row on restart.
          await wallet.cancelSend(txData: prepared);
          client.lose = false;
          wallet.deliveryOverride = (request) async =>
              request['action'] == 'status'
              ? {'delivery_status': outcome}
              : _fakeDelivery(request);
          await wallet.updateTransactions();
          expect(client.attempts, 1);
          expect(client.submitted, isEmpty);
          await wallet.prepareMoveToIronwood(ZcashMovablePool.transparent);
          expect(service.requests.last.unavailableOutpoints, isEmpty);
        },
      );
    }

    for (final status in ['garbled', null]) {
      test('a move whose status cannot be read does not keep the others from '
          'the node (status=$status)', () async {
        final client = _CoinSendClient(pair: true)..lose = true;
        final service = TransparentMoveSendService();
        final wallet = await _wallet(
          client,
          service,
          'move-status-$status',
          restoreHeight: client.tip,
        );
        addTearDown(wallet.exit);
        for (final index in [0, 1]) {
          service.coin = (txid: client.deposit.summary.txid, index: index);
          final prepared = await wallet.prepareMoveToIronwood(
            ZcashMovablePool.transparent,
          );
          await expectLater(
            wallet.confirmSend(txData: prepared),
            throwsA(isA<ZcashSendUnansweredException>()),
          );
          await wallet.cancelSend(txData: prepared);
          service.transaction = transparentTransfer({null: 40000}, height: 42);
        }
        client
          ..lose = false
          ..attempts = 0;
        Object? first;
        wallet.deliveryOverride = (request) async {
          if (request['action'] != 'status') return _fakeDelivery(request);
          first ??= request['txid'];
          if (request['txid'] != first) return {'delivery_status': 'unknown'};
          if (status == null) throw StateError('unreadable');
          return {'delivery_status': status};
        };
        await wallet.updateTransactions();
        expect(client.attempts, 1);
      });
    }

    test(
      'enabling Wi-Fi only during the durable write stops the move',
      () async {
        final client = RefusingSendClient();
        final service = TransparentMoveSendService();
        final wallet = await _wallet(client, service, 'wifi-at-handoff');
        addTearDown(wallet.exit);
        wallet.configureWifi(() async => false);
        final prepared = await wallet.prepareMoveToIronwood(
          ZcashMovablePool.transparent,
        );
        final actions = <String>[];
        wallet.deliveryOverride = (request) async {
          if (request['action'] case final String action) actions.add(action);
          if (request['action'] == 'begin') {
            (wallet.prefs as SessionPrefs).wifiOnly = true;
          }
          return _fakeDelivery(request);
        };
        await expectLater(
          wallet.confirmSend(txData: prepared),
          throwsA(isA<ZcashNotSubmittedException>()),
        );
        expect(actions, ['begin', 'refused']);
        expect(client.attempts, 0);
        (wallet.prefs as SessionPrefs).wifiOnly = false;
        await wallet.prepareMoveToIronwood(ZcashMovablePool.transparent);
        expect(service.requests.last.unavailableOutpoints, isEmpty);
      },
    );

    for (final retry in [false, true]) {
      test('freezing a coin during the durable write stops the '
          '${retry ? "retry" : "first attempt"}', () async {
        final client = _CoinSendClient();
        final service = TransparentMoveSendService()
          ..coin = (txid: client.deposit.summary.txid, index: 0);
        final wallet = await _wallet(
          client,
          service,
          'freeze-at-handoff-$retry',
          restoreHeight: client.tip,
        );
        addTearDown(wallet.exit);
        final prepared = await wallet.prepareMoveToIronwood(
          ZcashMovablePool.transparent,
        );
        if (retry) {
          client.lose = true;
          await expectLater(
            wallet.confirmSend(txData: prepared),
            throwsA(isA<ZcashSendUnansweredException>()),
          );
          await wallet.cancelSend(txData: prepared);
          client.lose = false;
        }
        final actions = <String>[];
        wallet.deliveryOverride = (request) async {
          if (request['action'] case final String action) actions.add(action);
          if (request['action'] == 'begin') {
            await MainDB.instance.putUTXOs([
              UTXO(
                walletId: wallet.walletId,
                txid: service.coin.txid,
                vout: service.coin.index,
                value: 50000,
                name: '',
                isBlocked: true,
                blockedReason: null,
                isCoinbase: false,
                blockHash: null,
                blockHeight: 40,
                blockTime: 0,
              ),
            ]);
            // Refresh coin control while this move holds the selected coin.
            await wallet.updateUTXOs();
          }
          return _fakeDelivery(request);
        };
        if (retry) {
          await wallet.updateTransactions();
          expect(actions, ['status', 'begin', 'unknown']);
          expect(client.attempts, 1);
        } else {
          await expectLater(
            wallet.confirmSend(txData: prepared),
            throwsA(isA<ZcashNotSubmittedException>()),
          );
          expect(actions, ['begin', 'refused']);
          expect(client.attempts, 0);
        }
        expect(client.submitted, isEmpty);
        await wallet.updateUTXOs();
        final coins = await MainDB.instance.getUTXOs(wallet.walletId).findAll();
        expect(coins.where((c) => c.isBlocked).single.txid, service.coin.txid);
      });
    }

    test(
      'cancelling a move during the durable write prevents submission',
      () async {
        final client = RefusingSendClient();
        final service = TransparentMoveSendService();
        final wallet = await _wallet(client, service, 'cancel-during-delivery');
        addTearDown(wallet.exit);
        final prepared = await wallet.prepareMoveToIronwood(
          ZcashMovablePool.transparent,
        );
        final cancelled = Completer<void>();
        wallet.deliveryOverride = (request) async {
          if (request['action'] == 'begin') {
            cancelled.complete(wallet.cancelSend(txData: prepared));
          }
          return _fakeDelivery(request);
        };
        await expectLater(
          wallet.confirmSend(txData: prepared),
          throwsA(isA<ZcashNotSubmittedException>()),
        );
        await cancelled.future;
        expect(client.attempts, 0);
        await wallet.prepareMoveToIronwood(ZcashMovablePool.transparent);
        expect(service.requests.last.unavailableOutpoints, isEmpty);
      },
    );

    test('a move whose node changes while its record is written is not '
        'submitted and frees its coins', () async {
      final client = RefusingSendClient();
      final replacement = RefusingSendClient();
      final service = _ArmingMoveSendService();
      final secrets = _PendingKeyAsyncHook();
      final wallet = await _wallet(
        client,
        service,
        'move-node-change-record',
        secureStorage: secrets,
        replacement: replacement,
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
      expect(replacement.tipHeightCalls, greaterThan(0));
      expect(replacement.submitted, isEmpty);
      expect(replacement.attempts, 0);
      // The record of the move is gone: its coin is free.
      await wallet.prepareMoveToIronwood(ZcashMovablePool.transparent);
      expect(service.requests.last.unavailableOutpoints, isNot({outpoint}));
      expect(service.requests.last.unavailableOutpoints, isEmpty);
      await wallet.exit();
    });

    test('a move without an answer that a block holds is sent when it is '
        'confirmed again after the node changed', () async {
      final client = _CoinSendClient();
      final service = TransparentMoveSendService()
        ..coin = (txid: client.deposit.summary.txid, index: 0)
        ..transaction = client.spend(40000);
      final wallet = await _wallet(
        client,
        service,
        'move-mined-again',
        restoreHeight: client.tip,
      );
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
      client.spent = service.transaction;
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
      final client = _CoinSendClient();
      final wallet = await _wallet(
        client,
        TransparentMoveSendService()
          ..coin = (txid: client.deposit.summary.txid, index: 0),
        'move-refreshed-has-it',
        restoreHeight: client.tip,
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
      service.whilePreparing = (request) => request.onSyncProgress!(1000, 4000);
      final kept = await wallet.prepareMoveToIronwood(
        ZcashMovablePool.transparent,
        onSyncProgress: (scanned, total) => progress.add((scanned, total)),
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
        request.onSyncProgress!(2000, 4000);
        fail('the move went on');
      };
      await expectLater(
        wallet.prepareMoveToIronwood(
          ZcashMovablePool.transparent,
          onSyncProgress: (scanned, total) => progress.add((scanned, total)),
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

    test(
      'a competing spend keeps an unanswered move off the network',
      () async {
        final client = _CoinSendClient()..lose = true;
        final wallet = await _wallet(
          client,
          TransparentMoveSendService()
            ..coin = (txid: client.deposit.summary.txid, index: 0),
          'move-spent-before-retry',
          restoreHeight: client.tip,
        );
        addTearDown(wallet.exit);
        final move = await wallet.prepareMoveToIronwood(
          ZcashMovablePool.transparent,
        );
        await expectLater(
          wallet.confirmSend(txData: move),
          throwsA(isA<ZcashSendUnansweredException>()),
        );
        await wallet.cancelSend(txData: move);
        client
          ..lose = false
          ..spent = client.spend(30000);
        await wallet.updateTransactions();
        expect(client.attempts, 1);
      },
    );

    test('a move whose coins another transaction spent leaves the balance '
        'and the history', () async {
      final client = _CoinSendClient();
      final wallet = await _wallet(
        client,
        TransparentMoveSendService()
          ..coin = (txid: client.deposit.summary.txid, index: 0),
        'move-spent-elsewhere',
        restoreHeight: client.tip,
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
      client.spent = client.spend(30000);
      await wallet.updateTransactions();
      moving = await balance();
      expect(moving.total.raw, BigInt.zero);
      expect(moving.pendingSpendable.raw, BigInt.zero);
      expect(moving.blockedTotal.raw, BigInt.zero);
      expect(await history(), isNot(contains(move.txid)));
      await wallet.exit();
    });

    test('a move whose coin was frozen is not handed to the node again, and '
        'holds back no other', () async {
      final client = _CoinSendClient(pair: true);
      final service = TransparentMoveSendService()
        ..coin = (txid: client.deposit.summary.txid, index: 0);
      final wallet = await _wallet(
        client,
        service,
        'move-frozen-coin',
        restoreHeight: client.tip,
      );
      client.lose = true;
      Future<void> lose() async {
        final move = await wallet.prepareMoveToIronwood(
          ZcashMovablePool.transparent,
        );
        await expectLater(
          wallet.confirmSend(txData: move),
          throwsA(isA<ZcashSendUnansweredException>()),
        );
        await wallet.cancelSend(txData: move);
      }

      await lose();
      service
        ..coin = (txid: client.deposit.summary.txid, index: 1)
        ..transaction = transparentTransfer(
          {null: 40000},
          prevout: '52' * 32,
          height: 40,
        );
      await lose();
      expect(client.attempts, 2);

      final frozen = UTXO(
        walletId: wallet.walletId,
        txid: client.deposit.summary.txid,
        vout: 0,
        value: 50000,
        name: '',
        isBlocked: true,
        blockedReason: null,
        isCoinbase: false,
        blockHash: null,
        blockHeight: 39,
        blockTime: null,
      );
      await MainDB.instance.putUTXOs([frozen]);
      client.lose = false;
      await wallet.updateTransactions();
      expect(client.attempts, 3);
      expect(client.submitted.single, isNot([0, 255, 32]));
      await wallet.updateTransactions();
      expect(client.attempts, 3);

      // It is handed over once it is no longer frozen.
      await MainDB.instance.putUTXOs([frozen.copyWith(isBlocked: false)]);
      await wallet.updateTransactions();
      expect(client.attempts, 4);
      expect(client.submitted.last, [0, 255, 32]);
      await wallet.exit();
    });

    test('a move that left the history does not return as expired, and one '
        'the node took is handed to it again', () async {
      final client = _GrowingSendClient();
      final service = TransparentMoveSendService()
        ..coin = (txid: client.deposit.summary.txid, index: 0);
      final wallet = await _wallet(
        client,
        service,
        'move-handed-again',
        restoreHeight: client.tip,
      );
      Future<TransactionV2?> row(String txid) => MainDB
          .instance
          .isar
          .transactionV2s
          .where()
          .walletIdEqualTo(wallet.walletId)
          .filter()
          .txidEqualTo(txid)
          .findFirst();
      Future<void> grow(int blocks) async {
        for (var i = 0; i < blocks; i++) {
          client.blocks++;
          await wallet.updateTransactions();
        }
      }

      await wallet.updateTransactions();
      final move = await wallet.prepareMoveToIronwood(
        ZcashMovablePool.transparent,
      );
      await wallet.confirmSend(txData: move);
      await wallet.updateTransactions();
      expect(client.attempts, 1);
      const later = ZcashProductionWalletSendService.handAgainAfterBlocks;
      await grow(later - 1);
      expect(client.attempts, 1);
      // A refusal says nothing of the copy other nodes may hold.
      client.refuse = true;
      await grow(1);
      expect(client.attempts, 2);
      client.refuse = false;
      expect((await row(move.txid!))!.isExpired, isFalse);
      // And after as many blocks again.
      await grow(later - 1);
      expect(client.attempts, 2);
      await grow(1);
      expect(client.attempts, 3);

      // Another wallet of the seed spends the coin: the move leaves, and
      // does not return once it has expired.
      client.spent = transparentTransfer(
        {null: 30000},
        prevout: client.deposit.summary.txid,
        height: client.tip + 1,
        blockHash: '55' * 32,
      );
      await grow(1);
      expect(await row(move.txid!), isNull);
      await grow(25);
      expect(await row(move.txid!), isNull);
      expect(client.attempts, 3);

      // Nor with the next move.
      service
        ..coin = (txid: 'cc' * 32, index: 0)
        ..transaction = client.spent;
      final next = await wallet.prepareMoveToIronwood(
        ZcashMovablePool.transparent,
      );
      expect(next.txid, isNot(move.txid));
      await wallet.confirmSend(txData: next);
      await wallet.updateTransactions();
      expect(await row(move.txid!), isNull);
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
          '${wallet.walletId}.db',
        ),
        walletId: wallet.walletId,
        network: zcash.ZcashNetwork.mainnet.ffiLabel,
        accountFingerprint: metadata.fingerprint,
        secureStorage: secrets,
      );
      final sendTxid = 'aa' * 32;
      final moveTxid = '77' * 32;
      // Both could be mined up to block 41. The chain is at 42.
      final database = _ProposalDatabase(_ironwoodFundedState());
      database.recorded.add({
        'txid': sendTxid,
        'accepted': false,
        'fee': 10000,
        'expiry': 42,
        'created': 1,
        'source': 'ironwood',
        'nullifiers': ['11' * 32],
        'payments': [
          {
            'address': 'u1destination',
            'pool': 'ironwood',
            'amount': 40000,
            'memo': null,
          },
        ],
      });
      wallet.deliveryOverride = database.call;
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
      expect(database.sends.single.txid, sendTxid);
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

    group('the wallet migrates its Orchard funds', () {
      Future<(ZcashWallet, ZcashEncryptedPendingSendStore)> migrating(
        String id,
        SendClient client, {
        zcash.ZcashWalletSyncState? state,
        ZcashMigrationRecord? migration,
        List<ZcashEndpoint>? endpoints,
        Prefs? prefs,
        bool synced = true,
        bool started = true,
        _DeliveryEngine? engine,
        Stream<bool>? wifi,
        ZcashWalletSendService? service,
      }) async {
        final opened = await _orchardWallet(
          id,
          service ?? RecordingSendService(),
          client,
          state: state ?? _orchardFundedState(secondNote: 100015000),
          wifi: wifi,
          endpoints: endpoints,
          prefs: prefs,
        );
        opened.$1
          ..configureRoute((_) => null)
          ..configureOrchardMigration(
            engine: engine ?? _DeliveryEngine(),
            random: Random(5),
            timing: (fromSync: 0, toSync: 0, coolDown: 0),
          );
        if (synced && migration == null) await opened.$1.refresh();
        if (started) {
          await opened.$2.saveOrchardMigration(migration ?? _handoff());
        }
        return opened;
      }

      Future<TxData> ownPayment(ZcashWallet wallet) async => TxData(
        recipients: [
          TxRecipient(
            address: (await wallet.getCurrentReceivingAddress())!.value,
            amount: Amount(rawValue: BigInt.from(20000), fractionDigits: 8),
            isChange: false,
            addressType: AddressType.zcashUnified,
          ),
        ],
      );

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

      test('Plan again requires Stop for a plan that needs review', () async {
        final (wallet, store) = await migrating(
          'migration-replan-stop',
          _CountingSendClient(),
          started: false,
        );
        addTearDown(wallet.exit);
        await store.saveOrchardMigration(
          _handoff().copyWith(outsideSpend: true),
        );
        await expectLater(
          wallet.proposeOrchardMigration(),
          throwsA(isA<ZcashMoveException>()),
        );
        await wallet.stopOrchardMigration();
        expect((await wallet.proposeOrchardMigration()).ticket, isNotEmpty);
      });

      test('a stopped record cannot hide a newly signed native plan', () async {
        final engine = _DeliveryEngine();
        final (wallet, store) = await migrating(
          'migration-new-signature',
          _CountingSendClient(),
          engine: engine,
          started: false,
        );
        addTearDown(wallet.exit);
        await store.saveOrchardMigration(_handoff(stopped: true));
        engine.active = zcash.Zip318Update(
          snapshot: {
            ..._handoff().engine!,
            'state': {'version': 1, 'instance': 'successor'},
            'residual': 0,
          },
        );
        final active = (await wallet.orchardMigration()).record!;
        expect(active.stopped, isFalse);
        expect((active.engine!['state'] as Map)['instance'], 'successor');
      });

      for (final lost in [false, true]) {
        test(
          'a mined step clears after Stop, lost acknowledgement $lost',
          () async {
            final client = _CountingSendClient();
            final engine = _DeliveryEngine()..cancelled = true;
            final (wallet, store) = await migrating(
              'migration-mined-stop-$lost',
              client,
              state: _orchardFundedState(
                firstSpent: true,
                change: 270045500,
                spendTx: zcash.reverseTxidByteOrder('e101' * 16),
              ),
              migration: _handoff(handed: 30, stopped: !lost),
              engine: engine,
            );
            addTearDown(wallet.exit);
            await wallet.refresh();
            expect(await store.loadOrchardMigration(), isNull);
            expect(client.attempts, 0);
          },
        );
      }

      test(
        'a dust note does not block signing eligible Orchard funds',
        () async {
          final (wallet, _) = await migrating(
            'migration-dust',
            _CountingSendClient(),
            started: false,
            state: _orchardFundedState(secondNote: 1),
          );
          addTearDown(wallet.exit);
          final proposal = await wallet.proposeOrchardMigration();
          expect(proposal.noteOrder, ['b100' * 16]);
          expect(proposal.orchardZatoshis, 370060501);
        },
      );

      test(
        'an identical restored wallet cannot use the original preview',
        () async {
          final (source, _) = await migrating(
            'migration-source',
            _CountingSendClient(),
            started: false,
          );
          final proposal = await source.proposeOrchardMigration();
          await source.exit();
          final engine = _DeliveryEngine();
          final (copy, _) = await migrating(
            'migration-copy',
            _CountingSendClient(),
            started: false,
            engine: engine,
          );
          addTearDown(copy.exit);
          await expectLater(
            copy.startOrchardMigration(proposal),
            throwsA(isA<ZcashMoveException>()),
          );
          expect(engine.triedSigning, isFalse);
        },
      );

      test(
        'a preview without WalletDb funding cannot become a signed migration',
        () async {
          final client = _CountingSendClient();
          final (wallet, store) = await _orchardWallet(
            'migration-no-plaintext',
            RecordingSendService(),
            client,
            state: _orchardFundedState(secondNote: 100015000),
          );
          addTearDown(wallet.exit);
          wallet.configureRoute((_) => null);
          await wallet.refresh();
          final proposal = await wallet.proposeOrchardMigration();
          expect(await store.loadOrchardMigration(), isNull);
          await expectLater(
            wallet.startOrchardMigration(proposal),
            throwsA(isA<ZcashMoveException>()),
          );
          expect(await store.loadOrchardMigration(), isNull);
          expect(client.submitted, isEmpty);
        },
      );

      for (final locked in [false, true]) {
        test('a start that fails after it signed takes the plan back, or says '
            'that it may have started (locked=$locked)', () async {
          final engine = _CommittingEngine();
          final (wallet, store) = await migrating(
            'migration-failed-start-$locked',
            _CountingSendClient(),
            started: false,
            engine: engine,
          );
          addTearDown(wallet.exit);
          final proposal = await wallet.proposeOrchardMigration();
          engine.refuseCancel = locked;
          await expectLater(
            wallet.startOrchardMigration(proposal),
            throwsA(
              locked
                  ? isA<ZcashMigrationStartedException>()
                  : allOf(
                      isA<ZcashMoveException>(),
                      isNot(isA<ZcashMigrationStartedException>()),
                    ),
            ),
          );
          expect(engine.triedSigning, isTrue);
          expect(engine.active == null, !locked);
          expect(await store.loadOrchardMigration(), isNull);
        });
      }

      test(
        'a start waits for the sync that follows Tor being turned on',
        () async {
          final engine = _DeliveryEngine();
          final client = _CountingSendClient();
          final (wallet, _) = await migrating(
            'migration-start-rerouted',
            client,
            started: false,
            engine: engine,
          );
          addTearDown(wallet.exit);
          final proposal = await wallet.proposeOrchardMigration();
          wallet.configureRoute(
            (_) => (host: InternetAddress.loopbackIPv4, port: 9050),
          );
          final reached = Completer<void>();
          final release = Completer<void>();
          client
            ..nextTipHeightEntered = reached
            ..nextTipHeightGate = release.future;
          GlobalEventBus.instance.fire(
            TorConnectionStatusChangedEvent(TorConnectionStatus.connected, ''),
          );
          await Future<void>.delayed(Duration.zero);
          final start = wallet.startOrchardMigration(proposal);
          final failed = expectLater(start, throwsA(isA<ZcashMoveException>()));
          await reached.future;
          expect(engine.triedSigning, isFalse);
          release.complete();
          await failed;
          // The fixture cannot sign: that it got there is what counts.
          expect(engine.triedSigning, isTrue);
        },
      );

      test('no send is prepared while a step is handed over, and none is '
          'handed over while one is prepared', () async {
        final client = _CountingSendClient();
        final (wallet, store) = await migrating('migration-send-apart', client);
        addTearDown(wallet.exit);
        var now = DateTime.now();
        wallet.configureOrchardMigration(
          clock: () => now,
          timing: (fromSync: 30, toSync: 30, coolDown: 1),
        );
        await wallet.refresh();
        now = now.add(const Duration(seconds: 31));

        // A send that waits for the node holds the step back.
        final reached = Completer<void>();
        final release = Completer<void>();
        client
          ..nextTipHeightEntered = reached
          ..nextTipHeightGate = release.future;
        Future<TxData> move() =>
            wallet.prepareMoveToIronwood(ZcashMovablePool.transparent);
        final preparing = move().then<void>((_) {}, onError: (_) {});
        await reached.future;
        await expectLater(
          wallet.sendOrchardMigrationNow(),
          throwsA(
            isA<ZcashMoveException>().having(
              (e) => e.message,
              'message',
              'The wallet is sending. Try again in a minute.',
            ),
          ),
        );
        expect(client.attempts, 0);
        release.complete();
        await preparing;

        // The step is handed over later, and a send waits for its cool-down.
        now = now.add(const Duration(seconds: 31));
        await wallet.sendOrchardMigrationNow();
        expect(client.attempts, 1);
        final tips = client.tipHeightCalls;
        final waiting = move().then<void>((_) {}, onError: (_) {});
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(
          wallet.preparationProgress.value,
          'Waiting for a transaction of the Orchard migration',
        );
        expect(client.tipHeightCalls, tips);
        await waiting;
        expect(client.tipHeightCalls, greaterThan(tips));
        expect(
          (await store.loadOrchardMigration())!.steps.first.answered,
          true,
        );
      });

      for (final before in ['a send', 'a cancelled send', 'a rescan']) {
        test('while a step is built the funds and the migration are still '
            'shown, sends are refused, and the app lock after $before does '
            'not wait for it', () async {
          final slow = _SlowEngine();
          final (wallet, _) = await migrating(
            'migration-lock-proof-${before.split(' ')[1]}',
            _CountingSendClient(),
            started: false,
            engine: slow,
            service: _NotesHoldingSendService(),
          );
          addTearDown(wallet.exit);
          addTearDown(ZcashWallet.unlockApplication);
          addTearDown(slow.finish);
          // A send waits to be confirmed.
          final prepared = await wallet.prepareSend(
            txData: TxData(
              recipients: [
                TxRecipient(
                  address: (await wallet.getCurrentReceivingAddress())!.value,
                  amount: Amount(
                    rawValue: BigInt.from(20000),
                    fractionDigits: 8,
                  ),
                  isChange: false,
                  addressType: AddressType.zcashUnified,
                ),
              ],
            ),
          );
          final movable = await wallet.movableFunds();
          final proposal = await wallet.proposeOrchardMigration();
          final started = wallet
              .startOrchardMigration(proposal)
              .then<Object?>((_) => null, onError: (Object e) => e);
          await slow.entered.future;
          // The database answers once the proof is done.
          wallet.deliveryOverride = (request) async {
            await slow.release.future;
            return _fakeDelivery(request);
          };
          const soon = Duration(seconds: 5);
          expect(
            (await wallet.orchardMigration().timeout(soon)).building,
            isTrue,
          );
          expect(await wallet.movableFunds().timeout(soon), movable);
          final refused = throwsA(
            isA<ZcashMoveException>().having(
              (e) => e.message,
              'message',
              contains('is building a transaction'),
            ),
          );
          await expectLater(
            wallet.prepareMoveToIronwood(ZcashMovablePool.transparent),
            refused,
          );
          await expectLater(
            wallet.confirmSend(txData: prepared).timeout(soon),
            refused,
          );
          if (before == 'a cancelled send') {
            await wallet.cancelSend(txData: prepared).timeout(soon);
          } else if (before == 'a rescan') {
            // It holds the send lock while it waits for the step.
            unawaited(wallet.recover(isRescan: true).catchError((Object _) {}));
          }
          await ZcashWallet.lockApplication().timeout(soon);
          slow.finish();
          expect(await started, isA<ZcashMoveException>());
        });
      }

      test('the app lock does not wait for a step that a wallet builds as '
          'it closes', () async {
        final slow = _SlowEngine();
        final (wallet, _) = await migrating(
          'migration-lock-closing',
          _CountingSendClient(),
          started: false,
          engine: slow,
        );
        addTearDown(ZcashWallet.unlockApplication);
        addTearDown(slow.finish);
        final proposal = await wallet.proposeOrchardMigration();
        final started = wallet
            .startOrchardMigration(proposal)
            .then<Object?>((_) => null, onError: (Object e) => e);
        await slow.entered.future;
        final closed = wallet.exit();
        // A database that cannot be closed until the proof is done.
        final reading = Completer<void>();
        final held = ZcashEncryptedPendingSendStore(
          path: path.join(root.path, 'zcash', 'held-by-a-proof.db'),
          walletId: 'held-by-a-proof',
          network: 'regtest',
          accountFingerprint: 'fixture-account',
          secureStorage: _PendingKeyAsyncHook()
            ..beforePendingRead = () {
              if (!reading.isCompleted) reading.complete();
              return slow.release.future;
            },
        ).loadMoves().then<void>((_) {}, onError: (Object _) {});
        await reading.future;
        await ZcashWallet.lockApplication().timeout(const Duration(seconds: 5));
        slow.finish();
        expect(await started, isA<ZcashMoveException>());
        await closed;
        await held;
      });

      test('a move whose parameters arrive while a step is built is '
          'refused', () async {
        final slow = _SlowEngine();
        final (wallet, _) = await migrating(
          'migration-build-download',
          _CountingSendClient(),
          started: false,
          synced: false,
          engine: slow,
        );
        addTearDown(wallet.exit);
        addTearDown(slow.finish);
        final parameters = await _fixtureSaplingParameters();
        final downloaded = Completer<void>();
        wallet.configureSaplingParameterResolver(() async {
          await downloaded.future;
          return parameters;
        });
        await wallet.refresh();
        final proposal = await wallet.proposeOrchardMigration();
        final moving = wallet.prepareMoveToIronwood(ZcashMovablePool.sapling);
        final started = wallet
            .startOrchardMigration(proposal)
            .then<Object?>((_) => null, onError: (Object e) => e);
        await slow.entered.future;
        downloaded.complete();
        await expectLater(
          moving,
          throwsA(
            isA<ZcashMoveException>().having(
              (e) => e.message,
              'message',
              contains('is building a transaction'),
            ),
          ),
        );
        slow.finish();
        expect(await started, isA<ZcashMoveException>());
      });

      test('no step is built while a send is under way', () async {
        final engine = _ProvingEngine();
        final service = RecordingSendService();
        final (wallet, store) = await migrating(
          'migration-build-apart',
          _CountingSendClient(),
          engine: engine,
          service: service,
        );
        addTearDown(wallet.exit);
        int? built;
        service.whilePreparing = (_) async {
          await wallet.refresh();
          built = engine.proofs;
          await expectLater(
            wallet.retryOrchardMigration(),
            throwsA(
              isA<ZcashMoveException>().having(
                (e) => e.message,
                'message',
                'The wallet is syncing or sending. Try again once it is done.',
              ),
            ),
          );
        };
        await wallet.prepareSend(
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
        expect(built, 0);
        await wallet.refresh();
        expect(engine.proofs, 1);
        expect(
          (await store.loadOrchardMigration())!.steps.single.state,
          ZcashMigrationStepState.built,
        );
      });

      test('a wallet without a migration is not told that one could not be '
          'read while the engine does not answer', () async {
        final (wallet, store) = await migrating(
          'migration-no-answer',
          _CountingSendClient(),
          started: false,
          engine: _DeliveryEngine()..unavailable = true,
        );
        addTearDown(wallet.exit);
        var shown = await wallet.orchardMigration();
        expect(shown.unreadable, isFalse);
        expect(shown.record, isNull);
        expect(shown.orchardZatoshis, 470075500);
        // A new plan still waits for the answer.
        await expectLater(
          wallet.proposeOrchardMigration(),
          throwsA(isA<ZcashStatePersistenceException>()),
        );
        await store.saveOrchardMigration(_handoff(stopped: true, handed: 32));
        shown = await wallet.orchardMigration();
        expect(shown.unreadable, isFalse);
        expect(shown.record!.stopped, isTrue);
        // One that is on file and cannot be read is told as that.
        await store.updateDocument(
          (saved) => {...saved!, 'orchard_migration': 'damaged'},
        );
        shown = await wallet.orchardMigration();
        expect(shown.unreadable, isTrue);
      });

      test(
        'a preview uses the last sync and never writes an authorization',
        () async {
          final client = _CountingSendClient();
          final (wallet, store) = await migrating(
            'migration-plan',
            client,
            started: false,
          );
          addTearDown(wallet.exit);
          final tips = client.tipHeightCalls;
          final syncs = client.transparentRefreshes;
          final proposal = await wallet.proposeOrchardMigration();
          expect(client.tipHeightCalls, tips);
          expect(client.transparentRefreshes, syncs);
          expect(proposal.chainHeight, 42);
          expect(proposal.orchardZatoshis, 470075500);
          expect(proposal.ticket, isNotEmpty);
          expect(proposal.record.steps, isNotEmpty);
          expect(
            proposal.record.steps
                .map((step) => step.feeZatoshis)
                .reduce((a, b) => a + b),
            proposal.feeZatoshis,
          );
          expect(await store.loadOrchardMigration(), isNull);
          expect(client.submitted, isEmpty);
        },
      );

      for (final (source, value) in [
        ('direct', 1015000),
        ('preparation', 1500000),
      ]) {
        test('confirmation rechecks the value of $source funding', () async {
          // Enough spare funds to pay a preparation fee. The first note
          // exactly matches the smallest transfer only in the direct case.
          zcash.ZcashWalletSyncState funded(int amount) => _orchardFundedState(
            firstSpent: true,
            secondNote: amount,
            change: 500000,
          );
          final (original, _) = await migrating(
            'preview-old-$source',
            _CountingSendClient(),
            started: false,
            state: funded(value),
          );
          final proposal = await original.proposeOrchardMigration();
          await original.exit();
          if (source == 'direct') {
            expect(proposal.directFunding, {'b200' * 16: value});
          } else {
            expect(proposal.directFunding, isEmpty);
            expect(proposal.record.preparations, isNotEmpty);
          }
          final (wallet, store) = await migrating(
            'preview-new-$source',
            _CountingSendClient(),
            started: false,
            state: funded(value - 1),
          );
          addTearDown(wallet.exit);
          await expectLater(
            wallet.startOrchardMigration(proposal),
            throwsA(
              isA<ZcashMoveException>().having(
                (e) => e.message,
                'message',
                contains('funds changed'),
              ),
            ),
          );
          expect(await store.loadOrchardMigration(), isNull);
        });
      }

      test(
        'confirmation refuses a preview priced for a different fee era',
        () async {
          final (wallet, store) = await migrating(
            'migration-stale-fees',
            _CountingSendClient(),
            started: false,
            engine: _DeliveryEngine(
              previewPlan: (notes) => zcash.planNativeZip318Migration(
                network: 'main',
                tipHeight: 3590000,
                noteValues: notes,
              ),
            ),
          );
          addTearDown(wallet.exit);
          await expectLater(
            wallet.startOrchardMigration(
              await wallet.proposeOrchardMigration(),
            ),
            throwsA(
              isA<ZcashMoveException>().having(
                (e) => e.message,
                'message',
                contains('fees changed'),
              ),
            ),
          );
          expect(await store.loadOrchardMigration(), isNull);
        },
      );

      test('Plan waits for a sync since the wallet was opened, and for a '
          'sync under way, as after a restore', () async {
        final client = _CountingSendClient();
        final (wallet, _) = await migrating(
          'migration-plan-unsynced',
          client,
          started: false,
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
        await wallet.exit();
      });

      test('Plan says so when the Orchard notes are too many and too small '
          'to gather into a transfer', () async {
        final (wallet, _) = await migrating(
          'migration-unfundable',
          _CountingSendClient(),
          started: false,
          engine: _DeliveryEngine(
            previewPlan: (_) =>
                throw StateError('unfundable_split: no transfer'),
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

      test(
        'a proved step waits until after sync and uses its own connection',
        () async {
          final client = _CountingSendClient();
          final endpoints = <ZcashEndpoint>[];
          final (wallet, store) = await migrating(
            'migration-build',
            client,
            endpoints: endpoints,
          );
          final notes = _orchardFundedState(secondNote: 100015000)
              .orchard
              .notes;

          // Holding the refresh lock keeps the broadcast from starting.
          await wallet.refresh();
          final built = (await store.loadOrchardMigration())!;
          final preparation = built.steps.first;
          expect(preparation.state, ZcashMigrationStepState.built);
          expect(preparation.txid, 'e101' * 16);
          expect(preparation.spends, [notes.first.nullifier]);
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
        },
      );

      test('a broadcast that finds a sync under way waits for it', () async {
        final client = _CountingSendClient();
        final (wallet, store) = await migrating('migration-wait', client);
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
          prefs: _TorPrefs(),
        );
        wallet.configureOrchardMigration(
          timing: (fromSync: 0, toSync: 0, coolDown: 60),
        );
        await wallet.refresh();
        // Wait for the scheduled broadcast to check its route and release
        // the refresh lock before trying the manual broadcast.
        final routed = Completer<void>();
        wallet.configureRoute((_) {
          if (!routed.isCompleted) routed.complete();
          return null;
        });
        await routed.future;
        // Nothing was sent, so nothing waits as after a broadcast.
        await wallet.refreshMutex
            .protect(() async {})
            .timeout(const Duration(seconds: 5));
        expect(client.submitted, isEmpty);
        expect(client.attempts, 0);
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
        expect(client.attempts, 0);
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
          prefs: SessionPrefs()..wifiOnly = true,
          synced: false,
        );
        wallet.configureWifi(() async => onWifi);
        await wallet.refresh();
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

      test('a step that lost Wi-Fi as it was handed over is not taken for one '
          'a node refused, and is sent by the next broadcast', () async {
        final client = _CountingSendClient();
        final prefs = SessionPrefs();
        final (wallet, store) = await migrating(
          'migration-wifi-during-authorization',
          client,
          prefs: prefs,
        );
        addTearDown(wallet.exit);
        wallet.configureWifi(() async => false);
        await wallet.refresh();
        final actions = <String>[];
        wallet.deliveryOverride = (request) async {
          if (request['action'] case final String action) actions.add(action);
          if (actions.length == 1) prefs.wifiOnly = true;
          return _fakeDelivery(request);
        };
        await expectLater(
          wallet.sendOrchardMigrationNow(),
          throwsA(
            isA<ZcashMoveException>().having(
              (e) => e.message,
              'message',
              'The transaction was not sent: The Wi-Fi connection could not be '
                  'confirmed. The wallet tries again a while after its next '
                  'sync.',
            ),
          ),
        );
        // The journal lets go of what it holds as refused.
        expect(actions, ['begin', 'refused', 'reauthorize']);
        expect(client.submitted, isEmpty);
        expect(await store.loadMoves(), isEmpty);

        actions.clear();
        prefs.wifiOnly = false;
        wallet.deliveryOverride = (request) async {
          if (request['action'] case final String action) actions.add(action);
          return _fakeDelivery(request);
        };
        await wallet.refresh();
        await settled(store, (record) => record!.steps.first.answered);
        expect(actions, ['begin', 'accepted']);
        expect(client.submitted, hasLength(1));
      });

      for (final answered in [true, false]) {
        test('a step that could not be sent again stays as it was, and is due '
            'again at once (answered=$answered)', () async {
          var onWifi = true;
          final client = _CountingSendClient();
          final endpoints = <ZcashEndpoint>[];
          final handed = _handoff(handed: 32, answered: answered);
          final (wallet, store) = await migrating(
            'migration-resend-kept-$answered',
            client,
            endpoints: endpoints,
            prefs: SessionPrefs()..wifiOnly = true,
            migration: handed.copyWith(
              steps: [
                handed.steps.single.copyWith(failure: () => 'what it said'),
              ],
            ),
          );
          addTearDown(wallet.exit);
          wallet.configureWifi(() async => onWifi);
          // The device leaves Wi-Fi as the connection of the broadcast reads
          // the node's tip.
          client.onTipHeight = () {
            if (endpoints.any((e) => e.isolation != null)) onWifi = false;
          };
          await wallet.refresh();
          for (var i = 0; onWifi && i < 500; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          await wallet.refreshMutex.protect(() async {});
          expect(client.attempts, 0);
          final kept = (await store.loadOrchardMigration())!.steps.single;
          expect(kept.state, ZcashMigrationStepState.sent);
          expect(kept.answered, answered);
          expect(kept.handedHeight, 32);
          expect(kept.failure, 'what it said');

          client.onTipHeight = null;
          onWifi = true;
          await wallet.sendOrchardMigrationNow();
          expect(client.attempts, 1);
          final again = (await store.loadOrchardMigration())!.steps.single;
          expect(again.answered, isTrue);
          expect(again.handedHeight, 42);
          expect(again.failure, isNull);
        });
      }

      test('Send now says so when the node is being changed', () async {
        final client = _CountingSendClient();
        final (wallet, _) = await migrating('migration-node-changing', client);
        addTearDown(wallet.exit);
        var now = DateTime.now();
        wallet.configureOrchardMigration(
          clock: () => now,
          timing: (fromSync: 60, toSync: 60, coolDown: 0),
        );
        await wallet.refresh();
        now = now.add(const Duration(seconds: 61));
        final reached = Completer<void>();
        final release = Completer<void>();
        client
          ..nextTipHeightEntered = reached
          ..nextTipHeightGate = release.future;
        final changing = wallet.updateNode();
        await reached.future;
        await expectLater(
          wallet.sendOrchardMigrationNow(),
          throwsA(
            isA<ZcashMoveException>().having(
              (e) => e.message,
              'message',
              'The node or the migration is being changed. Try again in a '
                  'minute.',
            ),
          ),
        );
        expect(client.attempts, 0);
        release.complete();
        await changing;
      });

      test('a refresh that finds a broadcast under way, and does nothing, '
          'does not hold it back', () async {
        final client = _CountingSendClient();
        final (wallet, _) = await migrating('migration-idle-refresh', client);
        addTearDown(wallet.exit);
        var now = DateTime.now();
        wallet.configureOrchardMigration(
          clock: () => now,
          timing: (fromSync: 60, toSync: 60, coolDown: 0),
        );
        await wallet.refresh();
        // What is left of its time after the sync is 200 milliseconds.
        now = now.add(const Duration(milliseconds: 59800));
        final sent = wallet.sendOrchardMigrationNow();
        expect(wallet.refreshMutex.isLocked, isTrue);
        await wallet.refresh();
        await sent.timeout(const Duration(seconds: 5));
        expect(client.attempts, 1);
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
          endpoints: endpoints,
          prefs: SessionPrefs()..wifiOnly = true,
          synced: false,
        );
        wallet.configureWifi(() async => onWifi);
        await wallet.refresh();
        await wallet.refresh();
        // The broadcast is under way once its connection is made, and holds
        // the refresh lock to its end.
        for (var i = 0; onWifi && i < 500; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        await wallet.refreshMutex.protect(() async {});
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

      for (final lock in [true, false]) {
        test('a durable handoff loses permission on '
            '${lock ? "app lock" : "Wi-Fi loss"}', () async {
          final client = _CountingSendClient();
          final wifi = StreamController<bool>.broadcast(sync: true);
          final (wallet, _) = await migrating(
            'migration-lock-$lock',
            client,
            prefs: SessionPrefs()..wifiOnly = true,
            wifi: wifi.stream,
          );
          addTearDown(wifi.close);
          addTearDown(wallet.exit);
          addTearDown(ZcashWallet.unlockApplication);
          final done = Completer<String>();
          var again = false;
          Future<void>? locked;
          wallet.deliveryOverride = (request) async {
            if (request['action'] == 'reauthorize') again = true;
            if (request['action'] == 'begin') {
              if (lock) {
                locked = ZcashWallet.lockApplication();
              } else {
                wifi.add(false);
              }
            } else if (request['action']
                case 'accepted' || 'refused' || 'unknown') {
              done.complete(request['action']! as String);
            }
            return _fakeDelivery(request);
          };
          await wallet.refresh();
          expect(
            await done.future.timeout(const Duration(seconds: 5)),
            'refused',
          );
          await locked;
          await wallet.refreshMutex.protect(() async {});
          expect(client.attempts, 0);
          expect(again, isTrue);
        });
      }

      test('Stop during the durable handoff prevents the first RPC', () async {
        final client = _CountingSendClient();
        final (wallet, store) = await migrating('migration-stop-write', client);
        addTearDown(wallet.exit);
        final stopped = Completer<void>();
        wallet.deliveryOverride = (request) async {
          if (request['action'] == 'begin') {
            stopped.complete(wallet.stopOrchardMigration());
          }
          return _fakeDelivery(request);
        };
        await wallet.refresh();
        await stopped.future.timeout(const Duration(seconds: 5));
        expect(client.attempts, 0);
        expect(await store.loadOrchardMigration(), isNull);
        expect(await store.loadMoves(), isEmpty);
      });

      test(
        'a first refusal waits for explicit Retry and a fresh sync',
        () async {
          final client = _CountingSendClient()
            ..refuse = true
            ..refusal = 'bad-txns-orchard-anchor';
          final (wallet, store) = await migrating('migration-refused', client);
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
          expect(again.state, ZcashMigrationStepState.built);
          expect(again.transactionHex, refused.steps.first.transactionHex);
          expect((await wallet.orchardMigration()).toSend, isNull);
          client.refuse = false;
          await wallet.refresh();
          await settled(store, (record) => record!.steps.first.answered);
          expect(client.submitted.single, [0x0e, 0x01]);
          await wallet.exit();
        },
      );

      test(
        'a step sent without an answer is not handed over by a sync, and '
        'is sent again by a broadcast until the node says it has it',
        () async {
          final client = _CountingSendClient()..lose = true;
          final (wallet, store) = await migrating(
            'migration-unanswered',
            client,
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
          'again ten blocks after, unless the migration '
          'is stopped', () async {
        ZcashMigrationRecord taken({required bool stopped}) =>
            _handoff(raw: '0eff', handed: 32, answered: true, stopped: stopped);
        final client = _CountingSendClient();
        final (wallet, store) = await migrating(
          'migration-hand-again',
          client,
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

        // Stop keeps the possible handoff visible without sending it again.
        await store.saveOrchardMigration(taken(stopped: true));
        await wallet.refresh();
        final stopped = (await store.loadOrchardMigration())!;
        expect(client.attempts, 1);
        expect(stopped.steps.single.handedHeight, 32);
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
        final (wallet, store) = await migrating('migration-slept', client);
        var now = DateTime(2026, 12, 10, 12);
        wallet.configureOrchardMigration(clock: () => now);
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

      test('a step whose verification takes minutes is sent by the '
          'broadcast after it', () async {
        final client = _CountingSendClient();
        final engine = _DeliveryEngine();
        final (wallet, store) = await migrating(
          'migration-slow-build',
          client,
          engine: engine,
        );
        var now = DateTime(2026, 12, 10, 12);
        var awake = Duration.zero;
        wallet.configureOrchardMigration(clock: () => now, awake: () => awake);
        engine.onAdvance = () {
          now = now.add(const Duration(minutes: 6));
          awake += const Duration(minutes: 6);
        };
        await wallet.refresh();
        await settled(store, (record) => record!.steps.first.answered);
        expect(client.attempts, 1);
        await wallet.exit();
      });

      test('a step whose verification the device slept through is not sent '
          'until a sync after it', () async {
        final client = _CountingSendClient();
        final engine = _DeliveryEngine();
        final (wallet, store) = await migrating(
          'migration-slept-build',
          client,
          engine: engine,
        );
        var now = DateTime(2026, 12, 10, 12);
        var awake = Duration.zero;
        wallet.configureOrchardMigration(clock: () => now, awake: () => awake);
        // Two minutes of proving, and three hours asleep.
        engine.onAdvance = () {
          now = now.add(const Duration(hours: 3, minutes: 2));
          awake += const Duration(minutes: 2);
        };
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
        engine.onAdvance = null;
        await wallet.refresh();
        final sent = await settled(
          store,
          (record) => record!.steps.first.answered,
        );
        expect(client.attempts, 1);
        expect(sent!.steps.first.txid, 'e101' * 16);
        await wallet.exit();
      });

      test('Send now says why the node cannot be reached when Tor is on and '
          'the route is refused for another reason', () async {
        final client = _CountingSendClient();
        final (wallet, store) = await migrating(
          'migration-clearnet-node',
          client,
          prefs: _TorPrefs(),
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
        );
        var now = DateTime.now();
        wallet.configureOrchardMigration(
          clock: () => now,
          timing: (fromSync: 1, toSync: 1, coolDown: 0),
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
        );
        var now = DateTime.now();
        // No broadcast of its own time comes during the test.
        wallet.configureOrchardMigration(
          clock: () => now,
          timing: (fromSync: 100, toSync: 100, coolDown: 0),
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

      test('between its syncs the wallet asks the node nothing that a '
          'broadcast would be seen next to', () async {
        final client = _CountingSendClient();
        final (wallet, _) = await migrating('migration-quiet', client);
        addTearDown(wallet.exit);
        final synced = client.tipHeightCalls;
        expect(await wallet.pingCheck(), isTrue);
        expect(client.tipHeightCalls, synced);
        // A sync that failed does not say whether the node answers: the
        // connection check asks it, until a sync reaches the tip again.
        client.failTip = true;
        await wallet.refresh();
        final failed = client.tipHeightCalls;
        expect(await wallet.pingCheck(), isFalse);
        client.failTip = false;
        expect(await wallet.pingCheck(), isTrue);
        expect(client.tipHeightCalls, failed + 2);
        await wallet.refresh();
        final again = client.tipHeightCalls;
        expect(await wallet.pingCheck(), isTrue);
        expect(client.tipHeightCalls, again);
      });

      for (final seen in ['connection check', 'send', 'change of the node']) {
        test('a broadcast waits its time after a $seen, as after a sync: the '
            'node saw it', () async {
          final client = _CountingSendClient();
          final (wallet, store) = await migrating(
            'migration-after-${seen.split(' ').first}',
            client,
            service: _NotesHoldingSendService(),
          );
          addTearDown(wallet.exit);
          wallet.deliveryOverride = _fakeDelivery;
          var now = DateTime.now();
          // No broadcast of its own time comes during the test.
          wallet.configureOrchardMigration(
            clock: () => now,
            timing: (fromSync: 100, toSync: 100, coolDown: 0),
          );
          await wallet.refresh();
          TxData? prepared;
          if (seen == 'send') {
            prepared = await wallet.prepareSend(
              txData: await ownPayment(wallet),
            );
          } else if (seen == 'connection check') {
            // One is made after a sync that failed.
            client.failTip = true;
            await wallet.refresh();
            client.failTip = false;
          }
          now = now.add(const Duration(minutes: 1));
          wallet.configureOrchardMigration(
            timing: (fromSync: 1, toSync: 1, coolDown: 0),
          );
          final asked = client.tipHeightCalls;
          switch (seen) {
            case 'send':
              await wallet.confirmSend(txData: prepared!);
            case 'connection check':
              expect(await wallet.pingCheck(), isTrue);
            default:
              await wallet.updateNode();
          }
          expect(client.tipHeightCalls, greaterThan(asked));

          final attempts = client.attempts;
          final sent = wallet.sendOrchardMigrationNow();
          await Future<void>.delayed(const Duration(milliseconds: 500));
          expect(client.attempts, attempts);
          await sent;
          expect(client.attempts, attempts + 1);
          expect(
            (await store.loadOrchardMigration())!.steps.first.answered,
            isTrue,
          );
        });
      }

      test('a memo is not looked up next to a broadcast: the node would see '
          'both', () async {
        final client = _CountingSendClient();
        final (wallet, _) = await migrating('migration-memo', client);
        addTearDown(wallet.exit);
        var now = DateTime.now();
        // No broadcast of its own time comes during the test.
        wallet.configureOrchardMigration(
          clock: () => now,
          timing: (fromSync: 100, toSync: 100, coolDown: 2),
        );
        await wallet.refresh();
        now = now.add(const Duration(minutes: 1));
        wallet.configureOrchardMigration(
          timing: (fromSync: 1, toSync: 1, coolDown: 2),
        );
        wallet.configureMemoReader(MemoDatabase(['thanks']).call);
        final received = await MainDB.instance.isar.transactionV2s
            .where()
            .walletIdEqualTo(wallet.walletId)
            .findAll();
        final [before, after, ...] = [for (final tx in received) tx.txid];

        // A broadcast waits its time after a lookup,
        expect(await wallet.memoOf(before, minedHeight: 40), 'thanks');
        expect(client.asked, [before]);
        final sent = wallet.sendOrchardMigrationNow();
        await Future<void>.delayed(const Duration(milliseconds: 500));
        expect(client.attempts, 0);
        await sent;
        expect(client.attempts, 1);

        // and a lookup waits for the end of its cool-down.
        final looked = wallet.memoOf(after, minedHeight: 40);
        await Future<void>.delayed(const Duration(milliseconds: 500));
        expect(client.asked, [before]);
        expect(await looked, 'thanks');
        expect(client.asked, [before, after]);
        expect(wallet.refreshMutex.isLocked, isFalse);
      });

      for (final asking in [
        'a connection check',
        'the sync of a send that was cancelled',
      ]) {
        test('a broadcast waits for the answer to $asking, however long the '
            'node takes', () async {
          final client = _CountingSendClient();
          final (wallet, _) = await migrating(
            'migration-during-${asking.split(' ')[1]}',
            client,
            service: _NotesHoldingSendService(),
          );
          addTearDown(wallet.exit);
          wallet.deliveryOverride = _fakeDelivery;
          // No broadcast of its own time comes during the test.
          wallet.configureOrchardMigration(
            timing: (fromSync: 100, toSync: 100, coolDown: 0),
          );
          await wallet.refresh();
          if (asking == 'a connection check') {
            // One is made after a sync that failed.
            client.failTip = true;
            await wallet.refresh();
            client.failTip = false;
          }
          wallet.configureOrchardMigration(
            timing: (fromSync: 1, toSync: 1, coolDown: 0),
          );
          final asked = client.nextTipHeightEntered = Completer<void>();
          final answer = Completer<void>();
          client.nextTipHeightGate = answer.future;
          if (asking == 'a connection check') {
            unawaited(wallet.pingCheck());
            await asked.future;
          } else {
            final sending = expectLater(
              wallet.prepareSend(txData: await ownPayment(wallet)),
              throwsA(isA<ZcashPreparationCancelledException>()),
            );
            await asked.future;
            wallet.cancelPreparation();
            await sending;
          }

          final attempts = client.attempts;
          final sent = wallet.sendOrchardMigrationNow();
          await Future<void>.delayed(const Duration(milliseconds: 1500));
          expect(client.attempts, attempts);
          final answered = Stopwatch()..start();
          answer.complete();
          await sent;
          expect(client.attempts, attempts + 1);
          expect(
            answered.elapsed,
            greaterThan(const Duration(milliseconds: 900)),
          );
        });
      }

      for (final cut in ['locked', 'closed']) {
        test('a wallet that was $cut after a broadcast asks the node nothing '
            'sooner than its cool-down, which that ended', () async {
          final client = _CountingSendClient();
          final (wallet, _) = await migrating('migration-$cut-early', client);
          addTearDown(wallet.exit);
          addTearDown(ZcashWallet.unlockApplication);
          // No broadcast of its own time comes during the test.
          wallet.configureOrchardMigration(
            timing: (fromSync: 100, toSync: 100, coolDown: 2),
          );
          await wallet.refresh();
          final payment = await ownPayment(wallet);
          wallet.configureOrchardMigration(
            timing: (fromSync: 0, toSync: 0, coolDown: 2),
          );
          await wallet.sendOrchardMigrationNow();
          final watch = Stopwatch()..start();
          expect(wallet.refreshMutex.isLocked, isTrue);
          final asked = client.tipHeightCalls;
          if (cut == 'locked') {
            await ZcashWallet.lockApplication();
            await wallet.refreshMutex.protect(() async {});
            ZcashWallet.unlockApplication();
          } else {
            await wallet.exit();
            await wallet.init();
          }
          expect(watch.elapsed, lessThan(const Duration(seconds: 1)));

          // Nor do a refresh and a send that the user asks for.
          unawaited(wallet.refresh());
          unawaited(
            wallet
                .prepareSend(txData: payment)
                .then<void>((_) {}, onError: (_) {}),
          );
          await Future<void>.delayed(
            const Duration(milliseconds: 1700) - watch.elapsed,
          );
          expect(client.tipHeightCalls, asked);
          await Future<void>.delayed(const Duration(seconds: 2));
          expect(client.tipHeightCalls, greaterThan(asked));
        });
      }

      for (final refuse in [false, true]) {
        test(
          'Send now keeps the cool-down after the node answered (refuse=$refuse)',
          () async {
            final client = _CountingSendClient()..refuse = refuse;
            final (wallet, store) = await migrating(
              'review-cooldown-$refuse',
              client,
            );
            addTearDown(wallet.exit);
            var now = DateTime.now();
            wallet.configureOrchardMigration(
              clock: () => now,
              timing: (fromSync: 30, toSync: 30, coolDown: 10),
            );
            await wallet.refresh();
            now = now.add(const Duration(seconds: 31));
            if (refuse) {
              await expectLater(
                wallet.sendOrchardMigrationNow(),
                throwsA(isA<ZcashMoveException>()),
              );
            } else {
              await wallet.sendOrchardMigrationNow();
            }
            expect(client.attempts, 1);
            final step = (await store.loadOrchardMigration())!.steps.first;
            expect(
              step.state,
              refuse
                  ? ZcashMigrationStepState.refused
                  : ZcashMigrationStepState.sent,
            );
            await Future<void>.delayed(const Duration(milliseconds: 100));
            expect(wallet.refreshMutex.isLocked, isTrue);
          },
        );
      }

      test('Send now says why the node refused a step', () async {
        final client = _CountingSendClient()
          ..refuse = true
          ..refusal = 'bad-txns-orchard-anchor';
        final (wallet, store) = await migrating(
          'migration-send-now-refused',
          client,
        );
        var now = DateTime.now();
        wallet.configureOrchardMigration(
          clock: () => now,
          timing: (fromSync: 30, toSync: 30, coolDown: 0),
        );
        await wallet.refresh();
        now = now.add(const Duration(seconds: 31));
        await expectLater(
          wallet.sendOrchardMigrationNow(),
          throwsA(
            isA<ZcashMoveException>().having(
              (e) => e.message,
              'message',
              'The node refused the transaction. Choose Retry to resume '
                  'after a sync.',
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
          prefs: prefs,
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
        // The broadcast holds the refresh lock from its start to its end,
        // and records the step as handed over before it checks the route.
        await wallet.refreshMutex.protect(() async {});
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
        final (wallet, store) = await migrating('migration-exit', client);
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

      test('a stop drops what was not sent, and keeps a step that was until '
          'it is mined or expires', () async {
        final (wallet, store) = await migrating(
          'migration-stop',
          _CountingSendClient(),
        );
        await wallet.stopOrchardMigration();
        expect(await store.loadOrchardMigration(), isNull);
        await store.saveOrchardMigration(_handoff());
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

      test('a payment that the Ironwood funds do not cover and the Orchard '
          'funds would is refused with what the other pools hold', () async {
        final (wallet, _) = await _orchardWallet(
          'orchard-outside',
          const ZcashProductionWalletSendService(),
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
        // is told to move it, and not to wait for confirmations. The
        // migration brings 3.7 ZEC in four notes, which cost 20000 to spend.
        await expectLater(
          wallet.prepareSend(txData: payment(369980000)),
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
        for (final zatoshis in [400000000, 370500000, 369980001]) {
          await expectLater(
            wallet.prepareSend(txData: payment(zatoshis)),
            throwsA(isA<ZcashFundsShortException>()),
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
        ZcashMoveRecord transfer(String note, int moved) => ZcashMoveRecord(
          feeZatoshis: 15000,
          expiryHeight: 69120,
          movedZatoshis: moved,
          pool: 'orchard',
          orchardNote: note,
        );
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
    nextHeight: 1,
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
    ),
    accountFingerprint: fingerprint,
  );
  return state;
}

/// Transparent coins of 50000, 30000 and 5000 from height 40, and a
/// coinbase output of 70000 from height 41, as of height 42. Or [coins] from
/// height 40.
zcash.ZcashWalletSyncState _transparentFundedState(
  String seedHex, {
  int small = 5000,
  List<int>? coins,
  int tip = 42,
}) {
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
          chainHeight: tip,
          chainTipHash: '99' * 32,
          canonicalBlockHashes: {40: '22' * 32, 41: '22' * 32, tip: '99' * 32},
          unspentOutputs: [
            if (coins != null)
              for (final (index, value) in coins.indexed) coin('c$index', value)
            else ...[
              coin('b1', 50000),
              coin('b2', 30000),
              coin('b4', small),
              coin('b3', 70000, height: 41, coinbase: true),
            ],
          ],
          observedSpends: const [],
        ),
      );
  return zcash.ZcashWalletSyncState.atBirthday(
    nextHeight: tip + 1,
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

/// Notes of [values], and [young] ones from above the anchor of a send
/// prepared at height 42, in a state of their own or in [onto].
zcash.ZcashWalletSyncState _ironwoodFundedState({
  int noteHeight = 39,
  String? tx,
  List<int> values = const [100000],
  List<int> young = const [],
  zcash.ZcashWalletSyncState? onto,
}) {
  final state =
      onto ??
      zcash.ZcashWalletSyncState.atBirthday(
        nextHeight: 1,
        network: zcash.ZcashAddressNetwork.regtest,
        accountFingerprint: 'fixture-account',
      );
  final fingerprint = state.accountFingerprint;
  final all = [...values, ...young];
  state.ironwood.apply(
    zcash.ZcashScanResult(
      scannedBlocks: 2,
      discoveredNotes: all.length,
      totalValue: all.fold(0, (sum, value) => sum + value),
      notes: [
        for (final (index, value) in all.indexed)
          zcash.ZcashScannedNote(
            // 39 is deep enough for the anchor of a send prepared at height
            // 42.
            height: index < values.length ? noteHeight : 41,
            tx: tx ?? (index < values.length ? 'aa' : 'ab') * 32,
            output: index,
            value: value,
            pool: 'ironwood',
            nullifier: index == 0
                ? 'bb' * 32
                : '${'b0' * 31}${index.toRadixString(16).padLeft(2, '0')}',
            commitmentPosition: index,
          ),
      ],
      scannedHeightRange: zcash.CompactBlockScanRange(
        start: 39,
        end: young.isEmpty ? 40 : 42,
      ),
    ),
    accountFingerprint: fingerprint,
  );
  return state;
}

Future<({_ProposalDatabase database, ZcashPreparedWalletSend prepared})>
_prepareTransparentIronwoodPayment({
  _ProposalDatabase? provider,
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
  const service = ZcashProductionWalletSendService();
  final state = _ironwoodFundedState(noteHeight: noteHeight);
  final database = provider ?? _ProposalDatabase(state);
  final prepared = await service.prepare(
    ZcashSendPreparationRequest(
      network: zcash.ZcashNetwork.regtest,
      sessionGeneration: 1,
      state: state,
      pendingSends: const [],
      database: database.call,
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
  return (database: database, prepared: prepared);
}

Future<
  ({
    _ProposalDatabase database,
    ZcashPreparedWalletSend prepared,
    zcash.ZcashWalletSyncState state,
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
  final state = _ironwoodFundedState();
  final database = _ProposalDatabase(state);
  final prepared = await const ZcashProductionWalletSendService().prepare(
    ZcashSendPreparationRequest(
      network: zcash.ZcashNetwork.regtest,
      sessionGeneration: 1,
      state: state,
      pendingSends: const [],
      database: database.call,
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
    database: database,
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
  Map<String, Object?> renamed(Map<String, Object?> store) => {
    ...store,
    if (store['account_fingerprint'] != null)
      'account_fingerprint': fingerprint,
  };
  return zcash.ZcashWalletSyncState(
    nextHeight: state.nextHeight,
    priorBlockHash: state.priorBlockHash,
    network: state.network,
    accountFingerprint: fingerprint,
    sapling: zcash.SaplingNoteStore.fromJson(renamed(state.sapling.toJson())),
    orchard: zcash.OrchardNoteStore.fromJson(renamed(state.orchard.toJson())),
    ironwood: zcash.IronwoodNoteStore.fromJson(
      renamed(state.ironwood.toJson()),
    ),
    transparent: zcash.ZcashTransparentState.fromJson(
      renamed(state.transparent.toJson()),
    ),
  );
}

// Synthetic notes in service tests never enter WalletDb. Other tests use
// the actual encrypted checkpoint, including the pending reservations.
final class _FixtureStore extends ZcashEncryptedWalletStateStore {
  final bool fixture;
  _FixtureStore({
    this.fixture = true,
    required super.path,
    required super.walletId,
    required super.network,
    required super.accountFingerprint,
    required super.secureStorage,
    super.regtestNu63ActivationHeight,
  });

  factory _FixtureStore.wrap(ZcashEncryptedWalletStateStore store) =>
      _FixtureStore(
        fixture: false,
        path: store.path,
        walletId: store.walletId,
        network: store.network,
        accountFingerprint: store.accountFingerprint,
        secureStorage: store.secureStorage,
        regtestNu63ActivationHeight: store.regtestNu63ActivationHeight,
      );

  static final snapshots = <String, ZcashPersistedWalletState>{};

  @override
  Future<ZcashPersistedWalletState?> load() async =>
      snapshots[this.path] ?? await super.load();

  @override
  Future<DatabaseDocument> invoke(DatabaseDocument request) async {
    final state = snapshots[this.path]?.syncState;
    if (state == null || request['op'] != 'next') return super.invoke(request);
    final tip = request['tip']! as int;
    return {
      'birthday': 1,
      'scanned': state.nextHeight - 1,
      'hash': state.priorBlockHash,
      if (tip >= state.nextHeight) ...{'start': state.nextHeight, 'end': tip},
    };
  }

  @override
  Future<String?> blockHash(int height) async {
    final state = snapshots[this.path]?.syncState;
    if (state == null) return super.blockHash(height);
    return height == state.nextHeight - 1 ? state.priorBlockHash : null;
  }

  @override
  Future<int?> save(
    ZcashPersistedWalletState state, {
    DatabaseDocument command = const {'op': 'write'},
  }) async {
    if (!fixture && !snapshots.containsKey(this.path)) {
      return super.save(state, command: command);
    }
    snapshots[this.path] = state;
    return null;
  }
}

Future<ZcashWallet> _wallet(
  SendClient client,
  ZcashWalletSendService service,
  String id, {
  Zcash? coin,
  ZcashDatabaseCall? database,
  SendClient? replacement,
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
  var firstClient = true;
  wallet.stateStoreOverride = _FixtureStore.wrap;
  wallet.configureAccountSessionFactory(
    (network) => ZcashAccountSession(
      network: network,
      clientFactory: (_) {
        if (!firstClient) return replacement ?? client;
        firstClient = false;
        return client;
      },
    ),
  );
  wallet.deliveryOverride = database ?? _fakeDelivery;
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
  String? spendTx,
  int? change,
  int secondNote = 500000,
}) {
  const fingerprint = 'fixture-account';
  final state = zcash.ZcashWalletSyncState.atBirthday(
    nextHeight: 1,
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
            tx: spendTx ?? 'b5' * 32,
            pool: 'orchard',
            nullifier: 'b100' * 16,
            index: 0,
          ),
        ],
        scannedHeightRange: const zcash.CompactBlockScanRange(
          start: 22,
          end: 38,
        ),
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
  Stream<bool>? wifi,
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
  await _FixtureStore(
    path: path.join(root.path, 'zcash', '$walletId.db'),
    walletId: walletId,
    network: zcash.ZcashAddressNetwork.regtest.name,
    regtestNu63ActivationHeight: 30,
    accountFingerprint: metadata.fingerprint,
    secureStorage: secrets,
  ).save(
    ZcashPersistedWalletState(
      syncState: _withAccountFingerprint(
        zcash.ZcashWalletSyncState(
          nextHeight: 43,
          priorBlockHash: client is _CountingSendClient ? '42' * 32 : null,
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
    path: path.join(root.path, 'zcash', '$walletId.db'),
    walletId: walletId,
    network: zcash.ZcashAddressNetwork.regtest.name,
    regtestNu63ActivationHeight: 30,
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
  wallet.stateStoreOverride = _FixtureStore.wrap;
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
  if (wifi != null) wallet.configureWifi(() async => true, changes: wifi);
  wallet.deliveryOverride = _fakeDelivery;
  wallet.configureSendService(service);
  // The stored state is read without the node.
  await wallet.init();
  return (wallet, store);
}

/// These services intentionally return synthetic transactions. The actual
/// native delivery path is exercised by the private-chain integration tests.
Future<Map<String, Object?>> _fakeDelivery(
  Map<String, Object?> request,
) async => switch (request['action']) {
  'begin' => {
    'initial': request['retry'] == false,
    'attempt': 'test',
    'hex':
        request['hex'] ?? (request['txid'] == '77' * 32 ? '00ff20' : 'ff' * 20),
  },
  'status' => {'delivery_status': 'unknown'},
  null => {'sends': <Object?>[]},
  _ => {},
};

/// The account of the wallets that [_wallet] makes, on mainnet.
String _mainnetFingerprint() => zcash
    .deriveNativeAccountMetadata(
      seedHex: zcash
          .nativeMnemonicToSeed(
            'abandon abandon abandon abandon abandon abandon abandon abandon '
            'abandon abandon abandon about',
          )
          .seedHex,
      network: zcash.ZcashNetwork.mainnet,
    )
    .fingerprint;

/// What the database answers for sends of the wallet that pay an address once
/// for each of the [memos] of a transaction, null for none.
Map<String, Object?> _sendsWithMemos(Map<String, List<String?>> memos) => {
  'sends': [
    for (final MapEntry(key: txid, value: memos) in memos.entries)
      {
        'txid': txid,
        'accepted': true,
        'fee': 10000,
        'expiry': 200,
        'created': 30,
        'source': 'ironwood',
        'nullifiers': [txid],
        'payments': [
          for (final memo in memos)
            {
              'address': 'u1destination',
              'pool': 'ironwood',
              'amount': 1000000,
              'memo': memo == null ? null : _memoHex(memo),
            },
        ],
      },
  ],
};

typedef _Submittable = ({
  _ProposalDatabase database,
  ZcashPreparedWalletSend prepared,
});

Future<_Submittable> _prepareBatch() async {
  final batch = await _prepareMultiIronwoodPayment();
  return (database: batch.database, prepared: batch.prepared);
}

/// Prepares another payment from the notes of [fixture] that its sends leave.
Future<void> _prepareAgain(_Submittable fixture) =>
    const ZcashProductionWalletSendService().prepare(
      ZcashSendPreparationRequest(
        network: zcash.ZcashNetwork.regtest,
        sessionGeneration: 1,
        state: fixture.database.state,
        pendingSends: fixture.database.sends,
        database: fixture.database.call,
        seedHex: zcash
            .nativeMnemonicToSeed(
              'abandon abandon abandon abandon abandon abandon abandon '
              'abandon abandon abandon abandon about',
            )
            .seedHex,
        payments: [
          ZcashSendPayment(
            recipient: fixture.prepared.encodedRecipient,
            amountZatoshis: 40000,
          ),
        ],
        targetHeight: 44,
        expiryHeight: 84,
        resolveSaplingProvingParameters: () =>
            throw StateError('no Sapling output'),
        regtestNu63ActivationHeight: 40,
      ),
    );

final _refusedForNotes = throwsA(
  isA<zcash.IronwoodSelectionException>().having(
    (error) => error.refusal,
    'refusal',
    zcash.IronwoodSelectionRefusal.insufficientFunds,
  ),
);

/// Submits the payment of [fixture] as the wallet does, to a node that answers
/// with [error], or takes it without one. When [recordFails], the database
/// cannot record the submission before it.
Future<void> _submit(
  _Submittable fixture, {
  Object? error,
  bool retry = false,
  bool recordFails = false,
  int chainHeight = 43,
  void Function()? onSubmit,
}) => const ZcashProductionWalletSendService().broadcast(
  prepared: fixture.prepared,
  chainHeight: chainHeight,
  submit: (_) => submitZcashDelivery(
    invoke: (request) => recordFails && request['action'] == 'begin'
        ? throw StateError('disk full')
        : fixture.database(request),
    txid: fixture.prepared.txid,
    token: fixture.prepared.token,
    retry: retry,
    checkNetwork: () => null,
    check: () {},
    submit: (_) async {
      onSubmit?.call();
      if (error != null) throw error;
      return const ZcashSubmissionAcknowledgement(
        errorCode: 0,
        errorMessage: '',
      );
    },
  ),
);
