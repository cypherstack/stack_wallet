import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/db/hive/db.dart';
import 'package:stackwallet/pages/settings_views/global_settings_view/stack_backup_views/helpers/restore_create_backup.dart';

void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('stack_swb_ids_');
    DB.instance.hive.init(root.path);
    await DB.instance.hive.openBox<String>(DB.boxNameWalletsToDeleteOnStart);
  });
  tearDown(() async {
    await DB.instance.hive.close();
    await root.delete(recursive: true);
  });

  test('a backup restores a deleted wallet under a new id while the old one '
      'waits for the startup cleanup', () async {
    await DB.instance.add<String>(
      boxName: DB.boxNameWalletsToDeleteOnStart,
      value: 'deleted',
    );
    final ids = SWB.restoredWalletIds(
      ['deleted', 'open', 'new'],
      currentWalletIds: ['open'],
    );
    expect(ids.keys, ['deleted', 'open', 'new']);
    expect(ids['deleted'], isNot('deleted'));
    expect(ids['open'], isNot('open'));
    expect(ids['deleted'], isNot(ids['open']));
    expect(ids['new'], 'new');
  });
}
