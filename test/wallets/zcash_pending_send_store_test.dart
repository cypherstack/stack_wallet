import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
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
