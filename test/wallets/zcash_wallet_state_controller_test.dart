import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fixnum/fixnum.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/transaction.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/v2/transaction_v2.dart';
import 'package:stackwallet/utilities/flutter_secure_storage_interface.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_account_session.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_wallet_state.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_wallet_state_controller.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_transparent_receiver_discovery.dart';
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

void main() {
  test('an open under way writes nothing once the wallet is closed', () async {
    final directory = await Directory.systemTemp.createTemp(
      'zcash_controller_closed_open_',
    );
    addTearDown(() => directory.delete(recursive: true));
    final account = zcash.deriveNativeAccountMetadata(
      seedHex: zcash
          .nativeMnemonicToSeed(
            'abandon abandon abandon abandon abandon abandon abandon abandon '
            'abandon abandon abandon about',
          )
          .seedHex,
      network: zcash.ZcashNetwork.mainnet,
    );
    final secrets = FakeSecureStorage();
    var closed = false;
    Future<ZcashWalletStateController> open() =>
        ZcashWalletStateController.open(
          store: ZcashEncryptedWalletStateStore(
            path: '${directory.path}/wallet.state',
            walletId: 'wallet-closed-open',
            network: 'main',
            accountFingerprint: account.fingerprint,
            secureStorage: secrets,
          ),
          accountFingerprint: account.fingerprint,
          network: 'main',
          birthdayHeight: 100,
          // The wallet is closed, to be deleted, while the node is asked.
          loadBirthdayTreeState: (_) async {
            closed = true;
            return zcash.TreeState(hash: '00' * 32, height: 99, time: 1);
          },
          scanExecutor: _UnusedScanExecutor(),
          openSync: (_, _) => _MutableSyncSession(150),
          requireOpen: () {
            if (closed) throw StateError('closed');
          },
        );

    await expectLater(open(), throwsStateError);
    expect(File('${directory.path}/wallet.state').existsSync(), isFalse);
    expect(directory.listSync(), isEmpty);
  });

  test('transparent history persists incremental frontiers and rewinds '
      'them after a reorg', () async {
    final directory = await Directory.systemTemp.createTemp(
      'zcash_controller_transparent_range_',
    );
    addTearDown(() => directory.delete(recursive: true));
    final seed = zcash.nativeMnemonicToSeed(
      'abandon abandon abandon abandon abandon abandon abandon abandon '
      'abandon abandon abandon about',
    );
    final account = zcash.deriveNativeAccountMetadata(
      seedHex: seed.seedHex,
      network: zcash.ZcashNetwork.mainnet,
    );
    final viewingKeys = zcash.deriveNativeViewingKeys(
      seedHex: seed.seedHex,
      network: zcash.ZcashNetwork.mainnet,
    );
    final discovery = ZcashTransparentReceiverDiscovery(
      network: zcash.ZcashNetwork.mainnet,
      viewingKeys: viewingKeys,
    );
    final defaultAddress = viewingKeys.transparent.defaultExternalAddress;
    final ranges = <({int start, int end})>[];
    final store = ZcashEncryptedWalletStateStore(
      path: '${directory.path}/wallet.state',
      walletId: 'wallet-range',
      network: 'main',
      accountFingerprint: account.fingerprint,
      secureStorage: FakeSecureStorage(),
    );
    final sync = _MutableSyncSession(150);
    Future<ZcashWalletStateController>
    openController() => ZcashWalletStateController.open(
      store: store,
      accountFingerprint: account.fingerprint,
      network: 'main',
      birthdayHeight: 100,
      loadBirthdayTreeState: (_) async => const zcash.TreeState(
        hash:
            '0000000000000000000000000000000000000000000000000000000000000000',
        height: 99,
        time: 1,
      ),
      scanExecutor: _UnusedScanExecutor(),
      openSync: (_, _) => sync,
      accountMetadata: account,
      viewingKeys: viewingKeys,
      additionalTransparentReceivers: discovery.initialReceivers().where(
        (receiver) => receiver.address != defaultAddress,
      ),
      transparentDiscovery: discovery,
      transparentActivity: (addresses, start, end) async {
        ranges.add((start: start, end: end));
        return ZcashTransparentActivityResult.empty;
      },
      refreshTransparent: (state, _) async => zcash.ZcashTransparentRefresh(
        network: state.network,
        accountFingerprint: state.accountFingerprint,
        queriedAddresses: state.addresses,
        chainHeight: sync.chainHeight,
        chainTipHash: sync.chainHeight == 150 ? '22' * 32 : '33' * 32,
        canonicalBlockHashes: {
          150: '22' * 32,
          if (sync.chainHeight != 150) sync.chainHeight: '33' * 32,
        },
        unspentOutputs: const [],
        observedSpends: const [],
      ),
    );
    final controller = await openController();

    await controller.refresh();
    await controller.refresh();
    sync.chainHeight = 152;
    await controller.refresh();
    final reopened = await openController();
    await reopened.refresh();

    sync.triggerReorg(
      const zcash.ZcashSyncReorged(
        recovery: zcash.ZcashReorgRecovery(
          forkHeight: 150,
          forkBlockHash:
              '22222222222222222222222222222222'
              '22222222222222222222222222222222',
          resumeHeight: 151,
          depth: 2,
        ),
        detection: zcash.ZcashChainReorgException(
          message: 'test reorg',
          height: 151,
          expectedPrevHash:
              '22222222222222222222222222222222'
              '22222222222222222222222222222222',
          servedPrevHash:
              '44444444444444444444444444444444'
              '44444444444444444444444444444444',
        ),
      ),
    );
    await reopened.refresh();
    expect(sync.resumeCalls, 1);

    expect(ranges, [
      (start: 100, end: 150),
      (start: 151, end: 152),
      (start: 151, end: 152),
    ]);
  });

  test('newly discovered receivers backfill from the birthday while known '
      'receivers stay incremental', () async {
    final directory = await Directory.systemTemp.createTemp(
      'zcash_controller_new_receiver_frontier_',
    );
    addTearDown(() => directory.delete(recursive: true));
    final seed = zcash.nativeMnemonicToSeed(
      'abandon abandon abandon abandon abandon abandon abandon abandon '
      'abandon abandon abandon about',
    );
    final account = zcash.deriveNativeAccountMetadata(
      seedHex: seed.seedHex,
      network: zcash.ZcashNetwork.mainnet,
    );
    final viewingKeys = zcash.deriveNativeViewingKeys(
      seedHex: seed.seedHex,
      network: zcash.ZcashNetwork.mainnet,
    );
    final discovery = ZcashTransparentReceiverDiscovery(
      network: zcash.ZcashNetwork.mainnet,
      viewingKeys: viewingKeys,
      gapLimit: 2,
      hardChildLimit: 6,
    );
    final defaultAddress = viewingKeys.transparent.defaultExternalAddress;
    final initial = discovery.initialReceivers();
    final newlyActive = initial.singleWhere(
      (receiver) =>
          receiver.scope == zcash.ZcashTransparentReceiverScope.external &&
          receiver.childIndex == 1,
    );
    final sync = _MutableSyncSession(150);
    final requests = <({List<String> addresses, int start, int end})>[];
    final controller = await ZcashWalletStateController.open(
      store: ZcashEncryptedWalletStateStore(
        path: '${directory.path}/wallet.state',
        walletId: 'wallet-new-receiver',
        network: 'main',
        accountFingerprint: account.fingerprint,
        secureStorage: FakeSecureStorage(),
      ),
      accountFingerprint: account.fingerprint,
      network: 'main',
      birthdayHeight: 100,
      loadBirthdayTreeState: (_) async => const zcash.TreeState(
        hash:
            '0000000000000000000000000000000000000000000000000000000000000000',
        height: 99,
        time: 1,
      ),
      scanExecutor: _UnusedScanExecutor(),
      openSync: (_, _) => sync,
      accountMetadata: account,
      viewingKeys: viewingKeys,
      additionalTransparentReceivers: initial.where(
        (receiver) => receiver.address != defaultAddress,
      ),
      transparentDiscovery: discovery,
      transparentActivity: (addresses, start, end) async {
        requests.add((addresses: addresses, start: start, end: end));
        return ZcashTransparentActivityResult(
          activeAddresses: end == 151 && start == 151
              ? {newlyActive.address}
              : const {},
        );
      },
      refreshTransparent: (state, _) async => zcash.ZcashTransparentRefresh(
        network: state.network,
        accountFingerprint: state.accountFingerprint,
        queriedAddresses: state.addresses,
        chainHeight: sync.chainHeight,
        chainTipHash: sync.chainHeight == 150 ? '22' * 32 : '33' * 32,
        canonicalBlockHashes: {
          150: '22' * 32,
          if (sync.chainHeight != 150) sync.chainHeight: '33' * 32,
        },
        unspentOutputs: const [],
        observedSpends: const [],
      ),
    );

    await controller.refresh();
    sync.chainHeight = 151;
    await controller.refresh();

    expect(requests.map((request) => (request.start, request.end)), [
      (100, 150),
      (151, 151),
      (100, 151),
    ]);
    expect(requests.last.addresses, hasLength(2));
    expect(requests.last.addresses, isNot(contains(newlyActive.address)));
  });

  test('reorg recovery rolls every pool back before resuming from the '
      'authenticated fork tree', () async {
    final directory = await Directory.systemTemp.createTemp(
      'zcash_controller_reorg_recovery_',
    );
    addTearDown(() => directory.delete(recursive: true));
    final seed = zcash.nativeMnemonicToSeed(
      'abandon abandon abandon abandon abandon abandon abandon abandon '
      'abandon abandon abandon about',
    );
    final account = zcash.deriveNativeAccountMetadata(
      seedHex: seed.seedHex,
      network: zcash.ZcashNetwork.mainnet,
    );
    final viewingKeys = zcash.deriveNativeViewingKeys(
      seedHex: seed.seedHex,
      network: zcash.ZcashNetwork.mainnet,
    );
    final discovery = ZcashTransparentReceiverDiscovery(
      network: zcash.ZcashNetwork.mainnet,
      viewingKeys: viewingKeys,
      gapLimit: 1,
      hardChildLimit: 2,
    );
    final defaultAddress = viewingKeys.transparent.defaultExternalAddress;
    final receivers = discovery.initialReceivers();
    final transparent =
        zcash.ZcashTransparentState.fromAccount(
          account: account,
          viewingKeys: viewingKeys,
          additionalReceivers: receivers.where(
            (receiver) => receiver.address != defaultAddress,
          ),
        )..applyRefresh(
          zcash.ZcashTransparentRefresh(
            network: zcash.ZcashAddressNetwork.mainnet,
            accountFingerprint: account.fingerprint,
            queriedAddresses: receivers
                .map((receiver) => receiver.address)
                .toList(),
            chainHeight: 152,
            chainTipHash: '99' * 32,
            canonicalBlockHashes: {150: '22' * 32, 152: '99' * 32},
            unspentOutputs: const [],
            observedSpends: const [],
          ),
        );
    final coverage = _coverage(100, 152);
    final state = zcash.ZcashWalletSyncState(
      cursor: zcash.ZcashLightwalletdSyncCursor(
        nextHeight: 153,
        priorBlockHash: '99' * 32,
        trail: zcash.ZcashChainTrail(
          checkpoints: [
            zcash.ZcashChainCheckpoint(height: 150, blockHash: '22' * 32),
            zcash.ZcashChainCheckpoint(height: 151, blockHash: '77' * 32),
            zcash.ZcashChainCheckpoint(height: 152, blockHash: '99' * 32),
          ],
        ),
      ),
      network: zcash.ZcashAddressNetwork.mainnet,
      accountFingerprint: account.fingerprint,
      sapling: zcash.SaplingNoteStore()
        ..apply(coverage, accountFingerprint: account.fingerprint),
      orchard: zcash.OrchardNoteStore()
        ..apply(coverage, accountFingerprint: account.fingerprint),
      ironwood: zcash.IronwoodNoteStore()
        ..apply(coverage, accountFingerprint: account.fingerprint),
      transparent: transparent,
    );
    final store = ZcashEncryptedWalletStateStore(
      path: '${directory.path}/wallet.state',
      walletId: 'wallet-reorg-recovery',
      network: 'main',
      accountFingerprint: account.fingerprint,
      secureStorage: FakeSecureStorage(),
    );
    await store.save(
      ZcashPersistedWalletState(
        syncState: state,
        observedChainHeight: 152,
        transparentHistoryFrontiers: {
          for (final receiver in receivers) receiver.address: 152,
        },
      ),
    );
    late _BackedRecoverySyncSession sync;
    final ranges = <({int start, int end})>[];
    final controller = await ZcashWalletStateController.open(
      store: store,
      accountFingerprint: account.fingerprint,
      network: 'main',
      birthdayHeight: 100,
      loadBirthdayTreeState: (height) async => _replacementTreeState(height),
      scanExecutor: _UnusedScanExecutor(),
      openSync: (opened, _) => sync = _BackedRecoverySyncSession(opened),
      accountMetadata: account,
      viewingKeys: viewingKeys,
      additionalTransparentReceivers: receivers.where(
        (receiver) => receiver.address != defaultAddress,
      ),
      transparentDiscovery: discovery,
      transparentActivity: (addresses, start, end) async {
        ranges.add((start: start, end: end));
        return ZcashTransparentActivityResult.empty;
      },
      refreshTransparent: (transparent, _) async =>
          zcash.ZcashTransparentRefresh(
            network: transparent.network,
            accountFingerprint: transparent.accountFingerprint,
            queriedAddresses: transparent.addresses,
            chainHeight: 152,
            chainTipHash: '44' * 32,
            canonicalBlockHashes: {150: '22' * 32, 152: '44' * 32},
            unspentOutputs: const [],
            observedSpends: const [],
          ),
    );

    await controller.refresh();

    final persisted = (await store.load())!;
    expect(sync.resumeCalls, 1);
    expect(sync.sawRolledBackStores, isTrue);
    expect(persisted.syncState.sapling.coveredThrough, 152);
    expect(persisted.syncState.orchard.coveredThrough, 152);
    expect(persisted.syncState.ironwood.coveredThrough, 152);
    expect(
      persisted.syncState.transparent.refreshedThroughBlockHash,
      '44' * 32,
    );
    expect(persisted.observedChainHeight, 152);
    expect(persisted.transparentHistoryFrontiers.values, everyElement(152));
    expect(ranges, [(start: 151, end: 152)]);
  });

  test('registers the UA transparent child at its exact '
      'regtest index', () async {
    final directory = await Directory.systemTemp.createTemp(
      'zcash_controller_transparent_receiver_',
    );
    addTearDown(() => directory.delete(recursive: true));
    final seed = zcash.nativeMnemonicToSeed(
      'abandon abandon abandon abandon abandon abandon abandon abandon '
      'abandon abandon abandon about',
    );
    final account = zcash.deriveNativeAccountMetadata(
      seedHex: seed.seedHex,
      network: zcash.ZcashNetwork.regtest,
    );
    final viewingKeys = zcash.deriveNativeViewingKeys(
      seedHex: seed.seedHex,
      network: zcash.ZcashNetwork.regtest,
    );
    final address = await zcash.deriveAddress(
      seedHex: seed.seedHex,
      network: zcash.ZcashNetwork.regtest,
    );
    final store = ZcashEncryptedWalletStateStore(
      path: '${directory.path}/wallet.state',
      walletId: 'wallet-1',
      network: 'regtest',
      accountFingerprint: account.fingerprint,
      secureStorage: FakeSecureStorage(),
    );

    final controller = await ZcashWalletStateController.open(
      store: store,
      accountFingerprint: account.fingerprint,
      network: 'regtest',
      birthdayHeight: 100,
      loadBirthdayTreeState: (_) async => const zcash.TreeState(
        // The block the transparent answer names at that height.
        hash:
            '2222222222222222222222222222222222222222222222222222222222222222',
        height: 99,
        time: 1,
      ),
      scanExecutor: _UnusedScanExecutor(),
      openSync: (_, _) =>
          const _ImmediateSyncSession(zcash.ZcashSyncCaughtUp(chainHeight: 99)),
      accountMetadata: account,
      viewingKeys: viewingKeys,
      additionalTransparentReceivers: [
        zcash.ZcashTransparentReceiver(
          address: address.transparentAddress!,
          scope: zcash.ZcashTransparentReceiverScope.external,
          childIndex: address.nextValidIndex,
        ),
      ],
      refreshTransparent: (state, _) async {
        expect(state.addresses, contains(address.transparentAddress));
        return zcash.ZcashTransparentRefresh(
          network: state.network,
          accountFingerprint: state.accountFingerprint,
          queriedAddresses: state.addresses,
          chainHeight: 99,
          chainTipHash: '22' * 32,
          canonicalBlockHashes: {99: '22' * 32},
          unspentOutputs: [
            zcash.ZcashTransparentOutputObservation(
              address: address.transparentAddress!,
              protocolTxid: '11' * 32,
              outputIndex: 0,
              scriptHex: '51',
              valueZatoshis: 100000,
              minedHeight: 99,
              blockHash: '22' * 32,
              blockTime: 1700000000,
              isCoinbase: false,
            ),
          ],
          observedSpends: const [],
        );
      },
    );
    await controller.refresh();

    final transparent = (await store.load())!.syncState.transparent;
    expect(
      address.nextValidIndex,
      isNot(viewingKeys.transparent.defaultExternalIndex),
    );
    expect(
      transparent.receivers,
      contains(
        isA<zcash.ZcashTransparentReceiver>()
            .having(
              (receiver) => receiver.address,
              'address',
              address.transparentAddress,
            )
            .having(
              (receiver) => receiver.childIndex,
              'child',
              address.nextValidIndex,
            ),
      ),
    );
    expect(
      transparent.unspentOutputs.single.address,
      address.transparentAddress,
    );
    expect(controller.snapshot.balance.byPool['transparent'], 100000);
    final key = zcash.deriveNativeTransparentSpendingKey(
      seedHex: seed.seedHex,
      network: zcash.ZcashNetwork.regtest,
      childIndex: address.nextValidIndex,
    );
    try {
      expect(key.address, address.transparentAddress);
      expect(
        key.address,
        transparent.coinSet.tracked.single.utxo.address,
        reason:
            'the synced UA receiver must have the exact spendable child key',
      );
    } finally {
      key.destroy();
    }
  });

  test('concurrent refresh callers share one serialized sync', () async {
    final directory = await Directory.systemTemp.createTemp(
      'zcash_controller_test_',
    );
    addTearDown(() => directory.delete(recursive: true));
    final executor = _UnusedScanExecutor();
    final sync = _GatedSyncSession();
    final controller = await ZcashWalletStateController.open(
      store: ZcashEncryptedWalletStateStore(
        path: '${directory.path}/wallet.state',
        walletId: 'wallet-1',
        network: 'main',
        accountFingerprint: 'account-a',
        secureStorage: FakeSecureStorage(),
      ),
      accountFingerprint: 'account-a',
      network: 'main',
      birthdayHeight: 100,
      loadBirthdayTreeState: (_) async => const zcash.TreeState(
        hash:
            '0000000000000000000000000000000000000000000000000000000000000000',
        height: 99,
        time: 1,
      ),
      scanExecutor: executor,
      openSync: (state, receivedExecutor) {
        expect(receivedExecutor, same(executor));
        return sync;
      },
    );

    final first = controller.refresh();
    final second = controller.refresh();
    final third = controller.refresh();
    await Future<void>.delayed(Duration.zero);
    expect(sync.calls, 1);
    sync.complete(const zcash.ZcashSyncCaughtUp(chainHeight: 125));

    final snapshots = await Future.wait([first, second, third]);
    expect(snapshots.map((e) => e.chainHeight), everyElement(125));
    expect(sync.calls, 1);
  });

  const cancelledRefreshTestName =
      'cancelled refresh never persists or exposes the late sync result';
  test(cancelledRefreshTestName, () async {
    final directory = await Directory.systemTemp.createTemp(
      'zcash_controller_cancelled_refresh_',
    );
    addTearDown(() => directory.delete(recursive: true));
    final store = ZcashEncryptedWalletStateStore(
      path: '${directory.path}/wallet.state',
      walletId: 'wallet-cancelled-refresh',
      network: 'main',
      accountFingerprint: 'account-a',
      secureStorage: FakeSecureStorage(),
    );
    final sync = _GatedSyncSession();
    final controller = await ZcashWalletStateController.open(
      store: store,
      accountFingerprint: 'account-a',
      network: 'main',
      birthdayHeight: 100,
      loadBirthdayTreeState: (_) async => const zcash.TreeState(
        hash:
            '0000000000000000000000000000000000000000000000000000000000000000',
        height: 99,
        time: 1,
      ),
      scanExecutor: _UnusedScanExecutor(),
      openSync: (_, _) => sync,
    );
    final cancellation = ZcashRecoveryCancellationToken();

    final refreshing = controller.refresh(cancellation: cancellation);
    await Future<void>.delayed(Duration.zero);
    cancellation.cancel();
    sync.complete(const zcash.ZcashSyncCaughtUp(chainHeight: 125));

    await expectLater(
      refreshing,
      throwsA(isA<ZcashRecoveryCancelledException>()),
    );
    expect(controller.snapshot.chainHeight, 99);
    expect((await store.load())?.observedChainHeight, 99);
  });

  test(
    'cancelled native scan result is rejected before store application',
    () async {
      const fingerprint = 'cancelled-native-scan';
      final state = zcash.ZcashWalletSyncState.atBirthday(
        cursor: zcash.ZcashLightwalletdSyncCursor.origin(height: 11),
        network: zcash.ZcashAddressNetwork.regtest,
        accountFingerprint: fingerprint,
      );
      final scanStarted = Completer<void>();
      final releaseScan = Completer<void>();
      final executor = _GatedScanExecutor(scanStarted, releaseScan);
      var cancelled = false;
      final session = openZcashSyncSession(
        state: state,
        source: const _SingleBlockSyncSource(),
        scanExecutor: executor,
        network: 'regtest',
        checkCancellation: () {
          if (cancelled) throw const ZcashRecoveryCancelledException();
        },
      );

      final syncing = session.syncToTip();
      await scanStarted.future;
      cancelled = true;
      releaseScan.complete();

      await expectLater(
        syncing,
        throwsA(isA<ZcashRecoveryCancelledException>()),
      );
      expect(state.cursor.nextHeight, 11);
      expect(state.sapling.notes, isEmpty);
      expect(state.orchard.notes, isEmpty);
      expect(state.ironwood.notes, isEmpty);
    },
  );

  test('a sync saves its progress as it goes and keeps the times of the '
      'wallet\'s blocks', () async {
    final directory = await Directory.systemTemp.createTemp(
      'zcash_controller_checkpoint_test_',
    );
    addTearDown(() => directory.delete(recursive: true));
    final secrets = FakeSecureStorage();
    ZcashEncryptedWalletStateStore store() => ZcashEncryptedWalletStateStore(
      path: '${directory.path}/wallet.state',
      walletId: 'wallet-1',
      network: 'regtest',
      accountFingerprint: 'account-a',
      secureStorage: secrets,
    );
    const source = _ChainSource(tip: 35);
    final reached30 = Completer<void>();
    final release = Completer<void>();
    final executor = _NoteAtHeightScanExecutor(
      noteHeight: 15,
      pauseAt: 30,
      paused: reached30,
      release: release,
    );
    final progress = <(int, int)>[];
    Future<ZcashWalletStateController> open() {
      final blockTimes = ZcashBlockTimes();
      return ZcashWalletStateController.open(
        store: store(),
        accountFingerprint: 'account-a',
        network: 'regtest',
        birthdayHeight: 11,
        loadBirthdayTreeState: source.getTreeState,
        scanExecutor: executor,
        openSync: (state, executor) => openZcashSyncSession(
          state: state,
          source: source,
          scanExecutor: executor,
          network: 'regtest',
          blockTimes: blockTimes,
          rangeSize: 1,
          onProgress: (scannedThrough, chainHeight) =>
              progress.add((scannedThrough, chainHeight)),
        ),
        blockTimes: blockTimes,
      );
    }

    final controller = await open();
    final refreshing = controller.refresh();
    await reached30.future;

    // Heights 11 to 29 are scanned: the save after every tenth range has
    // happened once, and an interrupted sync resumes from it.
    final checkpoint = (await store().load())!;
    // It reports each range it has scanned, against the tip of the chain.
    expect(progress.first, (11, 35));
    expect(progress.last, (29, 35));
    expect(checkpoint.syncState.cursor.nextHeight, 21);
    expect(checkpoint.syncState.ironwood.notes.single.height, 15);
    expect(checkpoint.blockTimes, {15: 1700000015});

    release.complete();
    final snapshot = await refreshing;
    expect(progress.last, (35, 35));
    expect(progress, hasLength(25));
    expect(snapshot.chainHeight, 35);
    expect(snapshot.blockTimes, {15: 1700000015});

    // The sync stores the note without its witness, which a send fetches,
    // so the backend's own count does not hold it.
    expect(snapshot.balance.spendableZatoshis, 0);
    expect(snapshot.spendableNotes, {'11' * 32: 1000});
    expect(
      const ZcashStackStateMapper(walletId: 'wallet-1')
          .balance(snapshot)
          .spendable
          .raw,
      BigInt.from(1000),
    );

    final reopened = await open();
    expect(reopened.snapshot.blockTimes, {15: 1700000015});
    expect(reopened.snapshot.history.entries.single.height, 15);
    expect(reopened.snapshot.spendableNotes, {'11' * 32: 1000});
  });

  test(
    'the witnesses of the wallet\'s notes are kept at the anchor of a '
    'send after a refresh, which reads only the new blocks for them',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'zcash_controller_witness_test_',
      );
      addTearDown(() => directory.delete(recursive: true));
      final secrets = FakeSecureStorage();
      ZcashEncryptedWalletStateStore store() => ZcashEncryptedWalletStateStore(
        path: '${directory.path}/wallet.state',
        walletId: 'wallet-1',
        network: 'regtest',
        accountFingerprint: 'account-a',
        secureStorage: secrets,
      );
      final source = _GrowingChainSource(35);
      final executor = _WitnessingScanExecutor(noteHeight: 15);
      final failures = <Object>[];
      final progress = <(int, int)>[];
      final controller = await ZcashWalletStateController.open(
        store: store(),
        accountFingerprint: 'account-a',
        network: 'regtest',
        birthdayHeight: 11,
        loadBirthdayTreeState: source.getTreeState,
        scanExecutor: executor,
        openSync: (state, executor) => openZcashSyncSession(
          state: state,
          source: source,
          scanExecutor: executor,
          network: 'regtest',
          onWitnessProgress: (scanned, total) => progress.add((scanned, total)),
          onWitnessFailure: (error, _) => failures.add(error),
        ),
      );

      // A refresh finds the note and makes its witness as it reads the
      // blocks, to three below the tip, and the last three without.
      var refreshed = await controller.refresh();
      expect(refreshed.spendableNotes, hasLength(1));
      expect(executor.witnessed, [(11, 32)]);
      expect((await store().load())!.syncState.witnessedThrough, 32);

      // The keeping has none left to read.
      await controller.keepWitnesses();
      expect(executor.witnessed, [(11, 32)]);
      expect(progress, isEmpty);
      var saved = (await store().load())!.syncState;
      expect(saved.cursor.nextHeight, 36);
      expect(saved.witnessedThrough, 32);
      expect(saved.witnessedBlockHash, _cancelHashHex(32));
      expect(
        saved.ironwood.notes.single.witness,
        _WitnessingScanExecutor.at(32),
      );

      // Two blocks later, those two.
      source.tip = 37;
      await controller.refresh();
      await controller.keepWitnesses();
      expect(executor.witnessed, [(11, 32), (33, 34)]);
      expect(executor.tracked.last.values, [_WitnessingScanExecutor.at(32)]);
      saved = (await store().load())!.syncState;
      expect(saved.witnessedThrough, 34);
      expect(
        saved.ironwood.notes.single.witness,
        _WitnessingScanExecutor.at(34),
      );

      // Nothing new: nothing is read.
      await controller.refresh();
      await controller.keepWitnesses();
      expect(executor.witnessed, hasLength(2));

      // Started while a refresh is under way, the reading waits for it, and a
      // refresh started meanwhile waits for the reading.
      source.tip = 39;
      final refreshing = controller.refresh();
      final keeping = controller.keepWitnesses();
      final next = controller.refresh();
      expect(identical(next, refreshing), isTrue);
      await keeping;
      expect((await refreshing).chainHeight, 39);
      expect(executor.witnessed.last, (35, 36));
      source.tip = 40;
      final keepingAgain = controller.keepWitnesses();
      final afterKeeping = controller.refresh();
      await afterKeeping;
      expect(executor.witnessed.last, (35, 36));
      await keepingAgain;
      await controller.keepWitnesses();
      expect(executor.witnessed.last, (37, 37));

      // After a pause, the three blocks below the sync are read for them
      // first, and the sync carries them on: each new block is read once.
      source.tip = 50;
      await controller.refresh();
      expect(executor.witnessed.sublist(executor.witnessed.length - 2), [
        (38, 40),
        (41, 47),
      ]);
      await controller.keepWitnesses();
      expect(executor.witnessed.last, (41, 47));
      saved = (await store().load())!.syncState;
      expect(saved.witnessedThrough, 47);
      expect(
        saved.ironwood.notes.single.witness,
        _WitnessingScanExecutor.at(47),
      );

      // A scan that fails for them fails nothing: a send makes the witnesses
      // it does not find.
      source.tip = 51;
      executor.failsWitnesses = true;
      refreshed = await controller.refresh();
      expect(refreshed.chainHeight, 51);
      await controller.keepWitnesses();
      expect(failures.single, isA<StateError>());
      saved = (await store().load())!.syncState;
      expect(saved.cursor.nextHeight, 52);
      expect(saved.witnessedThrough, 47);
      expect(failures, hasLength(1));
    },
  );

  test('a sync that is still running when its wallet closes saves nothing '
      'more', () async {
    final directory = await Directory.systemTemp.createTemp(
      'zcash_controller_closed_test_',
    );
    addTearDown(() => directory.delete(recursive: true));
    final secrets = FakeSecureStorage();
    ZcashEncryptedWalletStateStore store() => ZcashEncryptedWalletStateStore(
      path: '${directory.path}/wallet.state',
      walletId: 'wallet-1',
      network: 'regtest',
      accountFingerprint: 'account-a',
      secureStorage: secrets,
    );
    const source = _ChainSource(tip: 35);
    final reached30 = Completer<void>();
    final release = Completer<void>();
    final blockTimes = ZcashBlockTimes();
    final controller = await ZcashWalletStateController.open(
      store: store(),
      accountFingerprint: 'account-a',
      network: 'regtest',
      birthdayHeight: 11,
      loadBirthdayTreeState: source.getTreeState,
      scanExecutor: _NoteAtHeightScanExecutor(
        noteHeight: 15,
        pauseAt: 30,
        paused: reached30,
        release: release,
      ),
      openSync: (state, executor) => openZcashSyncSession(
        state: state,
        source: source,
        scanExecutor: executor,
        network: 'regtest',
        blockTimes: blockTimes,
        rangeSize: 1,
      ),
      blockTimes: blockTimes,
    );
    final refreshing = controller.refresh();
    await reached30.future;

    // The wallet is deleted, or its node replaced, during the scan of
    // height 30. The save that would follow it does not happen.
    controller.close();
    release.complete();
    await expectLater(
      refreshing,
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          contains('closed'),
        ),
      ),
    );
    expect((await store().load())!.syncState.cursor.nextHeight, 21);
    await expectLater(controller.refresh(), throwsStateError);
  });

  group('a block that arrives between the shielded and the transparent '
      'pass', () {
    Future<ZcashWalletStateController> open(
      _MutableSyncSession sync, {
      required int Function() transparentTip,
      List<({int start, int end})>? historyRanges,
      String Function()? tipHash,
    }) async {
      final directory = await Directory.systemTemp.createTemp(
        'zcash_controller_tip_round_',
      );
      addTearDown(() => directory.delete(recursive: true));
      final seed = zcash.nativeMnemonicToSeed(
        'abandon abandon abandon abandon abandon abandon abandon abandon '
        'abandon abandon abandon about',
      );
      final account = zcash.deriveNativeAccountMetadata(
        seedHex: seed.seedHex,
        network: zcash.ZcashNetwork.mainnet,
      );
      final viewingKeys = zcash.deriveNativeViewingKeys(
        seedHex: seed.seedHex,
        network: zcash.ZcashNetwork.mainnet,
      );
      final discovery = ZcashTransparentReceiverDiscovery(
        network: zcash.ZcashNetwork.mainnet,
        viewingKeys: viewingKeys,
      );
      return ZcashWalletStateController.open(
        store: ZcashEncryptedWalletStateStore(
          path: '${directory.path}/wallet.state',
          walletId: 'wallet-tip',
          network: 'main',
          accountFingerprint: account.fingerprint,
          secureStorage: FakeSecureStorage(),
        ),
        accountFingerprint: account.fingerprint,
        network: 'main',
        birthdayHeight: 100,
        loadBirthdayTreeState: (_) async =>
            zcash.TreeState(hash: '00' * 32, height: 99, time: 1),
        scanExecutor: _UnusedScanExecutor(),
        openSync: (_, _) => sync,
        accountMetadata: account,
        viewingKeys: viewingKeys,
        additionalTransparentReceivers: historyRanges == null
            ? const []
            : discovery.initialReceivers().where(
                (receiver) =>
                    receiver.address !=
                    viewingKeys.transparent.defaultExternalAddress,
              ),
        transparentDiscovery: historyRanges == null ? null : discovery,
        transparentActivity: historyRanges == null
            ? null
            : (addresses, start, end) async {
                historyRanges.add((start: start, end: end));
                return ZcashTransparentActivityResult.empty;
              },
        refreshTransparent: (state, _) async {
          final tip = transparentTip();
          final hash = tipHash?.call() ?? '22' * 32;
          return zcash.ZcashTransparentRefresh(
            network: state.network,
            accountFingerprint: state.accountFingerprint,
            queriedAddresses: state.addresses,
            chainHeight: tip,
            chainTipHash: hash,
            canonicalBlockHashes: {tip: hash},
            unspentOutputs: const [],
            observedSpends: const [],
          );
        },
      );
    }

    test('is synced in the same refresh', () async {
      final sync = _MutableSyncSession(150);
      var transparentPasses = 0;
      final controller = await open(
        sync,
        transparentTip: () {
          transparentPasses++;
          // The block arrives after the first shielded pass.
          return sync.chainHeight = 151;
        },
      );

      final snapshot = await controller.refresh();

      expect(snapshot.chainHeight, 151);
      expect(transparentPasses, 2);
    });

    test('keeps the transparent state when a block arrives in every round, '
        'and ends well', () async {
      final sync = _MutableSyncSession(150);
      var transparentPasses = 0;
      final controller = await open(
        sync,
        transparentTip: () {
          transparentPasses++;
          return ++sync.chainHeight;
        },
      );

      final snapshot = await controller.refresh();
      expect(transparentPasses, ZcashWalletStateController.maximumTipRounds);
      expect(snapshot.chainHeight, 153);
    });

    test('fails the refresh when the transparent answers stay further ahead '
        'than a node may lag', () async {
      final sync = _MutableSyncSession(150);
      final controller = await open(
        sync,
        transparentTip: () =>
            sync.chainHeight + ZcashWalletStateController.maximumNodeLag + 1,
      );

      await expectLater(controller.refresh(), throwsStateError);
    });

    test('asks again for a transparent answer from another block at the '
        'same height, and does not merge it', () async {
      // The shielded pass ends at the birthday's block, 99, whose hash is
      // all zeros.
      final sync = _MutableSyncSession(99);
      var transparentPasses = 0;
      var tipHash = '22' * 32;
      final controller = await open(
        sync,
        transparentTip: () {
          transparentPasses++;
          return 99;
        },
        tipHash: () => tipHash,
      );

      await controller.refresh();
      expect(transparentPasses, ZcashWalletStateController.maximumTipRounds);

      transparentPasses = 0;
      tipHash = '00' * 32;
      await controller.refresh();
      expect(transparentPasses, 1);
    });

    test('has its transparent history read, and not the whole history '
        'again', () async {
      final sync = _MutableSyncSession(150);
      final ranges = <({int start, int end})>[];
      final controller = await open(
        sync,
        transparentTip: () => sync.chainHeight = 151,
        historyRanges: ranges,
      );

      final snapshot = await controller.refresh();

      expect(snapshot.chainHeight, 151);
      // The second round reads on from what the first one read.
      expect(ranges, [(start: 100, end: 150), (start: 151, end: 151)]);
    });
  });

  group('a node that is behind this wallet', () {
    Future<ZcashWalletStateController> open(
      _MutableSyncSession sync, {
      required int Function() transparentTip,
      List<ZcashAuthenticatedTransparentTransaction> history = const [],
    }) async {
      final directory = await Directory.systemTemp.createTemp(
        'zcash_controller_node_behind_',
      );
      addTearDown(() => directory.delete(recursive: true));
      final seed = zcash.nativeMnemonicToSeed(
        'abandon abandon abandon abandon abandon abandon abandon abandon '
        'abandon abandon abandon about',
      );
      final account = zcash.deriveNativeAccountMetadata(
        seedHex: seed.seedHex,
        network: zcash.ZcashNetwork.mainnet,
      );
      return ZcashWalletStateController.open(
        store: ZcashEncryptedWalletStateStore(
          path: '${directory.path}/wallet.state',
          walletId: 'wallet-behind',
          network: 'main',
          accountFingerprint: account.fingerprint,
          secureStorage: FakeSecureStorage(),
        ),
        accountFingerprint: account.fingerprint,
        network: 'main',
        birthdayHeight: 100,
        loadBirthdayTreeState: (_) async =>
            zcash.TreeState(hash: '00' * 32, height: 99, time: 1),
        scanExecutor: _UnusedScanExecutor(),
        openSync: (_, _) => sync,
        accountMetadata: account,
        viewingKeys: zcash.deriveNativeViewingKeys(
          seedHex: seed.seedHex,
          network: zcash.ZcashNetwork.mainnet,
        ),
        transparentDiscovery: history.isEmpty
            ? null
            : ZcashTransparentReceiverDiscovery(
                network: zcash.ZcashNetwork.mainnet,
                viewingKeys: zcash.deriveNativeViewingKeys(
                  seedHex: seed.seedHex,
                  network: zcash.ZcashNetwork.mainnet,
                ),
              ),
        transparentActivity: history.isEmpty
            ? null
            : (addresses, start, end) async => ZcashTransparentActivityResult(
                activeAddresses: const {},
                transactions: [
                  for (final transaction in history)
                    if (transaction.height >= start &&
                        transaction.height <= end)
                      transaction,
                ],
              ),
        refreshTransparent: (state, _) async {
          final tip = transparentTip();
          return zcash.ZcashTransparentRefresh(
            network: state.network,
            accountFingerprint: state.accountFingerprint,
            queriedAddresses: state.addresses,
            chainHeight: tip,
            chainTipHash: '22' * 32,
            canonicalBlockHashes: {tip: '22' * 32},
            unspentOutputs: const [],
            observedSpends: const [],
          );
        },
      );
    }

    test('with a transparent payment in the newest block leaves it for the '
        'next refresh, and the refresh ends well', () async {
      final sync = _MutableSyncSession(150);
      var transparentTip = 149;
      final own = zcash
          .deriveNativeViewingKeys(
            seedHex: zcash
                .nativeMnemonicToSeed(
                  'abandon abandon abandon abandon abandon abandon abandon '
                  'abandon abandon abandon abandon about',
                )
                .seedHex,
            network: zcash.ZcashNetwork.mainnet,
          )
          .transparent
          .defaultExternalAddress;
      ZcashAuthenticatedTransparentTransaction inBlock150(
        String txid, {
        List<Map<String, Object?>> inputs = const [],
        List<Map<String, Object?>> outputs = const [],
      }) => ZcashAuthenticatedTransparentTransaction(
        summary: zcash.ZcashTransactionSummary.fromJson({
          'network': 'mainnet',
          'txid': txid,
          'version': 'v5',
          'header': 2147483653,
          'version_group_id': 654776626,
          'consensus_branch_id': 'nu5',
          'consensus_branch_id_hex': 'c2d6d0b4',
          'lock_time': 0,
          'expiry_height': 0,
          'transparent': {
            'present': true,
            'vin': inputs.length,
            'vout': outputs.length,
            'inputs': inputs,
            'outputs': outputs,
          },
          'sapling': {'present': false, 'spends': 0, 'outputs': 0},
          'orchard': {'present': false, 'actions': 0},
          'ironwood': {'present': false, 'actions': 0},
          'sprout': {'present': false, 'joinsplits': 0},
        }),
        height: 150,
        blockHash: '22' * 32,
        blockTime: 1,
      );
      final controller = await open(
        sync,
        transparentTip: () => transparentTip,
        // A payment to the wallet's first transparent address, and a
        // transaction that spends it, both in block 150: the history holds
        // them, and the node's coins do not.
        history: [
          inBlock150(
            '44' * 32,
            outputs: [
              {
                'output_index': 0,
                'address': own,
                'script_hex': '51',
                'value_zatoshis': 100000,
              },
            ],
          ),
          inBlock150(
            '55' * 32,
            inputs: [
              {'prevout_txid': '44' * 32, 'prevout_index': 0},
            ],
          ),
        ],
      );
      List<String> txids(ZcashWalletSnapshot snapshot) => [
        for (final entry in snapshot.history.entries) entry.txid,
      ];

      // The history was read to block 150, and the transparent answer is
      // for block 149, which has no block 150 to put the payment in.
      final first = await controller.refresh();
      expect(first.chainHeight, 150);
      expect(txids(first), isEmpty);

      // The next answer is for block 150: both are merged into it.
      transparentTip = 150;
      final next = await controller.refresh();
      expect(next.chainHeight, 150);
      expect(txids(next), containsAll(['44' * 32, '55' * 32]));
      expect(next.balance.totalZatoshis, 0);
    });

    test('by a block has nothing new, and the refresh ends well', () async {
      // The wallet is at its birthday, block 99, and the node answers 98.
      final sync = _MutableSyncSession(98);
      var transparentPasses = 0;
      final controller = await open(
        sync,
        transparentTip: () {
          transparentPasses++;
          return 98;
        },
      );

      final snapshot = await controller.refresh();

      expect(snapshot.chainHeight, 99);
      // Nothing is asked of it about transparent funds either.
      expect(transparentPasses, 0);
    });

    test('in its transparent answer only leaves the transparent state for '
        'the next refresh', () async {
      final sync = _MutableSyncSession(150);
      var transparentTip = 149;
      var transparentPasses = 0;
      final controller = await open(
        sync,
        transparentTip: () {
          transparentPasses++;
          return transparentTip;
        },
      );

      // It is asked again, in case another node answers, and then left.
      expect((await controller.refresh()).chainHeight, 150);
      expect(transparentPasses, ZcashWalletStateController.maximumTipRounds);

      transparentTip = 150;
      expect((await controller.refresh()).chainHeight, 150);
      expect(
        transparentPasses,
        ZcashWalletStateController.maximumTipRounds + 1,
      );
    });

    test('by many blocks fails the refresh and says so', () async {
      await expectLater(
        (await open(
          _MutableSyncSession(90),
          transparentTip: () => 90,
        )).refresh(),
        throwsA(
          isA<ZcashNodeBehindException>()
              .having((error) => error.nodeHeight, 'nodeHeight', 90)
              .having((error) => error.walletHeight, 'walletHeight', 99)
              .having(
                (error) => '$error',
                'what the user is told',
                contains('use another node'),
              ),
        ),
      );
      await expectLater(
        (await open(
          _MutableSyncSession(150),
          transparentTip: () => 100,
        )).refresh(),
        throwsA(
          isA<ZcashNodeBehindException>()
              .having((error) => error.nodeHeight, 'nodeHeight', 100)
              .having((error) => error.walletHeight, 'walletHeight', 150),
        ),
      );
    });
  });

  test(
    'failed pre-birthday reorg rescan preserves the durable checkpoint',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'zcash_controller_reorg_test_',
      );
      addTearDown(() => directory.delete(recursive: true));
      final store = ZcashEncryptedWalletStateStore(
        path: '${directory.path}/wallet.state',
        walletId: 'wallet-1',
        network: 'main',
        accountFingerprint: 'account-a',
        secureStorage: FakeSecureStorage(),
      );
      var treeStateLoads = 0;
      final controller = await ZcashWalletStateController.open(
        store: store,
        accountFingerprint: 'account-a',
        network: 'main',
        birthdayHeight: 100,
        loadBirthdayTreeState: (_) async {
          treeStateLoads++;
          if (treeStateLoads > 1) {
            throw StateError('birthday tree unavailable');
          }
          return const zcash.TreeState(
            hash:
                '00000000000000000000000000000000'
                '00000000000000000000000000000000',
            height: 99,
            time: 1,
          );
        },
        scanExecutor: _UnusedScanExecutor(),
        openSync: (_, _) => const _ThrowingSyncSession(
          zcash.ZcashReorgTooDeepException(
            message: 'fork predates retained trail',
            lowestHeightSearched: 100,
          ),
        ),
      );

      await expectLater(
        controller.refresh(),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            'birthday tree unavailable',
          ),
        ),
      );

      expect(controller.snapshot.chainHeight, 99);
      expect((await store.load())?.observedChainHeight, 99);
    },
  );

  test(
    'pre-birthday reorg reopens a fresh birthday sync and rescans',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'zcash_controller_deep_reorg_rescan_',
      );
      addTearDown(() => directory.delete(recursive: true));
      final store = ZcashEncryptedWalletStateStore(
        path: '${directory.path}/wallet.state',
        walletId: 'wallet-deep-reorg',
        network: 'main',
        accountFingerprint: 'account-a',
        secureStorage: FakeSecureStorage(),
      );
      var treeStateLoads = 0;
      var syncOpens = 0;
      final controller = await ZcashWalletStateController.open(
        store: store,
        accountFingerprint: 'account-a',
        network: 'main',
        birthdayHeight: 100,
        loadBirthdayTreeState: (_) async {
          treeStateLoads++;
          return const zcash.TreeState(
            hash:
                '00000000000000000000000000000000'
                '00000000000000000000000000000000',
            height: 99,
            time: 1,
          );
        },
        scanExecutor: _UnusedScanExecutor(),
        openSync: (_, _) {
          syncOpens++;
          return syncOpens == 1
              ? const _ThrowingSyncSession(
                  zcash.ZcashReorgTooDeepException(
                    message: 'fork predates retained trail',
                    lowestHeightSearched: 100,
                  ),
                )
              : const _ImmediateSyncSession(
                  zcash.ZcashSyncCaughtUp(chainHeight: 125),
                );
        },
      );

      final snapshot = await controller.refresh();

      expect(snapshot.chainHeight, 125);
      expect(treeStateLoads, 2);
      expect(syncOpens, 2);
      expect((await store.load())?.observedChainHeight, 125);
    },
  );

  test('repeated too-deep reorgs perform only one birthday restart', () async {
    final directory = await Directory.systemTemp.createTemp(
      'zcash_controller_repeated_deep_reorg_',
    );
    addTearDown(() => directory.delete(recursive: true));
    final store = ZcashEncryptedWalletStateStore(
      path: '${directory.path}/wallet.state',
      walletId: 'wallet-repeated-deep-reorg',
      network: 'main',
      accountFingerprint: 'account-a',
      secureStorage: FakeSecureStorage(),
    );
    var treeStateLoads = 0;
    var syncOpens = 0;
    final controller = await ZcashWalletStateController.open(
      store: store,
      accountFingerprint: 'account-a',
      network: 'main',
      birthdayHeight: 100,
      loadBirthdayTreeState: (_) async {
        treeStateLoads++;
        return const zcash.TreeState(
          hash:
              '00000000000000000000000000000000'
              '00000000000000000000000000000000',
          height: 99,
          time: 1,
        );
      },
      scanExecutor: _UnusedScanExecutor(),
      openSync: (_, _) {
        syncOpens++;
        return const _ThrowingSyncSession(
          zcash.ZcashReorgTooDeepException(
            message: 'server remains below the retained trail',
            lowestHeightSearched: 100,
          ),
        );
      },
    );

    await expectLater(
      controller.refresh(),
      throwsA(
        isA<ZcashRecoveryLimitException>().having(
          (error) => error.attempts,
          'attempts',
          1,
        ),
      ),
    );

    expect(treeStateLoads, 2);
    expect(syncOpens, 2);
    expect(controller.snapshot.chainHeight, 99);
    expect((await store.load())?.observedChainHeight, 99);
  });

  test('a birthday at or before Sapling activation scans from it with empty '
      'trees, which no node has a tree state for', () async {
    final directory = await Directory.systemTemp.createTemp(
      'zcash_controller_sapling_activation_',
    );
    addTearDown(() => directory.delete(recursive: true));
    final store = ZcashEncryptedWalletStateStore(
      path: '${directory.path}/wallet.state',
      walletId: 'wallet-sapling-activation',
      network: 'main',
      accountFingerprint: 'account-a',
      secureStorage: FakeSecureStorage(),
    );
    final treeStatesAsked = <int>[];
    var syncOpens = 0;
    final controller = await ZcashWalletStateController.open(
      store: store,
      accountFingerprint: 'account-a',
      network: 'main',
      birthdayHeight: 1,
      loadBirthdayTreeState: (height) async {
        treeStatesAsked.add(height);
        throw StateError('no tree state before Sapling activation');
      },
      saplingActivationHeight: 100,
      scanExecutor: _UnusedScanExecutor(),
      openSync: (_, _) {
        syncOpens++;
        return const _ThrowingSyncSession(
          zcash.ZcashReorgTooDeepException(
            message: 'server remains below the retained trail',
            lowestHeightSearched: 100,
          ),
        );
      },
    );

    final saved = (await store.load())!;
    expect(saved.syncState.cursor.nextHeight, 100);
    expect(saved.syncState.cursor.priorSaplingFrontier, isNull);
    expect(saved.syncState.cursor.priorSaplingSize, 0);
    expect(saved.observedChainHeight, 99);

    // A reorg below the birthday starts the scan again from the same place.
    await expectLater(
      controller.refresh(),
      throwsA(isA<ZcashRecoveryLimitException>()),
    );
    expect(syncOpens, 2);
    expect((await store.load())!.syncState.cursor.nextHeight, 100);
    expect(treeStatesAsked, isEmpty);

    // A later birthday starts from the tree state of the block before it.
    final later = ZcashEncryptedWalletStateStore(
      path: '${directory.path}/later.state',
      walletId: 'wallet-after-sapling-activation',
      network: 'main',
      accountFingerprint: 'account-a',
      secureStorage: FakeSecureStorage(),
    );
    await ZcashWalletStateController.open(
      store: later,
      accountFingerprint: 'account-a',
      network: 'main',
      birthdayHeight: 101,
      loadBirthdayTreeState: (height) async {
        treeStatesAsked.add(height);
        return zcash.TreeState(hash: '00' * 32, height: height, time: 1);
      },
      saplingActivationHeight: 100,
      scanExecutor: _UnusedScanExecutor(),
      openSync: (_, _) => _MutableSyncSession(150),
    );
    expect(treeStatesAsked, [100]);
    expect((await later.load())!.syncState.cursor.nextHeight, 101);
  });

  test(
    'repeated shallow reorgs stop at the per-refresh recovery limit',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'zcash_controller_repeated_shallow_reorg_',
      );
      addTearDown(() => directory.delete(recursive: true));
      final store = ZcashEncryptedWalletStateStore(
        path: '${directory.path}/wallet.state',
        walletId: 'wallet-repeated-shallow-reorg',
        network: 'main',
        accountFingerprint: 'account-a',
        secureStorage: FakeSecureStorage(),
      );
      var treeStateLoads = 0;
      var syncOpens = 0;
      late _RepeatingShallowSyncSession sync;
      final controller = await ZcashWalletStateController.open(
        store: store,
        accountFingerprint: 'account-a',
        network: 'main',
        birthdayHeight: 100,
        loadBirthdayTreeState: (_) async {
          treeStateLoads++;
          return const zcash.TreeState(
            hash:
                '00000000000000000000000000000000'
                '00000000000000000000000000000000',
            height: 99,
            time: 1,
          );
        },
        scanExecutor: _UnusedScanExecutor(),
        openSync: (_, _) {
          syncOpens++;
          return sync = _RepeatingShallowSyncSession();
        },
      );

      await expectLater(
        controller.refresh(),
        throwsA(
          isA<ZcashRecoveryLimitException>().having(
            (error) => error.attempts,
            'attempts',
            ZcashWalletStateController.maximumRecoveryCyclesPerRefresh,
          ),
        ),
      );

      expect(sync.syncCalls, 3);
      expect(sync.resumeCalls, 2);
      expect(sync.forkTreeLoads, 2);
      expect(treeStateLoads, 1);
      expect(syncOpens, 1);
      expect((await store.load())?.observedChainHeight, 99);
    },
  );

  test('maps pool balance and only known shielded history fields', () {
    const transaction =
        '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
    const scan = zcash.ZcashScanResult(
      scannedBlocks: 1,
      discoveredNotes: 2,
      totalValue: 12,
      scannedHeightRange: zcash.CompactBlockScanRange(start: 100, end: 100),
      notes: [
        zcash.ZcashScannedNote(
          height: 100,
          tx: transaction,
          output: 0,
          value: 5,
          pool: 'sapling',
          nullifier:
              '11111111111111111111111111111111'
              '11111111111111111111111111111111',
          recipient: 'zs-test',
          rseed: '00',
          witness: '00',
          commitmentPosition: 0,
          blockHash:
              'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
              'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        ),
        zcash.ZcashScannedNote(
          height: 100,
          tx: transaction,
          output: 1,
          value: 7,
          pool: 'orchard',
          nullifier:
              '22222222222222222222222222222222'
              '22222222222222222222222222222222',
          recipient: 'u-test',
          rho: '00',
          rseed: '00',
          witness: '00',
          noteVersion: 'v2',
          commitmentPosition: 1,
          blockHash:
              'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
              'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        ),
      ],
    );
    final state = zcash.ZcashWalletSyncState.atBirthday(
      cursor: zcash.ZcashLightwalletdSyncCursor.fromTreeState(
        const zcash.TreeState(
          hash:
              '00000000000000000000000000000000'
              '00000000000000000000000000000000',
          height: 99,
          time: 1,
        ),
      ),
      network: zcash.ZcashAddressNetwork.mainnet,
      accountFingerprint: 'account-a',
    );
    state.sapling.apply(scan, accountFingerprint: 'account-a');
    state.orchard.apply(scan, accountFingerprint: 'account-a');
    state.ironwood.apply(scan, accountFingerprint: 'account-a');
    final nativeBalance = zcash.ZcashAccountBalance.fromScan(scan: scan);
    const mapper = ZcashStackStateMapper(walletId: 'wallet-1');

    final balance = mapper.balance(
      ZcashWalletSnapshot(
        chainHeight: 131,
        balance: nativeBalance,
        history: state.history(),
        spendableNotes: ZcashWalletSnapshot.spendableNotesOf(state),
      ),
    );
    final transactions = mapper.transactions(state.history());

    expect(nativeBalance.byPool, {
      'sapling': 5,
      'orchard': 7,
      'ironwood': 0,
      'transparent': 0,
    });
    // Sapling and Orchard funds are the wallet's, but a send spends
    // Ironwood notes only.
    expect(balance.total.raw, BigInt.from(12));
    expect(balance.spendable.raw, BigInt.zero);
    expect(balance.blockedTotal.raw, BigInt.from(12));
    expect(transactions, hasLength(1));
    expect(transactions.single.height, 100);
    expect(transactions.single.timestamp, 0);
    expect(
      transactions.single.blockHash,
      'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
    );
    final metadata =
        jsonDecode(transactions.single.otherData!) as Map<String, dynamic>;
    expect(metadata.keys, {
      TxV2OdKeys.overrideFee,
      ZcashStackStateMapper.poolsKey,
      ZcashStackStateMapper.feeUnknownKey,
    });
    expect(metadata[ZcashStackStateMapper.poolsKey], ['orchard', 'sapling']);
    expect(
      transactions.single.getAmountReceivedInThisWallet(fractionDigits: 8).raw,
      BigInt.from(12),
    );
    // No fee is known for a received shielded transaction, and without an
    // input to derive one from, reading it must still not throw.
    expect(transactions.single.getFee(fractionDigits: 8).raw, BigInt.zero);
    expect(ZcashStackStateMapper.isFeeUnknown(transactions.single), isTrue);
  });

  test(
    'native scan executor delegates raw FFI work across its boundary',
    () async {
      (String ufvk, String network, String envelope)? received;
      final executor = ZcashNativeIsolateScanExecutor(
        ufvk: 'secret-ufvk',
        network: 'main',
        worker: (request) async {
          received = request;
          return jsonEncode({
            'scanned_blocks': 0,
            'discovered_notes': 0,
            'total_value': 0,
            'notes': <Object>[],
            'spends': <Object>[],
          });
        },
      );
      final envelope = zcash.ScanInputEnvelope(blocks: const []);

      final result = await executor.scan(envelope);

      expect(received?.$1, 'secret-ufvk');
      expect(received?.$2, 'main');
      expect(received?.$3, envelope.encode());
      expect(result.scannedBlocks, 0);
    },
  );

  test('a scan that finds an Orchard note does not fail', () async {
    final raw = jsonEncode({
      'scanned_blocks': 1,
      'discovered_notes': 1,
      'total_value': 54321,
      'notes': [
        {
          'height': 1,
          'tx': 'ef' * 32,
          'output': 1,
          'value': 54321,
          'pool': 'orchard',
          'nullifier': '12' * 32,
          'commitment_position': 9,
          'is_change': false,
        },
      ],
      'spends': <Object>[],
    });
    // The scanner reports the account's Orchard notes on mainnet too. A
    // scan that refused one would stop the wallet at that block for good.
    final executor = ZcashNativeIsolateScanExecutor(
      ufvk: 'secret-ufvk',
      network: 'main',
      worker: (_) async => raw,
    );

    final result = await executor.scan(
      zcash.ScanInputEnvelope(blocks: const []),
    );
    expect(result.notes.single.pool, 'orchard');
  });

  test('unvalued spend is a send of unknown amount', () {
    const transaction =
        '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
    const scan = zcash.ZcashScanResult(
      scannedBlocks: 1,
      discoveredNotes: 0,
      totalValue: 0,
      scannedHeightRange: zcash.CompactBlockScanRange(start: 100, end: 100),
      notes: [],
      spends: [
        zcash.ZcashObservedSpend(
          height: 100,
          tx: transaction,
          pool: 'sapling',
          nullifier:
              '11111111111111111111111111111111'
              '11111111111111111111111111111111',
          index: 0,
        ),
      ],
    );
    final state = zcash.ZcashWalletSyncState.atBirthday(
      cursor: zcash.ZcashLightwalletdSyncCursor.fromTreeState(
        const zcash.TreeState(
          hash:
              '00000000000000000000000000000000'
              '00000000000000000000000000000000',
          height: 99,
          time: 1,
        ),
      ),
      network: zcash.ZcashAddressNetwork.mainnet,
      accountFingerprint: 'account-a',
    );
    state.sapling.apply(scan, accountFingerprint: 'account-a');
    state.orchard.apply(scan, accountFingerprint: 'account-a');
    state.ironwood.apply(scan, accountFingerprint: 'account-a');

    final mapped = const ZcashStackStateMapper(walletId: 'wallet-1')
        .transactions(state.history())
        .single;

    expect(mapped.type, TransactionType.outgoing);
    expect(mapped.inputs, isEmpty);
    expect(
      mapped
          .getAmountSentFromThisWallet(fractionDigits: 8, subtractFee: true)
          .raw,
      BigInt.zero,
    );
  });
}

class _GatedSyncSession implements ZcashSyncSession {
  final _completer = Completer<zcash.ZcashSyncOutcome>();
  var calls = 0;

  @override
  Future<zcash.ZcashSyncOutcome> syncToTip({
    Future<void> Function()? onAdvanced,
  }) {
    calls += 1;
    return _completer.future;
  }

  void complete(zcash.ZcashSyncOutcome outcome) => _completer.complete(outcome);
}

class _UnusedScanExecutor implements ZcashScanExecutor {
  @override
  Future<zcash.ZcashScanResult> scan(zcash.ScanInputEnvelope envelope) =>
      throw StateError('scan should not be reached by this fake sync');
}

class _GatedScanExecutor implements ZcashScanExecutor {
  _GatedScanExecutor(this.started, this.release);

  final Completer<void> started;
  final Completer<void> release;

  @override
  Future<zcash.ZcashScanResult> scan(zcash.ScanInputEnvelope envelope) async {
    started.complete();
    await release.future;
    final range = envelope.range!;
    return zcash.ZcashScanResult(
      scannedBlocks: 1,
      discoveredNotes: 1,
      totalValue: 1000,
      scannedHeightRange: range,
      notes: [
        zcash.ZcashScannedNote(
          height: range.start,
          tx: _cancelHashHex(range.start),
          output: 0,
          value: 1000,
          pool: 'ironwood',
          nullifier: '11' * 32,
        ),
      ],
    );
  }
}

/// A chain of empty blocks up to [tip], each with the time 1700000000 plus
/// its height.
class _ChainSource implements ZcashSyncDataSource {
  const _ChainSource({required this.tip});

  final int tip;

  @override
  Future<String?> getBlockHash(int height) async =>
      height <= tip ? _cancelHashHex(height) : null;

  @override
  Future<zcash.ZcashLightwalletdScanSource> getBlockRange(
    int start,
    int end,
  ) async => zcash.ZcashLightwalletdScanSource([
    for (var height = start; height <= end; height++)
      zcash.CompactBlock()
        ..height = Int64(height)
        ..time = 1700000000 + height
        ..hash = _cancelHashBytes(height)
        ..prevHash = _cancelHashBytes(height - 1),
  ]);

  @override
  Future<zcash.TreeState> getTreeState(int height) async => zcash.TreeState(
    hash: zcash.reverseTxidByteOrder(_cancelHashHex(height)),
    height: height,
    time: 1,
    ironwood: zcash.ShieldedTree(finalState: 'tree-$height'),
  );

  @override
  Future<int> getTipHeight() async => tip;
}

/// A [_ChainSource] whose tip moves.
class _GrowingChainSource implements ZcashSyncDataSource {
  _GrowingChainSource(this.tip);

  int tip;

  _ChainSource get _chain => _ChainSource(tip: tip);

  @override
  Future<String?> getBlockHash(int height) => _chain.getBlockHash(height);

  @override
  Future<zcash.ZcashLightwalletdScanSource> getBlockRange(int start, int end) =>
      _chain.getBlockRange(start, end);

  @override
  Future<zcash.TreeState> getTreeState(int height) =>
      _chain.getTreeState(height);

  @override
  Future<int> getTipHeight() async => tip;
}

/// Finds one note, in the block at [noteHeight]. A scan that is asked for
/// witnesses gives the note the witness of the height it ends on, and
/// advances the witnesses it is given to that height.
class _WitnessingScanExecutor implements ZcashScanExecutor {
  _WitnessingScanExecutor({required this.noteHeight});

  final int noteHeight;
  final List<(int, int)> witnessed = [];
  final List<Map<String, String>> tracked = [];
  var failsWitnesses = false;

  static String at(int height) => height.toRadixString(16).padLeft(4, '0');

  @override
  Future<zcash.ZcashScanResult> scan(zcash.ScanInputEnvelope envelope) async {
    final range = envelope.range!;
    final witnesses = envelope.includeOrchardWitnesses;
    final given = envelope.trackedWitnesses?.ironwood ?? const {};
    if (witnesses) {
      if (failsWitnesses) throw StateError('the scan failed');
      witnessed.add((range.start, range.end));
      tracked.add(given);
    }
    final found = range.start <= noteHeight && noteHeight <= range.end;
    return zcash.ZcashScanResult(
      scannedBlocks: range.end - range.start + 1,
      discoveredNotes: found ? 1 : 0,
      totalValue: found ? 1000 : 0,
      scannedHeightRange: range,
      notes: [
        if (found)
          zcash.ZcashScannedNote(
            height: noteHeight,
            tx: _cancelHashHex(noteHeight),
            output: 0,
            value: 1000,
            pool: 'ironwood',
            nullifier: '11' * 32,
            commitmentPosition: 7,
            witness: witnesses ? at(range.end) : null,
            blockHash: _cancelHashHex(noteHeight),
          ),
      ],
      advancedWitnesses: witnesses
          ? zcash.ZcashTrackedWitnesses(
              ironwood: {for (final id in given.keys) id: at(range.end)},
            )
          : null,
    );
  }
}

/// Finds one note, in the block at [noteHeight], and waits for [release]
/// before it scans the block at [pauseAt].
class _NoteAtHeightScanExecutor implements ZcashScanExecutor {
  _NoteAtHeightScanExecutor({
    required this.noteHeight,
    required this.pauseAt,
    required this.paused,
    required this.release,
  });

  final int noteHeight;
  final int pauseAt;
  final Completer<void> paused;
  final Completer<void> release;

  @override
  Future<zcash.ZcashScanResult> scan(zcash.ScanInputEnvelope envelope) async {
    final range = envelope.range!;
    if (range.start == pauseAt && !paused.isCompleted) {
      paused.complete();
      await release.future;
    }
    final found = range.start <= noteHeight && noteHeight <= range.end;
    return zcash.ZcashScanResult(
      scannedBlocks: range.end - range.start + 1,
      discoveredNotes: found ? 1 : 0,
      totalValue: found ? 1000 : 0,
      scannedHeightRange: range,
      notes: [
        if (found)
          zcash.ZcashScannedNote(
            height: noteHeight,
            tx: _cancelHashHex(noteHeight),
            output: 0,
            value: 1000,
            pool: 'ironwood',
            nullifier: '11' * 32,
            commitmentPosition: 7,
            blockHash: _cancelHashHex(noteHeight),
          ),
      ],
    );
  }
}

class _SingleBlockSyncSource implements ZcashSyncDataSource {
  const _SingleBlockSyncSource();

  @override
  Future<String?> getBlockHash(int height) async =>
      height == 11 ? _cancelHashHex(height) : null;

  @override
  Future<zcash.ZcashLightwalletdScanSource> getBlockRange(
    int start,
    int end,
  ) async => zcash.ZcashLightwalletdScanSource([
    for (var height = start; height <= end; height++)
      zcash.CompactBlock()
        ..height = Int64(height)
        ..hash = _cancelHashBytes(height)
        ..prevHash = _cancelHashBytes(height - 1),
  ]);

  @override
  Future<zcash.TreeState> getTreeState(int height) async => zcash.TreeState(
    hash: zcash.reverseTxidByteOrder(_cancelHashHex(height)),
    height: height,
    time: 1,
    ironwood: zcash.ShieldedTree(finalState: 'tree-$height'),
  );

  @override
  Future<int> getTipHeight() async => 11;
}

List<int> _cancelHashBytes(int height) {
  final bytes = List<int>.filled(32, 0);
  bytes[1] = height & 0xff;
  bytes[2] = (height >> 8) & 0xff;
  return bytes;
}

String _cancelHashHex(int height) => [
  for (final byte in _cancelHashBytes(height))
    byte.toRadixString(16).padLeft(2, '0'),
].join();

class _ImmediateSyncSession implements ZcashSyncSession {
  const _ImmediateSyncSession(this.outcome);

  final zcash.ZcashSyncOutcome outcome;

  @override
  Future<zcash.ZcashSyncOutcome> syncToTip({
    Future<void> Function()? onAdvanced,
  }) async => outcome;
}

class _ThrowingSyncSession implements ZcashSyncSession {
  const _ThrowingSyncSession(this.error);

  final Object error;

  @override
  Future<zcash.ZcashSyncOutcome> syncToTip({
    Future<void> Function()? onAdvanced,
  }) => Future.error(error);
}

class _MutableSyncSession implements ZcashReorgRecoverableSyncSession {
  _MutableSyncSession(this.chainHeight);

  int chainHeight;
  zcash.ZcashSyncReorged? _reorg;
  var resumeCalls = 0;

  void triggerReorg(zcash.ZcashSyncReorged outcome) => _reorg = outcome;

  @override
  Future<zcash.ZcashSyncOutcome> syncToTip({
    Future<void> Function()? onAdvanced,
  }) async {
    return _reorg ?? zcash.ZcashSyncCaughtUp(chainHeight: chainHeight);
  }

  @override
  Future<void> resumeFrom(zcash.ZcashReorgRecovery recovery) async {
    expect(recovery, same(_reorg?.recovery));
    resumeCalls++;
    _reorg = null;
  }
}

class _RepeatingShallowSyncSession implements ZcashReorgRecoverableSyncSession {
  var syncCalls = 0;
  var resumeCalls = 0;
  var forkTreeLoads = 0;

  static const recovery = zcash.ZcashReorgRecovery(
    forkHeight: 99,
    forkBlockHash:
        '0000000000000000000000000000000000000000000000000000000000000000',
    resumeHeight: 100,
    depth: 1,
  );

  @override
  Future<zcash.ZcashSyncOutcome> syncToTip({
    Future<void> Function()? onAdvanced,
  }) async {
    syncCalls++;
    return const zcash.ZcashSyncReorged(
      recovery: recovery,
      detection: zcash.ZcashChainReorgException(
        message: 'server keeps changing the shallow fork',
        height: 100,
        expectedPrevHash:
            '0000000000000000000000000000000000000000000000000000000000000000',
        servedPrevHash:
            '1111111111111111111111111111111111111111111111111111111111111111',
      ),
    );
  }

  @override
  Future<void> resumeFrom(zcash.ZcashReorgRecovery received) async {
    resumeCalls++;
    forkTreeLoads++;
    expect(received, same(recovery));
  }
}

zcash.ZcashScanResult _coverage(int start, int end) => zcash.ZcashScanResult(
  scannedBlocks: end - start + 1,
  discoveredNotes: 0,
  totalValue: 0,
  scannedHeightRange: zcash.CompactBlockScanRange(start: start, end: end),
  notes: const [],
);

String _replacementHash(int height) => switch (height) {
  150 => '22' * 32,
  151 => '33' * 32,
  152 => '44' * 32,
  _ => height.toRadixString(16).padLeft(64, '0'),
};

List<int> _hexBytes(String value) => [
  for (var index = 0; index < value.length; index += 2)
    int.parse(value.substring(index, index + 2), radix: 16),
];

zcash.TreeState _replacementTreeState(int height) => zcash.TreeState(
  hash: zcash.reverseTxidByteOrder(_replacementHash(height)),
  height: height,
  time: 1700000000 + height,
);

zcash.CompactBlock _replacementBlock(int height) => zcash.CompactBlock(
  height: Int64(height),
  hash: _hexBytes(_replacementHash(height)),
  prevHash: _hexBytes(_replacementHash(height - 1)),
  time: 1700000000 + height,
);

class _BackedRecoverySyncSession implements ZcashReorgRecoverableSyncSession {
  _BackedRecoverySyncSession(this.state) {
    sync = state.syncThrough(
      chainTip: () async => 152,
      fetchRange: (start, end) async => zcash.ZcashLightwalletdScanSource([
        for (var height = start; height <= end; height++)
          _replacementBlock(height),
      ]),
      fetchTreeState: (height) async => _replacementTreeState(height),
      scan: (envelope) async {
        final range = envelope.range!;
        return _coverage(range.start, range.end);
      },
      servedBlockHashAt: (height) async => _replacementHash(height),
      network: 'main',
    );
  }

  final zcash.ZcashWalletSyncState state;
  late final zcash.ZcashChainSync sync;
  var resumed = false;
  var resumeCalls = 0;
  var sawRolledBackStores = false;

  static const recovery = zcash.ZcashReorgRecovery(
    forkHeight: 150,
    forkBlockHash:
        '2222222222222222222222222222222222222222222222222222222222222222',
    resumeHeight: 151,
    depth: 2,
  );

  @override
  Future<zcash.ZcashSyncOutcome> syncToTip({
    Future<void> Function()? onAdvanced,
  }) {
    if (resumed) return sync.syncToTip();
    return Future.value(
      const zcash.ZcashSyncReorged(
        recovery: recovery,
        detection: zcash.ZcashChainReorgException(
          message: 'test replacement chain',
          height: 151,
          expectedPrevHash:
              '99999999999999999999999999999999'
              '99999999999999999999999999999999',
          servedPrevHash:
              '22222222222222222222222222222222'
              '22222222222222222222222222222222',
        ),
      ),
    );
  }

  @override
  Future<void> resumeFrom(zcash.ZcashReorgRecovery received) async {
    resumeCalls++;
    sawRolledBackStores =
        received.forkHeight == recovery.forkHeight &&
        state.sapling.coveredThrough == recovery.forkHeight &&
        state.orchard.coveredThrough == recovery.forkHeight &&
        state.ironwood.coveredThrough == recovery.forkHeight &&
        state.transparent.refreshedThroughHeight == recovery.forkHeight &&
        state.transparent.refreshedThroughBlockHash == recovery.forkBlockHash;
    if (!sawRolledBackStores) {
      throw StateError(
        'controller resumed before every wallet store rolled back',
      );
    }
    sync.resumeFrom(
      recovery: received,
      treeState: _replacementTreeState(received.forkHeight),
    );
    resumed = true;
  }
}
