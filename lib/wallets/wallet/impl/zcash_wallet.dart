import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show ValueListenable, ValueNotifier;
import 'package:crypto/crypto.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:isar_community/isar.dart';
import 'package:meta/meta.dart';
import 'package:mutex/mutex.dart';
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

import '../../../app_config.dart';
import '../../../exceptions/wallet/node_tor_mismatch_config_exception.dart';
import '../../../models/balance.dart';
import '../../../models/isar/models/blockchain_data/address.dart';
import '../../../models/isar/models/blockchain_data/utxo.dart';
import '../../../models/isar/models/blockchain_data/v2/transaction_v2.dart';
import '../../../models/node_model.dart';
import '../../../models/paymint/fee_object_model.dart';
import '../../../services/event_bus/events/global/refresh_percent_changed_event.dart';
import '../../../services/event_bus/events/global/tor_connection_status_changed_event.dart';
import '../../../services/event_bus/events/global/tor_status_changed_event.dart';
import '../../../services/event_bus/global_event_bus.dart';
import '../../../services/tor_service.dart';
import '../../../services/zcash_sapling_parameters.dart';
import '../../../utilities/amount/amount.dart';
import '../../../utilities/logger.dart';
import '../../../utilities/stack_file_system.dart';
import '../../../utilities/tor_plain_net_option_enum.dart';
import '../../crypto_currency/crypto_currency.dart';
import '../../models/tx_data.dart';
import '../intermediate/bip39_wallet.dart';
import '../intermediate/zcash_account_session.dart';
import '../intermediate/zcash_database_delivery.dart';
import '../intermediate/zcash_memo.dart';
import '../intermediate/zcash_orchard_migration.dart';
import '../intermediate/zcash_pending_send_store.dart';
import '../intermediate/zcash_send.dart';
import '../intermediate/zcash_transparent_receiver_discovery.dart';
import '../intermediate/zcash_wallet_persistence.dart';
import '../intermediate/zcash_wallet_state.dart';
import '../intermediate/zcash_wallet_state_controller.dart';

typedef ZcashAccountSessionFactory = ZcashAccountSession Function(
  zcash.ZcashNetwork network,
);
typedef ZcashSaplingParameterResolver =
    Future<zcash.SaplingProvingParameters> Function();

/// A send needs the Sapling proving parameters and the wallet could not get
/// them, for the [reason] the user is told.
class ZcashSaplingParametersUnavailableException implements Exception {
  const ZcashSaplingParametersUnavailableException([
    this.reason = 'They are not available.',
  ]);

  final String reason;

  @override
  String toString() =>
      'This Zcash transaction needs the Sapling proving parameters. $reason';
}

/// A node gave no answer to a transaction that was handed to it, so it may
/// or may not have it. The send stays on file, and each refresh hands it to
/// the node again until [expiryHeight].
class ZcashSendUnansweredException implements Exception {
  const ZcashSendUnansweredException(this.expiryHeight);

  /// The height of the last block the transaction can be mined in.
  final int expiryHeight;

  @override
  String toString() =>
      'The node did not answer, so this transaction may or may not have been '
      'sent. It is listed as unconfirmed, and the wallet sends it again as '
      'it syncs, until block $expiryHeight. Do not send it again.';
}

/// A confirmation of a transaction that can no longer be sent: what was
/// prepared was let go, as after a node refused it, or it expired before a
/// block held it. Nothing of it can still be mined.
class ZcashSendNotSentException implements Exception {
  const ZcashSendNotSentException({this.expired = false});

  /// Whether it expired before a block held it.
  final bool expired;

  @override
  String toString() => expired
      ? 'This transaction expired before a block held it, so it was not '
            'sent, and can no longer be. Its funds are free again. Go back '
            'and prepare it again.'
      : 'This transaction can no longer be sent. Go back and prepare it '
            'again.';
}

/// The app is set to sync on Wi-Fi only, and the device is not on Wi-Fi.
class ZcashWifiOnlyException implements Exception {
  const ZcashWifiOnlyException();

  @override
  String toString() =>
      'This app is set to sync on Wi-Fi only. Connect to Wi-Fi to sync this '
      'wallet.';
}

/// What became of a transaction once it was handed to a node.
enum _Handed { sent, unanswered, expired }

typedef _ShownInBuild = ({
  ZcashOrchardMigration migration,
  Map<ZcashMovablePool, Amount> movable,
});

class ZcashWallet extends Bip39Wallet<Zcash> {
  /// Takes the coin where other wallets take its network: regtest is a
  /// [Zcash] on the test network, which the network alone does not identify.
  ZcashWallet(super.cryptoCurrency);

  ZcashAccountSessionFactory _accountSessionFactory = (network) =>
      ZcashAccountSession(network: network);
  ZcashAccountSession? _accountSession;

  /// The proxy [_accountSession] connects through. Null for a direct
  /// connection.
  ZcashProxy? _route;

  /// Whether the last connection was refused a way to the node: any way
  /// that opens later is a change, which connects again.
  bool _routeRefused = false;
  ZcashProxy? Function(NodeModel node)? _routeOverride;
  final _torSubscriptions = <StreamSubscription<dynamic>>[];
  ZcashWalletStateController? _stateController;
  Future<ZcashWalletStateController>? _openingStateController;
  ZcashEncryptedWalletStateStore? _stateStore;
  ZcashEncryptedPendingSendStore? _pendingSendStore;
  ZcashWalletSendService _sendService =
      const ZcashProductionWalletSendService();
  ZcashSaplingParameterResolver _saplingParameterResolver =
      _downloadedSaplingParameters;

  /// How many bytes of a download of the Sapling parameters have come, or
  /// null while none goes on, and how many it has.
  ValueListenable<int?> _saplingReceived =
      ZcashSaplingParameters.instance.progress;
  int _saplingBytes = ZcashSaplingParameters.instance.totalBytes;

  /// The parameters from the app's cache, downloaded first when a wallet's
  /// creation did not already fetch them (see [ZcashSaplingParameters]).
  static Future<zcash.SaplingProvingParameters>
  _downloadedSaplingParameters() async {
    try {
      return await ZcashSaplingParameters.instance.resolve();
    } catch (e, s) {
      Logging.instance.w(
        'The Sapling parameters are not available',
        error: e,
        stackTrace: s,
      );
      throw ZcashSaplingParametersUnavailableException(
        ZcashSaplingParameters.describe(e),
      );
    }
  }

  final _sendMutex = Mutex();

  /// The transactions the last refresh, or the sync of a confirmation,
  /// found in blocks, by lower-case txid, and the tip it read them at. Null
  /// until one since the wallet was opened.
  ({Set<String> mined, int height})? _knownHistory;

  /// The height each send was last handed to a node at by a refresh, by
  /// lower-case txid: see
  /// [ZcashProductionWalletSendService.sendsToHandAgain].
  final _handedAt = <String, int>{};

  ZcashPreparedWalletSend? _preparedSend;
  ZcashPreparedWalletSend? _cancellingSend;

  /// The connection [_preparedSend] was prepared over.
  ZcashAccountSession? _preparedSession;
  int? _regtestNu63ActivationHeight;
  String? _ufvk;
  String? _accountFingerprint;
  zcash.ZcashAccountMetadata? _accountMetadata;
  zcash.ZcashViewingKeys? _viewingKeys;
  List<zcash.ZcashTransparentReceiver> _additionalTransparentReceivers =
      const [];
  ZcashTransparentReceiverDiscovery? _transparentReceiverDiscovery;

  /// What [init] opened, or null once [exit] closed it: see [_storeRows].
  Object? _opened = Object();
  bool get _exited => _opened == null || _applicationLocked;
  static bool _applicationLocked = false;
  static final _openWallets = <WeakReference<ZcashWallet>>{};
  late final _registration = WeakReference<ZcashWallet>(this);

  /// Revoke both transports synchronously. Let a live attempt finish its
  /// receipt before revoking access to the database containing that receipt.
  ///
  /// The proof of a migration step can take minutes and cannot be stopped.
  /// It is not waited for: its database is closed once it ends, and what
  /// opens that database after an unlock waits for that.
  static Future<void> lockApplication() async {
    _applicationLocked = true;
    final wallets = [for (final entry in _openWallets.toList()) ?entry.target];
    try {
      await Future.wait([for (final wallet in wallets) wallet._suspend()]);
    } finally {
      final closed = ZcashWalletDatabase.lockApplication();
      if (_building.isNotEmpty) {
        unawaited(
          closed.catchError((Object e, StackTrace s) {
            Logging.instance.w(
              'A Zcash wallet database was not closed after a proof',
              error: e,
              stackTrace: s,
            );
          }),
        );
      } else {
        await closed;
      }
    }
  }

  Future<void> _suspend() async {
    // The refresh that this ends did not fail: no view is told that it did.
    doNotFireRefreshEvents = true;
    if (refreshMutex.isLocked) _syncOwed = true;
    _accountSession?.invalidateDispatch();
    _changingNode = null;
    final migration = _suspendMigration();
    final closed = _closeAccountSession();
    final released = _releaseOrphanedPrepared();
    await Future.wait([
      migration,
      closed,
      // A rescan holds the send lock until the step that is built is done.
      if (!_building.containsKey(this)) released,
    ]);
  }

  static void unlockApplication() {
    ZcashWalletDatabase.unlockApplication();
    _applicationLocked = false;
    for (final entry in _openWallets.toList()) {
      if (entry.target case final wallet?) unawaited(wallet._resume());
    }
  }

  /// Whether the app lock ended a sync, or one was asked for while the app was
  /// locked, that [_resume] has yet to make up for.
  bool _syncOwed = false;

  /// The syncs of the wallets that are not kept syncing, which [_resume] runs
  /// one after another, as the app does when it starts.
  static final _resuming = Mutex();

  /// Syncs a wallet that is kept syncing, or that is owed a sync. One that is
  /// only open is left alone.
  Future<void> _resume() async {
    // The refresh that the lock ended may still be on its way out.
    await refreshMutex.protect(() async {});
    if (_exited) return;
    doNotFireRefreshEvents = false;
    if (shouldAutoSync) return refresh();
    await _resuming.protect(() async {
      if (_syncOwed && !_exited) await refresh();
    });
  }

  Future<void>? _exiting;

  /// The sync of the refresh in progress. [updateChainHeight] starts each
  /// refresh (see [Wallet.refresh]) and syncs. The transaction and balance
  /// updates that follow use its result and do not sync again.
  ZcashWalletSnapshot? _refreshSnapshot;

  /// When [_reportScanProgress] last reported.
  DateTime? _scanProgressReported;

  /// The highest share of the refresh in progress that this wallet reported.
  /// The steps that follow a long scan report the fixed figures of every
  /// coin's refresh, below the share the scan reached: the network settings
  /// view shows this one then, so that its bar does not go back.
  double get highestRefreshPercent => _highestRefreshPercent;
  double _highestRefreshPercent = 0;

  @override
  Future<void>? beforeRefresh() {
    _highestRefreshPercent = 0;
    return null;
  }

  void _fireRefreshPercent(double fraction) {
    if (fraction > _highestRefreshPercent) _highestRefreshPercent = fraction;
    GlobalEventBus.instance.fire(
      RefreshPercentChangedEvent(fraction, walletId),
    );
  }

  /// Report new blocks to a send waiting for refresh.
  void Function(int scannedBlocks, int totalBlocks)? _waitingForSync;

  final _preparationProgress = ValueNotifier<String?>(null);
  ZcashPreparationCancellation? _preparation;

  /// Progress while syncing new blocks, downloading parameters, or proving.
  ValueListenable<String?> get preparationProgress => _preparationProgress;

  /// Stops waiting for sync or proof. A late proposal is discarded.
  void cancelPreparation() => _preparation?.cancel();

  ZcashMemoReader? _memoReader;

  /// Replaces the wallet's database for the memos of a transaction.
  @visibleForTesting
  void configureMemoReader(ZcashMemoReader reader) => _memoReader = reader;

  /// The lookups under way, by lower-case txid and the height they were
  /// asked with, so that details opened twice at once ask and read once.
  final _memoLookups = <(String, int?), Future<String?>>{};

  /// The memo of the transaction [txid], or null when it has none that the
  /// wallet can read.
  ///
  /// A payment the wallet made has its memo on file with the send. For
  /// another transaction that is in a block, at [minedHeight], the wallet
  /// asks the node for the transaction, unless its database has it, and the
  /// database reads the memos of the outputs its viewing key opens. The
  /// request tells the node which transaction is looked at, so it is made
  /// from here, when the user opens that transaction, and once: the wallet's
  /// database, which is encrypted, keeps the transaction. No memo is written
  /// to Isar, which is not encrypted, or kept in memory, which the lock of the
  /// app does not clear.
  ///
  /// What it returns is the text [joinZcashMemos] makes of the memos.
  Future<String?> memoOf(String txid, {int? minedHeight}) {
    final lookup = (txid.toLowerCase(), minedHeight);
    // A block body: a whenComplete callback that returned the removed
    // future would wait for the future it completes.
    return _memoLookups[lookup] ??= _lookUpMemo(lookup.$1, minedHeight)
        .whenComplete(() {
          _memoLookups.remove(lookup);
        });
  }

  Future<String?> _lookUpMemo(String key, int? minedHeight) async {
    try {
      final known = await _memoOnFile(key);
      if (known != null) return known.isEmpty ? null : known;
      if (minedHeight == null) return null;
      final request = <String, Object?>{
        'op': 'memos',
        'txid': key,
        'height': minedHeight,
      };
      final read =
          _memoReader ??
          (request) => _fromFile((store) => store.invoke(request));
      var reply = await read(request);
      // A transaction that pays no shielded note is not in the database, and
      // has no memo for the wallet.
      if (reply['mined'] != true) return null;
      if (reply['known'] != true) {
        if (_exited || !await _mayAskFor(key)) return null;
        // Not next to a broadcast of the migration.
        await _handingOver;
        // Over the wallet's connection, which this opens when the wallet was
        // opened a moment ago and has none yet.
        final hex = await _seenByNode(locked: false, () async {
          await _synchronizer();
          return _requireAccountSession().transactionHex(key);
        });
        // A wallet that was closed, to be deleted for instance, is not
        // opened again.
        if (_exited) return null;
        reply = await read({...request, 'transaction': hex});
        // A rewind took it out of the database during the request.
        if (reply['mined'] != true || reply['known'] != true) return null;
      }
      final memo = joinZcashMemos(
        (reply['memos'] as List).cast<String>().map(zcashMemoText),
      );
      return memo.isEmpty ? null : memo;
    } catch (e, s) {
      // The transaction is shown without it, and asked for again when it
      // is next opened.
      Logging.instance.w(
        '$runtimeType could not read the memo of a transaction',
        error: e,
        stackTrace: s,
      );
      return null;
    }
  }

  /// The memo on file for [txid]: that of the send the wallet made. Empty
  /// when the transaction has none, and null when the file does not say.
  Future<String?> _memoOnFile(String txid) => _fromFile((store) async {
    if (await _loadSend(store, txid) case final send?) {
      return joinZcashMemos([
        for (final payment in send.payments) zcashMemoText(payment.memoHex),
      ]);
    }
    // A move has none. A step of a migration went to the node on a circuit
    // of its own, and asking for it would tie it to this wallet.
    if ((await store.loadMoves()).containsKey(txid)) return '';
    return null;
  });

  /// What [read] finds in the wallet's encrypted database. The details of a
  /// trade open without its wallet, which was closed when the user left it:
  /// what is on file is read all the same.
  ///
  /// All that read the file share one handle, and closing it takes it from
  /// each of them. So an [exit] that waits for a send ends first, one is read
  /// at a time, and a wallet that is open closes the handle itself.
  Future<T> _fromFile<T>(
    Future<T> Function(ZcashEncryptedPendingSendStore store) read,
  ) => _fileReads.protect(() async {
    try {
      await _exiting;
    } catch (_) {
      // The exit reports its own failure.
    }
    final open = _newPendingSendStore;
    if (open == null) throw StateError('The Zcash wallet was not opened');
    final store = open();
    try {
      return await read(store);
    } finally {
      if (_opened == null && _exiting == null) await store.close();
    }
  });

  final _fileReads = Mutex();
  ZcashEncryptedPendingSendStore Function()? _newPendingSendStore;

  /// Whether the node may be asked for the transaction [txid]. Not when the
  /// wallet's database does not list it, as before the first sync and during
  /// a rescan, or when it has the shape of a step of a ZIP 318 migration: one
  /// that is not on file, as after a restore, has no memo either.
  ///
  /// The scan goes up from the restore height and leaves no gap: what a
  /// listed transaction spent is known, unless it is from before that height.
  Future<bool> _mayAskFor(String txid) async {
    final state = (await _stateStore?.load())?.syncState;
    if (state == null) return false;
    for (final entry in state.history().entries) {
      if (entry.txid.toLowerCase() != txid) continue;
      return !ZcashStackStateMapper.isUnrecordedOrchardTransfer(
            entry,
            entry.ironwoodReceived ??
                ZcashWalletSnapshot.ironwoodReceivedOf(
                  state,
                )[entry.protocolTxid],
            network: cryptoCurrency.nativeNetwork.ffiLabel,
          ) &&
          !ZcashStackStateMapper.isUnrecordedOrchardPreparation(
            entry,
            _zip318Parameters.nu63ActivationHeight,
            network: cryptoCurrency.nativeNetwork.ffiLabel,
          );
    }
    return false;
  }

  @override
  int get isarTransactionVersion => 2;

  @override
  bool get supportsMultiRecipient => true;

  @visibleForTesting
  int get accountSessionGeneration => _accountSession?.generation ?? 0;

  /// Whether the device is on Wi-Fi, see [_requireWifi].
  Future<bool> Function() _onWifi = () async =>
      (await Connectivity().checkConnectivity()).contains(
        ConnectivityResult.wifi,
      );

  /// Whether the device is on Wi-Fi, each time its connection changes: see
  /// [_followWifi].
  Stream<bool> Function() _wifiChanges = () => Connectivity()
      .onConnectivityChanged
      .map((results) => results.contains(ConnectivityResult.wifi));
  StreamSubscription<bool>? _wifiSubscription;

  @visibleForTesting
  void configureWifi(
    Future<bool> Function() onWifi, {
    Stream<bool> changes = const Stream.empty(),
  }) {
    _onWifi = onWifi;
    _wifiChanges = () => changes;
  }

  void configureAccountSessionFactory(ZcashAccountSessionFactory factory) {
    if (_accountSession != null) {
      throw StateError('The Zcash account session is already initialized');
    }
    _accountSessionFactory = factory;
  }

  /// Replaces the choice between Tor and a direct connection, which is
  /// otherwise made from the app's Tor setting. See [torRoute].
  @visibleForTesting
  void configureRoute(ZcashProxy? Function(NodeModel node) route) {
    _routeOverride = route;
  }

