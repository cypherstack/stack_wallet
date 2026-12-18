import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_orchard_migration.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_pending_send_store.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_wallet_persistence.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_wallet_state.dart';
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

import 'support/xelis_test_fakes.dart';

void main() {
  test('a file that does not load is set aside, and the next save starts '
      'an empty one', () async {
    final directory = await Directory.systemTemp.createTemp(
      'zcash_pending_store_',
    );
    addTearDown(() => directory.delete(recursive: true));
    final path = '${directory.path}/wallet.pending';
    final store = ZcashEncryptedPendingSendStore(
      path: path,
      walletId: 'wallet-id',
      network: 'main',
      accountFingerprint: 'account-a',
      secureStorage: MemorySecrets(),
    );

    // There is no file, and then one that loads.
    expect(await store.setAsideUnreadable(), isFalse);
    await store.save(zcash.IronwoodPendingSendState());
    expect(await store.setAsideUnreadable(), isFalse);
    expect(File(store.unreadablePath).existsSync(), isFalse);

    const corrupt = '{"version": 1, "ciphertext": "AAAA"}';
    await File(path).writeAsString(corrupt);
    await expectLater(
      store.load(),
      throwsA(isA<ZcashStatePersistenceException>()),
    );
    expect(await store.setAsideUnreadable(), isTrue);
    // Kept as it was, under another name.
    expect(await File(store.unreadablePath).readAsString(), corrupt);
    expect((await store.load()).records, isEmpty);
    await store.save(zcash.IronwoodPendingSendState());
    expect((await store.load()).records, isEmpty);
  });

  test('pending reservations are encrypted and account-bound', () async {
    final directory = await Directory.systemTemp.createTemp(
      'zcash_pending_store_',
    );
    addTearDown(() => directory.delete(recursive: true));
    final secrets = MemorySecrets();
    final path = '${directory.path}/wallet.pending';
    final store = ZcashEncryptedPendingSendStore(
      path: path,
      walletId: 'wallet-id',
      network: 'main',
      accountFingerprint: 'account-a',
      secureStorage: secrets,
    );

    await store.save(zcash.IronwoodPendingSendState());

    expect((await store.load()).records, isEmpty);
    final envelope = await File(path).readAsString();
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
      foreign.load(),
      throwsA(
        isA<ZcashStatePersistenceException>().having(
          (error) => error.message,
          'message',
          // Says what failed and nothing about the content.
          'pending-send state failed authentication or is corrupt',
        ),
      ),
    );
  });

  test('the memos read from the chain are kept by every other save, and '
      'keep what the others hold', () async {
    final directory = await Directory.systemTemp.createTemp(
      'zcash_pending_store_',
    );
    addTearDown(() => directory.delete(recursive: true));
    final path = '${directory.path}/wallet.pending';
    final store = ZcashEncryptedPendingSendStore(
      path: path,
      walletId: 'wallet-id',
      network: 'main',
      accountFingerprint: 'account-a',
      secureStorage: MemorySecrets(),
    );

    // A file from before memos were kept has none.
    await store.save(zcash.IronwoodPendingSendState());
    expect(await store.loadMemos(), isEmpty);

    await store.updateMoves(
      (moves) => moves['aa' * 32] = const ZcashMoveRecord(
        feeZatoshis: 15000,
        expiryHeight: 90,
      ),
    );
    await store.saveMemo('BB' * 32, 'thanks');
    await store.saveMemo('cc' * 32, '');
    expect(await store.loadMemos(), {'bb' * 32: 'thanks', 'cc' * 32: ''});
    expect((await store.loadMoves()).keys, ['aa' * 32]);
    expect(await File(path).readAsString(), isNot(contains('thanks')));

    await store.save(zcash.IronwoodPendingSendState());
    await store.updateMoves((moves) => moves.clear());
    await store.saveOrchardMigration(null);
    await store.updateMovesWithOrchardMigration((moves) => moves.clear(), null);
    expect(await store.loadMemos(), {'bb' * 32: 'thanks', 'cc' * 32: ''});
  });

  test('a save that cannot read the key keeps the memos', () async {
    final directory = await Directory.systemTemp.createTemp(
      'zcash_pending_store_',
    );
    addTearDown(() => directory.delete(recursive: true));
    final secrets = _KeyMissingOnce();
    final store = ZcashEncryptedPendingSendStore(
      path: '${directory.path}/wallet.pending',
      walletId: 'wallet-id',
      network: 'main',
      accountFingerprint: 'account-a',
      secureStorage: secrets,
    );
    await store.saveMemo('bb' * 32, 'thanks');

    secrets.missingReads = 1;
    await expectLater(
      store.save(zcash.IronwoodPendingSendState()),
      throwsA(isA<ZcashStatePersistenceException>()),
    );
    expect(await store.loadMemos(), {'bb' * 32: 'thanks'});
  });

  test('a load during a save leaves the save intact', () async {
    final directory = await Directory.systemTemp.createTemp(
      'zcash_pending_store_',
    );
    addTearDown(() => directory.delete(recursive: true));
    final secrets = MemorySecrets();
    // A refresh and a send each hold their own store for the wallet's file.
    ZcashEncryptedPendingSendStore store() => ZcashEncryptedPendingSendStore(
      path: '${directory.path}/wallet.pending',
      walletId: 'wallet-id',
      network: 'main',
      accountFingerprint: 'account-a',
      secureStorage: secrets,
    );
    await store().save(zcash.IronwoodPendingSendState());

    // A load removes the temporary file of an interrupted save. Run alone,
    // these would have a load remove the file a save is about to rename.
    await Future.wait([
      for (var i = 0; i < 20; i++) ...[
        store().save(zcash.IronwoodPendingSendState()),
        store().load(),
      ],
    ]);

    expect((await store().load()).records, isEmpty);
    expect(File('${directory.path}/wallet.pending.tmp').existsSync(), isFalse);
  });

  test('a move record that does not read costs only itself', () async {
    final directory = await Directory.systemTemp.createTemp(
      'zcash_pending_store_',
    );
    addTearDown(() => directory.delete(recursive: true));
    final secrets = MemorySecrets();
    final path = '${directory.path}/wallet.pending';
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

    // Every send and refresh reads the moves: they go on with the others.
    expect((await store.loadMoves()).keys, ['77' * 32]);
    expect((await store.loadMoves()).values.single.outpoints, {outpoint});
    expect((await store.load()).records, isEmpty);
    await store.save(zcash.IronwoodPendingSendState());
    // The next update drops it.
    await store.updateMoves(
      (moves) => moves['99' * 32] = const ZcashMoveRecord(
        feeZatoshis: 20000,
        expiryHeight: 90,
      ),
    );
    expect((await store.loadMoves()).keys.toSet(), {'77' * 32, '99' * 32});
    await _rewritePayload(
      path,
      secrets,
      (payload) => expect((payload['moves']! as Map).keys.toSet(), {
        '77' * 32,
        '99' * 32,
      }),
    );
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
        path: '${directory.path}/wallet.pending',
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

      secrets.missingReads = 1;
      await expectLater(
        store.save(zcash.IronwoodPendingSendState()),
        throwsA(isA<ZcashStatePersistenceException>()),
      );
      expect((await store.loadMoves()).keys, ['77' * 32]);
    },
  );

  test('transparent moves are kept with the pending sends, and saving one '
      'keeps the other', () async {
    final directory = await Directory.systemTemp.createTemp(
      'zcash_pending_store_',
    );
    addTearDown(() => directory.delete(recursive: true));
    final secrets = MemorySecrets();
    final path = '${directory.path}/wallet.pending';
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
        transactionHex: '00ff20',
      ),
    );
    expect((await store().load()).records, isEmpty);
    expect(await File(path).readAsString(), isNot(contains('51' * 32)));

    // A save of the pending sends, as a refresh makes, keeps the moves.
    await store().save(zcash.IronwoodPendingSendState());
    var moves = await store().loadMoves();
    expect(moves.keys, ['77' * 32]);
    expect(moves.values.single.feeZatoshis, 15000);
    expect(moves.values.single.expiryHeight, 83);
    expect(moves.values.single.movedZatoshis, 235000);
    expect(moves.values.single.pool, 'transparent');
    expect(moves.values.single.outpoints, {outpoint});
    // Its transaction is kept until a node has answered for it.
    expect(moves.values.single.transactionHex, '00ff20');
    await store().updateMoves(
      (moves) => moves['77' * 32] = moves['77' * 32]!.answered,
    );
    moves = await store().loadMoves();
    expect(moves.values.single.transactionHex, isNull);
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
      path = '${directory.path}/wallet.pending';
    });
    tearDown(() => directory.delete(recursive: true));

    ZcashMigrationRecord migration({bool stopped = false}) =>
        ZcashMigrationRecord(
          steps: [
            ZcashMigrationStep(
              kind: ZcashMigrationStepKind.preparation,
              broadcastHeight: 3500000,
              expiryHeight: 3594240,
              inputs: [
                ZcashMigrationInput.note(
                  nullifier: '61' * 32,
                  valueZatoshis: 300000000,
                ),
              ],
              outputs: const [200015000, 99905000],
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
              fundingZatoshis: 200015000,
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
      expect(await File(path).readAsString(), isNot(contains('61' * 32)));
      expect((await store().load()).records, isEmpty);
      expect(await store().loadMoves(), isEmpty);
      final kept = (await store().loadOrchardMigration())!;
      expect(kept.toJson(), migration().toJson());
      expect(kept.steps.first.spends, ['61' * 32]);
      expect(kept.steps.first.state, ZcashMigrationStepState.sent);
      expect(kept.shiftedBlocks, 120);
      await store().saveOrchardMigration(migration(stopped: true));
      expect((await store().loadOrchardMigration())!.stopped, isTrue);
    });

    test('a save of the pending sends or the moves keeps it, its save keeps '
        'them, and clearing it removes only it', () async {
      await store().saveOrchardMigration(migration());
      // A save of the pending sends, as a refresh makes, and an update of
      // the moves, as a broadcast of the migration makes, keep it.
      await store().save(zcash.IronwoodPendingSendState());
      await store().updateMoves(
        (moves) => moves['ab' * 32] = ZcashMoveRecord(
          feeZatoshis: 80000,
          expiryHeight: 3594240,
          pool: 'orchard',
          orchardNote: '62' * 32,
          transactionHex: '0a0b',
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
      expect((await store().load()).records, isEmpty);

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
      await _rewritePayload(
        path,
        secrets,
        (payload) => payload['orchard_migration'] = {'steps': 'all'},
      );

      // It replaces a record that does not read.
      await store().updateMovesWithOrchardMigration(
        (moves) => moves['ab' * 32] = const ZcashMoveRecord(
          feeZatoshis: 80000,
          expiryHeight: 3594240,
          pool: 'orchard',
          transactionHex: '0a0b',
        ),
        migration(stopped: true),
      );
      expect((await store().loadMoves()).keys, ['77' * 32, 'ab' * 32]);
      expect((await store().loadOrchardMigration())!.stopped, isTrue);
      expect((await store().load()).records, isEmpty);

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
        store.save(zcash.IronwoodPendingSendState()),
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
        expect((await store().load()).records, isEmpty);
        expect((await store().loadMoves()).keys, ['77' * 32]);
        // A new migration replaces it.
        await store().saveOrchardMigration(migration());
        expect(
          (await store().loadOrchardMigration())!.toJson(),
          migration().toJson(),
        );
      },
    );
  });
}

