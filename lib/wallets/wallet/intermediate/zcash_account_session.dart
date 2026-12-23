import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

import '../../../models/node_model.dart';

typedef ZcashLightwalletdClientFactory = ZcashLightwalletdClient Function(
  ZcashEndpoint endpoint,
);

abstract interface class ZcashLightwalletdClient {
  Future<zcash.LightdInfo> getInfo();

  Future<int> getTipHeight();

  Future<void> close();
}

/// What a sync reads from the chain.
abstract interface class ZcashSyncDataSource {
  /// The last block of the node. Its hash is empty when the node leaves it out.
  Future<({int height, String hash})> getTip();

  Future<zcash.ZcashLightwalletdScanSource> getBlockRange(int start, int end);

  Future<zcash.TreeState> getTreeState(int height);

  Future<String?> getBlockHash(int height);
}

abstract interface class ZcashLightwalletdSyncClient
    implements ZcashLightwalletdClient, ZcashSyncDataSource {}

abstract interface class ZcashLightwalletdSendClient {
  Future<ZcashSubmissionAcknowledgement> submitTransaction(
    Uint8List transaction,
  );
}

/// A server that hands out a transaction by its id.
abstract interface class ZcashLightwalletdTransactionClient {
  /// The transaction [txid] names, as hex. It is the one the id is the hash
  /// of, or this throws.
  Future<String> getTransactionHex(String txid);
}

class ZcashSubmissionAcknowledgement {
  const ZcashSubmissionAcknowledgement({
    required this.errorCode,
    required this.errorMessage,
  });

  final int errorCode;
  final String errorMessage;

  bool get accepted => errorCode == 0;
}

class ZcashBroadcastRejectedException implements Exception {
  const ZcashBroadcastRejectedException({
    required this.errorCode,
    required this.message,
  });

  final int errorCode;
  final String message;

  @override
  String toString() => 'ZcashBroadcastRejectedException($errorCode): $message';
}

/// A transaction that was not handed to a node: nothing left the wallet, so
/// what it spends is free, unlike after a submission without an answer.
class ZcashNotSubmittedException implements Exception {
  const ZcashNotSubmittedException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// A SOCKS5 proxy a connection is made through: Tor's.
typedef ZcashProxy = ({InternetAddress host, int port});

/// Tor is in use and not connected, and its killswitch allows no other way
/// to the node.
class ZcashTorNotConnectedException implements Exception {
  const ZcashTorNotConnectedException();

  @override
  String toString() => 'Tor is not connected';
}

class ZcashEndpoint {
  const ZcashEndpoint({
    required this.host,
    required this.port,
    required this.useTls,
    required this.network,
    this.proxy,
    this.isolation,
  });

  factory ZcashEndpoint.fromNode(
    NodeModel node,
    zcash.ZcashNetwork network, {
    ZcashProxy? proxy,
    String? isolation,
  }) {
    final value = node.host.trim();
    if (value.isEmpty) {
      throw const ZcashNodeSettingsException('The node has no address.');
    }
    if (node.port < 1 || node.port > 65535) {
      throw const ZcashNodeSettingsException(
        'The node port must be between 1 and 65535.',
      );
    }

    final hasScheme = value.contains('://');
    final uri = Uri.tryParse(
      hasScheme ? value : '${node.useSSL ? 'https' : 'http'}://$value',
    );
    if (uri == null ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        (uri.path.isNotEmpty && uri.path != '/') ||
        uri.hasQuery ||
        uri.hasFragment) {
      throw const ZcashNodeSettingsException(
        'The node address is not valid. Enter the host name alone, with no '
        'path after it.',
      );
    }
    if (uri.scheme != 'http' && uri.scheme != 'https') {
      throw const ZcashNodeSettingsException(
        'The node address must start with https://, with http://, or with '
        'the host name.',
      );
    }
    if ((uri.scheme == 'https') != node.useSSL) {
      throw const ZcashNodeSettingsException(
        'The node address and Use SSL disagree: an address that starts with '
        'https:// needs Use SSL on, and one that starts with http:// needs '
        'it off.',
      );
    }
    if (uri.hasPort && uri.port != node.port) {
      throw const ZcashNodeSettingsException(
        'The port in the node address is not the port of the node.',
      );
    }
    // Without the proxy, the name would go to the system's resolver.
    final host = uri.host.toLowerCase();
    if (proxy == null &&
        (host.endsWith('.onion') || host.endsWith('.onion.'))) {
      throw const ZcashNodeSettingsException(
        'The node is an onion service, which only Tor can reach. Connect Tor '
        'to use it.',
      );
    }

    return ZcashEndpoint(
      host: uri.host,
      port: node.port,
      useTls: node.useSSL,
      network: network,
      proxy: proxy,
      isolation: isolation,
    );
  }