  /// The proxy a connection to [node] goes through: Tor's while Tor is in
  /// use and connected, none otherwise. As for the Electrum coins, while Tor
  /// is in use and not connected the connection is direct unless the kill
  /// switch is set, and then there is none. Throws when the node's settings
  /// do not allow the way that is left.
  static ZcashProxy? torRoute({
    required NodeModel node,
    required bool useTor,
    required bool killSwitch,
    required TorConnectionStatus status,
    required ZcashProxy Function() proxy,
  }) {
    final allowed = TorPlainNetworkOption.fromNodeData(
      node.torEnabled,
      node.clearnetEnabled,
    );
    if (useTor && status == TorConnectionStatus.connected) {
      if (!allowed.allowsTor()) {
        throw NodeTorMismatchConfigException(
          message: 'TOR enabled but node set to clearnet only',
        );
      }
      return proxy();
    }
    if (useTor && killSwitch) {
      throw const ZcashTorNotConnectedException();
    }
    if (!allowed.allowsClear()) {
      throw NodeTorMismatchConfigException(
        message: useTor
            ? 'TOR is not connected and node set to TOR only'
            : 'TOR off but node set to TOR only',
      );
    }
    return null;
  }

  ZcashProxy? _routeTo(NodeModel node) {
    if (_routeOverride case final route?) return route(node);
    final tor = TorService.sharedInstance;
    return torRoute(
      node: node,
      useTor: AppConfig.hasFeature(AppFeature.tor) && prefs.useTor,
      killSwitch: prefs.torKillSwitch,
      status: tor.status,
      proxy: tor.getProxyInfo,
    );
  }

  /// Follows the app's Tor setting, its kill switch and Tor's connection
  /// from here to the wallet's exit.
  void _followTor() {
    if (_torSubscriptions.isNotEmpty) return;
    final bus = GlobalEventBus.instance;
    _torSubscriptions.addAll([
      bus.on<TorPreferenceChangedEvent>().listen((_) => _routeChanged()),
      bus.on<TorConnectionStatusChangedEvent>().listen((event) {
        if (event.newStatus != TorConnectionStatus.connecting) _routeChanged();
      }),
    ]);
    // The kill switch fires no event: the settings tell their listeners
    // when any of them changes.
    _killSwitch = prefs.torKillSwitch;
    prefs.addListener(_killSwitchChanged);
  }

  /// The kill switch as the wallet last saw it.
  bool? _killSwitch;

  void _killSwitchChanged() {
    final killSwitch = prefs.torKillSwitch;
    if (killSwitch == _killSwitch) return;
    _killSwitch = killSwitch;
    _routeChanged();
  }

  /// The reconnection and sync that follow a change of the way to the node.
  Future<void>? _rerouting;

  /// Tor or its kill switch was switched on or off, or Tor connected or lost
  /// its connection.
  /// When the node is to be reached another way now, the connection is
  /// closed at once, so that no further request goes the old way, and the
  /// refresh this starts connects the new way.
  void _routeChanged() {
    if (_exited || _accountSession == null) return;
    try {
      if (!_routeRefused && _routeTo(getCurrentNode()) == _route) return;
    } catch (_) {
      // No way is allowed now: the refresh reports why.
    }
    late final Future<void> rerouting;
    rerouting = _rerouting =
        () async {
          try {
            // This also stops a scan that is under way.
            await _closeAccountSession();
            await _releaseOrphanedPrepared();
            // The refresh that scan was part of ends first: one that is asked
            // for while another runs does nothing.
            await refreshMutex.protect(() async {});
            if (!_exited) await refresh();
          } catch (e, s) {
            Logging.instance.w(
              '$runtimeType could not reconnect after a change of Tor',
              error: e,
              stackTrace: s,
            );
          }
        }().whenComplete(() {
          if (identical(_rerouting, rerouting)) _rerouting = null;
        });
    unawaited(rerouting);
  }

  @visibleForTesting
  ZcashDatabaseCall? deliveryOverride;

  /// The sends the wallet submitted. An error is never an empty answer: a
  /// send that is not known would show its notes as free.
  Future<List<zcash.ZcashWalletSend>> _loadSends([
    ZcashEncryptedPendingSendStore? store,
  ]) async =>
      await (store ?? _pendingSendStore)?.loadSends(deliveryOverride) ??
      const [];

  /// The send [txid] if the wallet submitted it.
  Future<zcash.ZcashWalletSend?> _loadSend(
    ZcashEncryptedPendingSendStore store,
    String txid,
  ) async =>
      (await _loadSends(store))
          .where((send) => send.txid.toLowerCase() == txid.toLowerCase())
          .firstOrNull;

  @visibleForTesting
  ZcashEncryptedWalletStateStore Function(ZcashEncryptedWalletStateStore)?
  stateStoreOverride;

  void configureSendService(ZcashWalletSendService service) {
    if (_stateController != null || _preparedSend != null) {
      throw StateError('The Zcash send service is already in use');
    }
    _sendService = service;
  }

  /// [received] and [totalBytes] tell what [resolver] has downloaded.
  void configureSaplingParameterResolver(
    ZcashSaplingParameterResolver resolver, {
    ValueListenable<int?>? received,
    int? totalBytes,
  }) {
    if (_stateController != null || _preparedSend != null) {
      throw StateError(
        'The Zcash Sapling parameter resolver is already in use',
      );
    }
    _saplingParameterResolver = resolver;
    if (received != null) _saplingReceived = received;
    if (totalBytes != null) _saplingBytes = totalBytes;
  }

  void configureRegtestConsensus({required int nu63ActivationHeight}) {
    if (cryptoCurrency.nativeNetwork != zcash.ZcashNetwork.regtest) {
      throw StateError('Custom Zcash activation heights are regtest-only');
    }
    if (nu63ActivationHeight < 2) {
      throw ArgumentError.value(
        nu63ActivationHeight,
        'nu63ActivationHeight',
        'must stage NU6.3 above genesis',
      );
    }
    if (_stateController != null || _preparedSend != null) {
      throw StateError('Configure Zcash regtest consensus before sync or send');
    }
    _regtestNu63ActivationHeight = nu63ActivationHeight;
  }

  @override
  FilterOperation? get changeAddressFilterOperation => null;

  @override
  FilterOperation get receivingAddressFilterOperation =>
      FilterGroup.and(standardReceivingAddressFilters);

  @override
  Future<void> init({bool? isRestore}) async {
    // An exit that is still closing the connection finishes first, so that it
    // cannot close what this opens. The wallet views do not wait for the exit
    // they start.
    if (_exiting case final exiting?) {
      try {
        await exiting;
      } catch (_) {
        // The exit reports its own failure.
      }
    }
    // Opening a wallet that was closed with [exit] makes it usable again.
    if (_applicationLocked) throw StateError('The wallet is locked');
    final opened = _opened ??= Object();
    doNotFireRefreshEvents = false;
    // Include initialization in the lock fence. Failed opens must not
    // keep a wallet alive solely because it registered here.
    _openWallets.removeWhere((entry) => entry.target == null);
    _openWallets.add(_registration);
    _knownHistory = null;
    _migrationReconciledSinceOpen = false;
    _migrationSyncedAt = null;
    _syncedSinceOpen = false;
    _followTor();
    if (info.restoreHeight < 1 && isRestore == true) {
      throw StateError(
        'Restoring Zcash requires an explicit positive block height; '
        'a missing birthday must not skip wallet history',
      );
    }
    zcash.requireProductionWalletNativeCapabilities(zcash.nativeCapabilities());
    final seed = zcash.nativeMnemonicToSeed(
      await getMnemonic(),
      passphrase: await getMnemonicPassphrase(),
    );
    final derived = await zcash.deriveAddress(
      seedHex: seed.seedHex,
      network: cryptoCurrency.nativeNetwork,
    );
    final metadata = zcash.deriveNativeAccountMetadata(
      seedHex: seed.seedHex,
      network: cryptoCurrency.nativeNetwork,
    );
    final viewingKeys = zcash.deriveNativeViewingKeys(
      seedHex: seed.seedHex,
      network: cryptoCurrency.nativeNetwork,
    );
    _ufvk = metadata.ufvk;
    _accountFingerprint = metadata.fingerprint;
    _accountMetadata = metadata;
    _viewingKeys = viewingKeys;
    // Open by wallet identity before contacting the node.
    final root = await StackFileSystem.applicationRootDirectory();
    final network = cryptoCurrency.nativeNetwork.ffiLabel;
    final fingerprint = metadata.fingerprint;
    _stateStore = ZcashEncryptedWalletStateStore(
      path: zcashWalletPersistencePath(
        applicationRoot: root,
        walletId: walletId,
        suffix: zcashWalletDatabaseSuffix,
      ),
      walletId: walletId,
      network: network,
      accountFingerprint: fingerprint,
      regtestNu63ActivationHeight: _regtestNu63ActivationHeight,
      secureStorage: secureStorageInterface,
    );
    assert(() {
      if (stateStoreOverride case final wrap?) _stateStore = wrap(_stateStore!);
      return true;
    }());
    _newPendingSendStore = () => ZcashEncryptedPendingSendStore(
      path: zcashWalletPersistencePath(
        applicationRoot: root,
        walletId: walletId,
        suffix: zcashWalletDatabaseSuffix,
      ),
      walletId: walletId,
      network: network,
      accountFingerprint: fingerprint,
      regtestNu63ActivationHeight: _regtestNu63ActivationHeight,
      secureStorage: secureStorageInterface,
    );
    _pendingSendStore = _newPendingSendStore!();
    final transparentDiscovery = ZcashTransparentReceiverDiscovery(
      network: cryptoCurrency.nativeNetwork,
      viewingKeys: viewingKeys,
    );
    _transparentReceiverDiscovery = transparentDiscovery;
    final transparentAddress = derived.transparentAddress;
    if (metadata.hasTransparent && transparentAddress == null) {
      throw StateError('Zcash account has no transparent UA receiver');
    }
    if (transparentAddress case final address?) {
      final externalViewingKey = viewingKeys.transparent.externalIvk;
      if (externalViewingKey == null || externalViewingKey.isEmpty) {
        throw StateError('Zcash account has no external transparent IVK');
      }
      final derivedAddress = zcash.deriveNativeTransparentAddressFromViewingKey(
        viewingKeyHex: externalViewingKey,
        network: cryptoCurrency.nativeNetwork,
        childIndex: derived.nextValidIndex,
        scope: zcash.ZcashTransparentKeyScope.external,
      );
      if (derivedAddress != address) {
        throw StateError(
          'Zcash UA transparent receiver does not match its viewing key',
        );
      }
      final defaultAddress = viewingKeys.transparent.defaultExternalAddress;
      final receivers = <String, zcash.ZcashTransparentReceiver>{
        for (final receiver in transparentDiscovery.initialReceivers())
          if (receiver.address != defaultAddress) receiver.address: receiver,
      };
      if (address != defaultAddress) {
        receivers[address] = zcash.ZcashTransparentReceiver(
          address: address,
          scope: zcash.ZcashTransparentReceiverScope.external,
          childIndex: derived.nextValidIndex,
        );
      }
      _additionalTransparentReceivers = receivers.values.toList();
    }
    final existing = await getCurrentReceivingAddress();
    final cached = info.cachedReceivingAddress;
    if ((existing != null && existing.value != derived.ua) ||
        (cached.isNotEmpty && cached != derived.ua)) {
      throw StateError('Zcash wallet address does not match the saved wallet');
    }
    final receiverRows = _receiverRows(derived);
    final persisted = await mainDB.getAddresses(walletId).findAll();
    for (final expected in receiverRows) {
      final sameSlot = persisted.where(
        (address) =>
            address.type == expected.type &&
            address.subType == expected.subType &&
            address.derivationIndex == expected.derivationIndex,
      );
      if (sameSlot.isNotEmpty &&
          sameSlot.every((address) => address.value != expected.value)) {
        throw StateError(
          'Zcash wallet receiver does not match the saved wallet',
        );
      }
    }
    await _storeRows(opened, () => mainDB.updateOrPutAddresses(receiverRows));
    if (info.restoreHeight < 1 && isRestore == false) {
      // A new wallet has no history to find, so it scans from the block after
      // the current tip. This is the only network use in init: a wallet that
      // already has a birthday opens offline and connects on its first sync.
      try {
        final readiness = await _replaceConfiguredNode();
        if (readiness.tipHeight >= ZcashAccountSession.maximumBlockHeight) {
          throw StateError(
            'The Zcash lightwalletd tip cannot produce a bounded wallet '
            'birthday',
          );
        }
        await _storeRows(
          opened,
          () => info.updateRestoreHeight(
            newRestoreHeight: readiness.tipHeight + 1,
            isar: mainDB.isar,
          ),
        );
        await _initializeStateController(_requireAccountSession());
      } catch (_) {
        await _closeAccountSession();
        rethrow;
      }
    }
    await _storeRows(opened, super.init);
  }

  @override
  Future<void> checkSaveInitialReceivingAddress() async {}

  @override
  Future<TxData> prepareSend({required TxData txData}) {
    final cancellation = _preparation = ZcashPreparationCancellation();
    return () async {
      await _waitForMigration(cancellation);
      await _fetchSaplingParametersFor(txData, cancellation);
      return _refusingOutsideIronwood(() => _prepareSend(txData, cancellation));
    }().whenComplete(() {
      if (identical(_preparation, cancellation)) {
        _preparation = null;
        _preparationProgress.value = null;
      }
    });
  }

  // The forms pass a plain address even when it came from an invoice.
  // Only Send all allows the fee to come out of the amount. A ZIP 321
  // request passed directly with its own amount always asks for that sum.
  bool _sendAll(TxData txData, List<TxRecipient> recipients) =>
      txData.zcashSendAll &&
      recipients.length == 1 &&
      recipients.single.amount.raw == info.cachedBalance.spendable.raw &&
      !recipients.single.address.toLowerCase().startsWith('zcash:');

  /// [prepare], whose refusal of a payment for notes it does not hold is
  /// told as a [ZcashFundsOutsideIronwoodException] when what moves of the
  /// wallet's funds in other pools bring would cover it: a send spends
  /// Ironwood funds only, and the user is told to move them, and not to wait
  /// for confirmations. When Ironwood funds that wait for confirmations
  /// would cover it, the refusal stays, and says to wait for them. When no
  /// funds wait for confirmations, it is told as a
  /// [ZcashFundsShortException], which does not mention them.
  Future<TxData> _refusingOutsideIronwood(
    Future<TxData> Function() prepare,
  ) async {
    try {
      return await prepare();
    } on ZcashNotesShortException catch (error) {
      // Not the balance on file, which a refresh writes: a send just made
      // holds its notes already, and its change waits.
      final persisted = await _stateStore?.load();
      if (persisted == null) rethrow;
      final balance = await _balanceOf(ZcashWalletSnapshot.of(persisted));
      final pending = balance.pendingSpendable.raw.toInt();
      // Funds that wait for confirmations, taken as one note, would cover
      // it: a move would be mined no sooner, and then wait as long.
      if (error.coveredWith([pending])) rethrow;
      final movable = await _movableValues(persisted);
      final fees = _feesAt(persisted.observedChainHeight);
      final moves = [
        for (final MapEntry(key: pool, value: inputs) in movable.entries)
          ZcashProductionWalletSendService.moveAmounts(
            pool,
            inputs,
            fees: fees,
          ),
      ];
      // A migration of the Orchard funds brings what its transfers move,
      // which leaves their fees and what is too little to move in Orchard.
      var transfers = const <zcash.Zip318PlannedTransfer>[];
      try {
        transfers = _planOrchardMigration(persisted).plan.transfers;
      } on ZcashMoveException {
        // Nothing of it can be moved now.
      }
      // The fees of the moves and of the send are paid from the funds.
      final moved = [
        for (final move in moves) ...move.moved,
        for (final transfer in transfers) transfer.denominationZatoshis,
      ];
      if (error.coveredWith(moved)) {
        final orchard = _unspentOrchardNotes(persisted.syncState)
            .fold(0, (sum, note) => sum + note.value);
        throw ZcashFundsOutsideIronwoodException(
          moves.fold(orchard, (total, move) => total + move.available),
          feeShort: error.feeShort,
        );
      }
      if (pending > 0) rethrow;
      if (error.feeShort case final fee?) throw fee;
      throw ZcashFundsShortException(error.message);
    }
  }

  /// Downloads the Sapling parameters when [txData] pays a Sapling address
  /// and they are not on disk yet. The download can take minutes, so it
  /// happens before the send lock is taken and before the heights of the
  /// transaction are chosen.
  Future<void> _fetchSaplingParametersFor(
    TxData txData,
    ZcashPreparationCancellation cancellation,
  ) async {
    // A payment that the wallet cannot spend with the smallest fee there is
    // is refused when it is prepared, and is not kept waiting for a download
    // first. The balance read here is the one the send form shows; a send it
    // does not rule out gets the parameters it needs when it is prepared, at
    // the latest.
    final recipients = txData.recipients ?? const <TxRecipient>[];
    final total = recipients.fold(
      BigInt.zero,
      (sum, recipient) => sum + recipient.amount.raw,
    );
    final spendable = info.cachedBalance.spendable.raw;
    final fees = _feesAt(_feeTip);
    final fee = BigInt.from(fees.minimum);
    final sendAll = _sendAll(txData, recipients);
    if (sendAll ? spendable <= fee : total + fee > spendable) return;
    for (final recipient in recipients) {
      final zcash.ProposalOutputPool pool;
      try {
        pool = ZcashProductionWalletSendService.outputPool(
          network: cryptoCurrency.nativeNetwork,
          recipient: _resolveStackPayment(
            address: recipient.address,
            amount: recipient.amount.raw,
            memo: null,
          ).address,
          fees: fees,
        );
      } catch (_) {
        // The send reports what is wrong with a recipient.
        continue;
      }
      if (pool == zcash.ProposalOutputPool.sapling) {
        await _downloadSaplingParameters(cancellation);
        return;
      }
    }
  }

  /// The Sapling parameters, with their download shown while the
  /// preparation of [cancellation] waits for it. A preparation that is
  /// cancelled stops waiting and showing it at once, and the download goes
  /// on for the next.
  Future<zcash.SaplingProvingParameters> _downloadSaplingParameters(
    ZcashPreparationCancellation cancellation,
  ) async {
    final total = _saplingBytes;
    var shown = false;
    void show() {
      final received = _saplingReceived.value;
      if (received == null || !identical(_preparation, cancellation)) return;
      shown = true;
      String megabytes(int bytes) => (bytes / 1000000).toStringAsFixed(0);
      _preparationProgress.value =
          'Downloading the Sapling parameters: '
          '${megabytes(received.clamp(0, total))} of ${megabytes(total)} MB';
    }

    final received = _saplingReceived..addListener(show);
    try {
      show();
      return await cancellation.stopWaitingFor(_saplingParameterResolver());
    } finally {
      received.removeListener(show);
      if (shown && identical(_preparation, cancellation)) {
        _preparationProgress.value = null;
      }
    }
  }

