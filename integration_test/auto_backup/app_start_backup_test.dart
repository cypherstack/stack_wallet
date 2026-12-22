import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stack_wallet_backup/stack_wallet_backup.dart';
import 'package:stackwallet/pages/settings_views/global_settings_view/stack_backup_views/helpers/restore_create_backup.dart';
import 'package:stackwallet/providers/global/secure_store_provider.dart';
import 'package:stackwallet/providers/providers.dart';
import 'package:stackwallet/utilities/enums/backup_frequency_type.dart';
import 'package:stackwallet/utilities/format.dart';

import '../buy_flow/harness.dart';
import '../wallet_creation/drivers/mobile_driver.dart';

const _passphrase = 'automatic backup integration only';

void main() {
  buyFlowTest('the automatic backup of an app start holds the wallets', (
    t,
  ) async {
    await t.launch();
    await t.addWallet('Backed up wallet');
    final folder = await Directory.systemTemp.createTemp('auto_backup_test_');
    addTearDown(() => folder.delete(recursive: true));

    t.ui.stage = 'turn the automatic backup on';
    final key = await compute(generateAdk, _passphrase);
    final secrets = t.container.read(secureStoreProvider);
    await secrets.write(
      key: 'auto_adk_string',
      value: Format.uint8listToString(key.item2),
    );
    await secrets.write(
      key: 'auto_adk_version_string',
      value: key.item1.toString(),
    );
    final prefs = t.container.read(prefsChangeNotifierProvider)
      ..autoBackupLocation = folder.path
      ..backupFrequencyType = BackupFrequencyType.everyAppStart
      ..isAutoBackupEnabled = true;

    t.ui.stage = 'unlock as at an app start';
    t.showAppStartLockScreen();
    await MobileDriver(t.ui).unlock();

    t.ui.stage = 'read the backup';
    // The app notes this time once the file is written.
    await t.ui.until(
      () => prefs.lastAutoBackup != null,
      'the automatic backup',
    );
    final backup = await SWB.decryptStackWalletStringWithPassphrase((
      passphrase: _passphrase,
      encryptedText: await (folder.listSync().single as File).readAsString(),
    ));
    final wallets = (jsonDecode(backup!) as Map<String, dynamic>)['wallets'];
    expect((wallets as List).map((e) => (e as Map)['name']), [
      'Backed up wallet',
    ]);
  }, phone: true);
}
