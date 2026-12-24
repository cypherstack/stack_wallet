import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:epic_native/epic_native.dart' as epic;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:stackwallet/utilities/dynamic_object.dart';
import 'package:stackwallet/wl_gen/interfaces/libepiccash_interface.dart';

const _message = 'the wallet library said no';

epic.EpicException _error(int code, {Map<String, Object?>? details}) =>
    epic.EpicException.fromJson(
      code,
      jsonEncode({'code': code, 'message': _message, 'details': details}),
    );

/// What flutter_libepiccash's exception read as for an error of its library.
const _legacyError = 'EpicWalletException: $_message (code: FFI_ERROR)';

Matcher _throwsLegacy(String text) =>
    throwsA(predicate<Object>((e) => e.toString() == text, text));

epic.EpicSlate _slate(String id, {String? commit = 'commit'}) => epic.EpicSlate(
  slateId: id,
  amount: BigInt.from(5),
  fee: BigInt.from(1),
  commitId: commit,
  slateJson: '{"id":"$id"}',
);

epic.EpicBalance _balance({
  int spendable = 0,
  int awaitingFinalization = 0,
  int total = 0,
}) => epic.EpicBalance(
  lastConfirmedHeight: 100,
  minimumConfirmations: 10,
  total: BigInt.from(total),
  amountAwaitingFinalization: BigInt.from(awaitingFinalization),
  amountAwaitingConfirmation: BigInt.from(7),
  amountImmature: BigInt.zero,
  amountCurrentlySpendable: BigInt.from(spendable),
  amountLocked: BigInt.zero,
  refreshedFromNode: true,
);

/// A scripted wallet that records what it was asked.
class _FakeWallet implements epic.EpicWalletApi {
  _FakeWallet(this.backend, this.walletDir, this.network);

  final _FakeBackend backend;

  @override
  final String walletDir;
  @override
  final epic.EpicNetwork network;

  final calls = <String>[];
  final sends =
      <
        ({epic.EpicSendArgs args, String? address, epic.EpicboxServer? server})
      >[];
  final estimates = <({BigInt amount, int confirmations, bool all})>[];
  final networkUpdates =
      <({String nodeUrl, String? apiSecret, bool enabled})>[];
  final passwordChecks = <String>[];
  final listenerStarts = <epic.EpicboxServer?>[];

  Object? error;
  bool posted = true;
  String? postError;
  epic.EpicBalance balance = _balance();
  List<epic.EpicTxLogEntry> transactions = const [];

  /// The listener registered for this wallet, as the library reports it.
  epic.EpicListenerInfo? listener;

  /// When set, a start does not register its listener before this is done.
  Completer<void>? beforeRegistering;

  /// When set, a start does not settle before this is done. An error fails
  /// the start.
  Completer<void>? beforeSubscribed;

  /// When set, a start fails with this once its listener is registered.
  Object? startError;

  bool _closed = false;

  void _fail() {
    final e = error;
    if (e != null) throw e;
  }

  @override
  bool get isClosed => _closed;

  @override
  Stream<epic.EpicWalletEvent> get events => const Stream.empty();

  @override
  Future<epic.EpicAddressInfo> getAddress({int index = 0}) async {
    calls.add('address $index');
    _fail();
    return epic.EpicAddressInfo(publicKey: 'esOwn', index: index);
  }

  @override
  Future<epic.EpicChainTip> getChainHeight() => throw UnimplementedError();

  @override
  Future<epic.EpicBalance> getBalance({
    bool refreshFromNode = true,
    int minimumConfirmations = 10,
  }) async {
    calls.add('balance $refreshFromNode $minimumConfirmations');
    _fail();
    return balance;
  }

  @override
  Future<epic.EpicScanResult> scan({
    required int startHeight,
    required int blockCount,
  }) async {
    calls.add('scan $startHeight $blockCount');
    _fail();
    return const epic.EpicScanResult(scannedHeight: 1500, tipHeight: 9000);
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
  Future<epic.EpicFeeEstimate> estimateFee({
    required BigInt amount,
    int minimumConfirmations = 10,
    bool selectionStrategyIsAll = false,
  }) async {
    estimates.add((
      amount: amount,
      confirmations: minimumConfirmations,
      all: selectionStrategyIsAll,
    ));
    _fail();
    return epic.EpicFeeEstimate(
      fee: BigInt.from(800000),
      amount: amount,
      total: BigInt.from(500000000),
    );
  }

  @override
  Future<epic.EpicTxList> getTransactions({bool refreshFromNode = true}) async {
    calls.add('transactions $refreshFromNode');
    _fail();
    return epic.EpicTxList(
      refreshedFromNode: refreshFromNode,
      transactions: transactions,
    );
  }

  @override
  Future<epic.EpicSlate> initSend(epic.EpicSendArgs args) async {
    sends.add((args: args, address: null, server: null));
    _fail();
    return _slate('init');
  }

  @override
  Future<epic.EpicSlate> send(
    epic.EpicSendArgs args, {
    required String address,
    epic.EpicboxServer? epicboxServer,
  }) async {
    sends.add((args: args, address: address, server: epicboxServer));
    _fail();
    return _slate('sent', commit: null);
  }

  @override
  Future<epic.EpicSlate> receive(String slateJson) async {
    calls.add('receive $slateJson');
    _fail();
    return _slate('received');
  }

  @override
  Future<epic.EpicFinalizeResult> finalize(String slateJson) async {
    calls.add('finalize $slateJson');
    _fail();
    return epic.EpicFinalizeResult(
      slate: _slate('finalized'),
      posted: posted,
      postError: postError,
    );
  }

  @override
  Future<void> cancelTransaction({int? txId, String? slateId}) async {
    calls.add('cancel $txId $slateId');
    _fail();
  }

  @override
  Future<epic.EpicListenerInfo> startListener({
    epic.EpicboxServer? epicboxServer,
  }) async {
    listenerStarts.add(epicboxServer);
    await beforeRegistering?.future;
    final started = epic.EpicListenerInfo(
      id: backend.nextListenerId++,
      walletHandle: 1,
      address: 'esOwn@${epicboxServer?.effectiveDomain}',
    );
    listener = started;
    backend.statuses[started.id] = epic.EpicListenerStatus.starting;
    try {
      await beforeSubscribed?.future;
      final e = startError;
      if (e != null) throw e;
    } catch (_) {
      // The package stops a listener that did not start.
      backend.statuses[started.id] = epic.EpicListenerStatus.exited;
      if (listener?.id == started.id) listener = null;
      rethrow;
    }
    backend.statuses[started.id] = epic.EpicListenerStatus.running;
    return started;
  }

  @override
  epic.EpicListenerInfo? currentListener() {
    if (_closed) throw StateError('closed');
    return listener;
  }

  @override
  Future<void> close() async {
    calls.add('close');
    _closed = true;
  }
}

/// A scripted backend: wallets by directory, listeners by id.
class _FakeBackend implements epic.EpicWalletBackend {
  final wallets = <String, _FakeWallet>{};
  final created =
      <({epic.EpicWalletConfig config, String? mnemonic, String password})>[];
  final opened = <({epic.EpicWalletConfig config, String password})>[];
  final deleted = <String>[];
  final nodeTests =
      <({String nodeUrl, String? apiSecret, epic.EpicNetwork network})>[];
  final validated = <({String address, epic.EpicNetwork network})>[];
  final stops = <int>[];
  final statuses = <int, epic.EpicListenerStatus>{};

