import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:compat/compat.dart' as lib_monero_compat;
import 'package:isar_community/isar.dart';
import 'package:meta/meta.dart';
import 'package:mutex/mutex.dart';
import 'package:stack_wallet_backup/generate_password.dart';

import '../../../app_config.dart';
import '../../../db/hive/db.dart';
import '../../../models/balance.dart';
import '../../../models/input.dart';
import '../../../models/keys/cryptonote_key_restore_data.dart';
import '../../../models/isar/models/blockchain_data/address.dart';
import '../../../models/isar/models/blockchain_data/transaction.dart';
import '../../../models/isar/models/blockchain_data/utxo.dart';
import '../../../models/isar/models/blockchain_data/v2/input_v2.dart';
import '../../../models/isar/models/blockchain_data/v2/output_v2.dart';
import '../../../models/isar/models/blockchain_data/v2/transaction_v2.dart';
import '../../../models/keys/cw_key_data.dart';
import '../../../models/keys/view_only_wallet_data.dart';
import '../../../models/node_model.dart';
import '../../../models/paymint/fee_object_model.dart';
import '../../../services/event_bus/events/global/blocks_remaining_event.dart';
import '../../../services/event_bus/events/global/refresh_percent_changed_event.dart';
import '../../../services/event_bus/events/global/tor_connection_status_changed_event.dart';
import '../../../services/event_bus/events/global/tor_status_changed_event.dart';
import '../../../services/event_bus/events/global/updated_in_background_event.dart';
import '../../../services/event_bus/events/global/wallet_sync_status_changed_event.dart';
import '../../../services/event_bus/global_event_bus.dart';
import '../../../services/tor_service.dart';
import '../../../utilities/amount/amount.dart';
import '../../../utilities/enums/fee_rate_type_enum.dart';
import '../../../utilities/logger.dart';
import '../../../utilities/stack_file_system.dart';
import '../../../wl_gen/interfaces/cs_monero_interface.dart';
import '../../../wl_gen/interfaces/cs_salvium_interface.dart'
    show WrappedWallet;
import '../../crypto_currency/intermediate/cryptonote_currency.dart';
import '../../isar/models/wallet_info.dart';
import '../../models/tx_data.dart';
import '../wallet.dart';
import '../wallet_mixin_interfaces/multi_address_interface.dart';
import '../wallet_mixin_interfaces/sign_verify_interface.dart';
import '../wallet_mixin_interfaces/view_only_option_interface.dart';
import 'cryptonote_wallet_lifecycle.dart';
import 'cryptonote_wallet.dart';

