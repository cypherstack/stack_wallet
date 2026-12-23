import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/models/node_model.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_account_session.dart';
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

/// What a node of [chainName] says of itself.
zcash.LightdInfo nodeInfo(String chainName, {String protocol = 'v0.5.0'}) =>
    zcash.LightdInfo(
      chainName: chainName,
      lightwalletProtocolVersion: protocol,
    );

class FakeLightwalletdClient implements ZcashLightwalletdClient {
  FakeLightwalletdClient({
    required this.chainName,
    required this.tipHeight,
    this.protocol = 'v0.5.0',
    this.infoError,
    this.neverInfo = false,
    this.neverTip = false,
    this.infoCompleter,
  });

  final String chainName;
  final int tipHeight;
  final String protocol;
  final Object? infoError;
  bool neverInfo;
  bool neverTip;
  final Completer<zcash.LightdInfo>? infoCompleter;
  int infoCalls = 0;
  int tipCalls = 0;
  int closeCalls = 0;

  @override
  Future<zcash.LightdInfo> getInfo() async {
    infoCalls++;
    if (infoError case final error?) throw error;
    if (infoCompleter case final completer?) return completer.future;
    if (neverInfo) return Completer<zcash.LightdInfo>().future;
    return nodeInfo(chainName, protocol: protocol);
  }

  @override
  Future<int> getTipHeight() async {
    tipCalls++;
    if (neverTip) return Completer<int>().future;
    return tipHeight;
  }

  @override
  Future<void> close() async {
    closeCalls++;
  }
}

class SubmittingLightwalletdClient extends FakeLightwalletdClient
    implements ZcashLightwalletdSendClient {
  SubmittingLightwalletdClient({
    this.errorCode = 0,
    this.errorMessage = '',
    this.neverSubmit = false,
  }) : super(chainName: 'main', tipHeight: 42);

  final int errorCode;
  final String errorMessage;
  final bool neverSubmit;
  final List<Uint8List> submitted = [];

  @override
  Future<ZcashSubmissionAcknowledgement> submitTransaction(
    Uint8List transaction,
  ) async {
    submitted.add(Uint8List.fromList(transaction));
    if (neverSubmit) {
      return Completer<ZcashSubmissionAcknowledgement>().future;
    }
    return ZcashSubmissionAcknowledgement(
      errorCode: errorCode,
      errorMessage: errorMessage,
    );
  }
}

class NeverClosingLightwalletdClient extends FakeLightwalletdClient {
  NeverClosingLightwalletdClient() : super(chainName: 'main', tipHeight: 42);

  @override
  Future<void> close() {
    closeCalls++;
    return Completer<void>().future;
  }
}

NodeModel node({
  String host = 'https://lightwalletd.example',
  int port = 443,
  bool useSSL = true,
}) => NodeModel(
  host: host,
  port: port,
  name: 'fixture',
  id: 'fixture-node',
  useSSL: useSSL,
  enabled: true,
  coinName: 'zcash',
  isFailover: false,
  isDown: false,
  torEnabled: false,
  clearnetEnabled: true,
  isPrimary: true,
);