  Future<TxData> _prepareSend(
    TxData txData,
    ZcashPreparationCancellation cancellation,
  ) => _sendMutex.protect(() async {
    cancellation.check();
    final recipients = txData.recipients;
    if (recipients == null || recipients.isEmpty) {
      throw ArgumentError('Zcash requires at least one recipient');
    }
    final sendAll = _sendAll(txData, recipients);
    var total = BigInt.zero;
    final resolved = <({String address, BigInt amount, Uint8List? memo})>[];
    for (final requested in recipients) {
      if (requested.isChange ||
          requested.amount.fractionDigits != cryptoCurrency.fractionDigits ||
          requested.amount.raw <= BigInt.zero ||
          requested.amount.raw > BigInt.from(zcash.maxMoneyZatoshis)) {
        throw ArgumentError('Invalid Zcash recipient amount');
      }
      total += requested.amount.raw;
      if (total > BigInt.from(zcash.maxMoneyZatoshis)) {
        throw ArgumentError('Zcash recipient total exceeds MAX_MONEY');
      }
      resolved.add(
        _resolveStackPayment(
          address: requested.address,
          amount: requested.amount.raw,
          memo: txData.memo,
        ),
      );
    }
    // One memo cannot be assigned to several recipients, and the preview of
    // several shows none, also not one that a recipient's own URI brings.
    if (resolved.length > 1 && resolved.any((e) => e.memo != null)) {
      throw ArgumentError('A Zcash memo needs a single recipient');
    }
    final prepared = await _prepareLocked(
      payments: [
        for (final payment in resolved)
          ZcashSendPayment(
            recipient: payment.address,
            amountZatoshis: payment.amount.toInt(),
            memo: payment.memo,
          ),
      ],
      sendAll: sendAll,
      cancellation: cancellation,
      onSyncProgress: (scannedBlocks, totalBlocks) {
        cancellation.check();
        _preparationProgress.value =
            'Read $scannedBlocks of $totalBlocks blocks';
      },
    );
    final outputs = prepared.paymentOutputs;
    if (outputs.length != recipients.length ||
        (!sendAll &&
            outputs.indexed.any(
              (entry) =>
                  BigInt.from(entry.$2.amountZatoshis) !=
                  recipients[entry.$1].amount.raw,
            ))) {
      await _releaseCurrentPrepared();
      throw const ZcashAmountShortException();
    }
    return txData.copyWith(
      raw: prepared.transactionHex,
      txid: prepared.txid,
      fee: _amount(prepared.feeZatoshis),
      memo: outputs.length == 1 ? _memoText(outputs.single.memo) : txData.memo,
      recipients: [
        for (var index = 0; index < outputs.length; index++)
          recipients[index].copyWith(
            address: outputs[index].encodedRecipient,
            amount: _amount(outputs[index].amountZatoshis),
          ),
      ],
      vExtraData: _preparedDigest(prepared),
    );
  });

  /// Syncs, then prepares [payments], or a move of the funds of [moveFrom]
  /// to Ironwood, and keeps the result as the wallet's one prepared
  /// transaction. Call under [_sendMutex].
  Future<ZcashPreparedWalletSend> _prepareLocked({
    required List<ZcashSendPayment> payments,
    ZcashMovablePool? moveFrom,
    Set<String>? moveOnlyOutpoints,
    bool sendAll = false,
    void Function(int scannedBlocks, int totalBlocks)? onSyncProgress,
    required ZcashPreparationCancellation cancellation,
  }) async {
    // A step can have begun during a download of the Sapling parameters.
    _refuseWhileBuilding();
    // Cancellation stops this caller waiting for the shared refresh.
    _waitingForSync = onSyncProgress;
    final ZcashWalletSnapshot snapshot;
    final ZcashWalletStateController controller;
    try {
      controller = await cancellation.stopWaitingFor(
        _seenByNode(locked: false, _synchronizer),
      );
      snapshot = await cancellation.stopWaitingFor(
        _seenByNode(locked: false, controller.refresh),
      );
    } finally {
      _waitingForSync = null;
    }
    final session = _requireAccountSession();
    final generation = session.generation;
    final syncClient = session.syncClient;
    final stateStore = _stateStore;
    final pendingStore = _pendingSendStore;
    if (syncClient == null || stateStore == null || pendingStore == null) {
      throw StateError('Zcash send requires an initialized sync session');
    }
    final persisted = await stateStore.load();
    if (persisted == null ||
        persisted.observedChainHeight != snapshot.chainHeight) {
      throw StateError('Zcash sync state is unavailable or not current');
    }
    final unifiedAddress = await _unifiedAddress();
    final seed = zcash.nativeMnemonicToSeed(
      await getMnemonic(),
      passphrase: await getMnemonicPassphrase(),
    );
    await _releaseCurrentPrepared();
    final sends = await _loadSends(pendingStore);
    final prepared = await _sendService.prepare(
      ZcashSendPreparationRequest(
        network: cryptoCurrency.nativeNetwork,
        sessionGeneration: generation,
        state: persisted.syncState,
        pendingSends: sends,
        database: deliveryOverride ?? pendingStore.invoke,
        seedHex: seed.seedHex,
        unifiedAddress: unifiedAddress,
        payments: payments,
        targetHeight: snapshot.chainHeight + 1,
        // The heights chosen here can call for a Sapling output that the
        // check before the lock did not: that download is shown as well.
        resolveSaplingProvingParameters: () =>
            _downloadSaplingParameters(cancellation),
        sendAll: sendAll,
        regtestNu63ActivationHeight: _regtestNu63ActivationHeight,
        moveFrom: moveFrom,
        moveOnlyOutpoints: moveOnlyOutpoints,
        unavailableOutpoints: await _unavailableOutpointsAt(
          snapshot.chainHeight,
        ),
        onSyncProgress: onSyncProgress,
        onProving: () => _preparationProgress.value = 'Proving the transaction',
        cancellation: cancellation,
      ),
    );
    _preparedSend = prepared;
    _preparedSession = session;
    // Cancelled as it was made, or prepared on a connection that is gone, on
    // which it cannot be sent: what was signed goes before the send lock is
    // released.
    if (cancellation.isCancelled || !_preparedSessionCurrent(prepared)) {
      await _releaseCurrentPrepared();
      cancellation.check();
      throw StateError(
        'The app was locked, or its connection to the node changed, while the '
        'transaction was prepared. Prepare it again.',
      );
    }
    return prepared;
  }

  /// What the wallet holds outside Ironwood, by pool, that
  /// [prepareMoveToIronwood] can move there, as of the last sync. A send
  /// spends Ironwood funds only.
  Future<Map<ZcashMovablePool, Amount>> movableFunds() async =>
      _building[this]?.movable ??
      await _movableFunds(await _stateStore?.load());

  Future<Map<ZcashMovablePool, Amount>> _movableFunds(
    ZcashPersistedWalletState? persisted,
  ) async {
    final values = await _movableValues(persisted);
    final fees = _feesAt(persisted?.observedChainHeight ?? _feeTip);
    return values.map(
      (pool, inputs) => MapEntry(
        pool,
        _amount(
          ZcashProductionWalletSendService.moveAmounts(
            pool,
            inputs,
            fees: fees,
          ).available,
        ),
      ),
    );
  }

  /// The worth of each note or coin of each pool that
  /// [prepareMoveToIronwood] can move, largest first, as of the last sync.
  Future<Map<ZcashMovablePool, List<int>>> _movableValues([
    ZcashPersistedWalletState? persisted,
  ]) async {
    persisted ??= await _stateStore?.load();
    if (persisted == null) {
      return {for (final pool in ZcashMovablePool.values) pool: const <int>[]};
    }
    final height = persisted.observedChainHeight;
    final sapling = ZcashProductionWalletSendService.movableSaplingNotes(
      persisted.syncState,
      await _loadSends(),
      height,
    );
    final transparent =
        ZcashProductionWalletSendService.movableTransparentCoins(
          persisted.syncState,
          await _unavailableOutpointsAt(height),
          height,
        );
    return {
      ZcashMovablePool.sapling: [for (final note in sapling) note.value],
      ZcashMovablePool.transparent: [
        for (final coin in transparent) coin.valueZatoshis,
      ],
    };
  }

  // ---------------------------------------------------------------------
  // The migration of Orchard funds to Ironwood (ZIP 318).
  //
  // The user confirms the whole schedule once. From then on the wallet
  // works through it while it is open, in two kinds of session that never
  // overlap. A sync, the wallet's refresh, may build the next transaction
  // that is due, and keeps it on file. A broadcast, a while after a sync
  // and holding the refresh lock so that no sync runs with it, hands one
  // transaction to the node over a connection of its own, through Tor on
  // circuits of its own when Tor is on, and does nothing else.
  // ---------------------------------------------------------------------

  final _migrationMutex = Mutex();
  ZcashOrchardMigrationProposal? _preview;

  Future<void> _suspendMigration() {
    _preview = null;
    _syncedSinceOpen = false;
    _migrationSyncedAt = null;
    _migrationBroadcastTimer?.cancel();
    _migrationSession?.invalidateDispatch();
    // A send waits for the end of a broadcast's cool-down, and so does what
    // releases it here.
    _endMigrationWaits();
    if (_building.containsKey(this)) return Future.value();
    return _migrationMutex.protect(() async {});
  }

  Object? _stoppingMigration;
  final _migrationChanges = ValueNotifier<int>(0);
  Timer? _migrationBroadcastTimer;

  /// The connection of the broadcast under way, which [exit] closes.
  ZcashAccountSession? _migrationSession;

  /// The waits of [_migrationWait] under way.
  final _migrationWaits = <Completer<void>>{};
  Random _migrationRandom = Random.secure();

  /// Whether the migration was reconciled since the wallet was opened: the
  /// first time, steps that were due while it was closed move later.
  bool _migrationReconciledSinceOpen = false;

  /// When a sync last followed the migration. A broadcast hands a node
  /// nothing when that was long ago, as when the app slept after a sync and
  /// its timer fires on waking: what it would send was built for a tip of
  /// long ago, and the next sync builds it again, or moves it later.
  DateTime? _migrationSyncedAt;
  static const _migrationFreshFor = Duration(minutes: 5);
  DateTime Function() _migrationClock = DateTime.now;

  /// When the node last saw the wallet other than by a broadcast: in a
  /// refresh, or by what a send, a change of the node, a connection check or
  /// the lookup of a memo asked it, whether that worked or failed. A
  /// broadcast keeps its distance from it.
  DateTime? _seenByNodeAt;

  /// What [_seenByNode] runs that is not locked, until all of it ended.
  Future<void> _asking = Future.value();

  /// Runs [work], which asks the node something, and notes when it ended. A
  /// broadcast waits for work that is not [locked], as it holds no lock that
  /// a broadcast looks at.
  Future<T> _seenByNode<T>(Future<T> Function() work, {bool locked = true}) {
    final seen = Future.sync(work).whenComplete(() {
      _seenByNodeAt = _migrationClock();
    });
    if (!locked) {
      _asking = Future.wait([
        _asking,
        seen.then<void>((_) {}, onError: (_) {}),
      ]);
    }
    return seen;
  }

  /// The time the device was awake, which stops while it sleeps, as
  /// [_migrationClock] does not: a build the device slept through shows as
  /// the difference of the two.
  Duration Function() _migrationAwake = () => _awake.elapsed;
  static final _awake = Stopwatch()..start();

  /// Whether a refresh reached the tip since the wallet was opened: until
  /// then, what the wallet has on file is of when it was last open.
  bool _syncedSinceOpen = false;

  bool get _migrationSyncedLately {
    final at = _migrationSyncedAt;
    return at != null && _migrationClock().difference(at) <= _migrationFreshFor;
  }

  zcash.NativeZip318Engine? _migrationEngine;

  /// The seconds from a sync to the broadcast after it, at least and at
  /// most, and how long the broadcast keeps the refresh lock once it is
  /// done, so that no sync follows it at once.
  ({int fromSync, int toSync, int coolDown}) _migrationTiming = (
    fromSync: 20,
    toSync: 100,
    coolDown: 20,
  );

  /// Changes whenever the migration does, so that a view of it can read it
  /// again: a broadcast is no sync, and fires no sync event.
  ValueListenable<int> get orchardMigrationChanges => _migrationChanges;

  @visibleForTesting
  void configureOrchardMigration({
    zcash.NativeZip318Engine? engine,
    Random? random,
    ({int fromSync, int toSync, int coolDown})? timing,
    DateTime Function()? clock,
    Duration Function()? awake,
  }) {
    if (clock != null) _migrationClock = clock;
    if (awake != null) _migrationAwake = awake;
    if (engine != null) _migrationEngine = engine;
    if (random != null) _migrationRandom = random;
    if (timing != null) _migrationTiming = timing;
  }

  zcash.Zip318Parameters get _zip318Parameters =>
      zcash.Zip318Parameters.forNetwork(
        zcash.ZcashConsensusNetwork.fromJson(
          cryptoCurrency.nativeNetwork.ffiLabel,
        ),
        regtestNu63ActivationHeight: _regtestNu63ActivationHeight,
      );

  /// The unspent Orchard notes of [state] that a migration can spend.
  static List<zcash.ZcashScannedNote> _unspentOrchardNotes(
    zcash.ZcashWalletSyncState state,
  ) {
    final spent = {for (final spend in state.orchard.spends) spend.nullifier};
    return [
      for (final note in state.orchard.notes)
        if (note.nullifier != null && !spent.contains(note.nullifier)) note,
    ];
  }

  void _migrationChanged() => _migrationChanges.value++;

  /// The wallets that build a step of their migration, also as they close,
  /// each with what [orchardMigration] and [movableFunds] tell meanwhile: its
  /// database answers nothing until the proof is done.
  static final _building = <ZcashWallet, _ShownInBuild>{};

  void _refuseWhileBuilding() {
    if (!_building.containsKey(this)) return;
    throw const ZcashMoveException(
      'The wallet is building a transaction of the migration of its Orchard '
      'funds, which can take a few minutes. Try again once it is done.',
    );
  }

  /// Where the migration of the wallet's Orchard funds stands, as of the last
  /// sync. It reads no node.
  Future<ZcashOrchardMigration> orchardMigration() async {
    if (_building[this] case final shown?) return shown.migration;
    final persisted = await _stateStore?.load();
    final store = _pendingSendStore;
    if (persisted == null || store == null) {
      return const ZcashOrchardMigration(orchardZatoshis: 0, chainHeight: 0);
    }
    ZcashMigrationRecord? record;
    var unreadable = true;
    try {
      record = await store.loadOrchardMigration();
      unreadable = false;
      // The engine answers nothing while a send is handed to a node, or
      // before the first blocks are read.
      record = await _loadMigration(store);
    } on ZcashStatePersistenceException catch (e) {
      Logging.instance.w('$runtimeType could not read the migration: $e');
    }
    return _migrationStatus(persisted, record, unreadable: unreadable);
  }

  ZcashOrchardMigration _migrationStatus(
    ZcashPersistedWalletState persisted,
    ZcashMigrationRecord? record, {
    bool unreadable = false,
    bool building = false,
  }) {
    final height = persisted.observedChainHeight;
    final notes = _unspentOrchardNotes(persisted.syncState);
    final fees = _feesAt(height);
    return ZcashOrchardMigration(
      parameters: _zip318Parameters,
      transferFee: fees.transfer,
      preparationFee: fees.preparation,
      orchardZatoshis: notes.fold(0, (sum, note) => sum + note.value),
      holdsSmallestTransfer: notes.any(
        (note) =>
            note.value ==
            _zip318Parameters.maxResidualValueZatoshis + fees.transfer,
      ),
      chainHeight: height,
      record: record,
      unreadable: unreadable,
      building: building,
    );
  }

  /// Plans the migration of the wallet's confirmed Orchard funds to
  /// Ironwood as of the last sync, without a sync or a connection, so that
  /// the user can see the whole schedule before anything is sent: ZIP 318
  /// takes that as the user's consent to the amounts that cross.
  ///
  /// Throws a [ZcashMoveException] that says why when there is nothing to
  /// plan, or a transaction of an earlier plan may still be mined.
  Future<ZcashOrchardMigrationProposal> proposeOrchardMigration() =>
      _migrationMutex.protect(() async {
        final persisted = await _stateStore?.load();
        final store = _pendingSendStore;
        if (persisted == null || store == null) {
          throw const ZcashMoveException(
            'The wallet has not synced yet. Try again once it has.',
          );
        }
        _refuseUntilSynced();
        _refuseWhileUnderWay(await _loadMigration(store));
        final chainHeight = persisted.observedChainHeight;
        final (:notes, :plan, :ticket) = _planOrchardMigration(
          persisted,
          preview: true,
        );
        if (_exited || _stoppingMigration != null || _changingNode != null) {
          throw const ZcashMoveException(
            'Sync and review a new migration plan.',
          );
        }
        return _preview = ZcashOrchardMigrationProposal(
          ticket: ticket,
          noteOrder: [for (final note in notes) note.nullifier!],
          directFunding: {
            for (final i in plan.directFunding)
              notes[i].nullifier!: notes[i].value,
          },
          record: ZcashMigrationRecord.fromPlan(
            plan: plan,
            plannedAtHeight: chainHeight,
          ),
          orchardZatoshis: _unspentOrchardNotes(persisted.syncState)
              .fold(0, (sum, note) => sum + note.value),
          migratedZatoshis: plan.migratedZatoshis,
          feeZatoshis: plan.totalFeeZatoshis,
          chainHeight: chainHeight,
          parameters: _zip318Parameters,
        );
      });

  /// The confirmed Orchard notes in wallet commitment order and the
  /// migration of them that ZIP 318 plans at its tip.
  ///
  /// Throws a [ZcashMoveException] that says why when there is nothing to
  /// plan.
  ({
    List<zcash.ZcashScannedNote> notes,
    zcash.Zip318MigrationPlan plan,
    String? ticket,
  })
  _planOrchardMigration(
    ZcashPersistedWalletState persisted, {
    bool preview = false,
  }) {
    final chainHeight = persisted.observedChainHeight;
    // WalletMigration selects notes strictly above the target's ZIP 317
    // marginal fee. Keep smaller notes in the balance and out of its order.
    final marginal = _feesAt(chainHeight).marginal;
    final notes =
        _unspentOrchardNotes(persisted.syncState)
            .where(
              (note) =>
                  note.height <= chainHeight - zcashAnchorDepth &&
                  note.value > marginal,
            )
            .toList()
          ..sort(
            (a, b) => (a.commitmentPosition ?? 0).compareTo(
              b.commitmentPosition ?? 0,
            ),
          );
    if (notes.isEmpty) {
      throw const ZcashMoveException(
        'This wallet has no confirmed Orchard funds to move.',
      );
    }
    try {
      if (preview) {
        final issued = _engine.preview(chainHeight, notes);
        return (notes: notes, plan: issued.plan, ticket: issued.ticket);
      }
      return (
        notes: notes,
        ticket: null,
        plan: zcash.planNativeZip318Migration(
          network: cryptoCurrency.nativeNetwork.ffiLabel,
          noteValues: [for (final note in notes) note.value],
          tipHeight: chainHeight,
          regtestNu63ActivationHeight: _regtestNu63ActivationHeight,
        ),
      );
    } on StateError catch (e) {
      final fees = _feesAt(chainHeight);
      throw ZcashMoveException(switch (e.message) {
        final m when m.contains('nothing_to_migrate') =>
          'The Orchard funds are too little to move: a transfer moves '
              '${_formatZatoshis(_zip318Parameters.maxResidualValueZatoshis)} '
              'at least and pays a fee of '
              '${_formatZatoshis(fees.transfer)}, and the '
              'transaction that makes a note of that value pays '
              '${_formatZatoshis(fees.preparation)}.',
        final m when m.contains('unfundable_split') =>
          'The Orchard funds are spread over too many small notes: the '
              'transactions that would gather them into the note of a '
              'transfer cost more in fees than they hold. A move can be '
              'planned once the Orchard funds grow.',
        final m when m.contains('review_required') =>
          'This schedule crosses an upgrade or fee change. Wait for it to '
              'activate, then review a new plan.',
        final m when m.contains('ironwood_not_active') =>
          'The Ironwood upgrade has no activation height on this network.',
        _ => 'The move could not be planned.',
      });
    }
  }

