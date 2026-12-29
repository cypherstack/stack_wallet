import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show VoidCallback;
import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/exceptions/wallet/node_tor_mismatch_config_exception.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/address.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/transaction.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/v2/transaction_v2.dart';
import 'package:stackwallet/models/node_model.dart';
import 'package:stackwallet/services/event_bus/events/global/node_connection_status_changed_event.dart';
import 'package:stackwallet/services/event_bus/events/global/refresh_percent_changed_event.dart';
import 'package:stackwallet/services/event_bus/events/global/tor_connection_status_changed_event.dart';
import 'package:stackwallet/services/event_bus/events/global/tor_status_changed_event.dart';
import 'package:stackwallet/services/event_bus/events/global/wallet_sync_status_changed_event.dart';
import 'package:stackwallet/services/event_bus/global_event_bus.dart';
import 'package:stackwallet/services/node_service.dart';
import 'package:stackwallet/utilities/stack_file_system.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/wallet/impl/zcash_wallet.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_account_session.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_wallet_persistence.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_wallet_state_controller.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

import '../support/isar_test_utils.dart';
import 'support/xelis_test_fakes.dart';
import 'support/zcash_test_coins.dart';
import 'support/zcash_transparent_fixture.dart';

List<Object?> _pools(TransactionV2 transaction) =>
    (jsonDecode(transaction.otherData!)
            as Map<String, dynamic>)[ZcashStackStateMapper.poolsKey]
        as List<Object?>;

class MutableZcashNodes extends Fake implements NodeService {
  MutableZcashNodes(this.primary);

  NodeModel primary;

  @override
  NodeModel? getPrimaryNodeFor({required CryptoCurrency currency}) => primary;
}

// A private synthetic block in the NU5 ruleset. WalletDb checks both
// the canonical block and the decoded transaction before crediting funds.
const _height = 2000000;

class WalletSessionClient implements ZcashLightwalletdClient {
  WalletSessionClient({
    required this.chainName,
    required this.tipHeight,
    this.beforeTipReturn,
    this.beforeClose,
  });

  final String chainName;
  final int tipHeight;
  final Future<void> Function()? beforeTipReturn;
  final Future<void> Function()? beforeClose;
  int infoCalls = 0;
  int tipCalls = 0;
  int closeCalls = 0;

  @override
  Future<zcash.LightdInfo> getInfo() async {
    infoCalls++;
    return zcash.LightdInfo(chainName: chainName);
  }

  @override
  Future<int> getTipHeight() async {
    tipCalls++;
    await beforeTipReturn?.call();
    return tipHeight;
  }

  @override
  Future<void> close() async {
    closeCalls++;
    await beforeClose?.call();
  }
}

class SyncWalletSessionClient extends WalletSessionClient
    implements ZcashLightwalletdSyncClient, ZcashLightwalletdTransparentClient {
  SyncWalletSessionClient({
    required super.chainName,
    required super.tipHeight,
    super.beforeTipReturn,
    super.beforeClose,
    this.restoredTransparentOutputs = const [],
    this.activeTransparentAddresses = const {},
    this.authenticatedTransparentTransactions = const [],
    this.transparentRefreshStarted,
    this.transparentRefreshRelease,
  });

  final List<
    ({
      zcash.ZcashTransparentReceiverScope scope,
      int childIndex,
      int valueZatoshis,
    })
  >
  restoredTransparentOutputs;
  final Set<String> activeTransparentAddresses;
  final List<ZcashAuthenticatedTransparentTransaction>
  authenticatedTransparentTransactions;
  late final _deposits = [
    for (final output in restoredTransparentOutputs)
      transparentTransfer({
        // Receiving at index 19 opens the next window for index 25.
        if (output.childIndex == 25)
          transparentReceiver(output.scope, 19): 10000,
        transparentReceiver(output.scope, output.childIndex):
            output.valueZatoshis - (output.childIndex == 25 ? 10000 : 0),
      }, tag: 1 + output.childIndex),
  ];
  final Completer<void>? transparentRefreshStarted;
  final Completer<void>? transparentRefreshRelease;
  bool failTip = false;
  int treeStateCalls = 0;
  int transparentRefreshCalls = 0;
  int? receivedMaxRangeSize;
  Set<String>? receivedKnownSpentOutpoints;
  int? receivedMaxUtxos;
  List<String>? queriedTransparentAddresses;
  List<zcash.ZcashTransparentReceiver>? queriedTransparentReceivers;
  final List<List<String>> transparentActivityQueries = [];
  final List<({int startHeight, int endHeight})> transparentActivityRanges = [];
  String transparentTipHash = '44' * 32;

  @override
  Future<ZcashTransparentActivityResult> getTransparentAddressActivity(
    List<String> addresses, {
    required int startHeight,
    required int chainHeight,
  }) async {
    transparentActivityQueries.add([...addresses]);
    transparentActivityRanges.add((
      startHeight: startHeight,
      endHeight: chainHeight,
    ));
    return ZcashTransparentActivityResult(
      activeAddresses: addresses
          .where(activeTransparentAddresses.contains)
          .toSet(),
      transactions: [...authenticatedTransparentTransactions, ..._deposits],
    );
  }

  @override
  Future<zcash.ZcashTransparentRefresh> getTransparentRefresh(
    zcash.ZcashTransparentState state, {
    int maxRangeSize = 1000,
    int? maxUtxos,
    Set<String> knownSpentOutpoints = const {},
  }) async {
    transparentRefreshCalls++;
    final started = transparentRefreshStarted;
    if (started != null && !started.isCompleted) started.complete();
    await transparentRefreshRelease?.future;
    receivedMaxRangeSize = maxRangeSize;
    receivedMaxUtxos = maxUtxos;
    receivedKnownSpentOutpoints = knownSpentOutpoints;
    queriedTransparentAddresses = state.addresses;
    queriedTransparentReceivers = state.receivers;
    return zcash.ZcashTransparentRefresh(
      network: state.network,
      accountFingerprint: state.accountFingerprint,
      queriedAddresses: state.addresses,
      chainHeight: tipHeight,
      chainTipHash: transparentTipHash,
      canonicalBlockHashes: {tipHeight: transparentTipHash},
      unspentOutputs: [
        for (final deposit in _deposits)
          ...transparentOutputs(deposit)
              .where((output) => state.addresses.contains(output.address)),
      ],
      observedSpends: const [],
    );
  }

  @override
  Future<int> getTipHeight() {
    if (failTip) throw StateError('test tip failure');
    return super.getTipHeight();
  }

  @override
  Future<({int height, String hash})> getTip() async =>
      (height: await getTipHeight(), hash: '');

  @override
  Future<String?> getBlockHash(int height) async => null;

  @override
  Future<zcash.ZcashLightwalletdScanSource> getBlockRange(
    int start,
    int end,
  ) async {
    if (start != _height || end != _height) {
      throw StateError('unexpected block request');
    }
    return transparentBlock(_height, transparentTipHash);
  }

  @override
  Future<zcash.TreeState> getTreeState(int height) async {
    treeStateCalls++;
    return zcash.TreeState(
      // The tip block is the one the transparent answer is for.
      hash: height == tipHeight
          ? transparentTipHash
          : '0000000000000000000000000000000000000000000000000000000000000000',
      height: height,
      time: 1,
    );
  }
}

NodeModel walletNode({required String host, required String id}) => NodeModel(
  host: host,
  port: 443,
  name: id,
  id: id,
  useSSL: true,
  enabled: true,
  coinName: 'zcash',
  isFailover: false,
  isDown: false,
  torEnabled: false,
  clearnetEnabled: true,
  isPrimary: true,
);

