import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/db/hive/db.dart';
import 'package:stackwallet/pages/settings_views/global_settings_view/stack_backup_views/helpers/restore_create_backup.dart';
import 'package:stackwallet/utilities/prefs.dart';

import '../hive/hive_ce_test_utils.dart';

void main() {
  test("only a period or a comma is a decimal separator setting", () {
    expect(Prefs.decimalSeparatorFrom("."), ".");
    expect(Prefs.decimalSeparatorFrom(","), ",");
    // A backup from before the setting, or anything else.
    expect(Prefs.decimalSeparatorFrom(null), isNull);
    expect(Prefs.decimalSeparatorFrom(""), isNull);
    expect(Prefs.decimalSeparatorFrom("٫"), isNull);
    expect(Prefs.decimalSeparatorFrom(1), isNull);
  });

  group("the decimal separator setting", () {
    setUp(() async {
      await setUpHiveCeTest();
      await DB.instance.hive.openBox<dynamic>(DB.boxNamePrefs);
    });

    tearDown(() async {
      Prefs.instance.decimalSeparator = null;
      await DB.instance.mutex.protect(() async {});
      await DB.instance.hive.close();
      await tearDownHiveCeTest();
    });

    Future<Object?> stored() async {
      // Waits for the write the setter started.
      await DB.instance.mutex.protect(() async {});
      return DB.instance.get<dynamic>(
        boxName: DB.boxNamePrefs,
        key: "decimalSeparator",
      );
    }

    // First, while Prefs has not been read yet in this test run.
    test("is read when the app starts", () async {
      await DB.instance.put<dynamic>(
        boxName: DB.boxNamePrefs,
        key: "decimalSeparator",
        value: ",",
      );

      await Prefs.instance.init();

      expect(Prefs.instance.decimalSeparator, ",");
    });

    test("is restored from a Stack backup", () async {
      Map<String, dynamic> backupPrefs([
        Map<String, dynamic> extra = const {},
      ]) => {
        "currency": "USD",
        "useBiometrics": false,
        "hasPin": false,
        "language": Prefs.instance.language,
        "showFavoriteWallets": true,
        "wifiOnly": false,
        "syncType": "allWalletsOnStartup",
        "walletIdsSyncOnStartup": <String>[],
        "showTestNetCoins": false,
        "isAutoBackupEnabled": false,
        "autoBackupLocation": null,
        "backupFrequencyType": "everyAppStart",
        "lastAutoBackup": "",
        ...extra,
      };

      await SWB.restorePrefsForTesting(backupPrefs({"decimalSeparator": "."}));
      expect(Prefs.instance.decimalSeparator, ".");
      expect(await stored(), ".");

      // A backup from before the setting.
      await SWB.restorePrefsForTesting(backupPrefs());
      expect(Prefs.instance.decimalSeparator, isNull);
      expect(await stored(), isNull);

      await SWB.restorePrefsForTesting(backupPrefs({"decimalSeparator": "x"}));
      expect(Prefs.instance.decimalSeparator, isNull);
    });

    test("is stored, and tells its listeners", () async {
      final prefs = Prefs.instance;
      var notified = 0;
      void listener() => notified++;
      prefs.addListener(listener);
      addTearDown(() => prefs.removeListener(listener));

      prefs.decimalSeparator = ",";
      expect(prefs.decimalSeparator, ",");
      expect(await stored(), ",");
      expect(notified, 1);

      prefs.decimalSeparator = ",";
      expect(notified, 1);

      prefs.decimalSeparator = null;
      expect(prefs.decimalSeparator, isNull);
      expect(await stored(), isNull);
      expect(notified, 2);
    });

    test("takes nothing but a period or a comma", () async {
      final prefs = Prefs.instance;

      prefs.decimalSeparator = "x";

      expect(prefs.decimalSeparator, isNull);
    });
  });
}
