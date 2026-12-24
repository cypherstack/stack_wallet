import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mimblewimblecoin_native/mimblewimblecoin.dart' as mwc;
import 'package:path/path.dart' as p;
import 'package:stackwallet/wl_gen/interfaces/libmwc_interface.dart';

const _message = 'the wallet library said no';

mwc.MwcException _error(int code, {Map<String, Object?>? details}) =>
    mwc.MwcException.fromJson(
      code,
      jsonEncode({'code': code, 'message': _message, 'details': details}),
    );

mwc.MwcSlate _slate(String id, {String? commit = 'commit'}) => mwc.MwcSlate(
  slateId: id,
  amount: BigInt.from(5),
  fee: BigInt.from(1),
  commitId: commit,
  slateJson: '{"id":"$id"}',
);

/// A scripted wallet that records what it was asked.
class _FakeWallet implements mwc.MwcWalletApi {
  _FakeWallet(this.walletDir, this.network);

  @override
  final String walletDir;
  @override
  final mwc.MwcNetwork network;

  final calls = <String>[];
  final sends = <({mwc.MwcSendArgs args, String? address})>[];
  final estimates = <BigInt>[];
  final networkUpdates =
      <({String nodeUrl, String? apiSecret, bool enabled})>[];
  final passwordChecks = <String>[];
  final listenerStarts = <({String? domain, int? port})>[];

  Object? error;
  Object? estimateError;
  Completer<void>? startup;
  Object? listenerError;
  bool posted = true;
  int nextListenerId = 7;
  mwc.MwcBalance? balance;
  List<mwc.MwcTxLogEntry> transactions = const [];
  mwc.MwcSlatepackInfo? decoded;
  String armored = 'BEGINSLATE_BIN. plain. ENDSLATE_BIN.';
  bool _closed = false;

  void _fail() {
    final e = error;
    if (e != null) throw e;
  }

  @override
  bool get isClosed => _closed;

  @override
  Stream<mwc.MwcWalletEvent> get events => const Stream.empty();

  @override
  Future<mwc.MwcAddressInfo> getAddress() async {
    _fail();
    return const mwc.MwcAddressInfo(
      mqsAddress: 'mwcmqs://qOwn',
      publicKey: 'qOwn',
    );
  }

  @override
  Future<mwc.MwcChainTip> getChainHeight() => throw UnimplementedError();

  @override
  Future<mwc.MwcBalance> getBalance({
    bool refreshFromNode = true,
    int minimumConfirmations = 10,
  }) async {
    calls.add('balance $refreshFromNode $minimumConfirmations');
    _fail();
    return balance!;
  }

  @override
  Future<mwc.MwcScanResult> scan({
    required int startHeight,
    required int blockCount,
  }) async {
    calls.add('scan $startHeight $blockCount');
    _fail();
    return const mwc.MwcScanResult(scannedHeight: 1500, tipHeight: 9000);
  }

  @override
  Future<void> changePassword(String oldPassword, String newPassword) =>
      throw UnimplementedError();

  @override
  Future<String> getMnemonic(String password) async {
    passwordChecks.add(password);
    if (password != 'right') throw _error(5);
    return 'words';
  }

  @override
  Future<void> updateNetwork({
    required String nodeUrl,
    required String? apiSecret,
    required bool networkEnabled,
  }) async {
    networkUpdates.add((
      nodeUrl: nodeUrl,
      apiSecret: apiSecret,
      enabled: networkEnabled,
    ));
  }

  @override
  Future<mwc.MwcFeeEstimate> estimateFee({
    required BigInt amount,
    int minimumConfirmations = 10,
    bool selectionStrategyIsAll = false,
  }) async {
    estimates.add(amount);
    final e = estimateError;
    if (e != null) {
      estimateError = null;
      throw e;
    }
    return mwc.MwcFeeEstimate(
      fee: BigInt.from(8000000),
      amount: amount,
      total: amount + BigInt.from(8000000),
    );
  }

  @override
  Future<mwc.MwcTxList> getTransactions({bool refreshFromNode = true}) async {
    calls.add('transactions $refreshFromNode');
    _fail();
    return mwc.MwcTxList(
      refreshedFromNode: refreshFromNode,
      transactions: transactions,
    );
  }

  @override
  Future<mwc.MwcSlate> initSend(mwc.MwcSendArgs args) async {
    sends.add((args: args, address: null));
    _fail();
    return _slate('init');
  }

  @override
  Future<mwc.MwcSlate> send(
    mwc.MwcSendArgs args, {
    required String address,
  }) async {
    sends.add((args: args, address: address));
    _fail();
    return _slate('sent');
  }

  @override
  Future<mwc.MwcSlate> receive(String slateJson) async {
    calls.add('receive $slateJson');
    _fail();
    return _slate('received', commit: null);
  }

  @override
  Future<mwc.MwcFinalizeResult> finalize(String slateJson) async {
    calls.add('finalize $slateJson');
    _fail();
    return mwc.MwcFinalizeResult(slate: _slate('finalized'), posted: posted);
  }

  @override
  Future<void> cancelTransaction({int? txId, String? slateId}) async {
    calls.add('cancel $txId $slateId');
    _fail();
  }

  @override
  Future<mwc.MwcSlatepack> encodeSlatepack(
    String slateJson, {
    String? recipient,
  }) async {
    calls.add('encode $slateJson $recipient');
    _fail();
    return mwc.MwcSlatepack(armored: armored, isEncrypted: recipient != null);
  }

