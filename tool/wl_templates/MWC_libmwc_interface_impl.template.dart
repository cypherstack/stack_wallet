//ON
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:meta/meta.dart';
import 'package:mimblewimblecoin_native/mimblewimblecoin_native.dart' as mwc;
import 'package:mutex/mutex.dart';
import 'package:path/path.dart' as p;

import '../../utilities/logger.dart';
//END_ON
import '../interfaces/libmwc_interface.dart';

LibMwcInterface get libMwc => _getLibMwc();

//OFF
LibMwcInterface _getLibMwc() => throw Exception("MWC not enabled!");

//END_OFF
//ON
LibMwcInterface _getLibMwc() => const _LibMwcInterfaceImpl();

mwc.MwcWalletBackend _backend = const mwc.MwcNativeBackend();

/// Replaces the wallet backend and forgets the open wallets and the
/// listener, for tests.
@visibleForTesting
set libMwcBackend(mwc.MwcWalletBackend backend) {
  _backend = backend;
  _openWallets.clear();
  _listenerId = null;
  _listenerWallet = null;
  _chain = mwc.MwcNetwork.mainnet;
}

/// The open wallets by handle. flutter_libmwc handed out a pointer that
/// stayed valid for the life of the process. Here the handle is the wallet's
/// directory, and a wallet stays open until it is deleted.
final Map<String, mwc.MwcWalletApi> _openWallets = {};

/// Serializes creating, opening and deleting wallets.
final Mutex _walletsMutex = Mutex();

/// Serializes listener starts and stops, as flutter_libmwc did.
final Mutex _listenerMutex = Mutex();

/// The listener this isolate knows of, and the handle of the wallet that
/// started it. The wallet is null for a listener found running that this
/// isolate did not start, such as one left over from before a hot restart.
int? _listenerId;
String? _listenerWallet;

/// The chain of the configuration read last. flutter_libmwc's library kept
/// one chain type for the process, and its calls without a wallet used it.
mwc.MwcNetwork _chain = mwc.MwcNetwork.mainnet;

typedef _Config = ({
  String handle,
  String nodeUrl,
  mwc.MwcWalletConfig wallet,
});

/// Reads the configuration JSON the wallet stores, as flutter_libmwc's
/// library did: an unknown chain is floonet, and the node API secret is the
/// first line of `.api_secret` in the wallet directory when that file exists.
Future<_Config> _readConfig(String config) async {
  final json = jsonDecode(config) as Map<String, dynamic>;
  final walletDir = json['wallet_dir'] as String;
  final network = switch (json['chain'] as String) {
    'mainnet' => mwc.MwcNetwork.mainnet,
    'usertesting' => mwc.MwcNetwork.userTesting,
    'automatedtesting' => mwc.MwcNetwork.automatedTesting,
    _ => mwc.MwcNetwork.floonet,
  };
  String? secret;
  final secretFile = File('$walletDir/.api_secret');
  if (await secretFile.exists()) {
    final lines = await secretFile.readAsLines();
    if (lines.isNotEmpty && lines.first.isNotEmpty) secret = lines.first;
  }
  // A host stored without a scheme can become //:port/host when the
  // wallet class adds its port. flutter_libmwc still opened the wallet.
  // Keep the original for direct node queries, but disable the wallet's
  // network until the node is corrected. Even offline it needs a valid URL.
  final nodeUrl = json['check_node_api_http_addr'] as String;
  final uri = Uri.tryParse(nodeUrl.trim());
  final usable = uri != null &&
      (uri.isScheme('http') || uri.isScheme('https')) &&
      uri.host.isNotEmpty &&
      uri.userInfo.isEmpty &&
      uri.port <= 65535;
  _chain = network;
  return (
    handle: p.canonicalize(walletDir),
    nodeUrl: nodeUrl,
    wallet: mwc.MwcWalletConfig(
      walletDir: walletDir,
      network: network,
      nodeUrl: usable ? nodeUrl : 'http://node.invalid',
      networkEnabled: usable,
      nodeApiSecret: usable ? secret : null,
    ),
  );
}

