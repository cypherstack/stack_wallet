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
  final account = _account(zcash.ZcashNetwork.mainnet);
  late Directory directory;
  late FakeSecureStorage secrets;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('zcash_state_test_');
    secrets = FakeSecureStorage();
  });

  tearDown(() async {
    await directory.delete(recursive: true);
  });

  ZcashEncryptedWalletStateStore open({
    String name = 'wallet.db',
    SecureStorageInterface? keys,
  }) => ZcashEncryptedWalletStateStore(
    path: '${directory.path}/$name',
    walletId: 'wallet-1',
    network: 'main',
    accountFingerprint: account.fingerprint,
    secureStorage: keys ?? secrets,
  );

  /// Makes the account in [store], with 100 as its first block.
  Future<void> initialize(ZcashEncryptedWalletStateStore store) =>
      store.initialize(
        ufvk: account.ufvk,
        birthday: {'height': 99, 'hash': '99' * 32},
      );

  test('one database keeps the moves on file across a reset', () async {
    final store = open();
    final sends = ZcashEncryptedPendingSendStore(
      path: store.path,
      walletId: 'wallet-1',
      network: 'main',
      accountFingerprint: account.fingerprint,
      secureStorage: secrets,
    );
    final txid = '77' * 32;
    await sends.updateMoves(
      (moves) => moves[txid] = ZcashMoveRecord(
        feeZatoshis: 15000,
        expiryHeight: 120,
        orchardNote: '51' * 32,
        awaitingReply: true,
      ),
    );
    // There is no account yet.
    expect(await store.load(), isNull);
    await initialize(store);
    await store.reset();
    expect((await store.load())!.observedChainHeight, 99);
    final kept = (await sends.loadMoves())[txid]!;
    expect(kept.orchardNote, '51' * 32);
    expect(kept.awaitingReply, isTrue);
    expect(await secrets.keys, hasLength(1));
  });

  test('a new account reopens at its birthday, with nothing in it', () async {
    final store = open();
    await initialize(store);
    await store.close();

    final reopened = (await open().load())!;
    expect(reopened.syncState.nextHeight, 100);
    expect(reopened.observedChainHeight, 99);
    expect(reopened.syncState.accountFingerprint, account.fingerprint);
    expect(reopened.syncState.balance().totalZatoshis, 0);
    expect(reopened.syncState.history().entries, isEmpty);
    expect(reopened.syncState.transparent, isEmpty);
    expect(reopened.spendableIronwood, 0);
  });

  test('the database file has no plaintext and rejects corruption', () async {
    final store = open();
    await initialize(store);
    await store.close();
    final bytes = await File(store.path).readAsBytes();
    final encoded = latin1.decode(bytes);
    expect(encoded, isNot(contains(account.fingerprint)));
    expect(encoded, isNot(contains(account.ufvk)));
    expect(encoded, isNot(startsWith('SQLite format 3')));
    bytes[100] ^= 1;
    await File(store.path).writeAsBytes(bytes, flush: true);

    await expectLater(
      open().load(),
      throwsA(isA<ZcashStatePersistenceException>()),
    );
  });

  test(
    'missing or changed keys revoke access without replacing data',
    () async {
      final store = open();
      await initialize(store);
      final keyName = zcashWalletDatabaseKey('wallet-1');
      final encoded = (await secrets.read(key: keyName))!;
      final before = await File(store.path).readAsBytes();
      await secrets.delete(key: keyName);
      final refused = throwsA(isA<ZcashStatePersistenceException>());
      await expectLater(initialize(store), refused);
      expect(await secrets.read(key: keyName), isNull);
      await secrets.write(
        key: keyName,
        value: base64Encode(List.filled(32, 5)),
      );
      await expectLater(store.load(), refused);
      expect(await File(store.path).readAsBytes(), before);
      await secrets.write(key: keyName, value: encoded);
      expect((await store.load())!.observedChainHeight, 99);
      await store.close();
      await expectLater(store.load(), refused);
    },
  );

  test(
    'closing a stale view again leaves the reopened wallet active',
    () async {
      final stale = open();
      await initialize(stale);
      await stale.close();

      final live = open();
      addTearDown(live.close);
      late Future<void> closing;
      await live.updateDocument((document) {
        closing = stale.close();
        return document;
      });
      await closing;
      expect((await live.load())!.observedChainHeight, 99);
    },
  );

  test('an app lock revokes the database during a write and prevents '
      'reopening until unlock', () async {
    final store = open();
    addTearDown(store.close);
    addTearDown(ZcashWalletDatabase.unlockApplication);
    await initialize(store);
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
    ZcashEncryptedWalletStateStore reopen() =>
        open(name: 'zcash/wallet-1.db', keys: keep);
    final first = reopen();
    addTearDown(first.close);
    keep.losing = true;
    await expectLater(
      initialize(first),
      throwsA(isA<ZcashStatePersistenceException>()),
    );
    expect(await File(first.path).exists(), isFalse);
    keep.losing = false;
    await initialize(first);
    expect((await first.load())!.observedChainHeight, 99);
    await first.close();

    // As on iOS once the app was removed: the key is there, the file is not.
    final key = zcashWalletDatabaseKey('wallet-1');
    final old = await keep.read(key: key);
    for (final extension in ['', '-wal', '-shm']) {
      final file = File('${first.path}$extension');
      if (await file.exists()) await file.delete();
    }
    final again = reopen();
    addTearDown(again.close);
    expect(await again.load(), isNull);
    await initialize(again);
    expect((await again.load())!.observedChainHeight, 99);
    expect(await keep.read(key: key), isNot(old));
  });

  test(
    'a database whose making the app was stopped in is made again',
    () async {
      final stopping = _StoppingSecrets('${directory.path}/zcash/wallet-1.db');
      unawaited(initialize(open(name: 'zcash/wallet-1.db', keys: stopping)));
      await stopping.stopped.future.timeout(const Duration(seconds: 30));

      // What the device then holds: a file made whole, or cut short.
      for (final whole in [true, false]) {
        final name = 'whole-$whole/zcash/wallet-1.db';
        final file = File('${directory.path}/$name');
        await file.parent.create(recursive: true);
        await for (final entry in Directory('${directory.path}/zcash').list()) {
          await (entry as File).copy(
            '${file.parent.path}/${entry.uri.pathSegments.last}',
          );
        }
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
        final store = open(name: name, keys: keep);
        addTearDown(store.close);
        await initialize(store);
        await store.close();
        final reopened = open(name: name, keys: keep);
        addTearDown(reopened.close);
        expect((await reopened.load())!.observedChainHeight, 99);
      }
    },
  );

  test('refuses symlink state paths, a foreign account and a foreign '
      'network', () async {
    final refused = throwsA(isA<ZcashStatePersistenceException>());
    final target = File('${directory.path}/target');
    await target.writeAsString('do not overwrite');
    final path = '${directory.path}/wallet.db';
    await Link(path).create(target.path);
    await expectLater(initialize(open()), refused);
    expect(await target.readAsString(), 'do not overwrite');

    await Link(path).delete();
    final store = open();
    await initialize(store);
    await store.close();
    for (final (network, fingerprint) in [
      ('main', _account(zcash.ZcashNetwork.testnet).fingerprint),
      ('test', account.fingerprint),
    ]) {
      final foreign = ZcashEncryptedWalletStateStore(
        path: path,
        walletId: 'wallet-1',
        network: network,
        accountFingerprint: fingerprint,
        secureStorage: secrets,
      );
      await expectLater(foreign.load(), refused);
    }
    // Nor does it take the account of another network.
    await expectLater(
      open(name: 'other.db').initialize(
        ufvk: _account(zcash.ZcashNetwork.testnet).ufvk,
        birthday: {'height': 99, 'hash': '99' * 32},
      ),
      refused,
    );
  });
}

zcash.ZcashAccountMetadata _account(zcash.ZcashNetwork network) =>
    zcash.deriveNativeAccountMetadata(
      seedHex: zcash
          .nativeMnemonicToSeed(
            'abandon abandon abandon abandon abandon abandon abandon abandon '
            'abandon abandon abandon about',
          )
          .seedHex,
      network: network,
    );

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