/// Decrypts the pending-send file of the store at [path], account-a of
/// wallet-id on main, hands its payload to [change], and writes it back as
/// the store would.
Future<void> _rewritePayload(
  String path,
  MemorySecrets secrets,
  void Function(Map<String, Object?> payload) change,
) async {
  final cipher = AesGcm.with256bits();
  final key = SecretKey(
    base64Decode((await secrets.read(key: zcashPendingSendKey('wallet-id')))!),
  );
  final aad = utf8.encode(
    'stack-wallet-zcash-pending|1|wallet-id|main|account-a',
  );
  final envelope = (jsonDecode(await File(path).readAsString()) as Map)
      .cast<String, Object?>();
  final clear = await cipher.decrypt(
    SecretBox(
      base64Decode(envelope['ciphertext']! as String),
      nonce: base64Decode(envelope['nonce']! as String),
      mac: Mac(base64Decode(envelope['mac']! as String)),
    ),
    secretKey: key,
    aad: aad,
  );
  final payload = (jsonDecode(utf8.decode(clear)) as Map)
      .cast<String, Object?>();
  change(payload);
  final box = await cipher.encrypt(
    utf8.encode(jsonEncode(payload)),
    secretKey: key,
    nonce: cipher.newNonce(),
    aad: aad,
  );
  await File(path).writeAsString(
    jsonEncode({
      'version': 1,
      'nonce': base64Encode(box.nonce),
      'ciphertext': base64Encode(box.cipherText),
      'mac': base64Encode(box.mac.bytes),
    }),
  );
}

/// Answers the next [missingReads] reads of a key as if it were not there.
class _KeyMissingOnce extends MemorySecrets {
  int missingReads = 0;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #read && missingReads > 0) {
      missingReads--;
      return Future<String?>.value(null);
    }
    return super.noSuchMethod(invocation);
  }
}
