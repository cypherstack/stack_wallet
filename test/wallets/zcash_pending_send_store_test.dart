import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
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

    await store.updateDocument((_) => {});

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
      final saving = store.updateDocument((_) => {});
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
    final saving = expectLater(store.updateDocument((_) => {}), refused);
    await secrets.writing.future;
    final deleting = deleteZcashWalletPersistence(
      applicationRoot: root,
      walletId: walletId,
      secureStorage: secrets,
    );
    secrets.release.complete();
    await Future.wait([saving, deleting]);

    await expectLater(store.updateDocument((_) => {}), refused);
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
    await store().updateDocument((_) => {});

    // Every reader must see the last committed reservation set.
    await Future.wait([
      for (var i = 0; i < 20; i++) ...[
        store().updateDocument((_) => {}),
        store().loadSends(),
      ],
    ]);

    expect(await store().loadSends(), isEmpty);
  });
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