mwc.MwcWalletApi _wallet(String handle) =>
    _openWallets[handle] ?? (throw StateError('WALLET_IS_NOT_OPEN'));

/// The text flutter_libmwc's library returned for a failure: "Error" and the
/// wallet library's message.
String _nativeError(mwc.MwcException e, {String prefix = 'Error'}) =>
    '$prefix ${e.message}';

/// The text flutter_libmwc threw when its library returned an error: [outer],
/// then an [Exception] of [inner] and the library's text. Any other failure
/// is [outer] and the error.
String _failure(String outer, String inner, Object e) => e is mwc.MwcException
    ? '$outer${Exception('$inner${_nativeError(e)}')}'
    : '$outer$e';

({String commitId, String slateId}) _ids(mwc.MwcSlate slate) =>
    (commitId: slate.commitId ?? '', slateId: slate.slateId);

mwc.MwcSendArgs _sendArgs({
  required int amount,
  required int minimumConfirmations,
  required bool selectionStrategyIsAll,
  required String message,
}) => mwc.MwcSendArgs(
  amount: BigInt.from(amount),
  minimumConfirmations: minimumConfirmations,
  selectionStrategyIsAll: selectionStrategyIsAll,
  message: message.isEmpty ? null : message,
);

({
  String? recipientAddress,
  String? senderAddress,
  String slateJson,
  bool wasEncrypted,
})
_decoded(mwc.MwcSlatepackInfo info) => (
  slateJson: info.slateJson,
  wasEncrypted: info.sender != null || info.recipient != null,
  senderAddress: info.sender,
  recipientAddress: info.recipient,
);

const _beginMarker = 'BEGINSLATEPACK.';
const _endMarker = 'ENDSLATEPACK.';

/// flutter_libmwc's `canonicalizeSlatepackArmor`: the payload between the
/// markers without whitespace, in lines of 60 characters.
String _canonicalArmor(String slatepack) {
  final s = slatepack.trim();
  final begin = s.indexOf(_beginMarker);
  final end = s.lastIndexOf(_endMarker);
  if (begin < 0 || end < 0 || end <= begin) return slatepack;

  final payload = s
      .substring(begin + _beginMarker.length, end)
      .replaceAll(RegExp(r'\s+'), '');
  final lines = [
    for (var i = 0; i < payload.length; i += 60)
      payload.substring(i, i + 60 < payload.length ? i + 60 : payload.length),
  ];
  return '${s.substring(0, begin + _beginMarker.length)}\n'
      '${lines.join('\n')}\n'
      '${s.substring(end)}';
}

const _base58Alphabet =
    '123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz';

/// flutter_libmwc's fallback for text its library could not decode: slate
/// JSON as one Base58 word between the markers.
String _dearmorLocally(String slatepack) {
  final s = slatepack.trim();
  final begin = s.indexOf(_beginMarker);
  final end = s.lastIndexOf(_endMarker);
  if (begin < 0 || end < 0 || end <= begin) {
    throw Exception('Invalid slatepack armor');
  }
  final word = s
      .substring(begin + _beginMarker.length, end)
      .trim()
      .replaceAll(RegExp(r'\s+'), ' ')
      .replaceAll(' .', '')
      .replaceAll('. ', '')
      .trim();
  var zeros = 0;
  while (zeros < word.length && word[zeros] == '1') {
    zeros++;
  }
  var value = BigInt.zero;
  for (var i = zeros; i < word.length; i++) {
    final digit = _base58Alphabet.indexOf(word[i]);
    if (digit < 0) throw Exception('Invalid Base58 input');
    value = value * BigInt.from(58) + BigInt.from(digit);
  }
  final bytes = <int>[];
  while (value > BigInt.zero) {
    bytes.add((value & BigInt.from(0xff)).toInt());
    value >>= 8;
  }
  return String.fromCharCodes([...List.filled(zeros, 0), ...bytes.reversed]);
}