  /// Refuses to plan before a refresh reached the tip since the wallet was
  /// opened, and while a refresh or a send runs: until then the tip on file
  /// is of when the wallet was last open, and during a scan, as after a
  /// restore, it is the height the scan started from, and the notes are
  /// those it found so far.
  void _refuseUntilSynced() {
    if (!_syncedSinceOpen) {
      throw const ZcashMoveException(
        'The wallet has not synced since it was opened. Try again once it '
        'has.',
      );
    }
    if (refreshMutex.isLocked || _sendMutex.isLocked) {
      throw const ZcashMoveException(
        'The wallet is syncing or sending. Try again once it is done.',
      );
    }
  }

  /// Refuses a new plan while [record] has a transaction that may still be
  /// mined, or is under way.
  void _refuseWhileUnderWay(ZcashMigrationRecord? record) {
    if (record == null) return;
    final until = record.sentUntil;
    if (until != null) {
      throw ZcashMoveException(
        'A transaction of the migration was sent and may still be mined, '
        'until block $until. Plan again once it is mined, or '
        'that block is past.',
      );
    }
    if (!record.stopped) {
      if (record.outsideSpend) {
        throw const ZcashMoveException(
          'Stop the migration before planning again.',
        );
      }
      throw const ZcashMoveException('A migration is under way.');
    }
  }

  zcash.NativeZip318Engine get _engine =>
      _migrationEngine ??
      zcash.NativeZip318Engine(
        cryptoCurrency.nativeNetwork.ffiLabel,
        database: deliveryOverride ?? _pendingSendStore!.invoke,
        regtestNu63ActivationHeight: _regtestNu63ActivationHeight,
      );

  Future<ZcashMigrationRecord?> _loadMigration(
    ZcashEncryptedPendingSendStore store,
  ) async {
    final saved = await store.loadOrchardMigration();
    if (saved != null && !saved.stopped) return saved;
    // A successor may have committed before its display record was saved.
    final active = await _engine.current();
    return active == null ? saved : ZcashMigrationRecord.recovered(active);
  }

  // A complete scan is required to adjudicate a spend or a lost reply.
  bool _coversMigration(ZcashPersistedWalletState persisted) {
    final tip = persisted.observedChainHeight;
    final state = persisted.syncState;
    return state.nextHeight == tip + 1 && state.orchard.coveredThrough == tip;
  }

  Future<ZcashMigrationRecord> _signOrProve(
    ZcashMigrationRecord record,
    ZcashPersistedWalletState persisted,
    zcash.Zip318Operation op, {
    ZcashOrchardMigrationProposal? proposal,
  }) async {
    final session = _requireAccountSession();
    final generation = session.generation;
    final tip = persisted.observedChainHeight;
    final state = persisted.syncState;
    final native = record.engine;
    if (!_coversMigration(persisted)) {
      throw const ZcashMoveException(
        'Sync the wallet and review the migration again.',
      );
    }
    void current() {
      if (_exited ||
          !identical(session, _accountSession) ||
          session.generation != generation) {
        throw const ZcashMoveException(
          'The migration was interrupted. Sync again.',
        );
      }
    }

    final proving = op == zcash.Zip318Operation.prove;
    final movable = await _movableFunds(persisted);
    // A send that is under way would wait for the database.
    if (_sendMutex.isLocked) {
      throw const ZcashMigrationNotYetException('The wallet is sending.');
    }
    _building[this] = (
      migration: _migrationStatus(persisted, record, building: true),
      movable: movable,
    );
    _migrationChanged();
    try {
      await _requireWifi();
      current();
      final seed = proving
          ? null
          : zcash
                .nativeMnemonicToSeed(
                  await getMnemonic(),
                  passphrase: await getMnemonicPassphrase(),
                )
                .seedHex;
      current();
      final update = await _engine.apply(
        op,
        tip: tip,
        snapshot: native,
        ticket: proposal?.ticket,
        seedHex: seed,
      );
      current();
      return record.advanced(
        update,
        tipHash: state.priorBlockHash,
        proof: update.built == null
            ? null
            : [
                update.built!['anchor_height'] as int? ?? tip,
                update.built!['anchor_hash'] as String? ??
                    state.priorBlockHash!,
              ],
      );
    } finally {
      _building.remove(this);
      _migrationChanged();
    }
  }

  Future<ZcashMigrationRecord> _advanceEngine(
    ZcashMigrationRecord record,
    ZcashPersistedWalletState persisted, {
    required bool atOpen,
  }) async {
    final native = record.engine!;
    final state = persisted.syncState;
    final tip = persisted.observedChainHeight;
    final previous = native['tip']! as int;
    final hash = await _stateStore?.blockHash(previous);
    final changed =
        hash != null && native['tipHash'] != null && hash != native['tipHash'];
    final update = await _engine.apply(
      zcash.Zip318Operation.advance,
      tip: tip,
      snapshot: native,
      respaceFrom: atOpen
          ? ZcashOrchardMigrationSchedule.respaceFrom(
              record,
              tip,
              minedProtocolTxids: [
                for (final entry in state.history().entries)
                  if (entry.pools.contains('orchard') &&
                      entry.spentZatoshis > 0)
                    entry.protocolTxid,
              ],
            )
          : null,
      rewind: changed
          ? max(0, previous - ZcashOrchardMigrationSchedule.finalDepth)
          : null,
    );
    final next = record.advanced(update, tipHash: state.priorBlockHash);
    if (next.stopped) return next;
    // Verify anchors during sync. A broadcast never asks the sync node
    // for the block that anchors a transaction it is about to hand off.
    if (next.engine!['anchorChanged'] != true) {
      for (final step in next.steps.where((step) => step.isOut)) {
        final checkpoint = (next.engine!['proofs'] as Map?)?[step.txid];
        if (checkpoint is! List ||
            checkpoint.length != 2 ||
            checkpoint.first is! int ||
            checkpoint.last is! String) {
          throw const ZcashMoveException('Missing proof checkpoint.');
        }
        final height = checkpoint.first as int;
        if (height > tip) {
          throw const ZcashMigrationNotYetException(
            'Waiting for the anchor block.',
          );
        }
        var block = await _stateStore?.blockHash(height);
        if (block == null && hash != null && hash == native['tipHash']) {
          continue;
        }
        if (block == null) {
          final session = _requireAccountSession();
          final generation = session.generation;
          await _requireWifi();
          if (_exited ||
              session.generation != generation ||
              !identical(session, _accountSession)) {
            throw const ZcashMigrationNotYetException('The wallet changed.');
          }
          block = await session.syncClient?.getBlockHash(height);
          if (_exited ||
              session.generation != generation ||
              !identical(session, _accountSession) ||
              block == null) {
            throw const ZcashMigrationNotYetException(
              'The anchor block could not be checked.',
            );
          }
        }
        if (block != checkpoint.last) {
          // A root might still occur on the new fork. Suspend the plan and
          // keep any previous handoffs reserved until mined or expired.
          return next.copyWith(
            outsideSpend: true,
            engine: {
              ...next.engine!,
              'action': 'replan',
              'anchorChanged': true,
            },
          );
        }
      }
    }
    if (_exited || next.stopped || next.outsideSpend || next.hasRefusal) {
      return next;
    }
    final op = switch (update.snapshot['action']) {
      'prove' => zcash.Zip318Operation.prove,
      'rebuild' => zcash.Zip318Operation.rebuild,
      _ => null,
    };
    if (op == null) return next;
    final index = (next.engine!['order']! as List).indexOf(next.engine!['id']);
    final step = next.steps[index];
    try {
      return await _signOrProve(next, persisted, op);
    } on ZcashMigrationNotYetException {
      return next;
    } on Object {
      // The engine input includes note plaintext. Never log a decoder error.
      return _withStep(
        next,
        index,
        step.copyWith(
          failure: () => 'The wallet will retry verification after sync.',
        ),
      );
    }
  }

  /// Starts [proposal], which the user confirmed: its transactions are
  /// built and sent, each at its block, while the wallet is open.
  ///
  /// Throws a [ZcashMigrationStartedException] when it failed after the plan
  /// was signed and the plan could not be taken back.
  Future<void> startOrchardMigration(
    ZcashOrchardMigrationProposal proposal,
  ) async {
    // Tor was turned on from the review: the wallet connects through it and
    // syncs, and the plan starts from there.
    await _rerouting;
    return _migrationMutex.protect(() async {
      final persisted = await _stateStore?.load();
      final store = _pendingSendStore;
      if (persisted == null || store == null) {
        throw StateError('The Zcash wallet is not open');
      }
      _refuseWhileUnderWay(await _loadMigration(store));
      _refuseUntilSynced();
      final tip = persisted.observedChainHeight;
      final fees = _feesAt(tip);
      final unspent = {
        for (final note in _unspentOrchardNotes(persisted.syncState))
          if (note.height <= tip - zcashAnchorDepth) note.nullifier: note.value,
      };
      final spends = {
        ...proposal.directFunding,
        for (final step in proposal.record.steps)
          for (final input in step.inputs)
            if (input.walletIndex case final i?)
              proposal.noteOrder[i]: input.valueZatoshis,
      };
      if (proposal.record.steps.any((step) => !step.pricedAt(fees))) {
        throw const ZcashMoveException(
          'The migration fees changed. Review a new plan before starting.',
        );
      }
      if (spends.entries.any((e) => unspent[e.key] != e.value)) {
        throw const ZcashMoveException(
          'The Orchard funds changed since the move was planned. Plan it '
          'again.',
        );
      }
      if (proposal.ticket == null || !identical(_preview, proposal)) {
        throw const ZcashMoveException('Review a new migration plan.');
      }
      _preview = null;
      // Take the refresh lock only while it is free. A sync takes these
      // two locks in the opposite order.
      _refuseUntilSynced();
      await refreshMutex.protect(() async {
        try {
          final signed = await _signOrProve(
            proposal.record,
            persisted,
            zcash.Zip318Operation.commit,
            proposal: proposal,
          );
          await store.saveOrchardMigration(signed);
        } on Object catch (error) {
          // The database may hold the signed plan already, and the next
          // sync would go on with it.
          if (!await _withdrawPlan()) {
            throw const ZcashMigrationStartedException();
          }
          if (error is ZcashMoveException) rethrow;
          throw const ZcashMoveException(
            'Could not sign the migration. Sync and review a new plan.',
          );
        }
      });
      _migrationChanged();
    });
  }

  /// Cancels the plan the database holds after a start that failed. Returns
  /// whether it holds none now, which a locked wallet cannot tell.
  Future<bool> _withdrawPlan() async {
    try {
      final active = await _engine.current();
      if (active == null) return true;
      await _engine.apply(
        zcash.Zip318Operation.cancel,
        tip: active.snapshot['tip']! as int,
        snapshot: active.snapshot,
      );
      return true;
    } on Object {
      return false;
    }
  }

  /// Stops the migration: nothing more of it is built. A transaction that
  /// was sent may still be mined, and is followed without another
  /// submission until it is mined or expires. An unreadable journal may still
  /// hold a handoff, so keep it intact.
  Future<void> stopOrchardMigration() async {
    _preview = null;
    // A broadcast holds the mutex while recording the handoff. Revoke its
    // permission immediately so it cannot dispatch as Stop waits for it.
    final stop = _stoppingMigration = Object();
    try {
      await _migrationMutex.protect(_stopOrchardMigration);
    } finally {
      if (_stoppingMigration == stop) _stoppingMigration = null;
    }
  }

  Future<void> _stopOrchardMigration() async {
    final store = _pendingSendStore;
    if (store == null || _exited) return;
    final record = await _loadMigration(store);
    if (record == null || _exited) return;
    if (record.engine case final native? when !record.observeOnly) {
      // The journal is still required when cancellation cannot commit.
      final cancelled = await _engine.apply(
        zcash.Zip318Operation.cancel,
        tip: native['tip']! as int,
        snapshot: native,
      );
      final stopped = record.advanced(cancelled).afterStop();
      if (_exited) return;
      await store.saveOrchardMigration(stopped);
      _migrationChanged();
      return;
    }
    if (record.observeOnly) {
      throw const ZcashMoveException('Could not verify the migration.');
    }
    await store.saveOrchardMigration(record.afterStop());
    _migrationChanged();
  }

  /// Allows the engine to reconsider a refused transaction at the next sync.
  Future<void> retryOrchardMigration() => _migrationMutex.protect(() async {
    final persisted = await _stateStore?.load();
    final store = _pendingSendStore;
    if (persisted == null || store == null) return;
    final record = await _loadMigration(store);
    if (record == null || _exited || record.observeOnly || record.stopped) {
      return;
    }
    _refuseUntilSynced();
    if (!record.hasRefusal || record.outsideSpend) return;
    await _authorizeAgain(store, [
      for (final step in record.steps)
        if (step.state == ZcashMigrationStepState.refused) step.txid!,
    ]);
    await store.saveOrchardMigration(record.retryRefusals());
    _migrationChanged();
  });

  /// Lets a broadcast submit the steps [txids] again, for the first time as
  /// far as the journal tells, which held them as refused.
  Future<void> _authorizeAgain(
    ZcashEncryptedPendingSendStore store,
    List<String> txids,
  ) => (deliveryOverride ?? store.invoke)({
    'op': 'delivery',
    'action': 'reauthorize',
    'txids': txids,
  });

  /// Hands the next transaction of the migration that is due to a node now,
  /// over a connection of its own, without a sync: for one that was sent
  /// with no answer, or that was not sent while the wallet was closed. It
  /// returns once the node answered, and keeps the refresh lock a while
  /// after, as a broadcast does.
  Future<void> sendOrchardMigrationNow() async {
    // The first sync since the wallet was opened moves the steps that were
    // due while it was closed later, and finds the tip, as a sync after the
    // app slept does.
    if (!_migrationSyncedLately) {
      throw const ZcashMoveException(
        'The wallet has not synced lately. Try again once it has.',
      );
    }
    if (refreshMutex.isLocked) {
      throw const ZcashMoveException(
        'The wallet is syncing or sending. Try again in a minute.',
      );
    }
    final sent = Completer<void>();
    unawaited(_migrationBroadcast(sent));
    return sent.future;
  }

  /// The migration's part of a sync, the refresh that read [snapshot]: it
  /// follows the transactions of the migration, and builds the next one
  /// that is due, which a broadcast after the sync sends. A refresh does
  /// not fail for it.
  Future<void> _migrationAfterSync(ZcashWalletSnapshot snapshot) async {
    final store = _pendingSendStore;
    final stateStore = _stateStore;
    if (store == null || stateStore == null || _exited) return;
    var send = false;
    _syncedSinceOpen = true;
    try {
      await _migrationMutex.protect(() async {
        final record = await _loadMigration(store);
        if (record == null) return;
        final persisted = await stateStore.load();
        if (persisted == null ||
            persisted.observedChainHeight != snapshot.chainHeight) {
          return;
        }
        final chainHeight = snapshot.chainHeight;
        final atOpen = !_migrationReconciledSinceOpen;
        _migrationSyncedAt = null;
        if (!_coversMigration(persisted)) return;
        Future<void> observe(ZcashMigrationRecord stopped) async {
          await store.saveOrchardMigration(
            ZcashOrchardMigrationSchedule.observeStopped(
              stopped,
              minedHeights: {
                for (final entry in persisted.syncState.history().entries)
                  if (entry.pools.contains('orchard') &&
                      entry.spentZatoshis > 0)
                    entry.txid.toLowerCase(): entry.height,
              },
              tip: chainHeight,
            ),
          );
          _migrationChanged();
        }

        if (record.stopped) {
          await observe(record);
          return;
        }
        if (record.observeOnly) return;
        final started = (_migrationClock(), _migrationAwake());
        final next = await _advanceEngine(record, persisted, atOpen: atOpen);
        if (_exited) return;
        // A native Stop can commit before the app saves its acknowledgement.
        if (next.stopped) {
          await observe(next);
          return;
        }
        await store.saveOrchardMigration(next.isDone ? null : next);
        if (_exited) return;
        _migrationReconciledSinceOpen = true;
        _migrationChanged();
        final slept =
            _migrationClock().difference(started.$1) -
            (_migrationAwake() - started.$2);
        if (slept < const Duration(seconds: 30)) {
          _migrationSyncedAt = _migrationClock();
        }
        send =
            ZcashOrchardMigrationSchedule.nextToSend(
              next,
              chainHeight,
              parameters: _zip318Parameters,
            ) !=
            null;
      });
    } catch (e, s) {
      Logging.instance.w(
        '$runtimeType could not follow the migration of Orchard funds',
        error: e.runtimeType,
        stackTrace: s,
      );
    }
    if (send) _scheduleMigrationBroadcast();
  }

  String _formatZatoshis(int zatoshis) =>
      '${_amount(zatoshis).decimal} ${cryptoCurrency.ticker}';

  static ZcashMigrationRecord _withStep(
    ZcashMigrationRecord record,
    int place,
    ZcashMigrationStep step,
  ) => record.copyWith(
    steps: [
      for (var i = 0; i < record.steps.length; i++)
        i == place ? step : record.steps[i],
    ],
  );

  /// Starts a broadcast a random while after the sync that just ended.
  void _scheduleMigrationBroadcast() {
    if (_exited) return;
    _migrationBroadcastTimer?.cancel();
    final timing = _migrationTiming;
    _migrationBroadcastTimer = Timer(
      Duration(
        seconds:
            timing.fromSync +
            _migrationRandom.nextInt(timing.toSync - timing.fromSync + 1),
      ),
      () => unawaited(_migrationBroadcastSession()),
    );
  }

  /// A broadcast session that a timer starts. One that finds a sync under
  /// way waits for its own time after that sync.
  Future<void> _migrationBroadcastSession() async {
    if (_exited) return;
    if (refreshMutex.isLocked) {
      _scheduleMigrationBroadcast();
      return;
    }
    await _migrationBroadcast(null);
  }

  /// A broadcast: it holds the refresh lock, so that no sync runs while it
  /// does, hands one transaction to the node, and keeps the lock a while
  /// after it, so that no sync follows at once, also when the node refused
  /// it. [handed], when given, completes once the node answered, or with
  /// what failed.
  Future<void> _migrationBroadcast(Completer<void>? handed) async {
    try {
      await refreshMutex.protect(() async {
        // No sooner after the last refresh than its own time after a sync,
        // also for one the user asked for, or after a refresh that failed:
        // ZIP 318 keeps them apart, so that the node cannot tie the two
        // together by their timing. What asks the node something without
        // the refresh lock meanwhile, as a send does, is waited for as well.
        Future<void>? asking;
        DateTime? seen;
        while (!_sendMutex.isLocked &&
            !_exited &&
            (asking != _asking || seen != _seenByNodeAt)) {
          (asking, seen) = (_asking, _seenByNodeAt);
          await asking;
          await _migrationWaitAfterSync();
        }
        // Nor does a send run with it. What holds the send lock can wait for
        // the refresh lock, so this one is taken only while it is free.
        if (_sendMutex.isLocked) {
          if (handed != null) {
            throw const ZcashMoveException(
              'The wallet is sending. Try again in a minute.',
            );
          }
          _scheduleMigrationBroadcast();
          return;
        }
        final handing = _sendMutex.protect(() => _migrationHandOver(handed));
        _handingOver = handing.then((_) {}, onError: (_) {});
        try {
          await handing;
        } finally {
          _handingOver = null;
        }
      });
    } catch (e, s) {
      if (handed != null && !handed.isCompleted) {
        handed.completeError(e, s);
        return;
      }
      Logging.instance.w(
        '$runtimeType could not broadcast a step of the migration',
        error: e,
        stackTrace: s,
      );
    }
  }

