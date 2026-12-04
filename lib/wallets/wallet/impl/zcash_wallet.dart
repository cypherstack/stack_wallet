import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:isar_community/isar.dart';
import 'package:meta/meta.dart';
import 'package:mutex/mutex.dart';
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

import '../../../app_config.dart';
import '../../../exceptions/wallet/node_tor_mismatch_config_exception.dart';
import '../../../models/isar/models/blockchain_data/address.dart';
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

  /// The transaction cannot be mined from this height on.
  final int expiryHeight;

  @override
  String toString() =>
      'The node did not answer, so this transaction may or may not have been '
      'sent. It is listed as unconfirmed, and the wallet sends it again as '
      'it syncs, until block $expiryHeight. Do not send it again.';
}

/// Where the move of a wallet's Orchard funds to Ironwood stands.
class ZcashOrchardMigration {
  const ZcashOrchardMigration({
    required this.movable,
    required this.transfersLeft,
    required this.chainHeight,
    this.nextAmount,
    this.nextHeight,
    this.nextWasSent = false,
    this.secondsPerBlock = 75,
  });

  /// What the transfers that are left move, in total. The rest of the
  /// Orchard funds is their fees and what is too little for a transfer.
  final Amount movable;

  /// How many transfers that takes, one transaction each.
  final int transfersLeft;

  /// The height of the chain as of the last sync.
  final int chainHeight;

  /// What the scheduled transfer moves. Null when none is scheduled.
  final Amount? nextAmount;

  /// The block the scheduled transfer is sent at, not before.
  final int? nextHeight;

  /// Whether the scheduled transfer was handed to a node and is not mined.
  final bool nextWasSent;

  /// How long a block takes at [chainHeight].
  final int secondsPerBlock;

  /// Whether the scheduled transfer can be prepared now.
  bool get nextIsDue =>
      nextHeight != null && (nextWasSent || chainHeight >= nextHeight!);