/// Stops the listener this isolate knows of. It stays known until the
/// library has released it, so a later start or stop finishes stopping it.
Future<bool> _stopCurrentListener() async {
  final result = await _backend.stopListener(_listenerId!);
  if (result.stopped) {
    _listenerId = null;
    _listenerWallet = null;
  }
  return result.stopped;
}

/// flutter_libmwc's start without takeover: a wallet's running listener is
/// kept, another wallet's running listener is left in place, and a listener
/// that has ended or that no wallet here started is replaced.
Future<void> _startListener(String wallet, String mwcmqsConfig) {
  return _listenerMutex.protect(() async {
    try {
      if (_listenerId == null) {
        final leftover = _backend.currentListener();
        if (leftover != null) {
          _listenerId = leftover.id;
          _listenerWallet = null;
        }
      }
      final current = _listenerId;
      final running =
          current != null &&
          _backend.listenerStatus(current) == mwc.MwcListenerStatus.running;
      if (running && _listenerWallet != null) return;
      if (current != null && !await _stopCurrentListener()) {
        throw StateError(
          'The previous MWCMQS listener is still stopping; try again later',
        );
      }

      final relay = jsonDecode(mwcmqsConfig) as Map<String, dynamic>;
      try {
        final listener = await _wallet(wallet).startListener(
          mqsDomain: relay['mwcmqs_domain'] as String,
          mqsPort: relay['mwcmqs_port'] as int,
        );
        _listenerId = listener.id;
        _listenerWallet = wallet;
      } on mwc.MwcException catch (e) {
        // A listener that did not start is stopped again by the package.
        // One that was still ending then stays registered for this wallet.
        final id = e.details?['listener_id'];
        if (id is int && e.details?['stopped'] == false) {
          _listenerId = id;
          _listenerWallet = wallet;
        }
        rethrow;
      }
    } catch (e) {
      throw "Error starting wallet listener $e";
    }
  });
}

final class _LibMwcInterfaceImpl extends LibMwcInterface {
  const _LibMwcInterfaceImpl();

  @override
  Future<String> cancelTransaction({
    required String wallet,
    required String transactionId,
  }) async {
    try {
      await _wallet(wallet).cancelTransaction(slateId: transactionId);
      return "";
    } on mwc.MwcException catch (e) {
      return _nativeError(e);
    } catch (e) {
      throw "Error canceling mwc transaction : $e";
    }
  }

  @override
  Future<({String commitId, String slateId})> createTransaction({
    required String wallet,
    required int amount,
    required String address,
    required int secretKeyIndex,
    required String mwcmqsConfig,
    required int minimumConfirmations,
    required String note,
  }) async {
    try {
      return _ids(
        await _wallet(wallet).send(
          _sendArgs(
            amount: amount,
            minimumConfirmations: minimumConfirmations,
            selectionStrategyIsAll: false,
            message: note,
          ),
          address: address,
        ),
      );
    } catch (e) {
      throw _failure(
        "Error creating mwc transaction : ",
        "Error creating transaction ",
        e,
      );
    }
  }

  @override
  Future<
    ({
      String? recipientAddress,
      String? senderAddress,
      String slateJson,
      bool wasEncrypted,
    })
  >
  decodeSlatepack({required String slatepack}) async {
    try {
      return _decoded(
        await _backend.decodeSlatepackWithoutWallet(slatepack, _chain),
      );
    } catch (_) {
      try {
        return (
          slateJson: _dearmorLocally(slatepack),
          wasEncrypted: false,
          senderAddress: null,
          recipientAddress: null,
        );
      } catch (e) {
        throw "Error decoding slatepack: $e";
      }
    }
  }

