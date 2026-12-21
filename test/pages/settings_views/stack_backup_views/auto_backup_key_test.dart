import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/pages/settings_views/global_settings_view/stack_backup_views/helpers/restore_create_backup.dart';
import 'package:stackwallet/services/wallets.dart';
import 'package:stackwallet/utilities/flutter_secure_storage_interface.dart';

void main() {
  test("the stored backup key stays after the automatic backup setup "
      "failed", () async {
    // A wallet that failed to load makes the backup fail, once its key is
    // derived.
    Wallets.sharedInstance.failedWalletIds.add("failed");
    addTearDown(Wallets.sharedInstance.failedWalletIds.clear);
    final secrets = FakeSecureStorage();

    await expectLater(
      setUpAutoBackup(
        dirPath: Directory.systemTemp.path,
        passphrase: "passphrase",
        date: DateTime.now(),
        secureStore: secrets,
      ),
      throwsException,
    );
    expect(secrets.writes, 0);
  });
}