  @override
  Future<mwc.MwcSlatepackInfo> decodeSlatepack(String armored) async {
    calls.add('decode $armored');
    _fail();
    return decoded!;
  }

  @override
  Future<mwc.MwcListenerInfo> startListener({
    String? mqsDomain,
    int? mqsPort,
  }) async {
    listenerStarts.add((domain: mqsDomain, port: mqsPort));
    await startup?.future;
    final e = listenerError;
    if (e != null) throw e;
    return mwc.MwcListenerInfo(id: nextListenerId++, walletHandle: 1);
  }

  @override
  Future<void> close() async {
    calls.add('close');
    _closed = true;
  }
}

/// A scripted backend: wallets by directory, one listener slot.
class _FakeBackend implements mwc.MwcWalletBackend {
  final wallets = <String, _FakeWallet>{};
  final created =
      <({mwc.MwcWalletConfig config, String? mnemonic, String password})>[];
  final opened = <({mwc.MwcWalletConfig config, String password})>[];
  final deleted = <String>[];
  final nodeTests =
      <({String nodeUrl, String? apiSecret, mwc.MwcNetwork network})>[];
  final withoutWallet = <String>[];
  final stops = <int>[];

  Object? createError;
  Object? deleteError;
  mwc.MwcSlatepackInfo? decoded;
  mwc.MwcListenerInfo? leftover;
  final statuses = <int, mwc.MwcListenerStatus>{};
  bool stopSucceeds = true;
  int pendingStops = 0;

  _FakeWallet wallet(String dir) => wallets[dir]!;

  @override
  Future<mwc.MwcWalletApi> create({
    required mwc.MwcWalletConfig config,
    String? mnemonic,
    required String password,
  }) async {
    created.add((config: config, mnemonic: mnemonic, password: password));
    final e = createError;
    if (e != null) throw e;
    return wallets[config.walletDir] = _FakeWallet(
      config.walletDir,
      config.network,
    );
  }

  @override
  Future<mwc.MwcWalletApi> open({
    required mwc.MwcWalletConfig config,
    required String password,
  }) async {
    opened.add((config: config, password: password));
    if (password != 'right') throw _error(5);
    return wallets[config.walletDir] ??= _FakeWallet(
      config.walletDir,
      config.network,
    );
  }

  @override
  Future<void> delete({required String walletDir}) async {
    deleted.add(walletDir);
    final e = deleteError;
    if (e != null) throw e;
  }

  @override
  Future<mwc.MwcNodeInfo> testNodeConnection({
    required String nodeUrl,
    String? apiSecret,
    required mwc.MwcNetwork network,
  }) => throw UnimplementedError();

  @override
  Future<mwc.MwcChainTip> getNodeTip({
    required String nodeUrl,
    String? apiSecret,
    required mwc.MwcNetwork network,
  }) async {
    nodeTests.add((nodeUrl: nodeUrl, apiSecret: apiSecret, network: network));
    return const mwc.MwcChainTip(height: 2500000, hash: 'tip');
  }

  @override
  Future<mwc.MwcSlatepack> encodeSlatepackWithoutWallet(
    String slateJson,
    mwc.MwcNetwork network,
  ) async {
    withoutWallet.add('encode ${network.name} $slateJson');
    return const mwc.MwcSlatepack(
      armored: 'BEGINSLATE_BIN. plain. ENDSLATE_BIN.',
      isEncrypted: false,
    );
  }

  @override
  Future<mwc.MwcSlatepackInfo> decodeSlatepackWithoutWallet(
    String armored,
    mwc.MwcNetwork network,
  ) async {
    withoutWallet.add('decode ${network.name} $armored');
    return decoded ?? (throw _error(11));
  }

  @override
  mwc.MwcListenerInfo? currentListener() => leftover;

  @override
  mwc.MwcListenerStatus listenerStatus(int listenerId) =>
      statuses[listenerId] ?? mwc.MwcListenerStatus.running;

  @override
  Future<mwc.MwcListenerStop> stopListener(int listenerId) async {
    stops.add(listenerId);
    if (pendingStops > 0) {
      pendingStops--;
      return const mwc.MwcListenerStop(stopped: false);
    }
    return mwc.MwcListenerStop(stopped: stopSucceeds);
  }

  @override
  mwc.MwcAddressValidation validateAddressSync(
    String address,
    mwc.MwcNetwork network,
  ) {
    if (address.startsWith('http')) {
      return mwc.MwcAddressValidation(
        kind: mwc.MwcAddressKind.http,
        address: address,
      );
    }
    if (!address.contains('q')) throw _error(21);
    return mwc.MwcAddressValidation(
      kind: mwc.MwcAddressKind.mwcmqs,
      address: address,
      publicKey: address,
    );
  }

  @override
  Future<mwc.MwcAddressValidation> validateAddress(
    String address,
    mwc.MwcNetwork network,
  ) => throw UnimplementedError();

  @override
  Future<String> generateMnemonic({int wordCount = 24}) =>
      throw UnimplementedError();

  @override
  Future<mwc.MwcMnemonicValidation> validateMnemonic(String mnemonic) =>
      throw UnimplementedError();
}

const _relay = '{"mwcmqs_domain":"mqs.mwc.mw","mwcmqs_port":443}';

