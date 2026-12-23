import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/transaction.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/v2/transaction_v2.dart';
import 'package:stackwallet/utilities/flutter_secure_storage_interface.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_account_session.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_wallet_persistence.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_wallet_state.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_wallet_state_controller.dart';
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

import 'support/zcash_blocks.dart';

void main() {
  test(
    'a scan that loses access to the database goes on where it stopped',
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
      final source = _Chain(419202);
      final controller = await ZcashWalletStateController.open(
        store: store,
        accountFingerprint: account.fingerprint,
        network: 'main',
        birthdayHeight: 419201,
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
      expect((await store.load())!.syncState.nextHeight, 419202);
      expect((await store.invoke({'op': 'info'}))['scanned'], 419201);
      await controller.refresh();
      expect(progress, [419201, 419202, 419202]);
      controller.close();
      await store.close();
      final reopened = open();
      expect((await reopened.load())!.syncState.nextHeight, 419203);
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
      expect(verified['birthday'], 419201);
      expect(verified['scanned'], 419202);
      final balances = await zcash.accessWalletDatabase({
        'op': 'balances',
        'handle': verified['handle'],
      });
      for (final pool in ['transparent', 'sapling', 'orchard', 'ironwood']) {
        expect(balances[pool], {'total': 0, 'spendable': 0}, reason: pool);
      }
    },
  );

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
    late String seed;
    late _Chain chain;
    late Directory directory;

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('zcash_controller_');
      seed = zcash
          .nativeMnemonicToSeed(
            'abandon abandon abandon abandon abandon abandon abandon abandon '
            'abandon abandon abandon about',
          )
          .seedHex;
      account = zcash.deriveNativeAccountMetadata(
        seedHex: seed,
        network: zcash.ZcashNetwork.regtest,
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
      int birthday = 100,
      int? activation,
      int rangeSize = 100,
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
    );

    test('finds in the blocks what pays the transparent address the wallet '
        'shows, and what spends it', () async {
      final shown = await zcash.deriveAddress(
        seedHex: seed,
        network: zcash.ZcashNetwork.regtest,
      );
      final deposit = compactTx([
        (shown.transparentAddress!, 50000),
        (null, 7000),
        (shown.transparentAddress!, 60000),
      ]);
      final reward = compactTx([(shown.transparentAddress!, 625000000)]);
      chain.mined[120] = [deposit];
      chain.coinbases[121] = reward;
      final controller = await open();
      expect((await controller.refresh()).transparentCoins, {
        '${txidOf(deposit)}:0': 50000,
        '${txidOf(deposit)}:2': 60000,
        '${txidOf(reward)}:0': 625000000,
      });
      final coins = (await store.load())!.syncState.transparent;
      expect(
        {for (final coin in coins) coin.outpoint: coin.status},
        {
          '${txidOf(deposit)}:0': zcash.ZcashTransparentCoinStatus.spendable,
          '${txidOf(deposit)}:2': zcash.ZcashTransparentCoinStatus.spendable,
          '${txidOf(reward)}:0': zcash.ZcashTransparentCoinStatus.immature,
        },
      );
      expect(coins.map((coin) => coin.address).toSet(), {
        shown.transparentAddress,
      });
      expect(coins.map((coin) => (coin.height, coin.blockTime)).toSet(), {
        (120, 1700000120),
        (121, 1700000121),
      });

      final spend = compactTx([(null, 40000)], spends: [(deposit, 0)]);
      chain
        ..mined[151] = [spend]
        ..chainHeight = 151;
      final snapshot = await controller.refresh();
      expect(snapshot.transparentCoins, {
        '${txidOf(deposit)}:2': 60000,
        '${txidOf(reward)}:0': 625000000,
      });
      expect(
        {
          for (final entry in snapshot.history.entries)
            entry.txid: (entry.receivedZatoshis, entry.spentZatoshis),
        },
        {
          txidOf(deposit): (110000, 0),
          txidOf(reward): (625000000, 0),
          txidOf(spend): (0, 50000),
        },
      );
    });

    for (final tip in [150, 152]) {
      test(
        'a coin that a reorganisation up to block $tip takes away is gone',
        () async {
          final address = zcash
              .deriveNativeViewingKeys(
                seedHex: seed,
                network: zcash.ZcashNetwork.regtest,
              )
              .transparent
              .defaultExternalAddress!;
          final early = compactTx([(address, 50000)]);
          final late = compactTx([(address, 60000)]);
          chain.mined[120] = [early];
          chain.mined[149] = [late];
          final controller = await open();
          expect((await controller.refresh()).transparentCoins, hasLength(2));
          chain
            ..fork = 140
            ..mined.remove(149)
            ..chainHeight = tip;
          final snapshot = await controller.refresh();
          expect(snapshot.transparentCoins, {'${txidOf(early)}:0': 50000});
          expect(snapshot.history.entries.single.txid, txidOf(early));
        },
      );
    }

    test('scans again when an address comes into view that an older block '
        'pays', () async {
      Future<zcash.CompactTx> pay(List<int> indexes) async => compactTx([
        for (final index in indexes)
          (
            await zcash.deriveTransparentAddress(
              seedHex: seed,
              network: zcash.ZcashNetwork.regtest,
              childIndex: index,
            ),
            50000 + index,
          ),
      ]);
      // The wallet watches the 200 addresses after the last used one, and none
      // past 200 unused ones. So 10 brings 205 into view, on the next scan 215
      // and 411 too, and then 417 and 617.
      final first = await pay([0, 205]);
      final spend = compactTx([(null, 50205)], spends: [(first, 1)]);
      chain
        ..mined[101] = [first]
        ..mined[102] = [spend]
        ..mined[141] = [
          await pay([3, 411]),
        ]
        ..mined[161] = [
          await pay([215]),
        ]
        ..mined[181] = [
          await pay([4, 617]),
        ]
        ..mined[201] = [
          await pay([417]),
        ]
        ..mined[221] = [
          await pay([10]),
        ]
        ..chainHeight = 239;
      final progress = <int>[];
      final controller = await open(
        rangeSize: 20,
        onProgress: (through, _) => progress.add(through),
      );
      final snapshot = await controller.refresh();
      expect(
        {for (final value in snapshot.transparentCoins.values) value - 50000},
        {0, 3, 411, 215, 4, 617, 417, 10},
      );
      final spent = snapshot.history.entries.singleWhere(
        (entry) => entry.txid == txidOf(spend),
      );
      expect(spent.spentZatoshis, 50205);
      final ends = [
        for (var scan = 0; scan < 4; scan++)
          for (var end = 119; end <= 239; end += 20) end,
      ];
      expect([for (final (_, end) in chain.ranges) end], ends);
      expect(progress, ends);
    });

    test('a load that a scan runs into reads the wallet again', () async {
      await (await open()).refresh();
      final scanned = _ScannedStore(
        path: store.path,
        walletId: store.walletId,
        network: store.network,
        accountFingerprint: store.accountFingerprint,
        secureStorage: store.secureStorage,
      );
      addTearDown(scanned.close);
      chain.chainHeight = 151;
      scanned.afterView = () async => (await open()).refresh();
      expect((await scanned.load())!.observedChainHeight, 151);
      expect(scanned.views, greaterThan(1));
    });

    test('scans each range once, reopens and asks for no old blocks', () async {
      final first = await open(rangeSize: 20);
      expect((await first.refresh()).chainHeight, 150);
      expect(chain.ranges, [(100, 119), (120, 139), (140, 150)]);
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

    test('two controllers of a wallet scan no block twice', () async {
      final a = await open();
      final b = await open();
      expect(b.syncedHeight, isNull);
      await a.refresh();
      expect(a.syncedHeight, 150);
      expect((await b.refresh()).chainHeight, 150);
      expect(b.syncedHeight, 150);
      expect(chain.ranges, [(100, 150)]);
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

    test('a rescan starts at the birthday, on a changed chain too', () async {
      for (final fork in [null, 98]) {
        final controller = await open();
        await controller.refresh();
        controller.close();
        chain.fork = fork;
        await store.reset();
        expect((await store.load())!.observedChainHeight, 99);
        chain.ranges.clear();
        final again = await open();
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
      expect(await store.load(), isNull);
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

    test('a node slightly behind waits but a large lag fails', () async {
      final controller = await open();
      for (final scanned in [99, 150]) {
        chain.chainHeight = scanned;
        expect((await controller.refresh()).chainHeight, scanned);
        chain.chainHeight = scanned - 3;
        expect((await controller.refresh()).chainHeight, scanned);
        chain.chainHeight = scanned - 4;
        await expectLater(
          controller.refresh(),
          throwsA(isA<ZcashNodeBehindException>()),
        );
        expect((await store.load())!.observedChainHeight, scanned);
      }
      // Nor does the wallet end lower because it has to scan again.
      await store.invoke({'op': 'rewind', 'height': null});
      await expectLater(
        controller.refresh(),
        throwsA(isA<ZcashNodeBehindException>()),
      );
      chain.chainHeight = 150;
      expect((await controller.refresh()).chainHeight, 150);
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

  /// The transactions that a block holds next to its coinbase.
  final mined = <int, List<zcash.CompactTx>>{};
  final coinbases = <int, zcash.CompactTx>{};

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
        compactBlock(
          h,
          hash(h),
          previous: (h == start && mismatch) || h == tornAt
              ? 'fe' * 32
              : hash(h - 1),
          coinbase: coinbases[h],
          transactions: mined[h] ?? const [],
        ),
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
  Future<DatabaseDocument?> readOperation(String op) async {
    final view = await super.readOperation(op);
    if (op != 'view') return view;
    views++;
    final write = afterView;
    afterView = null;
    await write?.call();
    return view;
  }
}
