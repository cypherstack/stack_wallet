//ON
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:epic_native/epic_native.dart' as epic;
import 'package:meta/meta.dart';
import 'package:mutex/mutex.dart';
import 'package:path/path.dart' as p;

//END_ON
import '../../utilities/dynamic_object.dart';
//ON
import '../../utilities/logger.dart';
//END_ON
import '../interfaces/libepiccash_interface.dart';

LibEpicCashInterface get libEpic => _getLib();

//OFF
LibEpicCashInterface _getLib() => throw Exception("EPIC not enabled!");

//END_OFF
//ON
LibEpicCashInterface _getLib() => const _LibEpicCashInterfaceImpl();

epic.EpicWalletBackend _backend = const epic.EpicNativeBackend();

/// Replaces the wallet backend and forgets the open wallets, for tests.
@visibleForTesting
set libEpicBackend(epic.EpicWalletBackend backend) {
  _backend = backend;
  _openWallets.clear();
}

/// An open wallet: what is behind the handle the wallet class holds.
final class _OpenWallet {
  _OpenWallet(this.key, this.api, this.epicboxConfig);

  /// The wallet's directory in canonical form.
  final String key;

  final epic.EpicWalletApi api;

  /// The Epicbox configuration JSON given last. flutter_libepiccash kept it
  /// with the wallet and used it for the listener, for sends and for the
  /// wallet's address.
  String epicboxConfig;

  /// A listener start that has not settled. It never completes with an
  /// error.
  Future<void>? starting;

  bool closed = false;
}

/// The open wallets by directory. flutter_libepiccash opened a directory
/// again for every openWallet and left the wallet opened before as it was.
/// A directory is held by one wallet in the package, so a second openWallet
/// gets the wallet that is open.
final Map<String, _OpenWallet> _openWallets = {};

/// Serializes creating, opening, closing and deleting wallets.
final Mutex _walletsMutex = Mutex();

/// The exception flutter_libepiccash threw, by its text. The wallet class
/// logs these and shows them as strings.
final class _EpicError implements Exception {
  _EpicError(this.message, {this.code = 'FFI_ERROR'});

  final String message;
  final String code;

  @override
  String toString() => 'EpicWalletException: $message (code: $code)';
}

/// Runs a call and reports an error of the library as flutter_libepiccash
/// reported one of its own.
Future<T> _call<T>(Future<T> Function() body) async {
  try {
    return await body();
  } on epic.EpicException catch (e) {
    throw _EpicError(e.message);
  }
}

/// [nodeUrl] is the node's address as the wallet class wrote it.
typedef _Config = ({String key, String nodeUrl, epic.EpicWalletConfig wallet});

/// What a wallet is opened with when its node's address is no URL. Nothing
/// connects to it: the wallet's network is turned off.
const _noNodeUrl = 'http://node.invalid';

/// Whether the library takes [url] for a node: an http(s) URL with a host
/// and without credentials.
bool _isNodeUrl(String url) {
  final uri = Uri.tryParse(url.trim());
  return uri != null &&
      (uri.isScheme('http') || uri.isScheme('https')) &&
      uri.host.isNotEmpty &&
      uri.userInfo.isEmpty;
}

/// Reads the configuration JSON the wallet class builds, as
/// flutter_libepiccash's library did: the node API secret is the first line
/// of `.api_secret` in the wallet directory when that file exists.
Future<_Config> _readConfig(String config) async {
  final json = jsonDecode(config) as Map<String, dynamic>;
  final walletDir = json['wallet_dir'] as String;
  String? secret;
  final secretFile = File('$walletDir/.api_secret');
  if (await secretFile.exists()) {
    final lines = await secretFile.readAsLines();
    if (lines.isNotEmpty && lines.first.isNotEmpty) secret = lines.first;
  }
  final nodeUrl = json['check_node_api_http_addr'] as String;
  // flutter_libepiccash's library took any text for its node, and with one
  // that is no URL (a host saved without http://) a wallet opened and its
  // calls to the node failed. The package does not open a wallet on such
  // an address, so the wallet gets its network turned off, which fails
  // the same calls.
  final usable = _isNodeUrl(nodeUrl);
  if (!usable) {
    Logging.instance.w(
      'The Epic Cash node address is not an http(s) URL: the wallet is used '
      'without a node',
    );
  }
  return (
    key: p.canonicalize(walletDir),
    nodeUrl: nodeUrl,
    wallet: epic.EpicWalletConfig(
      walletDir: walletDir,
      // flutter_libepiccash's library read "chain" and never applied it:
      // every wallet ran with the rules of mainnet.
      network: epic.EpicNetwork.mainnet,
      nodeUrl: usable ? nodeUrl : _noNodeUrl,
      nodeApiSecret: secret,
      networkEnabled: usable,
    ),
  );
}

