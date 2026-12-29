import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/utilities/flutter_secure_storage_interface.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_pending_send_store.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_wallet_persistence.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_wallet_state.dart';
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

void main() {
  late Directory directory;
  late FakeSecureStorage secrets;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('zcash_state_test_');
    secrets = FakeSecureStorage();
  });

  tearDown(() async {
    await directory.delete(recursive: true);
  });

  zcash.ZcashWalletSyncState walletState({String fingerprint = 'account-a'}) =>
      zcash.ZcashWalletSyncState.atBirthday(
        nextHeight: 100,
        network: zcash.ZcashAddressNetwork.mainnet,
        accountFingerprint: fingerprint,
      );

  test(
    'one database keeps reservations intact across checkpoint reset',
    () async {
      final path = '${directory.path}/wallet.db';
      final store = ZcashEncryptedWalletStateStore(
        path: path,
        walletId: 'wallet-1',
        network: 'main',
        accountFingerprint: 'account-a',
        secureStorage: secrets,
      );
      final sends = ZcashEncryptedPendingSendStore(
        path: path,
        walletId: 'wallet-1',
        network: 'main',
        accountFingerprint: 'account-a',
        secureStorage: secrets,
      );
      final txid = '77' * 32;
      final held = '${'51' * 32}:1';
      await sends.updateMoves(
        (moves) => moves[txid] = ZcashMoveRecord(
          feeZatoshis: 15000,
          expiryHeight: 120,
          outpoints: {held},
          awaitingReply: true,
        ),
      );
      await store.save(
        ZcashPersistedWalletState(
          syncState: walletState(),
          observedChainHeight: 99,
        ),
      );
      expect((await store.load())!.observedChainHeight, 99);
      await store.reset();
      expect(await store.load(), isNull);
      final stillHeld = (await sends.loadMoves())[txid]!;
      expect(stillHeld.outpoints, {held});
      expect(stillHeld.awaitingReply, isTrue);
      expect(await secrets.keys, hasLength(1));
    },
  );

  test('encrypted state reopens at the persisted birthday', () async {
    final path = '${directory.path}/wallet.db';
    final store = ZcashEncryptedWalletStateStore(
      path: path,
      walletId: 'wallet-1',
      network: 'main',
      accountFingerprint: 'account-a',
      secureStorage: secrets,
    );
    await store.save(
      ZcashPersistedWalletState(
        syncState: walletState(),
        observedChainHeight: 99,
        transparentHistoryFrontiers: const {'t1fixture': 99},
      ),
    );

    final reopened = await store.load();

    expect(reopened, isNotNull);
    expect(reopened!.syncState.nextHeight, 100);
    expect(reopened.observedChainHeight, 99);
    expect(reopened.syncState.accountFingerprint, 'account-a');
    expect(reopened.transparentHistoryFrontiers, {'t1fixture': 99});
  });

  test(
    'persisted state contains no plaintext and rejects corruption',
    () async {
      final path = '${directory.path}/wallet.db';
      final store = ZcashEncryptedWalletStateStore(
        path: path,
        walletId: 'wallet-1',
        network: 'main',
        accountFingerprint: 'account-a-sensitive',
        secureStorage: secrets,
      );
      await store.save(
        ZcashPersistedWalletState(
          syncState: walletState(fingerprint: 'account-a-sensitive'),
          observedChainHeight: 99,
        ),
      );

      await store.close();
      final bytes = await File(path).readAsBytes();
      final encoded = latin1.decode(bytes);
      expect(encoded, isNot(contains('account-a-sensitive')));
      expect(encoded, isNot(contains('observed_chain_height')));
      expect(encoded, isNot(startsWith('SQLite format 3')));
      bytes[100] ^= 1;
      await File(path).writeAsBytes(bytes, flush: true);

      final reopened = ZcashEncryptedWalletStateStore(
        path: path,
        walletId: 'wallet-1',
        network: 'main',
        accountFingerprint: 'account-a-sensitive',
        secureStorage: secrets,
      );
      await expectLater(
        reopened.load(),
        throwsA(isA<ZcashStatePersistenceException>()),
      );
    },
  );

  test(
    'missing or changed keys revoke access without replacing data',
    () async {
      final path = '${directory.path}/wallet.db';
      final store = ZcashEncryptedWalletStateStore(
        path: path,
        walletId: 'wallet-1',
        network: 'main',
        accountFingerprint: 'account-a',
        secureStorage: secrets,
      );
      final state = ZcashPersistedWalletState(
        syncState: walletState(),
        observedChainHeight: 99,
      );
      await store.save(state);
      final keyName = zcashWalletDatabaseKey('wallet-1');
      final encoded = (await secrets.read(key: keyName))!;
      final before = await File(path).readAsBytes();
      await secrets.delete(key: keyName);
      final refused = throwsA(isA<ZcashStatePersistenceException>());
      await expectLater(store.save(state), refused);
      expect(await secrets.read(key: keyName), isNull);
      await secrets.write(
        key: keyName,
        value: base64Encode(List.filled(32, 5)),
      );
      await expectLater(store.load(), refused);
      expect(await File(path).readAsBytes(), before);
      await secrets.write(key: keyName, value: encoded);
      expect((await store.load())!.observedChainHeight, 99);
      await store.close();
      await expectLater(store.load(), refused);
    },
  );

  test(
    'closing a stale view again leaves the reopened wallet active',
    () async {
      ZcashEncryptedWalletStateStore open() => ZcashEncryptedWalletStateStore(
        path: '${directory.path}/wallet.db',
        walletId: 'wallet-1',
        network: 'main',
        accountFingerprint: 'account-a',
        secureStorage: secrets,
      );
      final stale = open();
      await stale.save(
        ZcashPersistedWalletState(
          syncState: walletState(),
          observedChainHeight: 99,
        ),
      );
      await stale.close();

      final live = open();
      addTearDown(live.close);
      late Future<void> closing;
      await live.updateDocument((checkpoint) {
        closing = stale.close();
        return checkpoint;
      });
      await closing;
      expect((await live.load())!.observedChainHeight, 99);
    },
  );

  test('an app lock revokes the database during a write and prevents '
      'reopening until unlock', () async {
    ZcashEncryptedWalletStateStore open() => ZcashEncryptedWalletStateStore(
      path: '${directory.path}/wallet.db',
      walletId: 'wallet-1',
      network: 'main',
      accountFingerprint: 'account-a',
      secureStorage: secrets,
    );
    final store = open();
    addTearDown(store.close);
    addTearDown(ZcashWalletDatabase.unlockApplication);
    await store.save(
      ZcashPersistedWalletState(
        syncState: walletState(),
        observedChainHeight: 99,
      ),
    );
    final refused = throwsA(isA<ZcashStatePersistenceException>());
    late Future<void> locking;
    await expectLater(
      store.updateDocument((_) {
        locking = ZcashWalletDatabase.lockApplication();
        return null;
      }),
      refused,
    );
    await locking;
    final interactions = secrets.interactions;
    await expectLater(store.invoke({'op': 'info'}), refused);
    await expectLater(open().load(), refused);
    expect(secrets.interactions, interactions);
    ZcashWalletDatabase.unlockApplication();

    // Native open takes an exclusive lease. This proves the old handle closed.
    final key = await secrets.read(key: zcashWalletDatabaseKey('wallet-1'));
    final result = await zcash.accessWalletDatabase({
      'op': 'open',
      'path': store.path,
      'wallet': store.walletId,
      'network': store.network,
      'fingerprint': store.accountFingerprint,
    }, base64Decode(key!));
    await zcash.accessWalletDatabase({
      'op': 'close',
      'handle': result['handle'],
    });
    expect((await store.load())!.observedChainHeight, 99);
  });

  test('a wallet whose key could not be kept, or was left without its '
      'database, is made again', () async {
    final keep = _LosingSecrets();
    ZcashEncryptedWalletStateStore open() => ZcashEncryptedWalletStateStore(
      path: '${directory.path}/zcash/wallet-1.db',
      walletId: 'wallet-1',
      network: 'main',
      accountFingerprint: 'account-a',
      secureStorage: keep,
    );
    ZcashPersistedWalletState state() => ZcashPersistedWalletState(
      syncState: walletState(),
      observedChainHeight: 99,
    );
    final first = open();
    addTearDown(first.close);
    keep.losing = true;
    await expectLater(
      first.save(state()),
      throwsA(isA<ZcashStatePersistenceException>()),
    );
    expect(await File(first.path).exists(), isFalse);
    keep.losing = false;
    await first.save(state());
    expect((await first.load())!.observedChainHeight, 99);
    await first.close();

    // As on iOS once the app was removed: the key is there, the file is not.
    final key = zcashWalletDatabaseKey('wallet-1');
    final old = await keep.read(key: key);
    for (final extension in ['', '-wal', '-shm']) {
      final file = File('${first.path}$extension');
      if (await file.exists()) await file.delete();
    }
    final again = open();
    addTearDown(again.close);
    expect(await again.load(), isNull);
    await again.save(state());
    expect((await again.load())!.observedChainHeight, 99);
    expect(await keep.read(key: key), isNot(old));
  });

  test(
    'a database whose making the app was stopped in is made again',
    () async {
      final stopping = _StoppingSecrets('${directory.path}/zcash/wallet-1.db');
      ZcashEncryptedWalletStateStore open(
        String root,
        FakeSecureStorage keep,
      ) => ZcashEncryptedWalletStateStore(
        path: '$root/zcash/wallet-1.db',
        walletId: 'wallet-1',
        network: 'main',
        accountFingerprint: 'account-a',
        secureStorage: keep,
      );
      ZcashPersistedWalletState state() => ZcashPersistedWalletState(
        syncState: walletState(),
        observedChainHeight: 99,
      );
      unawaited(open(directory.path, stopping).save(state()));
      await stopping.stopped.future.timeout(const Duration(seconds: 30));

      // What the device then holds: a file made whole, or cut short.
      for (final whole in [true, false]) {
        final root = await directory.createTemp();
        await Directory('${root.path}/zcash').create();
        await for (final file in Directory('${directory.path}/zcash').list()) {
          await (file as File).copy(
            '${root.path}/zcash/${file.uri.pathSegments.last}',
          );
        }
        final file = File('${root.path}/zcash/wallet-1.db');
        expect(await file.exists(), isTrue);
        if (!whole) {
          final bytes = await file.readAsBytes();
          await file.writeAsBytes(bytes.sublist(0, bytes.length ~/ 2));
        }
        final keep = FakeSecureStorage();
        for (final key in await stopping.keys) {
          await keep.write(
            key: key,
            value: await stopping.read(key: key),
          );
        }
        final store = open(root.path, keep);
        addTearDown(store.close);
        await store.save(state());
        await store.close();
        final reopened = open(root.path, keep);
        addTearDown(reopened.close);
        expect((await reopened.load())!.observedChainHeight, 99);
      }
    },
  );

  test('reset keeps the encrypted database and key', () async {
    final path = '${directory.path}/wallet.db';
    final store = ZcashEncryptedWalletStateStore(
      path: path,
      walletId: 'wallet-1',
      network: 'main',
      accountFingerprint: 'account-a',
      secureStorage: secrets,
    );
    await store.save(
      ZcashPersistedWalletState(
        syncState: walletState(),
        observedChainHeight: 99,
      ),
    );
    final keyBefore = await secrets.read(
      key: zcashWalletDatabaseKey('wallet-1'),
    );

    await store.reset();

    expect(await File(path).exists(), isTrue);
    expect(
      await secrets.read(key: zcashWalletDatabaseKey('wallet-1')),
      keyBefore,
    );
    expect(await store.load(), isNull);
  });

  test('refuses symlink state paths and foreign account contexts', () async {
    final target = File('${directory.path}/target');
    await target.writeAsString('do not overwrite');
    final linkedPath = '${directory.path}/wallet.db';
    await Link(linkedPath).create(target.path);
    final linkedStore = ZcashEncryptedWalletStateStore(
      path: linkedPath,
      walletId: 'wallet-1',
      network: 'main',
      accountFingerprint: 'account-a',
      secureStorage: secrets,
    );
    await expectLater(
      linkedStore.save(
        ZcashPersistedWalletState(
          syncState: walletState(),
          observedChainHeight: 99,
        ),
      ),
      throwsA(isA<ZcashStatePersistenceException>()),
    );
    expect(await target.readAsString(), 'do not overwrite');

    await Link(linkedPath).delete();
    final correctStore = ZcashEncryptedWalletStateStore(
      path: linkedPath,
      walletId: 'wallet-1',
      network: 'main',
      accountFingerprint: 'account-a',
      secureStorage: secrets,
    );
    await correctStore.save(
      ZcashPersistedWalletState(
        syncState: walletState(),
        observedChainHeight: 99,
      ),
    );
    final foreignStore = ZcashEncryptedWalletStateStore(
      path: linkedPath,
      walletId: 'wallet-1',
      network: 'main',
      accountFingerprint: 'account-b',
      secureStorage: secrets,
    );
    await expectLater(
      foreignStore.load(),
      throwsA(isA<ZcashStatePersistenceException>()),
    );
  });

  test('refuses state for a foreign consensus network', () async {
    final store = ZcashEncryptedWalletStateStore(
      path: '${directory.path}/wallet.db',
      walletId: 'wallet-1',
      network: 'main',
      accountFingerprint: 'account-a',
      secureStorage: secrets,
    );
    final foreign = zcash.ZcashWalletSyncState.atBirthday(
      nextHeight: 100,
      network: zcash.ZcashAddressNetwork.testnet,
      accountFingerprint: 'account-a',
    );

    await expectLater(
      store.save(
        ZcashPersistedWalletState(syncState: foreign, observedChainHeight: 99),
      ),
      throwsA(isA<ZcashStatePersistenceException>()),
    );
  });

  test('a checkpoint cannot inject witnesses or notes into WalletDb', () async {
    final state = walletState();
    const scan = zcash.ZcashScanResult(
      scannedBlocks: 1,
      discoveredNotes: 1,
      totalValue: 123,
      scannedHeightRange: zcash.CompactBlockScanRange(start: 99, end: 99),
      notes: [
        zcash.ZcashScannedNote(
          height: 99,
          tx:
              '0123456789abcdef0123456789abcdef'
              '0123456789abcdef0123456789abcdef',
          output: 0,
          value: 123,
          pool: 'sapling',
          nullifier:
              '11111111111111111111111111111111'
              '11111111111111111111111111111111',
          recipient: 'secret-sapling-recipient',
          rseed: 'aabb1122334455667788',
          witness: 'ccdd1122334455667788',
        ),
      ],
    );
    state.sapling.apply(scan, accountFingerprint: 'account-a');
    state.orchard.apply(scan, accountFingerprint: 'account-a');
    state.ironwood.apply(scan, accountFingerprint: 'account-a');
    final path = '${directory.path}/wallet.db';
    final store = ZcashEncryptedWalletStateStore(
      path: path,
      walletId: 'wallet-1',
      network: 'main',
      accountFingerprint: 'account-a',
      secureStorage: secrets,
    );

    await store.save(
      ZcashPersistedWalletState(syncState: state, observedChainHeight: 99),
    );
    final reopened = await store.load();
    final encrypted = latin1.decode(await File(path).readAsBytes());

    expect(reopened?.syncState.balance().spendableZatoshis, 0);
    expect(reopened?.syncState.sapling.notes, isEmpty);
    final checkpoint = await store.readDocument();
    expect(checkpoint, isNot(contains('sync_state')));
    expect(checkpoint, isNot(contains('block_times')));
    expect(encrypted, isNot(contains('secret-sapling-recipient')));
    expect(encrypted, isNot(contains('aabb1122334455667788')));
    expect(encrypted, isNot(contains('ccdd1122334455667788')));
  });
}

/// A secure storage that drops what is written while [losing] is set.
/// Stops, as an app that is killed does, before it stores a key for a
/// database that is on the device already.
final class _StoppingSecrets extends FakeSecureStorage {
  _StoppingSecrets(this.database);

  final String database;
  final stopped = Completer<void>();

  @override
  Future<void> write({
    required String key,
    required String? value,
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (await File(database).exists()) {
      stopped.complete();
      return Completer<void>().future;
    }
    await super.write(key: key, value: value);
  }
}

final class _LosingSecrets extends FakeSecureStorage {
  bool losing = false;

  @override
  Future<void> write({
    required String key,
    required String? value,
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (!losing) await super.write(key: key, value: value);
  }
}
