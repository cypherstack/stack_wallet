import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:compat/compat.dart' as lib_monero_compat;
import 'package:isar_community/isar.dart';
import 'package:meta/meta.dart';
import 'package:mutex/mutex.dart';
import 'package:stack_wallet_backup/generate_password.dart';

import '../../../app_config.dart';
import '../../../db/hive/db.dart';
import '../../../models/input.dart';
import '../../../models/isar/models/blockchain_data/address.dart';
import '../../../models/isar/models/blockchain_data/utxo.dart';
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
import '../../../utilities/logger.dart';
import '../../../utilities/stack_file_system.dart';
import '../../../wl_gen/interfaces/cs_monero_interface.dart';
import '../../../wl_gen/interfaces/cs_salvium_interface.dart'
    show WrappedWallet;
import '../../crypto_currency/intermediate/cryptonote_currency.dart';
import '../../isar/models/wallet_info.dart';
import 'cryptonote_accounts.dart';
import '../wallet.dart';
import '../wallet_mixin_interfaces/accounts_interface.dart';
import '../wallet_mixin_interfaces/multi_address_interface.dart';
import '../wallet_mixin_interfaces/sign_verify_interface.dart';
import '../wallet_mixin_interfaces/view_only_option_interface.dart';
import 'cryptonote_wallet.dart';

