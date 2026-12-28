// Each login runs PBKDF2 with 210000 iterations, several times per test.
@Timeout(Duration(minutes: 5))
library;

import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
import 'package:stack_wallet_backup/secure_storage.dart';
import 'package:stackwallet/db/hive/db.dart';
import 'package:stackwallet/models/isar/models/encrypted_string_value.dart';
import 'package:stackwallet/models/node_model.dart';
import 'package:stackwallet/providers/desktop/storage_crypto_handler_provider.dart';
import 'package:stackwallet/providers/global/node_service_provider.dart';
import 'package:stackwallet/providers/global/secure_store_provider.dart';
import 'package:stackwallet/utilities/desktop_password_service.dart';
import 'package:stackwallet/utilities/flutter_secure_storage_interface.dart';
import 'package:stackwallet/utilities/stack_file_system.dart';

import '../support/isar_test_utils.dart';

// Synthetic values only. Each ProviderContainer stands for one app process.
const _walletA = "wallet_a_mnemonic";
const _walletB = "wallet_b_mnemonic";
const _secretA = "synthetic words alpha";
const _secretB = "synthetic words bravo";
const _nodePassword = "synthetic node password";
final _node = NodeModel(
  host: "node.invalid",
  port: 50002,
  name: "synthetic node",
  id: "synthetic_node",
  useSSL: true,
  enabled: true,
  coinName: "bitcoin",
  isFailover: false,
  isDown: false,
  torEnabled: true,
  clearnetEnabled: true,
  isPrimary: false,
);

void main() {
  late Directory root;

  setUpAll(() async {
    await initializeTestIsar();
    if (!DB.instance.hive.isAdapterRegistered(12)) {
      DB.instance.hive.registerAdapter(NodeModelAdapter());
    }
    root = await Directory.systemTemp.createTemp("desktop_secure_store_");
    StackFileSystem.setDesktopOverrideDir(root.path);
  });

  tearDownAll(() async {
    await root.delete(recursive: true);
  });

  setUp(() async {
    await DB.instance.hive.close();
    DB.instance.hive.init(
      (await StackFileSystem.applicationHiveDirectory()).path,
    );
  });

  tearDown(() async {
    await DB.instance.hive.close();
    for (final name in Isar.instanceNames.toList()) {
      await Isar.getInstance(name)?.close();
    }
    for (final child in root.listSync()) {
      await child.delete(recursive: true);
    }
  });

  test(
    "a password discarded on the backup restore screen does not keep its key",
    () async {
      final session = ProviderContainer();
      // main.dart loadShared
      await DB.instance.init();

      // Intro -> "Restore from backup" -> CreatePasswordView(restoreFromSWB).
      await _createPassword(session, "discarded password");
      // The restore screen builds the node service once a backup decrypts.
      final nodeService = session.read(nodeServiceChangeNotifierProvider);

      // ForgottenPassphraseRestoreFromSWB back button, in its order.
      await _desktopStore(session).close();
      await session.read(storageCryptoHandlerProvider).deleteBox();
      session.refresh(storageCryptoHandlerProvider);
      await DB.instance.init();

      // The store must not be usable while no password exists.
      await expectLater(
        session.read(secureStoreProvider).write(key: "k", value: "v"),
        throwsA(_noHandler),
      );

      // Intro -> "Get started" -> CreatePasswordView, then add a wallet.
      expect(
        await session.read(storageCryptoHandlerProvider).hasPassword(),
        isFalse,
      );
      await _createPassword(session, "kept password");
      await session
          .read(secureStoreProvider)
          .write(key: _walletA, value: _secretA);
      expect(
        await session.read(secureStoreProvider).read(key: _walletA),
        _secretA,
      );
      // Settings > Nodes > add a node with a password.
      await nodeService.save(_node, _nodePassword, false);
      await _exit(session);

      final restarted = await _login("kept password");
      expect(
        await restarted.read(secureStoreProvider).read(key: _walletA),
        _secretA,
      );
      expect(
        await _node.getPassword(restarted.read(secureStoreProvider)),
        _nodePassword,
      );
      await _exit(restarted);
    },
  );

  test(
    "values survive restart, password change and repeated restart",
    () async {
      final first = ProviderContainer();
      await _createPassword(first, "first password");
      await first
          .read(secureStoreProvider)
          .write(key: _walletA, value: _secretA);
      await _exit(first);

      final second = await _login("first password");
      expect(
        await second.read(secureStoreProvider).read(key: _walletA),
        _secretA,
      );
      expect(
        await second
            .read(storageCryptoHandlerProvider)
            .changePassphrase("first password", "second password"),
        isTrue,
      );
      // Written after the change through the store built at login.
      await second
          .read(secureStoreProvider)
          .write(key: _walletB, value: _secretB);
      await _exit(second);

      for (var i = 0; i < 2; i++) {
        expect(await DPS().verifyPassphrase("first password"), isFalse);
        final again = await _login("second password");
        final store = again.read(secureStoreProvider);
        expect(await store.read(key: _walletA), _secretA);
        expect(await store.read(key: _walletB), _secretB);
        expect((await store.keys).toSet(), {_walletA, _walletB});
        await _exit(again);
      }
    },
  );

  test("wrong password changes nothing and exposes no store", () async {
    final first = ProviderContainer();
    await _createPassword(first, "right password");
    await first.read(secureStoreProvider).write(key: _walletA, value: _secretA);
    await _exit(first);
    final before = await _snapshot();

    final wrong = ProviderContainer();
    await expectLater(
      wrong.read(storageCryptoHandlerProvider).initFromExisting("wrong"),
      throwsA(
        isA<Exception>().having(
          (e) => e.toString(),
          "message",
          contains(IncorrectPassphraseOrVersion().errMsg()),
        ),
      ),
    );
    await _desktopStore(wrong).init();
    await expectLater(
      wrong.read(secureStoreProvider).read(key: _walletA),
      throwsA(_noHandler),
    );
    await _desktopStore(wrong).close();
    wrong.dispose();

    expect(await _snapshot(), before);
    expect(await DPS().hasPassword(), isTrue);

    final right = await _login("right password");
    expect(await right.read(secureStoreProvider).read(key: _walletA), _secretA);
    await _exit(right);
  });

  test(
    "corrupt ciphertext fails for that key only and is left in place",
    () async {
      final first = ProviderContainer();
      await _createPassword(first, "password");
      final store = first.read(secureStoreProvider);
      await store.write(key: _walletA, value: _secretA);
      await store.write(key: _walletB, value: _secretB);

      final isar = _desktopStore(first).isar;
      final record = (await isar.encryptedStringValues.getByKey(_walletA))!;
      final tampered = _flipBase64Char(record.value);
      record.value = tampered;
      await isar.writeTxn(() => isar.encryptedStringValues.put(record));
      await _exit(first);

      final again = await _login("password");
      await expectLater(
        again.read(secureStoreProvider).read(key: _walletA),
        throwsA(isA<BadDecryption>()),
      );
      expect(
        await again.read(secureStoreProvider).read(key: _walletB),
        _secretB,
      );
      final stillThere = await _desktopStore(again).isar.encryptedStringValues
          .getByKey(_walletA);
      expect(stillThere!.value, tampered);
      await _exit(again);
    },
  );

  test(
    "a value from another data key is BadDecryption after a good login",
    () async {
      // The #1080 signature: login succeeds, value reads fail. A wrong
      // password fails earlier, at login, with a different error.
      final first = ProviderContainer();
      await _createPassword(first, "password");
      await first
          .read(secureStoreProvider)
          .write(key: _walletA, value: _secretA);
      await _exit(first);

      final foreign = await StorageCryptoHandler.fromNewPassphrase(
        "password",
        kLatestBlobVersion,
      );
      final box = await DB.instance.hive.openBox<String>(kBoxNameDesktopData);
      await box.put("swbKeyBlobKeyStringID", await foreign.getKeyBlob());
      await box.close();

      final again = await _login("password");
      await expectLater(
        again.read(secureStoreProvider).read(key: _walletA),
        throwsA(isA<BadDecryption>()),
      );
      await _exit(again);
    },
  );
}

