// Opens wallets that flutter_libmwc's library wrote, through libMwc and the
// real mimblewimblecoin_native library, and compares what they show with
// what flutter_libmwc showed. The wallets and flutter_libmwc's answers
// (expected.json) live in the Git workspace, outside the pub.dev archive.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:stackwallet/wl_gen/interfaces/libmwc_interface.dart';

Directory _fixtures() {
  final packageConfig = File(p.join('.dart_tool', 'package_config.json'));
  final packages =
      (jsonDecode(packageConfig.readAsStringSync())
              as Map<String, dynamic>)['packages']
          as List<dynamic>;
  final package = packages.cast<Map<String, dynamic>>().singleWhere(
    (e) => e['name'] == 'mimblewimblecoin_workspace',
  );
  final root = Directory.fromUri(
    packageConfig.absolute.uri.resolve(package['rootUri'] as String),
  );
  return Directory.fromUri(
    root.uri.resolve('packages/mimblewimblecoin_native/test/fixtures/'),
  );
}

void _copy(Directory from, Directory to) {
  to.createSync(recursive: true);
  for (final entity in from.listSync()) {
    final target = p.join(to.path, p.basename(entity.path));
    if (entity is Directory) {
      _copy(entity, Directory(target));
    } else if (entity is File) {
      entity.copySync(target);
    }
  }
}