  /// The broadcast of a step of the migration that is under way, and the
  /// cool-down after it.
  Future<void>? _handingOver;

  /// Waits for [_handingOver], which a transaction is not prepared during,
  /// and says so. A step that is built takes too long to wait for.
  Future<void> _waitForMigration(
    ZcashPreparationCancellation cancellation,
  ) async {
    _refuseWhileBuilding();
    final handing = _handingOver;
    if (handing == null) return;
    _preparationProgress.value =
        'Waiting for a transaction of the Orchard migration';
    try {
      await cancellation.stopWaitingFor(handing);
    } finally {
      if (identical(_preparation, cancellation)) {
        _preparationProgress.value = null;
      }
    }
  }

  /// The part of [_migrationBroadcast] that reaches the node, and the
  /// cool-down after a transaction was handed to it. Call under the refresh
  /// lock and [_sendMutex].
  Future<void> _migrationHandOver(Completer<void>? handed) async {
    var submitted = false;
    try {
      await _migrationMutex.protect(
        () => _broadcastMigrationStep(
          manual: handed != null,
          onSubmit: () => submitted = true,
        ),
      );
      handed?.complete();
    } catch (e, s) {
      if (handed == null) rethrow;
      handed.completeError(e, s);
    } finally {
      if (submitted) await _migrationCoolDown();
    }
  }

  /// When the last broadcast was done, which its cool-down follows.
  DateTime? _migrationHandedAt;

  /// Waits the cool-down after a broadcast, or until [exit] or the app lock
  /// ends it.
  Future<void> _migrationCoolDown() {
    _migrationHandedAt = _migrationClock();
    return _migrationWait(_migrationCoolDownLeft);
  }

  /// What is left of the cool-down after the last broadcast. [exit] and the
  /// app lock end the wait for it, and [_synchronizer] waits for the rest.
  Duration get _migrationCoolDownLeft {
    final handed = _migrationHandedAt;
    if (handed == null) return Duration.zero;
    // A clock set back since then waits no more than the whole time.
    final since = _migrationClock().difference(handed);
    return Duration(seconds: _migrationTiming.coolDown) -
        (since.isNegative ? Duration.zero : since);
  }

  /// Waits until the least time after a sync that a broadcast of its own
  /// time waits has passed since the last sync, or the build that followed
  /// it, and since [_seenByNodeAt], or until [exit] ends the wait.
  Future<void> _migrationWaitAfterSync() async {
    // A broadcast that waited for a refresh gets the lock before the end of
    // that refresh is noted, which comes a few microtasks after: a timer
    // runs after them.
    await Future<void>.delayed(Duration.zero);
    final synced = _migrationSyncedAt;
    final seen = _seenByNodeAt;
    final at = synced == null || (seen != null && seen.isAfter(synced))
        ? seen
        : synced;
    if (at == null) return;
    // A clock set back since then waits no more than the whole time.
    final since = _migrationClock().difference(at);
    await _migrationWait(
      Duration(seconds: _migrationTiming.fromSync) -
          (since.isNegative ? Duration.zero : since),
    );
  }

  void _endMigrationWaits() {
    for (final wait in _migrationWaits) {
      wait.complete();
    }
    _migrationWaits.clear();
  }

  /// Waits [duration], or until [exit] or the app lock ends the wait.
  Future<void> _migrationWait(Duration duration) async {
    if (duration <= Duration.zero || _exited) return;
    final wait = Completer<void>();
    _migrationWaits.add(wait);
    final timer = Timer(duration, () {
      if (_migrationWaits.remove(wait)) wait.complete();
    });
    await wait.future;
    timer.cancel();
  }

  /// Hands the next transaction of the migration that is due to the node,
  /// over a connection made for it alone. Call under the refresh lock and
  /// [_migrationMutex]. When the user asked for it, [manual], what keeps it
  /// from the node is thrown as a [ZcashMoveException]: a broadcast of its
  /// own time waits for the next. [onSubmit] is called as the transaction
  /// goes to the node.
  Future<void> _broadcastMigrationStep({
    bool manual = false,
    required void Function() onSubmit,
  }) async {
    void wait(String why) {
      Logging.instance.i('$runtimeType waits to broadcast: $why');
      if (manual) throw ZcashMoveException(why);
    }

    void requireOpen() {
      if (_exited) throw const ZcashMoveException('The wallet was closed.');
    }

    const nothingDue = 'No transaction of the migration is due to be sent now.';
    final store = _pendingSendStore;
    final persisted = await _stateStore?.load();
    final record = store == null ? null : await _loadMigration(store);
    requireOpen();
    if (store == null || persisted == null || record == null) {
      return wait(nothingDue);
    }
    if (!_migrationSyncedLately) {
      return wait('The wallet has not synced lately. Try again once it has.');
    }
    if (prefs.wifiOnly && !await _onWifi()) {
      return wait(
        'This app is set to sync on Wi-Fi only. The transaction is sent once '
        'the device is on Wi-Fi.',
      );
    }
    final chainHeight = persisted.observedChainHeight;
    final place = ZcashOrchardMigrationSchedule.nextToSend(
      record,
      chainHeight,
      parameters: _zip318Parameters,
    );
    if (place == null) return wait(nothingDue);
    if (_changingNode != null || _stoppingMigration != null) {
      return wait(
        'The node or the migration is being changed. Try again in a minute.',
      );
    }
    final step = record.steps[place];
    final native = record.engine!;
    if (!_coversMigration(persisted) ||
        native['tipHash'] == null ||
        native['tipHash'] != persisted.syncState.priorBlockHash) {
      return wait('Sync again before sending this transaction.');
    }
    if (native['anchorChanged'] == true ||
        (native['proofs'] as Map?)?[step.txid] == null) {
      return wait('The proof needs a verified anchor.');
    }
    final node = getCurrentNode();
    // ZIP 318: while Tor is on, every broadcast of the migration goes
    // through it, whatever the kill switch lets the sync do.
    const torDown =
        'Tor is not connected. The transaction is sent through Tor once it '
        'is.';
    String? noRoute(ZcashProxy? proxy) =>
        proxy == null && prefs.useTor ? torDown : null;
    final ZcashProxy? proxy;
    try {
      proxy = _routeTo(node);
    } catch (e) {
      return wait(
        e is ZcashTorNotConnectedException
            ? torDown
            : 'The node cannot be reached the way the settings allow: '
                  '${zcashErrorText(e, _formatZatoshis)}',
      );
    }
    if (noRoute(proxy) case final why?) return wait(why);
    final txid = step.txid!;
    final first = step.state == ZcashMigrationStepState.built;
    final session = _migrationSession = _accountSessionFactory(
      cryptoCurrency.nativeNetwork,
    );
    try {
      try {
        await session.replaceNode(
          node,
          proxy: proxy,
          isolation: _freshIsolation(),
        );
      } catch (e, s) {
        // Nothing was handed over: the next broadcast tries again.
        Logging.instance.w(
          '$runtimeType could not reach the node to broadcast',
          error: e,
          stackTrace: s,
        );
        return wait(
          'The node could not be reached. The wallet tries again a while '
          'after its next sync.',
        );
      }
      // Nothing is handed to a node once the wallet is closed.
      requireOpen();
      var current = record;
      if (first) {
        // Recorded as a move from here on, which a sync never hands to a
        // node: see [_tendSendsLocked]. A transfer is listed until a block
        // holds it or it expires, and counts in the balance as a move does.
        // A preparation moves nothing out of Orchard: it is listed, with
        // its fee, once a block holds it, and the card counts it until
        // then.
        // A schedule that was moved later is told until the first step
        // after the move is sent.
        current = record.advanced(
          await _engine.apply(
            zcash.Zip318Operation.broadcast,
            tip: chainHeight,
            snapshot: native,
            txid: txid,
          ),
        );
        requireOpen();
        current = _withStep(
          current,
          place,
          step.copyWith(state: ZcashMigrationStepState.sent),
        ).copyWith(shiftedBlocks: () => null);
        await store.updateMovesWithOrchardMigration(
          (moves) => moves[txid] = ZcashMoveRecord(
            feeZatoshis: step.feeZatoshis,
            expiryHeight: step.lastMineable,
            movedZatoshis: step.isPreparation ? 0 : step.denominationZatoshis,
            pool: 'orchard',
            orchardNote: step.isPreparation ? null : step.spends.single,
            awaitingReply: true,
          ),
          current,
        );
      }
      // What a node said of an earlier copy is of that copy.
      final sent = current.steps[place].copyWith(
        handedHeight: chainHeight,
        failure: () => null,
      );
      ZcashMigrationStep after;
      String? notSent;
      String? refused;
      void Function(Map<String, ZcashMoveRecord> moves) moves = (_) {};
      void answered(Map<String, ZcashMoveRecord> moves) {
        final record = moves[txid];
        if (record != null) moves[txid] = record.answered;
      }

      try {
        // The device may have left Wi-Fi while the connection was made.
        if (prefs.wifiOnly && !await _onWifi()) {
          throw const ZcashNotSubmittedException(
            'the device left Wi-Fi while it was being sent',
          );
        }
        // Tor or the node may have changed while the connection was made:
        // the transaction goes only the way the settings allow now.
        final ZcashProxy? now;
        try {
          now = _routeTo(getCurrentNode());
        } catch (_) {
          throw const ZcashNotSubmittedException(
            'Tor or the node changed while it was being sent',
          );
        }
        if (_exited ||
            getCurrentNode().id != node.id ||
            now != proxy ||
            noRoute(now) != null) {
          throw const ZcashNotSubmittedException(
            'Tor or the node changed while it was being sent',
          );
        }
        final generation = session.generation;
        await submitZcashDelivery(
          checkNetwork: _checkDispatchNetwork,
          invoke: deliveryOverride ?? store.invoke,
          txid: txid,
          retry: !first,
          migration: true,
          raw: deliveryOverride == null ? null : step.transactionHex,
          check: () {
            if (_exited ||
                _stoppingMigration != null ||
                !identical(session, _migrationSession) ||
                session.generation != generation ||
                getCurrentNode().id != node.id ||
                !_dispatchAllowed(session) ||
                noRoute(proxy) != null) {
              throw const ZcashNotSubmittedException(
                'The migration route changed',
              );
            }
          },
          submit: (transactionHex) {
            onSubmit();
            return session.submitTransactionHex(transactionHex);
          },
        );
        after = sent.copyWith(answered: true);
        moves = answered;
      } on ZcashBroadcastRejectedException catch (refusal) {
        if (ZcashProductionWalletSendService.nodeHasIt(refusal)) {
          after = sent.copyWith(answered: true);
          moves = answered;
        } else if (first) {
          try {
            current = record.advanced(
              await _engine.apply(
                zcash.Zip318Operation.refused,
                tip: chainHeight,
                snapshot: native,
                txid: txid,
              ),
            );
          } on Object {
            // A server rejection holds even if recording the advisory
            // upstream report fails. Persist the pre-handoff proof.
            current = record;
          }
          // Refused at its first submission: it was not sent, and its notes
          // stay free.
          after = sent.copyWith(
            state: ZcashMigrationStepState.refused,
            failure: () => refusal.message,
          );
          moves = (moves) => moves.remove(txid);
          refused =
              'The node refused the transaction. Choose Retry to '
              'resume after a sync.';
        } else {
          // A copy of one that may have reached a node: a node still
          // starting refuses every transaction, and one that holds a
          // transaction that spends the same notes refuses the copy. The
          // next broadcast tries again. The card says what the node said.
          after = sent.copyWith(failure: () => refusal.message);
          refused =
              'The node refused a copy of the transaction'
              '${_why(refusal.message)}. A node may have the one sent '
              'before: the wallet sends it again a while after its next sync.';
        }
      } on ZcashNotSubmittedException catch (e) {
        // It never left the wallet: the step stays as it was.
        after = step;
        current = record;
        if (first) moves = (moves) => moves.remove(txid);
        notSent = e.message;
      } catch (e, s) {
        // No answer: a node may have it. The next broadcast hands it over
        // again, until a block holds it or it expires.
        Logging.instance.w(
          '$runtimeType got no answer to a step of the migration',
          error: e,
          stackTrace: s,
        );
        after = sent;
      }
      await store.updateMovesWithOrchardMigration(
        moves,
        _withStep(current, place, after),
      );
      _migrationChanged();
      if (notSent != null) {
        // The journal holds it as one that a node refused, which waits for
        // the user. The wallet called it off itself.
        if (first) await _authorizeAgain(store, [txid]);
        wait(
          'The transaction was not sent${first ? '' : ' again'}: $notSent. The '
          'wallet tries again a while after its next sync.',
        );
      }
      if (refused != null) wait(refused);
    } finally {
      if (identical(_migrationSession, session)) _migrationSession = null;
      await session.close();
    }
  }

  /// [message], what a node said when it refused a transaction, after a
  /// colon, or nothing when it said nothing.
  static String _why(String message) =>
      message.trim().isEmpty ? '' : ': ${message.trim()}';

  /// Prepares a transaction that moves the funds of [pool] to the wallet's
  /// own Ironwood receiver, less the fee. It is confirmed with [confirmSend]
  /// or dropped with [cancelSend], as a send is.
  ///
  /// One transaction moves at most the 50 largest notes or coins. What is
  /// left takes another move.
  ///
  /// [onSyncProgress] reports new blocks during the shared sync.
  /// Cancelling drops any unsubmitted proposal.
  Future<TxData> prepareMoveToIronwood(
    ZcashMovablePool pool, {
    void Function(int scannedBlocks, int totalBlocks)? onSyncProgress,
    ZcashPreparationCancellation? cancellation,
  }) {
    // Its progress is shown in [preparationProgress] as a send's is.
    final preparation = _preparation =
        cancellation ?? ZcashPreparationCancellation();
    return _prepareMove(
      pool,
      onSyncProgress: onSyncProgress,
      cancellation: preparation,
    ).whenComplete(() {
      if (identical(_preparation, preparation)) {
        _preparation = null;
        _preparationProgress.value = null;
      }
    });
  }

  Future<TxData> _prepareMove(
    ZcashMovablePool pool, {
    Set<String>? onlyOutpoints,
    required void Function(int scannedBlocks, int totalBlocks)? onSyncProgress,
    required ZcashPreparationCancellation cancellation,
  }) async {
    await _waitForMigration(cancellation);
    if (pool == ZcashMovablePool.sapling) {
      // Spending Sapling notes is proven with the Sapling parameters. As for
      // a send, a download of them happens before the send lock is taken. A
      // cancelled move stops waiting for it, and the download goes on.
      await _downloadSaplingParameters(cancellation);
    }
    return _sendMutex.protect(() async {
      cancellation.check();
      final prepared = await _prepareLocked(
        payments: const [],
        moveFrom: pool,
        moveOnlyOutpoints: onlyOutpoints,
        cancellation: cancellation,
        onSyncProgress: (scannedBlocks, totalBlocks) {
          cancellation.check();
          onSyncProgress?.call(scannedBlocks, totalBlocks);
        },
      );
      if (cancellation.isCancelled) {
        // It holds its notes or coins until it is released.
        await _releaseCurrentPrepared();
        throw const ZcashPreparationCancelledException();
      }
      return TxData(
        raw: prepared.transactionHex,
        txid: prepared.txid,
        fee: _amount(prepared.feeZatoshis),
        recipients: [
          TxRecipient(
            address: prepared.encodedRecipient,
            amount: _amount(prepared.amountZatoshis),
            isChange: false,
            addressType: AddressType.zcashUnified,
          ),
        ],
        vExtraData: _preparedDigest(prepared),
      );
    });
  }

  /// Prepares a transaction that moves the transparent coins [outpoints],
  /// each a `txid:index`, to the wallet's own Ironwood receiver, less the
  /// fee: the coins the user chose in coin control. It moves all of them or
  /// throws a [ZcashMoveException], and is confirmed, dropped and cancelled
  /// as a move of [prepareMoveToIronwood] is.
  Future<TxData> prepareCoinMoveToIronwood(
    Set<String> outpoints, {
    ZcashPreparationCancellation? cancellation,
  }) {
    final preparation = _preparation =
        cancellation ?? ZcashPreparationCancellation();
    return _prepareMove(
      ZcashMovablePool.transparent,
      onlyOutpoints: outpoints,
      onSyncProgress: null,
      cancellation: preparation,
    ).whenComplete(() {
      if (identical(_preparation, preparation)) {
        _preparation = null;
        _preparationProgress.value = null;
      }
    });
  }

  /// The moves of transparent coins to Ironwood that were handed to a node,
  /// by txid. They are kept with the pending sends, which have no record of
  /// such a move.
  Future<Map<String, ZcashMoveRecord>> _transparentMoves() async =>
      await _pendingSendStore?.loadMoves() ?? const {};

  /// Records [move] with its transaction, unless it is recorded already.
  /// Whether it did.
  Future<bool> _recordTransparentMove(
    ZcashEncryptedPendingSendStore store,
    ZcashPreparedWalletSend move,
  ) async {
    final txid = move.txid.toLowerCase();
    var recorded = false;
    await store.updateMoves((moves) {
      if (moves.containsKey(txid)) return;
      moves[txid] = ZcashMoveRecord(
        feeZatoshis: move.feeZatoshis,
        expiryHeight: move.expiryHeight,
        movedZatoshis: move.amountZatoshis,
        outpoints: move.outpoints,
        awaitingReply: true,
      );
      recorded = true;
    });
    return recorded;
  }

  /// Notes that a node answered a submission of the move [txid], or that
  /// there is nothing to submit it for any more: its transaction is no
  /// longer kept.
  Future<void> _moveAnswered(
    ZcashEncryptedPendingSendStore store,
    String txid,
  ) => store.updateMoves((moves) {
    final record = moves[txid.toLowerCase()];
    if (record != null) moves[txid.toLowerCase()] = record.answered;
  });

  /// The moves of [moves] that still hold their transaction, other than
  /// the one that is prepared now, which the user confirms again: a
  /// submission of each had no answer.
  List<MapEntry<String, ZcashMoveRecord>> _unansweredMoves(
    Map<String, ZcashMoveRecord> moves,
  ) {
    final prepared = _preparedSend?.txid.toLowerCase();
    return [
      for (final move in moves.entries)
        if (move.value.awaitingReply && move.key != prepared) move,
    ];
  }

  /// The transparent coins a move leaves where they are at [chainHeight]:
  /// those of the moves that may still be mined, and those the user froze
  /// in coin control.
  Future<Set<String>> _unavailableOutpointsAt(int chainHeight) async => {
    ...await _movingOutpointsAt(chainHeight),
    for (final coin
        in await mainDB
            .getUTXOs(walletId)
            .filter()
            .isBlockedEqualTo(true)
            .findAll())
      '${coin.txid}:${coin.vout}',
  };

  // The durable handoff already holds these outpoints. Only the user's
  // current freeze can veto them here, immediately before dispatch.
  bool _frozen(Set<String> outpoints) =>
      outpoints.isNotEmpty &&
      mainDB
          .getUTXOs(walletId)
          .filter()
          .isBlockedEqualTo(true)
          .findAllSync()
          .any((coin) => outpoints.contains('${coin.txid}:${coin.vout}'));

