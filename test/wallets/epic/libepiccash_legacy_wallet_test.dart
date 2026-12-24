// Opens wallets that flutter_libepiccash's library wrote, through libEpic
// and the real epic_native library, and compares what they show with what
// flutter_libepiccash showed. The wallets and flutter_libepiccash's answers
// (expected.json) live in the Git workspace, outside the pub.dev archive.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:stackwallet/wl_gen/interfaces/libepiccash_interface.dart';

Directory _fixtures() {
  final packageConfig = File(p.join('.dart_tool', 'package_config.json'));
  final packages =
      (jsonDecode(packageConfig.readAsStringSync())
              as Map<String, dynamic>)['packages']
          as List<dynamic>;
  final package = packages.cast<Map<String, dynamic>>().singleWhere(
    (e) => e['name'] == 'epic_workspace',
  );
  final root = Directory.fromUri(
    packageConfig.absolute.uri.resolve(package['rootUri'] as String),
  );
  return Directory.fromUri(
    root.uri.resolve('packages/epic_native/test/fixtures/'),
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

/// The Epicbox configuration the fixtures' addresses were read with.
const _epicbox =
    '{"epicbox_domain":"epicbox.epiccash.com","epicbox_port":443,'
    '"epicbox_protocol_unsecure":false,"epicbox_address_index":0}';

void main() {
  late Directory temp;

  /// A copy of the wallet [name], the configuration JSON the wallet class
  /// would build for it, and flutter_libepiccash's answers.
  ({String config, Directory walletDir, Map<String, dynamic> expected}) fixture(
    String name, {
    String node = 'http://127.0.0.1:1',
  }) {
    final source = Directory(p.join(_fixtures().path, name));
    final walletDir = Directory(p.join(temp.path, name));
    _copy(Directory(p.join(source.path, 'wallet')), walletDir);
    return (
      config: jsonEncode({
        'wallet_dir': walletDir.path,
        'check_node_api_http_addr': node,
        // The wallet class always writes this.
        'chain': 'mainnet',
        'account': 'default',
        'api_listen_port': 1,
        'api_listen_interface': '://127.0.0.1:1',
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
    temp = Directory.systemTemp.createTempSync('libepiccash legacy wallet ');
  });

  tearDown(() {
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  test('a wallet created by flutter_libepiccash opens, reads the same and is '
      'deleted', () async {
    final (:config, :walletDir, :expected) = fixture('legacy_empty');
    final password = expected['password'] as String;
    final seed = seedOf(walletDir);

    await expectLater(
      libEpic.openWallet(
        config: config,
        password: 'not the password',
        epicboxConfig: _epicbox,
      ),
      throwsA(anything),
    );
    final wallet = await libEpic.openWallet(
      config: config,
      password: password,
      epicboxConfig: _epicbox,
    );
    final again = await libEpic.openWallet(
      config: config,
      password: password,
      epicboxConfig: _epicbox,
    );
    expect(again.get<Object>(), same(wallet.get<Object>()));

    final address = await libEpic.getAddressInfo(
      wallet: wallet,
      index: 0,
      epicboxConfig: _epicbox,
    );
    expect(address, expected['address']);
    expect(address, startsWith('es'));
    expect(libEpic.validateSendAddressSync(address: address), isTrue);
    expect(libEpic.validateSendAddressSync(address: ' $address'), isFalse);
    expect(
      libEpic.validateSendAddressSync(address: 'nonsense@epicbox.epiccash.com'),
      isFalse,
    );
    expect(
      await libEpic.getTransactions(wallet: wallet, refreshFromNode: 0),
      isEmpty,
    );
    expect(
      await libEpic.getWalletBalances(
        wallet: wallet,
        refreshFromNode: 0,
        minimumConfirmations: 10,
      ),
      (spendable: 0.0, pending: 0.0, total: 0.0, awaitingFinalization: 0.0),
    );
    expect(await libEpic.isEpicboxListenerRunning(wallet: wallet), isFalse);
    expect(seedOf(walletDir), seed);

    // The wallet class closes a wallet before it deletes it.
    await libEpic.close(wallet: wallet);
    expect(await libEpic.deleteWallet(config: config), 'deleted');
    expect(walletDir.existsSync(), isFalse);
  });

  test('chain height only needs the tip RPC', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final methods = <String>[];
    server.listen((request) async {
      final body = jsonDecode(
        await utf8.decoder.bind(request).join(),
      ) as Map<String, dynamic>;
      final method = body['method'] as String;
      methods.add(method);
      if (method != 'get_tip') {
        request.response.statusCode = HttpStatus.notFound;
      } else {
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({
            'jsonrpc': '2.0',
            'id': body['id'],
            'result': {
              'Ok': {
                'height': 510,
                'last_block_pushed': 'ab' * 32,
                'prev_block_to_last': 'cd' * 32,
                'total_difficulty': 1,
              },
            },
          }),
        );
      }
      await request.response.close();
    });
    final config = fixture(
      'legacy_empty',
      node: 'http://127.0.0.1:${server.port}',
    ).config;
    expect(await libEpic.getChainHeight(config: config), 510);
    expect(methods, ['get_tip']);
  });

  test(
    'a scan without a tip keeps the error shown by flutter_libepiccash',
    () async {
      final (:config, :expected, walletDir: _) = fixture('legacy_empty');
      final wallet = await libEpic.openWallet(
        config: config,
        password: expected['password'] as String,
        epicboxConfig: _epicbox,
      );
      addTearDown(() => libEpic.close(wallet: wallet));
      await expectLater(
        libEpic.scanOutputs(wallet: wallet, startHeight: 0, numberOfBlocks: 1),
        throwsA(
          predicate<Object>(
            (e) =>
                e.toString() ==
                'EpicWalletException: Generic error: Unable to scan, '
                    'could not determine chain height (code: FFI_ERROR)',
          ),
        ),
      );
    },
  );

  test('a wallet whose node was saved without http:// opens, and only its '
      'calls to the node fail', () async {
    // What the wallet class builds from the host "epic.example.com" and the
    // port 3413. flutter_libepiccash opened a wallet with it.
    final (:config, :walletDir, :expected) = fixture(
      'legacy_empty',
      node: Uri.parse('epic.example.com').replace(port: 3413).toString(),
    );
    final wallet = await libEpic.openWallet(
      config: config,
      password: expected['password'] as String,
      epicboxConfig: _epicbox,
    );
    addTearDown(() => libEpic.close(wallet: wallet));

    expect(
      await libEpic.getAddressInfo(
        wallet: wallet,
        index: 0,
        epicboxConfig: _epicbox,
      ),
      expected['address'],
    );
    expect(
      await libEpic.getWalletBalances(
        wallet: wallet,
        refreshFromNode: 0,
        minimumConfirmations: 10,
      ),
      (spendable: 0.0, pending: 0.0, total: 0.0, awaitingFinalization: 0.0),
    );
    await expectLater(
      libEpic.scanOutputs(wallet: wallet, startHeight: 0, numberOfBlocks: 1),
      throwsA(anything),
    );
    await expectLater(
      libEpic.getChainHeight(config: config),
      throwsA(anything),
    );
  });

  test('a wallet flutter_libepiccash used shows the same history and '
      'balances', () async {
    final (:config, :walletDir, :expected) = fixture('legacy_history');
    final seed = seedOf(walletDir);
    final wallet = await libEpic.openWallet(
      config: config,
      password: expected['password'] as String,
      epicboxConfig: _epicbox,
    );
    addTearDown(() => libEpic.close(wallet: wallet));
    expect(
      await libEpic.getAddressInfo(
        wallet: wallet,
        index: 0,
        epicboxConfig: _epicbox,
      ),
      expected['address'],
    );

    // Each entry against the JSON flutter_libepiccash's library gave for
    // it, read the way flutter_libepiccash's Transaction.fromJson read it.
    final legacyTxs = (expected['transactions'] as List<dynamic>)
        .cast<Map<String, dynamic>>();
    expect(legacyTxs.map((t) => t['tx_type']), [
      'TxReceived',
      'TxReceived',
      'TxSent',
      'TxSentCancelled',
      'TxSentCreated',
    ]);
    final txs = await libEpic.getTransactions(
      wallet: wallet,
      refreshFromNode: 0,
    );
    expect(txs, hasLength(legacyTxs.length));
    for (final (i, legacy) in legacyTxs.indexed) {
      final tx = txs[i];
      final reason = 'entry ${legacy['id']}';
      // flutter_libepiccash read TxSentCreated as Unknown, for which none
      // of the three checks is true.
      final type = legacy['tx_type'] as String;
      expect(
        libEpic.txTypeIsReceived(tx.txType),
        type == 'TxReceived',
        reason: reason,
      );
      expect(
        libEpic.txTypeIsSentCancelled(tx.txType),
        type == 'TxSentCancelled',
        reason: reason,
      );
      expect(
        libEpic.txTypeIsReceiveCancelled(tx.txType),
        isFalse,
        reason: reason,
      );
      expect(tx.parentKeyId, legacy['parent_key_id'], reason: reason);
      expect(tx.id, legacy['id'], reason: reason);
      expect(tx.creationTs, legacy['creation_ts'], reason: reason);
      expect(tx.confirmationTs, "${legacy['confirmation_ts']}", reason: reason);
      expect(tx.txSlateId, legacy['tx_slate_id'], reason: reason);
      // The wallet class parses the two times. The library writes them
      // with nanoseconds, of which Dart keeps the microseconds.
      expect(
        DateTime.parse(tx.creationTs),
        DateTime.parse(legacy['creation_ts'] as String),
        reason: reason,
      );
      final confirmation = legacy['confirmation_ts'] as String?;
      if (confirmation == null) {
        expect(tx.confirmationTs, 'null', reason: reason);
      } else {
        expect(
          DateTime.parse(tx.confirmationTs),
          DateTime.parse(confirmation),
          reason: reason,
        );
      }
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
                'message': '${m['message']}',
                'message_sig': '${m['message_sig']}',
              },
            )
            .toList(),
        reason: reason,
      );
    }

    // The note of the send, as the wallet class reads it.
    expect(txs[2].messages!.first.message, 'a note from flutter_libepiccash');

    for (final confirmations in [1, 10]) {
      final legacy =
          expected['balances_min_conf_$confirmations'] as Map<String, dynamic>;
      expect(
        await libEpic.getWalletBalances(
          wallet: wallet,
          refreshFromNode: 0,
          minimumConfirmations: confirmations,
        ),
        (
          spendable: legacy['amount_currently_spendable'] as double,
          pending: legacy['amount_awaiting_finalization'] as double,
          total: legacy['total'] as double,
          awaitingFinalization:
              legacy['amount_awaiting_finalization'] as double,
        ),
        reason: '$confirmations confirmations',
      );
    }
    expect(seedOf(walletDir), seed);
  });
}