void main() {
  listZcashCoins(saplingActivationHeight: 1);
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(initializeTestIsar);
  late Directory root;

  setUpAll(() async {
    if (!(Platform.isWindows || Platform.isLinux || Platform.isMacOS)) {
      throw UnsupportedError('Run this storage scenario on a desktop host.');
    }
    root = await Directory.systemTemp.createTemp('stack_zcash_session_');
    StackFileSystem.setDesktopOverrideDir(root.path);
  });
  tearDownAll(() => root.delete(recursive: true));

  setUp(() async {
    await MainDB.instance.initMainDB();
    addTearDown(() async {
      if (MainDB.instance.isar.isOpen) await MainDB.instance.isar.close();
    });
  });

  test('the way to a node follows Tor, its kill switch and the node', () {
    final tor = (host: InternetAddress.loopbackIPv4, port: 9050);
    NodeModel node({required bool torEnabled, required bool clearnetEnabled}) =>
        NodeModel(
          host: 'lightwalletd.example',
          port: 443,
          name: 'fixture',
          id: 'fixture',
          useSSL: true,
          enabled: true,
          coinName: 'zcash',
          isFailover: false,
          isDown: false,
          torEnabled: torEnabled,
          clearnetEnabled: clearnetEnabled,
          isPrimary: true,
        );
    final both = node(torEnabled: true, clearnetEnabled: true);
    final torOnly = node(torEnabled: true, clearnetEnabled: false);
    final clearOnly = node(torEnabled: false, clearnetEnabled: true);
    ZcashProxy? route(
      NodeModel node, {
      required bool useTor,
      bool killSwitch = false,
      TorConnectionStatus status = TorConnectionStatus.connected,
    }) => ZcashWallet.torRoute(
      node: node,
      useTor: useTor,
      killSwitch: killSwitch,
      status: status,
      proxy: () => tor,
    );
    final mismatch = throwsA(isA<NodeTorMismatchConfigException>());

    // Tor in use and connected: through Tor, or not at all.
    expect(route(both, useTor: true), tor);
    expect(route(torOnly, useTor: true), tor);
    expect(() => route(clearOnly, useTor: true), mismatch);

    // Tor not in use: directly, or not at all.
    expect(route(both, useTor: false), isNull);
    expect(route(clearOnly, useTor: false), isNull);
    expect(() => route(torOnly, useTor: false), mismatch);

    // Tor in use and not connected: nothing with the kill switch, and
    // directly without it, as for the Electrum coins.
    for (final status in [
      TorConnectionStatus.connecting,
      TorConnectionStatus.disconnected,
    ]) {
      expect(
        () => route(both, useTor: true, killSwitch: true, status: status),
        throwsA(isA<ZcashTorNotConnectedException>()),
      );
      expect(route(both, useTor: true, status: status), isNull);
      expect(() => route(torOnly, useTor: true, status: status), mismatch);
    }
  });

  test('a change of the way to the node closes the connection at once and '
      'the wallet connects the new way', () async {
    final node = walletNode(host: 'https://route.example', id: 'route');
    final tor = (host: InternetAddress.loopbackIPv4, port: 9050);
    final endpoints = <ZcashEndpoint>[];
    final clients = <SyncWalletSessionClient>[];
    final wallet = await Wallet.create(
      walletInfo: WalletInfo(
        walletId: 'zcash-route-change',
        name: 'Zcash route fixture',
        mainAddressType: AddressType.zcashUnified,
        coinName: 'zcash',
      ),
      mainDB: MainDB.instance,
      secureStorageInterface: MemorySecrets(),
      nodeService: MutableZcashNodes(node),
      prefs: SessionPrefs(),
      mnemonic:
          'abandon abandon abandon abandon abandon abandon abandon abandon '
          'abandon abandon abandon about',
      mnemonicPassphrase: '',
    ) as ZcashWallet;
    wallet.configureAccountSessionFactory(
      (network) => ZcashAccountSession(
        network: network,
        clientFactory: (endpoint) {
          endpoints.add(endpoint);
          clients.add(
            SyncWalletSessionClient(chainName: 'main', tipHeight: 42),
          );
          return clients.last;
        },
      ),
    );
    ZcashProxy? route;
    wallet.configureRoute((_) => route);
    await wallet.init(isRestore: false);
    expect(endpoints.single.proxy, isNull);

    Future<void> settled() async {
      for (var turn = 0; turn < 200 && endpoints.length < 2; turn++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }

    // Tor connects, with the way unchanged: nothing happens.
    GlobalEventBus.instance.fire(
      TorConnectionStatusChangedEvent(TorConnectionStatus.connected, ''),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(clients.single.closeCalls, 0);

    // The user switches Tor on.
    route = tor;
    GlobalEventBus.instance.fire(
      TorPreferenceChangedEvent(status: TorStatus.enabled, message: ''),
    );
    await settled();
    expect(clients.first.closeCalls, 1);
    expect(endpoints, hasLength(2));
    expect(endpoints.last.proxy, tor);

    // A closed wallet no longer follows Tor.
    await wallet.exit();
    route = null;
    GlobalEventBus.instance.fire(
      TorPreferenceChangedEvent(status: TorStatus.disabled, message: ''),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(endpoints, hasLength(2));
  });

  test('a change of the way to the node while the wallet connects closes '
      'that connection', () async {
    final node = walletNode(host: 'https://connecting.example', id: 'conn');
    final tor = (host: InternetAddress.loopbackIPv4, port: 9050);
    final endpoints = <ZcashEndpoint>[];
    final held = Completer<void>();
    final wallet = await Wallet.create(
      walletInfo: WalletInfo(
        walletId: 'zcash-route-while-connecting',
        name: 'Zcash connecting fixture',
        mainAddressType: AddressType.zcashUnified,
        coinName: 'zcash',
        restoreHeight: 43,
      ),
      mainDB: MainDB.instance,
      secureStorageInterface: MemorySecrets(),
      nodeService: MutableZcashNodes(node),
      prefs: SessionPrefs(),
      mnemonic:
          'abandon abandon abandon abandon abandon abandon abandon abandon '
          'abandon abandon abandon about',
      mnemonicPassphrase: '',
    ) as ZcashWallet;
    wallet.configureAccountSessionFactory(
      (network) => ZcashAccountSession(
        network: network,
        clientFactory: (endpoint) {
          endpoints.add(endpoint);
          // The second connection is still being made when Tor comes back.
          return SyncWalletSessionClient(
            chainName: 'main',
            tipHeight: 42,
            beforeTipReturn: endpoints.length == 2 ? () => held.future : null,
          );
        },
      ),
    );
    ZcashProxy? route = tor;
    wallet.configureRoute((_) => route);
    await wallet.init(isRestore: true);
    await wallet.refresh();
    expect(endpoints.single.proxy, tor);

    Future<void> connections(int count) async {
      for (var turn = 0; turn < 200 && endpoints.length < count; turn++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }

    // Tor drops, and the wallet connects directly.
    route = null;
    GlobalEventBus.instance.fire(
      TorConnectionStatusChangedEvent(TorConnectionStatus.disconnected, ''),
    );
    await connections(2);
    expect(endpoints.last.proxy, isNull);

    // Tor is back before that connection is made.
    route = tor;
    GlobalEventBus.instance.fire(
      TorConnectionStatusChangedEvent(TorConnectionStatus.connected, ''),
    );
    held.complete();
    await connections(3);
    expect(endpoints, hasLength(3));
    expect(endpoints.last.proxy, tor);
    await wallet.exit();
  });

  test('switching the kill switch on closes a connection that does not go '
      'through Tor, and switching it off connects again', () async {
    final node = walletNode(host: 'https://kill.example', id: 'kill');
    final endpoints = <ZcashEndpoint>[];
    final clients = <SyncWalletSessionClient>[];
    final prefs = _KillSwitchPrefs();
    final wallet = await Wallet.create(
      walletInfo: WalletInfo(
        walletId: 'zcash-kill-switch',
        name: 'Zcash kill switch fixture',
        mainAddressType: AddressType.zcashUnified,
        coinName: 'zcash',
      ),
      mainDB: MainDB.instance,
      secureStorageInterface: MemorySecrets(),
      nodeService: MutableZcashNodes(node),
      prefs: prefs,
      mnemonic:
          'abandon abandon abandon abandon abandon abandon abandon abandon '
          'abandon abandon abandon about',
      mnemonicPassphrase: '',
    ) as ZcashWallet;
    wallet.configureAccountSessionFactory(
      (network) => ZcashAccountSession(
        network: network,
        clientFactory: (endpoint) {
          endpoints.add(endpoint);
          clients.add(
            SyncWalletSessionClient(chainName: 'main', tipHeight: 42),
          );
          return clients.last;
        },
      ),
    );
    // Tor is on and not connected: without the kill switch the node is
    // reached directly, and with it not at all.
    wallet.configureRoute((_) {
      if (prefs.torKillSwitch) throw StateError('Tor is not connected');
      return null;
    });
    await wallet.init(isRestore: false);
    expect(endpoints.single.proxy, isNull);

    // Another setting changes: nothing happens.
    prefs.tellListeners();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(clients.single.closeCalls, 0);

    prefs.killSwitch = true;
    for (var turn = 0; turn < 200 && clients.single.closeCalls == 0; turn++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(clients.single.closeCalls, 1);
    // And no connection is made in its place.
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(endpoints, hasLength(1));

    // Off again, the node is reached directly, as before, and the wallet
    // connects again.
    prefs.killSwitch = false;
    for (var turn = 0; turn < 200 && endpoints.length < 2; turn++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(endpoints, hasLength(2));
    expect(endpoints.last.proxy, isNull);

    // A closed wallet no longer follows it.
    await wallet.exit();
    expect(prefs.listeners, isEmpty);
  });

  test('each wallet reaches the node through Tor on circuits of its own, '
      'and keeps them', () async {
    final node = walletNode(host: 'https://isolated.example', id: 'isolated');
    final tor = (host: InternetAddress.loopbackIPv4, port: 9050);
    ZcashProxy? route = tor;
    Future<ZcashWallet> open(
      String id,
      MemorySecrets secrets,
      List<ZcashEndpoint> endpoints, {
      bool again = false,
    }) async {
      final wallet =
          (again
                  ? await Wallet.load(
                      walletId: id,
                      mainDB: MainDB.instance,
                      secureStorageInterface: secrets,
                      nodeService: MutableZcashNodes(node),
                      prefs: SessionPrefs(),
                    )
                  : await Wallet.create(
                      walletInfo: WalletInfo(
                        walletId: id,
                        name: 'Zcash $id fixture',
                        mainAddressType: AddressType.zcashUnified,
                        coinName: 'zcash',
                        restoreHeight: 43,
                      ),
                      mainDB: MainDB.instance,
                      secureStorageInterface: secrets,
                      nodeService: MutableZcashNodes(node),
                      prefs: SessionPrefs(),
                      mnemonic:
                          'abandon abandon abandon abandon abandon abandon '
                          'abandon abandon abandon abandon abandon about',
                      mnemonicPassphrase: '',
                    ))
              as ZcashWallet;
      wallet.configureAccountSessionFactory(
        (network) => ZcashAccountSession(
          network: network,
          clientFactory: (endpoint) {
            endpoints.add(endpoint);
            return SyncWalletSessionClient(chainName: 'main', tipHeight: 42);
          },
          requestTimeout: const Duration(milliseconds: 100),
        ),
      );
      wallet.configureRoute((_) => route);
      await wallet.init();
      return wallet;
    }

    final firstSecrets = MemorySecrets();
    final first = <ZcashEndpoint>[];
    final second = <ZcashEndpoint>[];
    var wallet = await open('zcash-isolated-a', firstSecrets, first);
    final other = await open('zcash-isolated-b', MemorySecrets(), second);
    await wallet.updateChainHeight();
    await other.updateChainHeight();

    // Random, and another for each wallet.
    final isolation = first.single.isolation;
    expect(isolation, matches(RegExp(r'^[0-9a-f]{32}$')));
    expect(second.single.isolation, matches(RegExp(r'^[0-9a-f]{32}$')));
    expect(second.single.isolation, isNot(isolation));
    // Kept with the wallet's keys, which go with it when it is deleted.
    final key = zcashTorIsolationKey(wallet.walletId);
    expect(firstSecrets.values[key], isolation);
    expect(zcashWalletPersistenceKeys(wallet.walletId), contains(key));

    // The same when the wallet connects again, and once it is opened again.
    await wallet.updateNode();
    expect(first, hasLength(2));
    expect(first.last.isolation, isolation);
    await wallet.exit();
    wallet = await open('zcash-isolated-a', firstSecrets, first, again: true);
    await wallet.updateChainHeight();
    expect(first, hasLength(3));
    expect(first.last.isolation, isolation);

    // A direct connection has none.
    route = null;
    await other.updateNode();
    expect(second.last.proxy, isNull);
    expect(second.last.isolation, isNull);
    await wallet.exit();
    await other.exit();
  });

  test(
    'new wallet persists the validated next lightwalletd height before sync',
    () async {
      final node = walletNode(host: 'https://birthday.example', id: 'birthday');
      final client = SyncWalletSessionClient(chainName: 'main', tipHeight: 42);
      final wallet = await Wallet.create(
        walletInfo: WalletInfo(
          walletId: 'zcash-new-wallet-birthday',
          name: 'Zcash birthday fixture',
          mainAddressType: AddressType.zcashUnified,
          coinName: 'zcash',
        ),
        mainDB: MainDB.instance,
        secureStorageInterface: MemorySecrets(),
        nodeService: MutableZcashNodes(node),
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

      await wallet.init(isRestore: false);

      expect(wallet.info.restoreHeight, 43);
      expect(
        (await MainDB.instance.isar.walletInfo
                .where()
                .walletIdEqualTo(wallet.walletId)
                .findFirst())
            ?.restoreHeight,
        43,
      );
      // The connection that found the birthday is kept for the first sync.
      expect(client.treeStateCalls, 1);
      await wallet.updateChainHeight();
      expect(client.treeStateCalls, 1);
      expect(client.closeCalls, 0);
      await wallet.exit();
    },
  );

  test(
    'restore without a positive birthday fails before node access',
    () async {
      final node = walletNode(host: 'https://restore.example', id: 'restore');
      final client = SyncWalletSessionClient(chainName: 'main', tipHeight: 42);
      final wallet = await Wallet.create(
        walletInfo: WalletInfo(
          walletId: 'zcash-missing-restore-birthday',
          name: 'Zcash missing birthday fixture',
          mainAddressType: AddressType.zcashUnified,
          coinName: 'zcash',
        ),
        mainDB: MainDB.instance,
        secureStorageInterface: MemorySecrets(),
        nodeService: MutableZcashNodes(node),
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

      await expectLater(
        wallet.init(isRestore: true),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('explicit positive block height'),
          ),
        ),
      );

      expect(client.infoCalls, 0);
      expect(client.tipCalls, 0);
      expect(client.closeCalls, 0);
      await wallet.exit();
    },
  );

  test('new wallet rejects an out-of-range lightwalletd tip', () async {
    final node = walletNode(host: 'https://invalid-tip.example', id: 'bad-tip');
    final client = SyncWalletSessionClient(chainName: 'main', tipHeight: -1);
    final wallet = await Wallet.create(
      walletInfo: WalletInfo(
        walletId: 'zcash-invalid-tip-birthday',
        name: 'Zcash invalid tip fixture',
        mainAddressType: AddressType.zcashUnified,
        coinName: 'zcash',
      ),
      mainDB: MainDB.instance,
      secureStorageInterface: MemorySecrets(),
      nodeService: MutableZcashNodes(node),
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

    await expectLater(
      wallet.init(isRestore: false),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          contains('lightwalletd tip must be between'),
        ),
      ),
    );

    expect(wallet.info.restoreHeight, 0);
    expect(client.closeCalls, 1);
    await wallet.exit();
    expect(client.closeCalls, 1);
  });

  test(
    'wallet init, updateNode, ping, and exit own one account session',
    () async {
      final firstNode = walletNode(host: 'https://first.example', id: 'first');
      final secondNode = walletNode(
        host: 'https://second.example',
        id: 'second',
      );
      final nodes = MutableZcashNodes(firstNode);
      final clients = [
        SyncWalletSessionClient(chainName: 'main', tipHeight: 42),
        SyncWalletSessionClient(chainName: 'main', tipHeight: 43),
      ];
      final openedEndpoints = <ZcashEndpoint>[];

      final wallet = await Wallet.create(
        walletInfo: WalletInfo(
          walletId: 'zcash-session',
          name: 'Zcash session fixture',
          mainAddressType: AddressType.zcashUnified,
          coinName: 'zcash',
          restoreHeight: 43,
        ),
        mainDB: MainDB.instance,
        secureStorageInterface: MemorySecrets(),
        nodeService: nodes,
        prefs: SessionPrefs(),
        mnemonic:
            'abandon abandon abandon abandon abandon abandon abandon abandon '
            'abandon abandon abandon about',
        mnemonicPassphrase: '',
      ) as ZcashWallet;
      wallet.configureAccountSessionFactory(
        (network) => ZcashAccountSession(
          network: network,
          clientFactory: (endpoint) {
            openedEndpoints.add(endpoint);
            return clients[openedEndpoints.length - 1];
          },
          requestTimeout: const Duration(milliseconds: 100),
        ),
      );

      // A wallet with a birthday opens without its node.
      await wallet.init(isRestore: true);
      expect(wallet.accountSessionGeneration, 0);
      expect(openedEndpoints, isEmpty);

      expect(await wallet.pingCheck(), isTrue);
      expect(wallet.accountSessionGeneration, 1);
      expect(openedEndpoints.single.host, 'first.example');
      expect(await wallet.pingCheck(), isTrue);
      expect(clients.first.infoCalls, 2);
      expect(clients.first.tipCalls, 2);

      nodes.primary = secondNode;
      await wallet.updateNode();
      expect(wallet.accountSessionGeneration, 2);
      expect(openedEndpoints.last.host, 'second.example');
      expect(clients.first.closeCalls, 1);
      expect(await wallet.pingCheck(), isTrue);

      await wallet.exit();
      await wallet.exit();
      expect(clients.first.closeCalls, 1);
      expect(clients.last.closeCalls, 1);
    },
  );

  test('new wallet init failure after readiness closes the account '
      'session', () async {
    final nodes = MutableZcashNodes(
      walletNode(host: 'https://ready.example', id: 'ready'),
    );
    final client = WalletSessionClient(
      chainName: 'main',
      tipHeight: 42,
      beforeTipReturn: () async {
        await MainDB.instance.isar.close();
      },
    );
    final wallet = await Wallet.create(
      walletInfo: WalletInfo(
        walletId: 'zcash-init-rollback',
        name: 'Zcash init rollback fixture',
        mainAddressType: AddressType.zcashUnified,
        coinName: 'zcash',
      ),
      mainDB: MainDB.instance,
      secureStorageInterface: MemorySecrets(),
      nodeService: nodes,
      prefs: SessionPrefs(),
      mnemonic:
          'abandon abandon abandon abandon abandon abandon abandon abandon '
          'abandon abandon abandon about',
      mnemonicPassphrase: '',
    ) as ZcashWallet;
    wallet.configureAccountSessionFactory(
      (network) => ZcashAccountSession(
        network: network,
        clientFactory: (_) => client,
        requestTimeout: const Duration(milliseconds: 100),
      ),
    );

    await expectLater(wallet.init(isRestore: false), throwsA(anything));

    expect(client.infoCalls, 1);
    expect(client.tipCalls, 1);
    expect(client.closeCalls, 1);
    await wallet.exit();
    expect(client.closeCalls, 1);
  });

  test('sync hooks share state and update Stack caches', () async {
    final node = walletNode(host: 'https://sync.example', id: 'sync');
    final client = SyncWalletSessionClient(chainName: 'main', tipHeight: 42);
    final wallet = await Wallet.create(
      walletInfo: WalletInfo(
        walletId: 'zcash-sync-hooks',
        name: 'Zcash sync hooks fixture',
        mainAddressType: AddressType.zcashUnified,
        coinName: 'zcash',
        restoreHeight: 43,
      ),
      mainDB: MainDB.instance,
      secureStorageInterface: MemorySecrets(),
      nodeService: MutableZcashNodes(node),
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
    await wallet.init(isRestore: true);

    await wallet.updateChainHeight();
    await Future.wait([wallet.updateTransactions(), wallet.updateBalance()]);

    expect(wallet.info.cachedChainHeight, 42);
    expect(wallet.info.cachedBalance.total.raw, BigInt.zero);
    expect(await wallet.updateUTXOs(), isFalse);
    // One to open the connection and one for the sync, which the three
    // updates of a refresh share.
    expect(client.tipCalls, 2);

    // The next refresh syncs again.
    await wallet.updateChainHeight();
    await Future.wait([wallet.updateTransactions(), wallet.updateBalance()]);
    expect(client.tipCalls, 3);
    await wallet.exit();
  });

  test('closing a wallet during the scan of a restore stops the scan and '
      'stores nothing of it', () async {
    final refreshStarted = Completer<void>();
    final releaseRefresh = Completer<void>();
    final node = walletNode(
      host: 'https://cancel-recovery.example',
      id: 'cancel-recovery',
    );
    final client = SyncWalletSessionClient(
      chainName: 'main',
      tipHeight: _height,
      restoredTransparentOutputs: const [
        (
          scope: zcash.ZcashTransparentReceiverScope.external,
          childIndex: 0,
          valueZatoshis: 75000,
        ),
      ],
      transparentRefreshStarted: refreshStarted,
      transparentRefreshRelease: releaseRefresh,
    );
    final wallet = await Wallet.create(
      walletInfo: WalletInfo(
        walletId: 'zcash-cancel-recovery',
        name: 'Zcash cancellation fixture',
        mainAddressType: AddressType.zcashUnified,
        coinName: 'zcash',
        restoreHeight: _height,
      ),
      mainDB: MainDB.instance,
      secureStorageInterface: MemorySecrets(),
      nodeService: MutableZcashNodes(node),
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
    await wallet.init(isRestore: true);
    final initialTotal = wallet.info.cachedBalance.total.raw;
    final initialSpendable = wallet.info.cachedBalance.spendable.raw;
    final initialHeight = wallet.info.cachedChainHeight;

    // The restore returns once the node answers. The scan is the refresh
    // it starts, which the views do not wait for.
    await wallet.recover(isRescan: false).timeout(const Duration(seconds: 20));
    await refreshStarted.future.timeout(const Duration(seconds: 20));

    await wallet.exit().timeout(const Duration(seconds: 1));

    expect(client.closeCalls, 1);
    expect(wallet.accountSessionGeneration, 0);
    releaseRefresh.complete();
    await wallet.refresh();
    expect(
      await MainDB.instance.isar.transactionV2s
          .where()
          .walletIdEqualTo(wallet.walletId)
          .count(),
      0,
    );
    expect(wallet.info.cachedBalance.total.raw, initialTotal);
    expect(wallet.info.cachedBalance.spendable.raw, initialSpendable);
    expect(wallet.info.cachedChainHeight, initialHeight);

    // Opened again, the wallet connects the next time it needs the node.
    await wallet.init();
    expect(await wallet.pingCheck(), isTrue);
    expect(wallet.accountSessionGeneration, isNonZero);
    await wallet.exit();
    expect(client.closeCalls, 2);
    expect(wallet.accountSessionGeneration, 0);
  });

  test('a rescan stops the scan in progress and does not wait for what it '
      'would find', () async {
    final refreshStarted = Completer<void>();
    final releaseRefresh = Completer<void>();
    final client = SyncWalletSessionClient(
      chainName: 'main',
      tipHeight: _height,
      restoredTransparentOutputs: const [
        (
          scope: zcash.ZcashTransparentReceiverScope.external,
          childIndex: 0,
          valueZatoshis: 75000,
        ),
      ],
      transparentRefreshStarted: refreshStarted,
      transparentRefreshRelease: releaseRefresh,
    );
    final wallet = await Wallet.create(
      walletInfo: WalletInfo(
        walletId: 'zcash-rescan-during-scan',
        name: 'Zcash rescan fixture',
        mainAddressType: AddressType.zcashUnified,
        coinName: 'zcash',
        restoreHeight: _height,
      ),
      mainDB: MainDB.instance,
      secureStorageInterface: MemorySecrets(),
      nodeService: MutableZcashNodes(
        walletNode(host: 'https://rescan-scan.example', id: 'rescan-scan'),
      ),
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
    await wallet.init(isRestore: true);
    final initialTotal = wallet.info.cachedBalance.total.raw;

    // The scan of the restore is under way, at a request to the node.
    await wallet.recover(isRescan: false).timeout(const Duration(seconds: 20));
    await refreshStarted.future.timeout(const Duration(seconds: 20));

    final rescan = wallet.recover(isRescan: true);
    releaseRefresh.complete();
    await rescan.timeout(const Duration(seconds: 20));
    // The first scan stopped at its next step and stored nothing.
    expect(wallet.info.cachedBalance.total.raw, initialTotal);

    // The scan the rescan starts finds the funds.
    await wallet.refreshMutex.protect(() async {});
    await wallet.refresh();
    expect(client.transparentRefreshCalls, greaterThanOrEqualTo(2));
    expect(wallet.info.cachedBalance.total.raw, BigInt.from(75000));
    await wallet.exit();
  });

  test('a transaction that pays the wallet nothing does not widen the '
      'receivers past the ones the wallet database follows', () async {
    const mnemonic =
        'abandon abandon abandon abandon abandon abandon abandon abandon '
        'abandon abandon abandon about';
    const receiver = transparentReceiver;
    const external = zcash.ZcashTransparentReceiverScope.external;
    final nodes = MutableZcashNodes(
      walletNode(host: 'https://spend-only.example', id: 'spend-only'),
    );
    // The node has a transaction at the eleventh address, the spend of a
    // coin from before the restore height, and a deposit to the
    // twenty-third. The wallet database widens its receivers on a receipt
    // only, so it has no twenty-third to place that deposit at.
    final client = SyncWalletSessionClient(
      chainName: 'main',
      tipHeight: _height,
      activeTransparentAddresses: {receiver(external, 10)},
      restoredTransparentOutputs: const [
        (scope: external, childIndex: 22, valueZatoshis: 75000),
      ],
    );
    final wallet = await Wallet.create(
      walletInfo: WalletInfo(
        walletId: 'zcash-transparent-spend-only',
        name: 'Zcash spend-only fixture',
        mainAddressType: AddressType.zcashUnified,
        coinName: 'zcash',
        restoreHeight: _height,
      ),
      mainDB: MainDB.instance,
      secureStorageInterface: MemorySecrets(),
      nodeService: nodes,
      prefs: SessionPrefs(),
      mnemonic: mnemonic,
      mnemonicPassphrase: '',
    ) as ZcashWallet;
    wallet.configureAccountSessionFactory(
      (network) =>
          ZcashAccountSession(network: network, clientFactory: (_) => client),
    );
    await wallet.init(isRestore: true);

    await wallet.recover(isRescan: false);
    await wallet.refresh();

    // The sync goes on. The deposit is one a restore from an earlier height
    // finds, as it finds the coin that was spent.
    expect(wallet.info.cachedChainHeight, _height);
    expect(
      client.transparentActivityQueries.expand((query) => query),
      isNot(contains(receiver(external, 22))),
    );
    expect(wallet.info.cachedBalance.total.raw, BigInt.zero);
    await wallet.exit();
  });

  test('transparent receiver refresh reaches balance and history', () async {
    const mnemonic =
        'abandon abandon abandon abandon abandon abandon abandon abandon '
        'abandon abandon abandon about';
    const receiver = transparentReceiver;
    final node = walletNode(
      host: 'https://transparent.example',
      id: 'transparent',
    );
    final nodes = MutableZcashNodes(node);
    final secrets = MemorySecrets();
    final client = SyncWalletSessionClient(
      chainName: 'main',
      tipHeight: _height,
      activeTransparentAddresses: {
        receiver(zcash.ZcashTransparentReceiverScope.external, 19),
        receiver(zcash.ZcashTransparentReceiverScope.external, 25),
        receiver(zcash.ZcashTransparentReceiverScope.internal, 4),
      },
      restoredTransparentOutputs: const [
        (
          scope: zcash.ZcashTransparentReceiverScope.external,
          childIndex: 25,
          valueZatoshis: 75000,
        ),
        (
          scope: zcash.ZcashTransparentReceiverScope.internal,
          childIndex: 4,
          valueZatoshis: 50000,
        ),
      ],
    );
    final wallet = await Wallet.create(
      walletInfo: WalletInfo(
        walletId: 'zcash-transparent',
        name: 'Zcash transparent fixture',
        mainAddressType: AddressType.zcashUnified,
        coinName: 'zcash',
        restoreHeight: _height,
      ),
      mainDB: MainDB.instance,
      secureStorageInterface: secrets,
      nodeService: nodes,
      prefs: SessionPrefs(),
      mnemonic: mnemonic,
      mnemonicPassphrase: '',
    ) as ZcashWallet;
    wallet.configureAccountSessionFactory(
      (network) =>
          ZcashAccountSession(network: network, clientFactory: (_) => client),
    );
    await wallet.init(isRestore: true);

    await wallet.recover(isRescan: false);
    await wallet.refresh();

    expect(client.transparentRefreshCalls, 1);
    expect(client.receivedMaxRangeSize, 1000);
    // Every unspent coin, a page at a time.
    expect(client.receivedMaxUtxos, isNull);
    final transparentRows =
        (await MainDB.instance.getAddresses(wallet.walletId).findAll()).where(
          (row) => row.type == AddressType.p2pkh,
        );
    expect(transparentRows, hasLength(1));
    expect(client.queriedTransparentAddresses, hasLength(71));
    expect(client.transparentActivityQueries, hasLength(3));
    expect(
      client.transparentActivityRanges,
      everyElement((startHeight: _height, endHeight: _height)),
    );
    expect(
      client.queriedTransparentReceivers,
      containsAll([
        isA<zcash.ZcashTransparentReceiver>()
            .having(
              (receiver) => receiver.scope,
              'scope',
              zcash.ZcashTransparentReceiverScope.external,
            )
            .having((receiver) => receiver.childIndex, 'childIndex', 25),
        isA<zcash.ZcashTransparentReceiver>()
            .having(
              (receiver) => receiver.scope,
              'scope',
              zcash.ZcashTransparentReceiverScope.internal,
            )
            .having((receiver) => receiver.childIndex, 'childIndex', 4),
      ]),
    );
    expect(wallet.info.cachedBalance.total.raw, BigInt.from(125000));
    expect(wallet.info.cachedBalance.spendable.raw, BigInt.zero);
    final transactions = await MainDB.instance.isar.transactionV2s
        .where()
        .walletIdEqualTo(wallet.walletId)
        .findAll();
    expect(transactions, hasLength(2));
    expect(transactions.map(_pools), everyElement(equals(['transparent'])));
    expect(transactions.every((tx) => tx.timestamp == 1700000000), isTrue);
    // The wallet does not know the external prevout values.
    expect(transactions.every(ZcashStackStateMapper.isFeeUnknown), isTrue);

    // A transparent answer from another block at the same height is left
    // for the next refresh: what the wallet has of its coins stays.
    client.transparentTipHash = '55' * 32;
    await wallet.updateChainHeight();
    final retained =
        (await MainDB.instance.isar.transactionV2s
                .where()
                .walletIdEqualTo(wallet.walletId)
                .findAll())
            .first;
    expect(retained.blockHash, '44' * 32);
    expect(wallet.info.cachedBalance.total.raw, BigInt.from(125000));
    await wallet.exit();

    final restartClient = SyncWalletSessionClient(
      chainName: 'main',
      tipHeight: _height,
      activeTransparentAddresses: {
        receiver(zcash.ZcashTransparentReceiverScope.external, 19),
        receiver(zcash.ZcashTransparentReceiverScope.external, 25),
        receiver(zcash.ZcashTransparentReceiverScope.internal, 4),
      },
      restoredTransparentOutputs: const [
        (
          scope: zcash.ZcashTransparentReceiverScope.external,
          childIndex: 25,
          valueZatoshis: 75000,
        ),
        (
          scope: zcash.ZcashTransparentReceiverScope.internal,
          childIndex: 4,
          valueZatoshis: 50000,
        ),
      ],
    );
    final reopened = await Wallet.load(
      walletId: wallet.walletId,
      mainDB: MainDB.instance,
      secureStorageInterface: secrets,
      nodeService: nodes,
      prefs: SessionPrefs(),
    ) as ZcashWallet;
    reopened.configureAccountSessionFactory(
      (network) => ZcashAccountSession(
        network: network,
        clientFactory: (_) => restartClient,
      ),
    );
    await reopened.init(isRestore: false);
    await reopened.recover(isRescan: false);
    await reopened.refresh();

    expect(restartClient.treeStateCalls, 0);
    expect(restartClient.transparentRefreshCalls, 1);
    expect(restartClient.queriedTransparentAddresses, hasLength(71));
    // The authenticated history frontier is durable, so reopening at the
    // same tip refreshes the UTXO snapshot without re-querying raw history.
    expect(restartClient.transparentActivityQueries, isEmpty);
    expect(restartClient.transparentActivityRanges, isEmpty);
    expect(reopened.info.cachedBalance.total.raw, BigInt.from(125000));

    await reopened.recover(isRescan: true);
    await reopened.refresh();

    // A rescan starts from the tree state that the database keeps.
    expect(restartClient.treeStateCalls, 0);
    expect(restartClient.transparentRefreshCalls, 2);
    expect(restartClient.queriedTransparentAddresses, hasLength(71));
    expect(restartClient.transparentActivityQueries, hasLength(1));
    expect(restartClient.transparentActivityRanges.single, (
      startHeight: _height,
      endHeight: _height,
    ));
    expect(reopened.info.cachedBalance.total.raw, BigInt.from(125000));
    await reopened.exit();
  });

  test(
    'restore reconstructs fully-spent transparent transaction history',
    () async {
      const mnemonic =
          'abandon abandon abandon abandon abandon abandon abandon abandon '
          'abandon abandon abandon about';
      final seed = zcash.nativeMnemonicToSeed(mnemonic);
      final viewing = zcash
          .deriveNativeViewingKeys(
            seedHex: seed.seedHex,
            network: zcash.ZcashNetwork.mainnet,
          )
          .transparent;
      final address = zcash.deriveNativeTransparentAddressFromViewingKey(
        viewingKeyHex: viewing.externalIvk!,
        network: zcash.ZcashNetwork.mainnet,
        childIndex: 0,
        scope: zcash.ZcashTransparentKeyScope.external,
      );
      final receive = transparentTransfer({address: 125000});
      final receiveTxid = receive.summary.txid;
      final spend = transparentTransfer({null: 124000}, prevout: receiveTxid);
      final spendTxid = spend.summary.txid;
      final authenticated = [receive, spend];
      final client = SyncWalletSessionClient(
        chainName: 'main',
        tipHeight: _height,
        activeTransparentAddresses: {address},
        authenticatedTransparentTransactions: authenticated,
      );
      final nodes = MutableZcashNodes(
        walletNode(host: 'https://history.example', id: 'history'),
      );
      final wallet = await Wallet.create(
        walletInfo: WalletInfo(
          walletId: 'zcash-fully-spent-history',
          name: 'Zcash fully spent history fixture',
          mainAddressType: AddressType.zcashUnified,
          coinName: 'zcash',
          restoreHeight: _height,
        ),
        mainDB: MainDB.instance,
        secureStorageInterface: MemorySecrets(),
        nodeService: nodes,
        prefs: SessionPrefs(),
        mnemonic: mnemonic,
        mnemonicPassphrase: '',
      ) as ZcashWallet;
      wallet.configureAccountSessionFactory(
        (network) =>
            ZcashAccountSession(network: network, clientFactory: (_) => client),
      );
      await wallet.init(isRestore: true);
      await wallet.recover(isRescan: false);
      await wallet.refresh();

      // The spend is in the history read by address, so the transparent
      // refresh need not look for it in the blocks.
      expect(
        client.receivedKnownSpentOutpoints,
        contains('${zcash.reverseTxidByteOrder(receiveTxid)}:0'),
      );
      expect(wallet.info.cachedBalance.total.raw, BigInt.zero);
      final history = await MainDB.instance.isar.transactionV2s
          .where()
          .walletIdEqualTo(wallet.walletId)
          .findAll();
      expect(history, hasLength(2));
      expect(
        history.map((row) => row.txid),
        containsAll([receiveTxid, spendTxid]),
      );
      expect(
        history
            .singleWhere((row) => row.txid == receiveTxid)
            .getAmountReceivedInThisWallet(fractionDigits: 8)
            .raw,
        BigInt.from(125000),
      );
      final sent = history.singleWhere((row) => row.txid == spendTxid);
      expect(
        sent
            .getAmountSentFromThisWallet(fractionDigits: 8, subtractFee: false)
            .raw,
        BigInt.from(125000),
      );
      // This prevout is ours. WalletDb knows the spent value and the fee.
      expect(sent.getFee(fractionDigits: 8).raw, BigInt.from(1000));
      expect(history.map(_pools), everyElement(['transparent']));
      await wallet.exit();
    },
  );

  test('restore syncs in place and rescan restarts at the birthday', () async {
    final node = walletNode(host: 'https://rescan.example', id: 'rescan');
    final client = SyncWalletSessionClient(chainName: 'main', tipHeight: 42);
    final wallet = await Wallet.create(
      walletInfo: WalletInfo(
        walletId: 'zcash-rescan',
        name: 'Zcash rescan fixture',
        mainAddressType: AddressType.zcashUnified,
        coinName: 'zcash',
        restoreHeight: 43,
      ),
      mainDB: MainDB.instance,
      secureStorageInterface: MemorySecrets(),
      nodeService: MutableZcashNodes(node),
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
    await wallet.init(isRestore: true);
    expect(client.treeStateCalls, 0);

    await wallet.recover(isRescan: false);
    await wallet.refresh();
    expect(client.treeStateCalls, 1);
    expect(client.transparentRefreshCalls, 1);
    expect(wallet.info.cachedChainHeight, 42);

    await MainDB.instance.updateOrPutTransactionV2s([
      TransactionV2(
        walletId: wallet.walletId,
        blockHash: 'stale-block',
        hash: 'stale-hash',
        txid: 'stale-txid',
        timestamp: 1,
        height: 1,
        inputs: const [],
        outputs: const [],
        version: 1,
        type: TransactionType.incoming,
        subType: TransactionSubType.none,
        otherData: null,
      ),
    ]);
    final receiversBefore = await MainDB.instance
        .getAddresses(wallet.walletId)
        .findAll();

    await wallet.recover(isRescan: true);
    await wallet.refresh();

    // The database keeps the tree state of the birthday.
    expect(client.treeStateCalls, 1);
    expect(client.transparentRefreshCalls, 2);
    expect(
      await MainDB.instance.isar.transactionV2s
          .where()
          .walletIdEqualTo(wallet.walletId)
          .findAll(),
      isEmpty,
    );
    final receiversAfter = await MainDB.instance
        .getAddresses(wallet.walletId)
        .findAll();
    expect(
      receiversAfter.map(
        (row) => (row.value, row.type, row.subType, row.derivationIndex),
      ),
      unorderedEquals(
        receiversBefore.map(
          (row) => (row.value, row.type, row.subType, row.derivationIndex),
        ),
      ),
    );
    expect(wallet.info.cachedChainHeight, 42);
    expect(wallet.info.cachedBalance.total.raw, BigInt.zero);

    await MainDB.instance.updateOrPutTransactionV2s([
      TransactionV2(
        walletId: wallet.walletId,
        blockHash: 'last-known-block',
        hash: 'last-known-hash',
        txid: 'last-known-txid',
        timestamp: 2,
        height: 2,
        inputs: const [],
        outputs: const [],
        version: 1,
        type: TransactionType.incoming,
        subType: TransactionSubType.none,
        otherData: null,
      ),
    ]);
    client.failTip = true;

    // The rescan forgets what was scanned and starts over. The scan cannot
    // reach the node, so what the wallet shows stays as it was.
    await wallet.recover(isRescan: true);
    await wallet.refresh();

    expect(
      await MainDB.instance.isar.transactionV2s
          .where()
          .txidWalletIdEqualTo('last-known-txid', wallet.walletId)
          .findFirst(),
      isNotNull,
    );
    expect(wallet.info.cachedChainHeight, 42);
    await wallet.exit();
  });

  test(
    'a rescan refuses an unreadable database with unknown reservations',
    () async {
      final node = walletNode(host: 'https://corrupt.example', id: 'corrupt');
      final client = SyncWalletSessionClient(chainName: 'main', tipHeight: 42);
      final secrets = MemorySecrets();
      Future<ZcashWallet> open() async {
        final wallet = await Wallet.load(
          walletId: 'zcash-rescan-corrupt',
          mainDB: MainDB.instance,
          secureStorageInterface: secrets,
          nodeService: MutableZcashNodes(node),
          prefs: SessionPrefs(),
        ) as ZcashWallet;
        wallet.configureAccountSessionFactory(
          (network) => ZcashAccountSession(
            network: network,
            clientFactory: (_) => client,
          ),
        );
        return wallet;
      }

      final created = await Wallet.create(
        walletInfo: WalletInfo(
          walletId: 'zcash-rescan-corrupt',
          name: 'Zcash corrupt state fixture',
          mainAddressType: AddressType.zcashUnified,
          coinName: 'zcash',
          restoreHeight: 43,
        ),
        mainDB: MainDB.instance,
        secureStorageInterface: secrets,
        nodeService: MutableZcashNodes(node),
        prefs: SessionPrefs(),
        mnemonic:
            'abandon abandon abandon abandon abandon abandon abandon '
            'abandon abandon abandon abandon about',
        mnemonicPassphrase: '',
      ) as ZcashWallet;
      created.configureAccountSessionFactory(
        (network) =>
            ZcashAccountSession(network: network, clientFactory: (_) => client),
      );
      await created.init(isRestore: true);
      await created.recover(isRescan: false);
      await created.refresh();
      expect(client.treeStateCalls, 1);
      await created.exit();

      final state = File(
        zcashWalletPersistencePath(
          applicationRoot: await StackFileSystem.applicationRootDirectory(),
          walletId: 'zcash-rescan-corrupt',
          suffix: zcashWalletDatabaseSuffix,
        ),
      );
      expect(state.existsSync(), isTrue);
      state.writeAsStringSync('{"version": 1, "ciphertext": "AAAA"}');

      final wallet = await open();
      await wallet.init();
      // A damaged wallet database may contain a pending transaction.
      final unavailable = throwsA(isA<ZcashStatePersistenceException>());
      await expectLater(wallet.updateChainHeight(), unavailable);
      await expectLater(wallet.recover(isRescan: true), unavailable);
      expect(client.treeStateCalls, 1);
      expect(state.readAsStringSync(), '{"version": 1, "ciphertext": "AAAA"}');
      await wallet.exit();
    },
  );

  Future<ZcashWallet> syncWallet(
    String id,
    ZcashLightwalletdClient Function(ZcashEndpoint endpoint) clientFactory, {
    int restoreHeight = 43,
    MutableZcashNodes? nodes,
    SessionPrefs? prefs,
  }) async {
    final wallet = await Wallet.create(
      walletInfo: WalletInfo(
        walletId: id,
        name: 'Zcash $id fixture',
        mainAddressType: AddressType.zcashUnified,
        coinName: 'zcash',
        restoreHeight: restoreHeight,
      ),
      mainDB: MainDB.instance,
      secureStorageInterface: MemorySecrets(),
      nodeService:
          nodes ??
          MutableZcashNodes(walletNode(host: 'https://$id.example', id: id)),
      prefs: prefs ?? SessionPrefs(),
      mnemonic:
          'abandon abandon abandon abandon abandon abandon abandon abandon '
          'abandon abandon abandon about',
      mnemonicPassphrase: '',
    ) as ZcashWallet;
    wallet.configureAccountSessionFactory(
      (network) => ZcashAccountSession(
        network: network,
        clientFactory: clientFactory,
        requestTimeout: const Duration(milliseconds: 100),
      ),
    );
    return wallet;
  }

  test('a wallet opens on a node a few blocks behind its birthday, where a '
      'restore would not', () async {
    // The birthday was read from a node at block 42. This one is two blocks
    // behind it.
    final lagging = SyncWalletSessionClient(chainName: 'main', tipHeight: 40);
    final opened = await syncWallet('zcash-open-lagging', (_) => lagging);
    await opened.init();
    await expectLater(opened.updateChainHeight(), completes);
    await opened.exit();

    // Further behind, the node is behind the wallet, whose birthday the user
    // cannot change.
    final behind = SyncWalletSessionClient(chainName: 'main', tipHeight: 38);
    final early = await syncWallet('zcash-open-behind', (_) => behind);
    await early.init();
    await expectLater(
      early.updateChainHeight(),
      throwsA(
        isA<ZcashNodeBehindException>().having(
          (error) => error.toString(),
          'toString',
          'The node is at block 38, and this wallet has synced to block 42. '
              'Try again later, or use another node.',
        ),
      ),
    );
    await early.exit();
  });

  test('with the app set to sync on Wi-Fi only, the wallet asks its node '
      'nothing off Wi-Fi, as the Electrum coins do', () async {
    var onWifi = false;
    final prefs = SessionPrefs()..wifiOnly = true;
    final client = SyncWalletSessionClient(chainName: 'main', tipHeight: 42);
    final endpoints = <ZcashEndpoint>[];
    final wallet = await syncWallet('zcash-wifi-only', (endpoint) {
      endpoints.add(endpoint);
      return client;
    }, prefs: prefs);
    wallet.configureWifi(() async => onWifi);
    await wallet.init();
    final refused = throwsA(
      isA<ZcashWifiOnlyException>().having(
        (error) => error.toString(),
        'toString',
        'This app is set to sync on Wi-Fi only. Connect to Wi-Fi to sync this '
            'wallet.',
      ),
    );

    // A refresh, automatic or asked for, a rescan and a change of node reach
    // no node.
    await expectLater(wallet.updateChainHeight(), refused);
    await wallet.refresh();
    await expectLater(wallet.recover(isRescan: true), refused);
    await wallet.updateNode();
    expect(await wallet.pingCheck(), isFalse);
    expect(endpoints, isEmpty);

    // On Wi-Fi it syncs.
    onWifi = true;
    await wallet.updateChainHeight();
    expect(endpoints, hasLength(1));
    final asked = client.tipCalls;

    // Off it again, the connection that is open is not used either.
    onWifi = false;
    await expectLater(wallet.updateChainHeight(), refused);
    expect(await wallet.pingCheck(), isFalse);
    expect(client.tipCalls, asked);

    // Without the setting, the wallet syncs on any connection.
    prefs.wifiOnly = false;
    await wallet.updateChainHeight();
    expect(client.tipCalls, greaterThan(asked));
    await wallet.exit();
  });

  test('with the app set to sync on Wi-Fi only, a scan under way stops '
      'when the device leaves Wi-Fi', () async {
    var onWifi = true;
    final changes = StreamController<bool>.broadcast();
    final prefs = SessionPrefs()..wifiOnly = true;
    final refreshStarted = Completer<void>();
    final releaseRefresh = Completer<void>();
    final client = SyncWalletSessionClient(
      chainName: 'main',
      tipHeight: _height,
      restoredTransparentOutputs: const [
        (
          scope: zcash.ZcashTransparentReceiverScope.external,
          childIndex: 0,
          valueZatoshis: 75000,
        ),
      ],
      transparentRefreshStarted: refreshStarted,
      transparentRefreshRelease: releaseRefresh,
    );
    final endpoints = <ZcashEndpoint>[];
    final wallet = await syncWallet(
      'zcash-wifi-scan',
      (endpoint) {
        endpoints.add(endpoint);
        return client;
      },
      prefs: prefs,
      restoreHeight: _height,
    );
    wallet.configureWifi(() async => onWifi, changes: changes.stream);
    await wallet.init();
    Future<void> settled() async {
      for (var turn = 0; turn < 50 && client.closeCalls == 0; turn++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }

    // The scan of a refresh begun on Wi-Fi waits for the node.
    final refreshing = wallet.refresh();
    await refreshStarted.future.timeout(const Duration(seconds: 20));

    // The device leaves Wi-Fi: the connection closes, and the scan stores
    // nothing.
    onWifi = false;
    changes.add(false);
    await settled();
    expect(client.closeCalls, 1);
    releaseRefresh.complete();
    await refreshing.timeout(const Duration(seconds: 20));
    expect(wallet.info.cachedBalance.total.raw, BigInt.zero);

    // The next refresh is refused.
    await expectLater(
      wallet.updateChainHeight(),
      throwsA(isA<ZcashWifiOnlyException>()),
    );
    expect(endpoints, hasLength(1));

    // Back on Wi-Fi it syncs, and a change that keeps it on Wi-Fi closes
    // nothing.
    onWifi = true;
    changes.add(true);
    await wallet.refresh();
    expect(endpoints, hasLength(2));
    expect(wallet.info.cachedBalance.total.raw, BigInt.from(75000));
    changes.add(true);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(client.closeCalls, 1);

    // Without the setting, leaving Wi-Fi closes nothing either.
    prefs.wifiOnly = false;
    onWifi = false;
    changes.add(false);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(client.closeCalls, 1);
    await wallet.updateChainHeight();

    // A closed wallet no longer follows the connection.
    await wallet.exit();
    expect(changes.hasListener, isFalse);
    await changes.close();
  });

  test('a restore reports a node or a birthday it cannot use, and starts '
      'no scan', () async {
    // The node's tip is below the wallet's birthday.
    final behind = SyncWalletSessionClient(chainName: 'main', tipHeight: 40);
    final early = await syncWallet(
      'zcash-restore-above-tip',
      (_) => behind,
      restoreHeight: 43,
    );
    await early.init(isRestore: true);
    await expectLater(
      early.recover(isRescan: false),
      throwsA(
        isA<ZcashRestoreHeightAboveTipException>().having(
          (error) => error.toString(),
          'toString',
          'The restore height 43 is above the chain\'s current height 40. '
              'Enter a lower one.',
        ),
      ),
    );
    expect(behind.treeStateCalls, 0);
    await early.exit();

    // The node is of another network.
    final testnet = SyncWalletSessionClient(chainName: 'test', tipHeight: 42);
    final wrong = await syncWallet('zcash-restore-wrong-chain', (_) => testnet);
    await wrong.init(isRestore: true);
    await expectLater(wrong.recover(isRescan: false), throwsA(anything));
    expect(testnet.treeStateCalls, 0);
    await wrong.exit();
  });

  test('a restore from a height before Sapling activation scans from it, '
      'and asks the node for no tree state from before it', () async {
    // The chain activates Sapling at the block after its tip, and the node
    // does not say so.
    setZcashCoins(43);
    addTearDown(() => setZcashCoins(1));
    final client = SyncWalletSessionClient(chainName: 'main', tipHeight: 42);
    final wallet = await syncWallet(
      'zcash-restore-before-sapling',
      (_) => client,
      restoreHeight: 1,
    );
    await wallet.init(isRestore: true);

    await wallet.recover(isRescan: false);
    await wallet.refresh();
    expect(client.treeStateCalls, 0);
    expect(wallet.info.cachedChainHeight, 42);
    // What the user entered is kept.
    expect(wallet.info.restoreHeight, 1);
    // The transparent history is read from where the scan starts too.
    expect(client.transparentActivityRanges, isNotEmpty);
    expect(
      client.transparentActivityRanges,
      everyElement((startHeight: 42, endHeight: 42)),
    );

    // A rescan starts from the same place.
    await wallet.recover(isRescan: true);
    await wallet.refresh();
    expect(client.treeStateCalls, 0);
    expect(wallet.info.cachedChainHeight, 42);
    await wallet.exit();
  });

  test('the share a long scan reached is kept through the steps of the '
      'refresh after it, and a new refresh starts from nothing', () async {
    final client = SyncWalletSessionClient(chainName: 'main', tipHeight: 42);
    final wallet = await syncWallet('zcash-refresh-share', (_) => client);
    await wallet.init(isRestore: true);
    final shares = <double>[];
    final listening = GlobalEventBus.instance
        .on<RefreshPercentChangedEvent>()
        .where((event) => event.walletId == wallet.walletId)
        .listen((event) => shares.add(event.percent));
    addTearDown(listening.cancel);

    // A scan from the birthday, block 43, has read through block 90 of 100.
    wallet.reportScanProgress(90, 100);
    await pumpEventQueue();
    final scanned = ZcashWallet.scanFraction(
      birthday: 43,
      scannedThrough: 90,
      chainHeight: 100,
    )!;
    expect(scanned, greaterThan(0.7));
    expect(shares, [scanned]);
    expect(wallet.highestRefreshPercent, scanned);

    // The refresh after it reports its fixed figures, from 0, below what
    // the scan reached, and the views keep the higher one.
    shares.clear();
    await wallet.refresh();
    await pumpEventQueue();
    expect(shares.first, 0);
    expect(shares.last, 1);
    expect(wallet.highestRefreshPercent, 0);
    await wallet.exit();
  });

  test('a wallet without a birthday opens, and refuses to sync', () async {
    final client = SyncWalletSessionClient(chainName: 'main', tipHeight: 42);
    final wallet = await syncWallet(
      'zcash-no-birthday',
      (_) => client,
      restoreHeight: 0,
    );

    // As when the app loads its wallets: neither a restore nor a new wallet.
    // Failing here would fail the load of every other wallet with it.
    await wallet.init();
    expect(client.infoCalls, 0);
    expect(wallet.info.restoreHeight, 0);

    await expectLater(
      wallet.updateChainHeight(),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          contains('restore height must be between 1 and'),
        ),
      ),
    );
    expect(await wallet.pingCheck(), isFalse);
    expect(client.treeStateCalls, 0);
    await wallet.exit();
  });

  test('a failed node change stops using the old node and recovers', () async {
    final nodes = MutableZcashNodes(
      walletNode(host: 'https://good.example', id: 'good'),
    );
    final opened = <String>[];
    final good = <SyncWalletSessionClient>[];
    final wallet = await syncWallet('zcash-node-change', (endpoint) {
      opened.add(endpoint.host);
      if (endpoint.host == 'bad.example') {
        return WalletSessionClient(chainName: 'test', tipHeight: 42);
      }
      good.add(SyncWalletSessionClient(chainName: 'main', tipHeight: 42));
      return good.last;
    }, nodes: nodes);
    await wallet.init(isRestore: true);
    await wallet.updateChainHeight();
    expect(opened, ['good.example']);

    nodes.primary = walletNode(host: 'https://bad.example', id: 'bad');
    // Nothing awaits a node change (see node_change_notifier.dart), so it
    // reports a node it cannot use through the sync that follows.
    await wallet.updateNode();
    // The replaced node is not used again, and the wallet still has the keys
    // it needs to connect once the configured node answers.
    expect(good.single.closeCalls, 1);
    expect(await wallet.pingCheck(), isFalse);
    await expectLater(
      wallet.updateChainHeight(),
      throwsA(isA<ZcashNetworkMismatchException>()),
    );

    nodes.primary = walletNode(host: 'https://good.example', id: 'good');
    await wallet.updateChainHeight();
    expect(wallet.info.cachedChainHeight, 42);
    expect(await wallet.pingCheck(), isTrue);
    expect(opened.where((host) => host == 'good.example'), hasLength(2));
    await wallet.exit();
  });

  test('a closed wallet stays closed until it is opened again', () async {
    final opened = <String>[];
    final wallet = await syncWallet('zcash-closed', (endpoint) {
      opened.add(endpoint.host);
      return SyncWalletSessionClient(chainName: 'main', tipHeight: 42);
    });
    await wallet.init(isRestore: true);
    await wallet.updateChainHeight();
    await wallet.exit();

    // A refresh that was queued behind the one that ran, a ping or a node
    // change can still arrive. None of them may open a connection that
    // nothing closes, or write state for a wallet that is being deleted.
    await expectLater(wallet.updateChainHeight(), throwsStateError);
    expect(await wallet.pingCheck(), isFalse);
    await wallet.updateNode();
    expect(opened, hasLength(1));

    // Leaving a wallet's view closes it when it is not kept syncing, and
    // opening the view again opens the same wallet object.
    await wallet.init();
    await wallet.updateChainHeight();
    expect(opened, hasLength(2));
    expect(await wallet.pingCheck(), isTrue);
    await wallet.exit();
  });

  test('a wallet opened while it is still closing opens after the '
      'close', () async {
    // A connection with a request in flight takes a while to shut down.
    final slowClose = Completer<void>();
    final opened = <SyncWalletSessionClient>[];
    final wallet = await syncWallet('zcash-reopened', (endpoint) {
      final client = SyncWalletSessionClient(
        chainName: 'main',
        tipHeight: 42,
        beforeClose: opened.isEmpty ? () => slowClose.future : null,
      );
      opened.add(client);
      return client;
    });
    await wallet.init(isRestore: true);
    await wallet.updateChainHeight();

    // The wallet views start the exit and do not wait for it.
    var closed = false;
    unawaited(wallet.exit().then((_) => closed = true));
    await wallet.init();

    // Otherwise the end of the exit would stop the sync of the wallet that
    // was just opened.
    expect(closed, isTrue);
    expect(opened.single.closeCalls, 1);
    await wallet.updateChainHeight();
    expect(opened, hasLength(2));
    expect(await wallet.pingCheck(), isTrue);
    await wallet.exit();
    expect(opened.last.closeCalls, 1);
  });

  /// Puts a transaction of the wallet [walletId] on file that no block holds:
  /// the next refresh of that wallet takes it out.
  Future<void> storeReorged(String walletId) =>
      MainDB.instance.updateOrPutTransactionV2s([
        TransactionV2(
          walletId: walletId,
          blockHash: 'reorged-block',
          hash: 'reorged-hash',
          txid: 'reorged-txid',
          timestamp: 1,
          height: 41,
          inputs: const [],
          outputs: const [],
          version: 1,
          type: TransactionType.incoming,
          subType: TransactionSubType.none,
          otherData: null,
        ),
      ]);
  Future<int> transactionsOf(String walletId) => MainDB
      .instance
      .isar
      .transactionV2s
      .where()
      .walletIdEqualTo(walletId)
      .count();

  test('a refresh drops stored transactions the history no longer '
      'has', () async {
    final client = SyncWalletSessionClient(chainName: 'main', tipHeight: 42);
    final wallet = await syncWallet('zcash-reorged-row', (_) => client);
    await wallet.init(isRestore: true);
    await storeReorged(wallet.walletId);
    await storeReorged('another-wallet');

    await wallet.updateTransactions();

    expect(await transactionsOf(wallet.walletId), 0);
    expect(await transactionsOf('another-wallet'), 1);
    await wallet.exit();
  });

  /// Holds the app's database, as another writer does, until the completer
  /// this gives is completed.
  Future<Completer<void>> holdWrites() async {
    final held = Completer<void>();
    final release = Completer<void>();
    unawaited(
      MainDB.instance.isar.writeTxn(() {
        held.complete();
        return release.future;
      }),
    );
    await held.future;
    return release;
  }

  test('a wallet that closes waits for the rows it is writing, and writes '
      'none after them', () async {
    final wallet = await syncWallet(
      'zcash-closed-while-writing',
      (_) => SyncWalletSessionClient(
        chainName: 'main',
        tipHeight: _height,
        restoredTransparentOutputs: const [
          (
            scope: zcash.ZcashTransparentReceiverScope.external,
            childIndex: 0,
            valueZatoshis: 75000,
          ),
        ],
      ),
      restoreHeight: _height,
    );
    await wallet.init(isRestore: true);
    await wallet.updateChainHeight();
    final id = wallet.walletId;
    Future<(int, int)> rows() async =>
        (await transactionsOf(id), await MainDB.instance.getUTXOs(id).count());
    for (final store in [wallet.updateTransactions, wallet.updateUTXOs]) {
      final release = await holdWrites();
      final storing = store().then((_) {}, onError: (Object _) {});
      await Future<void>.delayed(const Duration(milliseconds: 500));
      final atExit = wallet.exit().then((_) => rows());
      await Future<void>.delayed(const Duration(milliseconds: 200));
      release.complete();
      final left = await atExit;
      await storing;
      expect(await rows(), left);
      await wallet.init();
    }
    await wallet.exit();
  });

  test('what a wallet did before it was closed writes nothing once it is '
      'open again', () async {
    final wallet = await syncWallet(
      'zcash-reopened-while-storing',
      (_) => SyncWalletSessionClient(chainName: 'main', tipHeight: 42),
    );
    await wallet.init(isRestore: true);
    await wallet.updateChainHeight();
    await storeReorged(wallet.walletId);
    // The sends on file are read before the history is stored.
    final asked = Completer<void>();
    final sends = Completer<Map<String, Object?>>();
    wallet.deliveryOverride = (_) {
      asked.complete();
      return sends.future;
    };
    final storing = expectLater(wallet.updateTransactions(), throwsStateError);
    await asked.future;
    wallet.deliveryOverride = null;
    await wallet.exit();
    await wallet.init();
    sends.complete({'sends': const <Object?>[]});
    await storing;
    expect(await transactionsOf(wallet.walletId), 1);

    await wallet.updateTransactions();
    expect(await transactionsOf(wallet.walletId), 0);
    await wallet.exit();
  });

  test('a wallet that is closed while it opens writes no rows after that, '
      'which its deletion would miss', () async {
    final isar = MainDB.instance.isar;
    for (final writing in [false, true]) {
      final wallet = await syncWallet(
        'zcash-closed-while-opening-$writing',
        (_) => SyncWalletSessionClient(chainName: 'main', tipHeight: 42),
      );
      final id = wallet.walletId;
      final release = writing ? await holdWrites() : null;
      final opening = expectLater(
        wallet.init(isRestore: true),
        throwsStateError,
      );
      if (writing) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      final exit = wallet.exit();
      release?.complete();
      await exit;
      await MainDB.instance.deleteWalletBlockchainData(id);
      await isar.writeTxn(() => isar.walletInfo.deleteByWalletId(id));
      await opening;
      expect(await MainDB.instance.getAddresses(id).count(), 0);
      expect(await isar.walletInfo.where().walletIdEqualTo(id).count(), 0);
    }
  });

  test('a wallet that is opened again syncs at once, while a node still holds '
      'what it was asked before', () async {
    final asked = Completer<void>();
    final answer = Completer<void>();
    final clients = [
      SyncWalletSessionClient(
        chainName: 'main',
        tipHeight: _height,
        transparentRefreshStarted: asked,
        transparentRefreshRelease: answer,
      ),
      SyncWalletSessionClient(chainName: 'main', tipHeight: _height),
    ];
    final wallet = await syncWallet(
      'zcash-reopened-while-scanning',
      (_) => clients.removeAt(0),
      restoreHeight: _height,
    );
    await wallet.init(isRestore: true);
    unawaited(wallet.refresh());
    await asked.future;
    final told = <Object?>[];
    final listening = GlobalEventBus.instance.on<dynamic>().listen(told.add);
    await wallet.exit();
    await wallet.init();
    // The refresh that the exit ended did not fail.
    expect(told.whereType<WalletSyncStatusChangedEvent>(), isEmpty);
    expect(told.whereType<NodeConnectionStatusChangedEvent>(), isEmpty);

    await wallet.refresh().timeout(const Duration(seconds: 10));
    expect(wallet.info.cachedChainHeight, _height);
    answer.complete();
    await listening.cancel();
    await wallet.exit();
  });

  test('the app lock ends a sync without calling it failed, and the wallet '
      'syncs again once the app is unlocked', () async {
    final asked = Completer<void>();
    final answer = Completer<void>();
    final clients = [
      SyncWalletSessionClient(
        chainName: 'main',
        tipHeight: _height,
        transparentRefreshStarted: asked,
        transparentRefreshRelease: answer,
      ),
      SyncWalletSessionClient(chainName: 'main', tipHeight: _height),
    ];
    final wallet = await syncWallet(
      'zcash-locked-while-scanning',
      (_) => clients.removeAt(0),
      restoreHeight: _height,
    );
    final idleClient = SyncWalletSessionClient(
      chainName: 'main',
      tipHeight: _height,
    );
    final idle = await syncWallet(
      'zcash-locked-while-idle',
      (_) => idleClient,
      restoreHeight: _height,
    );
    addTearDown(ZcashWallet.unlockApplication);
    await wallet.init(isRestore: true);
    await idle.init(isRestore: true);
    unawaited(wallet.refresh());
    await asked.future;

    final told = <Object?>[];
    final listening = GlobalEventBus.instance.on<dynamic>().listen(told.add);
    await ZcashWallet.lockApplication();
    // As the timer asks for one every few minutes, and the app looks for the
    // node every half minute.
    await wallet.refresh();
    expect(await wallet.pingCheck(), wallet.isConnected);
    await pumpEventQueue();
    expect(told.whereType<WalletSyncStatusChangedEvent>(), isEmpty);
    expect(told.whereType<NodeConnectionStatusChangedEvent>(), isEmpty);

    ZcashWallet.unlockApplication();
    await GlobalEventBus.instance
        .on<WalletSyncStatusChangedEvent>()
        .firstWhere((event) => event.newStatus == WalletSyncStatus.synced)
        .timeout(const Duration(seconds: 10));
    expect(wallet.info.cachedChainHeight, _height);
    expect(
      told.whereType<WalletSyncStatusChangedEvent>().map((e) => e.newStatus),
      [WalletSyncStatus.syncing, WalletSyncStatus.synced],
    );
    expect(told.whereType<NodeConnectionStatusChangedEvent>(), isEmpty);
    // A wallet that was not syncing is left as it was.
    expect(idleClient.tipCalls, 0);
    answer.complete();
    await listening.cancel();
    await wallet.exit();
    await idle.exit();
  });

  test(
    'a sync that is asked for while the app is locked, as the first one of '
    'each wallet is, follows once it is unlocked, one after another',
    () async {
      final asked = Completer<void>();
      final answer = Completer<void>();
      final clients = [
        SyncWalletSessionClient(
          chainName: 'main',
          tipHeight: _height,
          transparentRefreshStarted: asked,
          transparentRefreshRelease: answer,
        ),
        SyncWalletSessionClient(chainName: 'main', tipHeight: _height),
      ];
      final wallets = [
        for (final (i, client) in clients.indexed)
          await syncWallet(
            'zcash-asked-while-locked-$i',
            (_) => client,
            restoreHeight: _height,
          ),
      ];
      addTearDown(ZcashWallet.unlockApplication);
      for (final wallet in wallets) {
        await wallet.init(isRestore: true);
      }
      await ZcashWallet.lockApplication();
      for (final wallet in wallets) {
        await wallet.refresh();
      }
      expect(clients.map((client) => client.tipCalls), [0, 0]);

      ZcashWallet.unlockApplication();
      await asked.future.timeout(const Duration(seconds: 10));
      // Longer than a refresh takes to ask the node something.
      await Future<void>.delayed(const Duration(seconds: 1));
      expect(clients.last.tipCalls, 0);
      final synced = GlobalEventBus.instance
          .on<WalletSyncStatusChangedEvent>()
          .where((event) => event.newStatus == WalletSyncStatus.synced)
          .take(2)
          .toList();
      answer.complete();
      await synced.timeout(const Duration(seconds: 10));
      for (final wallet in wallets) {
        expect(wallet.info.cachedChainHeight, _height);
        await wallet.exit();
      }
    },
  );
}

/// Settings whose kill switch can be switched, and which tell their
/// listeners as the app's settings do.
class _KillSwitchPrefs extends SessionPrefs {
  final listeners = <VoidCallback>[];
  bool _killSwitch = false;

  @override
  bool get torKillSwitch => _killSwitch;

  set killSwitch(bool value) {
    _killSwitch = value;
    tellListeners();
  }

  void tellListeners() {
    for (final listener in [...listeners]) {
      listener();
    }
  }

  @override
  void addListener(VoidCallback listener) => listeners.add(listener);

  @override
  void removeListener(VoidCallback listener) => listeners.remove(listener);
}
