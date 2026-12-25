import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/db/hive/db.dart';
import 'package:stackwallet/pages/settings_views/global_settings_view/stack_backup_views/helpers/restore_create_backup.dart';
import 'package:uuid/uuid.dart';

const _deleted = '00000000-0000-1000-8000-000000000001';
const _open = '00000000-0000-1000-8000-000000000002';
const _new = '00000000-0000-1000-8000-000000000003';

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
      value: _deleted,
    );
    final ids = SWB.restoredWalletIds(
      [_deleted, _open, _new],
      currentWalletIds: [_open],
    );
    expect(ids.keys, [_deleted, _open, _new]);
    expect(ids[_deleted], isNot(_deleted));
    expect(ids[_open], isNot(_open));
    expect(ids[_deleted], isNot(ids[_open]));
    expect(ids[_new], _new);
  });

  for (final id in [
    '../wallets',
    'table',
    '',
    '0000000A-0000-1000-8000-000000000001',
  ]) {
    test('a backup restores a wallet with the id "$id" under a new one', () {
      final ids = SWB.restoredWalletIds([id], currentWalletIds: []);

      expect(ids[id], isNot(id));
      expect(Uuid.isValidUUID(fromString: ids[id]!), isTrue);
    });
  }
}
