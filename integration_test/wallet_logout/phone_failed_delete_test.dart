import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import '../buy_flow/harness.dart';
import '../wallet_creation/drivers/mobile_driver.dart';
import 'steps.dart';

void main() {
  buyFlowTest('failed deletion returns home after confirmation', (t) async {
    await t.launch();
    final driver = MobileDriver(t.ui);
    final app = await openWallet(t, driver);

    t.ui.stage = 'open the deletion screen';
    await t.ui.tap(find.byKey(const Key('walletViewSettingsButton')));
    await t.ui.tapText('Wallet settings');
    await t.ui.tapText('Delete wallet');
    await t.ui.tapText('Delete');
    await driver.authenticate();
    await t.ui.tapText('View Backup Key');
    await t.ui.tapText('Continue');

    t.ui.stage = 'confirm deletion with unavailable storage';
    await expectFailedDeletion(t, app, driver, find.text('Ok'));
  }, phone: true);
}
