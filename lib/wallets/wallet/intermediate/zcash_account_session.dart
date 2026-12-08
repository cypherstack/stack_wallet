import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:fixnum/fixnum.dart';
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

abstract interface class ZcashLightwalletdTransparentClient {
  Future<ZcashTransparentActivityResult> getTransparentAddressActivity(
    List<String> addresses, {
    required int startHeight,
    required int chainHeight,
  });

  /// [maxUtxos] null reads every unspent coin of the wallet, a page at a
  /// time.
  Future<zcash.ZcashTransparentRefresh> getTransparentRefresh(
    zcash.ZcashTransparentState state, {
    int maxRangeSize = 1000,
    int? maxUtxos,
    Set<String> knownSpentOutpoints = const {},
  });
}

class ZcashAuthenticatedTransparentTransaction {
  const ZcashAuthenticatedTransparentTransaction({
    required this.summary,
    required this.height,
    required this.blockHash,
    required this.blockTime,
    this.rawTransactionHex,
  });

  final String? rawTransactionHex;
  final zcash.ZcashTransactionSummary summary;
  final int height;
  final String blockHash;
  final int? blockTime;
}

class ZcashTransparentActivityResult {
  ZcashTransparentActivityResult({
    required Set<String> activeAddresses,
    Iterable<ZcashAuthenticatedTransparentTransaction> transactions = const [],
  }) : activeAddresses = Set.unmodifiable(activeAddresses),
       transactions = List.unmodifiable(transactions);

  final Set<String> activeAddresses;
  final List<ZcashAuthenticatedTransparentTransaction> transactions;

  static final empty = ZcashTransparentActivityResult(
    activeAddresses: const {},
  );
}

class ZcashDecodedTransparentTransactionCandidate {
  const ZcashDecodedTransparentTransactionCandidate({
    required this.summary,
    required this.computedTxid,
    required this.height,
    required this.rawTransactionHex,
  });

  final zcash.ZcashTransactionSummary summary;
  final String computedTxid;
  final int height;
  final String rawTransactionHex;
}

/// More of a wallet's transparent transactions in one range of heights than
/// are read at once. A smaller range holds fewer.
class ZcashTransparentHistoryLimitException implements Exception {
  const ZcashTransparentHistoryLimitException(this.maxTransactions);

  final int maxTransactions;

  @override
  String toString() =>
      'transparent history exceeds the bounded '
      '$maxTransactions-transaction limit';
}

/// The transparent activity from [startHeight] to [chainHeight], read a
/// window of heights at a time with [window]. A window that throws a
/// [ZcashTransparentHistoryLimitException] is read again as its two halves,
/// down to a single block, so a history has no limit while what is held of
/// it unauthenticated, the raw transactions of one window, has one.
Future<ZcashTransparentActivityResult>
collectZcashTransparentActivityInWindows({
  required int startHeight,
  required int chainHeight,
  required Future<ZcashTransparentActivityResult> Function(int start, int end)
  window,
}) async {
  final active = <String>{};
  final transactions = <ZcashAuthenticatedTransparentTransaction>[];
  // The windows still to read, the lowest last.
  final pending = [(startHeight, chainHeight)];
  while (pending.isNotEmpty) {
    final (start, end) = pending.removeLast();
    final ZcashTransparentActivityResult result;
    try {
      result = await window(start, end);
    } on ZcashTransparentHistoryLimitException {
      if (start == end) rethrow;
      final middle = start + (end - start) ~/ 2;
      pending
        ..add((middle + 1, end))
        ..add((start, middle));
      continue;
    }
    active.addAll(result.activeAddresses);
    transactions.addAll(result.transactions);
  }
  return ZcashTransparentActivityResult(
    activeAddresses: active,
    transactions: transactions,
  );
}

String normalizeZcashTransactionId(String value) {
  if (!RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(value)) {
    throw const FormatException(
      'Zcash transaction ids must be exactly 64 hexadecimal characters',
    );
  }
  return value.toLowerCase();
}

ZcashDecodedTransparentTransactionCandidate _normalizeCandidate(
  ZcashDecodedTransparentTransactionCandidate candidate,
) {
  final decoded = normalizeZcashTransactionId(candidate.summary.txid);
  final computed = normalizeZcashTransactionId(candidate.computedTxid);
  if (decoded != computed) {
    throw StateError(
      'decoded transparent transaction id does not match its raw bytes',
    );
  }
  final json = candidate.summary.toJson()..['txid'] = decoded;
  return ZcashDecodedTransparentTransactionCandidate(
    summary: zcash.ZcashTransactionSummary.fromJson(json),
    computedTxid: computed,
    height: candidate.height,
    rawTransactionHex: candidate.rawTransactionHex.toLowerCase(),
  );
}