abstract class LibMoneroWallet<T extends CryptonoteCurrency>
    extends CryptonoteWallet<T>
    with ViewOnlyOptionInterface<T>, CryptonoteAccounts<T>
    implements MultiAddressInterface<T>, SignVerifyInterface, AccountRecovery {
  @override
  int get isarTransactionVersion => 2;

  @override
  CsAccountApi get accountApi => csMonero;

  LibMoneroWallet(super.currency, this.compatType) {
    _listenForTor();
  }

  void _listenForTor() {
    if (_torStatusListener != null) return;
    final bus = GlobalEventBus.instance;

    // Listen for tor status changes.
    _torStatusListener = bus.on<TorConnectionStatusChangedEvent>().listen((
      event,
    ) async {
      switch (event.newStatus) {
        case TorConnectionStatus.connecting:
          if (!_torConnectingLock.isLocked) {
            await _torConnectingLock.acquire();
          }
          _requireMutex = true;
          break;

        case TorConnectionStatus.connected:
        case TorConnectionStatus.disconnected:
          if (_torConnectingLock.isLocked) {
            _torConnectingLock.release();
          }
          _requireMutex = false;
          break;
      }
    });

    // Listen for tor preference changes.
    _torPreferenceListener = bus.on<TorPreferenceChangedEvent>().listen((
      event,
    ) async {
      await updateNode();
    });
  }

  StreamSubscription<List<UTXO>>? _streamSub;
  void _watchOutputs() {
    _streamSub ??= mainDB.isar.utxos
        .where()
        .walletIdEqualTo(walletId)
        .watch(fireImmediately: true)
        .listen((utxos) async {
          final native = wallet;
          if (native == null) return;
          try {
            await onUTXOsChanged(utxos);
            if (identical(wallet, native)) {
              await updateBalance(shouldUpdateUtxos: false);
            }
          } catch (e, s) {
            Logging.instance.e('Updating outputs', error: e, stackTrace: s);
          }
        });
  }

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

  final estimateFeeMutex = Mutex();

  bool _txRefreshLock = false;
  int _lastCheckedHeight = -1;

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

    final source = accountSession.source;
    final major = requireSpendAccount(source);
    if (address.walletId != walletId ||
        address.derivationIndex < 0 ||
        (await addressFor(
              index: address.derivationIndex,
              account: major,
            )).value !=
            address.value) {
      throw StateError('Address does not belong to the selected account');
    }
    requireSpendAccount(source);
    final signature = await csMonero.signMessage(
      wallet!,
      message: message,
      address: address.value,
    );

    // wallet2 returns an empty string on failure instead of throwing
    requireSpendAccount(source);
    if (signature.isEmpty) {
      throw Exception("Failed to sign message");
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
    _listenForTor();
    _watchOutputs();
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
  Future<void> open() async {
    bool wasNull = false;

    if (wallet == null) {
      wasNull = true;
      // libMoneroWalletT?.close();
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

      await updateNode();
    }

    await refreshAccounts();

    if (wasNull) {
      try {
        _setSyncStatus(lib_monero_compat.ConnectingSyncStatus());
        await csMonero.startSyncing(wallet!);
      } catch (_) {
        _setSyncStatus(lib_monero_compat.FailedSyncStatus());
        // TODO log
      }
    }
    _setListener();
    await csMonero.startListeners(wallet!);
    csMonero.startAutoSaving(wallet!);

    unawaited(_refresh(queueIfBusy: true));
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

  @override
  Future<Address> addressFor({required int index, int account = 0}) async {
    final address = await csMonero.getAddress(
      wallet!,
      accountIndex: account,
      addressIndex: index,
    );

    if (!cryptoCurrency.validateAddress(address)) {
      throw StateError("Invalid Monero receiving address");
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
  Future<CWKeyData?> getKeys() async {
    final oldInfo = getLibMoneroWalletInfo(walletId);
    if (wallet == null || (oldInfo != null && oldInfo.name != walletId)) {
      return null;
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
      return CWKeyData(
        walletId: walletId,
        publicViewKey: "ERROR",
        privateViewKey: "ERROR",
        publicSpendKey: "ERROR",
        privateSpendKey: "ERROR",
      );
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
        // Creation only persists recovery material. Connecting, starting
        // listeners and immediately closing this temporary handle can race
        // wallet2 refresh. The long-lived wallet connects in open().
        try {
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
        } finally {
          await csMonero.close(wallet, save: true);
        }
      } catch (error) {
        Logging.instance.e('Wallet creation failed (${error.runtimeType})');
        rethrow;
      }
    }

    return super.init();
  }

  @override
  Future<void> recoverAccount({required int account, required int address}) =>
      refreshMutex.protect(() async {
        final native = wallet!;
        await discardAccountDraft();
        accountSession.select(null);
        await extendAccountScan(account, address);
        if (!identical(wallet, native)) throw StateError('Wallet closed');
        await csMonero.rescanBlockchain(native);
        await csMonero.startSyncing(native);
      });

  @override
  Future<void> recover({required bool isRescan}) async {
    if (isRescan) {
      accountSession.invalidateDrafts();
      await refreshMutex.protect(() async {
        // Reconcile the refreshed snapshot without dropping local metadata.

        await csMonero.rescanBlockchain(wallet!);
        highestPercentCached = 0;
        await csMonero.startSyncing(wallet!);
        unawaited(save());
      });
      unawaited(refresh());
      return;
    }

    if (isViewOnly) {
      await recoverViewOnly();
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

          if (this.wallet != null) {
            await exit();
          }

          this.wallet = wallet;

          _setListener();

          await refreshAccounts();
        } catch (e, s) {
          Logging.instance.f("", error: e, stackTrace: s);
          rethrow;
        }
        await updateNode();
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
  Future<void> updateNode() async {
    accountSession.invalidateDrafts();
    _syncUpdateGeneration++;
    _pendingNodeSwitchPollGeneration = null;
    _pendingRefreshExitGeneration = null;
    final node = getCurrentNode();

    if (await _torNodeMismatchGuard(node)) {
      throw Exception("TOR – clearnet mismatch");
    }

    final host = node.host.endsWith(".onion")
        ? node.host
        : Uri.parse(node.host).host;
    final ({InternetAddress host, int port})? proxy =
        AppConfig.hasFeature(AppFeature.tor) && prefs.useTor && !node.forceNoTor
        ? TorService.sharedInstance.getProxyInfo()
        : null;

    _setSyncStatus(lib_monero_compat.ConnectingSyncStatus());
    try {
      if (_requireMutex) {
        await _torConnectingLock.protect(() async {
          await csMonero.connect(
            wallet!,
            daemonAddress: "$host:${node.port}",
            daemonUsername: node.loginName,
            daemonPassword: await node.getPassword(secureStorageInterface),
            trusted: node.trusted ?? false,
            useSSL: node.useSSL,
            socksProxyAddress: node.forceNoTor
                ? null
                : proxy == null
                ? null
                : "${proxy.host.address}:${proxy.port}",
          );
        });
      } else {
        await csMonero.connect(
          wallet!,
          daemonAddress: "$host:${node.port}",
          daemonUsername: node.loginName,
          daemonPassword: await node.getPassword(secureStorageInterface),
          trusted: node.trusted ?? false,
          useSSL: node.useSSL,
          socksProxyAddress: node.forceNoTor
              ? null
              : proxy == null
              ? null
              : "${proxy.host.address}:${proxy.port}",
        );
      }
      await csMonero.startSyncing(wallet!);
      await csMonero.startListeners(wallet!);
      csMonero.startAutoSaving(wallet!);

      onNodeConnected();
    } catch (e, s) {
      _setSyncStatus(lib_monero_compat.FailedSyncStatus());
      Logging.instance.e(
        "Exception caught in $runtimeType.updateNode(): ",
        error: e,
        stackTrace: s,
      );
    }

    return;
  }

  @override
  Future<void> exit() async {
    _exitGeneration++;
    _syncUpdateGeneration++;
    _pendingNodeSwitchPollGeneration = null;
    _pendingRefreshExitGeneration = null;
    await discardAccountDraft();
    accountSession.invalidate();
    await _streamSub?.cancel();
    _streamSub = null;
    unawaited(_torStatusListener?.cancel());
    _torStatusListener = null;
    unawaited(_torPreferenceListener?.cancel());
    _torPreferenceListener = null;
    await super.exit();
    Logging.instance.i("exit called on monero $walletId!");
    if (wallet != null) {
      csMonero.stopAutoSaving(wallet!);
      await csMonero.stopListeners(wallet!);
      await csMonero.stopSyncing(wallet!);
      await csMonero.save(wallet!);
    }
    Logging.instance.i("exit call completed monero $walletId!");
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
              accountSession.invalidateDrafts();
              await csMonero.freezeOutput(wallet!, cw.keyImage);
              // changed = true;
            }
          } else {
            if (cw.isFrozen) {
              accountSession.invalidateDrafts();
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
    try {
      final status = syncStatus;
      if (status is lib_monero_compat.SyncingSyncStatus) {
        final window = status.blocksLeft ~/ 10000;
        if (_lastCheckedHeight != -1 && window >= _lastCheckedHeight) return;
        _lastCheckedHeight = window;
      }
      await updateTransactions();
    } finally {
      _txRefreshLock = false;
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
  void setRefreshFromBlockHeight(int newHeight) {
    if (wallet == null) {
      throw Exception("Cannot internalCommitTx when wallet is not open");
    }
    csMonero.setRefreshFromBlockHeight(wallet!, newHeight);
  }

  // ============== View only ==================================================

  @override
  Future<void> recoverViewOnly() async {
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
          await exit();
        }
        this.wallet = wallet;

        _setListener();

        await refreshAccounts();

        await updateNode();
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

  final Mutex _torConnectingLock = Mutex();
  bool _requireMutex = false;
}