abstract class LibMoneroWallet<T extends CryptonoteCurrency>
    extends CryptonoteWallet<T>
    with ViewOnlyOptionInterface<T>
    implements MultiAddressInterface<T>, SignVerifyInterface {
  @override
  int get isarTransactionVersion => 2;

  LibMoneroWallet(super.currency, this.compatType);

  void _attachTorListeners() {
    if (_torStatusListener != null || _torPreferenceListener != null) {
      return;
    }

    final bus = GlobalEventBus.instance;

    // Listen for tor status changes.
    _torStatusListener = bus.on<TorConnectionStatusChangedEvent>().listen((
      event,
    ) {
      switch (event.newStatus) {
        case TorConnectionStatus.connecting:
          _torTransitionGate.block();
          break;

        case TorConnectionStatus.connected:
        case TorConnectionStatus.disconnected:
          _torTransitionGate.release();
          break;
      }
    });

    // Listen for tor preference changes.
    _torPreferenceListener = bus.on<TorPreferenceChangedEvent>().listen((
      event,
    ) async {
      await _updateNodeFromTor();
    });

    if (TorService.sharedInstance.status == TorConnectionStatus.connecting) {
      _torTransitionGate.block();
    }
  }

  Future<void> _updateNodeFromTor() async {
    try {
      await updateNode();
    } catch (e, s) {
      Logging.instance.w(
        "Tor-triggered node update failed",
        error: e,
        stackTrace: s,
      );
    }
  }

  Future<void> _stopEventSources() async {
    try {
      await cancelCryptonoteWalletSubscriptions([
        _torStatusListener,
        _torPreferenceListener,
        _streamSub,
      ]);
    } finally {
      _torStatusListener = null;
      _torPreferenceListener = null;
      _streamSub = null;
      _torTransitionGate.release();
    }
  }

  // cw based wallet listener to handle synchronization of utxo frozen states
  StreamSubscription<List<UTXO>>? _streamSub;
  void _attachUtxoListener() {
    _streamSub ??= mainDB.isar.utxos
        .where()
        .walletIdEqualTo(walletId)
        .watch(fireImmediately: true)
        .listen((utxos) async {
          try {
            await _handleUtxosChanged(utxos);
          } catch (e, s) {
            Logging.instance.e("UTXO listener failed", error: e, stackTrace: s);
          }
        });
  }

  Future<void> _handleUtxosChanged(List<UTXO> utxos) =>
      _lifecycle.runIfCurrent(() async {
        await onUTXOsChanged(utxos);
        await updateBalance(shouldUpdateUtxos: false);
      });

  final lib_monero_compat.WalletType compatType;

  lib_monero_compat.SyncStatus? get syncStatus => _syncStatus;
  lib_monero_compat.SyncStatus? _syncStatus;
  int _syncedCount = 0;
  int _syncUpdateGeneration = 0;
  int _exitGeneration = 0;
  bool _isRefreshing = false;
  Object? _activeRefreshToken;
  int? _pendingNodeSwitchPollGeneration;
  int? _pendingRefreshExitGeneration;
  void _setSyncStatus(lib_monero_compat.SyncStatus status) {
    _syncUpdateGeneration++;
    if (status is lib_monero_compat.ConnectedSyncStatus && _isRefreshing) {
      _pendingNodeSwitchPollGeneration = _syncUpdateGeneration;
    } else {
      _pendingNodeSwitchPollGeneration = null;
    }
    if (status is lib_monero_compat.SyncedSyncStatus) {
      if (_syncStatus is lib_monero_compat.SyncedSyncStatus) {
        _syncedCount++;
      }
    } else {
      _syncedCount = 0;
    }

    if (_syncedCount < 3) {
      _syncStatus = status;
      syncStatusChanged();
    }
  }

  final prepareSendMutex = Mutex();
  final estimateFeeMutex = Mutex();

  bool _txRefreshLock = false;
  int _lastCheckedHeight = -1;
  int _txCount = 0;

  Future<WrappedWallet> loadWallet({
    required String path,
    required String password,
  });

  Future<WrappedWallet> getCreatedWallet({
    required String path,
    required String password,
    required int wordCount,
    required String seedOffset,
  });

  Future<WrappedWallet> getRestoredWallet({
    required String path,
    required String password,
    required String mnemonic,
    required String seedOffset,
    int height = 0,
  });

  Future<WrappedWallet> getRestoredFromViewKeyWallet({
    required String path,
    required String password,
    required String address,
    required String privateViewKey,
    int height = 0,
  });

  Future<WrappedWallet> getRestoredFromKeysWallet({
    required String path,
    required String password,
    required String address,
    required String privateViewKey,
    required String privateSpendKey,
    int height = 0,
  });

  void invalidSeedLengthCheck(int length);

  bool walletExists(String path);

  @override
  Future<String> getTxKeyFor({required String txid}) {
    if (wallet == null) {
      throw Exception("Cannot get tx key in uninitialized libMoneroWallet");
    }
    return csMonero.getTxKey(wallet!, txid);
  }

  @override
  Future<String> signMessage(String message, {required Address address}) async {
    if (isViewOnly) {
      throw Exception("Cannot sign a message in a view only wallet");
    }
    if (wallet == null) {
      throw Exception("Wallet not open");
    }

    final signature = await csMonero.signMessage(
      wallet!,
      message: message,
      address: address.value,
    );

    // wallet2 returns an empty string on failure instead of throwing
    if (signature.isEmpty) {
      throw Exception("Failed to sign message with ${address.value}");
    }

    return signature;
  }

  @override
  Future<bool> verifyMessage(
    String message, {
    required String address,
    required String signature,
  }) async {
    if (wallet == null) {
      throw Exception("Wallet not open");
    }

    return await csMonero.verifyMessage(
      wallet!,
      message: message,
      address: address.trim(),
      signature: signature.trim(),
    );
  }

  void _setListener() {
    if (wallet != null && !csMonero.hasListeners(wallet!)) {
      csMonero.addListener(
        wallet!,
        CsWalletListener(
          onSyncingUpdate: onSyncingUpdate,
          onNewBlock: onNewBlock,
          onBalancesChanged: onBalancesChanged,
          onError: (e, s) {
            Logging.instance.w("$e\n$s", error: e, stackTrace: s);
          },
        ),
      );
    }
  }

  @override
  Future<void> open() => _lifecycle.open(_open);

  Future<void> _open(bool Function() isCurrent) async {
    try {
      await _openNative(isCurrent);
    } catch (error, stackTrace) {
      try {
        await _stopEventSources();
      } catch (cleanupError, cleanupStackTrace) {
        Logging.instance.e(
          "Failed to stop wallet event sources after open failure",
          error: cleanupError,
          stackTrace: cleanupStackTrace,
        );
      }
      try {
        await _exitNative();
      } catch (cleanupError, cleanupStackTrace) {
        Logging.instance.e(
          "Failed to clean up native wallet after open failure",
          error: cleanupError,
          stackTrace: cleanupStackTrace,
        );
      }
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  Future<void> _openNative(bool Function() isCurrent) async {
    var wasNull = false;

    if (wallet == null) {
      wasNull = true;
      final path = await pathForWallet(name: walletId, type: compatType);

      final String password;
      try {
        password = (await secureStorageInterface.read(
          key: lib_monero_compat.libMoneroWalletPasswordKey(walletId),
        ))!;
      } catch (e, s) {
        throw Exception("Password not found $e, $s");
      }

      wallet = await loadWallet(path: path, password: password);
      _setListener();
    }

    _attachTorListeners();
    // A node/Tor preference change that arrived while this wallet was exited
    // (or after a failed open) was rejected by the lifecycle, so the native
    // wallet may still hold stale daemon/proxy settings and a stopped sync.
    if (wasNull || _nativeNeedsReconnect) {
      await _updateNode(isCurrent);
    }

    Address? currentAddress = await getCurrentReceivingAddress();
    if (currentAddress == null) {
      currentAddress = await addressFor(index: 0);
      await mainDB.updateOrPutAddresses([currentAddress]);
    }
    if (info.cachedReceivingAddress != currentAddress.value) {
      await info.updateReceivingAddress(
        newAddress: currentAddress.value,
        isar: mainDB.isar,
      );
    }

    if (wasNull) {
      try {
        _setSyncStatus(lib_monero_compat.ConnectingSyncStatus());
        await csMonero.startSyncing(wallet!);
      } catch (_) {
        _setSyncStatus(lib_monero_compat.FailedSyncStatus());
      }
    }
    _setListener();
    await csMonero.startListeners(wallet!);
    csMonero.startAutoSaving(wallet!);

    if (isCurrent()) {
      _attachUtxoListener();
      unawaited(_refresh(queueIfBusy: true));
    }
  }

  @Deprecated("Only used in the case of older wallets")
  lib_monero_compat.WalletInfo? getLibMoneroWalletInfo(String walletId) {
    try {
      return DB.instance.moneroWalletInfoBox.values.firstWhere(
        (info) => info.id == lib_monero_compat.hiveIdFor(walletId, compatType),
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> save() async {
    if (!Platform.isWindows) {
      final appRoot = await StackFileSystem.applicationRootDirectory();
      await lib_monero_compat.backupWalletFiles(
        name: walletId,
        type: compatType,
        appRoot: appRoot,
      );
    }
    await csMonero.save(wallet!);
  }

  Future<Address> addressFor({required int index, int account = 0}) async {
    final address = await csMonero.getAddress(
      wallet!,
      accountIndex: account,
      addressIndex: index,
    );

    if (address.contains("111")) {
      throw Exception("111 address found!");
    }

    final newReceivingAddress = Address(
      walletId: walletId,
      derivationIndex: index,
      derivationPath: null,
      value: address,
      publicKey: [],
      type: AddressType.cryptonote,
      subType: AddressSubType.receiving,
    );

    return newReceivingAddress;
  }

  @override
  Future<CWKeyData> getKeys() async {
    final oldInfo = getLibMoneroWalletInfo(walletId);
    if (wallet == null || (oldInfo != null && oldInfo.name != walletId)) {
      throw StateError("Monero wallet is not loaded");
    }
    try {
      return CWKeyData(
        walletId: walletId,
        publicViewKey: await csMonero.getPublicViewKey(wallet!),
        privateViewKey: await csMonero.getPrivateViewKey(wallet!),
        publicSpendKey: await csMonero.getPublicSpendKey(wallet!),
        privateSpendKey: await csMonero.getPrivateSpendKey(wallet!),
      );
    } catch (e, s) {
      Logging.instance.f("getKeys failed: ", error: e, stackTrace: s);
      rethrow;
    }
  }

  @override
  Future<(String, String)>
  hackToCreateNewViewOnlyWalletDataFromNewlyCreatedWalletThisFunctionShouldNotBeCalledUnlessYouKnowWhatYouAreDoing() async {
    final path = await pathForWallet(name: walletId, type: compatType);
    final String password;
    try {
      password = (await secureStorageInterface.read(
        key: lib_monero_compat.libMoneroWalletPasswordKey(walletId),
      ))!;
    } catch (e, s) {
      throw Exception("Password not found $e, $s");
    }
    wallet = await loadWallet(path: path, password: password);
    return (
      await csMonero.getAddress(wallet!),
      await csMonero.getPrivateViewKey(wallet!),
    );
  }

  @override
  Future<void> init({bool? isRestore, int? wordCount}) async {
    final path = await pathForWallet(name: walletId, type: compatType);
    if (!(walletExists(path)) && isRestore != true) {
      if (wordCount == null) {
        throw Exception("Missing word count for new xmr wallet!");
      }
      try {
        final password = generatePassword();
        await secureStorageInterface.write(
          key: lib_monero_compat.libMoneroWalletPasswordKey(walletId),
          value: password,
        );

        final wallet = await getCreatedWallet(
          path: path,
          password: password,
          wordCount: wordCount,
          seedOffset: "", // default for non restored wallets for now
        );

        await info.updateRestoreHeight(
          newRestoreHeight: await csMonero.getRefreshFromBlockHeight(wallet),
          isar: mainDB.isar,
        );

        // special case for xmr. Normally mnemonic + passphrase is saved
        // before wallet.init() is called
        await secureStorageInterface.write(
          key: Wallet.mnemonicKey(walletId: walletId),
          value: await csMonero.getSeed(wallet),
        );
        await secureStorageInterface.write(
          key: Wallet.mnemonicPassphraseKey(walletId: walletId),
          value: "",
        );

        this.wallet = wallet;
        await _initializeAndClose(wallet);
      } catch (e, s) {
        Logging.instance.f("", error: e, stackTrace: s);
      }
    }

    return super.init();
  }

  Future<void> _initializeAndClose(WrappedWallet wallet) async {
    try {
      await updateNode();
      await csMonero.close(wallet, save: true);
    } finally {
      await _stopEventSources();
      this.wallet = null;
    }
  }

  @override
  Future<void> recover({required bool isRescan, String? expectedSeedAddress}) =>
      _lifecycle.replaceNative(
        () => _recover(
          isRescan: isRescan,
          expectedSeedAddress: expectedSeedAddress,
        ),
      );

  Future<void> _recover({
    required bool isRescan,
    String? expectedSeedAddress,
  }) async {
    if (isRescan) {
      await refreshMutex.protect(() async {
        // clear blockchain info
        await mainDB.deleteWalletBlockchainData(walletId);

        await csMonero.rescanBlockchain(wallet!);
        highestPercentCached = 0;
        await csMonero.startSyncing(wallet!);
        unawaited(save());
      });
      unawaited(refresh());
      return;
    }

    if (isViewOnly) {
      await _recoverViewOnly();
      return;
    }

    final keysDataJson = await secureStorageInterface.read(
      key: Wallet.keysRestoreDataKey(walletId: walletId),
    );
    if (keysDataJson != null) {
      await _recoverFromKeys(keysDataJson);
      return;
    }

    await refreshMutex.protect(() async {
      final mnemonic = await getMnemonic();
      final seedOffset = await getMnemonicPassphrase();
      final seedLength = mnemonic.trim().split(" ").length;

      invalidSeedLengthCheck(seedLength);

      try {
        final height = max(info.restoreHeight, 0);

        await info.updateRestoreHeight(
          newRestoreHeight: height,
          isar: mainDB.isar,
        );

        final String name = walletId;

        final path = await pathForWallet(name: name, type: compatType);

        try {
          final password = generatePassword();
          await secureStorageInterface.write(
            key: lib_monero_compat.libMoneroWalletPasswordKey(walletId),
            value: password,
          );

          final wallet = await getRestoredWallet(
            path: path,
            password: password,
            mnemonic: mnemonic,
            height: height,
            seedOffset: seedOffset,
          );

          // A seed URI may also identify its primary address. Verify it
          // before replacing a handle, starting listeners or connecting.
          if (expectedSeedAddress != null) {
            try {
              if (await csMonero.getAddress(wallet) != expectedSeedAddress) {
                throw const FormatException("Seed and wallet address differ");
              }
            } catch (_) {
              await csMonero.close(wallet);
              rethrow;
            }
          }

          if (this.wallet != null) {
            await _exitNative();
          }

          this.wallet = wallet;

          _setListener();

          final newReceivingAddress =
              await getCurrentReceivingAddress() ??
              Address(
                walletId: walletId,
                derivationIndex: 0,
                derivationPath: null,
                value: await csMonero.getAddress(this.wallet!),
                publicKey: [],
                type: AddressType.cryptonote,
                subType: AddressSubType.receiving,
              );

          await mainDB.updateOrPutAddresses([newReceivingAddress]);
          await info.updateReceivingAddress(
            newAddress: newReceivingAddress.value,
            isar: mainDB.isar,
          );
        } catch (e, s) {
          Logging.instance.f("", error: e, stackTrace: s);
          rethrow;
        }
        await _updateNode(() => _lifecycle.allowsNodeUpdates);
        _setListener();

        // libMoneroWallet?.setRecoveringFromSeed(isRecovery: true);
        await csMonero.rescanBlockchain(wallet!);
        await csMonero.startSyncing(wallet!);

        // await save();
        await csMonero.startListeners(wallet!);
        csMonero.startAutoSaving(wallet!);
      } catch (e, s) {
        Logging.instance.e(
          "Exception rethrown from recoverFromMnemonic(): ",
          error: e,
          stackTrace: s,
        );
        rethrow;
      }
    });
  }

  // dumb temporary hack
  bool _canPing = false;

  @override
  Future<bool> pingCheck() {
    if (_canPing) {
      return csMonero.isConnectedToDaemon(wallet!);
    } else {
      return Future.value(false);
    }
  }

  @protected
  void onNodeConnected() {
    _setSyncStatus(lib_monero_compat.ConnectedSyncStatus());
  }

  @override
  Future<void> updateNode() => _lifecycle.updateNode(_updateNode);

  Future<void> _updateNode(bool Function() isCurrent) async {
    if (wallet == null) {
      return;
    }

    _syncUpdateGeneration++;
    _pendingNodeSwitchPollGeneration = null;
    _pendingRefreshExitGeneration = null;
    _attachTorListeners();
    if (!await _torTransitionGate.wait(
      isBlocked: () =>
          TorService.sharedInstance.status == TorConnectionStatus.connecting,
      isCurrent: isCurrent,
    )) {
      return;
    }

    final node = getCurrentNode();

    if (await _torNodeMismatchGuard(node)) {
      throw Exception("TOR – clearnet mismatch");
    }

    final host = node.host.endsWith(".onion")
        ? node.host
        : Uri.parse(node.host).host;

    _setSyncStatus(lib_monero_compat.ConnectingSyncStatus());
    try {
      if (!isCurrent() || wallet == null) {
        return;
      }

      final ({InternetAddress host, int port})? proxy =
          AppConfig.hasFeature(AppFeature.tor) &&
              prefs.useTor &&
              !node.forceNoTor
          ? TorService.sharedInstance.getProxyInfo()
          : null;
      await csMonero.connect(
        wallet!,
        daemonAddress: "$host:${node.port}",
        daemonUsername: node.loginName,
        daemonPassword: await node.getPassword(secureStorageInterface),
        trusted: node.trusted ?? false,
        useSSL: node.useSSL,
        socksProxyAddress: proxy == null
            ? null
            : "${proxy.host.address}:${proxy.port}",
      );

      if (!isCurrent() || wallet == null) {
        return;
      }
      await csMonero.startSyncing(wallet!);
      await csMonero.startListeners(wallet!);
      csMonero.startAutoSaving(wallet!);

      _nativeNeedsReconnect = false;
      onNodeConnected();
    } catch (e, s) {
      _setSyncStatus(lib_monero_compat.FailedSyncStatus());
      Logging.instance.e(
        "Exception caught in $runtimeType.updateNode(): ",
        error: e,
        stackTrace: s,
      );
    }
  }

  @override
  Future<void> updateTransactions() async {
    if (wallet == null) {
      return;
    }

    final localTxids = await mainDB.isar.transactionV2s
        .where()
        .walletIdEqualTo(walletId)
        .filter()
        .heightGreaterThan(0)
        .txidProperty()
        .findAll();

    final allTxids = await csMonero.getAllTxids(wallet!, refresh: true);

    final txidsToFetch = allTxids.toSet().difference(localTxids.toSet());

    if (txidsToFetch.isEmpty) {
      return;
    }

    final transactions = await csMonero.getTxs(
      wallet!,
      txids: txidsToFetch,
      refresh: false,
    );

    final allOutputs = await csMonero.getOutputs(
      wallet!,
      includeSpent: true,
      refresh: true,
    );

    // final cachedTransactions =
    // DB.instance.get<dynamic>(boxName: walletId, key: 'latest_tx_model')
    // as TransactionData?;
    // int latestTxnBlockHeight =
    //     DB.instance.get<dynamic>(boxName: walletId, key: "storedTxnDataHeight")
    //     as int? ??
    //         0;
    //
    // final txidsList = DB.instance
    //     .get<dynamic>(boxName: walletId, key: "cachedTxids") as List? ??
    //     [];
    //
    // final Set<String> cachedTxids = Set<String>.from(txidsList);

    // TODO: filter to skip cached + confirmed txn processing in next step
    // final unconfirmedCachedTransactions =
    //     cachedTransactions?.getAllTransactions() ?? {};
    // unconfirmedCachedTransactions
    //     .removeWhere((key, value) => value.confirmedStatus);
    //
    // if (cachedTransactions != null) {
    //   for (final tx in allTxHashes.toList(growable: false)) {
    //     final txHeight = tx["height"] as int;
    //     if (txHeight > 0 &&
    //         txHeight < latestTxnBlockHeight - MINIMUM_CONFIRMATIONS) {
    //       if (unconfirmedCachedTransactions[tx["tx_hash"] as String] == null) {
    //         allTxHashes.remove(tx);
    //       }
    //     }
    //   }
    // }

    final List<TransactionV2> txns = [];

    for (final tx in transactions) {
      final associatedOutputs = allOutputs.where((e) => e.hash == tx.hash);
      final List<InputV2> inputs = [];
      final List<OutputV2> outputs = [];
      TransactionType type;
      if (!tx.isSpend) {
        type = TransactionType.incoming;
        for (final output in associatedOutputs) {
          outputs.add(
            OutputV2.isarCantDoRequiredInDefaultConstructor(
              scriptPubKeyHex: "",
              valueStringSats: output.value.toString(),
              addresses: [output.address],
              walletOwns: true,
            ),
          );
        }
      } else {
        type = TransactionType.outgoing;
        for (final output in associatedOutputs) {
          inputs.add(
            InputV2.isarCantDoRequiredInDefaultConstructor(
              scriptSigHex: null,
              scriptSigAsm: null,
              sequence: null,
              outpoint: null,
              addresses: [output.address],
              valueStringSats: output.value.toString(),
              witness: null,
              innerRedeemScriptAsm: null,
              coinbase: null,
              walletOwns: true,
            ),
          );
        }
      }

      final txn = TransactionV2(
        walletId: walletId,
        blockHash: null, // not exposed via current cs_monero
        hash: tx.hash,
        txid: tx.hash,
        timestamp: (tx.timeStamp.millisecondsSinceEpoch ~/ 1000),
        height: tx.blockHeight,
        inputs: inputs,
        outputs: outputs,
        version: -1, // not exposed via current cs_monero
        type: type,
        subType: TransactionSubType.none,
        otherData: jsonEncode({
          TxV2OdKeys.overrideFee: Amount(
            rawValue: tx.fee,
            fractionDigits: cryptoCurrency.fractionDigits,
          ).toJsonString(),
          TxV2OdKeys.moneroAmount: Amount(
            rawValue: tx.amount,
            fractionDigits: cryptoCurrency.fractionDigits,
          ).toJsonString(),
          TxV2OdKeys.moneroAccountIndex: tx.accountIndex,
          TxV2OdKeys.isMoneroTransaction: true,
        }),
      );

      txns.add(txn);
    }

    await mainDB.updateOrPutTransactionV2s(txns);
  }

  Future<Amount> get availableBalance async {
    try {
      return Amount(
        rawValue: await csMonero.getUnlockedBalance(wallet!),
        fractionDigits: cryptoCurrency.fractionDigits,
      );
    } catch (_) {
      return info.cachedBalance.spendable;
    }
  }

  Future<Amount> get totalBalance async {
    try {
      final full = await csMonero.getBalance(wallet!);

      return Amount(
        rawValue: full,
        fractionDigits: cryptoCurrency.fractionDigits,
      );
    } catch (_) {
      return info.cachedBalance.total;
    }
  }

  @override
  Future<void> exit() async {
    _exitGeneration++;
    _syncUpdateGeneration++;
    _pendingNodeSwitchPollGeneration = null;
    _pendingRefreshExitGeneration = null;
    await super.exit();
    Logging.instance.i("exit called on monero $walletId!");
    await _lifecycle.close(
      stopEventSources: _stopEventSources,
      closeNative: _exitNative,
    );
    Logging.instance.i("exit call completed monero $walletId!");
  }

  Future<void> _exitNative() async {
    _nativeNeedsReconnect = true;
    if (wallet != null) {
      csMonero.stopAutoSaving(wallet!);
      await csMonero.stopListeners(wallet!);
      await csMonero.stopSyncing(wallet!);
      await csMonero.save(wallet!);
    }
  }

  Future<String> pathForWalletDir({
    required String name,
    required lib_monero_compat.WalletType type,
  }) async {
    final Directory root = await StackFileSystem.applicationRootDirectory();
    return lib_monero_compat.pathForWalletDir(
      name: name,
      type: type.name.toLowerCase(),
      appRoot: root,
    );
  }

  Future<String> pathForWallet({
    required String name,
    required lib_monero_compat.WalletType type,
  }) async => await pathForWalletDir(
    name: name,
    type: type,
  ).then((path) => '$path/$name');

  void onSyncingUpdate({
    required int syncHeight,
    required int nodeHeight,
    String? message,
  }) {
    if (nodeHeight > 0 && syncHeight >= 0 && syncHeight <= nodeHeight) {
      _applySyncingUpdate(
        syncHeight: syncHeight,
        nodeHeight: nodeHeight,
        refreshTransactions: true,
      );
    }
  }

  void _applySyncingUpdate({
    required int syncHeight,
    required int nodeHeight,
    required bool refreshTransactions,
  }) {
    if (nodeHeight > 0 && syncHeight >= 0) {
      currentKnownChainHeight = nodeHeight;
      updateChainHeight();
      final blocksLeft = max(0, nodeHeight - syncHeight);
      final lib_monero_compat.SyncStatus status;
      if (blocksLeft == 0) {
        status = lib_monero_compat.SyncedSyncStatus();
      } else {
        final percent = syncHeight / currentKnownChainHeight;

        status = lib_monero_compat.SyncingSyncStatus(
          blocksLeft,
          percent,
          syncHeight,
        );
      }

      _setSyncStatus(status);
      if (refreshTransactions) _refreshTxDataHelper();
    }
  }

  @protected
  Future<void> updateSyncStatusFromPolledHeights({
    required WrappedWallet currentWallet,
    required Future<({int syncHeight, int nodeHeight})> Function() readHeights,
    required Future<bool> Function() isSynced,
    int? expectedGeneration,
  }) async {
    final generation = expectedGeneration ?? _syncUpdateGeneration;
    if (!identical(currentWallet, wallet) ||
        generation != _syncUpdateGeneration) {
      return;
    }

    final heights = await readHeights();
    if (!identical(currentWallet, wallet) ||
        generation != _syncUpdateGeneration ||
        heights.nodeHeight <= 0 ||
        heights.syncHeight < 0) {
      return;
    }

    if (heights.syncHeight >= heights.nodeHeight) {
      final synced = await isSynced();
      if (!identical(currentWallet, wallet) ||
          generation != _syncUpdateGeneration ||
          !synced) {
        return;
      }
    }

    _applySyncingUpdate(
      syncHeight: heights.syncHeight,
      nodeHeight: heights.nodeHeight,
      refreshTransactions: false,
    );
  }

  void onBalancesChanged({
    required BigInt newBalance,
    required BigInt newUnlockedBalance,
  }) async {
    try {
      await updateBalance();
      await updateTransactions();
    } catch (e, s) {
      Logging.instance.w("onBalancesChanged(): ", error: e, stackTrace: s);
    }
  }

  void onNewBlock(int nodeHeight) async {
    try {
      await updateTransactions();
    } catch (e, s) {
      Logging.instance.w("onNewBlock(): ", error: e, stackTrace: s);
    }
  }

  final _utxosUpdateLock = Mutex();
  Future<void> onUTXOsChanged(List<UTXO> utxos) async {
    if (wallet == null) {
      Logging.instance.w(
        "onUTXOsChanged triggered while cs_monero wallet is null. If this "
        "occurs while not in a monero wallet this warning can be "
        "ignored.",
      );
      return;
    }

    await _utxosUpdateLock.protect(() async {
      final cwUtxos = await csMonero.getOutputs(wallet!, refresh: true);

      // bool changed = false;

      for (final cw in cwUtxos) {
        final match = utxos.where(
          (e) =>
              e.keyImage != null &&
              e.keyImage!.isNotEmpty &&
              e.keyImage == cw.keyImage,
        );

        if (match.isNotEmpty) {
          final u = match.first;

          if (u.isBlocked) {
            if (!cw.isFrozen) {
              await csMonero.freezeOutput(wallet!, cw.keyImage);
              // changed = true;
            }
          } else {
            if (cw.isFrozen) {
              await csMonero.thawOutput(wallet!, cw.keyImage);
              // changed = true;
            }
          }
        }
      }

      // if (changed) {
      //   await libMoneroWallet?.updateUTXOs();
      // }
    });
  }

  void onNewTransaction() {
    // TODO: [prio=low] get rid of UpdatedInBackgroundEvent and move to
    // adding the v2 tx to the db which would update ui automagically since the
    // db is watched by the ui
    // call this here?
    GlobalEventBus.instance.fire(
      UpdatedInBackgroundEvent(
        "New data found in $walletId ${info.name} in background!",
        walletId,
      ),
    );
  }

  void syncStatusChanged() async {
    final _syncStatus = syncStatus;

    if (_syncStatus != null) {
      WalletSyncStatus? status;
      xmrAndWowSyncSpecificFunctionThatShouldBeGottenRidOfInTheFuture(true);

      if (_syncStatus is lib_monero_compat.SyncingSyncStatus) {
        final int blocksLeft = _syncStatus.blocksLeft;

        status = WalletSyncStatus.syncing;
        highestPercentCached = _syncStatus.ptc;
        GlobalEventBus.instance.fire(
          RefreshPercentChangedEvent(highestPercentCached, walletId),
        );
        GlobalEventBus.instance.fire(
          BlocksRemainingEvent(blocksLeft, walletId),
        );
      } else if (_syncStatus is lib_monero_compat.SyncedSyncStatus) {
        highestPercentCached = 1;
        GlobalEventBus.instance.fire(RefreshPercentChangedEvent(1, walletId));
        status = WalletSyncStatus.synced;
        GlobalEventBus.instance.fire(BlocksRemainingEvent(0, walletId));
      } else if (_syncStatus is lib_monero_compat.NotConnectedSyncStatus) {
        status = WalletSyncStatus.unableToSync;
        xmrAndWowSyncSpecificFunctionThatShouldBeGottenRidOfInTheFuture(false);
      } else if (_syncStatus is lib_monero_compat.StartingSyncStatus) {
        status = WalletSyncStatus.syncing;
        GlobalEventBus.instance.fire(
          RefreshPercentChangedEvent(highestPercentCached, walletId),
        );
      } else if (_syncStatus is lib_monero_compat.FailedSyncStatus) {
        status = WalletSyncStatus.unableToSync;
        xmrAndWowSyncSpecificFunctionThatShouldBeGottenRidOfInTheFuture(false);
      } else if (_syncStatus is lib_monero_compat.ConnectingSyncStatus) {
        status = WalletSyncStatus.syncing;
        GlobalEventBus.instance.fire(
          RefreshPercentChangedEvent(highestPercentCached, walletId),
        );
      } else if (_syncStatus is lib_monero_compat.ConnectedSyncStatus) {
        status = WalletSyncStatus.syncing;
        GlobalEventBus.instance.fire(
          RefreshPercentChangedEvent(highestPercentCached, walletId),
        );
      } else if (_syncStatus is lib_monero_compat.LostConnectionSyncStatus) {
        status = WalletSyncStatus.unableToSync;
        xmrAndWowSyncSpecificFunctionThatShouldBeGottenRidOfInTheFuture(false);
      }

      if (status != null) {
        GlobalEventBus.instance.fire(
          WalletSyncStatusChangedEvent(status, walletId, info.coin),
        );
      }
    }
  }

  @override
  Future<void> checkSaveInitialReceivingAddress() async {
    // this doesn't work without opening the wallet first which takes a while
  }

  // ============ Private ======================================================
  Future<void> _refreshTxDataHelper() async {
    if (_txRefreshLock) return;
    _txRefreshLock = true;

    final _syncStatus = syncStatus;

    if (_syncStatus != null &&
        _syncStatus is lib_monero_compat.SyncingSyncStatus) {
      final int blocksLeft = _syncStatus.blocksLeft;
      final tenKChange = blocksLeft ~/ 10000;

      // only refresh transactions periodically during a sync
      if (_lastCheckedHeight == -1 || tenKChange < _lastCheckedHeight) {
        _lastCheckedHeight = tenKChange;
        await _refreshTxData();
      }
    } else {
      await _refreshTxData();
    }

    _txRefreshLock = false;
  }

  Future<void> _refreshTxData() async {
    await updateTransactions();
    final count = await mainDB.getTransactions(walletId).count();

    if (count > _txCount) {
      _txCount = count;
      await updateBalance();
      GlobalEventBus.instance.fire(
        UpdatedInBackgroundEvent(
          "New transaction data found in $walletId ${info.name}!",
          walletId,
        ),
      );
    }
  }

  Future<bool> _torNodeMismatchGuard(NodeModel node) async {
    _canPing = true; // Reset.

    final bool mismatch =
        (prefs.useTor && node.clearnetEnabled && !node.torEnabled) ||
        (!prefs.useTor && !node.clearnetEnabled && node.torEnabled);

    if (mismatch) {
      _canPing = false;
      if (wallet != null) {
        csMonero.stopAutoSaving(wallet!);
        await csMonero.stopListeners(wallet!);
        await csMonero.stopSyncing(wallet!);
      }
      _setSyncStatus(lib_monero_compat.FailedSyncStatus());
    }

    return mismatch; // Caller decides whether to throw.
  }

  // ============ Overrides ====================================================

  @override
  FilterOperation? get changeAddressFilterOperation => null;

  @override
  FilterOperation? get receivingAddressFilterOperation => null;

  @override
  Future<bool> updateUTXOs() async {
    final List<UTXO> outputArray = [];
    final utxos = wallet == null
        ? <CsOutput>[]
        : await csMonero.getOutputs(wallet!, refresh: true);
    for (final rawUTXO in utxos) {
      if (!rawUTXO.spent) {
        final current = await mainDB.isar.utxos
            .where()
            .walletIdEqualTo(walletId)
            .filter()
            .voutEqualTo(rawUTXO.vout)
            .and()
            .txidEqualTo(rawUTXO.hash)
            .findFirst();
        final tx = await mainDB.isar.transactionV2s
            .where()
            .walletIdEqualTo(walletId)
            .filter()
            .txidEqualTo(rawUTXO.hash)
            .findFirst();

        final otherDataMap = {
          UTXOOtherDataKeys.keyImage: rawUTXO.keyImage,
          UTXOOtherDataKeys.spent: rawUTXO.spent,
        };

        final utxo = UTXO(
          address: rawUTXO.address,
          walletId: walletId,
          txid: rawUTXO.hash,
          vout: rawUTXO.vout,
          value: rawUTXO.value.toInt(),
          name: current?.name ?? "",
          isBlocked: current?.isBlocked ?? rawUTXO.isFrozen,
          blockedReason: current?.blockedReason ?? "",
          isCoinbase: rawUTXO.coinbase,
          blockHash: "",
          blockHeight:
              tx?.height ?? (rawUTXO.height > 0 ? rawUTXO.height : null),
          blockTime: tx?.timestamp,
          otherData: jsonEncode(otherDataMap),
        );

        outputArray.add(utxo);
      }
    }

    await mainDB.updateUTXOs(walletId, outputArray);

    return true;
  }

  @override
  Future<void> updateBalance({bool shouldUpdateUtxos = true}) async {
    if (shouldUpdateUtxos) {
      await updateUTXOs();
    }

    final total = await totalBalance;
    final available = await availableBalance;

    final balance = Balance(
      total: total,
      spendable: available,
      blockedTotal: Amount(
        rawValue: BigInt.zero,
        fractionDigits: cryptoCurrency.fractionDigits,
      ),
      pendingSpendable: total - available,
    );

    await info.updateBalance(newBalance: balance, isar: mainDB.isar);
  }

  @protected
  Future<void> runRefreshWithSyncStatusPoll({
    required Future<void> Function() prepareRefresh,
    required Future<void> Function() refreshData,
    required Future<({int syncHeight, int nodeHeight})> Function(
      WrappedWallet wallet,
    )
    readHeights,
    required Future<bool> Function(WrappedWallet wallet) isSynced,
    bool queueIfBusy = false,
  }) async {
    // Awaiting this lock could be dangerous.
    // Since refresh is periodic (generally)
    if (refreshMutex.isLocked) {
      if (queueIfBusy && _activeRefreshToken != null) {
        _pendingRefreshExitGeneration = _exitGeneration;
      }
      Logging.instance.t(
        "$runtimeType refresh() refreshMutex.isLocked=true, returning...",
      );
      return;
    }

    // this acquire should be almost instant due to above check.
    // Slight possibility of race but should be irrelevant
    Logging.instance.t(
      "$runtimeType refresh() refreshMutex.acquire() waiting...",
    );
    final refreshToken = Object();
    try {
      await refreshMutex.protect(() async {
        _activeRefreshToken = refreshToken;
        _isRefreshing = true;
        var refreshFailed = false;
        try {
          await prepareRefresh();
          Logging.instance.t(
            "$runtimeType refresh() "
            "_setSyncStatus(lib_monero_compat.StartingSyncStatus());",
          );
          _setSyncStatus(lib_monero_compat.StartingSyncStatus());
          final syncGeneration = _syncUpdateGeneration;

          await refreshData();

          final currentWallet = wallet;
          if (currentWallet == null) return;
          await updateSyncStatusFromPolledHeights(
            currentWallet: currentWallet,
            expectedGeneration: syncGeneration,
            readHeights: () => readHeights(currentWallet),
            isSynced: () => isSynced(currentWallet),
          );
        } catch (_) {
          refreshFailed = true;
          rethrow;
        } finally {
          try {
            while (true) {
              final pendingGeneration = _pendingNodeSwitchPollGeneration;
              final currentWallet = wallet;
              if (pendingGeneration == null ||
                  currentWallet == null ||
                  pendingGeneration != _syncUpdateGeneration) {
                _pendingNodeSwitchPollGeneration = null;
                break;
              }
              _pendingNodeSwitchPollGeneration = null;
              try {
                await updateSyncStatusFromPolledHeights(
                  currentWallet: currentWallet,
                  expectedGeneration: pendingGeneration,
                  readHeights: () => readHeights(currentWallet),
                  isSynced: () => isSynced(currentWallet),
                );
              } catch (e, s) {
                if (!refreshFailed) rethrow;
                Logging.instance.w(
                  "Pending node switch height check failed: ",
                  error: e,
                  stackTrace: s,
                );
              }
            }
          } finally {
            _isRefreshing = false;
          }
        }
      });
    } finally {
      final pendingRefreshExitGeneration = _pendingRefreshExitGeneration;
      _pendingRefreshExitGeneration = null;
      if (identical(_activeRefreshToken, refreshToken)) {
        _activeRefreshToken = null;
      }
      if (pendingRefreshExitGeneration != null &&
          pendingRefreshExitGeneration == _exitGeneration &&
          wallet != null) {
        unawaited(
          runRefreshWithSyncStatusPoll(
            prepareRefresh: prepareRefresh,
            refreshData: refreshData,
            readHeights: readHeights,
            isSynced: isSynced,
          ),
        );
      }
    }
  }

  Future<void> _refresh({
    bool queueIfBusy = false,
  }) => runRefreshWithSyncStatusPoll(
    queueIfBusy: queueIfBusy,
    prepareRefresh: () async {
      Logging.instance.t(
        "$runtimeType refresh() final node = getCurrentNode();",
      );
      final node = getCurrentNode();

      Logging.instance.i(
        "$runtimeType refresh() await _torNodeMismatchGuard(node)",
      );
      if (await _torNodeMismatchGuard(node)) {
        throw Exception("TOR – clearnet mismatch");
      }

      Logging.instance.t(
        "$runtimeType refresh() it csMonero.startSyncing(wallet!);",
      );
      await csMonero.startSyncing(wallet!);
    },
    refreshData: () async {
      Logging.instance.t("$runtimeType refresh() await updateTransactions();");
      await updateTransactions();
      Logging.instance.t("$runtimeType refresh() await updateBalance();");
      await updateBalance();

      Logging.instance.t(
        "$runtimeType refresh() await checkReceivingAddressForTransactions();",
      );
      if (info.otherData[WalletInfoKeys.reuseAddress] != true) {
        await checkReceivingAddressForTransactions();
      }
    },
    readHeights: csMonero.getSyncHeights,
    isSynced: csMonero.isSynced,
  );

  @override
  Future<void> refresh() => _refresh();

  @override
  Future<void> generateNewReceivingAddress() async {
    try {
      final currentReceiving = await getCurrentReceivingAddress();

      final newReceivingIndex = currentReceiving == null
          ? 0
          : currentReceiving.derivationIndex + 1;

      final newReceivingAddress = await addressFor(index: newReceivingIndex);

      // Add that new receiving address
      await mainDB.putAddress(newReceivingAddress);
      await info.updateReceivingAddress(
        newAddress: newReceivingAddress.value,
        isar: mainDB.isar,
      );
    } catch (e, s) {
      Logging.instance.e(
        "Exception in generateNewAddress(): ",
        error: e,
        stackTrace: s,
      );
    }
  }

  @override
  Future<void> checkReceivingAddressForTransactions() async {
    if (info.otherData[WalletInfoKeys.reuseAddress] == true) {
      try {
        throw Exception();
      } catch (_, s) {
        Logging.instance.e(
          "checkReceivingAddressForTransactions called but reuse address flag set: $s",
          error: e,
          stackTrace: s,
        );
      }
    }

    try {
      int highestIndex = -1;
      final entries = await csMonero.getAllTxs(wallet!, refresh: true);
      for (final element in entries) {
        if (!element.isSpend) {
          final int curAddressIndex = element.addressIndexes.isEmpty
              ? 0
              : element.addressIndexes.reduce(max);
          if (curAddressIndex > highestIndex) {
            highestIndex = curAddressIndex;
          }
        }
      }

      // Check the new receiving index
      final currentReceiving = await getCurrentReceivingAddress();
      final curIndex = currentReceiving?.derivationIndex ?? -1;

      if (highestIndex >= curIndex) {
        // First increment the receiving index
        final newReceivingIndex = curIndex + 1;

        // Use new index to derive a new receiving address
        final newReceivingAddress = await addressFor(index: newReceivingIndex);

        final existing = await mainDB
            .getAddresses(walletId)
            .filter()
            .valueEqualTo(newReceivingAddress.value)
            .findFirst();
        if (existing == null) {
          // Add that new change address
          await mainDB.putAddress(newReceivingAddress);
        } else {
          // we need to update the address
          await mainDB.updateAddress(existing, newReceivingAddress);
        }
        if (info.otherData[WalletInfoKeys.reuseAddress] != true) {
          // keep checking until address with no tx history is set as current
          await checkReceivingAddressForTransactions();
        }
      }
    } on SocketException catch (se, s) {
      Logging.instance.e(
        "SocketException caught in _checkReceivingAddressForTransactions(): $se\n$s",
        error: e,
        stackTrace: s,
      );
      return;
    } catch (e, s) {
      Logging.instance.e(
        "Exception rethrown from _checkReceivingAddressForTransactions(): ",
        error: e,
        stackTrace: s,
      );
      rethrow;
    }
  }

  // TODO: this needs some work. Prio's may need to be changed as well as estimated blocks
  @override
  Future<FeeObject> get fees async => FeeObject(
    numberOfBlocksFast: 10,
    numberOfBlocksAverage: 15,
    numberOfBlocksSlow: 20,
    fast: BigInt.from(csMonero.getTxPriorityHigh()),
    medium: BigInt.from(csMonero.getTxPriorityMedium()),
    slow: BigInt.from(csMonero.getTxPriorityNormal()),
  );

  @override
  Future<void> updateChainHeight() async {
    await info.updateCachedChainHeight(
      newHeight: currentKnownChainHeight,
      isar: mainDB.isar,
    );
  }

  @override
  Future<void> checkChangeAddressForTransactions() async {
    // do nothing
  }

  @override
  Future<void> generateNewChangeAddress() async {
    // do nothing
  }

  @override
  Future<TxData> prepareSend({required TxData txData}) async {
    try {
      final feeRate = txData.feeRateType;
      if (feeRate is FeeRateType) {
        final int feePriority;
        switch (feeRate) {
          case FeeRateType.fast:
            feePriority = csMonero.getTxPriorityHigh();
            break;
          case FeeRateType.average:
            feePriority = csMonero.getTxPriorityMedium();
            break;
          case FeeRateType.slow:
            feePriority = csMonero.getTxPriorityNormal();
            break;
          default:
            throw ArgumentError("Invalid use of custom fee");
        }

        try {
          final bool sweep;

          if (txData.recipients!.length > 1) {
            // Paying several recipients is never a sweep, even when their
            // total is the whole balance, as the fee must still be paid.
            sweep = false;
          } else if (txData.utxos == null) {
            final balance = await availableBalance;
            sweep = txData.amount! == balance;
          } else {
            final totalInputsValue = txData.utxos!
                .map((e) => e.value)
                .fold(BigInt.zero, (p, e) => p + e);
            sweep = txData.amount!.raw == totalInputsValue;
          }

          final List<CsRecipient> outputs = [];
          for (final recipient in txData.recipients!) {
            final output = CsRecipient(recipient.address, recipient.amount.raw);

            outputs.add(output);
          }

          if (outputs.isEmpty) {
            throw Exception("No recipients provided");
          }

          final height = await chainHeight;
          final inputs = txData.utxos?.whereType<StandardInput>().toList();

          return await prepareSendMutex.protect(() async {
            final CsPendingTransaction pendingTransaction;
            if (outputs.length == 1) {
              pendingTransaction = await csMonero.createTx(
                wallet!,
                minConfirms: cryptoCurrency.minConfirms,
                currentHeight: height,
                output: outputs.first,
                sweep: sweep,
                priority: feePriority,
                preferredInputs: inputs,
                accountIndex: 0, // sw only uses account 0 at this time
              );
            } else {
              pendingTransaction = await csMonero.createTxMultiDest(
                wallet!,
                minConfirms: cryptoCurrency.minConfirms,
                currentHeight: height,
                outputs: outputs,
                priority: feePriority,
                preferredInputs: inputs,
                sweep: sweep,
                accountIndex: 0, // sw only uses account 0 at this time
              );
            }

            final realFee = Amount(
              rawValue: pendingTransaction.fee,
              fractionDigits: cryptoCurrency.fractionDigits,
            );

            return txData.copyWith(
              fee: realFee,
              pendingTransaction: pendingTransaction,
              txids: pendingTransaction.txids,
            );
          });
        } catch (e) {
          rethrow;
        }
      } else {
        throw ArgumentError("Invalid fee rate argument provided!");
      }
    } catch (e, s) {
      Logging.instance.i(
        "Exception rethrown from prepare send(): ",
        error: e,
        stackTrace: s,
      );

      if (e.toString().contains("Incorrect unlocked balance")) {
        throw Exception("Insufficient balance!");
      } else {
        throw Exception("Transaction failed with error: $e");
      }
    }
  }

  @override
  Future<TxData> confirmSend({required TxData txData}) async {
    try {
      try {
        await csMonero.commitTx(wallet!, txData.pendingTransaction!);

        Logging.instance.d(
          "transactions ${txData.pendingTransaction!.txids} have been sent",
        );
        return txData.copyWith(txids: txData.pendingTransaction!.txids);
      } catch (e, s) {
        Logging.instance.e(
          "${info.name} ${compatType.name.toLowerCase()} confirmSend: ",
          error: e,
          stackTrace: s,
        );
        rethrow;
      }
    } catch (e, s) {
      Logging.instance.e(
        "Exception rethrown from confirmSend(): ",
        error: e,
        stackTrace: s,
      );
      rethrow;
    }
  }

  @override
  Future<int> getRefreshFromBlockHeight() => wallet == null
      ? throw Exception(
          "Cannot getRefreshFromBlockHeight when wallet is not open",
        )
      : csMonero.getRefreshFromBlockHeight(wallet!);

  @override
  int getTxPriorityNormal() => csMonero.getTxPriorityNormal();

  @override
  Future<void> internalCommitTx(CsPendingTransaction tx) {
    if (wallet == null) {
      throw Exception("Cannot internalCommitTx when wallet is not open");
    }

    return csMonero.commitTx(wallet!, tx);
  }

  @override
  Future<CsPendingTransaction> internalCreateTx({
    required CsRecipient output,
    required int priority,
    required bool sweep,
    List<StandardInput>? preferredInputs,
    required int accountIndex,
    required int minConfirms,
    required int currentHeight,
  }) {
    if (wallet == null) {
      throw Exception("Cannot internalCommitTx when wallet is not open");
    }
    return csMonero.createTx(
      wallet!,
      output: output,
      priority: priority,
      sweep: sweep,
      accountIndex: accountIndex,
      minConfirms: minConfirms,
      currentHeight: currentHeight,
      preferredInputs: preferredInputs,
    );
  }

  @override
  Future<String> internalGetAddress({
    required int accountIndex,
    required int addressIndex,
  }) {
    if (wallet == null) {
      throw Exception("Cannot internalCommitTx when wallet is not open");
    }
    return csMonero.getAddress(
      wallet!,
      accountIndex: accountIndex,
      addressIndex: addressIndex,
    );
  }

  @override
  Future<List<CsOutput>> internalGetOutputs({
    bool refresh = false,
    bool includeSpent = false,
  }) {
    if (wallet == null) {
      throw Exception("Cannot internalCommitTx when wallet is not open");
    }
    return csMonero.getOutputs(
      wallet!,
      refresh: refresh,
      includeSpent: includeSpent,
    );
  }

  @override
  Future<BigInt> internalGetUnlockedBalance({int accountIndex = 0}) {
    if (wallet == null) {
      throw Exception("Cannot internalCommitTx when wallet is not open");
    }
    return csMonero.getUnlockedBalance(wallet!, accountIndex: accountIndex);
  }

  @override
  Future<void> setRefreshFromBlockHeight(int newHeight) async {
    if (wallet == null) {
      throw Exception(
        "Cannot setRefreshFromBlockHeight when wallet is not open",
      );
    }
    await csMonero.setRefreshFromBlockHeight(wallet!, newHeight);
  }

  // ============== Key-based restore ==========================================

  Future<void> _recoverFromKeys(String keysDataJson) async {
    await refreshMutex.protect(() async {
      final data = CryptonoteKeyRestoreData.fromJsonEncodedString(keysDataJson);

      try {
        final height = max(info.restoreHeight, 0);

        await info.updateRestoreHeight(
          newRestoreHeight: height,
          isar: mainDB.isar,
        );

        final String name = walletId;
        final path = await pathForWallet(name: name, type: compatType);

        final password = generatePassword();
        await secureStorageInterface.write(
          key: lib_monero_compat.libMoneroWalletPasswordKey(walletId),
          value: password,
        );

        final wallet = await getRestoredFromKeysWallet(
          path: path,
          password: password,
          address: data.address,
          privateViewKey: data.privateViewKey,
          privateSpendKey: data.privateSpendKey,
          height: height,
        );

        if (this.wallet != null) {
          await _exitNative();
        }
        this.wallet = wallet;

        _setListener();

        final newReceivingAddress =
            await getCurrentReceivingAddress() ??
            Address(
              walletId: walletId,
              derivationIndex: 0,
              derivationPath: null,
              value: await csMonero.getAddress(this.wallet!),
              publicKey: [],
              type: AddressType.cryptonote,
              subType: AddressSubType.receiving,
            );

        await mainDB.updateOrPutAddresses([newReceivingAddress]);
        await info.updateReceivingAddress(
          newAddress: newReceivingAddress.value,
          isar: mainDB.isar,
        );

        await _updateNode(() => _lifecycle.allowsNodeUpdates);
        _setListener();

        await csMonero.rescanBlockchain(this.wallet!);
        await csMonero.startSyncing(this.wallet!);

        await csMonero.startListeners(this.wallet!);
        csMonero.startAutoSaving(this.wallet!);
      } catch (e, s) {
        Logging.instance.e(
          "Exception rethrown from _recoverFromKeys(): ",
          error: e,
          stackTrace: s,
        );
        rethrow;
      }
    });
  }

  // ============== View only ==================================================

  @override
  Future<void> recoverViewOnly() => _lifecycle.replaceNative(_recoverViewOnly);

  Future<void> _recoverViewOnly() async {
    await refreshMutex.protect(() async {
      final data =
          await getViewOnlyWalletData() as CryptonoteViewOnlyWalletData;

      try {
        final height = max(info.restoreHeight, 0);

        await info.updateRestoreHeight(
          newRestoreHeight: height,
          isar: mainDB.isar,
        );

        final String name = walletId;

        final path = await pathForWallet(name: name, type: compatType);

        final password = generatePassword();
        await secureStorageInterface.write(
          key: lib_monero_compat.libMoneroWalletPasswordKey(walletId),
          value: password,
        );

        final wallet = await getRestoredFromViewKeyWallet(
          path: path,
          password: password,
          address: data.address,
          privateViewKey: data.privateViewKey,
          height: height,
        );

        if (this.wallet != null) {
          await _exitNative();
        }
        this.wallet = wallet;

        _setListener();

        final newReceivingAddress =
            await getCurrentReceivingAddress() ??
            Address(
              walletId: walletId,
              derivationIndex: 0,
              derivationPath: null,
              value: await csMonero.getAddress(this.wallet!),
              publicKey: [],
              type: AddressType.cryptonote,
              subType: AddressSubType.receiving,
            );

        await mainDB.updateOrPutAddresses([newReceivingAddress]);
        await info.updateReceivingAddress(
          newAddress: newReceivingAddress.value,
          isar: mainDB.isar,
        );

        await _updateNode(() => _lifecycle.allowsNodeUpdates);
        _setListener();

        await csMonero.rescanBlockchain(this.wallet!);
        await csMonero.startSyncing(this.wallet!);

        // await save();
        await csMonero.startListeners(this.wallet!);
        csMonero.startAutoSaving(this.wallet!);
      } catch (e, s) {
        Logging.instance.e(
          "Exception rethrown from recoverViewOnly(): ",
          error: e,
          stackTrace: s,
        );
        rethrow;
      }
    });
  }

  // ============== Private ====================================================

  StreamSubscription<TorConnectionStatusChangedEvent>? _torStatusListener;
  StreamSubscription<TorPreferenceChangedEvent>? _torPreferenceListener;

  final _torTransitionGate = CryptonoteTorTransitionGate();

  final _lifecycle = CryptonoteWalletLifecycle();

  /// True once the native daemon session was torn down (exit or failed open)
  /// so the next open() reconnects instead of trusting stale settings.
  bool _nativeNeedsReconnect = false;
}
