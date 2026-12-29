import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_orchard_migration.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_pending_send_store.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_wallet_persistence.dart';

import 'support/xelis_test_fakes.dart';

void main() {
  test('pending reservations are encrypted and account-bound', () async {
    final directory = await Directory.systemTemp.createTemp(
      'zcash_pending_store_',
    );
    addTearDown(() => directory.delete(recursive: true));
    final secrets = MemorySecrets();
    final path = '${directory.path}/wallet.db';
    final store = ZcashEncryptedPendingSendStore(
      path: path,
      walletId: 'wallet-id',
      network: 'main',
      accountFingerprint: 'account-a',
      secureStorage: secrets,
    );

    await store.updateMoves((_) {});

    expect(await store.loadSends(), isEmpty);
    final envelope = latin1.decode(await File(path).readAsBytes());
    expect(envelope, isNot(contains('account-a')));
    expect(envelope, isNot(contains('pending_send_version')));

    final foreign = ZcashEncryptedPendingSendStore(
      path: path,
      walletId: 'wallet-id',
      network: 'main',
      accountFingerprint: 'account-b',
      secureStorage: secrets,
    );
    await expectLater(
      foreign.loadSends(),
      throwsA(
        isA<ZcashStatePersistenceException>().having(
          (error) => error.message,
          'message',
          // Says what failed and nothing about the content.
          'Zcash wallet database is unavailable',
        ),
      ),
    );
  });

  test(
    'concurrent access waits for the database key to be installed',
    () async {
      final directory = await Directory.systemTemp.createTemp('zcash_open_');
      addTearDown(() => directory.delete(recursive: true));
      final secrets = _PausedKeyWrite();
      final store = ZcashEncryptedPendingSendStore(
        path: '${directory.path}/wallet.db',
        walletId: 'wallet-id',
        network: 'main',
        accountFingerprint: 'account-a',
        secureStorage: secrets,
      );
      addTearDown(store.close);
      final saving = store.updateMoves((_) {});
      await secrets.writing.future;
      final reading = store.loadSends();
      await Future.any([
        secrets.concurrentRead.future,
        Future<void>.delayed(const Duration(milliseconds: 100)),
      ]);
      secrets.release.complete();
      await Future.wait([saving, reading]);
      expect(secrets.concurrentRead.isCompleted, isFalse);
    },
  );

  test('deletion during key installation prevents a late save', () async {
    final root = await Directory.systemTemp.createTemp('zcash_delete_');
    addTearDown(() => root.delete(recursive: true));
    final secrets = _PausedKeyWrite();
    const walletId = 'wallet-id';
    final path = zcashWalletPersistencePath(
      applicationRoot: root,
      walletId: walletId,
    );
    final store = ZcashEncryptedPendingSendStore(
      path: path,
      walletId: walletId,
      network: 'main',
      accountFingerprint: 'account-a',
      secureStorage: secrets,
    );
    final refused = throwsA(isA<ZcashStatePersistenceException>());
    final saving = expectLater(store.updateMoves((_) {}), refused);
    await secrets.writing.future;
    final deleting = deleteZcashWalletPersistence(
      applicationRoot: root,
      walletId: walletId,
      secureStorage: secrets,
    );
    secrets.release.complete();
    await Future.wait([saving, deleting]);

    await expectLater(store.updateMoves((_) {}), refused);
    expect(await File(path).exists(), isFalse);
    expect(await secrets.read(key: zcashWalletDatabaseKey(walletId)), isNull);
  });

  test('a load during a save leaves the save intact', () async {
    final directory = await Directory.systemTemp.createTemp(
      'zcash_pending_store_',
    );
    addTearDown(() => directory.delete(recursive: true));
    final secrets = MemorySecrets();
    // A refresh and a send each hold their own store for the wallet's file.
    ZcashEncryptedPendingSendStore store() => ZcashEncryptedPendingSendStore(
      path: '${directory.path}/wallet.db',
      walletId: 'wallet-id',
      network: 'main',
      accountFingerprint: 'account-a',
      secureStorage: secrets,
    );
    await store().updateMoves((_) {});

    // Every reader must see the last committed reservation set.
    await Future.wait([
      for (var i = 0; i < 20; i++) ...[
        store().updateMoves((_) {}),
        store().loadSends(),
      ],
    ]);

    expect(await store().loadSends(), isEmpty);
  });

  test(
    'a malformed move preserves every reservation and blocks updates',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'zcash_pending_store_',
      );
      addTearDown(() => directory.delete(recursive: true));
      final secrets = MemorySecrets();
      final path = '${directory.path}/wallet.db';
      final store = ZcashEncryptedPendingSendStore(
        path: path,
        walletId: 'wallet-id',
        network: 'main',
        accountFingerprint: 'account-a',
        secureStorage: secrets,
      );
      final outpoint = '${'51' * 32}:1';
      await store.updateMoves(
        (moves) => moves['77' * 32] = ZcashMoveRecord(
          feeZatoshis: 15000,
          expiryHeight: 83,
          outpoints: {outpoint},
        ),
      );

      // A record that does not read, as a broken build could leave one.
      await _rewritePayload(
        path,
        secrets,
        (payload) => (payload['moves']! as Map)['88' * 32] = {'fee': 'all'},
      );

      final before = await File(path).readAsBytes();
      final unreadable = throwsA(isA<ZcashStatePersistenceException>());
      await expectLater(store.loadMoves(), unreadable);
      await expectLater(store.loadSends(), unreadable);
      await expectLater(store.updateMoves((_) {}), unreadable);
      await expectLater(
        store.updateMoves((moves) => moves.clear()),
        unreadable,
      );
      expect(await File(path).readAsBytes(), before);
    },
  );

  test('an unanswered move requires its original pool and coin list', () {
    final move = ZcashMoveRecord(
      feeZatoshis: 15000,
      expiryHeight: 83,
      awaitingReply: true,
      outpoints: {'${'51' * 32}:1'},
    ).toJson();
    for (final broken in [
      {...move}..remove('awaiting'),
      {...move}..remove('pool'),
      {...move, 'pool': 'other'},
      {...move}..remove('outpoints'),
      {...move, 'outpoints': <String>[]},
      {
        ...move,
        'outpoints': ['invalid'],
      },
      {
        ...move,
        'outpoints': ['${'51' * 32}:4294967296'],
      },
      {
        ...move,
        'outpoints': ['${'51' * 32}:01'],
      },
    ]) {
      expect(() => ZcashMoveRecord.fromJson(broken), throwsFormatException);
    }
  });

  test(
    'a save that cannot read the key leaves the moves as they were',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'zcash_pending_store_',
      );
      addTearDown(() => directory.delete(recursive: true));
      final secrets = _KeyMissingOnce();
      final store = ZcashEncryptedPendingSendStore(
        path: '${directory.path}/wallet.db',
        walletId: 'wallet-id',
        network: 'main',
        accountFingerprint: 'account-a',
        secureStorage: secrets,
      );
      await store.updateMoves(
        (moves) => moves['77' * 32] = const ZcashMoveRecord(
          feeZatoshis: 15000,
          expiryHeight: 83,
        ),
      );

      // The key can disappear while loading the existing file or when
      // encrypting the update. Neither may replace the key or ciphertext.
      final before = await File(store.path).readAsBytes();
      for (final read in [1, 2]) {
        secrets.missingReads = read;
        await expectLater(
          store.updateMoves((_) {}),
          throwsA(isA<ZcashStatePersistenceException>()),
        );
        expect(await File(store.path).readAsBytes(), before);
        expect((await store.loadMoves()).keys, ['77' * 32]);
      }
    },
  );

  test('transparent moves are kept with the pending sends, and saving one '
      'keeps the other', () async {
    final directory = await Directory.systemTemp.createTemp(
      'zcash_pending_store_',
    );
    addTearDown(() => directory.delete(recursive: true));
    final secrets = MemorySecrets();
    final path = '${directory.path}/wallet.db';
    ZcashEncryptedPendingSendStore store() => ZcashEncryptedPendingSendStore(
      path: path,
      walletId: 'wallet-id',
      network: 'main',
      accountFingerprint: 'account-a',
      secureStorage: secrets,
    );
    final outpoint = '${'51' * 32}:1';

    // Nothing was saved yet.
    expect(await store().loadMoves(), isEmpty);
    await store().updateMoves(
      (moves) => moves['77' * 32] = ZcashMoveRecord(
        feeZatoshis: 15000,
        expiryHeight: 83,
        movedZatoshis: 235000,
        outpoints: {outpoint},
        awaitingReply: true,
      ),
    );
    expect(await store().loadSends(), isEmpty);
    expect(
      latin1.decode(await File(path).readAsBytes()),
      isNot(contains('51' * 32)),
    );

    // A write that changes nothing keeps the moves.
    await store().updateMoves((_) {});
    var moves = await store().loadMoves();
    expect(moves.keys, ['77' * 32]);
    expect(moves.values.single.feeZatoshis, 15000);
    expect(moves.values.single.expiryHeight, 83);
    expect(moves.values.single.movedZatoshis, 235000);
    expect(moves.values.single.pool, 'transparent');
    expect(moves.values.single.outpoints, {outpoint});
    // WalletDb owns the bytes. Only the unanswered status belongs here.
    expect(moves.values.single.awaitingReply, isTrue);
    expect(moves.values.single.toJson(), isNot(contains('tx')));
    await store().updateMoves(
      (moves) => moves['77' * 32] = moves['77' * 32]!.answered,
    );
    moves = await store().loadMoves();
    expect(moves.values.single.awaitingReply, isFalse);
    expect(moves.values.single.outpoints, {outpoint});
    expect(moves.values.single.movedZatoshis, 235000);

    // Updates that start together each see what the other stored.
    await Future.wait([
      for (final txid in ['88' * 32, '99' * 32])
        store().updateMoves(
          (moves) => moves[txid] = const ZcashMoveRecord(
            feeZatoshis: 20000,
            expiryHeight: 90,
          ),
        ),
    ]);
    await store().updateMoves((moves) => moves.remove('77' * 32));
    moves = await store().loadMoves();
    expect(moves.keys.toSet(), {'88' * 32, '99' * 32});
    expect(moves.values.map((move) => move.outpoints), everyElement(isEmpty));
  });

  group('the migration of Orchard funds', () {
    late Directory directory;
    late MemorySecrets secrets;
    late String path;
    ZcashEncryptedPendingSendStore store() => ZcashEncryptedPendingSendStore(
      path: path,
      walletId: 'wallet-id',
      network: 'main',
      accountFingerprint: 'account-a',
      secureStorage: secrets,
    );

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('zcash_pending_store_');
      secrets = MemorySecrets();
      path = '${directory.path}/wallet.db';
    });
    tearDown(() => directory.delete(recursive: true));

    ZcashMigrationRecord migration({bool stopped = false}) =>
        ZcashMigrationRecord(
          steps: [
            ZcashMigrationStep(
              kind: ZcashMigrationStepKind.preparation,
              broadcastHeight: 3500000,
              expiryHeight: 3594240,
              signedUntil: 3594240,
              feeZatoshis: 80000,
              state: ZcashMigrationStepState.sent,
              txid: 'ab' * 32,
              transactionHex: '0a0b',
              spends: ['61' * 32],
            ),
            const ZcashMigrationStep(
              kind: ZcashMigrationStepKind.transfer,
              broadcastHeight: 3500100,
              expiryHeight: 3594240,
              denominationZatoshis: 200000000,
              feeZatoshis: 15000,
            ),
          ],
          plannedAtHeight: 3499990,
          residualZatoshis: 99905000,
          shiftedBlocks: 120,
          stopped: stopped,
        );

    test('is kept encrypted, and read back as it was saved', () async {
      // Nothing was saved yet.
      expect(await store().loadOrchardMigration(), isNull);
      await store().saveOrchardMigration(migration());
      expect(
        latin1.decode(await File(path).readAsBytes()),
        isNot(contains('61' * 32)),
      );
      expect(await store().loadSends(), isEmpty);
      expect(await store().loadMoves(), isEmpty);
      final kept = (await store().loadOrchardMigration())!;
      expect(kept.toJson(), migration().toJson());
      expect(kept.steps.first.spends, ['61' * 32]);
      expect(kept.steps.first.state, ZcashMigrationStepState.sent);
      expect(kept.shiftedBlocks, 120);
      await store().saveOrchardMigration(migration(stopped: true));
      expect((await store().loadOrchardMigration())!.stopped, isTrue);
    });

    test('a save of the moves keeps it, its save keeps them, and '
        'clearing it removes only it', () async {
      await store().saveOrchardMigration(migration());
      // An update of the moves, as a broadcast of the migration makes, keeps
      // it.
      await store().updateMoves(
        (moves) => moves['ab' * 32] = ZcashMoveRecord(
          feeZatoshis: 80000,
          expiryHeight: 3594240,
          pool: 'orchard',
          orchardNote: '62' * 32,
          awaitingReply: true,
        ),
      );
      expect(
        (await store().loadOrchardMigration())!.toJson(),
        migration().toJson(),
      );
      final move = (await store().loadMoves())['ab' * 32]!;
      expect(move.pool, 'orchard');
      expect(move.orchardNote, '62' * 32);
      expect(move.movedZatoshis, 0);

      // Saving it keeps the moves.
      await store().saveOrchardMigration(migration(stopped: true));
      expect((await store().loadMoves()).keys, ['ab' * 32]);
      expect(await store().loadSends(), isEmpty);

      await store().saveOrchardMigration(null);
      expect(await store().loadOrchardMigration(), isNull);
      expect((await store().loadMoves()).keys, ['ab' * 32]);
      await _rewritePayload(
        path,
        secrets,
        (payload) => expect(payload.containsKey('orchard_migration'), isFalse),
      );
    });

    test('a move and the migration are saved in one write, which keeps the '
        'pending sends and the other moves', () async {
      await store().updateMoves(
        (moves) => moves['77' * 32] = const ZcashMoveRecord(
          feeZatoshis: 15000,
          expiryHeight: 83,
        ),
      );
      await store().saveOrchardMigration(migration());
      await store().updateMovesWithOrchardMigration(
        (moves) => moves['ab' * 32] = const ZcashMoveRecord(
          feeZatoshis: 80000,
          expiryHeight: 3594240,
          pool: 'orchard',
          awaitingReply: true,
        ),
        migration(stopped: true),
      );
      expect((await store().loadMoves()).keys, ['77' * 32, 'ab' * 32]);
      expect((await store().loadOrchardMigration())!.stopped, isTrue);
      expect(await store().loadSends(), isEmpty);

      await store().updateMovesWithOrchardMigration(
        (moves) => moves.remove('ab' * 32),
        null,
      );
      expect((await store().loadMoves()).keys, ['77' * 32]);
      expect(await store().loadOrchardMigration(), isNull);
    });

    test('a save that cannot read the key keeps it', () async {
      final secrets = _KeyMissingOnce();
      final store = ZcashEncryptedPendingSendStore(
        path: path,
        walletId: 'wallet-id',
        network: 'main',
        accountFingerprint: 'account-a',
        secureStorage: secrets,
      );
      await store.saveOrchardMigration(migration());

      secrets.missingReads = 1;
      await expectLater(
        store.updateMoves((_) {}),
        throwsA(isA<ZcashStatePersistenceException>()),
      );
      expect(
        (await store.loadOrchardMigration())!.toJson(),
        migration().toJson(),
      );
    });

    test(
      'one that does not read is reported, and costs nothing else',
      () async {
        await store().updateMoves(
          (moves) => moves['77' * 32] = const ZcashMoveRecord(
            feeZatoshis: 15000,
            expiryHeight: 83,
          ),
        );
        await store().saveOrchardMigration(migration());
        await _rewritePayload(
          path,
          secrets,
          (payload) => payload['orchard_migration'] = {'steps': 'all'},
        );

        await expectLater(
          store().loadOrchardMigration(),
          throwsA(
            isA<ZcashStatePersistenceException>().having(
              (error) => error.message,
              'message',
              'pending-send state holds a malformed Orchard migration',
            ),
          ),
        );
        // The sends and the moves read as before.
        expect(await store().loadSends(), isEmpty);
        expect((await store().loadMoves()).keys, ['77' * 32]);
        // An unreadable plan may still hold an unanswered transfer.
        final refused = throwsA(isA<ZcashStatePersistenceException>());
        await expectLater(store().saveOrchardMigration(migration()), refused);
        await expectLater(store().saveOrchardMigration(null), refused);
        await expectLater(
          store().updateMovesWithOrchardMigration(
            (moves) => moves.clear(),
            migration(),
          ),
          refused,
        );
        expect((await store().loadMoves()).keys, ['77' * 32]);
        await expectLater(store().loadOrchardMigration(), refused);
      },
    );
  });
}