void main() {
  test(
    'submits exact prepared bytes and returns an explicit acknowledgement',
    () async {
      final client = SubmittingLightwalletdClient();
      final session = ZcashAccountSession(
        network: zcash.ZcashNetwork.mainnet,
        clientFactory: (_) => client,
      );
      await session.replaceNode(node());

      final acknowledgement = await session.submitTransactionHex('00ff10');

      expect(client.submitted, [
        Uint8List.fromList([0, 255, 16]),
      ]);
      expect(acknowledgement.accepted, isTrue);
      expect(acknowledgement.errorCode, 0);
      await session.close();
    },
  );

  test('surfaces lightwalletd rejection explicitly', () async {
    final client = SubmittingLightwalletdClient(
      errorCode: -26,
      errorMessage: 'bad-tx',
    );
    final session = ZcashAccountSession(
      network: zcash.ZcashNetwork.mainnet,
      clientFactory: (_) => client,
    );
    await session.replaceNode(node());

    await expectLater(
      session.submitTransactionHex('00'),
      throwsA(
        isA<ZcashBroadcastRejectedException>()
            .having((e) => e.errorCode, 'errorCode', -26)
            .having((e) => e.message, 'message', 'bad-tx'),
      ),
    );
    await session.close();
  });

  test('bounds an indeterminate lightwalletd submission', () async {
    final client = SubmittingLightwalletdClient(neverSubmit: true);
    final session = ZcashAccountSession(
      network: zcash.ZcashNetwork.mainnet,
      clientFactory: (_) => client,
      broadcastTimeout: const Duration(milliseconds: 10),
    );
    await session.replaceNode(node());

    await expectLater(
      session.submitTransactionHex('00'),
      throwsA(
        isA<ZcashReadinessTimeoutException>().having(
          (e) => e.phase,
          'phase',
          'sendTransaction',
        ),
      ),
    );
    await session.close();
  });

  test('opens a bounded ready session from a Stack node', () async {
    final client = FakeLightwalletdClient(chainName: 'main', tipHeight: 42);
    ZcashEndpoint? openedEndpoint;
    final session = ZcashAccountSession(
      network: zcash.ZcashNetwork.mainnet,
      clientFactory: (endpoint) {
        openedEndpoint = endpoint;
        return client;
      },
      requestTimeout: const Duration(milliseconds: 100),
    );

    final readiness = await session.replaceNode(node());

    expect(
      openedEndpoint,
      const ZcashEndpoint(
        host: 'lightwalletd.example',
        port: 443,
        useTls: true,
        network: zcash.ZcashNetwork.mainnet,
      ),
    );
    expect(readiness.tipHeight, 42);
    expect(client.infoCalls, 1);
    expect(client.tipCalls, 1);
    expect(client.closeCalls, 0);

    await session.close();
    expect(client.closeCalls, 1);
  });

  test(
    'a rejected replacement closes its client and retains the old one',
    () async {
      final oldClient = FakeLightwalletdClient(
        chainName: 'main',
        tipHeight: 42,
      );
      final rejectedClient = FakeLightwalletdClient(
        chainName: 'main',
        tipHeight: 43,
        infoError: StateError('not ready'),
      );
      final clients = [oldClient, rejectedClient];
      final session = ZcashAccountSession(
        network: zcash.ZcashNetwork.mainnet,
        clientFactory: (_) => clients.removeAt(0),
        requestTimeout: const Duration(milliseconds: 100),
      );
      await session.replaceNode(node());

      await expectLater(
        session.replaceNode(node(host: 'replacement.example')),
        throwsStateError,
      );

      expect(rejectedClient.closeCalls, 1);
      expect(oldClient.closeCalls, 0);
      expect(await session.ping(), isTrue);
      expect(oldClient.infoCalls, 2);
      expect(oldClient.tipCalls, 2);
    },
  );

  test('the node form\'s test passes for a node of the wallet\'s network '
      'only', () async {
    final clients = <FakeLightwalletdClient>[];
    Future<bool> answers(String chainName, {NodeModel? at}) =>
        ZcashAccountSession.answers(
          at ?? node(),
          zcash.ZcashNetwork.mainnet,
          clientFactory: (_) {
            clients.add(
              FakeLightwalletdClient(chainName: chainName, tipHeight: 42),
            );
            return clients.last;
          },
        );

    expect(await answers('main'), isTrue);
    // A testnet node would have the wallet scan another chain.
    expect(await answers('test'), isFalse);
    // Every connection the test opens is closed again.
    expect(clients.map((client) => client.closeCalls), [1, 1]);

    // An address that cannot be a node is a failed test, with no connection.
    expect(
      await answers('main', at: node(host: 'ftp://node.example')),
      isFalse,
    );
    expect(clients, hasLength(2));

    // With Tor in use it goes through Tor's proxy, as the wallet does.
    final proxy = (host: InternetAddress.loopbackIPv4, port: 9050);
    ZcashEndpoint? tested;
    expect(
      await ZcashAccountSession.answers(
        node(),
        zcash.ZcashNetwork.mainnet,
        proxy: proxy,
        clientFactory: (endpoint) {
          tested = endpoint;
          return FakeLightwalletdClient(chainName: 'main', tipHeight: 42);
        },
      ),
      isTrue,
    );
    expect(tested?.proxy, proxy);
  });

  test('the node form\'s test gives a node 5 seconds to answer, and 30 '
      'through Tor', () {
    fakeAsync((async) {
      final clients = <FakeLightwalletdClient>[];
      Future<bool> answers({ZcashProxy? proxy}) => ZcashAccountSession.answers(
        node(),
        zcash.ZcashNetwork.mainnet,
        proxy: proxy,
        clientFactory: (_) {
          clients.add(
            FakeLightwalletdClient(
              chainName: 'main',
              tipHeight: 42,
              neverInfo: true,
            ),
          );
          return clients.last;
        },
      );

      bool? direct;
      answers().then((passed) => direct = passed);
      async.elapse(const Duration(milliseconds: 4900));
      expect(direct, isNull);
      async.elapse(const Duration(milliseconds: 100));
      expect(direct, isFalse);

      bool? throughTor;
      answers(proxy: (host: InternetAddress.loopbackIPv4, port: 9050))
          .then((passed) => throughTor = passed);
      async.elapse(const Duration(milliseconds: 29900));
      expect(throughTor, isNull);
      async.elapse(const Duration(milliseconds: 100));
      expect(throughTor, isFalse);
      expect(clients.map((client) => client.closeCalls), [1, 1]);
    });
  });

  test('rejects and closes an endpoint on the wrong Zcash network', () async {
    final client = FakeLightwalletdClient(chainName: 'test', tipHeight: 42);
    final session = ZcashAccountSession(
      network: zcash.ZcashNetwork.mainnet,
      clientFactory: (_) => client,
      requestTimeout: const Duration(milliseconds: 100),
    );

    await expectLater(
      session.replaceNode(node()),
      throwsA(isA<ZcashNetworkMismatchException>()),
    );
    expect(client.infoCalls, 1);
    expect(client.tipCalls, 0);
    expect(client.closeCalls, 1);
    expect(await session.ping(), isFalse);
  });

  test('refuses a node too old for the wallet, and says so', () async {
    final client = FakeLightwalletdClient(
      chainName: 'main',
      tipHeight: 42,
      protocol: '',
    );
    ZcashLightwalletdClient connect(ZcashEndpoint _) => client;
    final session = ZcashAccountSession(
      network: zcash.ZcashNetwork.mainnet,
      clientFactory: connect,
    );

    await expectLater(
      session.replaceNode(node()),
      throwsA(
        isA<ZcashNodeSettingsException>().having(
          (error) => error.message,
          'message',
          contains('lightwalletd 0.5.4'),
        ),
      ),
    );
    expect(client.tipCalls, 0);
    expect(client.closeCalls, 1);

    // The node form's connection test fails as well.
    expect(
      await ZcashAccountSession.answers(
        node(),
        zcash.ZcashNetwork.mainnet,
        clientFactory: connect,
      ),
      isFalse,
    );
  });

  test('accepts lightwalletd test chain identity for regtest', () async {
    final client = FakeLightwalletdClient(chainName: 'test', tipHeight: 42);
    final session = ZcashAccountSession(
      network: zcash.ZcashNetwork.regtest,
      clientFactory: (_) => client,
      requestTimeout: const Duration(milliseconds: 100),
    );

    final readiness = await session.replaceNode(node());

    expect(readiness.info.chainName, 'test');
    expect(readiness.tipHeight, 42);
    expect(client.closeCalls, 0);
  });

  test('a chain-name mismatch leaves the active client usable', () async {
    final oldClient = FakeLightwalletdClient(chainName: 'main', tipHeight: 42);
    final wrongNetwork = FakeLightwalletdClient(
      chainName: 'test',
      tipHeight: 43,
    );
    final clients = [oldClient, wrongNetwork];
    final session = ZcashAccountSession(
      network: zcash.ZcashNetwork.mainnet,
      clientFactory: (_) => clients.removeAt(0),
      requestTimeout: const Duration(milliseconds: 100),
    );
    await session.replaceNode(node());

    await expectLater(
      session.replaceNode(node(host: 'testnet.example')),
      throwsA(isA<ZcashNetworkMismatchException>()),
    );

    expect(session.generation, 1);
    expect(wrongNetwork.closeCalls, 1);
    expect(oldClient.closeCalls, 0);
    expect(await session.ping(), isTrue);
  });

  test('bounds getLightdInfo and closes the timed-out candidate', () async {
    final client = FakeLightwalletdClient(
      chainName: 'main',
      tipHeight: 42,
      neverInfo: true,
    );
    final session = ZcashAccountSession(
      network: zcash.ZcashNetwork.mainnet,
      clientFactory: (_) => client,
      requestTimeout: const Duration(milliseconds: 10),
    );

    await expectLater(
      session.replaceNode(node()),
      throwsA(
        isA<ZcashReadinessTimeoutException>().having(
          (error) => error.phase,
          'phase',
          'getLightdInfo',
        ),
      ),
    );
    expect(client.closeCalls, 1);
  });

  test('connects through the proxy it is given, with the deadline of a '
      'direct connection', () async {
    final proxy = (host: InternetAddress.loopbackIPv4, port: 9050);
    final endpoints = <ZcashEndpoint>[];
    var answers = true;
    final session = ZcashAccountSession(
      network: zcash.ZcashNetwork.mainnet,
      clientFactory: (endpoint) {
        endpoints.add(endpoint);
        return FakeLightwalletdClient(
          chainName: 'main',
          tipHeight: 42,
          neverInfo: !answers,
        );
      },
      requestTimeout: const Duration(milliseconds: 50),
    );

    await session.replaceNode(node(), proxy: proxy);

    expect(endpoints.single.proxy, proxy);
    expect(
      endpoints.single,
      isNot(ZcashEndpoint.fromNode(node(), zcash.ZcashNetwork.mainnet)),
    );

    // The deadline of a direct connection, 30 seconds by default, leaves the
    // first request through Tor time to wait for a circuit.
    answers = false;
    await expectLater(
      session.replaceNode(node(), proxy: proxy),
      throwsA(
        isA<ZcashReadinessTimeoutException>().having(
          (error) => error.timeout,
          'timeout',
          const Duration(milliseconds: 50),
        ),
      ),
    );

    answers = true;
    await session.replaceNode(node());
    expect(endpoints.last.proxy, isNull);
    await session.close();
  });

  test('an onion node is reached only through the proxy, which resolves its '
      'name', () async {
    final endpoints = <ZcashEndpoint>[];
    final session = ZcashAccountSession(
      network: zcash.ZcashNetwork.mainnet,
      clientFactory: (endpoint) {
        endpoints.add(endpoint);
        return FakeLightwalletdClient(chainName: 'main', tipHeight: 42);
      },
    );
    final name = 'a' * 56;

    // Without it the system's resolver would be asked for the name.
    for (final host in ['https://$name.onion', '$name.ONION', '$name.onion.']) {
      await expectLater(
        session.replaceNode(node(host: host)),
        throwsA(isA<ZcashNodeSettingsException>()),
        reason: host,
      );
    }
    expect(endpoints, isEmpty);

    final proxy = (host: InternetAddress.loopbackIPv4, port: 9050);
    await session.replaceNode(node(host: '$name.onion'), proxy: proxy);
    expect(endpoints.single.proxy, proxy);
    expect(endpoints.single.host, '$name.onion');
    await session.close();
  });

  test('bounds getTipHeight and closes the timed-out candidate', () async {
    final client = FakeLightwalletdClient(
      chainName: 'main',
      tipHeight: 42,
      neverTip: true,
    );
    final session = ZcashAccountSession(
      network: zcash.ZcashNetwork.mainnet,
      clientFactory: (_) => client,
      requestTimeout: const Duration(milliseconds: 10),
    );

    await expectLater(
      session.replaceNode(node()),
      throwsA(
        isA<ZcashReadinessTimeoutException>().having(
          (error) => error.phase,
          'phase',
          'getTipHeight',
        ),
      ),
    );
    expect(client.closeCalls, 1);
  });

  test('a node has 30 seconds to answer when the session connects, the '
      'setup of the connection included', () {
    fakeAsync((async) {
      final answer = Completer<zcash.LightdInfo>();
      final slow = FakeLightwalletdClient(
        chainName: 'main',
        tipHeight: 42,
        infoCompleter: answer,
      );
      final silent = FakeLightwalletdClient(
        chainName: 'main',
        tipHeight: 43,
        neverInfo: true,
      );
      final clients = [slow, silent];
      final session = ZcashAccountSession(
        network: zcash.ZcashNetwork.mainnet,
        clientFactory: (_) => clients.removeAt(0),
      );

      // Over a slow link, setting up a connection took a test phone nearly
      // nine seconds.
      ZcashSessionReadiness? readiness;
      session.replaceNode(node()).then((ready) => readiness = ready);
      async.elapse(const Duration(seconds: 10));
      answer.complete(nodeInfo('main'));
      async.flushMicrotasks();
      expect(readiness?.tipHeight, 42);

      // One that never answers is given up on after 30 seconds.
      Object? failure;
      session
          .replaceNode(node(host: 'silent.example'))
          .then<void>((_) {}, onError: (Object error) => failure = error);
      async.elapse(const Duration(seconds: 29));
      expect(failure, isNull);
      async.elapse(const Duration(seconds: 1));
      expect(
        failure,
        isA<ZcashReadinessTimeoutException>()
            .having((error) => error.phase, 'phase', 'getLightdInfo')
            .having(
              (error) => error.timeout,
              'timeout',
              const Duration(seconds: 30),
            ),
      );
      expect(silent.closeCalls, 1);
      expect(slow.closeCalls, 0);

      session.close();
      async.flushMicrotasks();
    });
  });

  test('closing a connection waits at most 5 seconds for it', () {
    fakeAsync((async) {
      final stuck = NeverClosingLightwalletdClient();
      final next = FakeLightwalletdClient(chainName: 'main', tipHeight: 43);
      final clients = <FakeLightwalletdClient>[stuck, next];
      final session = ZcashAccountSession(
        network: zcash.ZcashNetwork.mainnet,
        clientFactory: (_) => clients.removeAt(0),
      );
      session.replaceNode(node());
      async.flushMicrotasks();

      // A replacement closes the connection it replaces before it returns.
      ZcashSessionReadiness? readiness;
      session
          .replaceNode(node(host: 'next.example'))
          .then((ready) => readiness = ready);
      async.elapse(const Duration(milliseconds: 4900));
      expect(readiness, isNull);
      async.elapse(const Duration(milliseconds: 100));
      expect(readiness?.tipHeight, 43);
      expect(stuck.closeCalls, 1);

      session.close();
      async.flushMicrotasks();
    });
  });

  test('bounds readiness when pinging the active client', () async {
    final client = FakeLightwalletdClient(chainName: 'main', tipHeight: 42);
    final session = ZcashAccountSession(
      network: zcash.ZcashNetwork.mainnet,
      clientFactory: (_) => client,
      requestTimeout: const Duration(milliseconds: 10),
    );
    await session.replaceNode(node());
    client.neverTip = true;

    expect(await session.ping(), isFalse);
    expect(client.closeCalls, 0);
  });

  test('a host with a trailing slash names the same endpoint', () {
    final endpoint = ZcashEndpoint.fromNode(
      node(host: 'https://lightwalletd.example/'),
      zcash.ZcashNetwork.mainnet,
    );
    expect(endpoint.host, 'lightwalletd.example');
    expect(
      endpoint.host,
      ZcashEndpoint.fromNode(
        node(host: 'https://lightwalletd.example'),
        zcash.ZcashNetwork.mainnet,
      ).host,
    );
  });

  test('a closed session reports that nothing was submitted', () async {
    final client = SubmittingLightwalletdClient();
    final session = ZcashAccountSession(
      network: zcash.ZcashNetwork.mainnet,
      clientFactory: (_) => client,
    );
    await session.replaceNode(node());
    await session.close();

    await expectLater(
      session.submitTransactionHex('00'),
      throwsA(isA<ZcashNotSubmittedException>()),
    );
    expect(client.submitted, isEmpty);
  });

  test('rejects ambiguous or contradictory Stack node endpoints', () {
    final invalid = [
      node(host: ''),
      node(host: 'https://lightwalletd.example', useSSL: false),
      node(host: 'http://lightwalletd.example', useSSL: true),
      node(host: 'https://user@lightwalletd.example'),
      node(host: 'https://lightwalletd.example/rpc'),
      node(host: 'https://lightwalletd.example//'),
      node(host: 'https://lightwalletd.example?network=main'),
      node(host: 'https://lightwalletd.example:9067', port: 443),
      node(port: 0),
      node(port: 65536),
    ];

    for (final value in invalid) {
      expect(
        () => ZcashEndpoint.fromNode(value, zcash.ZcashNetwork.mainnet),
        throwsA(isA<ZcashNodeSettingsException>()),
        reason: value.toString(),
      );
    }
  });

  test(
    'successful replacement advances generation and closes exactly once',
    () async {
      final first = FakeLightwalletdClient(chainName: 'main', tipHeight: 42);
      final second = FakeLightwalletdClient(chainName: 'main', tipHeight: 43);
      final clients = [first, second];
      final session = ZcashAccountSession(
        network: zcash.ZcashNetwork.mainnet,
        clientFactory: (_) => clients.removeAt(0),
        requestTimeout: const Duration(milliseconds: 100),
      );

      expect(session.generation, 0);
      await session.replaceNode(node());
      expect(session.generation, 1);
      await session.replaceNode(node(host: 'replacement.example'));
      expect(session.generation, 2);
      expect(first.closeCalls, 1);
      expect(second.closeCalls, 0);

      await session.close();
      expect(session.generation, 3);
      await session.close();
      expect(session.generation, 3);
      expect(first.closeCalls, 1);
      expect(second.closeCalls, 1);
    },
  );

  test('only the validated endpoint and route can submit', () async {
    final client = SubmittingLightwalletdClient();
    final session = ZcashAccountSession(
      network: zcash.ZcashNetwork.mainnet,
      clientFactory: (_) => client,
    );
    addTearDown(session.close);
    final proxy = (host: InternetAddress.loopbackIPv4, port: 9050);
    expect(session.canSubmit, isFalse);
    await session.replaceNode(node(), proxy: proxy);
    expect(session.canSubmit, isTrue);
    expect(session.isReadyFor(node(), proxy: proxy), isTrue);
    expect(session.isReadyFor(node()), isFalse);
    expect(
      session.isReadyFor(node(host: 'another.example'), proxy: proxy),
      isFalse,
    );
    session.invalidateDispatch();
    expect(client.closeCalls, 1);
    expect(await session.ping(), isFalse);
    expect(session.isReadyFor(node(), proxy: proxy), isFalse);
    expect(session.canSubmit, isFalse);
    await expectLater(
      session.submitTransactionHex('00'),
      throwsA(isA<ZcashNotSubmittedException>()),
    );
    expect(client.submitted, isEmpty);
  });

  test('a pending replacement prevents memo lookup on the old node', () async {
    final active = _MemoClient();
    final answer = Completer<zcash.LightdInfo>();
    final candidate = FakeLightwalletdClient(
      chainName: 'main',
      tipHeight: 43,
      infoCompleter: answer,
    );
    final clients = [active, candidate];
    final session = ZcashAccountSession(
      network: zcash.ZcashNetwork.mainnet,
      clientFactory: (_) => clients.removeAt(0),
    );
    addTearDown(session.close);
    await session.replaceNode(node());
    final opening = session.replaceNode(node(host: 'replacement.example'));
    try {
      expect(() => session.transactionHex('00' * 32), throwsStateError);
      expect(active.requests, isEmpty);
    } finally {
      answer.complete(nodeInfo('main'));
      await opening;
    }
  });

  test('a pending replacement prevents dispatch to the old node', () async {
    final active = SubmittingLightwalletdClient();
    final answer = Completer<zcash.LightdInfo>();
    final candidate = FakeLightwalletdClient(
      chainName: 'main',
      tipHeight: 43,
      infoCompleter: answer,
    );
    final clients = [active, candidate];
    final session = ZcashAccountSession(
      network: zcash.ZcashNetwork.mainnet,
      clientFactory: (_) => clients.removeAt(0),
    );
    addTearDown(session.close);
    await session.replaceNode(node());
    final opening = session.replaceNode(node(host: 'replacement.example'));
    try {
      await expectLater(
        session.submitTransactionHex('00'),
        throwsA(isA<ZcashNotSubmittedException>()),
      );
      expect(active.submitted, isEmpty);
    } finally {
      answer.complete(nodeInfo('main'));
      await opening;
    }
  });

  test('close prevents an in-flight replacement from installing', () async {
    final active = FakeLightwalletdClient(chainName: 'main', tipHeight: 42);
    final delayedInfo = Completer<zcash.LightdInfo>();
    final candidate = FakeLightwalletdClient(
      chainName: 'main',
      tipHeight: 43,
      infoCompleter: delayedInfo,
    );
    final clients = [active, candidate];
    final session = ZcashAccountSession(
      network: zcash.ZcashNetwork.mainnet,
      clientFactory: (_) => clients.removeAt(0),
      requestTimeout: const Duration(milliseconds: 100),
    );
    await session.replaceNode(node());

    final replacement = session.replaceNode(node(host: 'delayed.example'));
    await Future<void>.delayed(Duration.zero);
    expect(candidate.infoCalls, 1);

    // The close ends the replacement at once, so listen before it.
    final closed = expectLater(replacement, throwsStateError);
    await session.close();
    await closed;
    delayedInfo.complete(nodeInfo('main'));
    await Future<void>.delayed(Duration.zero);

    expect(session.generation, 2);
    expect(active.closeCalls, 1);
    expect(candidate.closeCalls, 1);
    expect(await session.ping(), isFalse);
    await session.close();
    expect(active.closeCalls, 1);
    expect(candidate.closeCalls, 1);
  });
}

class _MemoClient extends SubmittingLightwalletdClient
    implements ZcashLightwalletdTransactionClient {
  final requests = <String>[];

  @override
  Future<String> getTransactionHex(String txid) async {
    requests.add(txid);
    return '00';
  }
}