  @override
  Future<
    ({
      String? recipientAddress,
      String? senderAddress,
      String slateJson,
      bool wasEncrypted,
    })
  >
  decodeSlatepackWithWallet({
    required String wallet,
    required String slatepack,
  }) async {
    try {
      return _decoded(await _wallet(wallet).decodeSlatepack(slatepack));
    } catch (_) {
      return decodeSlatepack(slatepack: slatepack);
    }
  }

  @override
  Future<String> deleteWallet({
    required String wallet,
    required String config,
  }) {
    return _walletsMutex.protect(() async {
      try {
        final parsed = await _readConfig(config);
        final open = _openWallets[parsed.handle];
        if (open != null) {
          // flutter_libmwc deleted the files under a wallet it left open.
          // The package deletes only a wallet that is closed, and a wallet
          // with a listener is not closed until the listener has ended.
          final closed = await _listenerMutex.protect(() async {
            if (_listenerId != null && _listenerWallet == parsed.handle) {
              // A stop waits ten seconds. Give a stalled relay its full
              // 60-second request timeout and one more wait to shut down.
              // If the listener still owns the directory, keep the handle
              // so the wallet remains usable and deletion can be retried.
              for (var attempt = 0; attempt < 7; attempt++) {
                if (await _stopCurrentListener()) break;
              }
              if (_listenerId != null) return false;
            }
            // A queued start must not reclaim the wallet before close.
            await open.close();
            _openWallets.remove(parsed.handle);
            return true;
          });
          if (!closed) {
            return 'Error deleting wallet from _delete_wallet in '
                'rust_delete_wallet the wallet directory is in use by an '
                'open or still closing wallet';
          }
        }
        await _backend.delete(walletDir: parsed.wallet.walletDir);
        // flutter_libmwc's library removed the whole wallet directory.
        final directory = Directory(parsed.wallet.walletDir);
        if (await directory.exists()) {
          await directory.delete(recursive: true);
        }
        return "deleted";
      } on mwc.MwcException catch (e) {
        return _nativeError(
          e,
          prefix:
              "Error deleting wallet from _delete_wallet in "
              "rust_delete_wallet",
        );
      } catch (e) {
        throw "Error deleting wallet : $e";
      }
    });
  }

  @override
  Future<({String? recipientAddress, String slatepack, bool wasEncrypted})>
  encodeSlatepack({
    required String slateJson,
    String? recipientAddress,
    bool encrypt = false,
    String? wallet,
  }) async {
    try {
      // A (transactions, slate) pair as JSON is unwrapped to its slate.
      try {
        final dynamic pair = jsonDecode(slateJson);
        if (pair is List &&
            pair.length == 2 &&
            pair[0] is String &&
            pair[1] is String) {
          final dynamic slate = jsonDecode(pair[1] as String);
          if (slate is Map || slate is List) slateJson = pair[1] as String;
        }
      } catch (_) {
        // Not such a pair.
      }

      final recipient = (recipientAddress ?? '').isEmpty
          ? null
          : recipientAddress;
      final mwc.MwcSlatepack encoded;
      try {
        if (wallet != null) {
          encoded = await _wallet(wallet)
              .encodeSlatepack(slateJson, recipient: recipient);
        } else if (recipient != null) {
          throw Exception(
            "Error encoding slatepack: Error: Sender secret key is required "
            "for encrypted slatepacks. Please provide wallet context.",
          );
        } else {
          encoded = await _backend.encodeSlatepackWithoutWallet(
            slateJson,
            _chain,
          );
        }
      } on mwc.MwcException catch (e) {
        throw Exception(
          "Error encoding slatepack: ${_nativeError(e, prefix: 'Error:')}",
        );
      }

      return (
        slatepack: _canonicalArmor(encoded.armored),
        wasEncrypted: encrypt && recipientAddress != null,
        recipientAddress: encrypt ? recipientAddress : null,
      );
    } catch (e) {
      throw "Error encoding slatepack: $e";
    }
  }

