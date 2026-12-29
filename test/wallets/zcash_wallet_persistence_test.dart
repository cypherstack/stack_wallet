import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/utilities/flutter_secure_storage_interface.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_wallet_persistence.dart';

void main() {
  const deletionTestName =
      'deletes only one wallet database, sidecars and encryption keys';
  test(deletionTestName, () async {
    final root = await Directory.systemTemp.createTemp(
      'zcash_wallet_persistence_',
    );
    addTearDown(() => root.delete(recursive: true));
    final zcashRoot = await Directory('${root.path}/zcash').create();
    const walletId = 'wallet-delete';
    const otherWalletId = 'wallet-keep';
    final deletedPaths = <String>[];
    for (final suffix in zcashWalletPersistenceSuffixes) {
      for (final extension in ['', '-wal', '-shm', '-journal', '.lock']) {
        final path = '${zcashRoot.path}/$walletId.$suffix$extension';
        await File(path).writeAsString('encrypted');
        deletedPaths.add(path);
      }
    }
    final retainedFile = await File('${zcashRoot.path}/$otherWalletId.db')
        .writeAsString('retain');
    final secrets = FakeSecureStorage();
    for (final key in zcashWalletPersistenceKeys(walletId)) {
      await secrets.write(key: key, value: 'secret');
    }
    const unrelatedKey = 'unrelated-secret';
    await secrets.write(key: unrelatedKey, value: 'retain');

    await deleteZcashWalletPersistence(
      applicationRoot: root,
      walletId: walletId,
      secureStorage: secrets,
    );

    for (final path in deletedPaths) {
      expect(await File(path).exists(), isFalse, reason: path);
    }
    for (final key in zcashWalletPersistenceKeys(walletId)) {
      expect(await secrets.read(key: key), isNull, reason: key);
    }
    expect(await retainedFile.readAsString(), 'retain');
    expect(await secrets.read(key: unrelatedKey), 'retain');
  });

  test(
    'retains encryption keys when any persisted file cannot be deleted',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'zcash_wallet_persistence_failure_',
      );
      addTearDown(() => root.delete(recursive: true));
      final zcashRoot = await Directory('${root.path}/zcash').create();
      const walletId = 'wallet-file-failure';
      await Directory('${zcashRoot.path}/$walletId.db').create();
      await File('${zcashRoot.path}/$walletId.db-wal')
          .writeAsString('encrypted');
      final secrets = FakeSecureStorage();
      for (final key in zcashWalletPersistenceKeys(walletId)) {
        await secrets.write(key: key, value: 'secret');
      }

      await expectLater(
        deleteZcashWalletPersistence(
          applicationRoot: root,
          walletId: walletId,
          secureStorage: secrets,
        ),
        throwsA(isA<ZcashStatePersistenceException>()),
      );

      for (final key in zcashWalletPersistenceKeys(walletId)) {
        expect(await secrets.read(key: key), 'secret', reason: key);
      }
    },
  );

  test('refuses a wallet id that could escape the Zcash directory', () async {
    final root = await Directory.systemTemp.createTemp(
      'zcash_wallet_persistence_traversal_',
    );
    addTearDown(() => root.delete(recursive: true));
    await Directory('${root.path}/zcash').create();
    final outside = await File('${root.path}/outside.db')
        .writeAsString('retain');
    const walletId = '../outside';
    final secrets = FakeSecureStorage();
    final stateKey = zcashWalletDatabaseKey(walletId);
    await secrets.write(key: stateKey, value: 'retain');

    await expectLater(
      deleteZcashWalletPersistence(
        applicationRoot: root,
        walletId: walletId,
        secureStorage: secrets,
      ),
      throwsArgumentError,
    );

    expect(await outside.readAsString(), 'retain');
    expect(await secrets.read(key: stateKey), 'retain');
  });

  test(
    'refuses a symlink without following its target or losing the key',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'zcash_wallet_persistence_link_',
      );
      addTearDown(() => root.delete(recursive: true));
      final zcashRoot = await Directory('${root.path}/zcash').create();
      const walletId = 'wallet-link';
      final outside = await File('${root.path}/outside')
          .writeAsString('retain');
      final link = await Link('${zcashRoot.path}/$walletId.db')
          .create(outside.path);
      final secrets = FakeSecureStorage();
      for (final key in zcashWalletPersistenceKeys(walletId)) {
        await secrets.write(key: key, value: 'secret');
      }

      await expectLater(
        deleteZcashWalletPersistence(
          applicationRoot: root,
          walletId: walletId,
          secureStorage: secrets,
        ),
        throwsA(isA<ZcashStatePersistenceException>()),
      );

      expect(await link.exists(), isTrue);
      expect(await outside.readAsString(), 'retain');
      for (final key in zcashWalletPersistenceKeys(walletId)) {
        expect(await secrets.read(key: key), 'secret', reason: key);
      }
    },
  );
}
