import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:convert/convert.dart' show hex;
import 'package:fixnum/fixnum.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/transaction.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/v2/transaction_v2.dart';
import 'package:stackwallet/utilities/flutter_secure_storage_interface.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_account_session.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_wallet_persistence.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_wallet_state.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_wallet_state_controller.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_transparent_receiver_discovery.dart';
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

import 'support/zcash_transparent_fixture.dart';

void main() {
  test(
    'the wallet database and its checkpoint advance together on scan',
    () async {
      final directory = await Directory.systemTemp.createTemp('zcash_scan_db_');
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
      ZcashEncryptedWalletStateStore open() => ZcashEncryptedWalletStateStore(
        path: '${directory.path}/wallet.db',
        walletId: 'wallet',
        network: 'main',
        accountFingerprint: account.fingerprint,
        secureStorage: secrets,
      );
      final store = open();
      final keyName = zcashWalletDatabaseKey('wallet');
      final progress = <int>[];
      final source = _Chain(419201);
      final controller = await ZcashWalletStateController.open(
        store: store,
        accountFingerprint: account.fingerprint,
        network: 'main',
        birthdayHeight: 419200,
        saplingActivationHeight: 419200,
        loadBirthdayTreeState: source.getTreeState,
        ufvk: account.ufvk,
        source: source,
        rangeSize: 1,
        onProgress: (scannedThrough, _) {
          progress.add(scannedThrough);
          // Lock just as the second block is about to commit.
          if (progress.length == 2) unawaited(secrets.delete(key: keyName));
        },
      );
      final key = (await secrets.read(key: keyName))!;
      await expectLater(
        controller.refresh(),
        throwsA(isA<ZcashStatePersistenceException>()),
      );
      await secrets.write(key: keyName, value: key);
      expect((await store.load())!.syncState.nextHeight, 419201);
      expect((await store.invoke({'op': 'info'}))['scanned'], 419200);
      await controller.refresh();
      expect(progress, [419200, 419201, 419201]);
      controller.close();
      await store.close();
      final reopened = open();
      expect((await reopened.load())!.syncState.nextHeight, 419202);
      await reopened.close();
      final verified = await zcash.accessWalletDatabase({
        'op': 'open',
        'path': store.path,
        'wallet': 'wallet',
        'network': 'main',
        'fingerprint': account.fingerprint,
      }, base64Decode(key));
      addTearDown(() async {
        await zcash.accessWalletDatabase({
          'op': 'close',
          'handle': verified['handle'],
        });
      });
      expect(verified['birthday'], 419200);
      expect(verified['scanned'], 419201);
      final balances = await zcash.accessWalletDatabase({
        'op': 'balances',
        'handle': verified['handle'],
      });
      for (final pool in ['transparent', 'sapling', 'orchard', 'ironwood']) {
        expect(balances[pool], {'total': 0, 'spendable': 0}, reason: pool);
      }
    },
  );

  test(
    'a mined self-payment can precede transparent discovery on reopen',
    () async {
      final directory = await Directory.systemTemp.createTemp('zcash_partial_');
      addTearDown(() => directory.delete(recursive: true));
      const network = zcash.ZcashNetwork.mainnet;
      final seed = zcash
          .nativeMnemonicToSeed(
            'abandon abandon abandon abandon abandon abandon abandon abandon '
            'abandon abandon abandon about',
          )
          .seedHex;
      final account = zcash.deriveNativeAccountMetadata(
        seedHex: seed,
        network: network,
      );
      final keys = zcash.deriveNativeViewingKeys(
        seedHex: seed,
        network: network,
      );
      final secrets = FakeSecureStorage();
      ZcashEncryptedWalletStateStore open() => ZcashEncryptedWalletStateStore(
        path: '${directory.path}/wallet.db',
        walletId: 'wallet',
        network: 'main',
        accountFingerprint: account.fingerprint,
        secureStorage: secrets,
      );
      const height = 2000000;
      final chain = _Chain(height);
      final store = open();
      final controller = await ZcashWalletStateController.open(
        store: store,
        source: chain,
        ufvk: account.ufvk,
        network: 'main',
        accountFingerprint: account.fingerprint,
        birthdayHeight: height,
        loadBirthdayTreeState: chain.getTreeState,
      );
      await controller.refresh();
      final state = (await store.load())!;
      final transparent = state.syncState.transparent;
      transparent.registerAccountReceivers(account: account, viewingKeys: keys);
      transparent.refreshedThroughHeight = height - 1;
      transparent.refreshedThroughBlockHash = chain.hash(height - 1);
      // Reproduce a nonfinal batch. WalletDb knows a mined output to us,
      // but the transparent refresh still covers only the preceding block.
      final tx = transparentTransfer({
        transparent.addresses.single: 50000,
      }, blockHash: chain.hash(height));
      await store.save(
        state,
        command: {
          'op': 'write',
          'transparent_transactions': [
            {
              'height': height,
              'block_hash': tx.blockHash,
              'txid': tx.summary.txid,
              'hex': tx.rawTransactionHex,
            },
          ],
        },
      );
      await store.close();

      final reopened = open();
      addTearDown(reopened.close);
      expect((await reopened.readWalletView())!['outputs'], hasLength(1));
      final partial = (await reopened.load())!;
      final prior = partial.syncState.transparent;
      expect(prior.outputs, isEmpty);
      expect(prior.refreshedThroughHeight, height - 1);
      prior.applyRefresh(
        zcash.ZcashTransparentRefresh(
          network: prior.network,
          accountFingerprint: account.fingerprint,
          queriedAddresses: prior.addresses,
          chainHeight: height,
          chainTipHash: tx.blockHash,
          canonicalBlockHashes: {
            height: tx.blockHash,
            height - 1: chain.hash(height - 1),
          },
          unspentOutputs: transparentOutputs(tx),
          observedSpends: const [],
        ),
      );
      await reopened.save(partial);
      final caughtUp = (await reopened.load())!.syncState.transparent;
      expect(caughtUp.outputs.single.valueZatoshis, 50000);
    },
  );

  group('a restore height later than a transparent coin', () {
    const height = 2000000;
    const network = zcash.ZcashNetwork.mainnet;
    late Directory directory;
    late ZcashEncryptedWalletStateStore store;
    late zcash.ZcashAccountMetadata account;
    late zcash.ZcashViewingKeys keys;
    late String address;
    final chain = _Chain(height);

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('zcash_birthday_');
      final seed = zcash
          .nativeMnemonicToSeed(
            'abandon abandon abandon abandon abandon abandon abandon abandon '
            'abandon abandon abandon about',
          )
          .seedHex;
      account = zcash.deriveNativeAccountMetadata(
        seedHex: seed,
        network: network,
      );
      keys = zcash.deriveNativeViewingKeys(seedHex: seed, network: network);
      address = keys.transparent.defaultExternalAddress!;
      store = ZcashEncryptedWalletStateStore(
        path: '${directory.path}/wallet.db',
        walletId: 'wallet',
        network: 'main',
        accountFingerprint: account.fingerprint,
        secureStorage: FakeSecureStorage(),
      );
    });
    tearDown(() async {
      await store.close();
      await directory.delete(recursive: true);
    });

    /// One sync in which the node reports [unspent] and the history of the
    /// wallet's address from its birthday on is [history].
    Future<void> sync({
      List<zcash.ZcashTransparentOutputObservation> unspent = const [],
      List<ZcashAuthenticatedTransparentTransaction> history = const [],
    }) async {
      final discovery = ZcashTransparentReceiverDiscovery(
        network: network,
        viewingKeys: keys,
        gapLimit: 2,
        hardChildLimit: 12,
      );
      final controller = await ZcashWalletStateController.open(
        store: store,
        source: chain,
        ufvk: account.ufvk,
        network: 'main',
        accountFingerprint: account.fingerprint,
        birthdayHeight: height,
        loadBirthdayTreeState: chain.getTreeState,
        accountMetadata: account,
        viewingKeys: keys,
        transparentDiscovery: discovery,
        additionalTransparentReceivers: discovery.initialReceivers().where(
          (r) => r.address != address,
        ),
        transparentActivity: (addresses, _, _) async =>
            history.isNotEmpty && addresses.contains(address)
            ? ZcashTransparentActivityResult(
                activeAddresses: {address},
                transactions: history,
              )
            : ZcashTransparentActivityResult.empty,
        refreshTransparent: (state, _) async => zcash.ZcashTransparentRefresh(
          network: state.network,
          accountFingerprint: state.accountFingerprint,
          queriedAddresses: state.addresses,
          chainHeight: height,
          chainTipHash: chain.hash(height),
          canonicalBlockHashes: {
            for (final output in unspent) output.minedHeight: output.blockHash,
            height: chain.hash(height),
          },
          unspentOutputs: unspent,
          observedSpends: const [],
        ),
      );
      await controller.refresh();
    }

    test('a load that a scan runs into reads the wallet again', () async {
      await sync();
      final state = (await store.load())!;
      final scanned = _ScannedStore(
        path: store.path,
        walletId: store.walletId,
        network: store.network,
        accountFingerprint: store.accountFingerprint,
        secureStorage: store.secureStorage,
      )..afterView = () => store.save(state);
      addTearDown(scanned.close);
      expect(
        (await scanned.load())!.observedChainHeight,
        state.observedChainHeight,
      );
      expect(scanned.views, greaterThan(1));
    });

    test('leaves out a coin mined before it', () async {
      await sync(
        unspent: transparentOutputs(
          transparentTransfer({address: 50000}, height: height - 10),
        ),
      );
      expect((await store.load())!.syncState.transparent.outputs, isEmpty);
      expect((await store.readWalletView())!['outputs'], isEmpty);
    });

    test('leaves out a later spend of such a coin', () async {
      final spend = transparentTransfer(
        {null: 40000},
        tag: 7,
        blockHash: chain.hash(height),
      );
      final deposit = transparentTransfer({
        address: 50000,
      }, blockHash: chain.hash(height));
      await sync(
        history: [spend, deposit],
        unspent: transparentOutputs(deposit),
      );
      expect((await store.readWalletView())!['outputs'], hasLength(1));
    });

    test('keeps a coin the history shows, whatever height the node gives '
        'it', () async {
      final deposit = transparentTransfer({
        address: 50000,
      }, blockHash: chain.hash(height));
      final output = transparentOutputs(deposit).single;
      await expectLater(
        sync(
          history: [deposit],
          unspent: [
            zcash.ZcashTransparentOutputObservation(
              address: output.address,
              protocolTxid: output.protocolTxid,
              outputIndex: output.outputIndex,
              scriptHex: output.scriptHex,
              valueZatoshis: output.valueZatoshis,
              minedHeight: height - 10,
              blockHash: '55' * 32,
              blockTime: output.blockTime,
              isCoinbase: false,
            ),
          ],
        ),
        throwsStateError,
      );
    });
  });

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
          ufvk: account.ufvk,
          source: _Chain(150),
          requireOpen: () {
            if (closed) throw StateError('closed');
          },
        );

    await expectLater(open(), throwsStateError);
    expect(File('${directory.path}/wallet.state').existsSync(), isFalse);
    expect(directory.listSync(), isEmpty);
  });

  group('encrypted scan', () {
    late ZcashEncryptedWalletStateStore store;
    late zcash.ZcashAccountMetadata account;
    late zcash.ZcashViewingKeys viewingKeys;
    late ZcashTransparentReceiverDiscovery discovery;
    late _Chain chain;
    late Directory directory;
    // The coins the node has for the wallet's addresses.
    late List<zcash.ZcashTransparentOutputObservation> unspent;

    setUp(() async {
      unspent = [];
      directory = await Directory.systemTemp.createTemp('zcash_controller_');
      final seed = zcash.nativeMnemonicToSeed(
        'abandon abandon abandon abandon abandon abandon abandon abandon '
        'abandon abandon abandon about',
      );
      account = zcash.deriveNativeAccountMetadata(
        seedHex: seed.seedHex,
        network: zcash.ZcashNetwork.regtest,
      );
      viewingKeys = zcash.deriveNativeViewingKeys(
        seedHex: seed.seedHex,
        network: zcash.ZcashNetwork.regtest,
      );
      discovery = ZcashTransparentReceiverDiscovery(
        network: zcash.ZcashNetwork.regtest,
        viewingKeys: viewingKeys,
        gapLimit: 2,
        hardChildLimit: 12,
      );
      chain = _Chain(150);
      store = ZcashEncryptedWalletStateStore(
        path: '${directory.path}/wallet.db',
        walletId: 'wallet',
        network: 'regtest',
        accountFingerprint: account.fingerprint,
        secureStorage: FakeSecureStorage(),
      );
    });
    tearDown(() async {
      await store.close();
      await directory.delete(recursive: true);
    });

    Future<ZcashWalletStateController> open({
      int Function()? transparentTip,
      String Function(int)? tipHash,
      ZcashTransparentActivityCallback? activity,
      int birthday = 100,
      int? activation,
      int rangeSize = 100,
      List<zcash.ZcashTransparentReceiver>? receivers,
      void Function(int, int)? onProgress,
    }) => ZcashWalletStateController.open(
      store: store,
      source: chain,
      ufvk: account.ufvk,
      network: 'regtest',
      accountFingerprint: account.fingerprint,
      birthdayHeight: birthday,
      saplingActivationHeight: activation,
      loadBirthdayTreeState: chain.getTreeState,
      rangeSize: rangeSize,
      onProgress: onProgress,
      accountMetadata: transparentTip == null ? null : account,
      viewingKeys: transparentTip == null ? null : viewingKeys,
      transparentDiscovery: activity == null ? null : discovery,
      transparentActivity: activity,
      additionalTransparentReceivers:
          receivers ??
          (activity == null
              ? const []
              : discovery.initialReceivers().where(
                  (r) =>
                      r.address !=
                      viewingKeys.transparent.defaultExternalAddress,
                )),
      refreshTransparent: transparentTip == null
          ? null
          : (state, _) async {
              final height = transparentTip();
              final hash = tipHash?.call(height) ?? chain.hash(height);
              return zcash.ZcashTransparentRefresh(
                network: state.network,
                accountFingerprint: state.accountFingerprint,
                queriedAddresses: state.addresses,
                chainHeight: height,
                chainTipHash: hash,
                canonicalBlockHashes: {
                  for (final output in unspent)
                    output.minedHeight: output.blockHash,
                  height: hash,
                  if (state.refreshedThroughHeight case final h?
                      when h <= height)
                    h: chain.hash(h),
                },
                unspentOutputs: [
                  for (final output in unspent)
                    if (state.addresses.contains(output.address)) output,
                ],
                observedSpends: const [],
              );
            },
    );

    test('scans each range once, reopens and asks for no old blocks', () async {
      final first = await open(rangeSize: 20);
      expect((await first.refresh()).chainHeight, 150);
      expect(chain.ranges, [(100, 119), (120, 139), (140, 150)]);
      expect((await store.readDocument())!.keys, isNot(contains('sync_state')));
      first.close();
      final next = await open();
      chain.ranges.clear();
      chain.trees.clear();
      await next.refresh();
      expect(chain.ranges, isEmpty);
      expect(chain.trees, isEmpty);
      chain.chainHeight = 151;
      await next.refresh();
      expect(chain.ranges, [(151, 151)]);
      // The tree state the scan starts from.
      expect(chain.trees, [150]);
    });

    for (final named in [true, false]) {
      test('scans blocks again that the node replaced at the same height, '
          'whose tip has ${named ? 'a' : 'no'} hash', () async {
        final controller = await open();
        await controller.refresh();
        chain
          ..ranges.clear()
          ..namesTipHash = named;
        await controller.refresh();
        expect(chain.ranges, isEmpty);
        expect(chain.hashRequests, named ? 0 : 1);
        // One that is behind on another chain does not take the wallet back.
        chain
          ..fork = 140
          ..chainHeight = 149;
        await controller.refresh();
        expect(chain.ranges, isEmpty);
        chain.chainHeight = 150;
        expect((await controller.refresh()).chainHeight, 150);
        expect(chain.ranges, [(141, 150)]);
        expect(await store.blockHash(150), chain.hash(150));
      });
    }

    test('advances each complete range and shares a pending refresh', () async {
      final controller = await open(rangeSize: 20);
      chain.pauseAt = 120;
      final pending = controller.refresh();
      await chain.paused.future;
      expect(identical(controller.refresh(), pending), isTrue);
      chain.release.complete();
      await pending;
      expect(chain.ranges, [(100, 119), (120, 139), (140, 150)]);
    });

    test('closing mid-range prevents a later checkpoint write', () async {
      final controller = await open();
      chain.pauseAt = 100;
      final pending = controller.refresh();
      await chain.paused.future;
      controller.close();
      // The wait ends with it, and not with the answer of the node.
      await expectLater(pending, throwsStateError);
      chain.release.complete();
      await pumpEventQueue();
      expect((await store.load())!.syncState.nextHeight, 100);
      await expectLater(controller.refresh(), throwsStateError);
    });

    test('a stale controller cannot overwrite a newer revision', () async {
      final a = await open();
      final b = await open();
      await a.refresh();
      await expectLater(
        b.refresh(),
        throwsA(isA<ZcashStatePersistenceException>()),
      );
      expect((await b.refresh()).chainHeight, 150);
    });

    test(
      'activation starts from empty trees without a pre-activation request',
      () async {
        chain.chainHeight = 3;
        final controller = await open(birthday: 1, activation: 1);
        await controller.refresh();
        expect(chain.trees, isEmpty);
        // The first block names the one before it.
        expect(chain.ranges, [(1, 1), (1, 3)]);
        expect((await store.load())!.syncState.orchard.coveredThrough, 3);
      },
    );

    test(
      'a pre-birthday reorg waits for the replacement tree before rewinding',
      () async {
        final controller = await open();
        await controller.refresh();
        chain
          ..chainHeight = 151
          ..fork = 98
          ..rejectTreeAt = 99;
        await expectLater(controller.refresh(), throwsStateError);
        expect((await store.load())!.syncState.nextHeight, 151);
        chain.rejectTreeAt = null;
        await controller.refresh();
        expect(chain.ranges.last, (100, 151));
        expect((await store.load())!.syncState.priorBlockHash, chain.hash(151));
      },
    );

    test('a reorg deeper than a batch goes back to the fork', () async {
      final controller = await open();
      chain.chainHeight = 700;
      await controller.refresh();
      chain
        ..fork = 312
        ..chainHeight = 705;
      chain.ranges.clear();
      await controller.refresh();
      expect(chain.ranges.take(2), [(701, 705), (313, 412)]);
      expect(chain.hashRequests, lessThan(25));
      for (final height in [99, 312, 313, 500, 705]) {
        expect(await store.blockHash(height), chain.hash(height));
      }
      expect((await store.load())!.syncState.orchard.coveredFrom, 100);
      chain.ranges.clear();
      await controller.refresh();
      expect(chain.ranges, isEmpty);
    });

    test('blocks and trees of two chains are not stored', () async {
      final controller = await open(rangeSize: 20);
      chain.chainHeight = 119;
      await controller.refresh();
      final before = (await store.load())!.syncState;
      // The blocks change chain within the range that the node sends.
      chain
        ..chainHeight = 139
        ..tornAt = 130;
      await expectLater(
        controller.refresh(),
        throwsA(isA<ZcashRecoveryLimitException>()),
      );
      // Those below are of the wallet's chain, and a second attempt read them.
      expect((await store.load())!.syncState.nextHeight, 130);
      expect(await store.blockHash(129), chain.hash(129));
      chain
        ..tornAt = null
        ..foreignTreeAt = 129;
      await expectLater(controller.refresh(), throwsA(anything));
      expect((await store.load())!.syncState.nextHeight, 130);
      chain.foreignTreeAt = null;
      await controller.refresh();
      expect(await store.blockHash(119), before.priorBlockHash);
      expect((await store.load())!.syncState.nextHeight, 140);
    });

    test('a scan that was stopped goes on after a restart', () async {
      final secrets = store.secureStorage;
      late final ZcashWalletStateController controller;
      controller = await open(
        rangeSize: 20,
        onProgress: (through, _) {
          if (through == 139) controller.close();
        },
      );
      await expectLater(controller.refresh(), throwsStateError);
      await store.close();
      store = ZcashEncryptedWalletStateStore(
        path: store.path,
        walletId: 'wallet',
        network: 'regtest',
        accountFingerprint: account.fingerprint,
        secureStorage: secrets,
      );
      expect((await store.load())!.syncState.nextHeight, 120);
      chain.ranges.clear();
      await (await open(rangeSize: 20)).refresh();
      expect(chain.ranges, [(120, 139), (140, 150)]);
    });

    test('progress only rises and ends at the tip', () async {
      final reports = <double>[];
      var forked = false;
      final controller = await open(
        rangeSize: 20,
        onProgress: (through, tip) {
          reports.add((through - 99) / (tip - 99));
          if (through == 299 && !forked) {
            forked = true;
            chain
              ..fork = 250
              ..chainHeight = 420;
          }
        },
      );
      chain.chainHeight = 400;
      await controller.refresh();
      expect(forked, isTrue);
      expect(reports, [...reports]..sort());
      expect(reports.toSet(), hasLength(reports.length));
      expect(reports.last, 1);
      expect(await store.blockHash(420), chain.hash(420));
    });

    test('a rescan starts at the birthday, on a changed chain too', () async {
      for (final fork in [null, 98]) {
        final controller = await open();
        await controller.refresh();
        controller.close();
        chain.fork = fork;
        await store.reset();
        expect(await store.load(), isNull);
        chain.ranges.clear();
        final again = await open();
        expect((await store.load())!.syncState.nextHeight, 100);
        await again.refresh();
        again.close();
        expect(chain.ranges.first, (100, 150));
        for (final height in [99, 100, 150]) {
          expect(await store.blockHash(height), chain.hash(height));
        }
      }
    });

    test('a birthday at the tip waits for the first block', () async {
      final controller = await open(birthday: 151);
      expect((await controller.refresh()).chainHeight, 150);
      expect(chain.ranges, isEmpty);
      chain.chainHeight = 151;
      expect((await controller.refresh()).chainHeight, 151);
      expect(chain.ranges, [(151, 151)]);
      expect((await store.load())!.syncState.orchard.coveredFrom, 151);
    });

    test('a wallet at activation waits for its first block', () async {
      chain.chainHeight = 98;
      final controller = await open(activation: 100);
      expect((await controller.refresh()).chainHeight, 99);
      expect(await store.birthday(), isNull);
      controller.close();
      chain.chainHeight = 101;
      await (await open(activation: 100)).refresh();
      expect(chain.trees, isEmpty);
      expect((await store.load())!.syncState.nextHeight, 102);
      // No tree state from before activation is asked for in a reorg either.
      chain
        ..fork = 98
        ..chainHeight = 102;
      await (await open(activation: 100)).refresh();
      expect(chain.trees.where((height) => height < 100), isEmpty);
      expect(await store.blockHash(99), chain.hash(99));
      expect(await store.blockHash(102), chain.hash(102));
    });

    test('a rewind that is cut short reads the addresses again', () async {
      final activity = <(int, int)>[];
      Future<ZcashWalletStateController> reopen() => open(
        transparentTip: () => chain.chainHeight,
        rangeSize: 20,
        activity: (addresses, start, end) async {
          activity.add((start, end));
          return ZcashTransparentActivityResult.empty;
        },
      );
      final controller = await reopen();
      await controller.refresh();
      chain
        ..fork = 119
        ..chainHeight = 151
        ..rejectTreeAt = 139;
      await expectLater(controller.refresh(), throwsStateError);
      controller.close();
      final stopped = (await store.load())!;
      expect(stopped.syncState.nextHeight, 140);
      expect(stopped.syncState.transparent.refreshedThroughHeight, 119);
      expect(
        stopped.syncState.transparent.refreshedThroughBlockHash,
        chain.hash(119),
      );
      expect(stopped.transparentHistoryFrontiers.values, everyElement(119));
      chain.rejectTreeAt = null;
      activity.clear();
      await (await reopen()).refresh();
      expect(activity, [(120, 151)]);
    });

    test('an inconsistent node cannot trigger unlimited rescans', () async {
      final controller = await open();
      await controller.refresh();
      chain
        ..chainHeight = 151
        ..mismatch = true;
      await expectLater(
        controller.refresh(),
        throwsA(isA<ZcashRecoveryLimitException>()),
      );
      expect(chain.ranges.length, 4);
    });

    test('a repeatedly replaced birthday is reloaded only once', () async {
      final controller = await open();
      await controller.refresh();
      chain
        ..chainHeight = 151
        ..mismatch = true
        ..noCommonAncestor = true;
      await expectLater(
        controller.refresh(),
        throwsA(isA<ZcashRecoveryLimitException>()),
      );
      expect(chain.trees.where((h) => h == 99), hasLength(2));
    });

    test(
      'transparent discovery rewinds the matching frontier on a fork',
      () async {
        final ranges = <(int, int)>[];
        Future<ZcashWalletStateController> reopen() => open(
          transparentTip: () => chain.chainHeight,
          activity: (addresses, start, end) async {
            ranges.add((start, end));
            return ZcashTransparentActivityResult.empty;
          },
        );
        final controller = await reopen();
        await controller.refresh();
        await controller.refresh();
        chain.chainHeight = 152;
        await controller.refresh();
        final reopened = await reopen();
        await reopened.refresh();
        chain
          ..fork = 150
          ..chainHeight = 153;
        await reopened.refresh();
        expect(ranges, [(100, 150), (151, 152), (151, 153)]);
        expect((await store.load())!.syncState.priorBlockHash, chain.hash(153));
      },
    );

    test('backfills newly discovered receivers on both branches', () async {
      final requests = <(int, int)>[];
      final active = discovery
          .initialReceivers()
          .where((r) => r.childIndex == 1)
          .map((r) => r.address)
          .toSet();
      // A receipt is what makes an address a used one.
      final receipt = transparentTransfer(
        {for (final address in active) address: 1000},
        height: 151,
        blockHash: chain.hash(151),
        network: zcash.ZcashNetwork.regtest,
      );
      final controller = await open(
        transparentTip: () => chain.chainHeight,
        activity: (addresses, start, end) async {
          requests.add((start, end));
          return ZcashTransparentActivityResult(
            activeAddresses: start == 151 ? active : {},
            transactions: [if (start == 151) receipt],
          );
        },
      );
      await controller.refresh();
      chain.chainHeight = 151;
      unspent = transparentOutputs(receipt);
      await controller.refresh();
      expect(requests, [(100, 150), (151, 151), (100, 151)]);
      expect(
        (await store.load())!.syncState.transparent.receivers,
        hasLength(8),
      );
    });

    // The database watches 20 receivers ahead, as the wallet does. With a gap
    // of 2 it knows the later receiver before the wallet does.
    for (final (gap, next, last) in [(20, 10, 25), (2, 1, 3)]) {
      test('a transaction read again for a new receiver brings no spent coin '
          'back, with a gap of $gap', () async {
        discovery = ZcashTransparentReceiverDiscovery(
          network: zcash.ZcashNetwork.regtest,
          viewingKeys: viewingKeys,
          gapLimit: gap,
        );
        final external = discovery.deriveRange(
          zcash.ZcashTransparentReceiverScope.external,
          0,
          last + 1,
        );
        ZcashAuthenticatedTransparentTransaction mined(
          int height,
          Map<String?, int> outputs, {
          String? prevout,
        }) {
          final tx = transparentTransfer(
            outputs,
            prevout: prevout,
            tag: height - 150,
            network: zcash.ZcashNetwork.regtest,
          );
          return ZcashAuthenticatedTransparentTransaction(
            summary: tx.summary,
            height: height,
            blockHash: chain.hash(height),
            blockTime: 1700000000 + height,
            rawTransactionHex: tx.rawTransactionHex,
          );
        }

        // It pays the first receiver, and one that is not watched yet.
        final both = mined(151, {
          external[0].address: 50000,
          external[last].address: 60000,
        });
        final spend = mined(152, {null: 40000}, prevout: both.summary.txid);
        final receipt = mined(153, {external[next].address: 70000});
        final histories = {
          external[0].address: [both, spend],
          external[next].address: [receipt],
          external[last].address: [both],
        };
        final controller = await open(
          transparentTip: () => chain.chainHeight,
          activity: (addresses, start, end) async {
            final found = {
              for (final address in addresses)
                address: [
                  for (final tx
                      in histories[address] ??
                          const <ZcashAuthenticatedTransparentTransaction>[])
                    if (tx.height >= start && tx.height <= end) tx,
                ],
            };
            return ZcashTransparentActivityResult(
              activeAddresses: {
                for (final entry in found.entries)
                  if (entry.value.isNotEmpty) entry.key,
              },
              transactions: [
                ...{for (final transactions in found.values) ...transactions},
              ],
            );
          },
        );
        Future<List<int>> coins() async {
          await controller.refresh();
          final state = (await store.load())!.syncState.transparent;
          return [for (final coin in state.unspentOutputs) coin.valueZatoshis];
        }

        final [first, later] = transparentOutputs(both);
        chain.chainHeight = 151;
        unspent = [first, later];
        expect(await coins(), [50000]);
        chain.chainHeight = 152;
        unspent = [later];
        expect(await coins(), isEmpty);
        // This receipt makes the wallet watch the later receiver.
        chain.chainHeight = 153;
        unspent = [later, ...transparentOutputs(receipt)];
        expect(await coins(), [60000, 70000]);
        chain.chainHeight = 154;
        expect(await coins(), [60000, 70000]);
      });
    }

    test('records the unified address transparent child index', () async {
      final address = await zcash.deriveAddress(
        seedHex: zcash
            .nativeMnemonicToSeed(
              'abandon abandon abandon abandon abandon abandon abandon abandon '
              'abandon abandon abandon about',
            )
            .seedHex,
        network: zcash.ZcashNetwork.regtest,
      );
      final controller = await open(
        transparentTip: () => chain.chainHeight,
        receivers: [
          zcash.ZcashTransparentReceiver(
            address: address.transparentAddress!,
            scope: zcash.ZcashTransparentReceiverScope.external,
            childIndex: address.nextValidIndex,
          ),
        ],
      );
      await controller.refresh();
      final receivers = (await store.load())!.syncState.transparent.receivers;
      expect(
        receivers
            .singleWhere((r) => r.address == address.transparentAddress)
            .childIndex,
        address.nextValidIndex,
      );
    });

    test(
      'a transparent answer for another hash cannot advance discovery',
      () async {
        final ranges = <(int, int)>[];
        var wrong = true;
        var attempts = 0;
        final controller = await open(
          transparentTip: () {
            attempts++;
            return chain.chainHeight;
          },
          tipHash: (h) => wrong ? 'ff' * 32 : chain.hash(h),
          activity: (addresses, start, end) async {
            ranges.add((start, end));
            return ZcashTransparentActivityResult.empty;
          },
        );
        await controller.refresh();
        expect(attempts, ZcashWalletStateController.maximumTipRounds);
        expect((await store.load())!.transparentHistoryFrontiers, isEmpty);
        wrong = false;
        await controller.refresh();
        expect(ranges, [(100, 150), (100, 150)]);
        expect(
          (await store.load())!.transparentHistoryFrontiers.values,
          everyElement(150),
        );
      },
    );

    test(
      'a new block between passes reads only that block on the next pass',
      () async {
        final ranges = <(int, int)>[];
        final controller = await open(
          transparentTip: () => chain.chainHeight = 151,
          activity: (addresses, start, end) async {
            ranges.add((start, end));
            return ZcashTransparentActivityResult.empty;
          },
        );
        expect((await controller.refresh()).chainHeight, 151);
        expect(ranges, [(100, 150), (151, 151)]);
        expect(chain.ranges, [(100, 150), (151, 151)]);
      },
    );

    test(
      'rejects transparent observations far ahead of a moving tip',
      () async {
        var lag = false;
        final controller = await open(
          transparentTip: () =>
              lag ? chain.chainHeight + 4 : ++chain.chainHeight,
        );
        expect((await controller.refresh()).chainHeight, 153);
        lag = true;
        await expectLater(controller.refresh(), throwsStateError);
      },
    );

    test('a node slightly behind waits but a large lag fails', () async {
      var attempts = 0;
      var lag = 0;
      final controller = await open(
        transparentTip: () {
          attempts++;
          return chain.chainHeight - lag;
        },
      );
      chain.chainHeight = 98;
      expect((await controller.refresh()).chainHeight, 99);
      expect(attempts, 0);
      chain.chainHeight = 90;
      await expectLater(
        controller.refresh(),
        throwsA(isA<ZcashNodeBehindException>()),
      );
      chain.chainHeight = 150;
      lag = 1;
      expect((await controller.refresh()).chainHeight, 150);
      expect(attempts, ZcashWalletStateController.maximumTipRounds);
      lag = 8;
      await expectLater(
        controller.refresh(),
        throwsA(isA<ZcashNodeBehindException>()),
      );
    });
  });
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
      nextHeight: 100,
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
      nextHeight: 100,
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