  @override
  Future<String> getAddressInfo({
    required String wallet,
    required int index,
  }) async {
    try {
      // flutter_libmwc's library ignored the index as well.
      return (await _wallet(wallet).getAddress()).mqsAddress;
    } catch (e) {
      throw "Error getting address info : $e";
    }
  }

  @override
  Future<int> getChainHeight({required String config}) async {
    try {
      final parsed = await _readConfig(config);
      final node = await _backend.getNodeTip(
        nodeUrl: parsed.nodeUrl,
        apiSecret: parsed.wallet.nodeApiSecret,
        network: parsed.wallet.network,
      );
      return node.height;
    } on mwc.MwcNodeException catch (e) {
      // flutter_libmwc parsed the native answer as an integer, even on error.
      final error = FormatException(
        'Invalid radix-10 number',
        _nativeError(e),
        0,
      );
      throw "Error getting chain height : $error";
    } catch (e) {
      throw "Error getting chain height : $e";
    }
  }

  @override
  Future<String> initLogs({required String config}) async {
    try {
      // The package logs to stderr. flutter_libmwc's library wrote
      // mwc-wallet.log into the wallet directory of the first call.
      mwc.MwcWalletClient.initLogs();
      return "Logger initialized successfully";
    } catch (e) {
      throw "Error init logs : $e";
    }
  }

  @override
  Future<({int fee, bool strategyUseAll, int total})> getTransactionFees({
    required String wallet,
    required int amount,
    required int minimumConfirmations,
    required int available,
  }) async {
    try {
      final api = _wallet(wallet);
      mwc.MwcFeeEstimate estimate;
      try {
        try {
          estimate = await api.estimateFee(
            amount: BigInt.from(amount),
            minimumConfirmations: minimumConfirmations,
          );
        } on mwc.MwcInsufficientFundsException catch (e) {
          final needed = e.required;
          final spendable = e.available;
          if (available != amount || needed == null || spendable == null) {
            rethrow;
          }
          // Sending everything: ask again for the amount less the shortfall,
          // which is the fee.
          estimate = await api.estimateFee(
            amount: BigInt.from(amount) - (needed - spendable),
            minimumConfirmations: minimumConfirmations,
          );
        }
      } on mwc.MwcException catch (e) {
        throw Exception(_nativeError(e));
      }
      return (
        strategyUseAll: false,
        total: estimate.total.toInt(),
        fee: estimate.fee.toInt(),
      );
    } catch (e) {
      throw e.toString();
    }
  }

  @override
  Future<List<MwcTransaction>> getTransactions({
    required String wallet,
    required int refreshFromNode,
  }) async {
    try {
      final list = await _wallet(wallet)
          .getTransactions(refreshFromNode: refreshFromNode != 0);
      // The strings are the ones flutter_libmwc made of its library's JSON,
      // where a missing value read "null".
      return list.transactions
          .map(
            (e) => MwcTransaction(
              parentKeyId: e.parentKeyId,
              id: e.id,
              txType: e.type,
              creationTs:
                  e.creationTimestamp ?? e.creationTime.toIso8601String(),
              confirmationTs:
                  "${e.confirmationTimestamp ?? e.confirmationTime?.toIso8601String()}",
              confirmed: e.confirmed,
              numInputs: e.numInputs,
              numOutputs: e.numOutputs,
              amountCredited: e.amountCredited.toString(),
              amountDebited: e.amountDebited.toString(),
              txSlateId: e.slateId,
              fee: "${e.fee}",
              ttlCutoffHeight: "${e.ttlCutoffHeight}",
              messages: e.messages
                  ?.map(
                    (f) => MwcMessage(
                      id: f.id,
                      publicKey: f.publicKey,
                      message: f.message,
                      messageSig: f.messageSig,
                    ),
                  )
                  .toList(),
              storedTx: "${e.storedTx}",
              kernelExcess: "${e.kernelExcess}",
              kernelLookupMinHeight: e.kernelLookupMinHeight,
              // The package does not read payment proofs.
              paymentProof: null,
            ),
          )
          .toList();
    } catch (e) {
      throw _failure(
        "Error getting mwc transactions : ",
        "Error getting mwc transactions ",
        e,
      );
    }
  }