/// The Epicbox server of a configuration JSON, with epic-wallet's defaults
/// for what it leaves out.
epic.EpicboxServer _server(String epicboxConfig) {
  final json = jsonDecode(epicboxConfig) as Map<String, dynamic>;
  return epic.EpicboxServer(
    domain: json['epicbox_domain'] as String?,
    port: json['epicbox_port'] as int?,
    secure: !(json['epicbox_protocol_unsecure'] as bool? ?? false),
  );
}

/// The wallet behind a handle. flutter_libepiccash refused calls on a wallet
/// it had closed with this text.
_OpenWallet _open(DynamicObject wallet) {
  final open = wallet.get<_OpenWallet>();
  if (open.closed) {
    throw _EpicError('Wallet has been closed', code: 'WALLET_CLOSED');
  }
  return open;
}

({String slateId, String commitId, String slateJson}) _record(
  epic.EpicSlate slate,
) => (
  slateId: slate.slateId,
  commitId: slate.commitId ?? '',
  slateJson: slate.slateJson,
);

/// flutter_libepiccash passed the note on as the slate's message even when
/// it was empty.
epic.EpicSendArgs _sendArgs({
  required int amount,
  required int minimumConfirmations,
  required bool selectionStrategyIsAll,
  required String message,
}) => epic.EpicSendArgs(
  amount: BigInt.from(amount),
  minimumConfirmations: minimumConfirmations,
  selectionStrategyIsAll: selectionStrategyIsAll,
  message: message,
);

/// Stops the wallet's listener, also one whose start has not settled, and
/// returns when it has ended.
Future<void> _stopListener(_OpenWallet open) async {
  while (!open.closed && !open.api.isClosed) {
    final starting = open.starting;
    final listener = open.api.currentListener();
    if (listener != null) {
      final stop = await _backend.stopListener(listener.id);
      if (!stop.stopped) {
        // It is in the middle of a slate and stays registered. The next
        // stop or start waits for it again. Until the slate is done it
        // keeps the wallet's directory.
        Logging.instance.w('Epicbox listener ${listener.id} is still stopping');
        return;
      }
    }
    if (starting == null) return;
    // The start settles once its listener has ended. One that has not
    // created its listener yet is looked at again shortly.
    await Future.any<void>([
      starting,
      if (listener == null)
        Future<void>.delayed(const Duration(milliseconds: 50)),
    ]);
  }
}

/// Closes a wallet and forgets it. The caller holds [_walletsMutex].
Future<void> _close(_OpenWallet open) async {
  if (open.closed) return;
  await _stopListener(open);
  await open.api.close();
  open.closed = true;
  if (identical(_openWallets[open.key], open)) _openWallets.remove(open.key);
}

/// Runs a create, open or recover and reports its failure as
/// flutter_libepiccash did.
Future<DynamicObject> _lifecycle(
  String action,
  Future<_OpenWallet> Function() body,
) {
  return _walletsMutex.protect(() async {
    try {
      return DynamicObject(await body());
    } on epic.EpicException catch (e) {
      throw _EpicError(e.message);
    } on _EpicError {
      rethrow;
    } catch (e) {
      throw _EpicError('Failed to $action wallet: $e', code: 'CREATION_FAILED');
    }
  });
}

/// Creates the wallet of [config] from [mnemonic] and keeps it open.
Future<_OpenWallet> _create({
  required String config,
  required String mnemonic,
  required String password,
  required String epicboxConfig,
}) async {
  final parsed = await _readConfig(config);
  final api = await _backend.create(
    config: parsed.wallet,
    mnemonic: mnemonic,
    password: password,
  );
  return _openWallets[parsed.key] = _OpenWallet(parsed.key, api, epicboxConfig);
}

final class _LibEpicCashInterfaceImpl extends LibEpicCashInterface {
  const _LibEpicCashInterfaceImpl();

  @override
  Future<String> cancelTransaction({
    required DynamicObject wallet,
    required String transactionId,
  }) {
    return _call(() async {
      await _open(wallet).api.cancelTransaction(slateId: transactionId);
      return "";
    });
  }

