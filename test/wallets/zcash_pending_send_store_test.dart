import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_pending_send_store.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_wallet_state.dart';
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

import 'support/xelis_test_fakes.dart';

void main() {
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

  test('the scheduled transfer from Orchard is kept with the pending sends '
      'and the transparent moves, and saving those keeps it', () async {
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
    final scheduled = ZcashOrchardTransferRecord(
      noteNullifier: '61' * 32,
      denominationZatoshis: 200000000,
      feeZatoshis: 15000,
      broadcastHeight: 3500000,
      expiryHeight: 3594240,
    );

    // Nothing was saved yet.
    expect(await store().loadOrchardTransfer(), isNull);
    await store().saveOrchardTransfer(scheduled);
    expect((await store().load()).records, isEmpty);
    expect(await store().loadMoves(), isEmpty);
    expect(await File(path).readAsString(), isNot(contains('61' * 32)));
    var kept = (await store().loadOrchardTransfer())!;
    expect(kept.noteNullifier, '61' * 32);
    expect(kept.denominationZatoshis, 200000000);
    expect(kept.feeZatoshis, 15000);
    expect(kept.broadcastHeight, 3500000);
    expect(kept.expiryHeight, 3594240);
    expect(kept.wasSubmitted, isFalse);

    // A submitted transfer keeps its transaction, to be sent again.
    await store().saveOrchardTransfer(
      scheduled.submittedAs(txid: 'AB' * 32, transactionHex: '0a0b'),
    );
    // A save of the pending sends, as a refresh makes, and an update of the
    // transparent moves keep it.
    await store().save(zcash.IronwoodPendingSendState());
    await store().updateMoves(
      (moves) => moves['77' * 32] = const ZcashMoveRecord(
        feeZatoshis: 15000,
        expiryHeight: 83,
      ),
    );
    kept = (await store().loadOrchardTransfer())!;
    expect(kept.wasSubmitted, isTrue);
    expect(kept.txid, 'ab' * 32);
    expect(kept.transactionHex, '0a0b');
    expect(kept.broadcastHeight, 3500000);
    expect(kept.notSubmitted.wasSubmitted, isFalse);
    expect(kept.notSubmitted.denominationZatoshis, 200000000);

    // Saving the transfer keeps the moves, and clearing it removes only it.
    await store().saveOrchardTransfer(kept.notSubmitted);
    expect((await store().loadMoves()).keys, ['77' * 32]);
    expect((await store().loadOrchardTransfer())!.wasSubmitted, isFalse);
    await store().saveOrchardTransfer(null);
    expect(await store().loadOrchardTransfer(), isNull);
    expect((await store().loadMoves()).keys, ['77' * 32]);
  });
}