  @override
  Future<
    ({
      double awaitingFinalization,
      double pending,
      double spendable,
      double total,
    })
  >
  getWalletBalances({
    required String wallet,
    required int refreshFromNode,
    required int minimumConfirmations,
  }) async {
    try {
      final balance = await _wallet(wallet).getBalance(
        refreshFromNode: refreshFromNode != 0,
        minimumConfirmations: minimumConfirmations,
      );
      // flutter_libmwc's library gave these as MWC in floating point.
      double mwcOf(BigInt nano) => nano.toDouble() / 1000000000;
      return (
        spendable: mwcOf(balance.amountCurrentlySpendable),
        pending: mwcOf(balance.amountAwaitingFinalization),
        total: mwcOf(balance.total),
        awaitingFinalization: mwcOf(balance.amountAwaitingFinalization),
      );
    } catch (e) {
      throw _failure("Error getting wallet info : ", "", e);
    }
  }

  @override
  Future<String> initializeNewWallet({
    required String config,
    required String mnemonic,
    required String password,
    required String name,
  }) {
    return _walletsMutex.protect(() async {
      try {
        final parsed = await _readConfig(config);
        final created = await _backend.create(
          config: parsed.wallet,
          mnemonic: mnemonic,
          password: password,
        );
        await created.close();
        return "";
      } catch (e) {
        throw _failure("Error creating new wallet : ", "", e);
      }
    });
  }

  @override
  Future<String> openWallet({
    required String config,
    required String password,
  }) {
    return _walletsMutex.protect(() async {
      final parsed = await _readConfig(config);
      final open = _openWallets[parsed.handle];
      if (open == null) {
        _openWallets[parsed.handle] = await _backend.open(
          config: parsed.wallet,
          password: password,
        );
      } else {
        // flutter_libmwc opened the directory a second time. One wallet
        // holds a directory here, so the open one is checked against the
        // password and given this configuration's node.
        await open.getMnemonic(password);
        await open.updateNetwork(
          nodeUrl: parsed.wallet.nodeUrl,
          apiSecret: parsed.wallet.nodeApiSecret,
          networkEnabled: parsed.wallet.networkEnabled,
        );
      }
      return parsed.handle;
    });
  }

  @override
  Future<void> recoverWallet({
    required String config,
    required String password,
    required String mnemonic,
    required String name,
  }) {
    return _walletsMutex.protect(() async {
      try {
        final parsed = await _readConfig(config);
        final created = await _backend.create(
          config: parsed.wallet,
          mnemonic: mnemonic,
          password: password,
        );
        await created.close();
      } catch (e) {
        throw _failure("", "", e);
      }
    });
  }

  @override
  Future<int> scanOutputs({
    required String wallet,
    required int startHeight,
    required int numberOfBlocks,
  }) async {
    try {
      final result = await _wallet(wallet)
          .scan(startHeight: startHeight, blockCount: numberOfBlocks);
      return result.scannedHeight;
    } catch (e) {
      if (e is mwc.MwcException &&
          e.details?['reason'] == 'scan_tip_unavailable') {
        // flutter_libmwc used one error for an unreachable node and a zero tip.
        throw 'Libmwc.scanOutputs failed: Exception: Error Generic error, '
            'Unable to scan, could not determine chain height';
      }
      throw _failure("Libmwc.scanOutputs failed: ", "", e);
    }
  }

