import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/db/drift/shared_db/shared_database.dart';
import 'package:stackwallet/db/hive/db.dart';
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/exchange/response_objects/trade.dart';
import 'package:stackwallet/models/node_model.dart';
import 'package:stackwallet/models/notification_model.dart';
import 'package:stackwallet/models/trade_wallet_lookup.dart';
import 'package:stackwallet/utilities/stack_file_system.dart';

import 'isar_test_utils.dart';

/// Opens the databases of the app in a new folder until the tests have ended.
Future<void> openAppDatabases() async {
  final root = await Directory.systemTemp.createTemp("app_databases_");
  StackFileSystem.setDesktopOverrideDir(root.path);
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(
        const MethodChannel("plugins.flutter.io/path_provider"),
        (_) async => root.path,
      );
  await initializeTestIsar();
  await MainDB.instance.initMainDB();
  final hive = DB.instance.hive..init("${root.path}/hive");
  hive.registerAdapter(NodeModelAdapter());
  hive.registerAdapter(TradeAdapter());
  hive.registerAdapter(TradeWalletLookupAdapter());
  await hive.openBox<dynamic>(DB.boxNamePrefs);
  await hive.openBox<NodeModel>(DB.boxNameNodeModels);
  await hive.openBox<Trade>(DB.boxNameTradesV2);
  await hive.openBox<String>(DB.boxNameTradeNotes);
  await hive.openBox<TradeWalletLookup>(DB.boxNameTradeLookup);
  await hive.openBox<String>(DB.boxNameWalletsToDeleteOnStart);
  await hive.openBox<NotificationModel>(DB.boxNameNotifications);
  addTearDown(() async {
    await SharedDrift.get().close();
    await MainDB.instance.isar.close();
    await hive.close();
    await root.delete(recursive: true);
  });
}