final class _Chain implements ZcashSyncDataSource {
  _Chain(this.chainHeight);

  int chainHeight;
  int? fork;
  int? pauseAt;
  int? rejectTreeAt;
  int? tornAt;
  int? foreignTreeAt;
  int hashRequests = 0;
  bool mismatch = false;
  bool noCommonAncestor = false;
  bool namesTipHash = true;
  final paused = Completer<void>();
  final release = Completer<void>();
  final trees = <int>[];
  final ranges = <(int, int)>[];

  String hash(int h) => (h + (fork != null && h > fork! ? 1000000 : 0))
      .toRadixString(16)
      .padLeft(64, '0');

  @override
  Future<String?> getBlockHash(int height) async {
    hashRequests++;
    return height <= chainHeight && !noCommonAncestor ? hash(height) : null;
  }

  @override
  Future<zcash.ZcashLightwalletdScanSource> getBlockRange(
    int start,
    int end,
  ) async {
    ranges.add((start, end));
    if (start == pauseAt) {
      paused.complete();
      await release.future;
    }
    return zcash.ZcashLightwalletdScanSource([
      for (var h = start; h <= end; h++)
        zcash.CompactBlock()
          ..height = Int64(h)
          ..time = 1700000000 + h
          ..hash = hex.decode(hash(h))
          ..prevHash = hex.decode(
            (h == start && mismatch) || h == tornAt ? 'fe' * 32 : hash(h - 1),
          )
          ..ensureChainMetadata(),
    ]);
  }

  @override
  Future<zcash.TreeState> getTreeState(int height) async {
    trees.add(height);
    if (height == rejectTreeAt) throw StateError('missing tree');
    return zcash.TreeState(
      hash: height == foreignTreeAt
          ? 'fe' * 32
          : zcash.reverseTxidByteOrder(hash(height)),
      height: height,
      time: 1,
    );
  }

  @override
  Future<({int height, String hash})> getTip() async =>
      (height: chainHeight, hash: namesTipHash ? hash(chainHeight) : '');
}

/// A store that a scan writes to once, right after its view was read.
final class _ScannedStore extends ZcashEncryptedWalletStateStore {
  _ScannedStore({
    required super.path,
    required super.walletId,
    required super.network,
    required super.accountFingerprint,
    required super.secureStorage,
  });

  Future<void> Function()? afterView;
  int views = 0;

  @override
  Future<DatabaseDocument?> readWalletView() async {
    final view = await super.readWalletView();
    views++;
    final write = afterView;
    afterView = null;
    await write?.call();
    return view;
  }
}