  @override
  void startMwcMqsListener({
    required String wallet,
    required String mwcmqsConfig,
  }) {
    // The start is asynchronous and throws when the listener cannot start.
    // Callers treat this as fire and forget, so log the failure.
    unawaited(
      _startListener(wallet, mwcmqsConfig).then<void>(
        (_) {},
        onError: (Object e, StackTrace s) =>
            Logging.instance.e('Failed to start MWCMQS listener: $e\n$s'),
      ),
    );
  }

  @override
  void stopMwcMqsListener() {
    // A start can still be waiting for its relay. Read the owner in
    // queue order, after that start has registered its listener.
    unawaited(
      _listenerMutex
          .protect(() async {
            if (_listenerId == null || _listenerWallet == null) return;
            await _stopCurrentListener();
          })
          .then<void>(
            (_) {},
            onError: (Object e, StackTrace s) =>
                Logging.instance.e('Failed to stop MWCMQS listener: $e\n$s'),
          ),
    );
  }

  @override
  Future<({String commitId, String slateId})> txFinalize({
    required String wallet,
    required String slateJson,
  }) async {
    try {
      // Finalizing also posts. As before, a transaction the node did not
      // take is still reported as finalized.
      return _ids((await _wallet(wallet).finalize(slateJson)).slate);
    } catch (e) {
      throw _failure(
        "Error finalizing transaction: ",
        "Error finalizing transaction ",
        e,
      );
    }
  }

  @override
  Future<({String commitId, String slateId})> txHttpSend({
    required String wallet,
    required int selectionStrategyIsAll,
    required int minimumConfirmations,
    required String message,
    required int amount,
    required String address,
  }) async {
    try {
      return _ids(
        await _wallet(wallet).send(
          _sendArgs(
            amount: amount,
            minimumConfirmations: minimumConfirmations,
            selectionStrategyIsAll: selectionStrategyIsAll != 0,
            message: message,
          ),
          address: address,
        ),
      );
    } catch (e) {
      throw _failure(
        "Error sending tx HTTP : ",
        "Error creating transaction ",
        e,
      );
    }
  }

  @override
  Future<String> txInit({
    required String wallet,
    required int amount,
    int minimumConfirmations = 1,
    bool selectionStrategyIsAll = false,
    String message = '',
  }) async {
    try {
      final slate = await _wallet(wallet).initSend(
        _sendArgs(
          amount: amount,
          minimumConfirmations: minimumConfirmations,
          selectionStrategyIsAll: selectionStrategyIsAll,
          message: message,
        ),
      );
      return slate.slateJson;
    } on mwc.MwcException catch (e) {
      throw Exception(
        'Error initializing slate: ${_nativeError(e, prefix: 'Error:')}',
      );
    }
  }

  @override
  Future<({String commitId, String slateId, String slateJson})>
  txReceiveDetailed({required String wallet, required String slateJson}) async {
    try {
      final slate = await _wallet(wallet).receive(slateJson);
      return (
        slateId: slate.slateId,
        commitId: slate.commitId ?? '',
        slateJson: slate.slateJson,
      );
    } catch (e) {
      throw _failure(
        "Error receiving transaction: ",
        "Error receiving transaction ",
        e,
      );
    }
  }

  @override
  bool txTypeIsReceiveCancelled(Enum value) {
    return value == mwc.MwcTxType.txReceivedCancelled;
  }

  @override
  bool txTypeIsReceived(Enum value) {
    return value == mwc.MwcTxType.txReceived;
  }

  @override
  bool txTypeIsSentCancelled(Enum value) {
    return value == mwc.MwcTxType.txSentCancelled;
  }

  @override
  bool validateSendAddress({required String address}) {
    try {
      // flutter_libmwc's library took an MWCMQS address exactly as typed.
      return address == address.trim() &&
          _backend.validateAddressSync(address, _chain).kind ==
              mwc.MwcAddressKind.mwcmqs;
    } catch (_) {
      return false;
    }
  }
}

//END_ON