/// Model a malformed document written by a prior buggy build.
Future<void> _rewritePayload(
  String path,
  MemorySecrets secrets,
  void Function(Map<String, Object?> payload) change,
) async {
  final store = ZcashEncryptedPendingSendStore(
    path: path,
    walletId: 'wallet-id',
    network: 'main',
    accountFingerprint: 'account-a',
    secureStorage: secrets,
  );
  await store.updateDocument((payload) {
    change(payload!);
    return payload;
  });
}

/// Simulates one failed key read at the given one-based index.
class _KeyMissingOnce extends MemorySecrets {
  int missingReads = 0;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #read && --missingReads == 0) {
      return Future<String?>.value(null);
    }
    return super.noSuchMethod(invocation);
  }
}

class _PausedKeyWrite extends MemorySecrets {
  final writing = Completer<void>();
  final release = Completer<void>();
  final concurrentRead = Completer<void>();

  @override
  dynamic noSuchMethod(Invocation invocation) {
    // The key of 32 bytes, which follows the mark of an unfinished database.
    if (invocation.memberName == #write &&
        (invocation.namedArguments[#value] as String).length == 44) {
      writing.complete();
      return release.future.then<void>((_) => super.noSuchMethod(invocation));
    }
    if (invocation.memberName == #read &&
        writing.isCompleted &&
        !release.isCompleted) {
      concurrentRead.complete();
    }
    return super.noSuchMethod(invocation);
  }
}