Future<bool> collectZcashTransparentTransactionStream({
  required Stream<ZcashDecodedTransparentTransactionCandidate> stream,
  required Map<String, ZcashDecodedTransparentTransactionCandidate> into,
  int maxTransactions = 10000,
}) async {
  var active = false;
  await for (final value in stream) {
    active = true;
    final candidate = _normalizeCandidate(value);
    final txid = candidate.computedTxid;
    final existing = into[txid];
    if (existing != null &&
        (existing.height != candidate.height ||
            existing.rawTransactionHex != candidate.rawTransactionHex)) {
      throw StateError(
        'lightwalletd returned conflicting transparent transaction data',
      );
    }
    if (existing == null && into.length >= maxTransactions) {
      throw ZcashTransparentHistoryLimitException(maxTransactions);
    }
    into[txid] = candidate;
  }
  return active;
}

Future<List<ZcashAuthenticatedTransparentTransaction>>
authenticateZcashTransparentTransactions({
  required Iterable<ZcashDecodedTransparentTransactionCandidate> candidates,
  required int startHeight,
  required int chainHeight,
  required Future<zcash.CompactBlock> Function(int height) loadBlock,
  int maxTransactions = 10000,

  /// How many blocks are asked for at once: one after the other, a history
  /// of a few hundred transactions takes longer than a block.
  int concurrentBlockLoads = 16,
}) async {
  final unique = <String, ZcashDecodedTransparentTransactionCandidate>{};
  for (final value in candidates) {
    final candidate = _normalizeCandidate(value);
    if (candidate.height < startHeight || candidate.height > chainHeight) {
      throw StateError(
        'transparent transaction height is outside the requested range',
      );
    }
    final existing = unique[candidate.computedTxid];
    if (existing != null &&
        (existing.height != candidate.height ||
            existing.rawTransactionHex != candidate.rawTransactionHex)) {
      throw StateError(
        'one transparent transaction was returned with conflicting data',
      );
    }
    unique[candidate.computedTxid] = candidate;
    if (unique.length > maxTransactions) {
      throw ZcashTransparentHistoryLimitException(maxTransactions);
    }
  }

  // Of each block, what the check below needs: a block with its transparent
  // data is large, and a long history has many.
  final blocks = <int, ({String hash, int? time, Set<String> txids})>{};
  final heights = unique.values.map((value) => value.height).toSet().toList();
  for (var from = 0; from < heights.length; from += concurrentBlockLoads) {
    final to = from + concurrentBlockLoads < heights.length
        ? from + concurrentBlockLoads
        : heights.length;
    final batch = heights.sublist(from, to);
    final loaded = await Future.wait([
      for (final height in batch) loadBlock(height),
    ]);
    for (var i = 0; i < batch.length; i++) {
      final block = loaded[i];
      if (block.height.toInt() != batch[i] || block.hash.length != 32) {
        throw StateError(
          'lightwalletd returned an invalid block for transparent history',
        );
      }
      blocks[batch[i]] = (
        hash: _hex(block.hash),
        time: block.hasTime() && block.time > 0 ? block.time : null,
        txids: {for (final transaction in block.vtx) _hex(transaction.txid)},
      );
    }
  }
  final authenticated = <ZcashAuthenticatedTransparentTransaction>[];
  for (final candidate in unique.values) {
    final block = blocks[candidate.height]!;
    final protocolTxid = zcash.reverseTxidByteOrder(candidate.computedTxid);
    if (!block.txids.contains(protocolTxid)) {
      throw StateError(
        'transparent transaction is absent from its claimed canonical block',
      );
    }
    authenticated.add(
      ZcashAuthenticatedTransparentTransaction(
        summary: candidate.summary,
        rawTransactionHex: candidate.rawTransactionHex,
        height: candidate.height,
        blockHash: block.hash,
        blockTime: block.time,
      ),
    );
  }
  return authenticated;
}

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

/// Node settings that name no single endpoint. Its message says, in words
/// for the user, what to correct.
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
  /// [proxy] when one is given, for the node form's connection test.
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
        endpoint.network,
      );
}