  final String host;
  final int port;
  final bool useTls;
  final zcash.ZcashNetwork network;

  /// The proxy the connection goes through, which also resolves [host].
  /// Null for a direct connection.
  final ZcashProxy? proxy;

  /// Given to [proxy] as the username and password of the connection. Tor
  /// gives each pair circuits of their own, so a connection with a fresh
  /// one shares no circuit with any other.
  final String? isolation;

  @override
  bool operator ==(Object other) =>
      other is ZcashEndpoint &&
      other.host == host &&
      other.port == port &&
      other.useTls == useTls &&
      other.network == network &&
      other.proxy == proxy;

  @override
  int get hashCode => Object.hash(host, port, useTls, network, proxy);
}

class ZcashSessionReadiness {
  const ZcashSessionReadiness({required this.info, required this.tipHeight});

  final zcash.LightdInfo info;
  final int tipHeight;
}

/// Node settings that name no single endpoint, or one the wallet cannot use.
/// Its message says, in words for the user, what to correct.
class ZcashNodeSettingsException implements Exception {
  const ZcashNodeSettingsException(this.message);

  final String message;

  @override
  String toString() => message;
}

class ZcashNetworkMismatchException implements Exception {
  const ZcashNetworkMismatchException({
    required this.expected,
    required this.actual,
  });

  final String expected;
  final String actual;

  @override
  String toString() =>
      'ZcashNetworkMismatchException: expected $expected, got $actual';
}

class ZcashReadinessTimeoutException implements Exception {
  const ZcashReadinessTimeoutException({
    required this.phase,
    required this.timeout,
  });

  final String phase;
  final Duration timeout;

  @override
  String toString() =>
      'ZcashReadinessTimeoutException: $phase exceeded $timeout';
}

class ZcashAccountSession {
  static const int maximumBlockHeight = 0xffffffff;

  /// Whether [node] is a lightwalletd of [network] that answers, through
  /// [proxy] when one is given, and is new enough for a wallet, for the node
  /// form's connection test.
  static Future<bool> answers(
    NodeModel node,
    zcash.ZcashNetwork network, {
    ZcashProxy? proxy,
    ZcashLightwalletdClientFactory? clientFactory,
  }) async {
    final session = ZcashAccountSession(
      network: network,
      clientFactory: clientFactory,
      // The test of an Electrum server waits as long: 5 seconds, and 30
      // through Tor.
      requestTimeout: Duration(seconds: proxy == null ? 5 : 30),
    );
    try {
      await session.replaceNode(node, proxy: proxy);
      return true;
    } catch (_) {
      return false;
    } finally {
      await session.close();
    }
  }

  ZcashAccountSession({
    required this.network,
    ZcashLightwalletdClientFactory? clientFactory,
    this.requestTimeout = const Duration(seconds: 30),
    this.broadcastTimeout = const Duration(seconds: 30),
  }) : _clientFactory = clientFactory ?? _productionClient;

  final zcash.ZcashNetwork network;

  /// How long a node has to answer each of the two requests that check it
  /// when the session connects to it or pings it, the setup of a new
  /// connection included. By default as long as the backend's client gives
  /// a request: over a slow link the setup alone has taken nearly nine
  /// seconds.
  final Duration requestTimeout;