  void _requireUnfrozen(Set<String> outpoints) {
    if (_frozen(outpoints)) {
      throw const ZcashNotSubmittedException(
        'A selected coin is no longer available',
      );
    }
  }

  /// The coins of the transparent moves that may still be mined at
  /// [chainHeight].
  Future<Set<String>> _movingOutpointsAt(int chainHeight) async => {
    for (final move in (await _transparentMoves()).values)
      if (chainHeight < move.expiryHeight) ...move.outpoints,
  };

  @override
  Future<TxData> confirmSend({required TxData txData}) => _sendMutex.protect(
    () => _seenByNode(() async {
      _refuseWhileBuilding();
      final prepared = _preparedSend;
      final held = prepared != null && _matchesPrepared(txData, prepared);
      if (!held || !_preparedSessionCurrent(prepared)) {
        // A change of Tor or of the node drops what was prepared. One that
        // was handed to a node before stays on file, and the refreshes hand
        // it to the node again: confirming it again says so, and is not
        // told as a failure that would have it sent twice.
        if (await _handedBefore(txData) case final sent?) {
          if (held) _preparedSend = null;
          return sent;
        }
      }
      if (prepared == null || !held) {
        // What was prepared was let go, as once a node refused it.
        throw const ZcashSendNotSentException();
      }
      final session = _requireAccountSession();
      _requirePreparedSession(prepared, session);
      // Revalidate expiry against a freshly synchronized tip. A prepared
      // artifact can cross its consensus expiry boundary while the review UI
      // is open.
      final int chainHeight;
      final ZcashWalletSnapshot synced;
      try {
        synced = await (await _synchronizer()).refresh();
        chainHeight = synced.chainHeight;
      } catch (_) {
        // One that was handed to a node before, with no answer, may be on
        // its way: a sync that fails now does not make it a failure.
        if (await _handedBefore(txData) case final sent?) {
          _preparedSend = null;
          return sent;
        }
        // A node change stops the sync it interrupts: report the change.
        _requirePreparedSession(prepared, session);
        rethrow;
      }
      // What this sync found is what the wallet knows of the chain from here
      // on: a confirmation made again tells what became of the send as this
      // one does, and never from an older tip.
      final observed = (
        mined: {
          for (final entry in synced.history.entries) entry.txid.toLowerCase(),
        },
        height: chainHeight,
      );
      if (chainHeight >= (_knownHistory?.height ?? 0)) {
        _knownHistory = observed;
      }
      // updateNode intentionally remains usable during a potentially long scan.
      // Recheck after that await, and again in each submit callback, so bytes
      // can never cross an endpoint-generation boundary.
      if (!_preparedSessionCurrent(prepared) ||
          !identical(_accountSession, session)) {
        // One that was handed to a node before is on its way, whatever the
        // change: it is not told as a failure that would have it sent twice.
        if (await _handedBefore(txData) case final sent?) {
          _preparedSend = null;
          return sent;
        }
      }
      _requirePreparedSession(prepared, session);
      final store = _pendingSendStore!;
      // Confirmed again after a refresh handed it to the node, which took
      // it, or once a block holds it: it is sent. One that expired before a
      // block held it can no longer be.
      final handed = await _handed(prepared.txid, observed);
      switch (handed?.$1) {
        case _Handed.sent:
          _preparedSend = null;
          return txData;
        case _Handed.expired:
          _preparedSend = null;
          throw const ZcashSendNotSentException(expired: true);
        case _Handed.unanswered || null:
          break;
      }
      var taken = false;
      try {
        await _sendService.broadcast(
          prepared: prepared,
          chainHeight: chainHeight,
          submit: (transactionHex) async {
            _requireSubmittable(prepared, session);
            if (prepared.outpoints.isNotEmpty &&
                handed == null &&
                prepared.outpoints.any(
                  (await _unavailableOutpointsAt(chainHeight)).contains,
                )) {
              throw const ZcashNotSubmittedException(
                'A selected coin is no longer available',
              );
            }
            // The record is written before the transaction leaves, as the
            // database does for every submission.
            final recorded =
                prepared.outpoints.isNotEmpty &&
                await _recordTransparentMove(store, prepared);
            try {
              _requireSubmittable(prepared, session);
              final txid = await submitZcashDelivery(
                checkNetwork: _checkDispatchNetwork,
                invoke: deliveryOverride ?? store.invoke,
                txid: prepared.txid,
                token: prepared.token,
                raw: deliveryOverride != null && transactionHex.isNotEmpty
                    ? transactionHex
                    : null,
                retry: handed?.$1 == _Handed.unanswered,
                check: () {
                  _requireUnfrozen(prepared.outpoints);
                  _requireSubmittable(prepared, session);
                },
                submit: (bytes) async {
                  final answer = await session.submitTransactionHex(bytes);
                  taken = true;
                  return answer;
                },
              );
              if (prepared.outpoints.isNotEmpty) {
                await _moveAnswered(store, prepared.txid);
              }
              return txid;
            } on Exception catch (error) {
              // A node that has the move, as from a submission whose answer
              // was lost, refuses the copy and says so: the move is sent.
              if (prepared.outpoints.isNotEmpty &&
                  error is ZcashBroadcastRejectedException &&
                  ZcashProductionWalletSendService.nodeHasIt(error)) {
                await _moveAnswered(store, prepared.txid);
                return const ZcashSubmissionAcknowledgement(
                  errorCode: 0,
                  errorMessage: '',
                );
              }
              // Only a first submission that the node refused, or that
              // never left the wallet, says the coins are free: an earlier
              // one may have reached the node.
              if (recorded &&
                  (error is ZcashBroadcastRejectedException ||
                      error is ZcashNotSubmittedException)) {
                await store.updateMoves(
                  (moves) => moves.remove(prepared.txid.toLowerCase()),
                );
              }
              rethrow;
            }
          },
        );
      } catch (error, stackTrace) {
        if (prepared.outpoints.isNotEmpty) {
          // It is not among the sends. The wallet's own record of it says
          // whether a submission may have reached the node. Once one had no
          // answer, a node that refuses the copy, as one does that is still
          // starting, does not say that it has none.
          final moves = await store.loadMoves();
          if (chainHeight >= prepared.expiryHeight ||
              !moves.containsKey(prepared.txid.toLowerCase())) {
            await _releaseCurrentPrepared();
          } else if (handed?.$1 == _Handed.unanswered || _unanswered(error)) {
            // As for a send: the refreshes that follow hand it to the node
            // again.
            Logging.instance.w(
              '$runtimeType got no answer to a submitted move',
              error: error,
              stackTrace: stackTrace,
            );
            throw ZcashSendUnansweredException(prepared.expiryHeight);
          }
        } else if (taken) {
          // What failed is the record of the answer. The database says the
          // send was being submitted from before it left, and the next
          // refresh hands it to the node again: that does not make a send
          // the node took a failure.
          Logging.instance.w(
            '$runtimeType could not save what the node answered for a send',
            error: error,
            stackTrace: stackTrace,
          );
          _preparedSend = null;
          return txData;
        } else if (chainHeight >= prepared.expiryHeight) {
          // No block holds it, and none can: its notes are free. One that
          // was submitted before stays listed, as expired.
          await _releaseCurrentPrepared();
          throw const ZcashSendNotSentException(expired: true);
        } else {
          // The database says whether it may have left the wallet. When it
          // cannot say, it may have.
          bool? answered;
          try {
            final send = await _loadSend(store, prepared.txid);
            if (send == null) {
              // The node refused it, or it never left: its notes are free.
              await _releaseCurrentPrepared();
            } else {
              answered = send.accepted;
            }
          } catch (e, s) {
            Logging.instance.w(
              '$runtimeType could not read what became of a send',
              error: e,
              stackTrace: s,
            );
            answered = false;
          }
          if (answered == true) {
            _preparedSend = null;
            return txData;
          }
          if (answered == false) {
            // No answer, or the refusal of a copy, which does not say that
            // the node has none: a node still starting refuses every
            // transaction. The refreshes that follow hand it to the node
            // again, and the user is told so, in place of the error of the
            // connection. It stays prepared, so that confirming it again
            // submits the same transaction.
            Logging.instance.w(
              '$runtimeType got no answer to a submitted send',
              error: error,
              stackTrace: stackTrace,
            );
            throw ZcashSendUnansweredException(prepared.expiryHeight);
          }
        }
        rethrow;
      }
      _preparedSend = null;
      return txData;
    }),
  );

  /// [txData] when a node took it, or a block holds it. Throws
  /// [ZcashSendUnansweredException] when it was handed to a node with no
  /// answer, and the refreshes hand it to the node again, and a
  /// [ZcashSendNotSentException] when it expired before a block held it, as
  /// the last refresh tells. Null when it was never handed to one.
  Future<TxData?> _handedBefore(TxData txData) async {
    final txid = txData.txid;
    if (txid == null) return null;
    final handed = await _handed(txid, _knownHistory);
    return switch (handed) {
      null => null,
      (_Handed.sent, _) => txData,
      (_Handed.unanswered, final expiryHeight) =>
        throw ZcashSendUnansweredException(expiryHeight),
      (_Handed.expired, _) => throw const ZcashSendNotSentException(
        expired: true,
      ),
    };
  }

  /// What became of the transaction [txid], with the height it can be mined
  /// until, once it was handed to a node, as [known] tells: the
  /// transactions a sync found in blocks, and its tip. Without it, one a
  /// node took is sent. Null when it was never handed to one.
  Future<(_Handed, int)?> _handed(
    String txid,
    ({Set<String> mined, int height})? known,
  ) async {
    final store = _pendingSendStore;
    if (store == null) return null;
    final id = txid.toLowerCase();
    final mined = known?.mined.contains(id) ?? false;
    (_Handed, int) outcome(int expiryHeight, {required bool answered}) => mined
        ? (_Handed.sent, expiryHeight)
        : known != null && known.height >= expiryHeight
        ? (_Handed.expired, expiryHeight)
        : (answered ? _Handed.sent : _Handed.unanswered, expiryHeight);
    if (await _loadSend(store, id) case final send?) {
      return outcome(send.expiryHeight, answered: send.accepted);
    }
    // A move is not among the sends. Its own record keeps the transaction
    // until a node answers, or until it can no longer be mined.
    final move = (await store.loadMoves())[id];
    if (move == null) return null;
    return outcome(move.expiryHeight, answered: !move.awaitingReply);
  }

  /// Whether [error] of a submission says that no answer came, and not that
  /// the node refused the transaction or that it never left the wallet.
  static bool _unanswered(Object error) => switch (error) {
    ZcashBroadcastRejectedException() || ZcashNotSubmittedException() => false,
    _ => true,
  };

  /// A trade or order must pay the amount it asks for.
  Future<void> checkPaysExactly(TxData prepared, Amount amount) async {
    if (prepared.amount == amount) return;
    await cancelSend(txData: prepared);
    throw const ZcashAmountShortException();
  }

  @override
  Future<void> cancelSend({required TxData txData}) async {
    final prepared = _preparedSend;
    if (prepared == null || !_matchesPrepared(txData, prepared)) return;
    _cancellingSend = prepared;
    try {
      await _sendMutex.protect(() async {
        if (identical(prepared, _preparedSend)) await _releaseCurrentPrepared();
      });
    } finally {
      if (identical(_cancellingSend, prepared)) _cancellingSend = null;
    }
  }

  /// Connects to the node and checks the birthday against it, and for a
  /// rescan forgets what was scanned. The scan itself is the next refresh,
  /// which this starts and does not wait for: from an old birthday it takes
  /// a long time, saves its progress as it goes and continues after a
  /// restart.
  @override
  Future<void> recover({required bool isRescan}) async {
    await _sendMutex.protect(() {
      // A rescan discards what a scan in progress finds, and would wait for
      // it: the scan stops at its next step.
      if (isRescan) _stateController?.close();
      return refreshMutex.protect(() async {
        if (isRescan) {
          try {
            final store = _stateStore;
            if (store == null) {
              throw StateError(
                'Zcash rescan requires an initialized sync checkpoint',
              );
            }
            ZcashPersistedWalletState? persisted;
            try {
              await _synchronizer();
              persisted = await store.load();
            } on ZcashStatePersistenceException catch (e, s) {
              // The state is what the wallet read from the chain, and a
              // rescan reads it again: a state that no longer loads does not
              // stop one.
              Logging.instance.w(
                '$runtimeType.recover() rebuilds a sync state that does not '
                'load',
                error: e,
                stackTrace: s,
              );
            }
            // A rescan cannot recover an unanswered submission from the chain.
            // Keep its reservations intact until the store can be read.
            await _loadSends();
            await _releaseCurrentPrepared();

            if (persisted != null) {
              final defaultAddress =
                  _viewingKeys?.transparent.defaultExternalAddress;
              final retained = <String, zcash.ZcashTransparentReceiver>{
                for (final receiver in _additionalTransparentReceivers)
                  receiver.address: receiver,
                for (final receiver
                    in persisted.syncState.transparent.receivers)
                  if (receiver.address != defaultAddress)
                    receiver.address: receiver,
              };
              _additionalTransparentReceivers = retained.values.toList();
            }

            // Reset only the encrypted chain checkpoint. Receiver rows,
            // wallet identity, and durable reservations survive a rescan.
            // The controller is closed first, so that a save of the scan it
            // stopped cannot write the old state back after the reset.
            _dropStateController();
            await store.reset();
            await _initializeStateController(_requireAccountSession());
          } catch (_) {
            // The controller of the scan that was stopped is not used again.
            _dropStateController();
            rethrow;
          }
        }
        // A restore checks the birthday the user gave against the tip.
        _restoring = !isRescan;
        try {
          await _synchronizer();
        } finally {
          _restoring = false;
        }
      });
    });
    unawaited(refresh());
  }

  /// Whether a restore is opening the sync: see [_validateBirthdayAgainst].
  bool _restoring = false;

  Object? _changingNode;

  @override
  Future<void> updateNode() async {
    if (_exited) return;
    final change = _changingNode = Object();
    _preview = null;
    _accountSession?.invalidateDispatch();
    _migrationSession?.invalidateDispatch();
    _dropStateController();
    try {
      await _requireWifi();
      if (_exited || _changingNode != change) return;
      final readiness = await _replaceConfiguredNode();
      if (_exited || _changingNode != change) return;
      _validateBirthdayAgainst(readiness);
      await _initializeStateController(_requireAccountSession());
    } catch (e, s) {
      if (_changingNode != change) return;
      // Do not keep syncing against the node that was replaced. The next sync
      // tries the configured node again and reports what is wrong with it.
      await _closeAccountSession();
      unawaited(_releaseOrphanedPrepared());
      Logging.instance.w(
        '$runtimeType.updateNode() could not open the configured node',
        error: e,
        stackTrace: s,
      );
    } finally {
      _seenByNodeAt = _migrationClock();
      if (_changingNode == change) _changingNode = null;
    }
  }

  /// The sync state, connecting to the configured node the first time it is
  /// needed and again after a connection that failed.
  Future<ZcashWalletStateController> _synchronizer() {
    if (_exited) throw StateError('This Zcash wallet is closed');
    Future<ZcashWalletStateController> open() {
      if (_changingNode != null) {
        throw StateError('The Zcash node is changing');
      }
      final controller = _stateController;
      if (controller != null) return Future.value(controller);
      return _openingStateController ??= _openStateController().whenComplete(
        () => _openingStateController = null,
      );
    }

    // Not next to a broadcast of the migration that the app lock or [exit]
    // cut the cool-down of.
    final wait = _migrationCoolDownLeft;
    if (!prefs.wifiOnly && wait <= Duration.zero) return open();
    return _migrationWait(wait).then((_) => _requireWifi()).then((_) {
      if (_exited) throw StateError('This Zcash wallet is closed');
      return open();
    });
  }

  /// Throws while the app is set to sync on Wi-Fi only and the device is
  /// not on Wi-Fi. The Electrum coins refuse every request to their node
  /// then: so does the wallet, for a refresh, a send and a rescan.
  Future<void> _requireWifi() async {
    if (!prefs.wifiOnly) return;
    _followWifi();
    if (!await _onWifi()) throw const ZcashWifiOnlyException();
  }

  /// Follows the device's connection from the first check of the setting
  /// to the wallet's exit. When the device leaves Wi-Fi while the app is
  /// set to sync on Wi-Fi only, the connection to the node is closed at
  /// once, which stops a scan under way, and [_requireWifi] refuses what
  /// comes next.
  void _followWifi() {
    if (_wifiSubscription != null || _exited) return;
    _wifiSubscription = _wifiChanges().listen(
      (onWifi) {
        if (onWifi || !prefs.wifiOnly || _exited) return;
        _migrationSession?.invalidateDispatch();
        if (_accountSession == null) return;
        unawaited(
          _closeAccountSession().then((_) => _releaseOrphanedPrepared()),
        );
      },
      // The check before each use of the connection still holds.
      onError: (Object _) {},
    );
  }

  Future<ZcashWalletStateController> _openStateController() async {
    final readiness = await _replaceConfiguredNode();
    _validateBirthdayAgainst(readiness);
    await _initializeStateController(_requireAccountSession());
    if (_exited) {
      // The wallet closed while this was connecting.
      await _closeAccountSession();
      throw StateError('This Zcash wallet is closed');
    }
    return _stateController ??
        (throw StateError('The Zcash node does not support wallet sync'));
  }

  /// After a sync that reached the tip this asks the node nothing: the next
  /// sync says whether it still answers. A request every 30 seconds would be
  /// seen next to a broadcast of the migration, or be missing around it, as
  /// the broadcast holds the refresh lock, and tell the node whose it is.
  @override
  Future<bool> pingCheck() async {
    try {
      await _requireWifi();
      if (_stateController?.synced ?? false) return true;
      return await _seenByNode(locked: false, () async {
        if (_stateController == null) {
          await _synchronizer();
          return true;
        }
        return _requireAccountSession().ping();
      });
    } catch (_) {
      // The app lock closes the connection, which says nothing of the node.
      return _applicationLocked && isConnected;
    }
  }

  /// Closes the connection and the sync over it. The wallet's keys and its
  /// stores stay, so a later sync can connect again.
  ///
  /// This runs outside [_sendMutex], so it leaves the send state alone: a
  /// send that was prepared over the connection can no longer be confirmed
  /// (see [_requirePreparedSession]) and [_releaseOrphanedPrepared] frees
  /// its notes.
  Future<void> _closeAccountSession() async {
    _refreshSnapshot = null;
    _dropStateController();
    final session = _accountSession;
    _accountSession = null;
    await session?.close();
  }

  /// A sync that is still running over the old controller must not save
  /// over the state of its replacement, or after its wallet was deleted.
  void _dropStateController() {
    _stateController?.close();
    _stateController = null;
  }

  /// Frees the notes of a prepared send whose connection is gone. It waits
  /// for [_sendMutex], so that it cannot run into a confirmation.
  Future<void> _releaseOrphanedPrepared() =>
      _sendMutex.protect(_releaseOrphanedPreparedLocked);

  Future<void> _releaseOrphanedPreparedLocked() async {
    final prepared = _preparedSend;
    if (prepared == null || _preparedSessionCurrent(prepared)) return;
    try {
      await _releaseCurrentPrepared();
    } catch (e, s) {
      Logging.instance.w(
        '$runtimeType could not release a prepared send',
        error: e,
        stackTrace: s,
      );
    }
    _preparedSend = null;
  }

