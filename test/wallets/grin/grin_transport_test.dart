import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grin_native/grin_native.dart';
import 'package:isar_community/isar.dart';
import 'package:stackwallet/services/event_bus/events/global/tor_connection_status_changed_event.dart';
import 'package:stackwallet/services/event_bus/events/global/tor_status_changed_event.dart';
import 'package:stackwallet/services/event_bus/events/global/wallet_sync_status_changed_event.dart';
import 'package:stackwallet/utilities/amount/amount.dart';
import 'package:stackwallet/wallets/wallet/impl/grin_wallet.dart';
import 'package:stackwallet/wallets/wallet/supporting/grin/grin_errors.dart';

import '../support/grin_fakes.dart';

void main() {
  useGrinCoinConfig();
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dataRoot;
  late Directory isarRoot;
  late Isar isar;
  late GrinHarness h;

  setUpAll(() async => dataRoot = await setUpGrinTests());
  tearDownAll(() => dataRoot.delete(recursive: true));
  setUp(() async {
    isarRoot = await Directory.systemTemp.createTemp('stack_grin_isar_');
    isar = await openTestIsar(isarRoot);
    h = await GrinHarness.create(restoreHeight: 10);
  });
  tearDown(() async {
    await h.dispose();
    await isar.close();
    await isarRoot.delete(recursive: true);
  });

  Future<void> settle() => pumpEventQueue(times: 50);

  test('the config carries the transport resolved at open', () async {
    h.prefs.tor = true;
    h.tor.current = TorConnectionStatus.connected;
    await h.wallet.init();
    final config = h.backend.creates.single.config;
    expect(config.socksProxy, '127.0.0.1:9050');
    expect(config.networkEnabled, isTrue);
    expect(config.nodeUrl, 'https://grinnode.live:3413');
  });

  test(
    'blocked at open means network disabled, never a direct socket',
    () async {
      h.prefs.tor = true;
      h.tor.current = TorConnectionStatus.disconnected;
      await h.wallet.init();
      final config = h.backend.creates.single.config;
      expect(config.networkEnabled, isFalse);
      expect(config.socksProxy, isNull);
    },
  );

  test('enabling Tor: events arrive before the preference flips', () async {
    await h.wallet.init();
    final api = h.backend.api;

    // connectTor fires connecting and connected while useTor is still false.
    h.tor.current = TorConnectionStatus.connecting;
    h.bus.fire(
      TorConnectionStatusChangedEvent(TorConnectionStatus.connecting, ''),
    );
    h.tor.current = TorConnectionStatus.connected;
    h.bus.fire(
      TorConnectionStatusChangedEvent(TorConnectionStatus.connected, ''),
    );
    await settle();
    expect(api.networkUpdates, isEmpty, reason: 'still direct');

    h.prefs.tor = true;
    h.bus.fire(TorPreferenceChangedEvent(status: TorStatus.enabled));
    await settle();
    expect(api.networkUpdates.single.socksProxy, '127.0.0.1:9050');
    expect(api.networkUpdates.single.networkEnabled, isTrue);
  });

  test(
    'disabling Tor: disconnected arrives while useTor is still true',
    () async {
      h.prefs.tor = true;
      h.tor.current = TorConnectionStatus.connected;
      await h.wallet.init();
      final api = h.backend.api;

      h.tor.current = TorConnectionStatus.disconnected;
      h.bus.fire(
        TorConnectionStatusChangedEvent(TorConnectionStatus.disconnected, ''),
      );
      await settle();
      // Kill switch on: blocked until the preference catches up.
      expect(api.networkUpdates.single.networkEnabled, isFalse);

      h.prefs.tor = false;
      h.bus.fire(TorPreferenceChangedEvent(status: TorStatus.disabled));
      await settle();
      expect(api.networkUpdates, hasLength(2));
      expect(api.networkUpdates.last.networkEnabled, isTrue);
      expect(api.networkUpdates.last.socksProxy, isNull);
    },
  );

  test('Tor connecting after a direct transport disables the network until '
      'it connects', () async {
    await h.wallet.init();
    final api = h.backend.api;

    h.prefs.tor = true;
    h.tor.current = TorConnectionStatus.connecting;
    h.bus.fire(TorPreferenceChangedEvent(status: TorStatus.enabled));
    await settle();
    expect(api.networkUpdates.single.networkEnabled, isFalse);
    expect(api.networkUpdates.single.socksProxy, isNull);

    h.tor.current = TorConnectionStatus.connected;
    h.bus.fire(
      TorConnectionStatusChangedEvent(TorConnectionStatus.connected, ''),
    );
    await settle();
    expect(api.networkUpdates.last.socksProxy, '127.0.0.1:9050');
    expect(api.networkUpdates.last.networkEnabled, isTrue);
  });

  test(
    'Tor starting to connect stops a scan on the clearnet fallback',
    () async {
      h.prefs.tor = true;
      h.prefs.killSwitch = false;
      h.tor.current = TorConnectionStatus.disconnected;
      h.backend.scanBlocks = true;
      await h.wallet.init(isRestore: true);
      await h.wallet.recover(isRescan: false);
      await settle();
      final api = h.backend.api;
      expect(h.backend.creates.single.config.networkEnabled, isTrue);
      expect(h.backend.creates.single.config.socksProxy, isNull);
      expect(api.scanRunning, isTrue);

      // Only the status event: the preference is already on.
      h.tor.current = TorConnectionStatus.connecting;
      h.bus.fire(
        TorConnectionStatusChangedEvent(TorConnectionStatus.connecting, ''),
      );
      await settle();
      expect(api.calls, contains('cancelScan'));
      expect(api.networkUpdates.single.networkEnabled, isFalse);
    },
  );

  test(
    'Tor starting to connect just before a node call stops the call',
    () async {
      h.prefs.tor = true;
      h.prefs.killSwitch = false;
      h.tor.current = TorConnectionStatus.disconnected;
      await h.wallet.init();
      final api = h.backend.api;

      final estimate = h.wallet.estimateFeeFor(
        Amount(rawValue: BigInt.from(5), fractionDigits: 9),
        BigInt.one,
      );
      // After the call's wait for Tor, before it applies the transport.
      h.tor.current = TorConnectionStatus.connecting;
      await expectLater(
        estimate,
        throwsA(predicate((e) => e.toString().contains('still connecting'))),
      );
      expect(api.networkUpdates.single.networkEnabled, isFalse);
      expect(api.calls, isNot(contains('estimateFee')));
    },
  );

  test('turning the kill switch on stops a scan over clearnet', () async {
    h.prefs.tor = true;
    h.prefs.killSwitch = false;
    h.tor.current = TorConnectionStatus.disconnected;
    h.backend.scanBlocks = true;
    await h.wallet.init(isRestore: true);
    await h.wallet.recover(isRescan: false);
    await settle();
    final api = h.backend.api;
    expect(h.backend.creates.single.config.networkEnabled, isTrue);
    expect(api.scanRunning, isTrue);

    h.prefs.killSwitch = true;
    await settle();
    expect(api.calls, contains('cancelScan'));
    expect(api.networkUpdates.single.networkEnabled, isFalse);
  });

  test('every blocked update disables the network', () async {
    await h.wallet.init();
    final api = h.backend.api;
    h.wallet.node = grinNode(tor: true, clear: false);
    await h.wallet.updateNode();
    h.prefs.tor = true;
    h.wallet.node = grinNode(tor: false, clear: true);
    await h.wallet.updateNode();
    h.wallet.node = grinNode();
    h.tor.current = TorConnectionStatus.disconnected;
    await h.wallet.updateNode();
    expect(api.networkUpdates, hasLength(3), reason: 'three blocked reasons');
    for (final update in api.networkUpdates) {
      expect(update.networkEnabled, isFalse);
    }
  });

  test('a node change cancels a running scan before updateNetwork', () async {
    h.backend.scanBlocks = true;
    await h.wallet.init(isRestore: true);
    await h.wallet.recover(isRescan: false);
    await settle();
    final api = h.backend.api;
    expect(api.scanRunning, isTrue);

    h.wallet.node = grinNode(host: 'https://other.node', secret: 'secret');
    await h.wallet.updateNode();
    final cancel = api.calls.indexOf('cancelScan');
    final update = api.calls.indexOf('updateNetwork');
    expect(cancel, greaterThanOrEqualTo(0));
    expect(update, greaterThan(cancel));
    expect(api.networkUpdates.single.nodeUrl, 'https://other.node:3413');
    expect(api.networkUpdates.single.apiSecret, 'secret');
  });

  test('a scan a node change stopped starts again in a wallet that does not '
      'sync on its own', () async {
    h.backend.scanBlocks = true;
    await h.wallet.init(isRestore: true);
    await h.wallet.recover(isRescan: false);
    await settle();
    final api = h.backend.api;
    expect(h.wallet.shouldAutoSync, isFalse);
    api.cancelScannedHeight = 20000;

    h.wallet.node = grinNode(host: 'https://other.node');
    await h.wallet.updateNode();
    await eventually(() => api.calls.contains('scan:20001:false'));
    expect(api.scanRunning, isTrue);
  });

  test('a rescan right after a node change does not wait for the resumed '
      'scan', () async {
    h.backend.scanBlocks = true;
    await h.wallet.init(isRestore: true);
    await h.wallet.recover(isRescan: false);
    await settle();
    final api = h.backend.api;
    api.cancelScannedHeight = 20000;

    h.wallet.node = grinNode(host: 'https://other.node');
    await h.wallet.updateNode();
    // The node change has queued the resume of the scan it cancelled.
    await h.wallet.recover(isRescan: true);
    await eventually(
      () => api.calls.where((c) => c.startsWith('scan:')).length == 2,
      reason: 'the rescan scans',
    );
    expect(api.calls.where((c) => c.startsWith('scan:')), [
      'scan:10:false',
      'scan:10:false',
    ]);
  });

  test('a scan stopped while Tor connects starts again once it has '
      'connected', () async {
    h.prefs.tor = true;
    h.prefs.killSwitch = false;
    h.tor.current = TorConnectionStatus.disconnected;
    h.backend.scanBlocks = true;
    await h.wallet.init(isRestore: true);
    await h.wallet.recover(isRescan: false);
    await settle();
    final api = h.backend.api;

    h.tor.current = TorConnectionStatus.connecting;
    h.bus.fire(
      TorConnectionStatusChangedEvent(TorConnectionStatus.connecting, ''),
    );
    await settle();
    expect(api.calls, contains('cancelScan'));
    expect(api.scanRunning, isFalse);

    h.tor.current = TorConnectionStatus.connected;
    h.bus.fire(
      TorConnectionStatusChangedEvent(TorConnectionStatus.connected, ''),
    );
    await eventually(
      () => api.calls.where((c) => c.startsWith('scan:')).length == 2,
    );
    expect(api.networkUpdates.last.socksProxy, isNotNull);
    expect(api.scanRunning, isTrue);
  });

  test('a scan that gave up waiting for Tor starts again when Tor connects '
      'through the same proxy', () async {
    final original = GrinWallet.torConnectWait;
    GrinWallet.torConnectWait = const Duration(milliseconds: 10);
    addTearDown(() => GrinWallet.torConnectWait = original);
    h.prefs.tor = true;
    h.prefs.killSwitch = false;
    h.tor.current = TorConnectionStatus.connected;
    h.backend.scanBlocks = true;
    await h.wallet.init();
    final api = h.backend.api;
    expect(h.backend.creates.single.config.socksProxy, isNotNull);

    // Tor drops back to connecting; the proxy stays applied.
    h.tor.current = TorConnectionStatus.connecting;
    h.bus.fire(
      TorConnectionStatusChangedEvent(TorConnectionStatus.connecting, ''),
    );
    await settle();
    expect(api.networkUpdates, isEmpty);

    // A rescan's job waits out the connect and gives up.
    final statuses = <WalletSyncStatus>[];
    h.bus.on<WalletSyncStatusChangedEvent>().listen(
      (e) => statuses.add(e.newStatus),
    );
    unawaited(h.wallet.recover(isRescan: true).catchError((Object _) {}));
    await eventually(
      () => statuses.contains(WalletSyncStatus.unableToSync),
      reason: 'the rescan job gives up',
    );
    expect(h.wallet.isScanPending, isTrue);
    await settle();
    expect(api.calls.where((c) => c.startsWith('scan:')), isEmpty);

    h.tor.current = TorConnectionStatus.connected;
    h.bus.fire(
      TorConnectionStatusChangedEvent(TorConnectionStatus.connected, ''),
    );
    await eventually(
      () => api.calls.any((c) => c.startsWith('scan:')),
      reason: 'the owed scan starts',
    );
    expect(api.networkUpdates, isEmpty);
  });

  test('a transport a listener cannot apply is logged, not thrown, and the '
      'next node call reports it', () async {
    await h.wallet.init();
    final api = h.backend.api;
    api.updateNetworkError = grinError(1);

    h.prefs.tor = true;
    h.tor.current = TorConnectionStatus.connected;
    h.bus.fire(TorPreferenceChangedEvent(status: TorStatus.enabled));
    await settle();
    expect(api.calls, contains('updateNetwork'));
    expect(api.networkUpdates, isEmpty);

    await expectLater(
      h.wallet.estimateFeeFor(
        Amount(rawValue: BigInt.from(5), fractionDigits: 9),
        BigInt.one,
      ),
      throwsA(isA<GrinWalletException>()),
    );
    api.updateNetworkError = null;
    await h.wallet.estimateFeeFor(
      Amount(rawValue: BigInt.from(5), fractionDigits: 9),
      BigInt.one,
    );
    expect(api.networkUpdates.single.socksProxy, isNotNull);
  });

  test('node calls are refused while blocked', () async {
    await h.wallet.init();
    h.prefs.tor = true;
    h.tor.current = TorConnectionStatus.disconnected;
    await expectLater(h.wallet.updateChainHeight(), throwsException);
    await expectLater(
      h.wallet.estimateFeeFor(
        Amount(rawValue: BigInt.from(5), fractionDigits: 9),
        BigInt.one,
      ),
      throwsException,
    );
    expect(await h.wallet.pingCheck(), isFalse);
    expect(h.backend.nodeTests, isEmpty);
    expect(h.backend.api.calls, isNot(contains('estimateFee')));
  });

  test('the chain height comes from a stateless node test through the '
      'proxy', () async {
    h.prefs.tor = true;
    h.tor.current = TorConnectionStatus.connected;
    h.tor.port = 9150;
    await h.wallet.init();
    await h.wallet.updateChainHeight();
    expect(h.backend.nodeTests.single.socksProxy, '127.0.0.1:9150');
    expect(h.wallet.info.cachedChainHeight, 4096748);
  });

  test('the chain height and the ping check ask for the wallet\'s network, '
      'and a node on the other one is refused', () async {
    await h.wallet.init();
    await h.wallet.updateChainHeight();
    expect(h.backend.nodeTests.single.network, GrinNetwork.mainnet);
    expect(h.wallet.info.cachedChainHeight, 4096748);

    h.backend.nodeNetwork = GrinNetwork.testnet;
    h.backend.nodeHeight = 3364730;
    await expectLater(
      h.wallet.updateChainHeight(),
      throwsA(
        isA<GrinWalletException>().having(
          (e) => e.message,
          'message',
          grinWrongNetworkMessage,
        ),
      ),
    );
    expect(h.wallet.info.cachedChainHeight, 4096748);
    expect(await h.wallet.pingCheck(), isFalse);
    expect(
      h.backend.nodeTests.map((t) => t.network),
      everyElement(GrinNetwork.mainnet),
    );
  });

  test('an invalid node is replaced without its API secret', () async {
    h.wallet.node = grinNode(
      host: 'https://node.example?x=1',
      secret: 'node-secret',
    );
    await h.wallet.init();
    final config = h.backend.creates.single.config;
    expect(config.networkEnabled, isFalse);
    expect(config.nodeUrl, 'https://grin.stackwallet.com:3413');
    expect(config.nodeApiSecret, isNull);
    await expectLater(h.wallet.updateChainHeight(), throwsException);
    expect(h.backend.nodeTests, isEmpty);

    // A valid node gets its own secret again.
    h.wallet.node = grinNode(secret: 'node-secret');
    await h.wallet.updateNode();
    expect(h.backend.api.networkUpdates.last.apiSecret, 'node-secret');
    await h.wallet.updateChainHeight();
    expect(h.backend.nodeTests.single.apiSecret, 'node-secret');
  });

  test('a chain height request takes the node, secret and transport from '
      'one read after Tor connects', () async {
    h.prefs.tor = true;
    h.tor.current = TorConnectionStatus.connecting;
    h.wallet.node = grinNode(host: 'https://first.node', secret: 'first');
    await h.wallet.init();
    final height = h.wallet.updateChainHeight();
    await settle();
    expect(h.backend.nodeTests, isEmpty);

    // The node changes again right after the first read once Tor connects.
    // URL, secret and proxy must all come from that one read.
    var reads = 0;
    h.wallet.onNodeRead = () {
      if (++reads == 1) {
        h.wallet.node = grinNode(host: 'https://third.node', secret: 'third');
      }
    };
    h.wallet.node = grinNode(host: 'https://second.node', secret: 'second');
    h.tor.current = TorConnectionStatus.connected;
    h.bus.fire(
      TorConnectionStatusChangedEvent(TorConnectionStatus.connected, ''),
    );
    await height;
    final test = h.backend.nodeTests.single;
    expect(test.nodeUrl, 'https://second.node:3413');
    expect(test.apiSecret, 'second');
    expect(test.socksProxy, '127.0.0.1:9050');
  });
}