  @override
  Future<({String slateId, String commitId, String slateJson})> txReceive({
    required DynamicObject wallet,
    required String slateJson,
  }) {
    return _call(
      () async => _record(await _open(wallet).api.receive(slateJson)),
    );
  }

  @override
  Future<({String slateId, String commitId, String slateJson})> txFinalize({
    required DynamicObject wallet,
    required String slateJson,
  }) {
    return _call(() async {
      final result = await _open(wallet).api.finalize(slateJson);
      if (!result.posted) {
        // flutter_libepiccash failed the call when the node did not take
        // the transaction, and the wallet class reports a finalized slate
        // as posted. The wallet has finalized it all the same, as before.
        throw _EpicError(
          result.postError ?? 'The node did not take the transaction',
        );
      }
      return _record(result.slate);
    });
  }

  @override
  Future<({String commitId, String slateId, String slateJson})>
  createTransaction({
    required DynamicObject wallet,
    required int amount,
    required String address,
    required int secretKeyIndex,
    required int minimumConfirmations,
    required String note,
    bool returnSlate = false,
  }) {
    return _call(() async {
      final open = _open(wallet);
      // flutter_libepiccash's library did not use the key index either.
      final args = _sendArgs(
        amount: amount,
        minimumConfirmations: minimumConfirmations,
        selectionStrategyIsAll: false,
        message: note,
      );
      return _record(
        returnSlate
            ? await open.api.initSend(args)
            : await open.api.send(
                args,
                address: address,
                epicboxServer: _server(open.epicboxConfig),
              ),
      );
    });
  }

  @override
  void updateEpicboxConfig({
    required DynamicObject wallet,
    required String epicBoxConfig,
  }) {
    wallet.get<_OpenWallet>().epicboxConfig = epicBoxConfig;
  }

  @override
  void updateConfig({required DynamicObject wallet, required String config}) {
    // flutter_libepiccash kept this text for a call the wallet class never
    // makes: an open wallet stayed on the node it was opened with until the
    // next openWallet. That holds here as well.
  }

  @override
  Future<String> deleteWallet({required String config}) {
    return _walletsMutex.protect(() async {
      try {
        final parsed = await _readConfig(config);
        // flutter_libepiccash removed the files under a wallet that was
        // open. The package deletes only a wallet that is closed.
        final open = _openWallets[parsed.key];
        if (open != null) await _close(open);
        await _backend.delete(walletDir: parsed.wallet.walletDir);
        // flutter_libepiccash's library removed the whole wallet directory.
        final directory = Directory(parsed.wallet.walletDir);
        if (await directory.exists()) {
          await directory.delete(recursive: true);
        }
        return "deleted";
      } on epic.EpicException catch (e) {
        // flutter_libepiccash returned its library's error as the result.
        return "Error deleting wallet from _delete_wallet in "
            "rust_delete_wallet ${e.message}";
      }
    });
  }