  Object? createError;
  Object? deleteError;
  Object? nodeError;
  bool stopSucceeds = true;
  int nextListenerId = 7;

  _FakeWallet wallet(String dir) => wallets[dir]!;

  @override
  Future<epic.EpicWalletApi> create({
    required epic.EpicWalletConfig config,
    String? mnemonic,
    required String password,
  }) async {
    created.add((config: config, mnemonic: mnemonic, password: password));
    final e = createError;
    if (e != null) throw e;
    return wallets[config.walletDir] = _FakeWallet(
      this,
      config.walletDir,
      config.network,
    );
  }

  @override
  Future<epic.EpicWalletApi> open({
    required epic.EpicWalletConfig config,
    required String password,
  }) async {
    opened.add((config: config, password: password));
    if (password != 'right') throw _error(5);
    return wallets[config.walletDir] = _FakeWallet(
      this,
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
  Future<epic.EpicNodeInfo> testNodeConnection({
    required String nodeUrl,
    String? apiSecret,
    required epic.EpicNetwork network,
  }) => throw UnimplementedError();

  @override
  Future<epic.EpicChainTip> getNodeTip({
    required String nodeUrl,
    String? apiSecret,
    required epic.EpicNetwork network,
  }) async {
    nodeTests.add((nodeUrl: nodeUrl, apiSecret: apiSecret, network: network));
    final e = nodeError;
    if (e != null) throw e;
    return const epic.EpicChainTip(height: 2500000, hash: 'tip');
  }

  @override
  epic.EpicListenerStatus listenerStatus(int listenerId) =>
      statuses[listenerId] ?? epic.EpicListenerStatus.exited;

  @override
  Future<epic.EpicListenerStop> stopListener(int listenerId) async {
    stops.add(listenerId);
    if (!stopSucceeds) {
      // As the library does: it is in the middle of a slate.
      statuses[listenerId] = epic.EpicListenerStatus.stopping;
      return const epic.EpicListenerStop(stopped: false);
    }
    statuses.remove(listenerId);
    for (final wallet in wallets.values) {
      if (wallet.listener?.id != listenerId) continue;
      wallet.listener = null;
      // A start that waits for this listener sees that it has ended.
      final waiting = wallet.beforeSubscribed;
      if (waiting != null && !waiting.isCompleted) {
        waiting.completeError(_error(19));
      }
    }
    return const epic.EpicListenerStop(stopped: true);
  }

  @override
  epic.EpicAddressValidation validateAddressSync(
    String address,
    epic.EpicNetwork network,
  ) {
    validated.add((address: address, network: network));
    final trimmed = address.trim();
    if (trimmed.startsWith('http')) {
      return epic.EpicAddressValidation(
        kind: epic.EpicAddressKind.http,
        address: trimmed,
      );
    }
    if (!trimmed.startsWith('es')) throw _error(21);
    return epic.EpicAddressValidation(
      kind: epic.EpicAddressKind.epicbox,
      address: trimmed,
      publicKey: trimmed.split('@').first,
    );
  }

  @override
  Future<epic.EpicAddressValidation> validateAddress(
    String address,
    epic.EpicNetwork network,
  ) => throw UnimplementedError();

  @override
  Future<String> generateMnemonic({int wordCount = 24}) =>
      throw UnimplementedError();

  @override
  Future<epic.EpicMnemonicValidation> validateMnemonic(String mnemonic) =>
      throw UnimplementedError();
}

/// The Epicbox configuration the wallet class stores, and the one
/// EpicBoxConfigModel writes.
const _epicbox =
    '{"epicbox_domain":"epicbox.stackwallet.com","epicbox_port":443,'
    '"epicbox_protocol_unsecure":false,"epicbox_address_index":0}';
const _otherEpicbox =
    '{"epicbox_domain":"box.example","epicbox_port":8443,'
    '"epicbox_protocol_insecure":false,"epicbox_address_index":0}';

void main() {
  late _FakeBackend backend;
  late Directory temp;

  String dir(String name) => p.join(temp.path, name);

  /// The configuration JSON the wallet class builds for a wallet.
  String config(
    String name, {
    String chain = 'mainnet',
    String node = 'https://node.example:3413',
  }) => jsonEncode({
    'wallet_dir': dir(name),
    'check_node_api_http_addr': node,
    'chain': chain,
    'account': 'default',
    'api_listen_port': 3413,
    'api_listen_interface': '://node.example:3413',
  });

  Future<DynamicObject> open(String name, {String epicbox = _epicbox}) =>
      libEpic.openWallet(
        config: config(name),
        password: 'right',
        epicboxConfig: epicbox,
      );

  setUp(() {
    backend = _FakeBackend();
    libEpicBackend = backend;
    temp = Directory.systemTemp.createTempSync('libepiccash interface ');
  });

  tearDown(() => temp.deleteSync(recursive: true));

  group('wallets', () {
    test('a wallet opens with the configuration the wallet class '
        'builds', () async {
      Directory(dir('a')).createSync();
      File(p.join(dir('a'), '.api_secret')).writeAsStringSync('secret\nmore');

      final wallet = await open('a');

      final call = backend.opened.single;
      expect(call.password, 'right');
      expect(call.config.walletDir, dir('a'));
      expect(call.config.network, epic.EpicNetwork.mainnet);
      expect(call.config.nodeUrl, 'https://node.example:3413');
      expect(call.config.nodeApiSecret, 'secret');
      expect(call.config.networkEnabled, isTrue);
      expect(
        await libEpic.getAddressInfo(
          wallet: wallet,
          index: 0,
          epicboxConfig: _epicbox,
        ),
        'esOwn@epicbox.stackwallet.com',
      );
    });

    test('a wallet without an .api_secret file sends no secret', () async {
      await open('a');
      expect(backend.opened.single.config.nodeApiSecret, isNull);
    });

    test('every chain name opens on mainnet, the rules flutter_libepiccash '
        'ran with', () async {
      for (final chain in ['mainnet', 'floonet', 'usertesting', 'other']) {
        await libEpic.openWallet(
          config: config(chain, chain: chain),
          password: 'right',
          epicboxConfig: _epicbox,
        );
        expect(
          backend.opened.last.config.network,
          epic.EpicNetwork.mainnet,
          reason: chain,
        );
      }
    });

    test('opening an open wallet again checks the password and gives the '
        'same wallet the new node and Epicbox configuration', () async {
      final first = await open('a');
      final second = await open('a', epicbox: _otherEpicbox);

      expect(second.get<Object>(), same(first.get<Object>()));
      expect(backend.opened, hasLength(1));
      final wallet = backend.wallet(dir('a'));
      expect(wallet.passwordChecks, ['right']);
      expect(wallet.networkUpdates.single, (
        nodeUrl: 'https://node.example:3413',
        apiSecret: null,
        enabled: true,
      ));
      expect(
        await libEpic.getAddressInfo(
          wallet: first,
          index: 0,
          epicboxConfig: _epicbox,
        ),
        'esOwn@box.example',
      );

      await expectLater(
        libEpic.openWallet(
          config: config('a'),
          password: 'wrong',
          epicboxConfig: _epicbox,
        ),
        _throwsLegacy(_legacyError),
      );
    });

    test('a node address that is no URL opens the wallet without a node, as '
        'flutter_libepiccash opened it', () async {
      // What the wallet class builds from a host saved without a scheme,
      // and addresses the library refuses.
      for (final node in [
        '//:3413/epic.example.com',
        'epic.example.com',
        'ftp://node.example:3413',
        'https://user:secret@node.example:3413',
        '',
      ]) {
        backend = _FakeBackend();
        libEpicBackend = backend;
        final first = await libEpic.openWallet(
          config: config('a', node: node),
          password: 'right',
          epicboxConfig: _epicbox,
        );
        final call = backend.opened.single;
        expect(call.config.networkEnabled, isFalse, reason: node);
        expect(call.config.nodeUrl, 'http://node.invalid', reason: node);

        // Opened again, it stays without one.
        await libEpic.openWallet(
          config: config('a', node: node),
          password: 'right',
          epicboxConfig: _epicbox,
        );
        expect(backend.wallet(dir('a')).networkUpdates.single, (
          nodeUrl: 'http://node.invalid',
          apiSecret: null,
          enabled: false,
        ), reason: node);

        // The chain height is asked of the address as it is, which fails
        // in the library.
        await libEpic.getChainHeight(config: config('a', node: node));
        expect(backend.nodeTests.single.nodeUrl, node);
        await libEpic.close(wallet: first);
      }

      // A node the wallet can use again is taken up at the next open.
      await open('b');
      expect(backend.opened.last.config.networkEnabled, isTrue);
      expect(backend.opened.last.config.nodeUrl, 'https://node.example:3413');
    });

    test('a wrong password does not open a wallet', () async {
      await expectLater(
        libEpic.openWallet(
          config: config('a'),
          password: 'wrong',
          epicboxConfig: _epicbox,
        ),
        _throwsLegacy(_legacyError),
      );
    });

    test('a failure that is not the library\'s reads as '
        'flutter_libepiccash\'s', () async {
      await expectLater(
        libEpic.openWallet(
          config: '{"wallet_dir": 5}',
          password: 'right',
          epicboxConfig: _epicbox,
        ),
        throwsA(
          predicate<Object>(
            (e) =>
                e.toString().startsWith(
                  'EpicWalletException: Failed to load wallet: ',
                ) &&
                e.toString().endsWith(' (code: CREATION_FAILED)'),
          ),
        ),
      );
    });

    test('a new wallet is created from the phrase and stays open', () async {
      final wallet = await libEpic.initializeNewWallet(
        config: config('a'),
        mnemonic: 'twenty four words',
        password: 'right',
        name: 'ignored',
        epicBoxConfig: _epicbox,
      );

      final call = backend.created.single;
      expect(call.mnemonic, 'twenty four words');
      expect(call.password, 'right');
      expect(call.config.walletDir, dir('a'));
      expect(call.config.network, epic.EpicNetwork.mainnet);
      expect(backend.opened, isEmpty);
      expect(
        await libEpic.getAddressInfo(
          wallet: wallet,
          index: 0,
          epicboxConfig: _epicbox,
        ),
        'esOwn@epicbox.stackwallet.com',
      );
      // The wallet class opens it again when the wallet is loaded.
      expect((await open('a')).get<Object>(), same(wallet.get<Object>()));
    });

    test('a wallet is recovered from the phrase, and a directory that holds '
        'a wallet is refused', () async {
      await libEpic.recoverWallet(
        config: config('a'),
        password: 'right',
        mnemonic: 'the old words',
        name: 'ignored',
        epicBoxConfig: _epicbox,
      );
      expect(backend.created.single.mnemonic, 'the old words');

      backend.createError = _error(6);
      await expectLater(
        libEpic.recoverWallet(
          config: config('b'),
          password: 'right',
          mnemonic: 'the old words',
          name: 'ignored',
          epicBoxConfig: _epicbox,
        ),
        _throwsLegacy(_legacyError),
      );
      await expectLater(
        libEpic.initializeNewWallet(
          config: config('b'),
          password: 'right',
          mnemonic: 'the old words',
          name: 'ignored',
          epicBoxConfig: _epicbox,
        ),
        _throwsLegacy(_legacyError),
      );
    });

    test('a closed wallet refuses calls as flutter_libepiccash\'s did, and '
        'opens again', () async {
      final wallet = await open('a');
      final first = backend.wallet(dir('a'));
      await libEpic.startEpicboxListener(wallet: wallet);
      await pumpEventQueue();

      await libEpic.close(wallet: wallet);
      await libEpic.close(wallet: wallet);

      expect(backend.stops, [7]);
      expect(first.calls.where((c) => c == 'close'), hasLength(1));
      await expectLater(
        libEpic.scanOutputs(wallet: wallet, startHeight: 0, numberOfBlocks: 1),
        _throwsLegacy(
          'EpicWalletException: Wallet has been closed (code: WALLET_CLOSED)',
        ),
      );
      // The wallet class stops the listener of a wallet it has closed.
      await libEpic.stopEpicboxListener(wallet: wallet);
      expect(await libEpic.isEpicboxListenerRunning(wallet: wallet), isFalse);
      expect(backend.stops, [7]);

      final again = await open('a');
      expect(backend.opened, hasLength(2));
      expect(again.get<Object>(), isNot(same(wallet.get<Object>())));
    });

    test('deleting closes the open wallet and removes the whole '
        'directory', () async {
      Directory(p.join(dir('a'), 'wallet_data')).createSync(recursive: true);
      File(p.join(dir('a'), 'epic-wallet.log')).writeAsStringSync('log');
      final wallet = await open('a');
      await libEpic.startEpicboxListener(wallet: wallet);
      await pumpEventQueue();

      expect(await libEpic.deleteWallet(config: config('a')), 'deleted');

      expect(backend.stops, [7]);
      expect(backend.wallet(dir('a')).calls, contains('close'));
      expect(backend.deleted, [dir('a')]);
      expect(Directory(dir('a')).existsSync(), isFalse);
      await expectLater(
        libEpic.getAddressInfo(
          wallet: wallet,
          index: 0,
          epicboxConfig: _epicbox,
        ),
        _throwsLegacy(
          'EpicWalletException: Wallet has been closed (code: WALLET_CLOSED)',
        ),
      );
    });

    test('the wallet class closes a wallet before it deletes it', () async {
      Directory(dir('a')).createSync();
      final wallet = await open('a');

      await libEpic.close(wallet: wallet);
      expect(await libEpic.deleteWallet(config: config('a')), 'deleted');

      expect(backend.wallet(dir('a')).calls.where((c) => c == 'close'), [
        'close',
      ]);
      expect(Directory(dir('a')).existsSync(), isFalse);
    });

    test('a delete the library refuses returns flutter_libepiccash\'s error '
        'text', () async {
      Directory(dir('a')).createSync();
      backend.deleteError = _error(12);

      expect(
        await libEpic.deleteWallet(config: config('a')),
        'Error deleting wallet from _delete_wallet in rust_delete_wallet '
        '$_message',
      );
      expect(Directory(dir('a')).existsSync(), isTrue);
    });

    test('the chain height comes from the configuration\'s node', () async {
      Directory(dir('a')).createSync();
      File(p.join(dir('a'), '.api_secret')).writeAsStringSync('secret');

      expect(await libEpic.getChainHeight(config: config('a')), 2500000);
      expect(backend.nodeTests.single, (
        nodeUrl: 'https://node.example:3413',
        apiSecret: 'secret',
        network: epic.EpicNetwork.mainnet,
      ));

      backend.nodeError = _error(9);
      await expectLater(
        libEpic.getChainHeight(config: config('a')),
        _throwsLegacy(
          'Exception: Error getting chain height : Exception: Epic worker '
          'error: FormatException: Invalid radix-10 number (at character 1)\n'
          'Error $_message\n^\n',
        ),
      );

      backend.nodeError = _error(19);
      await expectLater(
        libEpic.getChainHeight(config: config('a')),
        throwsA(
          predicate<Object>(
            (e) => e.toString().startsWith(
              'Exception: Error getting chain height : ',
            ),
          ),
        ),
      );
    });

    test('updateConfig leaves the open wallet on its node', () async {
      final wallet = await open('a');
      libEpic.updateConfig(wallet: wallet, config: config('a'));
      expect(backend.wallet(dir('a')).networkUpdates, isEmpty);
    });

    test('a scan returns the height it reached', () async {
      final wallet = await open('a');
      expect(
        await libEpic.scanOutputs(
          wallet: wallet,
          startHeight: 1000,
          numberOfBlocks: 500,
        ),
        1500,
      );
      expect(backend.wallet(dir('a')).calls, ['scan 1000 500']);

      // The generic height message only replaces a failed tip lookup.
      backend.wallet(dir('a')).error = _error(9);
      await expectLater(
        libEpic.scanOutputs(
          wallet: wallet,
          startHeight: 1000,
          numberOfBlocks: 500,
        ),
        _throwsLegacy(_legacyError),
      );
    });
  });

  group('addresses', () {
    test('the wallet\'s address is its key at the domain of the stored '
        'Epicbox configuration, without a port', () async {
      final wallet = await open('a', epicbox: _otherEpicbox);

      // The configuration passed to the call is not the one that counts.
      expect(
        await libEpic.getAddressInfo(
          wallet: wallet,
          index: 0,
          epicboxConfig: _epicbox,
        ),
        'esOwn@box.example',
      );

      libEpic.updateEpicboxConfig(wallet: wallet, epicBoxConfig: _epicbox);
      expect(
        await libEpic.getAddressInfo(
          wallet: wallet,
          index: 0,
          epicboxConfig: _otherEpicbox,
        ),
        'esOwn@epicbox.stackwallet.com',
      );

      libEpic.updateEpicboxConfig(wallet: wallet, epicBoxConfig: '{}');
      expect(
        await libEpic.getAddressInfo(
          wallet: wallet,
          index: 0,
          epicboxConfig: _epicbox,
        ),
        'esOwn@',
      );
      expect(backend.wallet(dir('a')).calls, [
        'address 0',
        'address 0',
        'address 0',
      ]);
    });

    test('only an Epicbox address, exactly as typed, is a send address', () {
      expect(
        libEpic.validateSendAddressSync(address: 'esPeer@epicbox.example'),
        isTrue,
      );
      expect(backend.validated.single.network, epic.EpicNetwork.mainnet);
      expect(
        libEpic.validateSendAddressSync(address: ' esPeer@epicbox.example'),
        isFalse,
      );
      expect(
        libEpic.validateSendAddressSync(address: 'esPeer@epicbox.example\n'),
        isFalse,
      );
      expect(
        libEpic.validateSendAddressSync(address: 'https://peer.example'),
        isFalse,
      );
      expect(libEpic.validateSendAddressSync(address: 'nonsense'), isFalse);
    });

    test('the asynchronous check answers as the synchronous one', () async {
      expect(
        await libEpic.validateSendAddress(address: 'esPeer@epicbox.example'),
        isTrue,
      );
      expect(await libEpic.validateSendAddress(address: 'nonsense'), isFalse);
    });
  });

  group('balances and transactions', () {
    test('balances are EPIC in floating point, and pending is the amount '
        'awaiting finalization', () async {
      final wallet = await open('a');
      backend.wallet(dir('a')).balance = _balance(
        spendable: 500000000,
        awaitingFinalization: 173400000,
        total: 699200000,
      );

      expect(
        await libEpic.getWalletBalances(
          wallet: wallet,
          refreshFromNode: 1,
          minimumConfirmations: 3,
        ),
        (
          spendable: 5.0,
          pending: 1.734,
          total: 6.992,
          awaitingFinalization: 1.734,
        ),
      );
      await libEpic.getWalletBalances(
        wallet: wallet,
        refreshFromNode: 0,
        minimumConfirmations: 10,
      );
      expect(backend.wallet(dir('a')).calls, [
        'balance true 3',
        'balance false 10',
      ]);

      backend.wallet(dir('a')).error = _error(19);
      await expectLater(
        libEpic.getWalletBalances(
          wallet: wallet,
          refreshFromNode: 1,
          minimumConfirmations: 3,
        ),
        _throwsLegacy(_legacyError),
      );
    });

    test('a log entry reads as flutter_libepiccash gave it', () async {
      final wallet = await open('a');
      backend.wallet(dir('a')).transactions = [
        epic.EpicTxLogEntry(
          id: 2,
          parentKeyId: '0200000000000000000000000000000000',
          slateId: 'c122d0cb-eec2-47e0-8bc3-e5568ff9cff1',
          type: epic.EpicTxType.txSent,
          address: null,
          creationTime: DateTime.utc(2026, 12, 23, 22, 50, 36, 174, 850),
          confirmationTime: DateTime.utc(2026, 12, 23, 22, 50, 38, 458, 56),
          confirmed: true,
          confirmationHeight: 470,
          numInputs: 1,
          numOutputs: 1,
          amountCredited: BigInt.from(199200000),
          amountDebited: BigInt.from(300000000),
          fee: BigInt.from(800000),
          ttlCutoffHeight: null,
          messages: const [
            epic.EpicTxMessage(
              id: '0',
              publicKey: '03ab',
              message: 'a note',
              messageSig: '675c',
            ),
            epic.EpicTxMessage(
              id: '1',
              publicKey: '02f3',
              message: null,
              messageSig: null,
            ),
          ],
          storedTx: 'c122d0cb-eec2-47e0-8bc3-e5568ff9cff1.epictx',
          kernelExcess: '08ef',
          kernelLookupMinHeight: 467,
          paymentProofJson: null,
        ),
        epic.EpicTxLogEntry(
          id: 0,
          parentKeyId: '0200000000000000000000000000000000',
          slateId: null,
          type: epic.EpicTxType.txReceived,
          address: null,
          creationTime: DateTime.utc(2026, 12, 23, 22, 50, 33),
          confirmationTime: null,
          confirmed: false,
          confirmationHeight: null,
          numInputs: 0,
          numOutputs: 1,
          amountCredited: BigInt.from(500000000),
          amountDebited: BigInt.zero,
          fee: null,
          ttlCutoffHeight: 5000,
          messages: null,
          storedTx: null,
          kernelExcess: null,
          kernelLookupMinHeight: null,
          paymentProofJson: '{"amount":"5"}',
        ),
      ];

      final txs = await libEpic.getTransactions(
        wallet: wallet,
        refreshFromNode: 0,
      );
      expect(backend.wallet(dir('a')).calls, ['transactions false']);

      final sent = txs[0];
      expect(sent.parentKeyId, '0200000000000000000000000000000000');
      expect(sent.id, 2);
      expect(sent.txSlateId, 'c122d0cb-eec2-47e0-8bc3-e5568ff9cff1');
      expect(libEpic.txTypeIsReceived(sent.txType), isFalse);
      expect(
        DateTime.parse(sent.creationTs),
        DateTime.utc(2026, 12, 23, 22, 50, 36, 174, 850),
      );
      expect(
        DateTime.parse(sent.confirmationTs),
        DateTime.utc(2026, 12, 23, 22, 50, 38, 458, 56),
      );
      expect(sent.confirmed, isTrue);
      expect(sent.numInputs, 1);
      expect(sent.numOutputs, 1);
      expect(sent.amountCredited, '199200000');
      expect(sent.amountDebited, '300000000');
      expect(sent.fee, '800000');
      expect(sent.ttlCutoffHeight, 'null');
      expect(sent.messages, hasLength(2));
      expect(sent.messages![0].id, '0');
      expect(sent.messages![0].publicKey, '03ab');
      expect(sent.messages![0].message, 'a note');
      expect(sent.messages![0].messageSig, '675c');
      expect(sent.messages![1].message, 'null');
      expect(sent.messages![1].messageSig, 'null');
      expect(sent.storedTx, 'c122d0cb-eec2-47e0-8bc3-e5568ff9cff1.epictx');
      expect(sent.kernelExcess, '08ef');
      expect(sent.kernelLookupMinHeight, 467);
      expect(sent.paymentProof, isNull);

      final received = txs[1];
      expect(received.txSlateId, isNull);
      expect(libEpic.txTypeIsReceived(received.txType), isTrue);
      expect(received.confirmationTs, 'null');
      expect(received.confirmed, isFalse);
      expect(received.amountCredited, '500000000');
      expect(received.amountDebited, '0');
      expect(received.fee, 'null');
      expect(received.ttlCutoffHeight, '5000');
      expect(received.messages, isNull);
      expect(received.storedTx, 'null');
      expect(received.kernelExcess, 'null');
      expect(received.kernelLookupMinHeight, isNull);
      expect(received.paymentProof, '{"amount":"5"}');
    });

    test('the three type checks are true for the types they were true for '
        'in flutter_libepiccash', () {
      final checks = {
        for (final type in epic.EpicTxType.values)
          type.wireName: (
            libEpic.txTypeIsReceived(type),
            libEpic.txTypeIsReceiveCancelled(type),
            libEpic.txTypeIsSentCancelled(type),
          ),
      };
      expect(checks, {
        'ConfirmedCoinbase': (false, false, false),
        'TxReceived': (true, false, false),
        'TxSent': (false, false, false),
        'TxReceivedCancelled': (false, true, false),
        'TxSentCancelled': (false, false, true),
        // flutter_libepiccash read these three as Unknown.
        'TxSentCreated': (false, false, false),
        'TxSentMempool': (false, false, false),
        'TxReceivedMempool': (false, false, false),
        'Unknown': (false, false, false),
      });
    });
  });

  group('sending', () {
    test('a slate is started with the arguments given, and an empty note '
        'stays a message', () async {
      final wallet = await open('a');

      final result = await libEpic.createTransaction(
        wallet: wallet,
        amount: 150000000,
        address: 'slate',
        secretKeyIndex: 0,
        minimumConfirmations: 3,
        note: '',
        returnSlate: true,
      );

      expect(result, (
        slateId: 'init',
        commitId: 'commit',
        slateJson: '{"id":"init"}',
      ));
      final send = backend.wallet(dir('a')).sends.single;
      expect(send.address, isNull);
      expect(send.args.amount, BigInt.from(150000000));
      expect(send.args.minimumConfirmations, 3);
      expect(send.args.selectionStrategyIsAll, isFalse);
      expect(send.args.message, '');
    });

    test('a send to an Epicbox address goes through the server of the '
        'stored configuration', () async {
      final wallet = await open('a', epicbox: _otherEpicbox);

      final result = await libEpic.createTransaction(
        wallet: wallet,
        amount: 150000000,
        address: 'esPeer@epicbox.example',
        secretKeyIndex: 0,
        minimumConfirmations: 3,
        note: 'a note',
      );

      // A slate without an output has an empty commit id, as before.
      expect(result, (
        slateId: 'sent',
        commitId: '',
        slateJson: '{"id":"sent"}',
      ));
      final send = backend.wallet(dir('a')).sends.single;
      expect(send.address, 'esPeer@epicbox.example');
      expect(send.args.message, 'a note');
      expect(send.args.selectionStrategyIsAll, isFalse);
      expect(
        send.server,
        epic.EpicboxServer(domain: 'box.example', port: 8443),
      );

      backend.wallet(dir('a')).error = _error(13);
      await expectLater(
        libEpic.createTransaction(
          wallet: wallet,
          amount: 150000000,
          address: 'esPeer@epicbox.example',
          secretKeyIndex: 0,
          minimumConfirmations: 3,
          note: 'a note',
        ),
        _throwsLegacy(_legacyError),
      );
    });

    test('an Epicbox configuration is read with epic-wallet\'s '
        'defaults', () async {
      final wallet = await open(
        'a',
        epicbox:
            '{"epicbox_domain":"plain.example","epicbox_port":null,'
            '"epicbox_protocol_unsecure":true}',
      );
      await libEpic.createTransaction(
        wallet: wallet,
        amount: 1,
        address: 'esPeer@epicbox.example',
        secretKeyIndex: 0,
        minimumConfirmations: 3,
        note: '',
      );
      expect(
        backend.wallet(dir('a')).sends.single.server,
        epic.EpicboxServer(domain: 'plain.example', secure: false),
      );
    });

    test('a send to an HTTP address needs no Epicbox server', () async {
      final wallet = await open('a');

      final result = await libEpic.txHttpSend(
        wallet: wallet,
        selectionStrategyIsAll: 0,
        minimumConfirmations: 3,
        message: '',
        amount: 150000000,
        address: 'https://peer.example:3415',
      );

      expect(result, (commitId: '', slateId: 'sent'));
      final send = backend.wallet(dir('a')).sends.single;
      expect(send.address, 'https://peer.example:3415');
      expect(send.server, isNull);
      expect(send.args.amount, BigInt.from(150000000));
      expect(send.args.minimumConfirmations, 3);
      expect(send.args.selectionStrategyIsAll, isFalse);
      expect(send.args.message, '');

      await libEpic.txHttpSend(
        wallet: wallet,
        selectionStrategyIsAll: 1,
        minimumConfirmations: 3,
        message: 'a note',
        amount: 150000000,
        address: 'https://peer.example:3415',
      );
      expect(
        backend.wallet(dir('a')).sends.last.args.selectionStrategyIsAll,
        isTrue,
      );

      // flutter_libepiccash never threw the exception the confirm view
      // looks for.
      backend.wallet(dir('a')).error = _error(19);
      await expectLater(
        libEpic.txHttpSend(
          wallet: wallet,
          selectionStrategyIsAll: 0,
          minimumConfirmations: 3,
          message: '',
          amount: 150000000,
          address: 'https://peer.example:3415',
        ),
        throwsA(
          isA<Object>()
              .having((e) => e is BadHttpAddressException, 'bad address', false)
              .having((e) => e.toString(), 'text', _legacyError),
        ),
      );

      // A send that failed after the wallet recorded it says so.
      backend.wallet(dir('a')).error = _error(9, details: {'slate_id': 'kept'});
      await expectLater(
        libEpic.txHttpSend(
          wallet: wallet,
          selectionStrategyIsAll: 0,
          minimumConfirmations: 3,
          message: '',
          amount: 150000000,
          address: 'https://peer.example:3415',
        ),
        _throwsLegacy(
          'EpicWalletException: $_message. The transaction is in the wallet '
          'as unconfirmed and holds its funds until it is cancelled. '
          '(code: FFI_ERROR)',
        ),
      );
    });

    test('receiving returns the answer slate', () async {
      final wallet = await open('a');
      expect(await libEpic.txReceive(wallet: wallet, slateJson: '{"s":1}'), (
        slateId: 'received',
        commitId: 'commit',
        slateJson: '{"id":"received"}',
      ));
      expect(backend.wallet(dir('a')).calls, ['receive {"s":1}']);
    });

    test('finalizing returns the ids, and fails when the node did not take '
        'the transaction', () async {
      final wallet = await open('a');
      expect(await libEpic.txFinalize(wallet: wallet, slateJson: '{"s":2}'), (
        slateId: 'finalized',
        commitId: 'commit',
        slateJson: '{"id":"finalized"}',
      ));
      expect(backend.wallet(dir('a')).calls, ['finalize {"s":2}']);

      backend.wallet(dir('a'))
        ..posted = false
        ..postError = 'the node said no';
      await expectLater(
        libEpic.txFinalize(wallet: wallet, slateJson: '{"s":2}'),
        _throwsLegacy(
          'EpicWalletException: the node said no (code: FFI_ERROR)',
        ),
      );
    });

    test('cancelling returns an empty text, and an error is thrown', () async {
      final wallet = await open('a');
      expect(
        await libEpic.cancelTransaction(wallet: wallet, transactionId: 'uuid'),
        '',
      );
      expect(backend.wallet(dir('a')).calls, ['cancel null uuid']);

      backend.wallet(dir('a')).error = _error(13);
      await expectLater(
        libEpic.cancelTransaction(wallet: wallet, transactionId: 'uuid'),
        _throwsLegacy(_legacyError),
      );
    });

    test('a fee is estimated with every output selected and reported as '
        'flutter_libepiccash reported it', () async {
      final wallet = await open('a');
      backend.wallet(dir('a')).balance = _balance(spendable: 500000000);

      expect(
        await libEpic.getTransactionFees(
          wallet: wallet,
          amount: 150000000,
          minimumConfirmations: 3,
        ),
        (fee: 800000, strategyUseAll: false, total: 500000000),
      );
      final fake = backend.wallet(dir('a'));
      expect(fake.calls, ['balance true 3']);
      expect(fake.estimates.single, (
        amount: BigInt.from(150000000),
        confirmations: 3,
        all: true,
      ));
    });

    test('zero requests a quote when the wallet has spendable funds', () async {
      final wallet = await open('a');
      final fake = backend.wallet(dir('a'));
      fake.balance = _balance(spendable: 500000000);
      expect(
        await libEpic.getTransactionFees(
          wallet: wallet,
          amount: 0,
          minimumConfirmations: 3,
        ),
        (fee: 800000, strategyUseAll: false, total: 500000000),
      );
      expect(fake.estimates.single.amount, BigInt.zero);
    });

    test('an amount the wallet cannot pay gets flutter_libepiccash\'s '
        'answer without an estimate', () async {
      final wallet = await open('a');
      final fake = backend.wallet(dir('a'));

      // Nothing to spend.
      expect(
        await libEpic.getTransactionFees(
          wallet: wallet,
          amount: 150,
          minimumConfirmations: 3,
        ),
        (fee: 15000000000, strategyUseAll: false, total: 150),
      );

      // More than there is.
      fake.balance = _balance(spendable: 100);
      expect(
        await libEpic.getTransactionFees(
          wallet: wallet,
          amount: 150,
          minimumConfirmations: 3,
        ),
        (fee: 5000000000, strategyUseAll: false, total: 150),
      );

      // 1.23456789 EPIC in floating point is one base unit less when it is
      // turned back, so the whole balance is more than there is.
      fake.balance = _balance(spendable: 123456789);
      expect(
        await libEpic.getTransactionFees(
          wallet: wallet,
          amount: 123456789,
          minimumConfirmations: 3,
        ),
        (fee: 100000000, strategyUseAll: false, total: 123456789),
      );
      expect(fake.estimates, isEmpty);

      fake.balance = _balance();
      await expectLater(
        libEpic.getTransactionFees(
          wallet: wallet,
          amount: 9223372036854775807,
          minimumConfirmations: 3,
        ),
        throwsA(
          isA<RangeError>().having(
            (e) => e.toString(),
            'text',
            contains('transaction fee exceeds maximum safe integer'),
          ),
        ),
      );
    });
  });

  group('the Epicbox listener', () {
    test('a start returns before the wallet is subscribed, and the listener '
        'counts as running from then on', () async {
      final wallet = await open('a', epicbox: _otherEpicbox);
      final fake = backend.wallet(dir('a'));
      fake.beforeSubscribed = Completer<void>();

      expect(await libEpic.isEpicboxListenerRunning(wallet: wallet), isFalse);
      await libEpic.startEpicboxListener(wallet: wallet);

      expect(fake.listenerStarts, [
        epic.EpicboxServer(domain: 'box.example', port: 8443),
      ]);
      expect(await libEpic.isEpicboxListenerRunning(wallet: wallet), isTrue);

      fake.beforeSubscribed!.complete();
      await pumpEventQueue();
      expect(backend.statuses[7], epic.EpicListenerStatus.running);
      expect(await libEpic.isEpicboxListenerRunning(wallet: wallet), isTrue);

      // A listener ends with its connection and is then no longer running.
      backend.statuses[7] = epic.EpicListenerStatus.exited;
      expect(await libEpic.isEpicboxListenerRunning(wallet: wallet), isFalse);
    });

    test('a start that fails does not throw', () async {
      final wallet = await open('a');
      final fake = backend.wallet(dir('a'));
      fake.startError = _error(19);

      await libEpic.startEpicboxListener(wallet: wallet);
      await pumpEventQueue();

      expect(fake.listenerStarts, hasLength(1));
      expect(await libEpic.isEpicboxListenerRunning(wallet: wallet), isFalse);
    });

    test('a start stops the wallet\'s listener first and uses the '
        'configuration given last', () async {
      final wallet = await open('a');
      final fake = backend.wallet(dir('a'));
      await libEpic.startEpicboxListener(wallet: wallet);
      await pumpEventQueue();
      expect(backend.stops, isEmpty);

      libEpic.updateEpicboxConfig(wallet: wallet, epicBoxConfig: _otherEpicbox);
      await libEpic.startEpicboxListener(wallet: wallet);
      await pumpEventQueue();

      expect(backend.stops, [7]);
      expect(fake.listenerStarts, [
        epic.EpicboxServer(domain: 'epicbox.stackwallet.com', port: 443),
        epic.EpicboxServer(domain: 'box.example', port: 8443),
      ]);
      expect(fake.listener!.id, 8);
      expect(await libEpic.isEpicboxListenerRunning(wallet: wallet), isTrue);
    });

    test('a stop ends the listener, and without one does nothing', () async {
      final wallet = await open('a');
      await libEpic.stopEpicboxListener(wallet: wallet);
      expect(backend.stops, isEmpty);

      await libEpic.startEpicboxListener(wallet: wallet);
      await pumpEventQueue();
      await libEpic.stopEpicboxListener(wallet: wallet);

      expect(backend.stops, [7]);
      expect(await libEpic.isEpicboxListenerRunning(wallet: wallet), isFalse);
    });

    test('a stop ends a listener that is not subscribed yet', () async {
      final wallet = await open('a');
      final fake = backend.wallet(dir('a'));
      fake.beforeSubscribed = Completer<void>();
      await libEpic.startEpicboxListener(wallet: wallet);
      await pumpEventQueue();
      expect(fake.listener!.id, 7);

      await libEpic.stopEpicboxListener(wallet: wallet);

      expect(backend.stops, [7]);
      expect(fake.listener, isNull);
      expect(await libEpic.isEpicboxListenerRunning(wallet: wallet), isFalse);
    });

    test('a stop waits for a start that has not created its listener '
        'yet', () async {
      final wallet = await open('a');
      final fake = backend.wallet(dir('a'));
      fake
        ..beforeRegistering = Completer<void>()
        ..beforeSubscribed = Completer<void>();
      await libEpic.startEpicboxListener(wallet: wallet);

      var stopped = false;
      final stop = libEpic
          .stopEpicboxListener(wallet: wallet)
          .then((_) => stopped = true);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(stopped, isFalse);
      expect(backend.stops, isEmpty);

      fake.beforeRegistering!.complete();
      await stop;

      expect(backend.stops, [7]);
      expect(await libEpic.isEpicboxListenerRunning(wallet: wallet), isFalse);
    });

    test('a listener that is still stopping does not hold a stop up', () async {
      final wallet = await open('a');
      await libEpic.startEpicboxListener(wallet: wallet);
      await pumpEventQueue();
      backend.stopSucceeds = false;

      await libEpic.stopEpicboxListener(wallet: wallet);

      expect(backend.stops, [7]);
      expect(await libEpic.isEpicboxListenerRunning(wallet: wallet), isFalse);
    });
  });
}
