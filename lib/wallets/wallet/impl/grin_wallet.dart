import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:event_bus/event_bus.dart';
import 'package:grin_native/grin_native.dart';
import 'package:isar_community/isar.dart';
import 'package:meta/meta.dart';
import 'package:mutex/mutex.dart';
import 'package:path/path.dart' as p;
import 'package:stack_wallet_backup/generate_password.dart';

import '../../../app_config.dart';
import '../../../exceptions/wallet/node_tor_mismatch_config_exception.dart';
import '../../../models/balance.dart';
import '../../../models/isar/models/blockchain_data/address.dart';
import '../../../models/isar/models/blockchain_data/transaction.dart';
import '../../../models/isar/models/blockchain_data/v2/transaction_v2.dart';
import '../../../models/node_model.dart';
import '../../../models/paymint/fee_object_model.dart';
import '../../../services/event_bus/events/global/blocks_remaining_event.dart';
import '../../../services/event_bus/events/global/node_connection_status_changed_event.dart';
import '../../../services/event_bus/events/global/refresh_percent_changed_event.dart';
import '../../../services/event_bus/events/global/tor_connection_status_changed_event.dart';
import '../../../services/event_bus/events/global/tor_status_changed_event.dart';
import '../../../services/event_bus/events/global/wallet_sync_status_changed_event.dart';
import '../../../services/event_bus/global_event_bus.dart';
import '../../../services/tor_service.dart';
import '../../../utilities/amount/amount.dart';
import '../../../utilities/enums/slatepack_method.dart';
import '../../../utilities/flutter_secure_storage_interface.dart';
import '../../../utilities/logger.dart';
import '../../../utilities/owner_only_directory.dart';
import '../../../utilities/stack_file_system.dart';
import '../../../utilities/tor_plain_net_option_enum.dart';
import '../../../wl_gen/interfaces/libgrin_interface.dart';
import '../../crypto_currency/crypto_currency.dart';
import '../../models/tx_data.dart';
import '../intermediate/bip39_wallet.dart';
import '../supporting/grin/grin_errors.dart';
import '../supporting/grin/grin_node_url.dart';
import '../supporting/grin/grin_transport.dart';
import '../supporting/grin/grin_tx_mapping.dart';
import '../supporting/grin_wallet_info_extension.dart';
import '../wallet_mixin_interfaces/slatepack_interface.dart';

/// The Stack balance for a Grin balance and the wallet's transaction log.
///
/// libwallet leaves locked outputs out of its total, so they are not
/// counted here either. Its amount awaiting finalization is every output of
/// an unconfirmed transaction: the change of the wallet's own sends, but
/// also what an S2 it answered or an invoice it issued would pay it, which
/// only arrives if the other wallet finalizes. Only the change, and both
/// halves of a send to itself, count as pending.
Balance grinBalanceToStack(
  GrinBalance balance,
  int fractionDigits, {
  required List<GrinTxLogEntry> entries,
}) {
  Amount amount(BigInt raw) =>
      Amount(rawValue: raw, fractionDigits: fractionDigits);
  final unconfirmed = entries.where((e) => !e.confirmed).toList();
  final sentSlates = {
    for (final e in unconfirmed)
      if (e.type == GrinTxType.txSent && e.slateId != null) e.slateId,
  };
  var own = BigInt.zero;
  for (final e in unconfirmed) {
    final isOwn =
        e.type == GrinTxType.txSent ||
        (e.type == GrinTxType.txReceived && sentSlates.contains(e.slateId));
    if (isOwn) own += e.amountCredited;
  }
  final ownUnfinalized = own < balance.amountAwaitingFinalization
      ? own
      : balance.amountAwaitingFinalization;
  final pending =
      balance.amountAwaitingConfirmation +
      balance.amountImmature +
      ownUnfinalized;
  return Balance(
    total: amount(balance.amountCurrentlySpendable + pending),
    spendable: amount(balance.amountCurrentlySpendable),
    blockedTotal: amount(BigInt.zero),
    pendingSpendable: amount(pending),
  );
}

typedef _AppliedNetwork = ({
  String nodeUrl,
  String? apiSecret,
  GrinTransport transport,
});

class GrinWallet extends Bip39Wallet<Grin> {
  GrinWallet(
    CryptoCurrencyNetwork network, {
    GrinWalletBackend? backend,
    TorService? torService,
    EventBus? eventBus,
  }) : _backendOverride = backend,
       _torServiceOverride = torService,
       _eventBusOverride = eventBus,
       super(Grin(network, addressBackend: backend));

  // ========== Static =========================================================

  /// The live instance for each wallet id, registered or not. A restore or a
  /// new wallet is not in [Wallets] yet, and delete must still reach it.
  static final Map<String, GrinWallet> _owners = {};

  /// Serializes open, create, close and delete per wallet id.
  static final Map<String, Mutex> _dirLocks = {};
  static Mutex _dirLock(String walletId) =>
      _dirLocks.putIfAbsent(walletId, Mutex.new);

  /// Secure storage key of the generated seed file password.
  static String passwordKey(String walletId) =>
      "${walletId}_grinWalletPassword";

  /// Blocks until an unfinished send or invoice payment expires, about a day.
  static const int slatepackTtlBlocks = 1440;

  /// How long a node call waits for Tor to finish connecting.
  @visibleForTesting
  static Duration torConnectWait = const Duration(seconds: 60);

