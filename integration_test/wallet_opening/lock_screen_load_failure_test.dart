import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/db/hive/db.dart';

import '../buy_flow/harness.dart';
import '../wallet_creation/drivers/mobile_driver.dart';

void main() {
  buyFlowTest('a failed wallet loading shows its error after one PIN entry, '
      'then the app opens', (t) async {
    await t.launch();
    final driver = MobileDriver(t.ui);
    // The loading reads this list first.
    await DB.instance.hive
        .box<String>(DB.boxNameWalletsToDeleteOnStart)
        .close();

    t.ui.stage = 'unlock while the wallets cannot be loaded';
    t.showAppStartLockScreen();
    await driver.authenticate();
    await t.ui.waitFor(find.text('Wallets could not be loaded'));
    expect(driver.home, findsNothing);
    await t.ui.tapText('OK');

    await t.ui.waitFor(driver.home);
  }, phone: true);
}
