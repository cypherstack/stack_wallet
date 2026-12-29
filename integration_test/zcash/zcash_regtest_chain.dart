import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fixnum/fixnum.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as path;
import 'package:stackwallet/models/node_model.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

/// A private Zcash regtest chain for the end-to-end test: a zebrad that mines
/// on demand, and a lightwalletd that serves it to wallets.
///
/// NU6.3 is active from [nu63ActivationHeight]: from the second block unless
/// a test asks for a later one, so that every block a wallet sees is one
/// where shielded payments use the Ironwood pool.
class ZcashRegtestChain {
  ZcashRegtestChain._(
    this._root,
    this._zebrad,
    this._lightwalletd,
    this._zebra,
    this._lightwalletdClient,
    this.lightwalletdPort,
    this.nu63ActivationHeight,
  );

  /// The first height zebrad accepts for NU6.3 above the earlier upgrades,
  /// which all activate at height 1.
  static const earliestNu63ActivationHeight = 2;

  /// The height NU6.3 is active from. Orchard takes new funds below it only.
  final int nu63ActivationHeight;

  /// Blocks before a coinbase output can be spent.
  static const coinbaseMaturity = 100;

  /// How long the nodes are waited for, so that a slow or busy machine gets
  /// there too.
  static const _patience = Duration(minutes: 10);

  // The synthetic miner uses an external child outside the discovery gap.
  static const _minerAddress = 'tmMPghEcqAviimPwXKJy7tmHqd6hVbw2Z6U';
  static const _minerChildIndex = 10000;
  static final _minerSeed = List.generate(
    64,
    (i) => i.toRadixString(16).padLeft(2, '0'),
  ).join();

  final Directory _root;
  final _Node _zebrad;
  final _Node _lightwalletd;
  final zcash.ZebraClient _zebra;
  final zcash.LightwalletdClient _lightwalletdClient;
  final int lightwalletdPort;
  final _spentCoinbases = <String>{};
  bool _closed = false;

  /// Starts both nodes from the executables at [zebradPath] and
  /// [lightwalletdPath] and mines until coinbases are spendable. Starts over
  /// when another process takes a port between its choice and its use.
  static Future<ZcashRegtestChain> start({
    required String zebradPath,
    required String lightwalletdPath,
    int nu63ActivationHeight = earliestNu63ActivationHeight,
  }) async {
    for (var left = 2; ; left--) {
      try {
        return await _start(zebradPath, lightwalletdPath, nu63ActivationHeight);
      } on StateError catch (e) {
        if (left == 0 || !e.message.contains('ddress already in use')) rethrow;
      }
    }
  }