class _ProductionZcashLightwalletdClient
    implements
        ZcashLightwalletdSyncClient,
        ZcashLightwalletdTransparentClient,
        ZcashLightwalletdSendClient,
        ZcashLightwalletdTransactionClient {
  _ProductionZcashLightwalletdClient(this._client, this.endpointNetwork);

  final zcash.LightwalletdClient _client;
  final zcash.ZcashNetwork endpointNetwork;

  @override
  Future<ZcashTransparentActivityResult> getTransparentAddressActivity(
    List<String> addresses, {
    required int startHeight,
    required int chainHeight,
  }) async {
    if (startHeight < 1 || chainHeight < startHeight) {
      throw ArgumentError(
        'transparent activity range must be positive and ordered',
      );
    }
    if (addresses.isEmpty || addresses.any((address) => address.isEmpty)) {
      throw ArgumentError.value(
        addresses,
        'addresses',
        'must contain non-empty transparent addresses',
      );
    }
    return collectZcashTransparentActivityInWindows(
      startHeight: startHeight,
      chainHeight: chainHeight,
      window: (start, end) => _transparentActivityIn(addresses, start, end),
    );
  }

  Future<ZcashTransparentActivityResult> _transparentActivityIn(
    List<String> addresses,
    int startHeight,
    int chainHeight,
  ) async {
    final active = <String>{};
    final rawByTxid = <String, ZcashDecodedTransparentTransactionCandidate>{};
    // Each address is intentionally queried separately because lightwalletd's
    // transaction-history filter has a single-address contract. This reveals
    // the registered window's common ownership to the configured endpoint;
    // cap discovery and limit concurrency to gap-sized batches. The resulting
    // transactions are authenticated against their claimed
    // canonical blocks below before they can enter restored wallet state.
    for (var start = 0; start < addresses.length; start += 20) {
      final end = start + 20 < addresses.length ? start + 20 : addresses.length;
      final batch = addresses.sublist(start, end);
      final results = await Future.wait([
        for (final address in batch)
          collectZcashTransparentTransactionStream(
            stream: _transparentTransactions(
              address,
              startHeight: startHeight,
              chainHeight: chainHeight,
            ),
            into: rawByTxid,
          ),
      ]);
      for (var i = 0; i < batch.length; i++) {
        if (results[i]) active.add(batch[i]);
      }
    }
    final authenticated = await authenticateZcashTransparentTransactions(
      candidates: rawByTxid.values,
      startHeight: startHeight,
      chainHeight: chainHeight,
      loadBlock: (height) => _client
          .getBlockRangeByHeight(
            height,
            height,
            poolTypes: const [zcash.PoolType.TRANSPARENT],
          )
          .single,
    );
    return ZcashTransparentActivityResult(
      activeAddresses: active,
      transactions: authenticated,
    );
  }

  Stream<ZcashDecodedTransparentTransactionCandidate> _transparentTransactions(
    String address, {
    required int startHeight,
    required int chainHeight,
  }) async* {
    final stream = _client.getTaddressTxids(
      zcash.TransparentAddressBlockFilter(
        address: address,
        range: zcash.BlockRange(
          start: zcash.BlockID(height: Int64(startHeight)),
          end: zcash.BlockID(height: Int64(chainHeight)),
        ),
      ),
    );
    await for (final raw in stream.timeout(_answerTimeout)) {
      final height = raw.height.toInt();
      if (height < startHeight || height > chainHeight) {
        throw StateError(
          'transparent transaction height is outside the requested range',
        );
      }
      if (raw.data.isEmpty || raw.data.length > 2000000) {
        throw StateError('transparent transaction has an invalid byte length');
      }
      final txHex = _hex(raw.data);
      yield ZcashDecodedTransparentTransactionCandidate(
        summary: zcash.decodeNativeTransaction(
          txHex: txHex,
          network: endpointNetwork,
        ),
        computedTxid: zcash.transactionTxid(txHex: txHex).txid,
        height: height,
        rawTransactionHex: txHex,
      );
    }
  }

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
  Future<zcash.ZcashTransparentRefresh> getTransparentRefresh(
    zcash.ZcashTransparentState state, {
    int maxRangeSize = 1000,
    int? maxUtxos,
    Set<String> knownSpentOutpoints = const {},
  }) => zcash.fetchTransparentRefreshFromLightwalletd(
    state: state,
    client: _client,
    maxRangeSize: maxRangeSize,
    maxUtxos: maxUtxos,
    knownSpentOutpoints: knownSpentOutpoints,
  );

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