final _noHandler = isA<Exception>().having(
  (e) => e.toString(),
  "message",
  contains("without proper authentication"),
);

DesktopSecureStore _desktopStore(ProviderContainer container) =>
    container.read(secureStoreProvider).store as DesktopSecureStore;

Future<void> _createPassword(
  ProviderContainer container,
  String password,
) async {
  // CreatePasswordView.makePassword
  if (await container.read(storageCryptoHandlerProvider).hasPassword()) {
    throw StateError("password already exists");
  }
  await container.read(storageCryptoHandlerProvider).initFromNew(password);
  await _desktopStore(container).init();
}

Future<ProviderContainer> _login(String password) async {
  // DesktopLoginView.login
  final container = ProviderContainer();
  await container.read(storageCryptoHandlerProvider).initFromExisting(password);
  await _desktopStore(container).init();
  return container;
}

Future<void> _exit(ProviderContainer container) async {
  await _desktopStore(container).close();
  container.dispose();
  await DB.instance.hive.close();
}

Future<Map<String, String?>> _snapshot() async {
  final box = await DB.instance.hive.openBox<String>(kBoxNameDesktopData);
  final result = <String, String?>{
    for (final key in box.keys) "hive:$key": box.get(key),
  };
  await box.close();

  final isar = await Isar.open(
    [EncryptedStringValueSchema],
    directory: (await StackFileSystem.applicationIsarDirectory()).path,
    inspector: false,
    name: "desktopStore",
    maxSizeMiB: 512,
  );
  for (final value in await isar.encryptedStringValues.where().findAll()) {
    result["isar:${value.key}"] = value.value;
  }
  await isar.close();
  return result;
}

String _flipBase64Char(String value) {
  // Change one char inside the nonce, staying in the base64 alphabet, so the
  // failure comes from authentication and not from decoding.
  const i = 10;
  final replacement = value[i] == "A" ? "B" : "A";
  return value.replaceRange(i, i + 1, replacement);
}