  static Future<ZcashRegtestChain> _start(
    String zebradPath,
    String lightwalletdPath,
    int nu63ActivationHeight,
  ) async {
    final root = await Directory.systemTemp.createTemp('stack_zcash_e2e_');
    _Node? zebrad;
    _Node? lightwalletd;
    zcash.ZebraClient? zebra;
    zcash.LightwalletdClient? lightwalletdClient;
    try {
      final ports = await _freePorts(2);
      final zebradConfig = File(path.join(root.path, 'zebrad.toml'));
      await zebradConfig.writeAsString(
        _zebradConfig(
          rpcPort: ports[0],
          p2pPort: ports[1],
          nu63ActivationHeight: nu63ActivationHeight,
        ),
      );
      zebrad = await _Node.start(
        'zebrad',
        zebradPath,
        ['--config', zebradConfig.path, 'start'],
        // zebrad also reads its configuration from ZEBRA_* variables.
        environment: {
          for (final entry in Platform.environment.entries)
            if (!entry.key.startsWith('ZEBRA_')) entry.key: entry.value,
        },
      );
      zebra = zcash.ZebraClient(
        host: '127.0.0.1',
        port: ports[0],
        // The miner's address has every block's coinbase to list.
        timeout: const Duration(minutes: 1),
      );
      // It answers other requests before it has its first block, which mining
      // needs.
      await _until('zebrad to have a block', [zebrad], () async {
        await zebra!.getBlockCount();
        return true;
      });
      final upgrades = (await zebra.getBlockchainInfo()).upgrades.values;
      final nu63 = upgrades.where((upgrade) => upgrade.name == 'NU6.3');
      if (nu63.length != 1 ||
          nu63.single.activationHeight != nu63ActivationHeight) {
        throw StateError(
          'zebrad does not activate NU6.3 at $nu63ActivationHeight: '
          '${[for (final u in upgrades) '${u.name}=${u.activationHeight}']}',
        );
      }

      // Sapling PCZTs require ZIP 212 enforcement. Canopy activates at 1,
      // followed by a 32,256-block grace period. Bootstrap the payment chain
      // with Zebra's regtest miner before opening any wallets. The separate
      // Orchard migration chain must still start below NU6.3.
      if (nu63ActivationHeight == earliestNu63ActivationHeight) {
        const gracePeriod = 32256;
        const batch = 512;
        final url = Uri.http('127.0.0.1:${ports[0]}', '/');
        for (var height = 0; height < gracePeriod; height += batch) {
          final response = await http
              .post(
                url,
                headers: {'Content-Type': 'application/json'},
                body: jsonEncode({
                  'jsonrpc': '2.0',
                  'id': height,
                  'method': 'generate',
                  'params': [batch],
                }),
              )
              .timeout(_patience);
          final answer = jsonDecode(response.body) as Map;
          final result = answer['result'];
          if (result is! List || result.length != batch) {
            throw StateError(
              'Zebra failed to mine the ZIP 212 grace period: '
              '${answer['error']}',
            );
          }
        }
      }

      final zcashConf = File(path.join(root.path, 'zcash.conf'));
      await zcashConf.writeAsString(
        'regtest=1\n'
        'rpcconnect=127.0.0.1\n'
        'rpcport=${ports[0]}\n'
        'rpcuser=stack_e2e\n'
        'rpcpassword=stack_e2e_local_only\n',
      );
      final data = await Directory(path.join(root.path, 'lightwalletd'))
          .create();
      final [grpcPort, httpPort] = await _freePorts(2);
      lightwalletd = await _Node.start('lightwalletd', lightwalletdPath, [
        '--no-tls-very-insecure',
        '--zcash-conf-path',
        zcashConf.path,
        '--data-dir',
        data.path,
        // Into the lines a failure message quotes, which outlive the
        // directory that is deleted when the chain stops.
        '--log-file',
        '/dev/stderr',
        '--grpc-bind-addr',
        '127.0.0.1:$grpcPort',
        '--http-bind-addr',
        '127.0.0.1:$httpPort',
      ]);
      lightwalletdClient = zcash.LightwalletdClient(
        host: '127.0.0.1',
        port: grpcPort,
        useTls: false,
      );
      await _until(
        'lightwalletd to answer gRPC',
        [zebrad, lightwalletd],
        () async {
          await lightwalletdClient!.getInfo();
          return true;
        },
      );

      final chain = ZcashRegtestChain._(
        root,
        zebrad,
        lightwalletd,
        zebra,
        lightwalletdClient,
        grpcPort,
        nu63ActivationHeight,
      );
      // The long chain has coinbases to spend already.
      await chain.mine(
        nu63ActivationHeight == earliestNu63ActivationHeight
            ? 1
            : coinbaseMaturity + 1,
      );
      return chain;
    } catch (_) {
      try {
        await lightwalletdClient?.close();
      } finally {
        zebra?.close();
        await lightwalletd?.stop();
        await zebrad?.stop();
        await root.delete(recursive: true);
      }
      rethrow;
    }
  }

  /// The lightwalletd endpoint as the primary node of [coin], at its address
  /// or by the name [host].
  NodeModel node(Zcash coin, {String? host}) => NodeModel(
    host: host ?? '127.0.0.1',
    port: lightwalletdPort,
    name: 'Zcash regtest',
    id: 'zcash-e2e-regtest',
    useSSL: false,
    enabled: true,
    coinName: coin.identifier,
    isFailover: false,
    isDown: false,
    torEnabled: false,
    clearnetEnabled: true,
    isPrimary: true,
  );

  Future<int> height() => _zebra.getBlockCount();

  /// The time in the header of the block at [height], in seconds.
  Future<int> blockTime(int height) async =>
      (await _zebra.getBlockHeader('$height')).time;

  /// The txids lightwalletd lists for the transparent [address] up to the
  /// tip, as the wallet reads its history: the transactions that pay it and
  /// those that spend from it.
  Future<Set<String>> transparentHistory(String address) async {
    final raw = await _lightwalletdClient
        .getTaddressTxids(
          zcash.TransparentAddressBlockFilter(
            address: address,
            range: zcash.BlockRange(
              start: zcash.BlockID(height: Int64(1)),
              end: zcash.BlockID(height: Int64(await height())),
            ),
          ),
        )
        .toList();
    return {
      for (final transaction in raw)
        zcash
            .transactionTxid(
              txHex: [
                for (final byte in transaction.data)
                  byte.toRadixString(16).padLeft(2, '0'),
              ].join(),
            )
            .txid,
    };
  }