  static void _checkWalletId(String walletId) {
    if (walletId.isEmpty ||
        walletId.contains("/") ||
        walletId.contains(r"\") ||
        walletId.contains("..")) {
      throw GrinWalletException("Invalid wallet id.");
    }
  }

  /// The absolute directory of [walletId]'s Grin wallet. Nothing is created.
  static Future<String> walletDirPath(String walletId) async {
    _checkWalletId(walletId);
    final root = await StackFileSystem.applicationGrinDirectoryPath();
    final dir = p.normalize(p.join(root, walletId));
    if (!p.isAbsolute(dir)) {
      throw GrinWalletException("The Grin wallet directory is not absolute.");
    }
    return dir;
  }

  /// Deletes the native wallet of [walletId] and its password.
  ///
  /// Closes the live instance first, registered or not. Returns false when
  /// the library reports the directory busy; nothing is deleted then and the
  /// caller should try again later.
  static Future<bool> deleteWalletFiles({
    required String walletId,
    required SecureStorageInterface secureStore,
    GrinWalletBackend? backend,
  }) {
    return _dirLock(walletId).protect(() async {
      final owner = _owners[walletId];
      if (owner != null) {
        owner.shouldAutoSync = false;
        await owner._closeUnlocked();
      }

      final dir = await walletDirPath(walletId);
      if (await Directory(dir).exists()) {
        final lib = backend ?? owner?.backend ?? libGrin.backend;
        try {
          await lib.delete(walletDir: dir);
        } on GrinWalletBusyException {
          Logging.instance.w("Grin delete of $walletId deferred: busy");
          return false;
        } catch (e) {
          throw _failStatic("delete", e);
        }
        try {
          // Only an empty directory goes; never recursive.
          await Directory(dir).delete();
        } on FileSystemException {
          Logging.instance.w("Grin wallet directory of $walletId not empty");
        }
      }

      await secureStore.delete(key: passwordKey(walletId));
      return true;
    });
  }

  /// Retries the native part of deletes that were busy. [walletIds] are the
  /// ids deleted in earlier runs; returns the ones still not deleted.
  static Future<List<String>> retryDeferredDeletes({
    required Iterable<String> walletIds,
    required SecureStorageInterface secureStore,
    GrinWalletBackend? backend,
  }) async {
    final remaining = <String>[];
    for (final walletId in walletIds) {
      try {
        await walletDirPath(walletId);
      } catch (_) {
        continue;
      }
      try {
        // Also when the directory is already gone: the password may not be.
        final deleted = await deleteWalletFiles(
          walletId: walletId,
          secureStore: secureStore,
          backend: backend,
        );
        if (!deleted) remaining.add(walletId);
      } catch (e) {
        Logging.instance.w(
          "Grin deferred delete of $walletId failed: ${describeGrinError(e)}",
        );
        remaining.add(walletId);
      }
    }
    return remaining;
  }

  static Exception _failStatic(String operation, Object error) {
    Logging.instance.w("Grin $operation failed: ${describeGrinError(error)}");
    return sanitizeGrinError(error);
  }

  // ========== Fields =========================================================

  final GrinWalletBackend? _backendOverride;
  final TorService? _torServiceOverride;
  final EventBus? _eventBusOverride;

  GrinWalletBackend get backend => _backendOverride ?? libGrin.backend;
  EventBus get _bus => _eventBusOverride ?? GlobalEventBus.instance;
  TorService get _tor => _torServiceOverride ?? TorService.sharedInstance;

  GrinWalletApi? _api;
  Future<void>? _initializing;
  Future<void>? _closing;
  Future<void>? _scanJob;

  /// Completed by [_stopScanJob]. A job that has not handed its scan to the
  /// library yet ends without starting it, and stops waiting for Tor.
  Completer<void> _scanStop = Completer<void>();
  bool _exited = false;

  /// The scan job is inside the library's scan, where a cancel reaches it.
  bool _scanInLibrary = false;

  /// A transport change cancelled a running scan, or a scan could not
  /// start because the network was blocked. It is started again once the
  /// library has a usable transport, whether or not this wallet syncs on
  /// its own: a restore or rescan that was asked for keeps going.
  bool _resumeScan = false;

  /// Starts the pending scan again after one failed, as when the node timed
  /// out, whether or not this wallet syncs on its own.
  Timer? _scanRetry;
  int _scanFailures = 0;

  /// How long after [failures] failed scans in a row the next one starts.
  @visibleForTesting
  static Duration Function(int failures) scanRetryDelay = (failures) =>
      Duration(seconds: math.min(30 * (1 << math.min(failures - 1, 5)), 600));

  /// Completed when the pending restore or rescan has scanned to the tip,
  /// or with an error when it stopped short. Made by [waitForRecovery].
  Completer<void>? _recovery;

  _AppliedNetwork? _applied;
  final _transportMutex = Mutex();
  Completer<void>? _torConnecting;
  StreamSubscription<TorConnectionStatusChangedEvent>? _torStatusSub;
  StreamSubscription<TorPreferenceChangedEvent>? _torPrefSub;

  /// The last node refresh could not reach the node.
  bool _offline = false;

  /// Why the last open failed, until an open succeeds.
  Object? _openError;

  /// Armored Slatepacks by txid from the last history read.
  Map<String, String> _slatepacks = const {};

  double highestPercent = 0;

  /// Whether the Tor feature is compiled in.
  @visibleForTesting
  bool get torFeatureEnabled => AppConfig.hasFeature(AppFeature.tor);

  /// Whether a native wallet is open.
  bool get isOpen => _api != null;

  bool get _scanPending => info.grinData?.pendingScanFrom != null;

  /// Whether a scan has to finish before node refreshes, fee estimates,
  /// cancels and sends.
  bool get isScanPending => _scanPending;

  // ========== Lifecycle ======================================================

  @override
  int get isarTransactionVersion => 2;

  @override
  FilterOperation? get changeAddressFilterOperation =>
      FilterGroup.and(standardChangeAddressFilters);

  @override
  FilterOperation? get receivingAddressFilterOperation =>
      FilterGroup.and(standardReceivingAddressFilters);

  /// Opens the native wallet, creating it the first time.
  ///
  /// Safe to call again on the same instance. Startup calls it for every
  /// wallet, so it never starts a scan. With [isRestore] nothing is opened:
  /// [recover] creates the wallet. The scan the restore owes is recorded
  /// first, so a start after an interrupted restore does not take the
  /// wallet for a new one.
  @override
  Future<void> init({bool? isRestore}) async {
    final closing = _closing;
    if (closing != null) await closing;

    if (isRestore == true) {
      if (info.grinData == null) await _recordRestoreOwed();
    } else {
      final pending = _initializing;
      if (pending != null) {
        await pending;
      } else if (_api == null) {
        final opening = _open();
        _initializing = opening;
        try {
          await opening;
          _openError = null;
        } catch (e) {
          _openError = e;
          rethrow;
        } finally {
          if (identical(_initializing, opening)) _initializing = null;
        }
      }
    }

    await super.init();
  }

  Future<void> _open() {
    return _dirLock(walletId).protect(() async {
      if (_api != null) return;
      _claimOwnership();
      try {
        final dir = await _ensureWalletDir();
        final existing = info.grinData;
        final stored = await secureStorageInterface.read(
          key: passwordKey(walletId),
        );

        GrinWalletApi api;
        if (stored != null) {
          try {
            api = await backend.open(
              config: _buildConfig(dir),
              password: stored,
            );
          } on GrinWalletNotFoundException {
            if (existing == null) {
              api = await _createNew(dir, stored);
            } else if (existing.pendingScanFrom != null) {
              // A restore or rescan stopped before the wallet was created.
              // The scan it still owes rebuilds everything.
              api = await _recreate(dir);
            } else {
              throw GrinWalletException(
                "The Grin wallet files are missing. Restore this wallet from "
                "its recovery phrase.",
              );
            }
          }
        } else if (existing?.pendingScanFrom != null) {
          // A restore stopped before it wrote the password, so before the
          // wallet was created. The scan it owes rebuilds everything.
          api = await _recreate(dir);
        } else {
          if (existing != null) {
            throw GrinWalletException(
              "The Grin wallet password is missing. Restore this wallet from "
              "its recovery phrase.",
            );
          }
          final password = generatePassword();
          await secureStorageInterface.write(
            key: passwordKey(walletId),
            value: password,
          );
          api = await _createNew(dir, password);
        }
        _api = api;
      } catch (e) {
        await _releaseOwnership();
        throw _fail("open", e);
      }
    });
  }

  /// A wallet Stack just made: its first refresh must not scan from genesis.
  Future<GrinWalletApi> _createNew(String dir, String password) async {
    final api = await _createClearingLeftovers(
      dir: dir,
      mnemonic: await getMnemonic(),
      password: password,
      isNewWallet: true,
    );
    // A couple of days back, so a backup restored later cannot miss funds.
    final creationHeight = cryptoCurrency.heightFromDate(
      DateTime.now().subtract(const Duration(days: 2)),
    );
    await info.updateGrinData(
      grinData: GrinWalletData(creationHeight: creationHeight),
      isar: mainDB.isar,
    );
    await info.updateRestoreHeight(
      newRestoreHeight: creationHeight,
      isar: mainDB.isar,
    );
    return api;
  }

  void _claimOwnership() {
    final owner = _owners[walletId];
    if (owner != null && !identical(owner, this) && owner._isLive) {
      throw GrinWalletException(
        "This Grin wallet is already open. Close it and try again.",
      );
    }
    _owners[walletId] = this;
    _exited = false;
    _subscribeTor();
  }

  bool get _isLive => _api != null || _scanJob != null;

  Future<void> _releaseOwnership() async {
    if (identical(_owners[walletId], this)) _owners.remove(walletId);
    await _cancelTorSubscriptions();
  }

  Future<String> _ensureWalletDir() async {
    await StackFileSystem.applicationGrinDirectory();
    final dir = await walletDirPath(walletId);
    final link = await FileSystemEntity.isLink(dir);
    if (link) {
      throw GrinWalletException("The Grin wallet directory is a link.");
    }
    await createOwnerOnlyDirectory(dir);
    return dir;
  }

  GrinWalletConfig _buildConfig(String dir) {
    if (!p.isAbsolute(dir)) {
      throw GrinWalletException("The Grin wallet directory is not absolute.");
    }
    final network = _resolveNetwork();
    _applied = network;
    final transport = network.transport;
    return GrinWalletConfig(
      walletDir: dir,
      network: cryptoCurrency.grinNetwork,
      nodeUrl: network.nodeUrl,
      nodeApiSecret: network.apiSecret,
      socksProxy: transport is GrinProxy ? transport.address : null,
      networkEnabled: transport is GrinDirect || transport is GrinProxy,
    );
  }

  /// Closes the native wallet. A later [init] opens it again; nothing else
  /// does.
  @override
  Future<void> exit() async {
    final closing = _closing ??= _dirLock(walletId).protect(_closeUnlocked);
    try {
      await closing;
    } finally {
      if (identical(_closing, closing)) _closing = null;
    }
    await super.exit();
  }

  Future<void> _closeUnlocked() async {
    _exited = true;
    _scanRetry?.cancel();
    _scanRetry = null;
    final api = _api;
    // A scan may be waiting for Tor rather than inside the native library.
    // Wake it before joining the job so close is never held by that timeout.
    _releaseTorWaiters();
    // A cancelled scan still saves its resume height. Join that work before
    // exit returns, otherwise wallet teardown can close Isar while the scan
    // job is still writing to it.
    if (_scanJob != null) {
      await _stopScanJob();
    } else {
      // Also stop a native scan that was not started by this instance.
      try {
        api?.cancelScan();
      } catch (e) {
        Logging.instance.w(
          "Grin scan cancellation failed: ${describeGrinError(e)}",
        );
      }
    }
    _endRecovery(GrinWalletException("The Grin wallet was closed."));
    await _releaseOwnership();
    _api = null;
    _applied = null;
    _slatepacks = const {};
    if (api == null) return;
    try {
      await api.close();
    } catch (e) {
      Logging.instance.w("Grin close failed: ${describeGrinError(e)}");
      // An open handle keeps the directory busy until the app restarts, so
      // try once more.
      try {
        await api.close();
      } catch (e) {
        Logging.instance.w("Grin close failed again: ${describeGrinError(e)}");
      }
    }
  }

  // ========== Recovery and scanning ==========================================

  @override
  Future<void> recover({required bool isRescan}) async {
    try {
      if (isRescan) {
        await _rescan();
      } else {
        await _restore();
      }
    } catch (e) {
      throw _fail(isRescan ? "rescan" : "restore", e);
    }
    // Closed part way, as when a restore is cancelled while the native
    // wallet is created: its files are being deleted.
    if (_exited) {
      throw GrinWalletException(
        "The ${isRescan ? "rescan" : "restore"} was cancelled.",
      );
    }
    unawaited(_runScanJob());
  }

  /// Waits until the restore or rescan [recover] started has scanned to the
  /// chain tip. A scan that a transport change interrupts is resumed and
  /// waited for. Throws when it stops short (closed, failed, or the network
  /// is blocked): the wallet keeps its resume height, and a later refresh
  /// or rescan carries on from there.
  Future<void> waitForRecovery() {
    if (!_scanPending) return Future<void>.value();
    if (_api == null || _exited) {
      return Future<void>.error(
        GrinWalletException("The Grin wallet is not open."),
      );
    }
    final recovery = _recovery ??= Completer<void>();
    // A job that already ended, for example on a blocked network, is
    // tried once more; it ends this wait if it stops short again.
    if (_scanJob == null) unawaited(_runScanJob());
    return recovery.future;
  }

  void _endRecovery([Object? error]) {
    final recovery = _recovery;
    if (recovery == null || recovery.isCompleted) return;
    _recovery = null;
    if (error == null) {
      recovery.complete();
    } else {
      recovery.completeError(error);
    }
  }

  /// A new wallet id from a mnemonic: create, then scan from the restore
  /// height.
  Future<void> _restore() async {
    await refreshMutex.protect(() async {
      await _dirLock(walletId).protect(() async {
        if (_api != null) {
          throw GrinWalletException("This Grin wallet is already open.");
        }
        _claimOwnership();
        try {
          final dir = await _ensureWalletDir();
          await _recordRestoreOwed();
          _api = await _createFromMnemonic(dir);
        } catch (e) {
          await _releaseOwnership();
          rethrow;
        }
      });
      await _storeAddress();
      highestPercent = 0;
    });
  }

  /// Saved before the wallet exists. If anything from here on is
  /// interrupted, the next start still knows a scan is owed; a wallet
  /// created without that would be taken for a new one, or scanned from the
  /// first block by its first refresh.
  Future<void> _recordRestoreOwed() {
    final height = info.restoreHeight;
    return info.updateGrinData(
      grinData: GrinWalletData(creationHeight: height, pendingScanFrom: height),
      isar: mainDB.isar,
    );
  }

  /// Keeps the history and scans again from the restore height. Creates the
  /// wallet from the mnemonic first if its files are missing.
  Future<void> _rescan() async {
    // Nothing else starts a scan from the old resume height meanwhile, such
    // as the resume after a transport change; it would hold the refresh
    // lock for its whole scan before this one could mark its start.
    _rescansWaiting++;
    try {
      _scanRetry?.cancel();
      _scanRetry = null;
      await _stopScanJob();
      await _rescanUnlocked();
    } finally {
      _rescansWaiting--;
    }
  }

  int _rescansWaiting = 0;

  Future<void> _rescanUnlocked() async {
    await refreshMutex.protect(() async {
      // First, so a rescan that fails or is interrupted below is still owed.
      await _markScanFromRestoreHeight();
      if (_api == null) {
        final closing = _closing;
        if (closing != null) await closing;
        await _dirLock(walletId).protect(() async {
          if (_api != null) return;
          _claimOwnership();
          try {
            final dir = await _ensureWalletDir();
            final stored = await secureStorageInterface.read(
              key: passwordKey(walletId),
            );
            if (stored != null) {
              try {
                _api = await backend.open(
                  config: _buildConfig(dir),
                  password: stored,
                );
                return;
              } on GrinWalletNotFoundException {
                // Rebuilt from the mnemonic below.
              }
            }
            _api = await _recreate(dir);
          } catch (e) {
            await _releaseOwnership();
            rethrow;
          }
        });
        await _storeAddress();
      }
      highestPercent = 0;
    });
  }

  /// Cancels the running scan job, if any, and waits for it to end.
  ///
  /// The library can only cancel a scan it has been given. A job that is
  /// still waiting for its turn or for the network has not called it yet,
  /// so the request is also kept for the job to see.
  Future<void> _stopScanJob() async {
    final running = _scanJob;
    if (running == null) return;
    if (!_scanStop.isCompleted) _scanStop.complete();
    _api?.cancelScan();
    await running;
  }

  Future<void> _markScanFromRestoreHeight() async {
    final height = info.restoreHeight;
    await info.updateGrinData(
      grinData: (info.grinData ?? GrinWalletData(creationHeight: height))
          .withPendingScanFrom(height),
      isar: mainDB.isar,
    );
  }

  /// Builds the native wallet again from the mnemonic when its files are
  /// gone. The new wallet numbers its log from zero, so the stored history,
  /// which refers to the old log, is dropped; the scan from the restore
  /// height finds the funds again.
  Future<GrinWalletApi> _recreate(String dir) async {
    await _markScanFromRestoreHeight();
    final api = await _createFromMnemonic(dir);
    _slatepacks = const {};
    await mainDB.isar.writeTxn(() async {
      await mainDB.isar.transactionV2s
          .where()
          .walletIdEqualTo(walletId)
          .deleteAll();
    });
    return api;
  }

  /// Writes the password (reusing a stored one), then creates the wallet
  /// from the stored mnemonic. Leftover data of an interrupted create or
  /// delete is cleared once.
  Future<GrinWalletApi> _createFromMnemonic(String dir) async {
    var password = await secureStorageInterface.read(
      key: passwordKey(walletId),
    );
    if (password == null) {
      password = generatePassword();
      await secureStorageInterface.write(
        key: passwordKey(walletId),
        value: password,
      );
    }
    return _createClearingLeftovers(
      dir: dir,
      mnemonic: await getMnemonic(),
      password: password,
      isNewWallet: false,
    );
  }

  /// Creates the native wallet. Data left by an interrupted create or
  /// delete, which holds no seed, is cleared once and the create repeated.
  Future<GrinWalletApi> _createClearingLeftovers({
    required String dir,
    required String mnemonic,
    required String password,
    required bool isNewWallet,
  }) async {
    Future<GrinWalletApi> create() => backend.create(
      config: _buildConfig(dir),
      mnemonic: mnemonic,
      password: password,
      isNewWallet: isNewWallet,
    );
    try {
      return await create();
    } on GrinWalletExistsException catch (e) {
      if (e.details?["reason"] != "leftover_wallet_data") rethrow;
      await backend.delete(walletDir: dir);
      return await create();
    }
  }

  Future<void> _setPendingScanFrom(int? height) async {
    try {
      final current = info.grinData;
      await info.updateGrinData(
        grinData: (current ?? GrinWalletData(creationHeight: height ?? 0))
            .withPendingScanFrom(height),
        isar: mainDB.isar,
      );
    } catch (e) {
      // The wallet may be gone after a delete.
      Logging.instance.w("Grin scan state not saved: ${describeGrinError(e)}");
    }
  }

  Future<void> _runScanJob() {
    final running = _scanJob;
    if (running != null) return running;
    // The rescan starts its own once it has marked where to scan from.
    if (_rescansWaiting > 0) return Future<void>.value();
    _resumeScan = false;
    _scanRetry?.cancel();
    _scanRetry = null;
    late final Future<void> job;
    _scanStop = Completer<void>();
    job = _scan().whenComplete(() {
      if (identical(_scanJob, job)) _scanJob = null;
      if (!_exited) ensurePeriodicRefreshTimer();
    });
    _scanJob = job;
    return job;
  }

  Future<void> _scan() async {
    var succeeded = false;
    var nothingOwed = false;
    Object? failure;
    await refreshMutex.protect(() async {
      final api = _api;
      final from = info.grinData?.pendingScanFrom;
      if (from == null) {
        nothingOwed = true;
        return;
      }
      if (api == null || _exited) return;

      _fireSyncStatus(WalletSyncStatus.syncing);
      // The resume height follows the batches the library has saved, so a
      // scan ended by the app quitting or the OS killing it resumes there.
      var checkpointing = true;
      var checkpoint = Future<void>.value();
      var resumeFrom = from;
      final timer = Timer.periodic(const Duration(seconds: 1), (_) {
        final progress = _reportScanProgress(api);
        if (progress == null || !checkpointing || !_scanInLibrary) return;
        // Only the scan this job started; heights of an earlier one may
        // still show until the library resets them.
        if (!progress.isScanning ||
            progress.startHeight != math.max(from, 1) ||
            progress.savedHeight < resumeFrom) {
          return;
        }
        final next = progress.savedHeight + 1;
        resumeFrom = next;
        checkpoint = checkpoint.then((_) async {
          if (checkpointing) await _setPendingScanFrom(next);
        });
      });
      try {
        try {
          await _requireNetwork(stop: _scanStop.future);
        } catch (_) {
          // Blocked (Tor off, the kill switch, an invalid node) or still
          // connecting: the scan starts once a usable transport is applied.
          if (!_exited && !_scanStop.isCompleted && !_transportUsable) {
            _resumeScan = true;
          }
          rethrow;
        }
        // Stopped before it started: nothing was scanned.
        if (_scanStop.isCompleted) return;
        _scanInLibrary = true;
        try {
          await api.scan(startHeight: from);
        } finally {
          _scanInLibrary = false;
          // No checkpoint may land after the end of the scan is saved.
          checkpointing = false;
          await checkpoint;
        }
        await _setPendingScanFrom(null);
        succeeded = true;
      } on GrinCancelledException catch (e) {
        await _saveScanProgress(e, from);
        if (!_resumeScan) {
          failure = GrinWalletException("The Grin scan was cancelled.");
        }
      } catch (e) {
        // Closing or a rescan deliberately wakes a scan waiting for Tor. That
        // is normal cancellation, not a sync failure to show to the user.
        if (_exited || _scanStop.isCompleted) return;
        // The batches before the failure are saved, so a scan over a poor
        // connection still gets further each time.
        if (e is GrinException) await _saveScanProgress(e, from);
        Logging.instance.w("Grin scan failed: ${describeGrinError(e)}");
        failure = sanitizeGrinError(e);
        _fireSyncStatus(WalletSyncStatus.unableToSync);
        // A blocked network resumes the scan when a transport is applied.
        if (!_resumeScan) _scheduleScanRetry();
      } finally {
        timer.cancel();
      }
    });
    if (succeeded) _scanFailures = 0;
    if (succeeded || nothingOwed) {
      _endRecovery();
    } else if (failure != null) {
      _endRecovery(failure);
    }
    if (succeeded && !_exited) {
      highestPercent = 1;
      _fireScanProgress(0);
      await refresh();
    }
  }

  void _scheduleScanRetry() {
    _scanRetry?.cancel();
    _scanFailures++;
    _scanRetry = Timer(scanRetryDelay(_scanFailures), () {
      _scanRetry = null;
      if (_exited || _api == null || !_scanPending) return;
      unawaited(_runScanJob());
    });
  }

  /// Moves the resume height past what the ended scan says it saved.
  ///
  /// An error without a height (a scan cancelled before it started, or one
  /// that failed before it read the chain tip) saved nothing, and the
  /// resume height stays. The wallet's last scanned height is no stand-in:
  /// a refresh moves it to the tip, which would end a rescan early.
  Future<void> _saveScanProgress(GrinException ended, int from) async {
    final scanned = ended.scannedHeight;
    if (scanned == null || scanned < from) return;
    await _setPendingScanFrom(scanned + 1);
  }

  GrinScanProgress? _reportScanProgress(GrinWalletApi api) {
    try {
      final progress = api.scanProgress();
      if (!progress.isScanning || progress.tipHeight <= 0) return progress;
      highestPercent = math.max(
        highestPercent,
        _scanPercent(scanned: progress.scannedHeight, tip: progress.tipHeight),
      );
      _fireScanProgress(
        math.max(progress.tipHeight - progress.scannedHeight, 0),
      );
      return progress;
    } catch (_) {
      // Closed under us; the scan ends with it.
      return null;
    }
  }

  /// How much of the whole restore or rescan is done. The library's own
  /// percent covers only the current run, which starts again at zero when a
  /// scan resumes, so this measures from the restore height that every scan
  /// starts from.
  double _scanPercent({required int scanned, required int tip}) {
    final origin = info.restoreHeight;
    if (tip <= origin) return 1;
    return ((scanned - origin) / (tip - origin)).clamp(0.0, 1.0);
  }

  void _fireScanProgress(int blocksRemaining) {
    if (doNotFireRefreshEvents) return;
    _bus.fire(RefreshPercentChangedEvent(highestPercent, walletId));
    _bus.fire(BlocksRemainingEvent(blocksRemaining, walletId));
  }

  /// The restore or rescan percentage while one is pending, else 0, so a
  /// finished scan does not cover the progress of later refreshes.
  double get restoreProgress => _scanPending ? highestPercent : 0;

  void _fireSyncStatus(WalletSyncStatus status) {
    if (doNotFireRefreshEvents) return;
    _bus.fire(WalletSyncStatusChangedEvent(status, walletId, cryptoCurrency));
  }

  void _fireDisconnected() {
    if (doNotFireRefreshEvents) return;
    _bus.fire(
      NodeConnectionStatusChangedEvent(
        NodeConnectionStatus.disconnected,
        walletId,
        cryptoCurrency,
      ),
    );
    _fireSyncStatus(WalletSyncStatus.unableToSync);
  }

  /// Starts the pending scan if there is one, otherwise a normal refresh.
  /// A scan is not awaited: it can take hours, and startup awaits refresh.
  ///
  /// A wallet whose open failed reports that it cannot sync, rather than
  /// leaving its cached state looking synchronized.
  @override
  Future<void> refresh() async {
    if (_exited) return;
    if (_api == null) {
      final error = _openError;
      if (error != null) {
        Logging.instance.w(
          "Grin wallet is not open: ${describeGrinError(error)}",
        );
        _fireDisconnected();
      }
      return;
    }
    if (_scanPending) {
      unawaited(_runScanJob());
      return;
    }
    return super.refresh();
  }

  // ========== Transport ======================================================

  NodeModel get _node => getCurrentNode();

  GrinTransport _resolveTransport(NodeModel node) {
    final torFeature = torFeatureEnabled;
    return resolveGrinTransport(
      torFeature: torFeature,
      useTor: prefs.useTor,
      torStatus: torFeature ? _tor.status : TorConnectionStatus.disconnected,
      killSwitch: prefs.torKillSwitch,
      nodeNetOption: TorPlainNetworkOption.fromNodeData(
        node.torEnabled,
        node.clearnetEnabled,
      ),
      nodeIsOnion: isOnionHost(node.host),
      proxyAddress: () => grinProxyAddress(_tor),
    );
  }

  _AppliedNetwork _resolveNetwork() {
    final node = _node;
    var transport = _resolveTransport(node);
    String url;
    try {
      url = grinNodeUrl(host: node.host, port: node.port, useSSL: node.useSSL);
    } on GrinNodeUrlException {
      final fallback = cryptoCurrency.defaultNode(isPrimary: true);
      url = grinNodeUrl(
        host: fallback.host,
        port: fallback.port,
        useSSL: fallback.useSSL,
      );
      transport = const GrinBlocked(GrinBlockedReason.invalidNode);
      // The default node's URL is only a placeholder for the library while
      // the network is blocked; the selected node's secret is not for it.
      return (nodeUrl: url, apiSecret: null, transport: transport);
    }
    return (nodeUrl: url, apiSecret: node.nodeApiSecret, transport: transport);
  }

  bool get _transportUsable {
    final transport = _resolveNetwork().transport;
    return transport is GrinDirect || transport is GrinProxy;
  }

  void _subscribeTor() {
    _torStatusSub ??= _bus.on<TorConnectionStatusChangedEvent>().listen((
      event,
    ) {
      switch (event.newStatus) {
        case TorConnectionStatus.connecting:
          _torConnecting ??= Completer<void>();
          // Holds a transport that was falling back to clearnet.
          _applyTransportInBackground();
        case TorConnectionStatus.connected:
        case TorConnectionStatus.disconnected:
          _releaseTorWaiters();
          _applyTransportInBackground();
      }
    });
    _torPrefSub ??= _bus.on<TorPreferenceChangedEvent>().listen(
      (_) => _applyTransportInBackground(),
    );
    // The kill switch fires no event; without this a running scan would keep
    // a clearnet transport after it is turned on.
    if (_killSwitch == null) {
      _killSwitch = prefs.torKillSwitch;
      prefs.addListener(_onPrefsChanged);
    }
  }

  bool? _killSwitch;

  void _onPrefsChanged() {
    final killSwitch = prefs.torKillSwitch;
    if (killSwitch == _killSwitch) return;
    _killSwitch = killSwitch;
    _applyTransportInBackground();
  }

  /// For listeners, which have no caller to report to. The next node call
  /// applies the transport again and reports the error there.
  void _applyTransportInBackground() {
    unawaited(
      _applyTransport().catchError((Object e) {
        Logging.instance.w(
          "Grin transport not applied: ${describeGrinError(e)}",
        );
      }),
    );
  }

  void _releaseTorWaiters() {
    final waiter = _torConnecting;
    _torConnecting = null;
    if (waiter != null && !waiter.isCompleted) waiter.complete();
  }

  Future<void> _cancelTorSubscriptions() async {
    final status = _torStatusSub;
    final pref = _torPrefSub;
    _torStatusSub = null;
    _torPrefSub = null;
    if (_killSwitch != null) {
      prefs.removeListener(_onPrefsChanged);
      _killSwitch = null;
    }
    await status?.cancel();
    await pref?.cancel();
  }

  /// Hands the current transport to the library when it changed.
  ///
  /// Read at apply time, never from the event, because Tor events arrive
  /// before the preference they belong to. A running scan is cancelled first
  /// so the change does not wait a whole batch. It starts again from its
  /// saved resume height once a transport is usable, also for a wallet that
  /// does not sync on its own.
  Future<void> _applyTransport({bool refreshAfter = true}) async {
    Future<void>? cancelledScan;
    final changed = await _transportMutex.protect(() async {
      final api = _api;
      if (api == null || _exited) return false;
      final network = _resolveNetwork();
      final transport = network.transport;
      if (transport is GrinHold && _applied?.transport is! GrinDirect) {
        return false;
      }
      if (network == _applied) return false;

      if (_scanJob != null) {
        cancelledScan = _scanJob;
        _resumeScan = true;
        api.cancelScan();
      }
      await api.updateNetwork(
        nodeUrl: network.nodeUrl,
        apiSecret: network.apiSecret,
        socksProxy: transport is GrinProxy ? transport.address : null,
        networkEnabled: transport is GrinDirect || transport is GrinProxy,
      );
      _applied = network;
      return true;
    });
    if (!changed) {
      // A scan that gave up waiting for Tor, which then connected through
      // the proxy already applied: nothing changed, but the scan is owed.
      if (_resumeScan && _transportUsable) unawaited(_resumeScanAfter(null));
      return;
    }

    // On hold: the Tor event that ends the wait applies the next transport
    // and refreshes.
    if (_applied?.transport is GrinHold) return;

    if (_applied?.transport is GrinBlocked) {
      _fireDisconnected();
      // The scan resumes when the network is usable again, but whoever
      // waits for the recovery is told now.
      _endRecovery(
        GrinWalletException("The Grin wallet's network is blocked."),
      );
      return;
    }
    if (_resumeScan) unawaited(_resumeScanAfter(cancelledScan));
    if (refreshAfter && shouldAutoSync) {
      // The next scan needs the resume height saved by the finishing job.
      // Calls from that job use refreshAfter: false.
      if (cancelledScan != null) await cancelledScan;
      unawaited(refresh());
    }
  }

  /// Starts the scan a transport change cancelled, once the cancelled job
  /// has saved its resume height.
  Future<void> _resumeScanAfter(Future<void>? cancelled) async {
    if (cancelled != null) await cancelled;
    if (!_resumeScan || _exited || _api == null) return;
    if (!_scanPending) {
      _resumeScan = false;
      return;
    }
    unawaited(_runScanJob());
  }

  /// The node, secret and transport for a node call, after waiting out a
  /// Tor connect, or until [stop] completes. All three come from one read
  /// made after the wait. Throws when the network is blocked.
  Future<_AppliedNetwork> _usableNetwork({Future<void>? stop}) async {
    var network = _resolveNetwork();
    if (network.transport is GrinHold) {
      final waiter = _torConnecting ??= Completer<void>();
      await Future.any([waiter.future, ?stop])
          .timeout(torConnectWait, onTimeout: () {});
      network = _resolveNetwork();
    }
    return switch (network.transport) {
      GrinHold() => throw GrinWalletException("Tor is still connecting."),
      GrinBlocked(:final reason) => throw _blockedException(reason),
      GrinDirect() || GrinProxy() => network,
    };
  }

  Exception _blockedException(GrinBlockedReason reason) => switch (reason) {
    GrinBlockedReason.torOnlyNodeTorOff => NodeTorMismatchConfigException(
      message: "TOR off but node set to TOR only",
    ),
    GrinBlockedReason.clearnetNodeTorOn => NodeTorMismatchConfigException(
      message: "TOR enabled but node set to clearnet only",
    ),
    GrinBlockedReason.torDown => GrinWalletException("Tor is not connected."),
    GrinBlockedReason.invalidNode => GrinWalletException(
      "The Grin node address is not valid.",
    ),
  };

  /// The open wallet with the current transport applied, for a call that
  /// reaches the node.
  Future<GrinWalletApi> _requireNetwork({Future<void>? stop}) async {
    _requireApi();
    await _usableNetwork(stop: stop);
    await _applyTransport(refreshAfter: false);
    final transport = _applied?.transport;
    if (transport is GrinBlocked) throw _blockedException(transport.reason);
    // Tor started connecting after the wait above, and the library's network
    // is off until it connects.
    if (transport is GrinHold) {
      throw GrinWalletException("Tor is still connecting.");
    }
    return _requireApi();
  }

  GrinWalletApi _requireApi() {
    final api = _api;
    if (api == null || _exited) {
      final error = _openError;
      if (error != null && !_exited) {
        final reason = sanitizeGrinError(error).toString();
        throw GrinWalletException(
          "The Grin wallet could not be opened. $reason",
        );
      }
      throw GrinWalletException("The Grin wallet is not open.");
    }
    return api;
  }

  static const _scanningMessage =
      "Wait for the Grin wallet to finish scanning and try again.";

  void _refuseWhileScanning() {
    if (_scanPending) throw GrinWalletException(_scanningMessage);
  }

  Exception _fail(String operation, Object error) =>
      _failStatic(operation, error);

  // ========== Sync ===========================================================

  @override
  Future<void> updateNode() async {
    if (_api == null || _exited) return;
    try {
      await _applyTransport();
    } catch (e) {
      throw _fail("updateNode", e);
    }
  }

  @override
  Future<void> updateChainHeight() async {
    if (_exited) return;
    try {
      final network = await _usableNetwork();
      final transport = network.transport;
      final nodeInfo = await backend.testNodeConnection(
        nodeUrl: network.nodeUrl,
        apiSecret: network.apiSecret,
        socksProxy: transport is GrinProxy ? transport.address : null,
        network: cryptoCurrency.grinNetwork,
      );
      await info.updateCachedChainHeight(
        newHeight: nodeInfo.height,
        isar: mainDB.isar,
      );
    } catch (e) {
      throw _fail("updateChainHeight", e);
    }
  }

  @override
  Future<bool> pingCheck() async {
    try {
      final network = _resolveNetwork();
      final transport = network.transport;
      if (transport is! GrinDirect && transport is! GrinProxy) return false;
      await backend.testNodeConnection(
        nodeUrl: network.nodeUrl,
        apiSecret: network.apiSecret,
        socksProxy: transport is GrinProxy ? transport.address : null,
        network: cryptoCurrency.grinNetwork,
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> updateTransactions() async {
    final current = _api;
    if (current == null || _exited) return;
    try {
      final fromNode = !_scanPending;
      final api = fromNode ? await _requireNetwork() : current;
      final list = await api.getTransactions(refreshFromNode: fromNode);
      if (fromNode) _offline = !list.refreshedFromNode;
      await _storeTransactions(list, kernelLookup: fromNode && !_offline);
    } catch (e) {
      throw _fail("updateTransactions", e);
    }
  }

  /// Stores the library's history. With [kernelLookup], a confirmed entry
  /// that has no height from the library and none stored gets the height of
  /// the block holding its kernel from the node. The library only knows the
  /// height of a transaction from an unspent output of ours, so a send with
  /// no change has none.
  Future<void> _storeTransactions(
    GrinTxList list, {
    bool kernelLookup = false,
  }) async {
    _slatepacks = {
      for (final entry in list.transactions)
        if (entry.armoredSlatepack != null)
          grinTxid(entry): entry.armoredSlatepack!,
    };

    final txids = {for (final entry in list.transactions) grinTxid(entry)};
    final stored = await mainDB.isar.transactionV2s
        .where()
        .walletIdEqualTo(walletId)
        .findAll();
    final storedHeights = <String, int?>{
      for (final tx in stored)
        if (txids.contains(tx.txid)) tx.txid: tx.height,
    };
    if (kernelLookup) {
      await _lookUpKernelHeights(list.transactions, storedHeights);
    }

    final transactions = mapGrinTransactions(
      entries: list.transactions,
      walletId: walletId,
      ownAddress: (await getCurrentReceivingAddress())?.value,
      storedHeights: storedHeights,
      chainHeight: info.cachedChainHeight,
      fractionDigits: cryptoCurrency.fractionDigits,
    );
    await mainDB.updateOrPutTransactionV2s(transactions);
  }

  /// Adds to [heights] the kernel heights of confirmed entries that have no
  /// height yet. An entry whose lookup fails is tried again on the next
  /// refresh.
  Future<void> _lookUpKernelHeights(
    List<GrinTxLogEntry> entries,
    Map<String, int?> heights,
  ) async {
    final api = _api;
    if (api == null) return;
    final withHeight = {
      for (final entry in entries)
        if (entry.confirmedHeight != null) grinTxid(entry),
    };
    for (final entry in entries) {
      final txid = grinTxid(entry);
      final excess = entry.kernelExcess;
      if (!entry.confirmed ||
          excess == null ||
          withHeight.contains(txid) ||
          heights[txid] != null) {
        continue;
      }
      try {
        final height = await api.kernelHeight(
          excess: excess,
          minHeight: entry.kernelLookupMinHeight,
        );
        if (height != null) heights[txid] = height;
      } catch (e) {
        Logging.instance.w(
          "Grin kernel height lookup failed: ${describeGrinError(e)}",
        );
      }
    }
  }

  @override
  Future<void> updateBalance() async {
    final api = _api;
    if (api == null || _exited) return;
    try {
      final balance = await api.getBalance(
        refreshFromNode: false,
        minimumConfirmations: cryptoCurrency.minConfirms,
      );
      final txs = await api.getTransactions(refreshFromNode: false);
      await info.updateBalance(
        newBalance: grinBalanceToStack(
          balance,
          cryptoCurrency.fractionDigits,
          entries: txs.transactions,
        ),
        isar: mainDB.isar,
      );
    } catch (e) {
      throw _fail("updateBalance", e);
    }
    if (_offline) throw GrinWalletException("Could not reach the Grin node.");
  }

  @override
  Future<bool> updateUTXOs() async => false;

  @override
  Future<void> checkSaveInitialReceivingAddress() async {
    if (_api == null) return;
    if (await getCurrentReceivingAddress() != null) return;
    await _storeAddress();
  }

  /// Only the index 0 address receives, so it is the only one stored. The
  /// wallet info's cached copy, which the receive screen reads, follows it.
  Future<void> _storeAddress() async {
    final api = _requireApi();
    final address = await api.getAddress(index: 0);
    await mainDB.updateOrPutAddresses([
      Address(
        walletId: walletId,
        value: address.slatepackAddress,
        publicKey: [],
        derivationIndex: 0,
        derivationPath: null,
        type: AddressType.mimbleWimble,
        subType: AddressSubType.receiving,
      ),
    ]);
    await info.updateReceivingAddress(
      newAddress: address.slatepackAddress,
      isar: mainDB.isar,
    );
  }

  // ========== Sending ========================================================

  /// Methods a Grin send can use.
  List<SlatepackMethod> get supportedMethods => const [
    SlatepackMethod.slatepack,
    SlatepackMethod.http,
  ];

  /// Slate V4 has no message.
  bool get supportsOnChainNote => false;

  bool get supportsInvoices => true;

  BigInt _nano(Amount amount) {
    if (amount.fractionDigits != cryptoCurrency.fractionDigits) {
      throw GrinWalletException("Amount has the wrong precision.");
    }
    return amount.raw;
  }

  Amount _amount(BigInt nanogrin) =>
      Amount(rawValue: nanogrin, fractionDigits: cryptoCurrency.fractionDigits);

  SlatepackMethod _methodFor(TxData txData, String address) {
    final explicit = txData.slatepackMethod;
    if (explicit != null) return explicit;
    final kind = cryptoCurrency.addressKind(address);
    if (kind == GrinAddressKind.onion || kind == GrinAddressKind.http) {
      return SlatepackMethod.http;
    }
    // A caller that does not ask for a Slatepack, such as an exchange send,
    // would lock the inputs and never hand the S1 to the recipient.
    throw GrinWalletException(
      "Send Grin to a Slatepack address from the wallet's Send screen.",
    );
  }

  bool get _torWanted => torFeatureEnabled && prefs.useTor;

  /// Throws unless an HTTP send to [address] is allowed now.
  void _checkHttpPolicy(
    String address, {
    required bool clearnetAcknowledged,
    required bool plaintextAcknowledged,
  }) {
    final kind = cryptoCurrency.addressKind(address);
    final refusal = grinHttpSendRefusal(
      transport: _applied?.transport ?? _resolveNetwork().transport,
      torWanted: _torWanted,
      kind: kind,
      isPlainHttp:
          kind == GrinAddressKind.http &&
          address.trim().toLowerCase().startsWith("http://"),
      clearnetAcknowledged: clearnetAcknowledged,
      plaintextAcknowledged: plaintextAcknowledged,
    );
    if (refusal == null) return;
    throw GrinWalletException(switch (refusal) {
      GrinSendRefusal.blocked => "The Grin wallet's network is blocked.",
      GrinSendRefusal.torRequired =>
        "Sending to this address needs Tor. Turn Tor on and try again.",
      GrinSendRefusal.torDown =>
        "Tor is not connected. Nothing was sent or locked.",
      GrinSendRefusal.clearnetNotAcknowledged =>
        "Sending without Tor shows your IP address to the recipient.",
      GrinSendRefusal.plaintextNotAcknowledged =>
        "This address uses unencrypted http://.",
      GrinSendRefusal.unsupportedTarget =>
        "This is not an address a Grin wallet can send to.",
    });
  }

  @override
  Future<TxData> prepareSend({required TxData txData}) async {
    try {
      _refuseWhileScanning();
      final recipients = txData.recipients;
      if (recipients == null || recipients.length != 1) {
        throw GrinWalletException("A Grin send has exactly one recipient.");
      }
      final recipient = recipients.single;
      final address = recipient.address.trim();
      final method = _methodFor(txData, address);
      switch (method) {
        case SlatepackMethod.relay:
          throw GrinWalletException("Grin has no relay.");
        case SlatepackMethod.http:
          _checkHttpPolicy(
            address,
            clearnetAcknowledged: true,
            plaintextAcknowledged: true,
          );
        case SlatepackMethod.slatepack:
          if (address.isNotEmpty &&
              cryptoCurrency.addressKind(address) !=
                  GrinAddressKind.slatepack) {
            throw GrinWalletException(
              "A Slatepack can only be encrypted to a Grin address.",
            );
          }
      }

      final sendAll =
          txData.subtractFeeFromAmount ||
          recipient.amount == info.cachedBalance.spendable;
      final amount = _nano(recipient.amount);
      if (amount <= BigInt.zero) {
        throw GrinWalletException("The amount must be more than zero.");
      }

      final api = await _requireNetwork();
      final estimate = await api.estimateFee(
        amount: amount,
        minimumConfirmations: cryptoCurrency.minConfirms,
        selectionStrategyIsAll: sendAll,
        amountIncludesFee: sendAll,
      );

      return txData.copyWith(
        recipients: [recipient.copyWith(amount: _amount(estimate.amount))],
        fee: _amount(estimate.fee),
        otherData: slatepackMethodOtherData(method, existing: txData.otherData),
        subtractFeeFromAmount: sendAll,
      );
    } catch (e) {
      throw _fail("prepareSend", e);
    }
  }

  @override
  Future<TxData> confirmSend({required TxData txData}) async {
    try {
      _refuseWhileScanning();
      final recipient = txData.recipients!.single;
      final address = recipient.address.trim();
      final method = _methodFor(txData, address);
      final sendAll = txData.subtractFeeFromAmount;
      final fee = txData.fee;
      // A send-all was estimated with the fee taken out of the amount.
      final amount = sendAll && fee != null
          ? _nano(recipient.amount + fee)
          : _nano(recipient.amount);
      // What the user reviewed. The library selects inputs again and
      // refuses, before locking or sending anything, a send whose fee or
      // net amount comes out different.
      final expectedFee = fee == null ? null : _nano(fee);
      final expectedAmount = _nano(recipient.amount);

      switch (method) {
        case SlatepackMethod.relay:
          throw GrinWalletException("Grin has no relay.");

        case SlatepackMethod.slatepack:
          final slatepack = await _initSend(
            amount: amount,
            recipientAddress: address.isEmpty ? null : address,
            sendAll: sendAll,
            expectedFee: expectedFee,
            expectedAmount: expectedAmount,
          );
          unawaited(refresh());
          return txData.copyWith(
            txid: slatepack.slateId,
            slatepack: slatepack.armoredSlatepack,
            fee: _amount(slatepack.fee),
          );

        case SlatepackMethod.http:
          final api = await _requireNetwork();
          _checkHttpPolicy(
            address,
            clearnetAcknowledged: txData.grinClearnetAcknowledged,
            plaintextAcknowledged: txData.grinPlaintextAcknowledged,
          );
          final result = await api.sendHttp(
            GrinHttpSendArgs(
              amount: amount,
              recipientUrlOrAddress: address,
              minimumConfirmations: cryptoCurrency.minConfirms,
              selectionStrategyIsAll: sendAll,
              amountIncludesFee: sendAll,
              ttlBlocks: slatepackTtlBlocks,
              post: true,
              expectedFee: expectedFee,
              expectedAmount: expectedAmount,
            ),
          );
          unawaited(refresh());
          return txData.copyWith(
            txid: result.slateId,
            fee: _amount(result.fee),
          );
      }
    } catch (e) {
      await _storeHistoryAfterFailure();
      throw _fail("confirmSend", e);
    }
  }

  /// For a send-side call that failed. The library may already hold a
  /// transaction for it (inputs locked, or a slate finalized but not
  /// posted), so its history is stored before the error is shown and the
  /// entry the error names is in the list.
  Future<void> _storeHistoryAfterFailure() async {
    final api = _api;
    if (api == null || _exited || _scanPending) return;
    try {
      await _storeTransactions(
        await api.getTransactions(refreshFromNode: false),
      );
    } catch (e) {
      Logging.instance.w(
        "Grin history not stored after a failed call: "
        "${describeGrinError(e)}",
      );
    }
    unawaited(refresh());
  }

  Future<GrinSlatepack> _initSend({
    required BigInt amount,
    required String? recipientAddress,
    required bool sendAll,
    BigInt? expectedFee,
    BigInt? expectedAmount,
  }) async {
    _refuseWhileScanning();
    final api = await _requireNetwork();
    return await api.initSend(
      GrinSendArgs(
        amount: amount,
        minimumConfirmations: cryptoCurrency.minConfirms,
        selectionStrategyIsAll: sendAll,
        amountIncludesFee: sendAll,
        recipientAddress: recipientAddress,
        ttlBlocks: slatepackTtlBlocks,
        expectedFee: expectedFee,
        expectedAmount: expectedAmount,
      ),
    );
  }

  @override
  Future<Amount> estimateFeeFor(Amount amount, BigInt feeRate) async {
    if (amount.raw <= BigInt.zero) return _amount(BigInt.zero);
    try {
      _refuseWhileScanning();
      final api = await _requireNetwork();
      final estimate = await api.estimateFee(
        amount: _nano(amount),
        minimumConfirmations: cryptoCurrency.minConfirms,
      );
      return _amount(estimate.fee);
    } catch (e) {
      throw _fail("estimateFee", e);
    }
  }

  @override
  Future<FeeObject> get fees async => FeeObject(
    numberOfBlocksFast: 10,
    numberOfBlocksAverage: 10,
    numberOfBlocksSlow: 10,
    fast: BigInt.one,
    medium: BigInt.one,
    slow: BigInt.one,
  );

  @override
  Future<TxData> updateSentCachedTxData({required TxData txData}) async =>
      txData;

  // ========== Slatepacks =====================================================

  /// The address counterparties send to.
  Future<String> slatepackAddress() async {
    final stored = await getCurrentReceivingAddress();
    if (stored != null) return stored.value;
    try {
      return (await _requireApi().getAddress()).slatepackAddress;
    } catch (e) {
      throw _fail("slatepackAddress", e);
    }
  }

  /// The index 0 address as the native wallet derives it, not the stored
  /// copy.
  Future<String> getNativeReceivingAddress() async {
    try {
      return (await _requireApi().getAddress()).slatepackAddress;
    } catch (e) {
      throw _fail("getNativeReceivingAddress", e);
    }
  }

  /// Reads a Slatepack without changing anything. The scan holds the
  /// native wallet until it ends, so during one a plain Slatepack is read
  /// without the wallet and an encrypted one is refused.
  Future<GrinSlateInfo> inspectSlatepack(String armored) async {
    try {
      if (_scanPending) {
        try {
          return await backend.decodeSlatepackWithoutWallet(
            armored,
            cryptoCurrency.grinNetwork,
          );
        } on GrinSlateException {
          // Not readable without the wallet, which is busy until the scan
          // ends. An encrypted Slatepack and a damaged one look the same
          // here.
          throw GrinWalletException(
            "This Slatepack cannot be read while the Grin wallet is scanning. "
            "If it is encrypted, wait for the scan to finish and try again.",
          );
        }
      }
      return await _requireApi().decodeSlatepack(armored);
    } catch (e) {
      throw _fail("inspectSlatepack", e);
    }
  }

  /// Amount and fee of the stored transaction for [slateId].
  Future<({Amount amount, Amount fee})?> localTxForSlate(String slateId) async {
    final tx = await _storedTx(slateId);
    if (tx == null) return null;
    final fractionDigits = cryptoCurrency.fractionDigits;
    final amount = tx.type == TransactionType.incoming
        ? tx.getAmountReceivedInThisWallet(fractionDigits: fractionDigits)
        : tx.getAmountSentFromThisWallet(
            fractionDigits: fractionDigits,
            subtractFee: true,
          );
    return (amount: amount, fee: tx.getFee(fractionDigits: fractionDigits));
  }

  /// Starts a Slatepack send and returns the S1. Locks the inputs.
  ///
  /// With [expectedFee], the fee the user reviewed, a send whose fee or net
  /// amount comes out different is refused before anything is locked.
  Future<GrinSlatepack> createSlatepack({
    required Amount amount,
    String? recipientAddress,
    bool sendAll = false,
    Amount? expectedFee,
  }) async {
    try {
      final address = recipientAddress?.trim();
      if (address != null &&
          address.isNotEmpty &&
          cryptoCurrency.addressKind(address) != GrinAddressKind.slatepack) {
        throw GrinWalletException(
          "A Slatepack can only be encrypted to a Grin address.",
        );
      }
      final fee = expectedFee == null ? null : _nano(expectedFee);
      final result = await _initSend(
        amount: _nano(amount),
        recipientAddress: (address?.isEmpty ?? true) ? null : address,
        sendAll: sendAll,
        expectedFee: fee,
        expectedAmount: fee == null
            ? null
            : sendAll
            ? _nano(amount) - fee
            : _nano(amount),
      );
      unawaited(refresh());
      return result;
    } catch (e) {
      await _storeHistoryAfterFailure();
      throw _fail("createSlatepack", e);
    }
  }

  /// Answers an S1 and returns the S2.
  Future<GrinSlatepack> receiveSlatepack(String s1) async {
    try {
      _refuseWhileScanning();
      final api = await _requireNetwork();
      final result = await api.receiveSlatepack(s1);
      unawaited(refresh());
      return result;
    } catch (e) {
      await _storeHistoryAfterFailure();
      throw _fail("receiveSlatepack", e);
    }
  }

  /// Finalizes a send from its S2 and broadcasts it.
  Future<GrinFinalizeResult> finalizeSlatepack(String s2) async {
    try {
      _refuseWhileScanning();
      final api = await _requireNetwork();
      final result = await api.finalizeSlatepack(s2);
      unawaited(refresh());
      return result;
    } catch (e) {
      await _storeHistoryAfterFailure();
      throw _fail("finalizeSlatepack", e);
    }
  }

  /// Requests a payment and returns the I1.
  Future<GrinSlatepack> issueInvoice({
    required Amount amount,
    String? payerAddress,
  }) async {
    try {
      _refuseWhileScanning();
      final api = await _requireNetwork();
      final result = await api.issueInvoice(
        GrinInvoiceArgs(amount: _nano(amount), recipientAddress: payerAddress),
      );
      unawaited(refresh());
      return result;
    } catch (e) {
      await _storeHistoryAfterFailure();
      throw _fail("issueInvoice", e);
    }
  }

  /// Pays an I1 for exactly [confirmedAmount], the amount the user agreed
  /// to, and returns the I2. Locks the inputs.
  Future<GrinSlatepack> processInvoice(
    String i1, {
    required Amount confirmedAmount,
  }) async {
    try {
      _refuseWhileScanning();
      final expected = _nano(confirmedAmount);
      final api = await _requireNetwork();
      final decoded = await api.decodeSlatepack(i1);
      if (decoded.state != GrinSlateState.i1) {
        throw GrinWalletException("This Slatepack is not an invoice.");
      }
      if (decoded.amount != expected) {
        throw GrinWalletException(
          "The invoice amount does not match the amount you confirmed.",
        );
      }
      final result = await api.processInvoice(
        i1,
        GrinProcessInvoiceArgs(
          minimumConfirmations: cryptoCurrency.minConfirms,
          ttlBlocks: slatepackTtlBlocks,
          expectedAmount: expected,
        ),
      );
      unawaited(refresh());
      return result;
    } catch (e) {
      await _storeHistoryAfterFailure();
      throw _fail("processInvoice", e);
    }
  }

  /// Finalizes an invoice from its I2 and broadcasts it.
  Future<GrinFinalizeResult> finalizeInvoice(String i2) async {
    try {
      _refuseWhileScanning();
      final api = await _requireNetwork();
      final result = await api.finalizeInvoice(i2);
      unawaited(refresh());
      return result;
    } catch (e) {
      await _storeHistoryAfterFailure();
      throw _fail("finalizeInvoice", e);
    }
  }

  /// Cancels the unconfirmed transaction [slateId]. Returns "" or a message
  /// to show.
  Future<String> cancelPendingTransactionAndPost(String slateId) async {
    try {
      _refuseWhileScanning();
      final api = await _requireNetwork();
      final logIds = _logIds(await _storedTx(slateId));
      if (logIds.isEmpty) {
        await api.cancelTransaction(slateId: slateId);
      } else {
        var cancelled = 0;
        for (final id in logIds) {
          try {
            await api.cancelTransaction(txId: id);
            cancelled++;
          } on GrinTransactionException {
            // A self-send's other half may already be cancelled.
            if (id == logIds.last && cancelled == 0) rethrow;
          }
        }
      }
      unawaited(refresh());
      return "";
    } catch (e) {
      return _fail("cancel", e).toString();
    }
  }

  /// The latest Slatepack of [txid], if the wallet kept one.
  Future<String?> pendingSlatepackFor(String txid) async {
    final cached = _slatepacks[txid];
    if (cached != null) return cached;
    try {
      _refuseWhileScanning();
      final list = await _requireApi().getTransactions(refreshFromNode: false);
      _slatepacks = {
        for (final entry in list.transactions)
          if (entry.armoredSlatepack != null)
            grinTxid(entry): entry.armoredSlatepack!,
      };
      return _slatepacks[txid];
    } catch (e) {
      throw _fail("pendingSlatepackFor", e);
    }
  }

  /// Broadcasts the stored finalized transaction [txid] again.
  Future<void> repost(String txid) async {
    try {
      final tx = await _storedTx(txid);
      if (tx == null || !_otherDataFlag(tx, TxV2OdKeys.grinHasStoredTx)) {
        throw GrinWalletException("No finalized transaction is stored.");
      }
      // The details screen can still offer repost after the transaction
      // confirmed while it was open.
      if ((tx.height ?? 0) > 0) {
        throw GrinWalletException("This transaction is already confirmed.");
      }
      _refuseWhileScanning();
      final api = await _requireNetwork();
      final logIds = _logIds(tx);
      await api.repost(
        txId: logIds.isEmpty ? null : logIds.first,
        slateId: tx.slateId,
      );
      unawaited(refresh());
    } catch (e) {
      throw _fail("repost", e);
    }
  }

  /// The payment proof of [txid] as JSON.
  Future<String> exportPaymentProof(String txid) async {
    try {
      final tx = await _storedTx(txid);
      if (tx == null || !_otherDataFlag(tx, TxV2OdKeys.grinHasPaymentProof)) {
        throw GrinWalletException("This transaction has no payment proof.");
      }
      _refuseWhileScanning();
      final owner = _decode(tx.otherData!)[TxV2OdKeys.grinPaymentProofLogId];
      final logIds = _logIds(tx);
      final proof = await _requireApi().exportPaymentProof(
        txId: owner is int ? owner : (logIds.isEmpty ? null : logIds.first),
        slateId: tx.slateId,
      );
      return proof.toJsonString();
    } catch (e) {
      throw _fail("exportPaymentProof", e);
    }
  }

  /// Checks a payment proof against the chain through the wallet's node.
  Future<GrinPaymentProofVerification> verifyPaymentProof(
    String proofJson,
  ) async {
    try {
      final GrinPaymentProof proof;
      try {
        proof = GrinPaymentProof.fromJsonString(proofJson);
      } on FormatException {
        throw GrinWalletException("This is not a Grin payment proof.");
      }
      _refuseWhileScanning();
      final api = await _requireNetwork();
      return await api.verifyPaymentProof(proof);
    } catch (e) {
      throw _fail("verifyPaymentProof", e);
    }
  }

  Future<TransactionV2?> _storedTx(String txid) => mainDB.isar.transactionV2s
      .where()
      .txidWalletIdEqualTo(txid, walletId)
      .findFirst();

  List<int> _logIds(TransactionV2? tx) {
    final data = tx?.otherData;
    if (data == null) return const [];
    final ids = _decode(data)[TxV2OdKeys.grinLogIds];
    return ids is List ? ids.whereType<int>().toList() : const [];
  }

  bool _otherDataFlag(TransactionV2 tx, String key) {
    final data = tx.otherData;
    return data != null && _decode(data)[key] == true;
  }

  Map<String, dynamic> _decode(String data) {
    try {
      return Map<String, dynamic>.from(jsonDecode(data) as Map);
    } catch (_) {
      return const {};
    }
  }
}