  /// How long to wait for a node to answer a submitted transaction. A node
  /// validates the transaction before it answers, and a wait that ends early
  /// leaves the wallet not knowing whether the transaction was accepted.
  final Duration broadcastTimeout;

  /// How long closing a connection waits for the calls under way on it.
  static const Duration closeTimeout = Duration(seconds: 5);

  final ZcashLightwalletdClientFactory _clientFactory;

  ZcashLightwalletdClient? _client;
  ZcashEndpoint? _readyEndpoint;
  Future<void>? _retiring;
  int _generation = 0;
  int _replacementRequest = 0;
  bool _closed = false;

  /// Completes when the session is closed, and stops a connection that is
  /// still being made.
  final _closing = Completer<void>();

  /// Changes whenever the active endpoint changes or closes, invalidating work
  /// prepared against an earlier account session.
  int get generation => _generation;

  /// Retire the wallet's transport before waiting for Wi-Fi or Tor. Sync
  /// and witness jobs can hold a direct reference to this client.
  void invalidateDispatch() {
    _stopDispatch();
    _retiring ??= _closeClient(_client);
  }

  void _stopDispatch() {
    _readyEndpoint = null;
    _replacementRequest++;
  }

  bool get canSubmit =>
      _readyEndpoint != null && _client is ZcashLightwalletdSendClient;

  bool isReadyFor(NodeModel node, {ZcashProxy? proxy}) =>
      _readyEndpoint != null &&
      _readyEndpoint == ZcashEndpoint.fromNode(node, network, proxy: proxy);

  ZcashLightwalletdSyncClient? get syncClient {
    if (_readyEndpoint == null) return null;
    final client = _client;
    return client is ZcashLightwalletdSyncClient ? client : null;
  }

  /// Connects to [node], through [proxy] when one is given, and makes that
  /// the session's connection once the node has answered.
  /// With [isolation] the connection goes through [proxy] on circuits of
  /// its own: see [ZcashEndpoint.isolation].
  Future<ZcashSessionReadiness> replaceNode(
    NodeModel node, {
    ZcashProxy? proxy,
    String? isolation,
  }) async {
    if (_closed) {
      throw StateError('The Zcash account session is closed');
    }
    _stopDispatch();
    final replacementRequest = _replacementRequest;
    final endpoint = ZcashEndpoint.fromNode(
      node,
      network,
      proxy: proxy,
      isolation: isolation,
    );
    final replacement = _clientFactory(endpoint);
    late final ZcashSessionReadiness readiness;
    final ready = _readiness(replacement);
    try {
      // A node that does not answer, as one through Tor that has no
      // circuit yet, holds this up until its timeout, 30 seconds a request,
      // unless the session is closed meanwhile.
      readiness = await Future.any([
        ready,
        _closing.future.then<ZcashSessionReadiness>(
          (_) => throw StateError('The Zcash account session is closed'),
        ),
      ]);
    } catch (_) {
      ready.ignore();
      if (_closed) {
        // Its requests end on their own: the close does not wait for them.
        unawaited(_closeClient(replacement));
      } else {
        await _closeClient(replacement);
      }
      rethrow;
    }
    if (_closed || replacementRequest != _replacementRequest) {
      await _closeClient(replacement);
      throw StateError('The Zcash account session replacement was superseded');
    }

    final previous = _client;
    final retiring = _retiring;
    _retiring = null;
    _client = replacement;
    _readyEndpoint = endpoint;
    _generation++;
    await (retiring ?? _closeClient(previous));
    return readiness;
  }