  /// Mines [blocks] blocks, each with whatever the mempool holds, and returns
  /// once lightwalletd serves the last of them.
  Future<void> mine(int blocks) async {
    for (var i = 0; i < blocks; i++) {
      await _mineOne();
    }
    final tip = await height();
    await _until(
      'lightwalletd to reach height $tip',
      [_zebrad, _lightwalletd],
      () async {
        return (await _lightwalletdClient.getLatestBlock()).height.toInt() >=
            tip;
      },
    );
  }

  /// Sends one matured coinbase output, less the fee, to the Ironwood receiver
  /// of [unifiedAddress]. The transaction waits in the mempool for [mine].
  Future<({String txid, int zatoshis})> fund(String unifiedAddress) async {
    final tip = await height();
    if (tip + 1 < nu63ActivationHeight) {
      throw StateError('Ironwood takes no funds before NU6.3');
    }
    return _fund(
      unifiedAddress,
      tip,
      (await _zebra.getTreeState('$tip')).ironwood?.finalState,
    );
  }

  /// Sends one matured coinbase output, less the fee, to the Orchard receiver
  /// of [unifiedAddress]. NU6.3 closes Orchard to new funds, so the block
  /// that mines it must be below [nu63ActivationHeight].
  Future<({String txid, int zatoshis})> fundOrchard(
    String unifiedAddress,
  ) async {
    final tip = await height();
    if (tip + 1 >= nu63ActivationHeight) {
      throw StateError('Orchard takes no new funds from NU6.3 on');
    }
    return _fund(
      unifiedAddress,
      tip,
      (await _zebra.getTreeState('$tip')).orchard?.finalState,
    );
  }

  Future<({String txid, int zatoshis})> _fund(
    String unifiedAddress,
    int tip,
    String? tree,
  ) async {
    final coinbase = await _maturedCoinbase(tip);
    final built = zcash.fundRegtestWallet(
      seedHex: _minerSeed,
      childIndex: _minerChildIndex,
      coins: [coinbase],
      unifiedAddress: unifiedAddress,
      treeHex: tree ?? '',
      targetHeight: tip + 1,
      nu63ActivationHeight: nu63ActivationHeight,
    );
    // Spent from the moment it is sent: a send whose answer is lost may
    // still have reached zebrad.
    _spentCoinbases.add('${coinbase.txid}:${coinbase.outputIndex}');
    final txid = await _zebra.sendRawTransaction(built.transactionHex);
    if (txid != built.txid) {
      throw StateError('zebrad accepted $txid, not the built ${built.txid}');
    }
    await waitForMempool(txid);
    return (txid: txid, zatoshis: built.valueZatoshis);
  }

  Future<zcash.AddressUtxo> _maturedCoinbase(int tip) async =>
      (await _zebra.getAddressUtxos([_minerAddress])).firstWhere(
        (coin) =>
            coin.height <= tip - coinbaseMaturity &&
            !_spentCoinbases.contains('${coin.txid}:${coin.outputIndex}'),
        orElse: () => throw StateError('no matured coinbase is left to spend'),
      );

  /// Returns once zebrad would mine [txid] in its next block.
  Future<void> waitForMempool(String txid) => _until(
    'transaction $txid to reach the block template',
    [_zebrad],
    () async {
      final template = await _zebra.getBlockTemplate();
      return template.transactions.any(
        (entry) => entry['hash'] == txid || entry['txid'] == txid,
      );
    },
  );

