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
  static Future<void> lockApplication() async {
    _applicationLocked = true;
    try {
      await Future.wait([
        for (final entry in _openWallets.toList())
          if (entry.target case final wallet?) wallet._suspend(),
      ]);
    } finally {
      await ZcashWalletDatabase.lockApplication();
    }
  }

  Future<void> _suspend() async {
    // The refresh that this ends did not fail: no view is told that it did.
    doNotFireRefreshEvents = true;
    if (refreshMutex.isLocked) _syncOwed = true;
    _accountSession?.invalidateDispatch();
    _changingNode = null;
    await Future.wait([_closeAccountSession(), _releaseOrphanedPrepared()]);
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

  /// Puts the sync off while the app is locked: see [_resume].
  @override
  Future<void> refresh() {
    _syncOwed = _applicationLocked;
    return _applicationLocked ? Future<void>.value() : super.refresh();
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
    unawaited(() async {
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
    }());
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
    _pendingSendStore = ZcashEncryptedPendingSendStore(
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
      // The fees of the moves and of the send are paid from the funds.
      final moved = [for (final move in moves) ...move.moved];
      if (error.coveredWith(moved)) {
        throw ZcashFundsOutsideIronwoodException(
          moves.fold(0, (total, move) => total + move.available),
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
    // Cancellation stops this caller waiting for the shared refresh.
    _waitingForSync = onSyncProgress;
    final ZcashWalletSnapshot snapshot;
    final ZcashWalletStateController controller;
    try {
      controller = await cancellation.stopWaitingFor(_synchronizer());
      snapshot = await cancellation.stopWaitingFor(controller.refresh());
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
  Future<Map<ZcashMovablePool, Amount>> movableFunds() async {
    final persisted = await _stateStore?.load();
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
    () async {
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
    },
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
    _accountSession?.invalidateDispatch();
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

    if (!prefs.wifiOnly) return open();
    return _requireWifi().then((_) {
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

  @override
  Future<bool> pingCheck() async {
    try {
      await _requireWifi();
      if (_stateController == null) {
        await _synchronizer();
        return true;
      }
      return await _requireAccountSession().ping();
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
      pendingSends: sends,
      timestamps: timestamps,
      chainHeight: snapshot.chainHeight,
      ownAddresses: await ownAddresses(snapshot),
      moveFees: {
        for (final entry in moves.entries) entry.key: entry.value.feeZatoshis,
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

  @override
  Future<void> updateBalance() async {
    final refreshed = _refreshSnapshot;
    final snapshot = refreshed ?? await _sync();
    // The balance is the last update of a refresh.
    _refreshSnapshot = null;
    await _storeBalance(snapshot);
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
  ) => snapshot.transparentCoins.containsAll(move.outpoints);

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
      await prepared
          .discard(deliveryOverride ?? store.invoke)
          .catchError((Object _) {});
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