void main() {
  late Directory temp;

  /// A copy of the wallet [name], the configuration JSON the wallet class
  /// would store for it, and flutter_libmwc's answers.
  ({String config, Directory walletDir, Map<String, dynamic> expected}) fixture(
    String name,
    String chain,
  ) {
    final source = Directory(p.join(_fixtures().path, name));
    final walletDir = Directory(p.join(temp.path, name));
    _copy(Directory(p.join(source.path, 'wallet')), walletDir);
    return (
      config: jsonEncode({
        'wallet_dir': walletDir.path,
        // Only the offline scan test should contact this address.
        'check_node_api_http_addr': 'http://127.0.0.1:1',
        'chain': chain,
        'account': 'default',
      }),
      walletDir: walletDir,
      expected: jsonDecode(
        File(p.join(source.path, 'expected.json')).readAsStringSync(),
      ) as Map<String, dynamic>,
    );
  }

  List<int> seedOf(Directory walletDir) =>
      File(p.join(walletDir.path, 'wallet_data', 'wallet.seed'))
          .readAsBytesSync();

  setUp(() {
    temp = Directory.systemTemp.createTempSync('libmwc legacy wallet ');
  });

  tearDown(() {
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  test('a mainnet wallet created by flutter_libmwc opens, reads the same and '
      'is deleted', () async {
    final (:config, :walletDir, :expected) = fixture('legacy_empty', 'mainnet');
    final password = expected['password'] as String;
    final seed = seedOf(walletDir);

    expect(
      await libMwc.initLogs(config: config),
      'Logger initialized successfully',
    );
    await expectLater(
      libMwc.openWallet(config: config, password: 'not the password'),
      throwsA(anything),
    );
    final wallet = await libMwc.openWallet(config: config, password: password);
    expect(await libMwc.openWallet(config: config, password: password), wallet);

    final address = await libMwc.getAddressInfo(wallet: wallet, index: 0);
    expect(address, expected['address']);
    expect(address, startsWith('mwcmqs://q'));
    expect(libMwc.validateSendAddress(address: address), isTrue);
    expect(libMwc.validateSendAddress(address: 'mwcmqs://nonsense'), isFalse);
    expect(
      await libMwc.getTransactions(wallet: wallet, refreshFromNode: 0),
      isEmpty,
    );
    expect(
      await libMwc.getWalletBalances(
        wallet: wallet,
        refreshFromNode: 0,
        minimumConfirmations: 10,
      ),
      (spendable: 0.0, pending: 0.0, total: 0.0, awaitingFinalization: 0.0),
    );
    await expectLater(
      libMwc.scanOutputs(wallet: wallet, startHeight: 1, numberOfBlocks: 10),
      throwsA(
        'Libmwc.scanOutputs failed: Exception: Error Generic error, '
        'Unable to scan, could not determine chain height',
      ),
    );
    expect(seedOf(walletDir), seed);

    expect(await libMwc.deleteWallet(wallet: '', config: config), 'deleted');
    expect(walletDir.existsSync(), isFalse);
  });

  test('a wallet flutter_libmwc used shows the same history and '
      'balances', () async {
    final (:config, :walletDir, :expected) = fixture(
      'legacy_history',
      'usertesting',
    );
    final wallet = await libMwc.openWallet(
      config: config,
      password: expected['password'] as String,
    );
    addTearDown(() => libMwc.deleteWallet(wallet: wallet, config: config));
    expect(
      await libMwc.getAddressInfo(wallet: wallet, index: 0),
      expected['address'],
    );

    // Each entry against the JSON flutter_libmwc's library gave for it,
    // read the way flutter_libmwc's Transaction.fromJson read it.
    final legacyTxs = (expected['transactions'] as List<dynamic>)
        .cast<Map<String, dynamic>>();
    expect(legacyTxs.map((t) => t['tx_type']), [
      'TxReceived',
      'TxReceived',
      'TxSent',
      'TxSentCancelled',
      'TxSent',
    ]);
    final txs = await libMwc.getTransactions(
      wallet: wallet,
      refreshFromNode: 0,
    );
    expect(txs, hasLength(legacyTxs.length));
    for (final (i, legacy) in legacyTxs.indexed) {
      final tx = txs[i];
      final reason = 'entry ${legacy['id']}';
      final type = legacy['tx_type'] as String;
      expect(
        libMwc.txTypeIsReceived(tx.txType),
        type == 'TxReceived',
        reason: reason,
      );
      expect(
        libMwc.txTypeIsSentCancelled(tx.txType),
        type == 'TxSentCancelled',
        reason: reason,
      );
      expect(
        libMwc.txTypeIsReceiveCancelled(tx.txType),
        isFalse,
        reason: reason,
      );
      expect(tx.parentKeyId, legacy['parent_key_id'], reason: reason);
      expect(tx.id, legacy['id'], reason: reason);
      expect(tx.txSlateId, legacy['tx_slate_id'], reason: reason);
      // Parsing as DateTime would discard precision past microseconds.
      expect(tx.creationTs, legacy['creation_ts'], reason: reason);
      expect(tx.confirmationTs, "${legacy['confirmation_ts']}", reason: reason);
      expect(tx.confirmed, legacy['confirmed'], reason: reason);
      expect(tx.numInputs, legacy['num_inputs'], reason: reason);
      expect(tx.numOutputs, legacy['num_outputs'], reason: reason);
      expect(tx.amountCredited, legacy['amount_credited'], reason: reason);
      expect(tx.amountDebited, legacy['amount_debited'], reason: reason);
      expect(tx.fee, '${legacy['fee']}', reason: reason);
      expect(
        tx.ttlCutoffHeight,
        '${legacy['ttl_cutoff_height']}',
        reason: reason,
      );
      expect(tx.storedTx, '${legacy['stored_tx']}', reason: reason);
      expect(tx.kernelExcess, '${legacy['kernel_excess']}', reason: reason);
      expect(
        tx.kernelLookupMinHeight,
        legacy['kernel_lookup_min_height'],
        reason: reason,
      );
      expect(tx.paymentProof, legacy['payment_proof'], reason: reason);
      final legacyMessages =
          ((legacy['messages'] as Map<String, dynamic>?)?['messages']
                  as List<dynamic>?)
              ?.cast<Map<String, dynamic>>();
      expect(
        tx.messages
            ?.map(
              (m) => {
                'id': m.id,
                'public_key': m.publicKey,
                'message': m.message,
                'message_sig': m.messageSig,
              },
            )
            .toList(),
        legacyMessages
            ?.map(
              (m) => {
                'id': '${m['id']}',
                'public_key': '${m['public_key']}',
                'message': m['message'],
                'message_sig': m['message_sig'],
              },
            )
            .toList(),
        reason: reason,
      );
    }
    // The sender's note, in the place flutter_libmwc's library listed it.
    expect(txs[2].messages!.map((m) => m.message), [
      null,
      'a note from flutter_libmwc',
    ]);

    // The balances are the same floating point numbers.
    for (final minimumConfirmations in [1, 10]) {
      final legacy =
          expected['balances_min_conf_$minimumConfirmations']
              as Map<String, dynamic>;
      expect(
        await libMwc.getWalletBalances(
          wallet: wallet,
          refreshFromNode: 0,
          minimumConfirmations: minimumConfirmations,
        ),
        (
          spendable: legacy['amount_currently_spendable'],
          pending: legacy['amount_awaiting_finalization'],
          total: legacy['total'],
          awaitingFinalization: legacy['amount_awaiting_finalization'],
        ),
      );
    }
    expect(
      (expected['balances_min_conf_10']
          as Map<String, dynamic>)['amount_awaiting_finalization'],
      greaterThan(0),
    );
  });

  test(
    'a legacy wallet with a host saved without a scheme opens offline',
    () async {
      final (:config, :expected, walletDir: _) = fixture(
        'legacy_empty',
        'mainnet',
      );
      final json = jsonDecode(config) as Map<String, dynamic>;
      json['check_node_api_http_addr'] = Uri.parse('host')
          .replace(port: 3413)
          .toString();
      final saved = jsonEncode(json);
      final wallet = await libMwc.openWallet(
        config: saved,
        password: expected['password'] as String,
      );
      addTearDown(() => libMwc.deleteWallet(wallet: wallet, config: saved));
      expect(
        await libMwc.getAddressInfo(wallet: wallet, index: 0),
        expected['address'],
      );
      expect(
        await libMwc.getTransactions(wallet: wallet, refreshFromNode: 0),
        isEmpty,
      );
      await expectLater(
        libMwc.getChainHeight(config: saved),
        throwsA(contains('Error getting chain height')),
      );
    },
  );

  Future<({HttpServer server, List<String> calls})> tipNode() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final calls = <String>[];
    server.listen((request) async {
      final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
      calls.add(body['method'] as String);
      request.response.write(
        jsonEncode({
          'jsonrpc': '2.0',
          'id': body['id'],
          'result': body['method'] == 'get_tip'
              ? {
                  'Ok': {
                    'height': 75,
                    'last_block_pushed': 'a',
                    'prev_block_to_last': 'b',
                    'total_difficulty': 76,
                  },
                }
              : {'Err': 'unsupported'},
        }),
      );
      await request.response.close();
    });
    return (server: server, calls: calls);
  }

  test('an empty send form quotes the legacy fee without spending', () async {
    final (:server, :calls) = await tipNode();
    final (:config, :expected, walletDir: _) = fixture(
      'legacy_history',
      'usertesting',
    );
    final nodeConfig = jsonDecode(config) as Map<String, dynamic>;
    nodeConfig['check_node_api_http_addr'] = 'http://127.0.0.1:${server.port}';
    final json = jsonEncode(nodeConfig);
    final wallet = await libMwc.openWallet(
      config: json,
      password: expected['password'] as String,
    );
    addTearDown(() => libMwc.deleteWallet(wallet: wallet, config: json));
    // Quotes from flutter_libmwc at the same tip and one confirmation.
    for (final amount in [0, 1, 1000000000]) {
      expect(
        await libMwc.getTransactionFees(
          wallet: wallet,
          amount: amount,
          minimumConfirmations: 1,
          available: 5000000000,
        ),
        (fee: 8000000, total: 5000000000, strategyUseAll: false),
        reason: 'amount $amount',
      );
    }
    // The node client can reuse a recent tip between quotes.
    expect(calls, isNotEmpty);
    expect(calls, everyElement('get_tip'));
    expect(
      await libMwc.getTransactions(wallet: wallet, refreshFromNode: 0),
      hasLength((expected['transactions'] as List).length),
    );
  });

  test('a node that serves only get_tip supplies the chain height', () async {
    final (:server, :calls) = await tipNode();
    final config = jsonEncode({
      'wallet_dir': temp.path,
      'chain': 'mainnet',
      'account': 'default',
      'check_node_api_http_addr': 'http://127.0.0.1:${server.port}',
    });
    expect(await libMwc.getChainHeight(config: config), 75);
    expect(calls, ['get_tip']);
    await server.close(force: true);
    await expectLater(
      libMwc.getChainHeight(config: config),
      throwsA(
        startsWith(
          'Error getting chain height : FormatException: '
          'Invalid radix-10 number (at character 1)\n'
          'Error Client Callback Error, Error calling get_tip:',
        ),
      ),
    );
  });
}
