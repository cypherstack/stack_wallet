import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:compat/compat.dart' as lib_monero_compat;
import 'package:isar_community/isar.dart';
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
import '../../../wl_gen/interfaces/cs_monero_interface.dart'
    show
        CsAccountApi,
        CsWalletListener,
        CsOutput,
        CsRecipient,
        CsPendingTransaction;
import '../../../wl_gen/interfaces/cs_salvium_interface.dart'
    show WrappedWallet;
import '../../../wl_gen/interfaces/cs_wownero_interface.dart';
import '../../crypto_currency/intermediate/cryptonote_currency.dart';
import '../../isar/models/wallet_info.dart';
import '../wallet.dart';
import '../wallet_mixin_interfaces/accounts_interface.dart';
import '../wallet_mixin_interfaces/multi_address_interface.dart';
import '../wallet_mixin_interfaces/view_only_option_interface.dart';
import 'cryptonote_accounts.dart';
import 'cryptonote_wallet.dart';

abstract class LibWowneroWallet<T extends CryptonoteCurrency>
    extends CryptonoteWallet<T>
    with ViewOnlyOptionInterface<T>, CryptonoteAccounts<T>
    implements MultiAddressInterface<T>, AccountRecovery {
  @override
  int get isarTransactionVersion => 2;

  @override
  CsAccountApi get accountApi => csWownero;

  LibWowneroWallet(super.currency, this.compatType) {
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
  void _setSyncStatus(lib_monero_compat.SyncStatus status) {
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

  void invalidSeedLengthCheck(int length);

  bool walletExists(String path);

  @override
  Future<String> getTxKeyFor({required String txid}) async {
    if (wallet == null) {
      throw Exception("Cannot get tx key in uninitialized LibWowneroWallet");
    }
    return csWownero.getTxKey(wallet!, txid);
  }

  void _setListener() {
    if (wallet != null && !csWownero.hasListeners(wallet!)) {
      csWownero.addListener(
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
    _listenForTor();
    _watchOutputs();
    bool wasNull = false;

    if (wallet == null) {
      wasNull = true;
      // LibWowneroWalletT?.close();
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
        csWownero.startSyncing(wallet!);
      } catch (_) {
        _setSyncStatus(lib_monero_compat.FailedSyncStatus());
        // TODO log
      }
    }
    _setListener();
    csWownero.startListeners(wallet!);
    csWownero.startAutoSaving(wallet!);

    unawaited(refresh());
  }

  @Deprecated("Only used in the case of older wallets")
  lib_monero_compat.WalletInfo? getLibWowneroWalletInfo(String walletId) {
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
    await csWownero.save(wallet!);
  }

  @override
  Address addressFor({required int index, int account = 0}) {
    final address = csWownero.getAddress(
      wallet!,
      accountIndex: account,
      addressIndex: index,
    );

    if (!cryptoCurrency.validateAddress(address)) {
      throw StateError('Invalid Wownero receiving address');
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
    final oldInfo = getLibWowneroWalletInfo(walletId);
    if (wallet == null || (oldInfo != null && oldInfo.name != walletId)) {
      return null;
    }
    try {
      return CWKeyData(
        walletId: walletId,
        publicViewKey: csWownero.getPublicViewKey(wallet!),
        privateViewKey: csWownero.getPrivateViewKey(wallet!),
        publicSpendKey: csWownero.getPublicSpendKey(wallet!),
        privateSpendKey: csWownero.getPrivateSpendKey(wallet!),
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
      csWownero.getAddress(wallet!),
      csWownero.getPrivateViewKey(wallet!),
    );
  }

  @override
  Future<void> init({bool? isRestore, int? wordCount}) async {
    final path = await pathForWallet(name: walletId, type: compatType);
    if (!(walletExists(path)) && isRestore != true) {
      if (wordCount == null) {
        throw Exception("Missing word count for new xmr/wow wallet!");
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
            newRestoreHeight: csWownero.getRefreshFromBlockHeight(wallet),
            isar: mainDB.isar,
          );

          // special case for xmr/wow. Normally mnemonic + passphrase is saved
          // before wallet.init() is called
          await secureStorageInterface.write(
            key: Wallet.mnemonicKey(walletId: walletId),
            value: csWownero.getSeed(wallet),
          );
          await secureStorageInterface.write(
            key: Wallet.mnemonicPassphraseKey(walletId: walletId),
            value: "",
          );
        } finally {
          await csWownero.close(wallet, save: true);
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
        await csWownero.rescanBlockchain(native);
        csWownero.startSyncing(native);
      });

  @override
  Future<void> recover({required bool isRescan}) async {
    if (isRescan) {
      accountSession.invalidateDrafts();
      await refreshMutex.protect(() async {
        // Reconcile the refreshed snapshot without dropping local metadata.

        highestPercentCached = 0;
        await csWownero.rescanBlockchain(wallet!);
        csWownero.startSyncing(wallet!);
        // unawaited(save());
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

        // LibWowneroWallet?.setRecoveringFromSeed(isRecovery: true);
        await csWownero.rescanBlockchain(wallet!);
        csWownero.startSyncing(wallet!);

        // await save();
        csWownero.startListeners(wallet!);
        csWownero.startAutoSaving(wallet!);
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
      return csWownero.isConnectedToDaemon(wallet!);
    } else {
      return Future.value(false);
    }
  }

  @override
  Future<void> updateNode() async {
    accountSession.invalidateDrafts();
    final node = getCurrentNode();

    if (_torNodeMismatchGuard(node)) {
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
          await csWownero.connect(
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
        await csWownero.connect(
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
      csWownero.startSyncing(wallet!);
      csWownero.startListeners(wallet!);
      csWownero.startAutoSaving(wallet!);

      _setSyncStatus(lib_monero_compat.ConnectedSyncStatus());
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
    await discardAccountDraft();
    accountSession.invalidate();
    await _streamSub?.cancel();
    _streamSub = null;
    unawaited(_torStatusListener?.cancel());
    _torStatusListener = null;
    unawaited(_torPreferenceListener?.cancel());
    _torPreferenceListener = null;
    await super.exit();
    Logging.instance.i("exit called on $wallet!");
    if (wallet != null) {
      csWownero.stopAutoSaving(wallet!);
      csWownero.stopListeners(wallet!);
      csWownero.stopSyncing(wallet!);
      await csWownero.save(wallet!);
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
    if (nodeHeight > 0 && syncHeight >= 0) {
      currentKnownChainHeight = nodeHeight;
      updateChainHeight();
      final blocksLeft = nodeHeight - syncHeight;
      final lib_monero_compat.SyncStatus status;
      if (blocksLeft < 100) {
        status = lib_monero_compat.SyncedSyncStatus();

        // if (!_hasSyncAfterStartup) {
        //   _hasSyncAfterStartup = true;
        //   await save();
        // }
        //
        // if (walletInfo.isRecovery!) {
        //   await setAsRecovered();
        // }
      } else {
        final percent = syncHeight / currentKnownChainHeight;

        status = lib_monero_compat.SyncingSyncStatus(
          blocksLeft,
          percent,
          currentKnownChainHeight,
        );
      }

      _setSyncStatus(status);
      _refreshTxDataHelper();
    }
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
        "occurs while not in a monero/wownero wallet this warning can be "
        "ignored.",
      );
      return;
    }

    await _utxosUpdateLock.protect(() async {
      final cwUtxos = await csWownero.getOutputs(wallet!, refresh: true);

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
              await csWownero.freezeOutput(wallet!, cw.keyImage);
              // changed = true;
            }
          } else {
            if (cw.isFrozen) {
              accountSession.invalidateDrafts();
              await csWownero.thawOutput(wallet!, cw.keyImage);
              // changed = true;
            }
          }
        }
      }

      // if (changed) {
      //   await LibWowneroWallet?.updateUTXOs();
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

        // ensure at least 1 to prevent math errors
        final int height = max(1, _syncStatus.height);

        final nodeHeight = height + blocksLeft;
        currentKnownChainHeight = nodeHeight;

        // final percent = height / nodeHeight;
        final percent = _syncStatus.ptc;

        final highest = max(highestPercentCached, percent);

        final unchanged = highest == highestPercentCached;
        if (unchanged) {
          return;
        }

        // update cached
        if (highestPercentCached < percent) {
          highestPercentCached = percent;
        }

        GlobalEventBus.instance.fire(
          RefreshPercentChangedEvent(highest, walletId),
        );
        GlobalEventBus.instance.fire(
          BlocksRemainingEvent(blocksLeft, walletId),
        );
      } else if (_syncStatus is lib_monero_compat.SyncedSyncStatus) {
        status = WalletSyncStatus.synced;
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

  bool _torNodeMismatchGuard(NodeModel node) {
    _canPing = true; // Reset.

    final bool mismatch =
        (prefs.useTor && node.clearnetEnabled && !node.torEnabled) ||
        (!prefs.useTor && !node.clearnetEnabled && node.torEnabled);

    if (mismatch) {
      _canPing = false;
      if (wallet != null) {
        csWownero.stopAutoSaving(wallet!);
        csWownero.stopListeners(wallet!);
        csWownero.stopSyncing(wallet!);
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
  Future<void> refresh() async {
    // Awaiting this lock could be dangerous.
    // Since refresh is periodic (generally)
    if (refreshMutex.isLocked) {
      return;
    }

    final node = getCurrentNode();

    if (_torNodeMismatchGuard(node)) {
      throw Exception("TOR – clearnet mismatch");
    }

    // this acquire should be almost instant due to above check.
    // Slight possibility of race but should be irrelevant
    await refreshMutex.protect(() async {
      csWownero.startSyncing(wallet!);
      _setSyncStatus(lib_monero_compat.StartingSyncStatus());

      await updateTransactions();
      await updateBalance();

      if (info.otherData[WalletInfoKeys.reuseAddress] != true) {
        await checkReceivingAddressForTransactions();
      }
    });

    final synced = wallet != null && await csWownero.isSynced(wallet!);

    if (synced) {
      _setSyncStatus(lib_monero_compat.SyncedSyncStatus());
    }
  }

  @override
  Future<FeeObject> get fees async => FeeObject(
    numberOfBlocksFast: 10,
    numberOfBlocksAverage: 15,
    numberOfBlocksSlow: 20,
    fast: BigInt.from(csWownero.getTxPriorityHigh()),
    medium: BigInt.from(csWownero.getTxPriorityMedium()),
    slow: BigInt.from(csWownero.getTxPriorityNormal()),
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
  Future<int> getRefreshFromBlockHeight() async => wallet == null
      ? throw Exception(
          "Cannot getRefreshFromBlockHeight when wallet is not open",
        )
      : csWownero.getRefreshFromBlockHeight(wallet!);

  @override
  int getTxPriorityNormal() => csWownero.getTxPriorityNormal();

  @override
  Future<void> internalCommitTx(CsPendingTransaction tx) {
    if (wallet == null) {
      throw Exception("Cannot internalCommitTx when wallet is not open");
    }

    return csWownero.commitTx(wallet!, tx);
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
    return csWownero.createTx(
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
  }) async {
    if (wallet == null) {
      throw Exception("Cannot internalCommitTx when wallet is not open");
    }
    return csWownero.getAddress(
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
    return csWownero.getOutputs(
      wallet!,
      refresh: refresh,
      includeSpent: includeSpent,
    );
  }

  @override
  Future<BigInt> internalGetUnlockedBalance({int accountIndex = 0}) async {
    if (wallet == null) {
      throw Exception("Cannot internalCommitTx when wallet is not open");
    }
    return csWownero.getUnlockedBalance(wallet!, accountIndex: accountIndex)!;
  }

  @override
  void setRefreshFromBlockHeight(int newHeight) {
    if (wallet == null) {
      throw Exception("Cannot internalCommitTx when wallet is not open");
    }
    csWownero.setRefreshFromBlockHeight(wallet!, newHeight);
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

        if (this.wallet == null) {
          await exit();
        }
        this.wallet = wallet;

        _setListener();

        await refreshAccounts();

        await updateNode();
        _setListener();

        unawaited(csWownero.rescanBlockchain(this.wallet!));
        csWownero.startSyncing(this.wallet!);

        // await save();
        csWownero.startListeners(this.wallet!);
        csWownero.startAutoSaving(this.wallet!);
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
