import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/db/hive/db.dart';
import 'package:stackwallet/utilities/prefs.dart';

import '../hive/hive_ce_test_utils.dart';

// This suite has a fresh Prefs singleton, just as the app does at startup.
void main() {
  test("reads the stored decimal separator at startup", () async {
    await setUpHiveCeTest();
    addTearDown(tearDownHiveCeTest);
    await DB.instance.hive.openBox<dynamic>(DB.boxNamePrefs);
    await DB.instance.put<dynamic>(
      boxName: DB.boxNamePrefs,
      key: "decimalSeparator",
      value: ",",
    );
    await Prefs.instance.init();
    expect(Prefs.instance.decimalSeparator, ",");
  });
}