  /// About how long it is until the scheduled transfer can be prepared.
  /// Null when none is scheduled or it is due.
  Duration? get nextWait => nextHeight == null || nextIsDue
      ? null
      : Duration(seconds: (nextHeight! - chainHeight) * secondsPerBlock);
}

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
  ZcashProxy? Function(NodeModel node)? _routeOverride;
  final _torSubscriptions = <StreamSubscription<dynamic>>[];
  ZcashWalletStateController? _stateController;
  Future<ZcashWalletStateController>? _openingStateController;
  ZcashEncryptedWalletStateStore? _stateStore;
  ZcashEncryptedPendingSendStore? _pendingSendStore;
  ZcashScanExecutor? _scanExecutor;
  ZcashWalletSendService _sendService =
      const ZcashProductionWalletSendService();
  ZcashSaplingParameterResolver _saplingParameterResolver =
      _downloadedSaplingParameters;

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

  /// What the schedule of a transfer from Orchard is drawn with.
  Random _orchardRandom = Random.secure();

  /// The txids of the sends a node has answered [_tendSends] for.
  final _resubmitted = <String>{};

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

  @override
  int get isarTransactionVersion => 2;

  @override
  bool get supportsMultiRecipient => true;

  @visibleForTesting
  int get accountSessionGeneration => _accountSession?.generation ?? 0;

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
      throw StateError('Tor is not connected');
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

  /// Follows the app's Tor setting and Tor's connection from here to the
  /// wallet's exit.
  void _followTor() {
    if (_torSubscriptions.isNotEmpty) return;
    final bus = GlobalEventBus.instance;
    _torSubscriptions.addAll([
      bus.on<TorPreferenceChangedEvent>().listen((_) => _routeChanged()),
      bus.on<TorConnectionStatusChangedEvent>().listen((event) {
        if (event.newStatus != TorConnectionStatus.connecting) _routeChanged();
      }),
    ]);
  }

  /// Tor was switched on or off, or it connected or lost its connection.
  /// When the node is to be reached another way now, the connection is
  /// closed at once, so that no further request goes the old way, and the
  /// refresh this starts connects the new way.
  void _routeChanged() {
    if (_exited || _accountSession == null) return;
    try {
      if (_routeTo(getCurrentNode()) == _route) return;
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

  void configureSaplingParameterResolver(
    ZcashSaplingParameterResolver resolver,
  ) {
    if (_stateController != null || _preparedSend != null) {
      throw StateError(
        'The Zcash Sapling parameter resolver is already in use',
      );
    }
    _saplingParameterResolver = resolver;
  }

  @visibleForTesting
  void configureOrchardRandom(Random random) => _orchardRandom = random;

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
  Future<TxData> prepareSend({required TxData txData}) async {
    await _fetchSaplingParametersFor(txData);
    return _prepareSend(txData: txData);
  }

  /// Downloads the Sapling parameters when [txData] pays a Sapling address
  /// and they are not on disk yet. The download can take minutes, so it
  /// happens before the send lock is taken and before the heights of the
  /// transaction are chosen.
  Future<void> _fetchSaplingParametersFor(TxData txData) async {
    for (final recipient in txData.recipients ?? const <TxRecipient>[]) {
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
        await _saplingParameterResolver();
        return;
      }
    }
  }

  Future<TxData> _prepareSend({required TxData txData}) => _sendMutex.protect(
    () async {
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
      );
      final outputs = prepared.paymentOutputs;
      if (outputs.length != recipients.length) {
        throw StateError('Prepared Zcash output count changed unexpectedly');
      }
      return txData.copyWith(
        raw: prepared.transactionHex,
        txid: prepared.txid,
        fee: _amount(prepared.feeZatoshis),
        memo: txData.memo,
        recipients: [
          for (var index = 0; index < outputs.length; index++)
            recipients[index].copyWith(
              address: outputs[index].encodedRecipient,
              amount: _amount(outputs[index].amountZatoshis),
            ),
        ],
        vExtraData: _preparedDigest(prepared),
      );
    },
  );

  /// Syncs, then prepares [payments], or a move of the funds of [moveFrom]
  /// to Ironwood, and keeps the result as the wallet's one prepared
  /// transaction. Call under [_sendMutex].
  Future<ZcashPreparedWalletSend> _prepareLocked({
    required List<ZcashSendPayment> payments,
    ZcashMovablePool? moveFrom,
    bool sendAll = false,
    void Function(int scannedBlocks, int totalBlocks)? onWitnessProgress,
  }) async {
    final snapshot = await (await _synchronizer()).refresh();
    final session = _requireAccountSession();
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
    final ironwoodChange = await _ironwoodChangeAddress();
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
    ZcashOrchardTransferRecord? orchardTransfer;
    if (moveFrom == ZcashMovablePool.orchard) {
      orchardTransfer = await _orchardTransfer(
        pendingStore,
        persisted.syncState,
        snapshot.chainHeight,
        schedule: true,
      );
      if (orchardTransfer == null) {
        throw const ZcashMoveException(
          'This wallet has no Orchard funds that a transfer can move.',
        );
      }
      if (orchardTransfer.wasSubmitted) {
        final sent = orchardTransfer;
        final prepared = ZcashPreparedOrchardTransfer(
          transfer: sent,
          transactionHex: sent.transactionHex!,
          txid: sent.txid!,
          noteZatoshis: ZcashProductionWalletSendService.unspentOrchardNotes(
            persisted.syncState,
          ).firstWhere((note) => note.nullifier == sent.noteNullifier).value,
          sessionGeneration: session.generation,
          encodedRecipient: ironwoodChange,
        );
        await pendingStore.save(pending);
        _preparedSend = prepared;
        _preparedSession = session;
        return prepared;
      }
      if (snapshot.chainHeight < orchardTransfer.broadcastHeight) {
        throw ZcashMoveException(
          'The next transfer is scheduled for block '
          '${orchardTransfer.broadcastHeight}. The chain is at block '
          '${snapshot.chainHeight}.',
        );
      }
    }
    final prepared = await _sendService.prepare(
      ZcashSendPreparationRequest(
        network: cryptoCurrency.nativeNetwork,
        sessionGeneration: session.generation,
        state: persisted.syncState,
        pendingSends: pending,
        syncClient: syncClient,
        scanExecutor: scanExecutor,
        seedHex: seed.seedHex,
        ironwoodChangeAddress: ironwoodChange,
        payments: payments,
        targetHeight: snapshot.chainHeight + 1,
        expiryHeight: snapshot.chainHeight + 41,
        resolveSaplingProvingParameters: _saplingParameterResolver,
        sendAll: sendAll,
        regtestNu63ActivationHeight: _regtestNu63ActivationHeight,
        moveFrom: moveFrom,
        saplingChangeAddress: saplingChange,
        unavailableOutpoints: await _unavailableOutpointsAt(
          snapshot.chainHeight,
        ),
        orchardTransfer: orchardTransfer,
        onWitnessProgress: onWitnessProgress,
      ),
    );
    // This is the durability boundary: no prepared transaction is exposed
    // to review until its selected nullifiers are committed on disk.
    await pendingStore.save(pending);
    _preparedSend = prepared;
    _preparedSession = session;
    return prepared;
  }

  /// What the wallet holds outside Ironwood, by pool, that
  /// [prepareMoveToIronwood] can move there, as of the last sync. A send
  /// spends Ironwood funds only.
  Future<Map<ZcashMovablePool, Amount>> movableFunds() async {
    final persisted = await _stateStore?.load();
    if (persisted == null) {
      return {for (final pool in ZcashMovablePool.values) pool: _amount(0)};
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
    // What could not pay the fee of its move is not offered.
    Amount movable(ZcashMovablePool pool, Iterable<int> values) => _amount(
      ZcashProductionWalletSendService.movableZatoshis(pool, values.toList()),
    );
    return {
      ZcashMovablePool.sapling: movable(
        ZcashMovablePool.sapling,
        sapling.map((note) => note.value),
      ),
      ZcashMovablePool.transparent: movable(
        ZcashMovablePool.transparent,
        transparent.map((coin) => coin.valueZatoshis),
      ),
      ZcashMovablePool.orchard: _amount(
        _orchardParts(persisted.syncState).fold(0, (sum, part) => sum + part),
      ),
    };
  }

  /// The denominations the transfers of ZIP 318 still move out of the
  /// Orchard notes of [state].
  static List<int> _orchardParts(zcash.ZcashWalletSyncState state) => [
    for (final note in ZcashProductionWalletSendService.unspentOrchardNotes(
      state,
    ))
      ...ZcashProductionWalletSendService.orchardTransferParts(note.value),
  ];

  /// Where the move of the wallet's Orchard funds to Ironwood stands, as of
  /// the last sync. With [schedule], the next transfer is drawn first when
  /// none is scheduled: its amount, and the block it is sent at.
  ///
  /// Orchard funds move as ZIP 318 describes, so that the amounts that cross
  /// between the pools say little about the wallet: in transfers of 1, 2 or
  /// 5 times a power of ten, 0.01 ZEC at least, one transaction each, each
  /// sent a random time after the one before it was mined.
  Future<ZcashOrchardMigration> orchardMigration({bool schedule = false}) =>
      _sendMutex.protect(() async {
        final persisted = await _stateStore?.load();
        final store = _pendingSendStore;
        if (persisted == null || store == null) {
          return ZcashOrchardMigration(
            movable: _amount(0),
            transfersLeft: 0,
            chainHeight: 0,
          );
        }
        final height = persisted.observedChainHeight;
        final parts = _orchardParts(persisted.syncState);
        final next = await _orchardTransfer(
          store,
          persisted.syncState,
          height,
          schedule: schedule,
        );
        return ZcashOrchardMigration(
          movable: _amount(parts.fold(0, (sum, part) => sum + part)),
          transfersLeft: parts.length,
          chainHeight: height,
          nextAmount: next == null ? null : _amount(next.denominationZatoshis),
          nextHeight: next?.broadcastHeight,
          nextWasSent: next?.wasSubmitted ?? false,
          // A block takes 75 seconds, and a third of that from NU7 on.
          secondsPerBlock:
              75 ~/
              ZcashProductionWalletSendService.orchardTransferParameters(
                cryptoCurrency.nativeNetwork,
                _regtestNu63ActivationHeight,
              ).blockSpacing.blocksPerReferenceBlock(height),
        );
      });

  /// The wallet's next transfer of Orchard funds as of [chainHeight]: the
  /// stored one, while its note is unspent and it can still be mined. When
  /// that one was mined or can no longer be, [schedule] draws the next and
  /// stores it. Null when none is scheduled, or no note funds one.
  Future<ZcashOrchardTransferRecord?> _orchardTransfer(
    ZcashEncryptedPendingSendStore store,
    zcash.ZcashWalletSyncState state,
    int chainHeight, {
    required bool schedule,
  }) async {
    final stored = await store.loadOrchardTransfer();
    if (stored != null &&
        chainHeight < stored.expiryHeight &&
        ZcashProductionWalletSendService.unspentOrchardNotes(state)
            .any((note) => note.nullifier == stored.noteNullifier)) {
      return stored;
    }
    if (!schedule) return null;
    final ZcashOrchardTransferRecord? next;
    try {
      next = ZcashProductionWalletSendService.scheduleOrchardTransfer(
        state: state,
        chainHeight: chainHeight,
        parameters: ZcashProductionWalletSendService.orchardTransferParameters(
          cryptoCurrency.nativeNetwork,
          _regtestNu63ActivationHeight,
        ),
        random: _orchardRandom,
      );
    } on zcash.ZcashModelException catch (e) {
      throw ZcashMoveException(
        'The next transfer could not be scheduled: ${e.message}',
      );
    }
    if (next != null || stored != null) await store.saveOrchardTransfer(next);
    return next;
  }

  /// Prepares a transaction that moves the funds of [pool] to the wallet's
  /// own Ironwood receiver, less the fee. It is confirmed with [confirmSend]
  /// or dropped with [cancelSend], as a send is.
  ///
  /// One transaction moves at most the 50 largest notes or coins. What is
  /// left takes another move.
  ///
  /// From Orchard, the transaction is the next transfer of
  /// [orchardMigration], which is scheduled first when none is. It is
  /// refused with a [ZcashMoveException] until the block it is scheduled
  /// for. A transfer that was sent and is not mined is prepared again as the
  /// same transaction, so that confirming it hands it to the node again.
  ///
  /// A move of Sapling or Orchard funds reads the blocks since its oldest
  /// note for the notes' witnesses, which can be many. [onWitnessProgress] is told how
  /// many of them are read, a piece at a time. Once [cancellation] is
  /// cancelled the reading stops at the next piece, a move that was prepared
  /// all the same is dropped, and this throws [ZcashMoveCancelledException].
  Future<TxData> prepareMoveToIronwood(
    ZcashMovablePool pool, {
    void Function(int scannedBlocks, int totalBlocks)? onWitnessProgress,
    ZcashMoveCancellation? cancellation,
  }) async {
    if (pool == ZcashMovablePool.sapling) {
      // Spending Sapling notes is proven with the Sapling parameters. As for
      // a send, a download of them happens before the send lock is taken.
      await _saplingParameterResolver();
    }
    return _sendMutex.protect(() async {
      cancellation?.check();
      final prepared = await _prepareLocked(
        payments: const [],
        moveFrom: pool,
        onWitnessProgress: (scannedBlocks, totalBlocks) {
          cancellation?.check();
          onWitnessProgress?.call(scannedBlocks, totalBlocks);
        },
      );
      if (cancellation?.isCancelled ?? false) {
        // It holds its notes or coins until it is released.
        await _releaseCurrentPrepared();
        throw const ZcashMoveCancelledException();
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

  /// The moves of transparent coins to Ironwood that were handed to a node,
  /// by txid. They are kept with the pending sends, which have no record of
  /// such a move.
  Future<Map<String, ZcashMoveRecord>> _transparentMoves() async =>
      await _pendingSendStore?.loadMoves() ?? const {};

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

  /// The coins of the transparent moves that may still be mined at
  /// [chainHeight].
  Future<Set<String>> _unavailableOutpointsAt(int chainHeight) async => {
    for (final move in (await _transparentMoves()).values)
      if (chainHeight < move.expiryHeight) ...move.outpoints,
  };

  @override
  Future<TxData> confirmSend({required TxData txData}) => _sendMutex.protect(
    () async {
      final prepared = _preparedSend;
      if (prepared == null || !_matchesPrepared(txData, prepared)) {
        throw StateError(
          'Zcash confirmation must use the exact prepared transaction artifact',
        );
      }
      final session = _requireAccountSession();
      _requirePreparedSession(prepared, session);
      // Revalidate expiry against a freshly synchronized tip. A prepared
      // artifact can cross its consensus expiry boundary while the review UI
      // is open.
      final int chainHeight;
      try {
        chainHeight = (await (await _synchronizer()).refresh()).chainHeight;
      } catch (_) {
        // A node change stops the sync it interrupts: report the change.
        _requirePreparedSession(prepared, session);
        rethrow;
      }
      // updateNode intentionally remains usable during a potentially long scan.
      // Recheck after that await, and again in each submit callback, so bytes
      // can never cross an endpoint-generation boundary.
      _requirePreparedSession(prepared, session);
      final store = _pendingSendStore!;
      final pending = await store.load();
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
            // A transfer from Orchard is kept with its transaction from its
            // first submission on, so that it can be handed to a node again.
            final firstTransfer =
                prepared is ZcashPreparedOrchardTransfer &&
                    !prepared.isResubmission
                ? prepared.transfer
                : null;
            if (firstTransfer != null) {
              await store.saveOrchardTransfer(
                firstTransfer.submittedAs(
                  txid: prepared.txid,
                  transactionHex: transactionHex,
                ),
              );
              // Recorded as the other moves are: listed until a block holds
              // it, with the fee the node does not report.
              await store.updateMoves(
                (moves) => moves[prepared.txid.toLowerCase()] = ZcashMoveRecord(
                  feeZatoshis: firstTransfer.feeZatoshis,
                  expiryHeight: firstTransfer.expiryHeight,
                  movedZatoshis: firstTransfer.denominationZatoshis,
                  pool: 'orchard',
                ),
              );
            }
            try {
              final txid = await session.submitTransactionHex(transactionHex);
              if (prepared is ZcashPreparedTransparentMove) {
                await _moveAnswered(store, prepared.txid);
              }
              return txid;
            } on Exception catch (error) {
              // Only a first submission that the node refused, or that
              // never left the wallet, says the coins are free: an earlier
              // one may have reached the node.
              final free =
                  error is ZcashBroadcastRejectedException ||
                  error is ZcashNotSubmittedException;
              if (free && (recorded || firstTransfer != null)) {
                await store.updateMoves(
                  (moves) => moves.remove(prepared.txid.toLowerCase()),
                );
              }
              if (free && firstTransfer != null) {
                await store.saveOrchardTransfer(firstTransfer.notSubmitted);
              }
              rethrow;
            }
          },
        );
      } catch (error, stackTrace) {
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
        if (prepared is ZcashPreparedOrchardTransfer) {
          // Its record says whether a node may have it. Preparing it again
          // reads that record.
          _preparedSend = null;
        } else if (prepared is ZcashPreparedTransparentMove) {
          // It has no pending record. The wallet's own record of it says
          // whether a submission may have reached the node.
          final moves = await store.loadMoves();
          if (chainHeight >= prepared.expiryHeight ||
              !moves.containsKey(prepared.txid.toLowerCase())) {
            _preparedSend = null;
          } else if (_unanswered(error)) {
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
        } else if (left.broadcastState ==
                zcash.IronwoodPendingBroadcastState.prepared &&
            left.isExpiredAt(chainHeight)) {
          pending.releaseRejected(prepared.txid);
          _preparedSend = null;
        } else if (left.broadcastState ==
                zcash.IronwoodPendingBroadcastState.indeterminate &&
            _unanswered(error)) {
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
        await store.save(pending);
      }
      _preparedSend = null;
      return txData;
    },
  );

  /// Whether [error] of a submission says that no answer came, and not that
  /// the node refused the transaction or that it never left the wallet.
  static bool _unanswered(Object error) => switch (error) {
    ZcashBroadcastRejectedException() || ZcashNotSubmittedException() => false,
    zcash.IronwoodBroadcastException(:final refusal, :final cause) =>
      refusal == zcash.IronwoodBroadcastRefusal.undetermined &&
          cause is! ZcashBroadcastRejectedException &&
          cause is! ZcashNotSubmittedException,
    _ => true,
  };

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
            await _synchronizer();
            final store = _stateStore;
            if (store == null) {
              throw StateError(
                'Zcash rescan requires an initialized sync checkpoint',
              );
            }
            await _releaseCurrentPrepared();

            final persisted = await store.load();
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
            await store.reset();
            _dropStateController();
            await _initializeStateController(_requireAccountSession());
          } catch (_) {
            // The controller of the scan that was stopped is not used again.
            _dropStateController();
            rethrow;
          }
        }
        await _synchronizer();
      });
    });
    unawaited(refresh());
  }

  @override
  Future<void> updateNode() async {
    if (_exited) return;
    try {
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
    final controller = _stateController;
    if (controller != null) return Future.value(controller);
    return _openingStateController ??= _openStateController().whenComplete(
      () => _openingStateController = null,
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
    if (prepared == null) return;
    final session = _accountSession;
    if (session != null &&
        identical(session, _preparedSession) &&
        session.generation == prepared.sessionGeneration) {
      return;
    }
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
  /// Also drops the records of sends that no block of [snapshot] holds and
  /// none can hold any more: nothing reads them. The record of a mined send
  /// stays, for the fee and the recipients of its history row, and a
  /// refresh drops its transaction once it is settled.
  @visibleForTesting
  static void reconcileLeftoverSends(
    zcash.IronwoodPendingSendState pending,
    ZcashWalletSnapshot snapshot,
  ) {
    final mined = {
      for (final entry in snapshot.history.entries) entry.txid.toLowerCase(),
    };
    for (final record in pending.records) {
      if (record.broadcastState ==
              zcash.IronwoodPendingBroadcastState.prepared ||
          (record.isExpiredAt(snapshot.chainHeight) &&
              !mined.contains(record.txid.toLowerCase()))) {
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
    final route = _routeTo(node);
    final readiness = await session.replaceNode(node, proxy: route);
    _route = route;
    _dropStateController();
    return readiness;
  }

  void _validateBirthdayAgainst(ZcashSessionReadiness readiness) {
    final birthdayHeight = info.restoreHeight;
    if (birthdayHeight < 1 ||
        birthdayHeight > ZcashAccountSession.maximumBlockHeight) {
      throw StateError(
        'Zcash restore height must be between 1 and '
        '${ZcashAccountSession.maximumBlockHeight}',
      );
    }
    if (birthdayHeight > readiness.tipHeight + 1) {
      throw StateError(
        'Zcash restore height $birthdayHeight is above the validated '
        'lightwalletd tip ${readiness.tipHeight}',
      );
    }
  }

  @override
  Future<void> updateTransactions() async {
    await _storeHistory(_refreshSnapshot ?? await _sync());
  }

  Future<ZcashWalletSnapshot> _sync() async {
    final controller = await _synchronizer();
    return controller.refresh(cancellation: _scanCancellation);
  }

  /// Makes the stored transactions those of [snapshot], which holds the whole
  /// history since the wallet's birthday. A transaction that a reorg removed,
  /// or a send that expired before it was mined, goes with the rest.
  Future<void> _storeHistory(ZcashWalletSnapshot snapshot) async {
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
    // A recorded move is listed from its submission until a block holds it
    // or it can no longer be mined.
    final unminedMoves = <ZcashUnminedMove>[
      for (final entry in moves.entries)
        if (snapshot.chainHeight < entry.value.expiryHeight &&
            entry.value.movedZatoshis > 0)
          (
            txid: entry.key,
            movedZatoshis: entry.value.movedZatoshis,
            feeZatoshis: entry.value.feeZatoshis,
            pool: entry.value.pool,
          ),
    ];
    final timestamps = zcashHistoryTimestamps(
      snapshot: snapshot,
      pendingSends: pending,
      stored: stored,
      now: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      unminedMoves: unminedMoves,
    );
    final transactions = ZcashStackStateMapper(walletId: walletId).transactions(
      snapshot.history,
      pendingSends: pending,
      timestamps: timestamps,
      chainHeight: snapshot.chainHeight,
      ownAddresses: {await _ironwoodChangeAddress()},
      moveFees: {
        for (final entry in moves.entries) entry.key: entry.value.feeZatoshis,
      },
      moveAmounts: {
        for (final entry in moves.entries)
          if (entry.value.movedZatoshis > 0)
            entry.key: entry.value.movedZatoshis,
      },
      unminedMoves: unminedMoves,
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
  /// block of [snapshot] holds and one still can: those of an earlier run of
  /// the wallet, which nothing else submits again. The send that is
  /// prepared now is confirmed again by the user.
  List<zcash.IronwoodPendingSendRecord> _unansweredSends(
    zcash.IronwoodPendingSendState pending,
    ZcashWalletSnapshot snapshot,
  ) {
    final mined = {
      for (final entry in snapshot.history.entries) entry.txid.toLowerCase(),
    };
    final prepared = _preparedSend?.txid.toLowerCase();
    return [
      for (final record in pending.records)
        if ((record.broadcastState ==
                    zcash.IronwoodPendingBroadcastState.indeterminate ||
                record.broadcastState ==
                    zcash.IronwoodPendingBroadcastState.submitting) &&
            !record.isExpiredAt(snapshot.chainHeight) &&
            !mined.contains(record.txid.toLowerCase()) &&
            record.txid.toLowerCase() != prepared &&
            !_resubmitted.contains(record.txid.toLowerCase()))
          record,
    ];
  }

  /// What a refresh does for the sends on file. [listed] is the copy the
  /// history was made from, asked first: most refreshes find nothing to do.
  ///
  /// It drops the transaction of each send mined too deep to be reorganised
  /// away: the file is read at each refresh and would otherwise grow by a
  /// transaction with each send. The record stays, for the fee and the
  /// recipients of its history row.
  ///
  /// And it hands to the node again each send that an earlier run of the
  /// wallet submitted without learning the outcome, until the node answers.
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
        } on ZcashBroadcastRejectedException {
          // The node has it already, or will never take it: which of the
          // two it does not say. Asking again would not tell either.
          pending.markIndeterminate(record.txid);
          _resubmitted.add(record.txid.toLowerCase());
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
    final mined = {
      for (final entry in snapshot.history.entries) entry.txid.toLowerCase(),
    };
    for (final move in _unansweredMoves(await store.loadMoves())) {
      if (!mined.contains(move.key) &&
          snapshot.chainHeight < move.value.expiryHeight) {
        if (session == null || silent) continue;
        try {
          await session.submitTransactionHex(move.value.transactionHex!);
        } on ZcashBroadcastRejectedException {
          // As for a send: the node has it, or will never take it.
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
    final snapshot = _refreshSnapshot ?? await _sync();
    // The balance is the last update of a refresh.
    _refreshSnapshot = null;
    await _storeBalance(snapshot);
  }

  Future<void> _storeBalance(ZcashWalletSnapshot snapshot) async =>
      info.updateBalance(
        newBalance: ZcashStackStateMapper(walletId: walletId).balance(
          snapshot,
          pendingSends: await _pendingSendStore?.load(),
          ownAddresses: {await _ironwoodChangeAddress()},
        ),
        isar: mainDB.isar,
      );

  @override
  // Transparent outputs remain in the authenticated Zcash state. Mirroring
  // them into Stack's generic UTXO rows would expose coin-control toggles that
  // the shielded send planner does not honor, so report no generic UTXO work.
  Future<bool> updateUTXOs() async => false;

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
  Future<Amount> estimateFeeFor(Amount amount, BigInt feeRate) async {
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
    return _amount(estimateZip317Fee(notes.values, amount.raw));
  }

  /// The ZIP 317 fee of paying [amount] to one shielded recipient from notes
  /// of [noteValues], spending the largest first as a send does: 5000
  /// zatoshis for each action, and a payment has as many actions as it
  /// spends notes, with a minimum of two. The fee of a prepared send is
  /// exact. This is what the send form shows before that.
  @visibleForTesting
  static int estimateZip317Fee(Iterable<int> noteValues, BigInt amount) {
    final values = noteValues.toList()..sort((a, b) => b.compareTo(a));
    var actions = 2;
    var value = BigInt.zero;
    for (final (index, note) in values.indexed) {
      value += BigInt.from(note);
      if (index >= 2) actions = index + 1;
      if (value >= amount + BigInt.from(5000 * actions)) break;
    }
    return 5000 * actions;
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

  @override
  Future<void> exit() =>
      _exiting ??= _exit().whenComplete(() => _exiting = null);

  Future<void> _exit() async {
    // From here no sync opens a connection or writes wallet state, until
    // [init] opens the wallet again.
    _exited = true;
    for (final subscription in _torSubscriptions) {
      unawaited(subscription.cancel());
    }
    _torSubscriptions.clear();
    try {
      // A scan stops at its next step, without waiting for the send lock.
      _scanCancellation?.cancel();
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
          ? (state) => (client as ZcashLightwalletdTransparentClient)
                .getTransparentRefresh(
                  state,
                  maxRangeSize: 1000,
                  maxUtxos: 10000,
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
    GlobalEventBus.instance.fire(
      RefreshPercentChangedEvent(fraction, walletId),
    );
  }

  /// Tells the views how far the second reading of a restored wallet's
  /// blocks is, which makes the witnesses of its notes: the share of those
  /// blocks that are read. The few blocks a refresh of a synced wallet
  /// reads again are not worth a figure.
  void _reportWitnessProgress(int scannedBlocks, int totalBlocks) {
    if (doNotFireRefreshEvents || totalBlocks < 1000) return;
    final now = DateTime.now();
    final last = _scanProgressReported;
    if (last != null && now.difference(last) < const Duration(seconds: 1)) {
      return;
    }
    _scanProgressReported = now;
    if (scannedBlocks >= totalBlocks) return;
    GlobalEventBus.instance.fire(
      RefreshPercentChangedEvent(scannedBlocks / totalBlocks, walletId),
    );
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

  Future<String> _ironwoodChangeAddress() async {
    final rows = await mainDB.getAddresses(walletId).findAll();
    final matches = rows.where((row) => row.type == AddressType.zcashUnified);
    if (matches.length != 1) {
      throw StateError(
        'Zcash wallet has no unambiguous Unified Address for Ironwood change',
      );
    }
    return matches.single.value;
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

  bool _matchesPrepared(TxData txData, ZcashPreparedWalletSend prepared) {
    final recipients = txData.recipients;
    final outputs = prepared.paymentOutputs;
    if (txData.txid != prepared.txid ||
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