void main() {
  late _FakeBackend backend;
  late Directory temp;

  /// The configuration JSON the wallet class stores for a wallet.
  String config(String name, {String chain = 'mainnet'}) => jsonEncode({
    'wallet_dir': p.join(temp.path, name),
    'check_node_api_http_addr': 'https://node.example:443',
    'chain': chain,
    'account': 'default',
  });

  String dir(String name) => p.join(temp.path, name);

  Future<String> open(String name) =>
      libMwc.openWallet(config: config(name), password: 'right');

  /// Lets a fire and forget listener call finish.
  Future<void> settle() => pumpEventQueue();

  setUp(() {
    backend = _FakeBackend();
    libMwcBackend = backend;
    temp = Directory.systemTemp.createTempSync('libmwc interface ');
  });

  tearDown(() => temp.deleteSync(recursive: true));

  group('wallets', () {
    test('a wallet opens with the stored configuration', () async {
      Directory(dir('a')).createSync();
      File(p.join(dir('a'), '.api_secret')).writeAsStringSync('secret\nmore');

      final handle = await open('a');

      final call = backend.opened.single;
      expect(call.password, 'right');
      expect(call.config.walletDir, dir('a'));
      expect(call.config.network, mwc.MwcNetwork.mainnet);
      expect(call.config.nodeUrl, 'https://node.example:443');
      expect(call.config.nodeApiSecret, 'secret');
      expect(call.config.networkEnabled, isTrue);
      expect(
        await libMwc.getAddressInfo(wallet: handle, index: 0),
        'mwcmqs://qOwn',
      );
    });

    test('a wallet without an .api_secret file sends no secret', () async {
      await open('a');
      expect(backend.opened.single.config.nodeApiSecret, isNull);
    });

    test(
      'the chain names of flutter_libmwc are read as it read them',
      () async {
        for (final (name, network) in [
          ('mainnet', mwc.MwcNetwork.mainnet),
          ('floonet', mwc.MwcNetwork.floonet),
          ('usertesting', mwc.MwcNetwork.userTesting),
          ('automatedtesting', mwc.MwcNetwork.automatedTesting),
          ('anything else', mwc.MwcNetwork.floonet),
        ]) {
          await libMwc.openWallet(
            config: config(name, chain: name),
            password: 'right',
          );
          expect(backend.opened.last.config.network, network, reason: name);
        }
      },
    );

    test('opening an open wallet again checks the password and keeps the '
        'handle', () async {
      final first = await open('a');
      final second = await open('a');

      expect(second, first);
      expect(backend.opened, hasLength(1));
      final wallet = backend.wallet(dir('a'));
      expect(wallet.passwordChecks, ['right']);
      expect(wallet.networkUpdates.single, (
        nodeUrl: 'https://node.example:443',
        apiSecret: null,
        enabled: true,
      ));

      await expectLater(
        libMwc.openWallet(config: config('a'), password: 'wrong'),
        throwsA(isA<mwc.MwcInvalidPasswordException>()),
      );
    });

    test('reopening switches between offline and a corrected node', () async {
      final broken = config('a')
          .replaceFirst('https://node.example:443', '//:3413/host');
      final handle = await libMwc.openWallet(config: broken, password: 'right');
      expect(backend.opened.single.config.networkEnabled, isFalse);
      expect(await open('a'), handle);
      final wallet = backend.wallet(dir('a'));
      expect(wallet.networkUpdates.single.enabled, isTrue);
      expect(wallet.networkUpdates.single.nodeUrl, 'https://node.example:443');
      expect(
        await libMwc.openWallet(config: broken, password: 'right'),
        handle,
      );
      expect(wallet.networkUpdates.last.enabled, isFalse);
    });

    test('a wrong password does not open a wallet', () async {
      await expectLater(
        libMwc.openWallet(config: config('a'), password: 'wrong'),
        throwsA(isA<mwc.MwcInvalidPasswordException>()),
      );
      await expectLater(
        libMwc.getAddressInfo(wallet: p.canonicalize(dir('a')), index: 0),
        throwsA(contains('WALLET_IS_NOT_OPEN')),
      );
    });

    test('a new wallet is created from the phrase and left closed', () async {
      final result = await libMwc.initializeNewWallet(
        config: config('a'),
        mnemonic: 'twelve words',
        password: 'right',
        name: 'a',
      );

      expect(result, '');
      final call = backend.created.single;
      expect(call.mnemonic, 'twelve words');
      expect(call.password, 'right');
      expect(call.config.walletDir, dir('a'));
      expect(backend.wallet(dir('a')).calls, ['close']);
    });

    test('a wallet that cannot be created throws', () async {
      backend.createError = _error(6);
      await expectLater(
        libMwc.initializeNewWallet(
          config: config('a'),
          mnemonic: 'twelve words',
          password: 'right',
          name: 'a',
        ),
        throwsA('Error creating new wallet : Exception: Error $_message'),
      );
    });

    test('a wallet is recovered from the phrase and left closed', () async {
      await libMwc.recoverWallet(
        config: config('a'),
        password: 'right',
        mnemonic: 'twelve words',
        name: 'a',
      );

      expect(backend.created.single.mnemonic, 'twelve words');
      expect(backend.wallet(dir('a')).calls, ['close']);

      backend.createError = _error(6);
      await expectLater(
        libMwc.recoverWallet(
          config: config('b'),
          password: 'right',
          mnemonic: 'twelve words',
          name: 'b',
        ),
        throwsA('Exception: Error $_message'),
      );
    });

    test(
      'deleting closes the wallet and removes its whole directory',
      () async {
        Directory(dir('a')).createSync();
        File(p.join(dir('a'), 'mwc-wallet.log')).writeAsStringSync('log');
        final handle = await open('a');
        libMwc.startMwcMqsListener(wallet: handle, mwcmqsConfig: _relay);
        await settle();

        expect(
          await libMwc.deleteWallet(wallet: '', config: config('a')),
          'deleted',
        );

        expect(backend.stops, [7]);
        expect(backend.wallet(dir('a')).calls, ['close']);
        expect(backend.deleted, [dir('a')]);
        expect(Directory(dir('a')).existsSync(), isFalse);
        await expectLater(
          libMwc.getAddressInfo(wallet: handle, index: 0),
          throwsA(contains('WALLET_IS_NOT_OPEN')),
        );
      },
    );

    test('deletion waits for the listener to release the wallet', () async {
      final a = await open('a');
      libMwc.startMwcMqsListener(wallet: a, mwcmqsConfig: _relay);
      await settle();
      backend.pendingStops = 1;
      expect(
        await libMwc.deleteWallet(wallet: a, config: config('a')),
        'deleted',
      );
      expect(backend.stops, [7, 7]);
      expect(backend.wallet(dir('a')).isClosed, isTrue);
      expect(backend.deleted, [dir('a')]);
    });

    test(
      'a listener that cannot stop leaves the wallet open for retry',
      () async {
        Directory(dir('a')).createSync();
        final a = await open('a');
        libMwc.startMwcMqsListener(wallet: a, mwcmqsConfig: _relay);
        await settle();
        backend.stopSucceeds = false;
        expect(
          await libMwc.deleteWallet(wallet: a, config: config('a')),
          contains('directory is in use'),
        );
        expect(backend.wallet(dir('a')).isClosed, isFalse);
        expect(backend.deleted, isEmpty);
        expect(Directory(dir('a')).existsSync(), isTrue);
        backend.stopSucceeds = true;
        expect(
          await libMwc.deleteWallet(wallet: a, config: config('a')),
          'deleted',
        );
        expect(backend.deleted, [dir('a')]);
      },
    );

    test('a wallet that was never opened is deleted too', () async {
      Directory(dir('a')).createSync();
      expect(
        await libMwc.deleteWallet(wallet: '', config: config('a')),
        'deleted',
      );
      expect(backend.deleted, [dir('a')]);
      expect(Directory(dir('a')).existsSync(), isFalse);
    });

    test(
      'a failed delete is reported as text and keeps the directory',
      () async {
        Directory(dir('a')).createSync();
        backend.deleteError = _error(18);

        expect(
          await libMwc.deleteWallet(wallet: '', config: config('a')),
          'Error deleting wallet from _delete_wallet in rust_delete_wallet '
          '$_message',
        );
        expect(Directory(dir('a')).existsSync(), isTrue);
      },
    );

    test('the chain height comes from the configuration\'s node', () async {
      Directory(dir('a')).createSync();
      File(p.join(dir('a'), '.api_secret')).writeAsStringSync('secret');

      expect(await libMwc.getChainHeight(config: config('a')), 2500000);
      expect(backend.nodeTests.single, (
        nodeUrl: 'https://node.example:443',
        apiSecret: 'secret',
        network: mwc.MwcNetwork.mainnet,
      ));
    });

    test('a scan returns the height it reached', () async {
      final handle = await open('a');
      expect(
        await libMwc.scanOutputs(
          wallet: handle,
          startHeight: 1000,
          numberOfBlocks: 500,
        ),
        1500,
      );
      expect(backend.wallet(dir('a')).calls, ['scan 1000 500']);

      backend.wallet(dir('a')).error = _error(9);
      await expectLater(
        libMwc.scanOutputs(wallet: handle, startHeight: 1, numberOfBlocks: 1),
        throwsA('Libmwc.scanOutputs failed: Exception: Error $_message'),
      );
    });
  });

  group('balances and transactions', () {
    test('balances are MWC in floating point, and pending is the amount '
        'awaiting finalization', () async {
      final handle = await open('a');
      backend.wallet(dir('a')).balance = mwc.MwcBalance(
        lastConfirmedHeight: 93,
        minimumConfirmations: 3,
        total: BigInt.from(5000000000),
        amountAwaitingFinalization: BigInt.from(1734000000),
        amountAwaitingConfirmation: BigInt.from(1),
        amountImmature: BigInt.zero,
        amountCurrentlySpendable: BigInt.from(4999999999),
        amountLocked: BigInt.from(1992000000),
        amountReverted: BigInt.zero,
        refreshedFromNode: false,
      );

      final balances = await libMwc.getWalletBalances(
        wallet: handle,
        refreshFromNode: 0,
        minimumConfirmations: 3,
      );

      expect(balances, (
        spendable: 4.999999999,
        pending: 1.734,
        total: 5.0,
        awaitingFinalization: 1.734,
      ));
      await libMwc.getWalletBalances(
        wallet: handle,
        refreshFromNode: 1,
        minimumConfirmations: 10,
      );
      expect(backend.wallet(dir('a')).calls, [
        'balance false 3',
        'balance true 10',
      ]);

      backend.wallet(dir('a')).error = _error(17);
      await expectLater(
        libMwc.getWalletBalances(
          wallet: handle,
          refreshFromNode: 0,
          minimumConfirmations: 3,
        ),
        throwsA('Error getting wallet info : Exception: Error $_message'),
      );
    });

    test('a log entry reads as flutter_libmwc gave it', () async {
      final handle = await open('a');
      final created = DateTime.utc(2026, 12, 23, 21, 4, 36, 918, 351);
      final confirmed = DateTime.utc(2026, 12, 23, 21, 5, 25);
      backend.wallet(dir('a')).transactions = [
        mwc.MwcTxLogEntry(
          id: 2,
          parentKeyId: '0200000000000000000000000000000000',
          slateId: 'f6064896-9734-4050-b1ee-d6d3a37b06eb',
          type: mwc.MwcTxType.txSent,
          address: null,
          creationTime: created,
          confirmationTime: confirmed,
          confirmed: true,
          outputHeight: 80,
          numInputs: 1,
          numOutputs: 1,
          amountCredited: BigInt.from(1992000000),
          amountDebited: BigInt.from(3000000000),
          fee: BigInt.from(8000000),
          ttlCutoffHeight: 1520,
          messages: const [
            mwc.MwcTxMessage(
              id: '0',
              publicKey: 'key',
              message: 'a note',
              messageSig: 'sig',
            ),
          ],
          storedTx: 'f6064896.mwctx',
          kernelExcess: '0864',
          kernelLookupMinHeight: 78,
          revertedAfterSecs: null,
        ),
        mwc.MwcTxLogEntry(
          id: 3,
          parentKeyId: '0200000000000000000000000000000000',
          slateId: null,
          type: mwc.MwcTxType.txReceivedCancelled,
          address: null,
          creationTime: created,
          confirmationTime: null,
          confirmed: false,
          outputHeight: 0,
          numInputs: 0,
          numOutputs: 1,
          amountCredited: BigInt.from(7),
          amountDebited: BigInt.zero,
          fee: null,
          ttlCutoffHeight: null,
          messages: null,
          storedTx: null,
          kernelExcess: null,
          kernelLookupMinHeight: null,
          revertedAfterSecs: null,
        ),
      ];

      final txs = await libMwc.getTransactions(
        wallet: handle,
        refreshFromNode: 0,
      );

      expect(backend.wallet(dir('a')).calls, ['transactions false']);
      final sent = txs[0];
      expect(sent.parentKeyId, '0200000000000000000000000000000000');
      expect(sent.id, 2);
      expect(sent.txSlateId, 'f6064896-9734-4050-b1ee-d6d3a37b06eb');
      expect(DateTime.parse(sent.creationTs), created);
      expect(DateTime.parse(sent.confirmationTs), confirmed);
      expect(sent.confirmed, isTrue);
      expect(sent.numInputs, 1);
      expect(sent.numOutputs, 1);
      expect(sent.amountCredited, '1992000000');
      expect(sent.amountDebited, '3000000000');
      expect(sent.fee, '8000000');
      expect(sent.ttlCutoffHeight, '1520');
      expect(sent.storedTx, 'f6064896.mwctx');
      expect(sent.kernelExcess, '0864');
      expect(sent.kernelLookupMinHeight, 78);
      expect(sent.paymentProof, isNull);
      final message = sent.messages!.single;
      expect(
        (message.id, message.publicKey, message.message, message.messageSig),
        ('0', 'key', 'a note', 'sig'),
      );
      expect(libMwc.txTypeIsReceived(sent.txType), isFalse);
      expect(libMwc.txTypeIsSentCancelled(sent.txType), isFalse);

      // Missing values read "null", as they did.
      final cancelled = txs[1];
      expect(cancelled.txSlateId, isNull);
      expect(cancelled.confirmationTs, 'null');
      expect(cancelled.fee, 'null');
      expect(cancelled.ttlCutoffHeight, 'null');
      expect(cancelled.storedTx, 'null');
      expect(cancelled.kernelExcess, 'null');
      expect(cancelled.kernelLookupMinHeight, isNull);
      expect(cancelled.messages, isNull);
      expect(libMwc.txTypeIsReceiveCancelled(cancelled.txType), isTrue);
      expect(libMwc.txTypeIsReceived(cancelled.txType), isFalse);

      await libMwc.getTransactions(wallet: handle, refreshFromNode: 1);
      expect(backend.wallet(dir('a')).calls.last, 'transactions true');

      backend.wallet(dir('a')).error = _error(17);
      await expectLater(
        libMwc.getTransactions(wallet: handle, refreshFromNode: 0),
        throwsA(
          'Error getting mwc transactions : Exception: Error getting mwc '
          'transactions Error $_message',
        ),
      );
    });

    test('the three type checks tell the types apart', () {
      expect(libMwc.txTypeIsReceived(mwc.MwcTxType.txReceived), isTrue);
      expect(
        libMwc.txTypeIsReceiveCancelled(mwc.MwcTxType.txReceivedCancelled),
        isTrue,
      );
      expect(
        libMwc.txTypeIsSentCancelled(mwc.MwcTxType.txSentCancelled),
        isTrue,
      );
      expect(libMwc.txTypeIsReceived(mwc.MwcTxType.txSent), isFalse);
      expect(libMwc.txTypeIsSentCancelled(mwc.MwcTxType.txSent), isFalse);
    });
  });

  group('sending', () {
    test('a slate is started with the arguments given', () async {
      final handle = await open('a');

      final json = await libMwc.txInit(
        wallet: handle,
        amount: 250000000,
        minimumConfirmations: 3,
        message: 'a note',
      );

      expect(json, '{"id":"init"}');
      final call = backend.wallet(dir('a')).sends.single;
      expect(call.address, isNull);
      expect(call.args.amount, BigInt.from(250000000));
      expect(call.args.minimumConfirmations, 3);
      expect(call.args.selectionStrategyIsAll, isFalse);
      expect(call.args.message, 'a note');

      // An empty note is no note.
      await libMwc.txInit(wallet: handle, amount: 1);
      expect(backend.wallet(dir('a')).sends.last.args.message, isNull);
      expect(backend.wallet(dir('a')).sends.last.args.minimumConfirmations, 1);

      backend.wallet(dir('a')).error = _error(10);
      await expectLater(
        libMwc.txInit(wallet: handle, amount: 1),
        throwsA(
          isA<Exception>().having(
            (e) => '$e',
            'text',
            'Exception: Error initializing slate: Error: $_message',
          ),
        ),
      );
    });

    test(
      'a send over HTTP and one over MWCMQS return the slate\'s ids',
      () async {
        final handle = await open('a');
        final wallet = backend.wallet(dir('a'));

        expect(
          await libMwc.txHttpSend(
            wallet: handle,
            selectionStrategyIsAll: 0,
            minimumConfirmations: 3,
            message: '',
            amount: 100,
            address: 'https://peer.example',
          ),
          (commitId: 'commit', slateId: 'sent'),
        );
        expect(wallet.sends.last.address, 'https://peer.example');
        expect(wallet.sends.last.args.message, isNull);
        expect(wallet.sends.last.args.selectionStrategyIsAll, isFalse);

        expect(
          await libMwc.createTransaction(
            wallet: handle,
            amount: 200,
            address: 'mwcmqs://qPeer',
            secretKeyIndex: 0,
            mwcmqsConfig: _relay,
            minimumConfirmations: 3,
            note: 'thanks',
          ),
          (commitId: 'commit', slateId: 'sent'),
        );
        expect(wallet.sends.last.address, 'mwcmqs://qPeer');
        expect(wallet.sends.last.args.amount, BigInt.from(200));
        expect(wallet.sends.last.args.message, 'thanks');

        wallet.error = _error(19);
        await expectLater(
          libMwc.txHttpSend(
            wallet: handle,
            selectionStrategyIsAll: 0,
            minimumConfirmations: 3,
            message: '',
            amount: 100,
            address: 'https://peer.example',
          ),
          throwsA(
            'Error sending tx HTTP : Exception: Error creating transaction '
            'Error $_message',
          ),
        );
        await expectLater(
          libMwc.createTransaction(
            wallet: handle,
            amount: 200,
            address: 'mwcmqs://qPeer',
            secretKeyIndex: 0,
            mwcmqsConfig: _relay,
            minimumConfirmations: 3,
            note: '',
          ),
          throwsA(
            'Error creating mwc transaction : Exception: Error creating '
            'transaction Error $_message',
          ),
        );
      },
    );

    test('receiving returns the answer slate', () async {
      final handle = await open('a');

      expect(
        await libMwc.txReceiveDetailed(wallet: handle, slateJson: '{"s":1}'),
        (commitId: '', slateId: 'received', slateJson: '{"id":"received"}'),
      );
      expect(backend.wallet(dir('a')).calls, ['receive {"s":1}']);

      backend.wallet(dir('a')).error = _error(11);
      await expectLater(
        libMwc.txReceiveDetailed(wallet: handle, slateJson: '{}'),
        throwsA(
          'Error receiving transaction: Exception: Error receiving '
          'transaction Error $_message',
        ),
      );
    });

    test('finalizing returns the ids, also when the node did not take the '
        'transaction', () async {
      final handle = await open('a');
      backend.wallet(dir('a')).posted = false;

      expect(await libMwc.txFinalize(wallet: handle, slateJson: '{"s":2}'), (
        commitId: 'commit',
        slateId: 'finalized',
      ));

      backend.wallet(dir('a')).error = _error(12);
      await expectLater(
        libMwc.txFinalize(wallet: handle, slateJson: '{}'),
        throwsA(
          'Error finalizing transaction: Exception: Error finalizing '
          'transaction Error $_message',
        ),
      );
    });

    test(
      'cancelling answers with an empty string, or the error as text',
      () async {
        final handle = await open('a');

        expect(
          await libMwc.cancelTransaction(
            wallet: handle,
            transactionId: 'slate',
          ),
          '',
        );
        expect(backend.wallet(dir('a')).calls, ['cancel null slate']);

        backend.wallet(dir('a')).error = _error(13);
        expect(
          await libMwc.cancelTransaction(
            wallet: handle,
            transactionId: 'slate',
          ),
          'Error $_message',
        );
      },
    );

    test('a fee is estimated, and for the whole balance on the amount less '
        'the fee', () async {
      final handle = await open('a');
      final wallet = backend.wallet(dir('a'));

      expect(
        await libMwc.getTransactionFees(
          wallet: handle,
          amount: 1000000000,
          minimumConfirmations: 3,
          available: 5000000000,
        ),
        (fee: 8000000, strategyUseAll: false, total: 1008000000),
      );

      wallet.estimates.clear();
      wallet.estimateError = _error(
        10,
        details: {'required': 5008000000, 'available': 5000000000},
      );
      expect(
        (await libMwc.getTransactionFees(
          wallet: handle,
          amount: 5000000000,
          minimumConfirmations: 3,
          available: 5000000000,
        )).fee,
        8000000,
      );
      expect(wallet.estimates, [
        BigInt.from(5000000000),
        BigInt.from(4992000000),
      ]);

      // Short of funds for a part of the balance is an error.
      wallet.estimateError = _error(
        10,
        details: {'required': 5008000000, 'available': 5000000000},
      );
      await expectLater(
        libMwc.getTransactionFees(
          wallet: handle,
          amount: 5000000001,
          minimumConfirmations: 3,
          available: 5000000000,
        ),
        throwsA('Exception: Error $_message'),
      );
    });
  });

  group('slatepacks', () {
    const slate = '{"id":"s"}';

    test(
      'a slatepack is encoded by the wallet, for a recipient or plain',
      () async {
        final handle = await open('a');
        final wallet = backend.wallet(dir('a'));

        final plain = await libMwc.encodeSlatepack(
          slateJson: slate,
          wallet: handle,
        );
        expect(plain, (
          slatepack: 'BEGINSLATE_BIN. plain. ENDSLATE_BIN.',
          wasEncrypted: false,
          recipientAddress: null,
        ));
        expect(wallet.calls.last, 'encode $slate null');

        wallet.armored = 'BEGINSLATEPACK. ${'a' * 70} bcd. ENDSLATEPACK.';
        final encrypted = await libMwc.encodeSlatepack(
          slateJson: slate,
          recipientAddress: 'peerkey',
          encrypt: true,
          wallet: handle,
        );
        expect(wallet.calls.last, 'encode $slate peerkey');
        expect(encrypted.wasEncrypted, isTrue);
        expect(encrypted.recipientAddress, 'peerkey');
        // The armor is laid out in lines of 60, as flutter_libmwc laid it out.
        expect(
          encrypted.slatepack,
          'BEGINSLATEPACK.\n${'a' * 60}\n${'a' * 10}bcd.\nENDSLATEPACK.',
        );
      },
    );

    test(
      'a pair of transactions and slate is unwrapped to its slate',
      () async {
        final handle = await open('a');
        await libMwc.encodeSlatepack(
          slateJson: jsonEncode(['[]', slate]),
          wallet: handle,
        );
        expect(backend.wallet(dir('a')).calls.last, 'encode $slate null');
      },
    );

    test('without a wallet only a plain slatepack is encoded', () async {
      await libMwc.encodeSlatepack(slateJson: slate);
      expect(backend.withoutWallet, ['encode mainnet $slate']);

      await expectLater(
        libMwc.encodeSlatepack(slateJson: slate, recipientAddress: 'peerkey'),
        throwsA(
          allOf(
            startsWith('Error encoding slatepack: Exception: '),
            contains('Sender secret key is required'),
          ),
        ),
      );
    });

    test('an encoding error keeps its wording', () async {
      final handle = await open('a');
      backend.wallet(dir('a')).error = _error(11);
      await expectLater(
        libMwc.encodeSlatepack(slateJson: slate, wallet: handle),
        throwsA(
          'Error encoding slatepack: Exception: Error encoding slatepack: '
          'Error: $_message',
        ),
      );
    });

    test('a slatepack is decoded with and without a wallet', () async {
      final handle = await open('a');
      final info = mwc.MwcSlatepackInfo(
        slateId: 's',
        amount: BigInt.one,
        fee: BigInt.one,
        content: mwc.MwcSlatepackContent.sendInitial,
        sender: 'senderkey',
        recipient: 'ownkey',
        isEncrypted: true,
        slateJson: slate,
      );
      backend.wallet(dir('a')).decoded = info;

      expect(
        await libMwc.decodeSlatepackWithWallet(
          wallet: handle,
          slatepack: 'armor',
        ),
        (
          slateJson: slate,
          wasEncrypted: true,
          senderAddress: 'senderkey',
          recipientAddress: 'ownkey',
        ),
      );

      backend.decoded = mwc.MwcSlatepackInfo(
        slateId: 's',
        amount: BigInt.one,
        fee: BigInt.one,
        content: mwc.MwcSlatepackContent.sendInitial,
        sender: null,
        recipient: null,
        isEncrypted: false,
        slateJson: slate,
      );
      expect(await libMwc.decodeSlatepack(slatepack: 'armor'), (
        slateJson: slate,
        wasEncrypted: false,
        senderAddress: null,
        recipientAddress: null,
      ));
      expect(backend.withoutWallet, ['decode mainnet armor']);

      // What the wallet cannot decode is tried without it.
      backend.wallet(dir('a')).error = _error(11);
      expect(
        (await libMwc.decodeSlatepackWithWallet(
          wallet: handle,
          slatepack: 'armor',
        )).wasEncrypted,
        isFalse,
      );
    });

    test('text the library cannot decode is read as flutter_libmwc\'s local '
        'armor, or refused', () async {
      // "{}" in Base58 is "AQ4".
      expect(
        await libMwc.decodeSlatepack(
          slatepack: 'BEGINSLATEPACK. AQ4 ENDSLATEPACK.',
        ),
        (
          slateJson: '{}',
          wasEncrypted: false,
          senderAddress: null,
          recipientAddress: null,
        ),
      );

      await expectLater(
        libMwc.decodeSlatepack(slatepack: 'BEGINSLATE_BIN. x. ENDSLATE_BIN.'),
        throwsA('Error decoding slatepack: Exception: Invalid slatepack armor'),
      );
      await expectLater(
        libMwc.decodeSlatepack(slatepack: 'BEGINSLATEPACK. a b. ENDSLATEPACK.'),
        throwsA('Error decoding slatepack: Exception: Invalid Base58 input'),
      );
    });
  });

  group('addresses', () {
    test('only an MWCMQS address, exactly as typed, is a send address', () {
      expect(libMwc.validateSendAddress(address: 'mwcmqs://qPeer'), isTrue);
      expect(libMwc.validateSendAddress(address: ' mwcmqs://qPeer'), isFalse);
      expect(
        libMwc.validateSendAddress(address: 'https://peer.example'),
        isFalse,
      );
      expect(libMwc.validateSendAddress(address: 'nonsense'), isFalse);
    });
  });

  group('the MWCMQS listener', () {
    test('a stop during listener startup waits for that start', () async {
      final handle = await open('a');
      final wallet = backend.wallet(dir('a'));
      final startup = Completer<void>();
      wallet.startup = startup;
      libMwc.startMwcMqsListener(wallet: handle, mwcmqsConfig: _relay);
      await settle();
      expect(wallet.listenerStarts, hasLength(1));
      libMwc.stopMwcMqsListener();
      startup.complete();
      await settle();
      expect(backend.stops, [7]);
    });

    test('a start uses the relay of the configuration', () async {
      final handle = await open('a');
      libMwc.startMwcMqsListener(wallet: handle, mwcmqsConfig: _relay);
      await settle();

      expect(backend.wallet(dir('a')).listenerStarts.single, (
        domain: 'mqs.mwc.mw',
        port: 443,
      ));
    });

    test(
      'a running listener is kept, for the same and for another wallet',
      () async {
        final a = await open('a');
        final b = await open('b');
        libMwc.startMwcMqsListener(wallet: a, mwcmqsConfig: _relay);
        await settle();

        libMwc.startMwcMqsListener(wallet: a, mwcmqsConfig: _relay);
        libMwc.startMwcMqsListener(wallet: b, mwcmqsConfig: _relay);
        await settle();

        expect(backend.wallet(dir('a')).listenerStarts, hasLength(1));
        expect(backend.wallet(dir('b')).listenerStarts, isEmpty);
        expect(backend.stops, isEmpty);
      },
    );

    test('a listener that has ended is replaced', () async {
      final a = await open('a');
      final b = await open('b');
      libMwc.startMwcMqsListener(wallet: a, mwcmqsConfig: _relay);
      await settle();
      backend.statuses[7] = mwc.MwcListenerStatus.exited;

      libMwc.startMwcMqsListener(wallet: b, mwcmqsConfig: _relay);
      await settle();

      expect(backend.stops, [7]);
      expect(backend.wallet(dir('b')).listenerStarts, hasLength(1));
    });

    test('a listener no wallet here started is replaced, and a stop leaves '
        'it alone', () async {
      backend.leftover = const mwc.MwcListenerInfo(id: 3, walletHandle: 9);
      final a = await open('a');

      libMwc.stopMwcMqsListener();
      await settle();
      expect(backend.stops, isEmpty);

      libMwc.startMwcMqsListener(wallet: a, mwcmqsConfig: _relay);
      await settle();
      expect(backend.stops, [3]);
      expect(backend.wallet(dir('a')).listenerStarts, hasLength(1));
    });

    test(
      'nothing starts while the previous listener is still stopping',
      () async {
        final a = await open('a');
        final b = await open('b');
        libMwc.startMwcMqsListener(wallet: a, mwcmqsConfig: _relay);
        await settle();
        backend.statuses[7] = mwc.MwcListenerStatus.stopping;
        backend.stopSucceeds = false;

        libMwc.startMwcMqsListener(wallet: b, mwcmqsConfig: _relay);
        await settle();
        expect(backend.wallet(dir('b')).listenerStarts, isEmpty);

        // Once it has stopped, the next start goes through.
        backend.stopSucceeds = true;
        libMwc.startMwcMqsListener(wallet: b, mwcmqsConfig: _relay);
        await settle();
        expect(backend.stops, [7, 7]);
        expect(backend.wallet(dir('b')).listenerStarts, hasLength(1));
      },
    );

    test('a stop stops the listener a wallet here started', () async {
      final a = await open('a');
      libMwc.stopMwcMqsListener();
      await settle();
      expect(backend.stops, isEmpty);

      libMwc.startMwcMqsListener(wallet: a, mwcmqsConfig: _relay);
      await settle();
      libMwc.stopMwcMqsListener();
      await settle();
      expect(backend.stops, [7]);

      // Stopped, so a second stop has nothing to do and a start starts anew.
      libMwc.stopMwcMqsListener();
      libMwc.startMwcMqsListener(wallet: a, mwcmqsConfig: _relay);
      await settle();
      expect(backend.stops, [7]);
      expect(backend.wallet(dir('a')).listenerStarts, hasLength(2));
    });

    test('a listener that failed to start and is still ending stays '
        'registered for the next stop', () async {
      final a = await open('a');
      backend.wallet(dir('a')).listenerError = _error(
        19,
        details: {'listener_id': 7, 'stopped': false},
      );

      libMwc.startMwcMqsListener(wallet: a, mwcmqsConfig: _relay);
      await settle();
      libMwc.stopMwcMqsListener();
      await settle();

      expect(backend.stops, [7]);
    });

    test('a relay configuration without a port starts nothing', () async {
      final a = await open('a');
      libMwc.startMwcMqsListener(
        wallet: a,
        mwcmqsConfig: '{"mwcmqs_domain":"mqs.mwc.mw","mwcmqs_port":null}',
      );
      await settle();
      expect(backend.wallet(dir('a')).listenerStarts, isEmpty);
    });
  });
}