  Future<bool> ping() async {
    if (_closed || _retiring != null) return false;
    final client = _client;
    if (client == null) return false;
    try {
      await _readiness(client);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// The transaction [txid] names, as hex, from the node. The node learns
  /// from the request that this transaction is of interest here.
  Future<String> transactionHex(String txid) {
    final client = _client;
    if (_readyEndpoint == null ||
        client is! ZcashLightwalletdTransactionClient) {
      throw StateError('The Zcash session cannot fetch a transaction');
    }
    return (client as ZcashLightwalletdTransactionClient).getTransactionHex(
      txid,
    );
  }

  Future<ZcashSubmissionAcknowledgement> submitTransactionHex(
    String transactionHex,
  ) async {
    if (_closed) {
      throw const ZcashNotSubmittedException(
        'The Zcash account session is closed',
      );
    }
    final client = _client;
    if (_readyEndpoint == null || client is! ZcashLightwalletdSendClient) {
      throw const ZcashNotSubmittedException(
        'The active Zcash session cannot submit transactions',
      );
    }
    final submitter = client as ZcashLightwalletdSendClient;
    final bytes = _decodeTransactionHex(transactionHex);
    late final ZcashSubmissionAcknowledgement acknowledgement;
    try {
      acknowledgement = await submitter
          .submitTransaction(bytes)
          .timeout(broadcastTimeout);
    } on TimeoutException {
      throw ZcashReadinessTimeoutException(
        phase: 'sendTransaction',
        timeout: broadcastTimeout,
      );
    }
    if (!acknowledgement.accepted) {
      throw ZcashBroadcastRejectedException(
        errorCode: acknowledgement.errorCode,
        message: acknowledgement.errorMessage,
      );
    }
    return acknowledgement;
  }

  Future<ZcashSessionReadiness> _readiness(
    ZcashLightwalletdClient client,
  ) async {
    late final zcash.LightdInfo info;
    try {
      info = await client.getInfo().timeout(requestTimeout);
    } on TimeoutException {
      throw ZcashReadinessTimeoutException(
        phase: 'getLightdInfo',
        timeout: requestTimeout,
      );
    }
    final expectedChainName = switch (network) {
      zcash.ZcashNetwork.mainnet => 'main',
      // Lightwalletd's protocol exposes only `main` and `test`. Regtest uses
      // the `test` identity, so chainName alone cannot distinguish those two.
      zcash.ZcashNetwork.testnet || zcash.ZcashNetwork.regtest => 'test',
    };
    if (info.chainName != expectedChainName) {
      throw ZcashNetworkMismatchException(
        expected: expectedChainName,
        actual: info.chainName,
      );
    }
    if (!zcash.servesWalletBlocks(info)) {
      throw const ZcashNodeSettingsException(
        'The software of the node is too old for this wallet, which needs '
        'lightwalletd 0.5.4 or newer. Choose another node in the settings.',
      );
    }
    late final int tipHeight;
    try {
      tipHeight = await client.getTipHeight().timeout(requestTimeout);
    } on TimeoutException {
      throw ZcashReadinessTimeoutException(
        phase: 'getTipHeight',
        timeout: requestTimeout,
      );
    }
    if (tipHeight < 0 || tipHeight > maximumBlockHeight) {
      throw StateError(
        'Zcash lightwalletd tip must be between 0 and $maximumBlockHeight',
      );
    }
    return ZcashSessionReadiness(info: info, tipHeight: tipHeight);
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _closing.complete();
    invalidateDispatch();
    if (_client != null) _generation++;
    _client = null;
    await _retiring;
  }

  Future<void> _closeClient(ZcashLightwalletdClient? client) async {
    if (client == null) return;
    try {
      await client.close().timeout(closeTimeout);
    } catch (_) {
      // Closing is best effort after the active reference has been removed.
    }
  }

  static ZcashLightwalletdClient _productionClient(ZcashEndpoint endpoint) =>
      _ProductionZcashLightwalletdClient(
        zcash.LightwalletdClient(
          host: endpoint.host,
          port: endpoint.port,
          useTls: endpoint.useTls,
          socksProxy: switch (endpoint.proxy) {
            final proxy? => zcash.Socks5Proxy(
              host: proxy.host,
              port: proxy.port,
              username: endpoint.isolation,
              password: endpoint.isolation,
            ),
            null => null,
          },
        ),
      );
}

class _ProductionZcashLightwalletdClient
    implements
        ZcashLightwalletdSyncClient,
        ZcashLightwalletdSendClient,
        ZcashLightwalletdTransactionClient {
  _ProductionZcashLightwalletdClient(this._client);

  final zcash.LightwalletdClient _client;

  @override
  Future<zcash.LightdInfo> getInfo() => _client.getInfo();

  @override
  Future<int> getTipHeight() => _client.getTipHeight();

  @override
  Future<({int height, String hash})> getTip() async {
    final tip = await _client.getLatestBlock();
    return (height: tip.height.toInt(), hash: _hex(tip.hash));
  }

  /// The most blocks asked for in one request, so that each call to the
  /// node stays short. The client limits the wait for each block of a
  /// range, not for the whole of it.
  static const _blocksPerRequest = 1000;

  @override
  Future<zcash.ZcashLightwalletdScanSource> getBlockRange(
    int start,
    int end,
  ) async {
    final blocks = <zcash.CompactBlock>[];
    for (var from = start; from <= end; from += _blocksPerRequest) {
      final to = from + _blocksPerRequest - 1;
      blocks.addAll(
        await _client.getBlockRangeByHeight(from, to < end ? to : end).toList(),
      );
    }
    return zcash.ZcashLightwalletdScanSource(blocks);
  }

  /// The wait for an answer to a request the client sets no deadline on. A
  /// connection that stalls would otherwise hold a refresh for good.
  static const _answerTimeout = Duration(seconds: 30);

  @override
  Future<zcash.TreeState> getTreeState(int height) async =>
      zcash.treeStateFromLightwalletd(
        await _client.getTreeStateAtHeight(height).timeout(_answerTimeout),
      );

  @override
  Future<String> getTransactionHex(String txid) async {
    final raw = await _client
        .getTransaction(
          zcash.TxFilter(
            hash: _decodeTransactionHex(zcash.reverseTxidByteOrder(txid)),
          ),
        )
        .timeout(_answerTimeout);
    if (raw.data.isEmpty || raw.data.length > 2000000) {
      throw StateError('transaction has an invalid byte length');
    }
    final txHex = _hex(raw.data);
    if (zcash.transactionTxid(txHex: txHex).txid.toLowerCase() !=
        txid.toLowerCase()) {
      throw StateError('the node answered with another transaction');
    }
    return txHex;
  }

  @override
  Future<String?> getBlockHash(int height) async {
    try {
      return (await getBlockRange(height, height)).lastBlockHash;
    } on Object {
      // The server answers with an error for a height it has no block at, and
      // null says so. A request that failed for another reason must not read
      // as that: the sync would take it for a reorganization.
      if (height <= await _client.getTipHeight()) rethrow;
      return null;
    }
  }

  @override
  Future<ZcashSubmissionAcknowledgement> submitTransaction(
    Uint8List transaction,
  ) async {
    final response = await _client.sendTransaction(transaction);
    return ZcashSubmissionAcknowledgement(
      errorCode: response.errorCode,
      errorMessage: response.errorMessage,
    );
  }

  @override
  Future<void> close() => _client.close();
}

String _hex(List<int> bytes) =>
    [for (final byte in bytes) byte.toRadixString(16).padLeft(2, '0')].join();

Uint8List _decodeTransactionHex(String value) {
  if (value.isEmpty || value.length.isOdd) {
    throw const FormatException(
      'A Zcash transaction must be nonempty, even-length hexadecimal',
    );
  }
  final bytes = Uint8List(value.length ~/ 2);
  for (var i = 0; i < bytes.length; i++) {
    final byte = int.tryParse(value.substring(i * 2, i * 2 + 2), radix: 16);
    if (byte == null) {
      throw const FormatException('A Zcash transaction must be hexadecimal');
    }
    bytes[i] = byte;
  }
  return bytes;
}