  Future<ZcashSessionReadiness> _replaceConfiguredNode() async {
    final node = getCurrentNode();
    final session = _accountSession ??= _accountSessionFactory(
      cryptoCurrency.nativeNetwork,
    );
    final ZcashProxy? route;
    try {
      route = _routeTo(node);
    } catch (_) {
      _routeRefused = true;
      rethrow;
    }
    // Set before the connection is made, so that a change of the way to the
    // node while it is made closes it.
    _routeRefused = false;
    _route = route;
    final change = _changingNode;
    final isolation = route == null ? null : await _torIsolation();
    if (_exited || change != _changingNode) {
      throw StateError('The Zcash node is changing');
    }
    final readiness = await session.replaceNode(
      node,
      proxy: route,
      isolation: isolation,
    );
    _dropStateController();
    return readiness;
  }

  /// The username and password this wallet gives Tor's proxy for its own
  /// connection to the node. Tor gives it circuits that no other wallet's
  /// connections share. It is kept in the secure storage, so the wallet
  /// keeps them apart across reconnects and restarts.
  Future<String> _torIsolation() async {
    final reading = _torIsolationRead ??= _readTorIsolation();
    try {
      return await reading;
    } catch (_) {
      // The next connection reads it again.
      if (identical(_torIsolationRead, reading)) _torIsolationRead = null;
      rethrow;
    }
  }

  Future<String>? _torIsolationRead;

  Future<String> _readTorIsolation() async {
    final key = zcashTorIsolationKey(walletId);
    final stored = await secureStorageInterface.read(key: key);
    if (stored != null && stored.isNotEmpty) return stored;
    final isolation = _freshIsolation();
    await secureStorageInterface.write(key: key, value: isolation);
    return isolation;
  }

  /// A username and password for the SOCKS proxy that no connection used
  /// before.
  String _freshIsolation() {
    final random = Random.secure();
    return [
      for (var i = 0; i < 16; i++)
        random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ].join();
  }

  void _validateBirthdayAgainst(ZcashSessionReadiness readiness) {
    final birthdayHeight = info.restoreHeight;
    // A birthday the user gave for a restore is above the tip. Otherwise
    // the node may lag the one the birthday was read from by a few blocks,
    // and the sync waits for it, as it does for a node that falls behind.
    final lag = _restoring ? 0 : ZcashWalletStateController.maximumNodeLag;
    if (birthdayHeight > readiness.tipHeight + 1 + lag) {
      // Outside a restore the user cannot change the birthday: the node is
      // behind the wallet.
      if (!_restoring) {
        throw ZcashNodeBehindException(
          nodeHeight: readiness.tipHeight,
          walletHeight: birthdayHeight - 1,
        );
      }
      throw ZcashRestoreHeightAboveTipException(
        restoreHeight: birthdayHeight,
        tipHeight: readiness.tipHeight,
      );
    }
    if (birthdayHeight < 1 ||
        birthdayHeight > ZcashAccountSession.maximumBlockHeight) {
      throw StateError(
        'Zcash restore height must be between 1 and '
        '${ZcashAccountSession.maximumBlockHeight}',
      );
    }
  }

  @override
  Future<void> updateTransactions() async {
    final snapshot = _refreshSnapshot ?? await _sync();
    await _storeHistory(snapshot);
  }

  Future<ZcashWalletSnapshot> _sync() async =>
      (await _synchronizer()).refresh();

  final _rowsMutex = Mutex();

  /// Runs [write], which stores rows of the wallet in the app's database, for
  /// work that began while [opened] was the [_opened] of the wallet. [exit]
  /// waits for a write that has begun, and none begins after it: the rows of
  /// a wallet that is deleted then would come back. Nor does one of that work
  /// once the wallet is open again.
  Future<T> _storeRows<T>(Object? opened, Future<T> Function() write) =>
      _rowsMutex.protect(() {
        if (opened == null || !identical(opened, _opened)) {
          throw StateError('This Zcash wallet is closed');
        }
        return write();
      });

  /// Makes the stored transactions those of [snapshot], which holds the whole
  /// history since the wallet's birthday. A transaction that a reorg removed
  /// goes with the rest. A send that expired before it was mined stays, as
  /// expired.
  Future<void> _storeHistory(ZcashWalletSnapshot snapshot) async {
    final opened = _opened;
    _knownHistory = (
      mined: {
        for (final entry in snapshot.history.entries) entry.txid.toLowerCase(),
      },
      height: snapshot.chainHeight,
    );
    final stored = {
      for (final row
          in await mainDB.isar.transactionV2s
              .where()
              .walletIdEqualTo(walletId)
              .findAll())
        row.txid: row,
    };
    final sends = await _loadSends();
    final moves = await _transparentMoves();
    final unminedMoves = _unminedMoves(moves, snapshot);
    final expiredMoves = _expiredMoves(moves, snapshot, stored.keys.toSet());
    final timestamps = zcashHistoryTimestamps(
      snapshot: snapshot,
      pendingSends: sends,
      stored: stored,
      now: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      unminedMoves: [...unminedMoves, ...expiredMoves],
    );
    final transactions = ZcashStackStateMapper(walletId: walletId).transactions(
      snapshot.history,
      network: cryptoCurrency.nativeNetwork.ffiLabel,
      pendingSends: sends,
      timestamps: timestamps,
      chainHeight: snapshot.chainHeight,
      ownAddresses: await ownAddresses(snapshot),
      moveFees: {
        for (final entry in moves.entries) entry.key: entry.value.feeZatoshis,
      },
      ironwoodReceived: snapshot.ironwoodReceived,
      nu63ActivationHeight: _zip318Parameters.nu63ActivationHeight,
      moveAmounts: {
        for (final entry in moves.entries)
          if (entry.value.movedZatoshis > 0)
            entry.key: entry.value.movedZatoshis,
      },
      unminedMoves: unminedMoves,
      expiredMoves: expiredMoves,
    );
    final current = <String>{};
    for (final transaction in transactions) {
      current.add(transaction.txid);
      final row = stored[transaction.txid];
      if (row != null) transaction.id = row.id;
    }
    await _storeRows(
      opened,
      () => mainDB.isar.writeTxn(() async {
        await mainDB.isar.transactionV2s.deleteAll([
          for (final row in stored.values)
            if (!current.contains(row.txid)) row.id,
        ]);
        await mainDB.isar.transactionV2s.putAll(transactions);
      }),
    );
    await _tendSends(sends, moves, snapshot);
  }

  /// The sends of [sends] whose submission has no known outcome, which no
  /// block of [snapshot] holds and one still can.
  static List<zcash.ZcashWalletSend> _unansweredSends(
    List<zcash.ZcashWalletSend> sends,
    ZcashWalletSnapshot snapshot,
  ) => [
    // Also the send the confirmation view holds: a trade's view does not let
    // it go, and confirming it again after this reports it sent.
    for (final send in ZcashStackStateMapper.unminedSends(
      snapshot.history,
      sends,
      snapshot.chainHeight,
    ))
      if (!send.accepted) send,
  ];

  /// The moves of transparent coins that a node took and no block holds a
  /// while later. A move does not say when it was made: one found for the
  /// first time since the wallet was opened waits from now.
  List<MapEntry<String, ZcashMoveRecord>> _movesToHandAgain(
    Map<String, ZcashMoveRecord> moves,
    ZcashWalletSnapshot snapshot,
  ) {
    final mined = {
      for (final entry in snapshot.history.entries) entry.txid.toLowerCase(),
    };
    return [
      for (final move in moves.entries)
        if (!move.value.awaitingReply &&
            move.value.pool != 'orchard' &&
            move.value.outpoints.isNotEmpty &&
            !mined.contains(move.key) &&
            snapshot.chainHeight < move.value.expiryHeight &&
            snapshot.transparentCoins.containsAll(move.value.outpoints) &&
            snapshot.chainHeight -
                    _handedAt.putIfAbsent(
                      move.key,
                      () => snapshot.chainHeight,
                    ) >=
                ZcashProductionWalletSendService.handAgainAfterBlocks)
          move,
    ];
  }

  /// The sends of [sends] to hand to the node again at the height of
  /// [snapshot]: see [ZcashProductionWalletSendService.sendsToHandAgain].
  List<zcash.ZcashWalletSend> _sendsToHandAgain(
    List<zcash.ZcashWalletSend> sends,
    ZcashWalletSnapshot snapshot,
  ) => ZcashProductionWalletSendService.sendsToHandAgain(
    sends,
    mined: {
      for (final entry in snapshot.history.entries) entry.txid.toLowerCase(),
    },
    chainHeight: snapshot.chainHeight,
    handedAt: _handedAt,
  );

  /// What a refresh does for the sends on file. [listed] are those the
  /// history was made from, asked first: most refreshes find nothing to do.
  ///
  /// It hands to the node again each send that was submitted without
  /// learning the outcome, until the node takes it, and each that the node
  /// took and no block holds after a while.
  /// Such a send holds its notes until it is mined or expires, and may
  /// never have arrived. A node that has it refuses the copy, which changes
  /// nothing. The same goes for a move of transparent coins from [moves],
  /// which holds its coins.
  ///
  /// A refresh must not wait for a send: a rescan holds [_sendMutex] while
  /// it waits for the refresh. So this leaves the file alone while a send
  /// is under way, and the next refresh sees to it.
  Future<void> _tendSends(
    List<zcash.ZcashWalletSend> listed,
    Map<String, ZcashMoveRecord> moves,
    ZcashWalletSnapshot snapshot,
  ) {
    final store = _pendingSendStore;
    if (store == null ||
        _sendMutex.isLocked ||
        !(_unansweredSends(listed, snapshot).isNotEmpty ||
            _sendsToHandAgain(listed, snapshot).isNotEmpty ||
            _unansweredMoves(moves).isNotEmpty ||
            _movesToHandAgain(moves, snapshot).isNotEmpty)) {
      return Future.value();
    }
    return _sendMutex.protect(() async {
      // A wallet that was closed, to be deleted for instance, gets no file
      // written by a refresh that was still under way.
      if (_exited) return;
      try {
        await _tendSendsLocked(store, snapshot);
      } catch (e, s) {
        // The refresh does not fail for it: the next one tends them again.
        Logging.instance.w(
          '$runtimeType could not tend the sends on file',
          error: e,
          stackTrace: s,
        );
      }
    });
  }

  Future<void> _tendSendsLocked(
    ZcashEncryptedPendingSendStore store,
    ZcashWalletSnapshot snapshot,
  ) async {
    final sends = await _loadSends(store);
    final session = _accountSession;
    final generation = session?.generation;
    Future<ZcashSubmissionAcknowledgement> retry(
      String txid, {
      Set<String> outpoints = const {},
    }) => submitZcashDelivery(
      checkNetwork: _checkDispatchNetwork,
      invoke: deliveryOverride ?? store.invoke,
      txid: txid,
      retry: true,
      check: () {
        _requireUnfrozen(outpoints);
        if (_exited ||
            !identical(session, _accountSession) ||
            generation != session.generation ||
            _routeRefused ||
            !_dispatchAllowed(session)) {
          throw const ZcashNotSubmittedException(
            'The wallet connection changed',
          );
        }
      },
      submit: session!.submitTransactionHex,
    );
    Future<String> status(String id) async {
      final result = await (deliveryOverride ?? store.invoke)({
        'op': 'delivery',
        'action': 'status',
        'txid': id,
      });
      return result['delivery_status']! as String;
    }

    // The database keeps what the node answers. A refusal of a copy does not
    // say that the node has none: a node still starting refuses every
    // transaction, and takes it later. The next refresh hands it over again,
    // until a block holds it or it expires. Whatever a node answers to one
    // that a node took before, it stays so.
    //
    // Without an answer the others wait for the next refresh too, so that a
    // silent node holds the send lock for one submission and not for each of
    // them.
    var silent = session == null;
    for (final send in [
      ..._unansweredSends(sends, snapshot),
      ..._sendsToHandAgain(sends, snapshot),
    ]) {
      if (silent) break;
      final key = send.txid.toLowerCase();
      // Keep the rebroadcast interval on an ambiguous failure so the next
      // refresh can try another payment even if the database failed first.
      if (send.accepted) _handedAt[key] = snapshot.chainHeight;
      try {
        await retry(send.txid);
        _handedAt[key] = snapshot.chainHeight;
      } on ZcashReplayIneligible {
        _handedAt.remove(key);
        continue;
      } on ZcashBroadcastRejectedException catch (refusal) {
        if (ZcashProductionWalletSendService.nodeHasIt(refusal)) {
          _handedAt[key] = snapshot.chainHeight;
        }
      } catch (e, s) {
        Logging.instance.w(
          '$runtimeType could not hand a send to the node again',
          error: e,
          stackTrace: s,
        );
        silent = true;
      }
    }
    final mined = {
      for (final entry in snapshot.history.entries) entry.txid.toLowerCase(),
    };
    final moves = await store.loadMoves();
    if (session != null && !silent) {
      for (final move in _movesToHandAgain(moves, snapshot)) {
        if (_frozen(move.value.outpoints)) continue;
        _handedAt[move.key] = snapshot.chainHeight;
        try {
          await retry(move.key, outpoints: move.value.outpoints);
        } on ZcashReplayIneligible {
          _handedAt.remove(move.key);
          continue;
        } on ZcashBroadcastRejectedException {
          continue;
        } catch (e, s) {
          Logging.instance.w(
            '$runtimeType could not hand a move to the node again',
            error: e,
            stackTrace: s,
          );
          silent = true;
          break;
        }
      }
    }
    for (final move in _unansweredMoves(moves)) {
      if (!mined.contains(move.key) &&
          snapshot.chainHeight < move.value.expiryHeight) {
        // A transaction of a migration of Orchard funds is not handed to the
        // node during a sync: ZIP 318 keeps its broadcasts apart from the
        // wallet's syncs, and the migration's own broadcasts send it again.
        if (move.value.pool == 'orchard') continue;
        if (session == null || silent) continue;
        try {
          switch (await status(move.key)) {
            case 'refused' || 'absent':
              await store.updateMoves((moves) => moves.remove(move.key));
              continue;
            case 'accepted':
              await _moveAnswered(store, move.key);
              continue;
            case 'unknown':
              break;
            default:
              throw StateError('Unrecognized Zcash delivery status');
          }
        } catch (e, s) {
          // The others are handed to the node all the same.
          Logging.instance.w(
            '$runtimeType could not read the status of a move',
            error: e,
            stackTrace: s,
          );
          continue;
        }
        // The user froze a coin of it: the other moves are still submitted.
        if (_frozen(move.value.outpoints)) continue;
        try {
          // The last scan no longer sees all the coins, for example after
          // a competing spend. Keep the reservation in case of a reorg.
          if (!_holdsInputs(move.value, snapshot)) continue;
          await retry(move.key, outpoints: move.value.outpoints);
        } on ZcashReplayIneligible {
          continue;
        } on ZcashBroadcastRejectedException catch (refusal) {
          // A node that has it says so, and the move is sent. Otherwise, as
          // for a send, it keeps its transaction for the next refresh.
          if (!ZcashProductionWalletSendService.nodeHasIt(refusal)) continue;
        } catch (e, s) {
          Logging.instance.w(
            '$runtimeType could not submit an unanswered move again',
            error: e,
            stackTrace: s,
          );
          silent = true;
          continue;
        }
      }
      await _moveAnswered(store, move.key);
    }
  }

  /// Puts the sync off while the app is locked: see [_resume].
  @override
  Future<void> refresh() {
    _syncOwed = _applicationLocked;
    if (_applicationLocked) return Future<void>.value();
    // One that finds a broadcast or another refresh under way starts none.
    return refreshMutex.isLocked ? super.refresh() : _seenByNode(super.refresh);
  }

  @override
  Future<void> updateBalance() async {
    final refreshed = _refreshSnapshot;
    final snapshot = refreshed ?? await _sync();
    // The balance is the last update of a refresh.
    _refreshSnapshot = null;
    await _storeBalance(snapshot);
    if (refreshed != null) {
      await _migrationAfterSync(refreshed);
    }
  }

  /// The balance of [snapshot] with the sends and moves on record.
  Future<Balance> _balanceOf(ZcashWalletSnapshot snapshot) async =>
      ZcashStackStateMapper(walletId: walletId).balance(
        snapshot,
        pendingSends: await _loadSends(),
        ownAddresses: await ownAddresses(snapshot),
        unminedMoves: _unminedMoves(await _transparentMoves(), snapshot),
      );

  Future<void> _storeBalance(ZcashWalletSnapshot snapshot) async {
    final opened = _opened;
    final balance = await _balanceOf(snapshot);
    await _storeRows(
      opened,
      () => info.updateBalance(newBalance: balance, isar: mainDB.isar),
    );
  }

  /// The recorded moves of [moves] that may still be mined at the height of
  /// [snapshot]. One is listed, and counted in the balance, from its
  /// submission until a block holds it or it can no longer be mined. One
  /// that a block holds stays here while [snapshot] still counts its coins,
  /// read before that block.
  static List<ZcashUnminedMove> _unminedMoves(
    Map<String, ZcashMoveRecord> moves,
    ZcashWalletSnapshot snapshot,
  ) => [
    for (final entry in moves.entries)
      if (snapshot.chainHeight < entry.value.expiryHeight &&
          // A move whose inputs another transaction spent is never mined.
          _holdsInputs(entry.value, snapshot) &&
          entry.value.movedZatoshis > 0)
        (
          txid: entry.key,
          movedZatoshis: entry.value.movedZatoshis,
          feeZatoshis: entry.value.feeZatoshis,
          pool: entry.value.pool,
        ),
  ];

  static bool _holdsInputs(
    ZcashMoveRecord move,
    ZcashWalletSnapshot snapshot,
  ) =>
      snapshot.transparentCoins.containsAll(move.outpoints) &&
      (move.orchardNote == null ||
          snapshot.orchardNotes.contains(move.orchardNote));

  /// The recorded moves of [moves] that can no longer be mined at the height
  /// of [snapshot]. Those no block holds are listed as expired, and count
  /// for nothing in the balance. One whose coins another transaction spent
  /// before it expired left the history then, and does not return: of those
  /// whose coins are gone, the ones still [listed] stay.
  static List<ZcashUnminedMove> _expiredMoves(
    Map<String, ZcashMoveRecord> moves,
    ZcashWalletSnapshot snapshot,
    Set<String> listed,
  ) => [
    for (final entry in moves.entries)
      if (snapshot.chainHeight >= entry.value.expiryHeight &&
          (listed.contains(entry.key) || _holdsInputs(entry.value, snapshot)) &&
          entry.value.movedZatoshis > 0)
        (
          txid: entry.key,
          movedZatoshis: entry.value.movedZatoshis,
          feeZatoshis: entry.value.feeZatoshis,
          pool: entry.value.pool,
        ),
  ];