  @override
  Future<String> getAddressInfo({
    required DynamicObject wallet,
    required int index,
    required String epicboxConfig,
  }) {
    return _call(() async {
      final open = _open(wallet);
      // As in flutter_libepiccash, the domain is the one of the
      // configuration the wallet holds, not of the one passed here, and the
      // address names no port.
      final stored = jsonDecode(open.epicboxConfig) as Map<String, dynamic>;
      final domain = stored['epicbox_domain'] as String? ?? '';
      final address = await open.api.getAddress(index: index);
      return '${address.publicKey}@$domain';
    });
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
    } on epic.EpicNodeException catch (e) {
      // The old worker parsed the FFI reply as an integer even on error.
      // Keep its diagnostic, including Dart's truncation of the reply.
      final failure = FormatException(
        'Invalid radix-10 number',
        'Error ${e.message}',
        0,
      );
      throw Exception(
        'Error getting chain height : Exception: Epic worker error: $failure',
      );
    } catch (e) {
      throw Exception("Error getting chain height : $e");
    }
  }

  @override
  Future<({int fee, bool strategyUseAll, int total})> getTransactionFees({
    required DynamicObject wallet,
    required int amount,
    required int minimumConfirmations,
  }) {
    return _call(() async {
      final api = _open(wallet).api;
      final balance = await api.getBalance(
        refreshFromNode: true,
        minimumConfirmations: minimumConfirmations,
      );
      // flutter_libepiccash had the spendable balance as EPIC in floating
      // point and turned it back into base units, rounding down.
      final available =
          (balance.amountCurrentlySpendable.toDouble() / 100000000 * 100000000)
              .toInt();

      if (available == 0 || amount > available) {
        // Its answer for an amount the wallet cannot pay.
        const maxInt = 9223372036854775807;
        final fee = BigInt.from(amount - available) * BigInt.from(100000000);
        if (fee > BigInt.from(maxInt)) {
          throw RangeError(
            'transaction fee exceeds maximum safe integer: $fee > $maxInt',
          );
        }
        return (fee: fee.toInt(), strategyUseAll: false, total: amount);
      }

      // Its library estimated with every output selected and named the
      // strategy as the other one.
      final estimate = await api.estimateFee(
        amount: BigInt.from(amount),
        minimumConfirmations: minimumConfirmations,
        selectionStrategyIsAll: true,
      );
      return (
        fee: estimate.fee.toInt(),
        strategyUseAll: false,
        total: estimate.total.toInt(),
      );
    });
  }

  @override
  Future<List<EpicTransaction>> getTransactions({
    required DynamicObject wallet,
    required int refreshFromNode,
  }) {
    return _call(() async {
      final list = await _open(wallet).api
          .getTransactions(refreshFromNode: refreshFromNode != 0);
      // The strings are the ones flutter_libepiccash made of its library's
      // JSON, where a missing value read "null".
      return list.transactions
          .map(
            (e) => EpicTransaction(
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
                    (f) => EpicMessage(
                      id: f.id,
                      publicKey: f.publicKey,
                      message: "${f.message}",
                      messageSig: "${f.messageSig}",
                    ),
                  )
                  .toList(),
              storedTx: "${e.storedTx}",
              kernelExcess: "${e.kernelExcess}",
              kernelLookupMinHeight: e.kernelLookupMinHeight,
              paymentProof: e.paymentProofJson,
            ),
          )
          .toList();
    });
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
    required DynamicObject wallet,
    required int refreshFromNode,
    required int minimumConfirmations,
  }) {
    return _call(() async {
      final balance = await _open(wallet).api.getBalance(
        refreshFromNode: refreshFromNode != 0,
        minimumConfirmations: minimumConfirmations,
      );
      // flutter_libepiccash's library gave these as EPIC in floating point,
      // and "pending" was the amount awaiting finalization.
      double epicOf(BigInt base) => base.toDouble() / 100000000;
      return (
        spendable: epicOf(balance.amountCurrentlySpendable),
        pending: epicOf(balance.amountAwaitingFinalization),
        total: epicOf(balance.total),
        awaitingFinalization: epicOf(balance.amountAwaitingFinalization),
      );
    });
  }

  @override
  Future<DynamicObject> initializeNewWallet({
    required String config,
    required String mnemonic,
    required String password,
    required String name,
    required String epicBoxConfig,
  }) {
    return _lifecycle(
      'create',
      () => _create(
        config: config,
        mnemonic: mnemonic,
        password: password,
        epicboxConfig: epicBoxConfig,
      ),
    );
  }

  @override
  Future<DynamicObject> openWallet({
    required String config,
    required String password,
    required String epicboxConfig,
  }) {
    return _lifecycle('load', () async {
      final parsed = await _readConfig(config);
      final open = _openWallets[parsed.key];
      if (open == null || open.api.isClosed) {
        final api = await _backend.open(
          config: parsed.wallet,
          password: password,
        );
        return _openWallets[parsed.key] = _OpenWallet(
          parsed.key,
          api,
          epicboxConfig,
        );
      }
      // The wallet that is open is checked against the password and given
      // what a second open by flutter_libepiccash started with: this
      // configuration's node and Epicbox configuration.
      await open.api.getMnemonic(password);
      await open.api.updateNetwork(
        nodeUrl: parsed.wallet.nodeUrl,
        apiSecret: parsed.wallet.nodeApiSecret,
        networkEnabled: parsed.wallet.networkEnabled,
      );
      open.epicboxConfig = epicboxConfig;
      return open;
    });
  }

  @override
  Future<DynamicObject> recoverWallet({
    required String config,
    required String password,
    required String mnemonic,
    required String name,
    required String epicBoxConfig,
  }) {
    return _lifecycle(
      'recover',
      () => _create(
        config: config,
        mnemonic: mnemonic,
        password: password,
        epicboxConfig: epicBoxConfig,
      ),
    );
  }

  @override
  Future<int> scanOutputs({
    required DynamicObject wallet,
    required int startHeight,
    required int numberOfBlocks,
  }) {
    return _call(() async {
      try {
        final result = await _open(wallet).api
            .scan(startHeight: startHeight, blockCount: numberOfBlocks);
        return result.scannedHeight;
      } on epic.EpicNodeException catch (e) {
        if (e.details?['reason'] != 'scan_tip_unavailable') rethrow;
        throw _EpicError(
          'Generic error: Unable to scan, could not determine chain height',
        );
      }
    });
  }

  @override
  Future<void> startEpicboxListener({required DynamicObject wallet}) {
    return _call(() async {
      final open = _open(wallet);
      // flutter_libepiccash stopped the wallet's listener first.
      await _stopListener(open);
      // Its start returned as soon as the listener's task existed and never
      // said that the server could not be reached. The package's start
      // returns when the wallet is subscribed, so it is not awaited and a
      // failure is logged.
      late final Future<void> start;
      start = open.api
          .startListener(epicboxServer: _server(open.epicboxConfig))
          .then<void>(
            (_) {},
            onError: (Object e, StackTrace s) => Logging.instance.w(
              'Epicbox listener did not start',
              error: e,
              stackTrace: s,
            ),
          )
          .whenComplete(() {
            if (identical(open.starting, start)) open.starting = null;
          });
      open.starting = start;
    });
  }

  @override
  Future<void> stopEpicboxListener({required DynamicObject wallet}) {
    // As in flutter_libepiccash, this does nothing for a closed wallet.
    return _call(() => _stopListener(wallet.get<_OpenWallet>()));
  }

  @override
  Future<bool> isEpicboxListenerRunning({required DynamicObject wallet}) {
    return _call(() async {
      final open = wallet.get<_OpenWallet>();
      if (open.closed || open.api.isClosed) return false;
      // A start that has not settled counts, as the listener's task of
      // flutter_libepiccash did from the moment it existed.
      if (open.starting != null) return true;
      final listener = open.api.currentListener();
      if (listener == null) return false;
      final status = _backend.listenerStatus(listener.id);
      return status == epic.EpicListenerStatus.starting ||
          status == epic.EpicListenerStatus.running;
    });
  }

  @override
  Future<({String commitId, String slateId})> txHttpSend({
    required DynamicObject wallet,
    required int selectionStrategyIsAll,
    required int minimumConfirmations,
    required String message,
    required int amount,
    required String address,
  }) {
    // flutter_libepiccash never threw its BadEpicHttpAddressException, so
    // BadHttpAddressException is not thrown here either.
    return _call(() async {
      final epic.EpicSlate slate;
      try {
        slate = await _open(wallet).api.send(
          _sendArgs(
            amount: amount,
            minimumConfirmations: minimumConfirmations,
            selectionStrategyIsAll: selectionStrategyIsAll != 0,
            message: message,
          ),
          address: address,
        );
      } on epic.EpicException catch (e) {
        if (e.slateId == null) rethrow;
        // The other wallet answered and this wallet recorded the send
        // before it failed, as when the node does not take the
        // transaction. The wallet class shows this text and lists the
        // transaction at its next refresh.
        throw _EpicError(
          '${e.message}. The transaction is in the wallet as unconfirmed '
          'and holds its funds until it is cancelled.',
        );
      }
      return (commitId: slate.commitId ?? '', slateId: slate.slateId);
    });
  }

  // flutter_libepiccash read a type it did not know as Unknown, which none
  // of the three below is true for. The same holds here for the types it
  // did not know: TxSentCreated, TxSentMempool and TxReceivedMempool.

  @override
  bool txTypeIsReceiveCancelled(Enum value) {
    return value == epic.EpicTxType.txReceivedCancelled;
  }

  @override
  bool txTypeIsReceived(Enum value) {
    return value == epic.EpicTxType.txReceived;
  }

  @override
  bool txTypeIsSentCancelled(Enum value) {
    return value == epic.EpicTxType.txSentCancelled;
  }

  @override
  Future<bool> validateSendAddress({required String address}) async {
    return validateSendAddressSync(address: address);
  }

  @override
  bool validateSendAddressSync({required String address}) {
    try {
      // flutter_libepiccash's library took an Epicbox address exactly as
      // typed.
      return address == address.trim() &&
          _backend
                  .validateAddressSync(address, epic.EpicNetwork.mainnet)
                  .kind ==
              epic.EpicAddressKind.epicbox;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> close({required DynamicObject wallet}) {
    return _walletsMutex.protect(
      () => _call(() => _close(wallet.get<_OpenWallet>())),
    );
  }
}

//END_ON
