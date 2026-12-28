import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stack_wallet_backup/generate_password.dart';
import 'package:stackwallet/db/drift/shared_db/shared_database.dart';
import 'package:stackwallet/db/hive/db.dart';
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/node_model.dart';
import 'package:stackwallet/models/stack_restoring_ui_state.dart';
import 'package:stackwallet/pages/settings_views/global_settings_view/stack_backup_views/helpers/restore_create_backup.dart';
import 'package:stackwallet/providers/desktop/storage_crypto_handler_provider.dart';
import 'package:stackwallet/providers/global/secure_store_provider.dart';
import 'package:stackwallet/services/node_service.dart';
import 'package:stackwallet/services/shopinbit/shopinbit_api.dart';
import 'package:stackwallet/services/shopinbit/shopinbit_service.dart';
import 'package:stackwallet/services/wallets.dart';
import 'package:stackwallet/utilities/flutter_secure_storage_interface.dart';
import 'package:stackwallet/utilities/prefs.dart';
import 'package:stackwallet/utilities/stack_file_system.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/wallet/impl/monero_wallet.dart';
import 'package:stackwallet/wl_gen/interfaces/cs_monero_interface.dart';

import '../../support/isar_test_utils.dart';

/// Isolated app storage, wallet registry and native handles. The ordinary
/// test uses a closed loopback socket. The opt-in test supplies a local
/// stagenet daemon port and never uses a public node.
typedef MoneroBackupHarness = ({
  Directory dir,
  MainDB db,
  Wallets wallets,
  SecureStorageInterface secure,
  ShopInBitService shop,
  Future<String> Function(Map<String, dynamic>) roundTrip,
  StackRestoringUIState Function() state,
});

Future<MoneroBackupHarness> setUpMoneroBackup({int? daemonPort}) async {
  final dir = await Directory.systemTemp.createTemp('stack-accounts-swb-');
  addTearDown(() => dir.delete(recursive: true));
  StackFileSystem.setDesktopOverrideDir(dir.path);
  // Drift asks path_provider for a temporary directory even when the
  // database path is specified. Keep it inside our disposable root too.
  const paths = MethodChannel('plugins.flutter.io/path_provider');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(paths, (call) async {
    if (call.method == 'getTemporaryDirectory') return dir.path;
    throw MissingPluginException(call.method);
  });
  addTearDown(() => messenger.setMockMethodCallHandler(paths, null));

  await initializeTestIsar();
  final db = MainDB.instance;
  await db.initMainDB();
  addTearDown(() => db.isar.close());
  DB.instance.hive.init(
    (await StackFileSystem.applicationHiveDirectory()).path,
  );
  DB.instance.hive.registerAdapter(NodeModelAdapter());
  await DB.instance.init();
  await Prefs.instance.init();
  addTearDown(DB.instance.hive.close);

  final session = ProviderContainer();
  addTearDown(session.dispose);
  await session
      .read(storageCryptoHandlerProvider)
      .initFromNew(generatePassword());
  final secure = session.read(secureStoreProvider);
  final store = secure.store as DesktopSecureStore;
  await store.init();
  addTearDown(store.close);

  final drift = SharedDrift.get();
  addTearDown(drift.close);
  final shop = ShopInBitService(
    client: ShopInBitClient(accessKey: '', partnerSecret: '', sandbox: true),
    db: drift,
  );
  final nodes = NodeService(secureStorageInterface: secure);
  final wallets = Wallets.sharedInstance
    ..nodeService = nodes
    ..mainDB = db;
  if (daemonPort == null) {
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final listener = socket.listen((socket) => socket.destroy());
    addTearDown(() async {
      await listener.cancel();
      await socket.close();
    });
    daemonPort = socket.port;
  }
  const network = CryptoCurrencyNetwork.stage;
  final coin = Monero(network);
  final node = NodeModel(
    host: 'http://127.0.0.1',
    port: daemonPort,
    name: 'Loopback',
    id: 'synthetic-stagenet',
    useSSL: false,
    enabled: true,
    coinName: coin.identifier,
    isFailover: false,
    isDown: false,
    torEnabled: false,
    clearnetEnabled: true,
    isPrimary: true,
    forceNoTor: true,
  );
  await nodes.save(node, null, false);
  expect(nodes.getPrimaryNodeFor(currency: coin)?.id, node.id);

  Future<String> roundTrip(Map<String, dynamic> json) async {
    final passphrase = generatePassword();
    final encrypted = await SWB.encryptStackWalletWithPassphrase(
      passphrase,
      jsonEncode(json),
    );
    expect(encrypted.contains('wallet2AccountsV1'), isFalse);
    final decoded = await SWB.decryptStackWalletStringWithPassphrase((
      passphrase: passphrase,
      encryptedText: encrypted,
    ));
    expect(decoded != null, isTrue);
    return decoded!;
  }

  final states = <StackRestoringUIState>[];
  StackRestoringUIState state() {
    final value = StackRestoringUIState();
    states.add(value);
    return value;
  }

  addTearDown(() async {
    for (final w
        in states.expand((s) => s.wallets).whereType<MoneroWallet>().toSet()) {
      final native = w.wallet;
      if (native != null) await csMonero.close(native);
    }
    for (final s in states) {
      s.dispose();
    }
  });

  return (
    dir: dir,
    db: db,
    wallets: wallets,
    secure: secure,
    shop: shop,
    roundTrip: roundTrip,
    state: state,
  );
}