  @override
  // The wallet's transparent coins are listed for coin control, which
  // moves the ones the user chooses to Ironwood and keeps a frozen one out
  // of every move. A send spends none of them: it pays from Ironwood. The
  // coins of a move that may still be mined are on their way out, and are
  // hidden unless their row holds a freeze that must survive a retry.
  Future<bool> updateUTXOs() async {
    final opened = _opened;
    final persisted = await _stateStore?.load();
    if (persisted == null) return false;
    // A freeze is kept in the row of its coin, and a coin that is not
    // listed loses it. The coins are listed only as of a refresh that read
    // the transparent addresses through the tip: after a rescan, or while
    // the node's answer for them is behind, the state holds too few of
    // them, and the rows stay as they are.
    if (persisted.syncState.transparent.refreshedThroughHeight !=
        persisted.observedChainHeight) {
      return false;
    }
    final moving = await _movingOutpointsAt(persisted.observedChainHeight);
    return _storeRows(
      opened,
      () => mainDB.updateUTXOs(
        walletId,
        [
          for (final coin in persisted.syncState.transparent.unspentOutputs)
            UTXO(
              walletId: walletId,
              txid: coin.txid,
              vout: coin.outputIndex,
              value: coin.valueZatoshis,
              name: '',
              isBlocked: false,
              blockedReason: null,
              isCoinbase: coin.isCoinbase,
              blockHash: coin.blockHash,
              blockHeight: coin.minedHeight,
              // A coin row counts its confirmations only with the time of
              // its block. A block the node gave no time for is rare, and
              // its coins are not shown as unconfirmed for it.
              blockTime:
                  coin.blockTime ?? persisted.blockTimes[coin.minedHeight] ?? 0,
              address: coin.address,
            ),
        ],
        hideIfUnblocked: (coin) => moving.contains('${coin.txid}:${coin.vout}'),
      ),
    );
  }

  @override
  Future<void> updateChainHeight() async {
    final opened = _opened;
    _refreshSnapshot = null;
    final snapshot = await _sync();
    _refreshSnapshot = snapshot;
    await _storeRows(
      opened,
      () => info.updateCachedChainHeight(
        newHeight: snapshot.chainHeight,
        isar: mainDB.isar,
      ),
    );
  }

  @override
  Future<Amount> estimateFeeFor(Amount amount, BigInt feeRate) =>
      estimateFeeTo(null, amount);

  /// What [estimateFeeFor] gives for a payment of [amount] to [addresses],
  /// together. A recipient outside Ironwood adds to the fee: see
  /// [estimateZip317Fee]. An address that is not given yet, or cannot be
  /// read, is taken for a shielded one, and so is no address at all.
  Future<Amount> estimateFeeTo(List<String>? addresses, Amount amount) async {
    final tip = _feeTip;
    final fees = _feesAt(tip);
    zcash.ProposalOutputPool poolOf(String address) {
      if (address.isEmpty) return zcash.ProposalOutputPool.ironwood;
      try {
        return ZcashProductionWalletSendService.outputPool(
          network: cryptoCurrency.nativeNetwork,
          recipient: address,
          fees: fees,
        );
      } catch (_) {
        // The form reports an address it cannot read.
        return zcash.ProposalOutputPool.ironwood;
      }
    }

    final pools = [
      for (final address in addresses ?? const <String>[]) poolOf(address),
    ];
    final notes = {...?_stateController?.spendableNotes};
    // A note above the anchor of a send cannot be spent yet.
    _stateController?.unanchoredNotes.forEach(notes.remove);
    // As in the balance, the notes of a send that is not mined yet are not
    // free to spend.
    for (final send in await _loadSends()) {
      if (!send.isExpiredAt(tip)) send.nullifiers.forEach(notes.remove);
    }
    return _amount(
      estimateZip317Fee(
        notes.values,
        amount.raw,
        fees,
        pools.isEmpty ? const [zcash.ProposalOutputPool.ironwood] : pools,
      ),
    );
  }

  // Send preparation can sync the controller ahead of the cached balance.
  int get _feeTip =>
      _stateController?.observedChainHeight ?? info.cachedChainHeight;

  zcash.NativeZcashFees _feesAt(int tip) => zcash.NativeZcashFees(
    network: cryptoCurrency.nativeNetwork.ffiLabel,
    targetHeight: tip + 1,
  );

  /// Estimate the fee from the largest notes first, as a send does.
  @visibleForTesting
  static int estimateZip317Fee(
    Iterable<int> noteValues,
    BigInt amount,
    zcash.NativeZcashFees fees, [
    List<zcash.ProposalOutputPool> pools = const [
      zcash.ProposalOutputPool.ironwood,
    ],
  ]) {
    final values = noteValues.toList()..sort((a, b) => b.compareTo(a));
    var notes = 0;
    var value = BigInt.zero;
    final fee = ZcashProductionWalletSendService.paymentFee(fees, pools);
    for (final note in values) {
      if (notes >= 2 && note <= fees.marginal) break;
      value += BigInt.from(note);
      notes++;
      if (value >= amount + BigInt.from(fee(notes))) break;
    }
    return fee(notes);
  }

  @override
  Future<FeeObject> get fees async {
    final fee = BigInt.from(_feesAt(_feeTip).minimum);
    return FeeObject(
      numberOfBlocksFast: 1,
      numberOfBlocksAverage: 1,
      numberOfBlocksSlow: 1,
      fast: fee,
      medium: fee,
      slow: fee,
    );
  }

  /// Whether [exit] closed the wallet, as leaving its view does when it is
  /// not kept syncing. [init] opens it again.
  bool get isClosed => _exited;

  @override
  Future<void> exit() =>
      _exiting ??= _exit().whenComplete(() => _exiting = null);

  Future<void> _exit() async {
    // From here no sync opens a connection or writes wallet state, until
    // [init] opens the wallet again. The refresh that this ends did not fail:
    // no view is told that it did.
    _opened = null;
    doNotFireRefreshEvents = true;
    _openWallets.remove(_registration);
    _preview = null;
    _migrationBroadcastTimer?.cancel();
    _migrationBroadcastTimer = null;
    _endMigrationWaits();
    for (final subscription in _torSubscriptions) {
      unawaited(subscription.cancel());
    }
    _torSubscriptions.clear();
    prefs.removeListener(_killSwitchChanged);
    try {
      unawaited(_wifiSubscription?.cancel());
      _wifiSubscription = null;
      // What waits for a scan stops waiting, and the scan stops at its next
      // step, without waiting for the send lock.
      _stateController?.close();
      // A restore holds the send lock while it connects to the node, which
      // can take a minute through Tor: the connection stops now, and the
      // restore with it, as when it is cancelled.
      if (_restoring) await _closeAccountSession();
      // A broadcast of the migration loses its connection, and a step that
      // is being built stops waiting for sync. Each finishes before the
      // wallet is closed, or deleted, and writes nothing after it.
      unawaited(_migrationSession?.close());
      await _migrationMutex.protect(() async {});
      // A send that is being submitted finishes first.
      await _sendMutex.protect(() async {
        await _closeAccountSession();
        await _releaseOrphanedPreparedLocked();
      });
    } finally {
      try {
        await _stateStore?.close();
      } finally {
        try {
          await _pendingSendStore?.close();
        } finally {
          // Rows that are being written are there before those of the wallet
          // are deleted: see [_storeRows].
          await _rowsMutex.protect(() async {});
          await super.exit();
        }
      }
    }
  }

  Future<void> _initializeStateController(ZcashAccountSession session) async {
    final client = session.syncClient;
    if (client == null) return;
    final ufvk = _ufvk;
    final fingerprint = _accountFingerprint;
    final accountMetadata = _accountMetadata;
    final viewingKeys = _viewingKeys;
    if (ufvk == null ||
        fingerprint == null ||
        accountMetadata == null ||
        viewingKeys == null) {
      throw StateError('Zcash account identity is not initialized');
    }
    final birthdayHeight = info.restoreHeight;
    if (birthdayHeight < 1) {
      throw StateError(
        'Zcash requires a validated positive restore height before syncing',
      );
    }
    final network = cryptoCurrency.nativeNetwork.ffiLabel;
    final stateStore = _stateStore;
    final pendingStore = _pendingSendStore;
    if (stateStore == null || pendingStore == null) {
      throw StateError('Zcash wallet files are not initialized');
    }
    final controller = await ZcashWalletStateController.open(
      store: stateStore,
      accountFingerprint: fingerprint,
      network: network,
      birthdayHeight: birthdayHeight,
      loadBirthdayTreeState: client.getTreeState,
      saplingActivationHeight: cryptoCurrency.saplingActivationHeight,
      // A wallet that was closed, to be deleted for instance, gets no file
      // written by an open that was still under way.
      requireOpen: () {
        if (_exited) throw StateError('This Zcash wallet is closed');
      },
      ufvk: ufvk,
      source: client,
      onProgress: _reportScanProgress,
      accountMetadata: accountMetadata,
      viewingKeys: viewingKeys,
      additionalTransparentReceivers: _additionalTransparentReceivers,
      transparentDiscovery: _transparentReceiverDiscovery,
      transparentActivity: client is ZcashLightwalletdTransparentClient
          ? (addresses, startHeight, chainHeight) =>
                (client as ZcashLightwalletdTransparentClient)
                    .getTransparentAddressActivity(
                      addresses,
                      startHeight: startHeight,
                      chainHeight: chainHeight,
                    )
          : null,
      refreshTransparent: client is ZcashLightwalletdTransparentClient
          ? (state, knownSpentOutpoints) =>
                (client as ZcashLightwalletdTransparentClient)
                    .getTransparentRefresh(
                      state,
                      maxRangeSize: 1000,
                      knownSpentOutpoints: knownSpentOutpoints,
                    )
          : null,
    );
    if (!identical(_accountSession, session)) {
      // The connection was closed or replaced while the state loaded.
      controller.close();
      throw StateError('The Zcash node changed while the wallet was opening');
    }
    _dropStateController();
    _stateController = controller;
  }

  /// Tells the views how far a scan is: the share of the blocks since the
  /// wallet's birthday that are scanned. A scan from an old birthday takes a
  /// long time, and a range is a hundred blocks, so this reports once a
  /// second at most. The steps of the refresh that follow the scan report
  /// their own fixed figures, as for every coin, so the figure passes
  /// through those once the scan is done.
  void _reportScanProgress(int scannedThrough, int chainHeight) {
    try {
      _waitingForSync?.call(
        scannedThrough - info.restoreHeight + 1,
        chainHeight - info.restoreHeight + 1,
      );
    } on ZcashPreparationCancelledException {
      // The shared sync continues after this caller leaves.
    }
    if (doNotFireRefreshEvents) return;
    final now = DateTime.now();
    final last = _scanProgressReported;
    if (last != null && now.difference(last) < const Duration(seconds: 1)) {
      return;
    }
    _scanProgressReported = now;
    final fraction = scanFraction(
      birthday: info.restoreHeight,
      scannedThrough: scannedThrough,
      chainHeight: chainHeight,
    );
    if (fraction == null) return;
    _fireRefreshPercent(fraction);
  }

  /// [_reportScanProgress], which a scan of native blocks calls.
  @visibleForTesting
  void reportScanProgress(int scannedThrough, int chainHeight) =>
      _reportScanProgress(scannedThrough, chainHeight);

  /// The share of the blocks from [birthday] to [chainHeight] that are
  /// scanned. Null at the tip, which the refresh reports itself.
  @visibleForTesting
  static double? scanFraction({
    required int birthday,
    required int scannedThrough,
    required int chainHeight,
  }) {
    final total = chainHeight - birthday + 1;
    if (total <= 0 || scannedThrough >= chainHeight) return null;
    return ((scannedThrough - birthday + 1) / total).clamp(0.0, 1.0);
  }

  Amount _amount(int zatoshis) => Amount(
    rawValue: BigInt.from(zatoshis),
    fractionDigits: cryptoCurrency.fractionDigits,
  );

  ZcashAccountSession _requireAccountSession() =>
      _accountSession ??
      (throw StateError('Zcash requires an initialized account session'));

  /// The addresses of the wallet a send can be seen to pay: the three it
  /// shows, and the transparent addresses of [snapshot]. What a send pays to
  /// one of them stays in the wallet, in the pool of that address. Another
  /// diversified address of the wallet's keys is not among them: what a send
  /// pays to one is counted as paid out until a block holds it.
  @visibleForTesting
  Future<Set<String>> ownAddresses(ZcashWalletSnapshot snapshot) async => {
    for (final row in await mainDB.getAddresses(walletId).findAll()) row.value,
    ...snapshot.transparentAddresses,
  };

  /// The Unified Address the wallet shows.
  Future<String> _unifiedAddress() async {
    final rows = await mainDB.getAddresses(walletId).findAll();
    final matches = rows.where((row) => row.type == AddressType.zcashUnified);
    if (matches.length != 1) {
      throw StateError('Zcash wallet has no unambiguous Unified Address');
    }
    return matches.single.value;
  }

  /// Whether [prepared] was built on the connection that is open now, and
  /// that no change of the node is about to close.
  bool _preparedSessionCurrent(ZcashPreparedWalletSend prepared) {
    final session = _accountSession;
    return session != null &&
        _changingNode == null &&
        identical(session, _preparedSession) &&
        session.generation == prepared.sessionGeneration;
  }

  void _requirePreparedSession(
    ZcashPreparedWalletSend prepared,
    ZcashAccountSession session,
  ) {
    if (!identical(_requireAccountSession(), session) ||
        !_preparedSessionCurrent(prepared)) {
      throw StateError(
        'The Zcash node changed after preparation; prepare again',
      );
    }
  }

  // No asynchronous gap when the preference allows any connection.
  Future<void>? _checkDispatchNetwork() =>
      prefs.wifiOnly ? _requireWifi() : null;

  bool _dispatchAllowed(ZcashAccountSession session) {
    if (_exited || _changingNode != null || !session.canSubmit) return false;
    try {
      final node = getCurrentNode();
      return session.isReadyFor(node, proxy: _routeTo(node));
    } on Object {
      return false;
    }
  }

  /// [_requirePreparedSession] at the moment before the bytes leave, where
  /// a refusal says that nothing was submitted.
  void _requireSubmittable(
    ZcashPreparedWalletSend prepared,
    ZcashAccountSession session,
  ) {
    try {
      _requirePreparedSession(prepared, session);
      if (identical(_cancellingSend, prepared)) {
        throw const ZcashNotSubmittedException('The send was cancelled');
      }
      if (!_dispatchAllowed(session)) {
        throw const ZcashNotSubmittedException('The wallet connection changed');
      }
    } on StateError catch (error) {
      throw ZcashNotSubmittedException(error.message);
    }
  }

  Future<void> _releaseCurrentPrepared() async {
    final prepared = _preparedSend;
    final store = _pendingSendStore;
    if (prepared == null || store == null) return;
    if (prepared is ZcashWalletProposal) {
      // A consumed token cannot release a submitted spend. Closing the
      // handle also discards any outstanding in-memory authorization.
      final discarded = prepared
          .discard(deliveryOverride ?? store.invoke)
          .catchError((Object _) {});
      // The database does it once a step that is being built is done.
      if (!_building.containsKey(this)) await discarded;
    }
    _preparedSend = null;
  }

  ({String address, BigInt amount, Uint8List? memo}) _resolveStackPayment({
    required String address,
    required BigInt amount,
    required String? memo,
  }) {
    final suppliedMemo = memo == null || memo.isEmpty
        ? null
        : Uint8List.fromList(utf8.encode(memo));
    if (suppliedMemo != null && suppliedMemo.length > 512) {
      throw ArgumentError('Zcash memo exceeds 512 bytes');
    }
    if (!address.toLowerCase().startsWith('zcash:')) {
      return (address: address, amount: amount, memo: suppliedMemo);
    }
    final request = zcash.parseZcashUri(address);
    if (request == null) throw ArgumentError('Invalid ZIP-321 payment request');
    if (request.payments.length != 1) {
      throw UnsupportedError(
        'Multi-recipient ZIP-321 requires backend multi-output reservations',
      );
    }
    final payment = request.payments.single;
    if (payment.amountZatoshis != null && payment.amountZatoshis != amount) {
      throw ArgumentError(
        'ZIP-321 amount conflicts with the Stack send amount',
      );
    }
    if (payment.memo != null &&
        suppliedMemo != null &&
        !_bytesEqual(payment.memo!, suppliedMemo)) {
      throw ArgumentError('ZIP-321 memo conflicts with the Stack send memo');
    }
    return (
      address: payment.address,
      amount: payment.amountZatoshis ?? amount,
      memo: payment.memo ?? suppliedMemo,
    );
  }

  Uint8List _preparedDigest(ZcashPreparedWalletSend prepared) {
    final outputCommitment = prepared.paymentOutputs
        .map(
          (output) =>
              '${output.encodedRecipient}:${output.amountZatoshis}:'
              '${output.memo == null ? '' : base64Url.encode(output.memo!)}',
        )
        .join('|');
    return Uint8List.fromList(
      sha256
          .convert(
            utf8.encode(
              '${prepared.txid}|${prepared.token ?? prepared.transactionHex}|'
              '$outputCommitment|'
              '${prepared.feeZatoshis}',
            ),
          )
          .bytes,
    );
  }

  /// The text of the memo bytes of a prepared output, as the confirmation
  /// shows it, or null when there are none.
  String? _memoText(Uint8List? memo) => memo == null || memo.isEmpty
      ? null
      : utf8.decode(memo, allowMalformed: true);

  bool _matchesPrepared(TxData txData, ZcashPreparedWalletSend prepared) {
    final recipients = txData.recipients;
    final outputs = prepared.paymentOutputs;
    final shownMemo = txData.memo == null || txData.memo!.isEmpty
        ? null
        : txData.memo;
    if (shownMemo !=
            (outputs.length == 1 ? _memoText(outputs.single.memo) : null) ||
        txData.txid != prepared.txid ||
        txData.raw != prepared.transactionHex ||
        txData.fee?.raw != BigInt.from(prepared.feeZatoshis) ||
        recipients == null ||
        recipients.length != outputs.length ||
        !_bytesEqual(txData.vExtraData, _preparedDigest(prepared))) {
      return false;
    }
    for (var index = 0; index < outputs.length; index++) {
      if (recipients[index].address != outputs[index].encodedRecipient ||
          recipients[index].amount.raw !=
              BigInt.from(outputs[index].amountZatoshis)) {
        return false;
      }
    }
    return true;
  }

  List<Address> _receiverRows(zcash.UnifiedAddressSet derived) {
    final values = <(String, AddressType)>[
      (derived.ua, AddressType.zcashUnified),
      if (derived.saplingAddress case final address?)
        (address, AddressType.zcashSapling),
      if (derived.transparentAddress case final address?)
        (
          address,
          cryptoCurrency.getAddressType(address) ??
              (throw StateError(
                'Derived Zcash transparent receiver has no address type',
              )),
        ),
    ];
    return [
      for (final (value, type) in values)
        Address(
          walletId: walletId,
          value: value,
          publicKey: const [],
          derivationIndex: 0,
          derivationPath: null,
          type: type,
          subType: AddressSubType.receiving,
        ),
    ];
  }
}

bool _bytesEqual(List<int>? left, List<int>? right) {
  if (identical(left, right)) return true;
  if (left == null || right == null || left.length != right.length) {
    return false;
  }
  for (var i = 0; i < left.length; i++) {
    if (left[i] != right[i]) return false;
  }
  return true;
}

/// A restore height above the chain's tip, which no block has reached.
class ZcashRestoreHeightAboveTipException implements Exception {
  const ZcashRestoreHeightAboveTipException({
    required this.restoreHeight,
    required this.tipHeight,
  });

  final int restoreHeight;
  final int tipHeight;

  @override
  String toString() =>
      'The restore height $restoreHeight is above the chain\'s current '
      'height $tipHeight. Enter a lower one.';
}