  /// The last lines both nodes wrote, for a failure message.
  String logs() =>
      '[zebrad]\n${_zebrad.tail()}\n[lightwalletd]\n${_lightwalletd.tail()}';

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      await _lightwalletdClient.close();
    } finally {
      // The nodes stop whatever closing the client did.
      _zebra.close();
      await _lightwalletd.stop();
      await _zebrad.stop();
      await _root.delete(recursive: true);
    }
  }

  Future<void> _mineOne() async {
    final template = await _zebra.getBlockTemplate();
    final coinbase = template.coinbaseTxn;
    final commitments = template.blockCommitmentsHash;
    if (coinbase == null || commitments == null) {
      throw StateError('zebrad returned an incomplete block template');
    }
    final defaultMerkleRoot = template.defaultMerkleRoot;
    final merkleRoot =
        template.transactions.isEmpty && defaultMerkleRoot != null
        ? zcash.BlockAssembler.reverseHash(_bytes(defaultMerkleRoot))
        : zcash.BlockAssembler.computeMerkleRoot([
            coinbase['hash'] as String,
            for (final transaction in template.transactions)
              transaction['hash'] as String,
          ]);
    final prefix = zcash.BlockAssembler.buildHeaderPrefix(
      version: template.version,
      prevBlockHash: zcash.BlockAssembler.reverseHash(
        _bytes(template.previousBlockHash),
      ),
      merkleRoot: merkleRoot,
      blockCommitments: zcash.BlockAssembler.reverseHash(_bytes(commitments)),
      time: template.curTime ?? template.minTime,
      bits: int.parse(template.bits, radix: 16),
    );
    final solved = zcash.solveEquihash(prefix);
    final rejection = await _zebra.submitBlock(
      zcash.BlockAssembler.assembleBlockHex(
        header: zcash.BlockAssembler.buildHeader(
          headerPrefix: prefix,
          nonce: solved.nonce,
          solution: solved.solution,
        ),
        coinbaseHex: coinbase['data'] as String,
        otherTxHex: [
          for (final transaction in template.transactions)
            transaction['data'] as String,
        ],
      ),
    );
    if (rejection != null && rejection.isNotEmpty) {
      throw StateError('zebrad rejected the mined block: $rejection');
    }
  }

  static String _zebradConfig({
    required int rpcPort,
    required int p2pPort,
    required int nu63ActivationHeight,
  }) =>
      '''
[network]
network = "Regtest"
listen_addr = "127.0.0.1:$p2pPort"
peerset_initial_target_size = 0
initial_mainnet_peers = []
initial_testnet_peers = []

[network.testnet_parameters.activation_heights]
Overwinter = 1
Sapling = 1
Blossom = 1
Heartwood = 1
Canopy = 1
NU5 = 1
NU6 = 1
"NU6.1" = 1
"NU6.2" = 1
"NU6.3" = $nu63ActivationHeight

[rpc]
listen_addr = "127.0.0.1:$rpcPort"
enable_cookie_auth = false

[state]
ephemeral = true

[mining]
miner_address = "$_minerAddress"
''';

  static Future<List<int>> _freePorts(int count) async {
    final sockets = [
      for (var i = 0; i < count; i++)
        await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
    ];
    final ports = [for (final socket in sockets) socket.port];
    await Future.wait(sockets.map((socket) => socket.close()));
    return ports;
  }

  /// Retries [ready] until it returns true, failing with the nodes' logs when
  /// a node exits or the time runs out.
  static Future<void> _until(
    String what,
    List<_Node> nodes,
    Future<bool> Function() ready,
  ) async {
    // Long enough for a lightwalletd that reads the chain first.
    final deadline = DateTime.now().add(_patience);
    while (true) {
      try {
        if (await ready()) return;
      } catch (_) {
        // Not ready yet.
      }
      final exited = nodes.where((node) => node.exited);
      if (exited.isNotEmpty || DateTime.now().isAfter(deadline)) {
        final cause = exited.isEmpty
            ? 'Timed out'
            : '${exited.first.name} exited';
        final logs = [
          for (final node in nodes) '[${node.name}]\n${node.tail()}',
        ];
        throw StateError('$cause waiting for $what\n${logs.join('\n')}');
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  static Uint8List _bytes(String hex) => Uint8List.fromList([
    for (var i = 0; i < hex.length; i += 2)
      int.parse(hex.substring(i, i + 2), radix: 16),
  ]);
}

/// One node process and the last lines it wrote.
class _Node {
  _Node._(this.name, this._process);

  static const _keptLines = 80;

  final String name;
  final Process _process;
  final _lines = <String>[];
  bool exited = false;

  static Future<_Node> start(
    String name,
    String executable,
    List<String> arguments, {
    Map<String, String>? environment,
  }) async {
    final process = await Process.start(
      executable,
      arguments,
      environment: environment,
      includeParentEnvironment: environment == null,
    );
    final node = _Node._(name, process);
    final output = [
      for (final stream in [process.stdout, process.stderr])
        stream
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .handleError((_) {})
            .forEach(node._keep),
    ];
    // Not before its last lines are read, which say why it exited.
    unawaited(
      Future.wait([...output, process.exitCode])
          .then((_) => node.exited = true),
    );
    return node;
  }

  void _keep(String line) {
    _lines.add(line);
    if (_lines.length > _keptLines) _lines.removeAt(0);
  }

  String tail() => _lines.join('\n');

  Future<void> stop() async {
    if (exited) return;
    _process.kill();
    await _process.exitCode.timeout(
      const Duration(seconds: 10),
      onTimeout: () {
        _process.kill(ProcessSignal.sigkill);
        return _process.exitCode;
      },
    );
  }
}
