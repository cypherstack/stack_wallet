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

/// The last block a transaction prepared for [targetHeight] on [network]
/// can be mined in: 40 blocks of 75 seconds after it, as zcashd and zebrad
/// give one, which are 120 of the 25 second blocks that NU7 brings. The
/// backend's ZIP 318 parameters hold where NU7 activates on [network].
int zcashExpiryHeight(zcash.ZcashConsensusNetwork network, int targetHeight) =>
    targetHeight +
    40 *
        zcash.Zip318Parameters.forNetwork(network).blockSpacing
            .blocksPerReferenceBlock(targetHeight);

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

  /// Where the chain's Sapling pool begins, as the node says.
  int? _saplingActivationHeight;
  ZcashEncryptedWalletStateStore? _stateStore;
  ZcashEncryptedPendingSendStore? _pendingSendStore;
  ZcashScanExecutor? _scanExecutor;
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

  /// The txids of the sends a node has answered [_tendSends] for.
  final _resubmitted = <String>{};

  /// The transactions the last refresh, or the sync of a confirmation,
  /// found in blocks, by lower-case txid, and the tip it read them at. Null
  /// until one since the wallet was opened.
  ({Set<String> mined, int height})? _knownHistory;

  /// The height each send was last handed to a node at by a refresh, by
  /// lower-case txid: see
  /// [ZcashProductionWalletSendService.sendsToHandAgain].
  final _handedAt = <String, int>{};

  /// Stops the scans of the current [_stateController] at their next step.
  ZcashRecoveryCancellationToken? _scanCancellation;
  ZcashPreparedWalletSend? _preparedSend;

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
  bool _exited = false;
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

  /// Told what the reading of witnesses has read while a send or a move
  /// waits for it.
  void Function(int scannedBlocks, int totalBlocks)? _witnessListener;

  final _preparationProgress = ValueNotifier<String?>(null);
  ZcashPreparationCancellation? _preparation;

  /// What a send that is being prepared is doing, when it takes long: how
  /// much of the Sapling parameters it has downloaded, or how many of the
  /// blocks it reads for the witnesses of its notes are read. Null
  /// otherwise. The send views show it while they wait. A move shows the
  /// download here too.
  ValueListenable<String?> get preparationProgress => _preparationProgress;

  /// Stops the send that is being prepared: it stops waiting for the
  /// refresh and the reading of witnesses, and stops its own reading at the
  /// next piece of blocks. Its [prepareSend] throws
  /// [ZcashPreparationCancelledException], and holds no notes.
  void cancelPreparation() => _preparation?.cancel();

  ZcashMemoReader _memoReader = readZcashMemos;

  /// Replaces the reading of a transaction's memos, which the backend does
  /// with the wallet's viewing key.
  @visibleForTesting
  void configureMemoReader(ZcashMemoReader reader) => _memoReader = reader;

  /// The memos looked up since the wallet was opened, by lower-case txid.
  /// An empty one stands for a transaction that has none.
  final _memos = <String, String>{};

  /// The lookups under way, by lower-case txid and the height they were
  /// asked with, so that details opened twice at once ask and read once.
  final _memoLookups = <(String, int?), Future<String?>>{};

  /// The memo of the transaction [txid], or null when it has none that the
  /// wallet can read.
  ///
  /// A payment the wallet made has its memo on file with the send. For
  /// another transaction that is in a block, at [minedHeight], the wallet
  /// asks the node for the transaction and reads the memos of the outputs
  /// its viewing key opens. The request tells the node which transaction is
  /// looked at, so it is made from here, when the user opens that
  /// transaction, and once: what was read is kept in the wallet's encrypted
  /// file. No memo is written to the database, which is not encrypted.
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
      final known = _memos[key] ?? await _memoOnFile(key);
      if (known != null) {
        _memos[key] = known;
        return known.isEmpty ? null : known;
      }
      final ufvk = _ufvk;
      if (minedHeight == null || ufvk == null) return null;
      // A step of a migration that is not on file, as after a restore, has
      // no memo either, and the node is not asked for it.
      if (await _shapedAsMigrationStep(key)) {
        _memos[key] = '';
        return null;
      }
      // Over the wallet's connection, which this opens when the wallet was
      // opened a moment ago and has none yet.
      await _synchronizer();
      final memo = joinZcashMemos(
        await _memoReader((
          network: cryptoCurrency.nativeNetwork,
          transactionHex: await _requireAccountSession().transactionHex(key),
          ufvk: ufvk,
          minedHeight: minedHeight,
          regtestNu63ActivationHeight: _regtestNu63ActivationHeight,
        )),
      );
      // Kept first, so that a file that cannot be written loses what was
      // read only when the wallet is closed.
      _memos[key] = memo;
      // A wallet that was closed, to be deleted for instance, gets no file
      // written.
      if (!_exited) {
        try {
          await _pendingSendStore?.saveMemo(key, memo);
        } catch (e, s) {
          Logging.instance.w(
            '$runtimeType could not keep the memo of a transaction in its '
            'file',
            error: e,
            stackTrace: s,
          );
        }
      }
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

  /// The memo on file for [txid]: that of the send the wallet made, or the
  /// one read from the chain before. Empty when the transaction has none,
  /// and null when the file does not say.
  Future<String?> _memoOnFile(String txid) async {
    final store = _pendingSendStore;
    if (store == null) return null;
    for (final record in (await store.load()).records) {
      if (record.txid.toLowerCase() != txid) continue;
      return joinZcashMemos([
        for (final output in record.paymentOutputs)
          zcashMemoText(output.memoHex),
      ]);
    }
    // A move has none. A step of a migration went to the node on a circuit
    // of its own, and asking for it would tie it to this wallet.
    if ((await store.loadMoves()).containsKey(txid)) return '';
    final read = (await store.loadMemos())[txid];
    return read == null ? null : zcashMemoDisplayText(read);
  }

  /// Whether the transaction [txid] of the history has the shape of a step
  /// of a ZIP 318 migration, which the history lists as a transfer to self.
  Future<bool> _shapedAsMigrationStep(String txid) async {
    final state = (await _stateStore?.load())?.syncState;
    if (state == null) return false;
    for (final entry in state.history().entries) {
      if (entry.txid.toLowerCase() != txid) continue;
      return ZcashStackStateMapper.isUnrecordedOrchardTransfer(
            entry,
            ZcashWalletSnapshot.ironwoodReceivedOf(state)[entry.protocolTxid],
          ) ||
          ZcashStackStateMapper.isUnrecordedOrchardPreparation(
            entry,
            _zip318Parameters.nu63ActivationHeight,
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
  @visibleForTesting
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
    try {
      await _exiting;
    } catch (_) {
      // The exit reports its own failure.
    }
    // Opening a wallet that was closed with [exit] makes it usable again.
    _exited = false;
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
    // The wallet's two files depend on its identity only, so what they hold
    // can be read before the node is reached.
    final root = await StackFileSystem.applicationRootDirectory();
    final network = cryptoCurrency.nativeNetwork.ffiLabel;
    final fingerprint = metadata.fingerprint;
    _stateStore = ZcashEncryptedWalletStateStore(
      path: zcashWalletPersistencePath(
        applicationRoot: root,
        walletId: walletId,
        suffix: zcashWalletStateSuffix,
      ),
      walletId: walletId,
      network: network,
      accountFingerprint: fingerprint,
      secureStorage: secureStorageInterface,
    );
    _pendingSendStore = ZcashEncryptedPendingSendStore(
      path: zcashWalletPersistencePath(
        applicationRoot: root,
        walletId: walletId,
        suffix: zcashPendingSendSuffix,
      ),
      walletId: walletId,
      network: network,
      accountFingerprint: fingerprint,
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
    await mainDB.updateOrPutAddresses(receiverRows);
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
        await info.updateRestoreHeight(
          newRestoreHeight: readiness.tipHeight + 1,
          isar: mainDB.isar,
        );
        await _initializeStateController(_requireAccountSession());
      } catch (_) {
        await _closeAccountSession();
        rethrow;
      }
    }
    await super.init();
  }

  @override
  Future<void> checkSaveInitialReceivingAddress() async {}

  @override
  Future<TxData> prepareSend({required TxData txData}) {
    final cancellation = _preparation = ZcashPreparationCancellation();
    return () async {
      await _fetchSaplingParametersFor(txData, cancellation);
      return _refusingOutsideIronwood(
        txData,
        () => _prepareSend(txData, cancellation),
      );
    }().whenComplete(() {
      if (identical(_preparation, cancellation)) {
        _preparation = null;
        _preparationProgress.value = null;
      }
    });
  }

  /// [prepare], whose refusal of [txData] for funds it does not hold is
  /// told as a [ZcashFundsOutsideIronwoodException] when the wallet's funds
  /// in other pools would cover it: a send spends Ironwood funds only, and
  /// the user is told to move them, and not to wait for confirmations. When
  /// Ironwood funds that wait for confirmations would cover it, the refusal
  /// stays, and says to wait for them. When no funds wait for confirmations,
  /// it is told as a [ZcashFundsShortException], which does not mention them.
  Future<TxData> _refusingOutsideIronwood(
    TxData txData,
    Future<TxData> Function() prepare,
  ) async {
    try {
      return await prepare();
    } on zcash.IronwoodSelectionException catch (error) {
      if (error.refusal != zcash.IronwoodSelectionRefusal.insufficientFunds) {
        rethrow;
      }
      final movable = await _movableValues();
      // A migration of the Orchard funds brings what its transfers move,
      // which leaves their fees and what is too little to move in Orchard.
      final persisted = await _stateStore?.load();
      final orchard = persisted == null
          ? 0
          : _unspentOrchardNotes(persisted.syncState)
                .fold(0, (sum, note) => sum + note.value);
      var orchardMoved = 0;
      if (persisted != null && orchard > 0) {
        try {
          orchardMoved = _planOrchardMigration(persisted).plan.migratedZatoshis;
        } on ZcashMoveException {
          // Nothing of it can be moved now.
        }
      }
      final asked = (txData.recipients ?? const <TxRecipient>[]).fold(
        BigInt.zero,
        (total, recipient) => total + recipient.amount.raw,
      );
      // Funds that wait for confirmations would cover it: a move would be
      // mined no sooner, and then wait as long.
      final balance = info.cachedBalance;
      const fee = ZcashProductionWalletSendService.smallestFeeZatoshis;
      if (balance.spendable.raw + balance.pendingSpendable.raw >=
          asked + BigInt.from(fee)) {
        if (balance.pendingSpendable.raw > BigInt.zero) rethrow;
        throw ZcashFundsShortException(error.message);
      }
      // The fees of the moves and of the send are paid from the funds.
      if (ZcashProductionWalletSendService.movesWouldCover(
        movable: movable,
        alsoMovedZatoshis: orchardMoved,
        spendableZatoshis: info.cachedBalance.spendable.raw.toInt(),
        askedZatoshis: asked.toInt(),
      )) {
        final outside = movable.entries.fold(
          orchard,
          (total, entry) =>
              total +
              ZcashProductionWalletSendService.movableZatoshis(
                entry.key,
                entry.value,
              ),
        );
        throw ZcashFundsOutsideIronwoodException(outside);
      }
      if (balance.pendingSpendable.raw > BigInt.zero) rethrow;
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
    final fee = BigInt.from(
      ZcashProductionWalletSendService.smallestFeeZatoshis,
    );
    // A payment of the whole spendable balance is a send of everything,
    // whose fee comes out of the amount.
    final sendAll = recipients.length == 1 && total == spendable;
    if (sendAll ? spendable <= fee : total + fee > spendable) return;
    for (final recipient in recipients) {
      final bool sapling;
      try {
        sapling = ZcashProductionWalletSendService.paysSapling(
          network: cryptoCurrency.nativeNetwork,
          recipient: _resolveStackPayment(
            address: recipient.address,
            amount: recipient.amount.raw,
            memo: null,
          ).address,
          targetHeight: info.cachedChainHeight + 1,
        );
      } catch (_) {
        // The send reports what is wrong with a recipient.
        continue;
      }
      if (sapling) {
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
    if (recipients.length > 1 && (txData.memo ?? '').isNotEmpty) {
      // One memo cannot be assigned to several recipients.
      throw ArgumentError('A Zcash memo needs a single recipient');
    }
    // As for other coins, a payment of the whole spendable balance is a
    // send of everything, and its fee comes out of the amount. That
    // balance is the last refresh's: the send service takes the payment
    // as one of everything only if the free notes still hold exactly it.
    final sendAll =
        recipients.length == 1 &&
        recipients.single.amount.raw == info.cachedBalance.spendable.raw;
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
      onWitnessProgress: (scannedBlocks, totalBlocks) {
        cancellation.check();
        _preparationProgress.value =
            'Read $scannedBlocks of $totalBlocks blocks';
      },
    );
    final outputs = prepared.paymentOutputs;
    if (outputs.length != recipients.length) {
      throw StateError('Prepared Zcash output count changed unexpectedly');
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
    void Function(int scannedBlocks, int totalBlocks)? onWitnessProgress,
    required ZcashPreparationCancellation cancellation,
  }) async {
    // A cancelled send or move stops waiting for the refresh and the reading of
    // witnesses, which change nothing of its own and go on without it.
    // A block since the last refresh moves the anchor of the send: its
    // notes' witnesses are brought there, which reads the new blocks. What
    // is read of them is shown as its own reading is, and so is the reading
    // after a restore that its refresh waits for.
    _witnessListener = onWitnessProgress;
    final ZcashWalletSnapshot snapshot;
    final ZcashWalletStateController controller;
    try {
      controller = await cancellation.stopWaitingFor(_synchronizer());
      snapshot = await cancellation.stopWaitingFor(controller.refresh());
      await cancellation.stopWaitingFor(controller.keepWitnesses());
    } finally {
      _witnessListener = null;
    }
    final session = _requireAccountSession();
    final generation = session.generation;
    final syncClient = session.syncClient;
    final stateStore = _stateStore;
    final pendingStore = _pendingSendStore;
    final scanExecutor = _scanExecutor;
    if (syncClient == null ||
        stateStore == null ||
        pendingStore == null ||
        scanExecutor == null) {
      throw StateError('Zcash send requires an initialized sync session');
    }
    final persisted = await stateStore.load();
    if (persisted == null ||
        persisted.observedChainHeight != snapshot.chainHeight) {
      throw StateError('Zcash sync state is unavailable or not current');
    }
    final unifiedAddress = await _unifiedAddress();
    final saplingChange = moveFrom == ZcashMovablePool.sapling
        ? await _saplingChangeAddress()
        : null;
    final seed = zcash.nativeMnemonicToSeed(
      await getMnemonic(),
      passphrase: await getMnemonicPassphrase(),
    );
    await _releaseCurrentPrepared();
    final pending = await pendingStore.load();
    reconcileLeftoverSends(pending, snapshot);
    final prepared = await _sendService.prepare(
      ZcashSendPreparationRequest(
        network: cryptoCurrency.nativeNetwork,
        sessionGeneration: generation,
        state: persisted.syncState,
        pendingSends: pending,
        syncClient: syncClient,
        scanExecutor: scanExecutor,
        seedHex: seed.seedHex,
        unifiedAddress: unifiedAddress,
        payments: payments,
        targetHeight: snapshot.chainHeight + 1,
        expiryHeight: zcashExpiryHeight(
          zcash.ZcashConsensusNetwork.fromJson(
            cryptoCurrency.nativeNetwork.ffiLabel,
          ),
          snapshot.chainHeight + 1,
        ),
        // The heights chosen here can call for a Sapling output that the
        // check before the lock did not: that download is shown as well.
        resolveSaplingProvingParameters: () =>
            _downloadSaplingParameters(cancellation),
        sendAll: sendAll,
        regtestNu63ActivationHeight: _regtestNu63ActivationHeight,
        moveFrom: moveFrom,
        moveOnlyOutpoints: moveOnlyOutpoints,
        saplingChangeAddress: saplingChange,
        unavailableOutpoints: await _unavailableOutpointsAt(
          snapshot.chainHeight,
        ),
        onWitnessProgress: onWitnessProgress,
        onProving: () => _preparationProgress.value = 'Proving the transaction',
        cancellation: cancellation,
      ),
    );
    // A send cancelled while it was proved is not kept: nothing holds its
    // notes.
    cancellation.check();
    // This is the durability boundary: no prepared transaction is exposed
    // to review until its selected nullifiers are committed on disk.
    await pendingStore.save(pending);
    _preparedSend = prepared;
    _preparedSession = session;
    // Cancelled while it was saved: the dialog is gone, and its notes are
    // released before the send lock is.
    if (cancellation.isCancelled) {
      await _releaseCurrentPrepared();
      cancellation.check();
    }
    return prepared;
  }

  /// What the wallet holds outside Ironwood, by pool, that
  /// [prepareMoveToIronwood] can move there, as of the last sync. A send
  /// spends Ironwood funds only.
  Future<Map<ZcashMovablePool, Amount>> movableFunds() async => {
    for (final MapEntry(key: pool, value: values)
        in (await _movableValues()).entries)
      // What could not pay the fee of its move is not offered.
      pool: _amount(
        ZcashProductionWalletSendService.movableZatoshis(pool, values),
      ),
  };

  /// The worth of each note or coin of each pool that
  /// [prepareMoveToIronwood] can move, largest first, as of the last sync.
  Future<Map<ZcashMovablePool, List<int>>> _movableValues() async {
    final persisted = await _stateStore?.load();
    if (persisted == null) {
      return {for (final pool in ZcashMovablePool.values) pool: const <int>[]};
    }
    final height = persisted.observedChainHeight;
    final sapling = ZcashProductionWalletSendService.movableSaplingNotes(
      persisted.syncState,
      await _pendingSendStore?.load(),
      height,
      holdPrepared: false,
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
  final _migrationChanges = ValueNotifier<int>(0);
  Timer? _migrationBroadcastTimer;

  /// The connection of the broadcast under way, which [exit] closes.
  ZcashAccountSession? _migrationSession;

  /// Ends the wait after a broadcast early, as [exit] does.
  Completer<void>? _migrationCoolDownCut;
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

  /// When the last refresh ended, whether it reached the tip or failed: the
  /// node saw it either way, and a broadcast keeps its distance from it.
  DateTime? _migrationRefreshEndedAt;

  /// The time the device was awake, which stops while it sleeps, as
  /// [_migrationClock] does not: a build the device slept through shows as
  /// the difference of the two.
  Duration Function() _migrationAwake = () => _awake.elapsed;
  static final _awake = Stopwatch()..start();

  /// Whether a refresh reached the tip since the wallet was opened: until
  /// then, what the wallet has on file is of when it was last open.
  bool _syncedSinceOpen = false;

  /// Whether a step of the migration is being built: see
  /// [ZcashOrchardMigration.building].
  bool _buildingMigrationStep = false;

  bool get _migrationSyncedLately {
    final at = _migrationSyncedAt;
    return at != null && _migrationClock().difference(at) <= _migrationFreshFor;
  }

  ZcashOrchardMigrationBuilder _migrationBuilder =
      const ZcashNativeOrchardMigrationBuilder();
  ZcashMigrationPlanner _migrationPlanner = zcash.planNativeZip318Migration;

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
    ZcashOrchardMigrationBuilder? builder,
    ZcashMigrationPlanner? planner,
    Random? random,
    ({int fromSync, int toSync, int coolDown})? timing,
    DateTime Function()? clock,
    Duration Function()? awake,
  }) {
    if (clock != null) _migrationClock = clock;
    if (awake != null) _migrationAwake = awake;
    if (builder != null) _migrationBuilder = builder;
    if (planner != null) _migrationPlanner = planner;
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

  /// Where the migration of the wallet's Orchard funds stands, as of the last
  /// sync. It reads no node.
  Future<ZcashOrchardMigration> orchardMigration() async {
    final persisted = await _stateStore?.load();
    final store = _pendingSendStore;
    if (persisted == null || store == null) {
      return const ZcashOrchardMigration(orchardZatoshis: 0, chainHeight: 0);
    }
    final height = persisted.observedChainHeight;
    // Read without waiting for a step that is being built, which can take
    // a while: the record on file is whole.
    ZcashMigrationRecord? record;
    var unreadable = false;
    try {
      record = await store.loadOrchardMigration();
    } on ZcashStatePersistenceException catch (e) {
      Logging.instance.w('$runtimeType could not read the migration: $e');
      unreadable = true;
    }
    final notes = _unspentOrchardNotes(persisted.syncState);
    return ZcashOrchardMigration(
      orchardZatoshis: notes.fold(0, (sum, note) => sum + note.value),
      holdsSmallestTransfer: notes.any(
        (note) => note.value == ZcashOrchardMigration.smallestTransferZatoshis,
      ),
      chainHeight: height,
      record: record,
      unreadable: unreadable,
      building: _buildingMigrationStep,
      secondsPerBlock:
          75 ~/ _zip318Parameters.blockSpacing.blocksPerReferenceBlock(height),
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
        _refuseWhileUnderWay(await store.loadOrchardMigration());
        final chainHeight = persisted.observedChainHeight;
        final (:notes, :plan) = _planOrchardMigration(persisted);
        return ZcashOrchardMigrationProposal(
          record: ZcashMigrationRecord.fromPlan(
            plan: plan,
            notes: notes,
            plannedAtHeight: chainHeight,
          ),
          orchardZatoshis: _unspentOrchardNotes(persisted.syncState)
              .fold(0, (sum, note) => sum + note.value),
          migratedZatoshis: plan.migratedZatoshis,
          feeZatoshis: plan.totalFeeZatoshis,
          chainHeight: chainHeight,
          secondsPerBlock:
              75 ~/
              _zip318Parameters.blockSpacing.blocksPerReferenceBlock(
                chainHeight,
              ),
        );
      });

  /// The confirmed Orchard notes of [persisted], largest first, and the
  /// migration of them that ZIP 318 plans at its tip.
  ///
  /// Throws a [ZcashMoveException] that says why when there is nothing to
  /// plan.
  ({List<zcash.ZcashScannedNote> notes, zcash.Zip318MigrationPlan plan})
  _planOrchardMigration(ZcashPersistedWalletState persisted) {
    final chainHeight = persisted.observedChainHeight;
    final notes =
        _unspentOrchardNotes(persisted.syncState)
            .where((note) => note.height <= chainHeight - zcashAnchorDepth)
            .toList()
          ..sort((a, b) => b.value.compareTo(a.value));
    if (notes.isEmpty) {
      throw const ZcashMoveException(
        'This wallet has no confirmed Orchard funds to move.',
      );
    }
    try {
      return (
        notes: notes,
        plan: _migrationPlanner(
          network: cryptoCurrency.nativeNetwork.ffiLabel,
          noteValues: [for (final note in notes) note.value],
          tipHeight: chainHeight,
          regtestNu63ActivationHeight: _regtestNu63ActivationHeight,
        ),
      );
    } on StateError catch (e) {
      throw ZcashMoveException(switch (e.message) {
        final m when m.contains('nothing_to_migrate') =>
          'The Orchard funds are too little to move: a transfer moves '
              '${_formatZatoshis(_zip318Parameters.maxResidualValueZatoshis)} '
              'at least and pays a fee of '
              '${_formatZatoshis(zcash.zip318TransferFeeZatoshis)}, and the '
              'transaction that makes a note of that value pays '
              '${_formatZatoshis(zcash.zip318PreparationFeeZatoshis)}.',
        final m when m.contains('unfundable_split') =>
          'The Orchard funds are spread over too many small notes: the '
              'transactions that would gather them into the note of a '
              'transfer cost more in fees than they hold. A move can be '
              'planned once the Orchard funds grow.',
        final m when m.contains('ironwood_not_active') =>
          'The Ironwood upgrade has no activation height on this network.',
        _ => 'The move could not be planned.',
      });
    }
  }

  /// Refuses to plan before a refresh reached the tip since the wallet was
  /// opened, and while one runs: until then the tip on file is of when the
  /// wallet was last open, and during a scan, as after a restore, it is the
  /// height the scan started from, and the notes are those it found so far.
  void _refuseUntilSynced() {
    if (!_syncedSinceOpen) {
      throw const ZcashMoveException(
        'The wallet has not synced since it was opened. Try again once it '
        'has.',
      );
    }
    if (refreshMutex.isLocked) {
      throw const ZcashMoveException(
        'The wallet is syncing or sending. Try again once it is done.',
      );
    }
  }

  /// Refuses a new plan while [record] has a transaction that may still be
  /// mined, or is under way.
  static void _refuseWhileUnderWay(ZcashMigrationRecord? record) {
    if (record == null) return;
    final out = record.steps
        .where((step) => step.state == ZcashMigrationStepState.sent)
        .map((step) => step.expiryHeight);
    if (out.isNotEmpty) {
      throw ZcashMoveException(
        'A transaction of the migration was sent and may still be mined, '
        'until block ${out.reduce(max)}. Plan again once it is mined, or '
        'that block is past.',
      );
    }
    if (!record.outsideSpend && !record.stopped) {
      throw const ZcashMoveException('A migration is under way.');
    }
  }

  /// Starts [proposal], which the user confirmed: its transactions are
  /// built and sent, each at its block, while the wallet is open.
  Future<void> startOrchardMigration(ZcashOrchardMigrationProposal proposal) =>
      _migrationMutex.protect(() async {
        final persisted = await _stateStore?.load();
        final store = _pendingSendStore;
        if (persisted == null || store == null) {
          throw StateError('The Zcash wallet is not open');
        }
        _refuseWhileUnderWay(await store.loadOrchardMigration());
        final unspent = {
          for (final note in _unspentOrchardNotes(persisted.syncState))
            note.nullifier,
        };
        final spends = [
          for (final step in proposal.record.steps)
            for (final input in step.inputs)
              if (input.nullifier case final nullifier?) nullifier,
        ];
        if (!unspent.containsAll(spends)) {
          throw const ZcashMoveException(
            'The Orchard funds changed since the move was planned. Plan it '
            'again.',
          );
        }
        // The user may have read the schedule for a while: what became due
        // meanwhile moves later with the rest.
        await store.saveOrchardMigration(
          ZcashOrchardMigrationSchedule.shiftOverdue(
            proposal.record,
            persisted.observedChainHeight,
            _zip318Parameters,
          ).copyWith(shiftedBlocks: () => null),
        );
        _migrationChanged();
      });

  /// Stops the migration: nothing more of it is built. A transaction that
  /// was sent may still be mined, and is followed, and handed to a node
  /// again, until it is mined or expires. A record that does not read is
  /// cleared.
  Future<void> stopOrchardMigration() => _migrationMutex.protect(() async {
    final store = _pendingSendStore;
    if (store == null) return;
    final ZcashMigrationRecord? record;
    try {
      record = await store.loadOrchardMigration();
    } on ZcashStatePersistenceException {
      await store.saveOrchardMigration(null);
      _migrationChanged();
      return;
    }
    if (record == null) return;
    final steps = [
      for (final step in record.steps)
        if (step.state == ZcashMigrationStepState.sent ||
            step.state == ZcashMigrationStepState.mined)
          step,
    ];
    await store.saveOrchardMigration(
      steps.any((step) => step.state == ZcashMigrationStepState.sent)
          ? record.copyWith(steps: steps, stopped: true)
          : null,
    );
    _migrationChanged();
  });

  /// Plans the transactions of the migration that expired, or that a node
  /// refused, again: each a fresh random time after the last sync's tip. A
  /// later sync builds them, and a broadcast after it sends them. This
  /// starts no sync.
  Future<void> retryOrchardMigration() => _migrationMutex.protect(() async {
    final persisted = await _stateStore?.load();
    final store = _pendingSendStore;
    if (persisted == null || store == null) return;
    final record = await store.loadOrchardMigration();
    if (record == null) return;
    _refuseUntilSynced();
    await store.saveOrchardMigration(
      ZcashOrchardMigrationSchedule.retry(
        record,
        persisted.observedChainHeight,
        _zip318Parameters,
        _migrationRandom,
      ),
    );
    _migrationChanged();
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
        final record = await store.loadOrchardMigration();
        if (record == null) return;
        final persisted = await stateStore.load();
        if (persisted == null ||
            persisted.observedChainHeight != snapshot.chainHeight) {
          return;
        }
        final chainHeight = snapshot.chainHeight;
        final atOpen = !_migrationReconciledSinceOpen;
        _migrationReconciledSinceOpen = true;
        _migrationSyncedAt = _migrationClock();
        var next = ZcashOrchardMigrationSchedule.reconcile(
          record: record,
          unspent: [
            for (final note in _unspentOrchardNotes(persisted.syncState))
              (
                nullifier: note.nullifier!,
                value: note.value,
                tx: note.tx,
                height: note.height,
              ),
          ],
          minedHeights: {
            for (final entry in snapshot.history.entries)
              entry.txid.toLowerCase(): entry.height,
          },
          chainHeight: chainHeight,
          parameters: _zip318Parameters,
          atOpen: atOpen,
        );
        if (next.isDone ||
            (next.stopped &&
                !next.steps.any(
                  (step) => step.state == ZcashMigrationStepState.sent,
                ))) {
          await store.saveOrchardMigration(null);
          _migrationChanged();
          return;
        }
        // A step that expired was not mined and can no longer be: it is
        // planned again for a new time, as the user would. One a node
        // refused waits for the user, who sees why.
        if (!next.stopped &&
            !next.outsideSpend &&
            next.steps.any(
              (step) => step.state == ZcashMigrationStepState.expired,
            )) {
          next = ZcashOrchardMigrationSchedule.retry(
            next,
            chainHeight,
            _zip318Parameters,
            _migrationRandom,
            expiredOnly: true,
          );
        }
        final place = next.stopped
            ? null
            : ZcashOrchardMigrationSchedule.nextToBuild(
                next,
                chainHeight,
                parameters: _zip318Parameters,
              );
        if (place != null) {
          final buildStarted = (_migrationClock(), _migrationAwake());
          next = await _buildMigrationStep(
            next,
            place,
            persisted.syncState,
            chainHeight,
          );
          // A wallet closed meanwhile keeps the record it had.
          if (_exited) return;
          // A build takes minutes: the broadcast after it counts its wait
          // from when the step was built, at the tip of this sync. One the
          // device slept through ended long after that tip: the broadcast
          // waits for a sync after it.
          final slept =
              _migrationClock().difference(buildStarted.$1) -
              (_migrationAwake() - buildStarted.$2);
          if (slept < const Duration(seconds: 30)) {
            _migrationSyncedAt = _migrationClock();
          }
        }
        await store.saveOrchardMigration(next);
        _migrationChanged();
        send =
            ZcashOrchardMigrationSchedule.nextToSend(next, chainHeight) != null;
      });
    } catch (e, s) {
      Logging.instance.w(
        '$runtimeType could not follow the migration of Orchard funds',
        error: e,
        stackTrace: s,
      );
    }
    if (send) _scheduleMigrationBroadcast();
  }

  /// [record] with the step at [place] built, or as it is while the step
  /// cannot be built yet. A step that cannot be built for another reason
  /// says why, and is tried again at the next sync.
  Future<ZcashMigrationRecord> _buildMigrationStep(
    ZcashMigrationRecord record,
    int place,
    zcash.ZcashWalletSyncState state,
    int chainHeight,
  ) async {
    var step = record.steps[place];
    // A step built after its block is given the block it is sent at, and
    // the expiry every wallet gives a transaction sent then.
    if (step.broadcastHeight < chainHeight) {
      step = step.plannedFor(
        chainHeight,
        zcash.Zip318Schedule.canonicalExpiryHeight(
          chainHeight,
          _zip318Parameters,
        ),
      );
    }
    final reserved = ZcashOrchardMigrationSchedule.reservedNullifiers([
      for (var i = 0; i < record.steps.length; i++)
        if (i != place) record.steps[i],
    ]);
    final unspent = _unspentOrchardNotes(state);
    final List<zcash.ZcashScannedNote> notes;
    if (step.isPreparation) {
      final chosen = <zcash.ZcashScannedNote>[];
      for (final input in step.inputs) {
        // A step's txid is in the byte order nodes show, and a scanned
        // note's in the order of the transaction's bytes.
        final made = input.step == null
            ? null
            : record.steps[input.step!].txid?.toLowerCase();
        final note = unspent
            .where(
              (note) =>
                  !chosen.contains(note) &&
                  (input.nullifier != null
                      ? note.nullifier == input.nullifier
                      : made != null &&
                            !reserved.contains(note.nullifier) &&
                            note.value == input.valueZatoshis &&
                            zcash.reverseTxidByteOrder(note.tx.toLowerCase()) ==
                                made),
            )
            .firstOrNull;
        if (note == null) {
          // The note left the wallet another way.
          return record.copyWith(outsideSpend: true);
        }
        chosen.add(note);
      }
      notes = chosen;
    } else {
      // Any note of the funding value that nothing else of the migration
      // spends: the notes of one value are alike, and a transfer is built
      // only once every preparation is mined, so none is still to spend
      // one. The oldest has an anchor boundary first.
      final funding =
          unspent
              .where(
                (note) =>
                    note.value == step.fundingZatoshis &&
                    !reserved.contains(note.nullifier),
              )
              .toList()
            ..sort((a, b) => a.height.compareTo(b.height));
      // None of that value: the transfer waits for one.
      if (funding.isEmpty) return record;
      notes = [funding.first];
    }
    final session = _accountSession;
    final syncClient = session?.syncClient;
    final scanExecutor = _scanExecutor;
    if (syncClient == null || scanExecutor == null) return record;
    final seed = zcash.nativeMnemonicToSeed(
      await getMnemonic(),
      passphrase: await getMnemonicPassphrase(),
    );
    final request = ZcashMigrationBuildRequest(
      network: cryptoCurrency.nativeNetwork,
      state: state,
      syncClient: syncClient,
      scanExecutor: scanExecutor,
      seedHex: seed.seedHex,
      chainHeight: chainHeight,
      broadcastHeight: step.broadcastHeight,
      expiryHeight: step.expiryHeight,
      regtestNu63ActivationHeight: _regtestNu63ActivationHeight,
      onWitnessProgress: (scanned, total) {
        if (_exited) throw StateError('The Zcash wallet was closed');
        _reportWitnessProgress(scanned, total);
      },
    );
    final ZcashBuiltMigrationStep built;
    _refreshReadsWitnesses = true;
    _buildingMigrationStep = true;
    _migrationChanged();
    try {
      built = step.isPreparation
          ? await _migrationBuilder.buildPreparation(
              request,
              notes: notes,
              outputs: step.outputs,
            )
          : await _migrationBuilder.buildTransfer(
              request,
              note: notes.single,
              denominationZatoshis: step.denominationZatoshis,
            );
    } on ZcashMigrationNotYetException catch (e) {
      Logging.instance.i('$runtimeType waits to build a migration step: $e');
      return record;
    } catch (e, s) {
      // A wallet that was closed stopped the reading of the witnesses: the
      // next sync after it opens builds the step.
      if (_exited) return record;
      Logging.instance.w(
        '$runtimeType could not build a step of the migration',
        error: e,
        stackTrace: s,
      );
      return _withStep(
        record,
        place,
        step.copyWith(failure: () => zcashErrorText(e, _formatZatoshis)),
      );
    } finally {
      _refreshReadsWitnesses = false;
      _buildingMigrationStep = false;
      _migrationChanged();
    }
    return _withStep(
      record,
      place,
      step.builtAs(
        txid: built.txid.toLowerCase(),
        transactionHex: built.transactionHex,
        spends: [for (final note in notes) note.nullifier!],
      ),
    );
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
  /// after it, so that no sync follows at once. [handed], when given,
  /// completes once the node answered, or with what failed.
  Future<void> _migrationBroadcast(Completer<void>? handed) async {
    try {
      await refreshMutex.protect(() async {
        // No sooner after the last refresh than its own time after a sync,
        // also for one the user asked for, or after a refresh that failed:
        // ZIP 318 keeps them apart, so that the node cannot tie the two
        // together by their timing.
        await _migrationWaitAfterSync();
        try {
          await _migrationMutex.protect(
            () => _broadcastMigrationStep(manual: handed != null),
          );
        } catch (e, s) {
          if (handed == null) rethrow;
          handed.completeError(e, s);
          return;
        }
        handed?.complete();
        await _migrationCoolDown();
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

  /// Waits the cool-down after a broadcast, or until [exit] ends it.
  Future<void> _migrationCoolDown() =>
      _migrationWait(Duration(seconds: _migrationTiming.coolDown));

  /// Waits until the least time after a sync that a broadcast of its own
  /// time waits has passed since the last sync, or the build that followed
  /// it, and since the end of the last refresh, or until [exit] ends the
  /// wait.
  Future<void> _migrationWaitAfterSync() async {
    // A broadcast that waited for a refresh gets the lock before the end of
    // that refresh is noted, which comes a few microtasks after: a timer
    // runs after them.
    await Future<void>.delayed(Duration.zero);
    final synced = _migrationSyncedAt;
    final ended = _migrationRefreshEndedAt;
    final at = synced == null || (ended != null && ended.isAfter(synced))
        ? ended
        : synced;
    if (at == null) return;
    // A clock set back since then waits no more than the whole time.
    final since = _migrationClock().difference(at);
    await _migrationWait(
      Duration(seconds: _migrationTiming.fromSync) -
          (since.isNegative ? Duration.zero : since),
    );
  }

  /// Waits [duration], or until [exit] ends the wait.
  Future<void> _migrationWait(Duration duration) async {
    if (duration <= Duration.zero || _exited) return;
    final cut = _migrationCoolDownCut = Completer<void>();
    final timer = Timer(duration, () {
      if (!cut.isCompleted) cut.complete();
    });
    await cut.future;
    timer.cancel();
    if (identical(_migrationCoolDownCut, cut)) _migrationCoolDownCut = null;
  }

  /// Hands the next transaction of the migration that is due to the node,
  /// over a connection made for it alone. Call under the refresh lock and
  /// [_migrationMutex]. When the user asked for it, [manual], what keeps it
  /// from the node is thrown as a [ZcashMoveException]: a broadcast of its
  /// own time waits for the next.
  Future<void> _broadcastMigrationStep({bool manual = false}) async {
    void wait(String why) {
      Logging.instance.i('$runtimeType waits to broadcast: $why');
      if (manual) throw ZcashMoveException(why);
    }

    final store = _pendingSendStore;
    final persisted = await _stateStore?.load();
    if (store == null || persisted == null || _exited) return;
    final record = await store.loadOrchardMigration();
    if (record == null || _exited) return;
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
    final place = ZcashOrchardMigrationSchedule.nextToSend(record, chainHeight);
    if (place == null) {
      return wait('No transaction of the migration is due to be sent now.');
    }
    final step = record.steps[place];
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
      if (_exited) return;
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
        current = _withStep(
          current,
          place,
          step.copyWith(state: ZcashMigrationStepState.sent),
        ).copyWith(shiftedBlocks: () => null);
        await store.updateMovesWithOrchardMigration(
          (moves) => moves[txid] = ZcashMoveRecord(
            feeZatoshis: step.feeZatoshis,
            expiryHeight: step.expiryHeight,
            movedZatoshis: step.isPreparation ? 0 : step.denominationZatoshis,
            pool: 'orchard',
            orchardNote: step.isPreparation ? null : step.spends.single,
            transactionHex: step.transactionHex,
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
        if (getCurrentNode().id != node.id ||
            now != proxy ||
            noRoute(now) != null) {
          throw const ZcashNotSubmittedException(
            'Tor or the node changed while it was being sent',
          );
        }
        await session.submitTransactionHex(step.transactionHex!);
        after = sent.copyWith(answered: true);
        moves = answered;
      } on ZcashBroadcastRejectedException catch (refusal) {
        if (ZcashProductionWalletSendService.nodeHasIt(refusal)) {
          after = sent.copyWith(answered: true);
          moves = answered;
        } else if (first) {
          // Refused at its first submission: it was not sent, and its notes
          // stay free.
          after = sent.copyWith(
            state: ZcashMigrationStepState.refused,
            failure: () => refusal.message,
          );
          moves = (moves) => moves.remove(txid);
          refused =
              'The node refused the transaction${_why(refusal.message)}. It '
              'can be planned again for a new time.';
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
        after = first ? step : sent;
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
      if (notSent != null && !_exited) {
        wait(
          'The transaction was not sent: $notSent. The wallet sends it a '
          'while after its next sync.',
        );
      }
      if (refused != null && !_exited) wait(refused);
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
  /// A move of Sapling funds reads the blocks since its oldest note for the
  /// notes' witnesses, which can be many. [onWitnessProgress] is told how
  /// many of them are read, a piece at a time. Once [cancellation] is
  /// cancelled the reading stops at the next piece, a move that was prepared
  /// all the same is dropped, and this throws
  /// [ZcashPreparationCancelledException].
  Future<TxData> prepareMoveToIronwood(
    ZcashMovablePool pool, {
    void Function(int scannedBlocks, int totalBlocks)? onWitnessProgress,
    ZcashPreparationCancellation? cancellation,
  }) {
    // Its progress is shown in [preparationProgress] as a send's is.
    final preparation = _preparation =
        cancellation ?? ZcashPreparationCancellation();
    return _prepareMove(
      pool,
      onWitnessProgress: onWitnessProgress,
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
    required void Function(int scannedBlocks, int totalBlocks)?
    onWitnessProgress,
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
        onWitnessProgress: (scannedBlocks, totalBlocks) {
          cancellation.check();
          onWitnessProgress?.call(scannedBlocks, totalBlocks);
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
      onWitnessProgress: null,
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
  Future<Map<String, ZcashMoveRecord>> _transparentMoves() =>
      _readingPendingFile(
        () async => await _pendingSendStore?.loadMoves() ?? const {},
      );

  /// Records [move] with its transaction, unless it is recorded already.
  /// Whether it did. Moves that cannot be mined at [chainHeight] any more
  /// let go of their coins.
  Future<bool> _recordTransparentMove(
    ZcashEncryptedPendingSendStore store,
    ZcashPreparedTransparentMove move,
    int chainHeight,
    String transactionHex,
  ) async {
    final txid = move.txid.toLowerCase();
    var recorded = false;
    await store.updateMoves((moves) {
      for (final entry in moves.entries.toList()) {
        if (chainHeight >= entry.value.expiryHeight &&
            entry.value.outpoints.isNotEmpty) {
          moves[entry.key] = ZcashMoveRecord(
            feeZatoshis: entry.value.feeZatoshis,
            expiryHeight: entry.value.expiryHeight,
            movedZatoshis: entry.value.movedZatoshis,
            pool: entry.value.pool,
          );
        }
      }
      if (moves.containsKey(txid)) return;
      moves[txid] = ZcashMoveRecord(
        feeZatoshis: move.feeZatoshis,
        expiryHeight: move.expiryHeight,
        movedZatoshis: move.amountZatoshis,
        outpoints: move.outpoints,
        transactionHex: transactionHex,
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
        if (move.value.transactionHex != null && move.key != prepared) move,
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
      // A submission the file still says is under way ended without its
      // answer being saved: it has no known outcome, and is submitted again
      // as a copy.
      final pending = await store.load()
        ..recoverInterruptedSubmissions();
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
      try {
        await _sendService.broadcast(
          prepared: prepared,
          pendingSends: pending,
          chainHeight: chainHeight,
          persist: () => store.save(pending),
          submit: (transactionHex) async {
            _requireSubmittable(prepared, session);
            // As for a pending send, the record is written before the
            // transaction leaves.
            final recorded =
                prepared is ZcashPreparedTransparentMove &&
                await _recordTransparentMove(
                  store,
                  prepared,
                  chainHeight,
                  transactionHex,
                );
            try {
              _requireSubmittable(prepared, session);
              final txid = await session.submitTransactionHex(transactionHex);
              if (prepared is ZcashPreparedTransparentMove) {
                await _moveAnswered(store, prepared.txid);
              }
              return txid;
            } on Exception catch (error) {
              // A node that has the move, as from a submission whose answer
              // was lost, refuses the copy and says so: the move is sent.
              if (prepared is ZcashPreparedTransparentMove &&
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
        // The error of a payment to one recipient leaves out what the node
        // answered when it refused it.
        if (error case zcash.IronwoodBroadcastException(
          cause: final ZcashBroadcastRejectedException refusal,
        )) {
          Logging.instance.w('$runtimeType: the node refused a send: $refusal');
        }
        // A send that can never be submitted again is no longer prepared:
        // the node refused it and its notes were released, or it expired
        // before it left. One without a known outcome stays, so that
        // confirming it again submits the same transaction.
        final left = pending.records
            .where(
              (record) =>
                  record.txid.toLowerCase() == prepared.txid.toLowerCase(),
            )
            .firstOrNull;
        if (prepared is ZcashPreparedTransparentMove) {
          // It has no pending record. The wallet's own record of it says
          // whether a submission may have reached the node. Once one had no
          // answer, a node that refuses the copy, as one does that is still
          // starting, does not say that it has none.
          final moves = await store.loadMoves();
          if (chainHeight >= prepared.expiryHeight ||
              !moves.containsKey(prepared.txid.toLowerCase())) {
            _preparedSend = null;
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
        } else if (left == null) {
          _preparedSend = null;
        } else if ((left.broadcastState ==
                    zcash.IronwoodPendingBroadcastState.prepared ||
                left.broadcastState ==
                    zcash.IronwoodPendingBroadcastState.indeterminate) &&
            left.isExpiredAt(chainHeight)) {
          // No block holds it, and none can: its notes are free. One that
          // was submitted before stays on file, for its history row.
          if (left.broadcastState ==
              zcash.IronwoodPendingBroadcastState.prepared) {
            pending.releaseRejected(prepared.txid);
          }
          _preparedSend = null;
          throw const ZcashSendNotSentException(expired: true);
        } else if (left.broadcastState ==
            zcash.IronwoodPendingBroadcastState.indeterminate) {
          // No answer, or the refusal of a copy, which does not say that the
          // node has none: a node still starting refuses every transaction.
          // The refreshes that follow hand it to the node again, and the
          // user is told so, in place of the error of the connection.
          Logging.instance.w(
            '$runtimeType got no answer to a submitted send',
            error: error,
            stackTrace: stackTrace,
          );
          throw ZcashSendUnansweredException(left.expiryHeight);
        }
        rethrow;
      } finally {
        // The file says the send was being submitted from before it left,
        // and the next refresh hands it to the node again: a write that
        // fails here does not make a send the node took a failure.
        try {
          await store.save(pending);
        } catch (e, s) {
          Logging.instance.w(
            '$runtimeType could not save what the node answered for a send',
            error: e,
            stackTrace: s,
          );
        }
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
    final record = (await store.load()).records
        .where((record) => record.txid.toLowerCase() == id)
        .firstOrNull;
    if (record != null &&
        record.broadcastState != zcash.IronwoodPendingBroadcastState.prepared) {
      return outcome(
        record.expiryHeight,
        answered:
            record.broadcastState ==
            zcash.IronwoodPendingBroadcastState.acknowledged,
      );
    }
    // A move has no pending record. Its own record keeps the transaction
    // until a node answers, or until it can no longer be mined.
    final move = (await store.loadMoves())[id];
    if (move == null) return null;
    return outcome(move.expiryHeight, answered: move.transactionHex == null);
  }

  /// Whether [error] of a submission says that no answer came, and not that
  /// the node refused the transaction or that it never left the wallet.
  static bool _unanswered(Object error) => switch (error) {
    ZcashBroadcastRejectedException() ||
    ZcashNotSubmittedException() ||
    // Refused before it was handed to the node, as once it has expired.
    zcash.IronwoodPendingSendException() => false,
    zcash.IronwoodBroadcastException(:final refusal, :final cause) =>
      refusal == zcash.IronwoodBroadcastRefusal.undetermined &&
          cause is! ZcashBroadcastRejectedException &&
          cause is! ZcashNotSubmittedException,
    _ => true,
  };

  /// Refuses [prepared], the payment of [amount] that a trade or an order
  /// asks, when it pays less: a payment of the whole spendable balance is a
  /// send of everything, whose fee comes out of the amount.
  Future<void> checkPaysExactly(TxData prepared, Amount amount) async {
    if (prepared.amount == amount) return;
    await cancelSend(txData: prepared);
    throw const ZcashAmountShortException();
  }

  @override
  Future<void> cancelSend({required TxData txData}) =>
      _sendMutex.protect(() async {
        final prepared = _preparedSend;
        if (prepared == null || !_matchesPrepared(txData, prepared)) return;
        await _releaseCurrentPrepared();
      });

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
      if (isRescan) _scanCancellation?.cancel();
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
            // A file of pending sends that does not load stops every send
            // and refresh. It is kept under another name, and the next save
            // starts an empty one. The records of recent sends go with it:
            // a new send may choose the notes of one that is not mined yet,
            // and the node refuses it.
            if (await _pendingSendStore?.setAsideUnreadable() ?? false) {
              Logging.instance.w(
                '$runtimeType.recover() set aside pending sends that do not '
                'load',
              );
            }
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

  @override
  Future<void> updateNode() async {
    if (_exited) return;
    try {
      await _requireWifi();
      final readiness = await _replaceConfiguredNode();
      _validateBirthdayAgainst(readiness);
      await _initializeStateController(_requireAccountSession());
    } catch (e, s) {
      // Do not keep syncing against the node that was replaced. The next sync
      // tries the configured node again and reports what is wrong with it.
      await _closeAccountSession();
      unawaited(_releaseOrphanedPrepared());
      Logging.instance.w(
        '$runtimeType.updateNode() could not open the configured node',
        error: e,
        stackTrace: s,
      );
    }
  }

  /// The sync state, connecting to the configured node the first time it is
  /// needed and again after a connection that failed.
  Future<ZcashWalletStateController> _synchronizer() {
    if (_exited) throw StateError('This Zcash wallet is closed');
    Future<ZcashWalletStateController> open() {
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
        if (onWifi || !prefs.wifiOnly || _exited || _accountSession == null) {
          return;
        }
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
    try {
      await _initializeStateController(_requireAccountSession());
    } on ZcashStatePersistenceException catch (e) {
      // A state that does not load fails every refresh and send, and the
      // error says what clears it, see [recover].
      throw ZcashStatePersistenceException(
        '${e.message}. A rescan of the wallet rebuilds its state from the '
        'chain',
      );
    }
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
      return false;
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
    _scanCancellation?.cancel();
    _scanCancellation = null;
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
      // The reservation then lasts until the transaction expires.
      Logging.instance.w(
        '$runtimeType could not release a prepared send',
        error: e,
        stackTrace: s,
      );
    }
    _preparedSend = null;
  }

  /// Settles what a wallet that closed in the middle of a send left behind.
  /// Call under [_sendMutex], after [_preparedSend] was released: then no
  /// send of this wallet is prepared or being submitted. A send that was
  /// only prepared never left the wallet, so its notes are free. One that
  /// was being submitted may have reached the node.
  ///
  /// The record of a send that was submitted stays, for its history row: a
  /// mined send's has its fee and recipients, and a refresh drops its
  /// transaction once it is settled. One that no block holds and none can
  /// any more is listed as expired, and reserves no notes.
  @visibleForTesting
  static void reconcileLeftoverSends(
    zcash.IronwoodPendingSendState pending,
    ZcashWalletSnapshot snapshot,
  ) {
    for (final record in pending.records) {
      if (record.broadcastState ==
          zcash.IronwoodPendingBroadcastState.prepared) {
        pending.releaseRejected(record.txid);
      }
    }
    pending.recoverInterruptedSubmissions();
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
    final readiness = await session.replaceNode(
      node,
      proxy: route,
      isolation: route == null ? null : await _torIsolation(),
    );
    _dropStateController();
    _saplingActivationHeight = readiness.info.saplingActivationHeight.toInt();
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
    await _readingPendingFile(() => _storeHistory(snapshot));
  }

  /// Runs [read], which reads the file of pending sends. A file that does
  /// not load fails every refresh, and the error says what clears it, see
  /// [recover].
  static Future<T> _readingPendingFile<T>(Future<T> Function() read) async {
    const hint = '. A rescan of the wallet sets the file aside';
    try {
      return await read();
    } on ZcashStatePersistenceException catch (e) {
      if (e.message.endsWith(hint)) rethrow;
      throw ZcashStatePersistenceException('${e.message}$hint');
    }
  }

  Future<ZcashWalletSnapshot> _sync() async {
    final controller = await _synchronizer();
    return controller.refresh(cancellation: _scanCancellation);
  }

  /// Makes the stored transactions those of [snapshot], which holds the whole
  /// history since the wallet's birthday. A transaction that a reorg removed
  /// goes with the rest. A send that expired before it was mined stays, as
  /// expired.
  Future<void> _storeHistory(ZcashWalletSnapshot snapshot) async {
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
    final pending = await _pendingSendStore?.load();
    final moves = await _transparentMoves();
    final unminedMoves = _unminedMoves(moves, snapshot);
    final expiredMoves = _expiredMoves(moves, snapshot);
    final timestamps = zcashHistoryTimestamps(
      snapshot: snapshot,
      pendingSends: pending,
      stored: stored,
      now: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      unminedMoves: [...unminedMoves, ...expiredMoves],
    );
    final transactions = ZcashStackStateMapper(walletId: walletId).transactions(
      snapshot.history,
      pendingSends: pending,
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
    await mainDB.isar.writeTxn(() async {
      await mainDB.isar.transactionV2s.deleteAll([
        for (final row in stored.values)
          if (!current.contains(row.txid)) row.id,
      ]);
      await mainDB.isar.transactionV2s.putAll(transactions);
    });
    if (pending != null) await _tendSends(pending, moves, snapshot);
  }

  /// Drops from [pending] the transaction of each send that [snapshot]
  /// holds in a block too deep to be reorganised away, and reports whether
  /// there was one.
  @visibleForTesting
  static bool dropSettledSends(
    zcash.IronwoodPendingSendState pending,
    ZcashWalletSnapshot snapshot,
  ) {
    final minedHeights = {
      for (final entry in snapshot.history.entries)
        entry.txid.toLowerCase(): entry.height,
    };
    return pending.dropSettledTransactions(
      chainHeight: snapshot.chainHeight,
      minedHeightOf: (txid) => minedHeights[txid.toLowerCase()],
    );
  }

  /// The sends of [pending] whose submission has no known outcome, which no
  /// block of [snapshot] holds and one still can, and which no node has
  /// taken since the wallet was opened.
  List<zcash.IronwoodPendingSendRecord> _unansweredSends(
    zcash.IronwoodPendingSendState pending,
    ZcashWalletSnapshot snapshot,
  ) {
    final mined = {
      for (final entry in snapshot.history.entries) entry.txid.toLowerCase(),
    };
    // Also the send the confirmation view holds: a trade's view does not let
    // it go, and confirming it again after this reports it sent.
    return [
      for (final record in pending.records)
        if ((record.broadcastState ==
                    zcash.IronwoodPendingBroadcastState.indeterminate ||
                record.broadcastState ==
                    zcash.IronwoodPendingBroadcastState.submitting) &&
            !record.isExpiredAt(snapshot.chainHeight) &&
            !mined.contains(record.txid.toLowerCase()) &&
            !_resubmitted.contains(record.txid.toLowerCase()))
          record,
    ];
  }

  /// The sends of [pending] to hand to the node again at the height of
  /// [snapshot]: see [ZcashProductionWalletSendService.sendsToHandAgain].
  List<zcash.IronwoodPendingSendRecord> _sendsToHandAgain(
    zcash.IronwoodPendingSendState pending,
    ZcashWalletSnapshot snapshot,
  ) => ZcashProductionWalletSendService.sendsToHandAgain(
    pending,
    mined: {
      for (final entry in snapshot.history.entries) entry.txid.toLowerCase(),
    },
    chainHeight: snapshot.chainHeight,
    handedAt: _handedAt,
  );

  /// What a refresh does for the sends on file. [listed] is the copy the
  /// history was made from, asked first: most refreshes find nothing to do.
  ///
  /// It drops the transaction of each send mined too deep to be reorganised
  /// away: the file is read at each refresh and would otherwise grow by a
  /// transaction with each send. The record stays, for the fee and the
  /// recipients of its history row.
  ///
  /// And it hands to the node again each send that was submitted without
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
    zcash.IronwoodPendingSendState listed,
    Map<String, ZcashMoveRecord> moves,
    ZcashWalletSnapshot snapshot,
  ) {
    final store = _pendingSendStore;
    if (store == null ||
        _sendMutex.isLocked ||
        !(dropSettledSends(listed, snapshot) ||
            _unansweredSends(listed, snapshot).isNotEmpty ||
            _sendsToHandAgain(listed, snapshot).isNotEmpty ||
            _unansweredMoves(moves).isNotEmpty)) {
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
    final pending = await store.load();
    var changed = dropSettledSends(pending, snapshot);
    final session = _accountSession;
    final unanswered = session == null
        ? const <zcash.IronwoodPendingSendRecord>[]
        : _unansweredSends(pending, snapshot);
    if (unanswered.isNotEmpty) {
      // No send of this wallet is being submitted under the lock: one that
      // says so was interrupted.
      pending.recoverInterruptedSubmissions();
    }
    var silent = false;
    try {
      for (final record in unanswered) {
        pending.markSubmitting(record.txid);
        changed = true;
        await store.save(pending);
        try {
          await session!.submitTransactionHex(record.transactionHex);
          pending.markAcknowledged(record.txid);
          _resubmitted.add(record.txid.toLowerCase());
          _handedAt[record.txid.toLowerCase()] = snapshot.chainHeight;
        } on ZcashBroadcastRejectedException catch (refusal) {
          if (ZcashProductionWalletSendService.nodeHasIt(refusal)) {
            pending.markAcknowledged(record.txid);
            _resubmitted.add(record.txid.toLowerCase());
            _handedAt[record.txid.toLowerCase()] = snapshot.chainHeight;
          } else {
            // Any other refusal does not say the node has it: a node still
            // starting refuses every transaction, and takes it later. The
            // next refresh hands it over again, until a block holds it or
            // it expires.
            pending.markIndeterminate(record.txid);
          }
        } catch (e, s) {
          // No answer again: the next refresh tries. The others wait for
          // it too, so that a silent node holds the send lock for one
          // submission and not for each of them.
          pending.markIndeterminate(record.txid);
          Logging.instance.w(
            '$runtimeType could not submit an unanswered send again',
            error: e,
            stackTrace: s,
          );
          silent = true;
          break;
        }
      }
    } finally {
      if (changed) await store.save(pending);
    }
    // A send the node took that no block holds after a while is handed to
    // it again. Whatever the node answers, it stays a send the node took,
    // until a block holds it or it expires: one the node has, or refuses,
    // as for notes a block spent, changes nothing.
    if (session != null && !silent) {
      for (final record in _sendsToHandAgain(pending, snapshot)) {
        _handedAt[record.txid.toLowerCase()] = snapshot.chainHeight;
        try {
          await session.submitTransactionHex(record.transactionHex);
        } on ZcashBroadcastRejectedException {
          continue;
        } catch (e, s) {
          Logging.instance.w(
            '$runtimeType could not hand a send to the node again',
            error: e,
            stackTrace: s,
          );
          silent = true;
          break;
        }
      }
    }
    final mined = {
      for (final entry in snapshot.history.entries) entry.txid.toLowerCase(),
    };
    for (final move in _unansweredMoves(await store.loadMoves())) {
      if (!mined.contains(move.key) &&
          snapshot.chainHeight < move.value.expiryHeight) {
        // A transaction of a migration of Orchard funds is not handed to the
        // node during a sync: ZIP 318 keeps its broadcasts apart from the
        // wallet's syncs, and the migration's own broadcasts send it again.
        if (move.value.pool == 'orchard') continue;
        if (session == null || silent) continue;
        try {
          await session.submitTransactionHex(move.value.transactionHex!);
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
  Future<void> refresh() {
    final refreshing = super.refresh();
    // A broadcast of the migration keeps its distance from the end of every
    // refresh, also one that failed: the node saw it.
    void ended() => _migrationRefreshEndedAt = _migrationClock();
    unawaited(refreshing.then((_) => ended(), onError: (Object _) => ended()));
    return refreshing;
  }

  @override
  Future<void> updateBalance() async {
    final refreshed = _refreshSnapshot;
    final snapshot = refreshed ?? await _sync();
    // The balance is the last update of a refresh.
    _refreshSnapshot = null;
    await _storeBalance(snapshot);
    if (refreshed != null) {
      // With the history and the balance stored, the refresh brings the
      // witnesses of the wallet's notes to the anchor of a send. The sync
      // made them up to a few blocks below the tip; for notes it did not,
      // this reads the blocks since the oldest of them again, and the
      // wallet's funds are shown meanwhile.
      _refreshReadsWitnesses = true;
      try {
        await (await _synchronizer()).keepWitnesses(
          cancellation: _scanCancellation,
        );
      } finally {
        _refreshReadsWitnesses = false;
      }
      // Then the migration of Orchard funds, if one is under way, follows
      // its transactions and builds the next that is due.
      await _migrationAfterSync(refreshed);
    }
  }

  /// A refresh is reading blocks for witnesses, and shows how far it is.
  bool _refreshReadsWitnesses = false;

  Future<void> _storeBalance(ZcashWalletSnapshot snapshot) async =>
      info.updateBalance(
        newBalance: ZcashStackStateMapper(walletId: walletId).balance(
          snapshot,
          pendingSends: await _pendingSendStore?.load(),
          ownAddresses: await ownAddresses(snapshot),
          unminedMoves: _unminedMoves(await _transparentMoves(), snapshot),
        ),
        isar: mainDB.isar,
      );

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
          snapshot.transparentCoins.containsAll(entry.value.outpoints) &&
          (entry.value.orchardNote == null ||
              snapshot.orchardNotes.contains(entry.value.orchardNote)) &&
          entry.value.movedZatoshis > 0)
        (
          txid: entry.key,
          movedZatoshis: entry.value.movedZatoshis,
          feeZatoshis: entry.value.feeZatoshis,
          pool: entry.value.pool,
        ),
  ];

  /// The recorded moves of [moves] that can no longer be mined at the height
  /// of [snapshot]. Those no block holds are listed as expired, and count
  /// for nothing in the balance.
  static List<ZcashUnminedMove> _expiredMoves(
    Map<String, ZcashMoveRecord> moves,
    ZcashWalletSnapshot snapshot,
  ) => [
    for (final entry in moves.entries)
      if (snapshot.chainHeight >= entry.value.expiryHeight &&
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
  // not listed.
  Future<bool> updateUTXOs() async {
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
    return mainDB.updateUTXOs(walletId, [
      for (final coin in persisted.syncState.transparent.unspentOutputs)
        if (!moving.contains('${coin.txid}:${coin.outputIndex}'))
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
    ]);
  }

  @override
  Future<void> updateChainHeight() async {
    _refreshSnapshot = null;
    final snapshot = await _sync();
    _refreshSnapshot = snapshot;
    await info.updateCachedChainHeight(
      newHeight: snapshot.chainHeight,
      isar: mainDB.isar,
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
    zcash.ProposalOutputPool poolOf(String address) {
      if (address.isEmpty) return zcash.ProposalOutputPool.ironwood;
      try {
        return ZcashProductionWalletSendService.outputPool(
          network: cryptoCurrency.nativeNetwork,
          recipient: address,
          targetHeight: info.cachedChainHeight + 1,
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
    final pending = await _pendingSendStore?.load();
    for (final record
        in pending?.records ?? const <zcash.IronwoodPendingSendRecord>[]) {
      if (record.broadcastState !=
              zcash.IronwoodPendingBroadcastState.prepared &&
          !record.isExpiredAt(info.cachedChainHeight)) {
        record.selectedNullifiers.forEach(notes.remove);
      }
    }
    return _amount(
      estimateZip317Fee(
        notes.values,
        amount.raw,
        pools.isEmpty ? const [zcash.ProposalOutputPool.ironwood] : pools,
      ),
    );
  }

  /// The ZIP 317 fee of paying [amount] to a recipient in each of [pools]
  /// from notes of [noteValues], spending the largest first as a send does:
  /// 5000 zatoshis for each action. A payment has as many actions as it
  /// spends notes, with a minimum of two, and its recipients add theirs:
  /// see [ZcashProductionWalletSendService.paymentFee]. The fee of a
  /// prepared send is exact. This is what the send form shows before that.
  @visibleForTesting
  static int estimateZip317Fee(
    Iterable<int> noteValues,
    BigInt amount, [
    List<zcash.ProposalOutputPool> pools = const [
      zcash.ProposalOutputPool.ironwood,
    ],
  ]) {
    final values = noteValues.toList()..sort((a, b) => b.compareTo(a));
    var notes = 0;
    var value = BigInt.zero;
    int fee() => ZcashProductionWalletSendService.paymentFee(notes, pools);
    for (final note in values) {
      value += BigInt.from(note);
      notes++;
      if (value >= amount + BigInt.from(fee())) break;
    }
    return fee();
  }

  @override
  Future<FeeObject> get fees async => FeeObject(
    numberOfBlocksFast: 1,
    numberOfBlocksAverage: 1,
    numberOfBlocksSlow: 1,
    fast: BigInt.from(10000),
    medium: BigInt.from(10000),
    slow: BigInt.from(10000),
  );

  /// Whether [exit] closed the wallet, as leaving its view does when it is
  /// not kept syncing. [init] opens it again.
  bool get isClosed => _exited;

  @override
  Future<void> exit() =>
      _exiting ??= _exit().whenComplete(() => _exiting = null);

  Future<void> _exit() async {
    // From here no sync opens a connection or writes wallet state, until
    // [init] opens the wallet again.
    _exited = true;
    _migrationBroadcastTimer?.cancel();
    _migrationBroadcastTimer = null;
    final coolDown = _migrationCoolDownCut;
    if (coolDown != null && !coolDown.isCompleted) coolDown.complete();
    for (final subscription in _torSubscriptions) {
      unawaited(subscription.cancel());
    }
    _torSubscriptions.clear();
    prefs.removeListener(_killSwitchChanged);
    try {
      unawaited(_wifiSubscription?.cancel());
      _wifiSubscription = null;
      // A scan stops at its next step, without waiting for the send lock.
      _scanCancellation?.cancel();
      // A restore holds the send lock while it connects to the node, which
      // can take a minute through Tor: the connection stops now, and the
      // restore with it, as when it is cancelled.
      if (_restoring) await _closeAccountSession();
      // A broadcast of the migration loses its connection, and a step that
      // is being built stops reading witnesses. Each finishes before the
      // wallet is closed, or deleted, and writes nothing after it.
      unawaited(_migrationSession?.close());
      await _migrationMutex.protect(() async {});
      // A send that is being submitted finishes first.
      await _sendMutex.protect(() async {
        await _closeAccountSession();
        await _releaseOrphanedPreparedLocked();
      });
    } finally {
      await super.exit();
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
    final scanExecutor = ZcashNativeIsolateScanExecutor(
      ufvk: ufvk,
      network: network,
    );
    final blockTimes = ZcashBlockTimes();
    final cancellation = ZcashRecoveryCancellationToken();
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
      saplingActivationHeight: _saplingActivationHeight,
      // A wallet that was closed, to be deleted for instance, gets no file
      // written by an open that was still under way.
      requireOpen: () {
        if (_exited) throw StateError('This Zcash wallet is closed');
      },
      scanExecutor: scanExecutor,
      openSync: (state, executor) => openZcashSyncSession(
        state: state,
        source: client,
        scanExecutor: executor,
        network: network,
        checkCancellation: cancellation.throwIfCancelled,
        blockTimes: blockTimes,
        onProgress: _reportScanProgress,
        onWitnessProgress: _reportWitnessProgress,
        onWitnessFailure: (error, stackTrace) => Logging.instance.w(
          "Zcash witnesses were not brought to the anchor of a send: a "
          "send makes them",
          error: error,
          stackTrace: stackTrace,
        ),
      ),
      blockTimes: blockTimes,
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
    _scanCancellation = cancellation;
    _scanExecutor = scanExecutor;
  }

  /// Tells the views how far a scan is: the share of the blocks since the
  /// wallet's birthday that are scanned. A scan from an old birthday takes a
  /// long time, and a range is a hundred blocks, so this reports once a
  /// second at most. The steps of the refresh that follow the scan report
  /// their own fixed figures, as for every coin, so the figure passes
  /// through those once the scan is done.
  void _reportScanProgress(int scannedThrough, int chainHeight) {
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

  /// Tells the views how far a second reading of the wallet's blocks is,
  /// which makes the witnesses of notes that the sync did not make them
  /// for: those of a wallet synced by an older build. It is the last step
  /// of a refresh, after the balance is stored, and its share of those
  /// blocks is shown as the last tenth of the refresh, which the refresh
  /// reports as nine tenths done before the balance. The few blocks a
  /// refresh of a synced wallet reads again are not worth a figure.
  void _reportWitnessProgress(int scannedBlocks, int totalBlocks) {
    try {
      _witnessListener?.call(scannedBlocks, totalBlocks);
    } on ZcashPreparationCancelledException {
      // The send or move stopped waiting. The reading goes on.
    }
    if (doNotFireRefreshEvents ||
        !_refreshReadsWitnesses ||
        totalBlocks < 1000) {
      return;
    }
    final now = DateTime.now();
    final last = _scanProgressReported;
    if (last != null && now.difference(last) < const Duration(seconds: 1)) {
      return;
    }
    _scanProgressReported = now;
    if (scannedBlocks >= totalBlocks) return;
    _fireRefreshPercent(0.9 + 0.1 * scannedBlocks / totalBlocks);
  }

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

  Future<String> _saplingChangeAddress() async {
    final rows = await mainDB.getAddresses(walletId).findAll();
    final matches = rows.where((row) => row.type == AddressType.zcashSapling);
    if (matches.length != 1) {
      throw StateError('Zcash wallet has no unambiguous Sapling receiver');
    }
    return matches.single.value;
  }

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

  /// Whether [prepared] was built on the connection that is open now.
  bool _preparedSessionCurrent(ZcashPreparedWalletSend prepared) {
    final session = _accountSession;
    return session != null &&
        identical(session, _preparedSession) &&
        session.generation == prepared.sessionGeneration;
  }

  void _requirePreparedSession(
    ZcashPreparedWalletSend prepared,
    ZcashAccountSession session,
  ) {
    final active = _requireAccountSession();
    if (!identical(active, session) ||
        !identical(active, _preparedSession) ||
        active.generation != prepared.sessionGeneration) {
      throw StateError(
        'The Zcash node changed after preparation; prepare again',
      );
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
    } on StateError catch (error) {
      throw ZcashNotSubmittedException(error.message);
    }
  }

  Future<void> _releaseCurrentPrepared() async {
    final prepared = _preparedSend;
    final store = _pendingSendStore;
    if (prepared == null || store == null) return;
    final pending = await store.load();
    final records = pending.records.where(
      (record) => record.txid.toLowerCase() == prepared.txid.toLowerCase(),
    );
    if (records.length == 1 &&
        records.single.broadcastState ==
            zcash.IronwoodPendingBroadcastState.prepared) {
      pending.releaseRejected(prepared.txid);
      await store.save(pending);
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
              '${prepared.txid}|${prepared.transactionHex}|'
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
