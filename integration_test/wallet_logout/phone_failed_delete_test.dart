import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/providers/global/active_wallet_provider.dart';

import '../buy_flow/harness.dart';
import '../wallet_creation/drivers/mobile_driver.dart';
import 'steps.dart';

void main() {
  buyFlowTest('a wallet whose deletion failed can be left', (t) async {
    await t.launch();
    final driver = MobileDriver(t.ui);
    final app = await openWallet(t, driver);

    t.ui.stage = 'fail the deletion';
    await failDeletion(t, app);

    t.ui.stage = 'leave with the back button';
    await driver.backToHome();
    expect(app.read(currentWalletIdProvider), isNull);
  }, phone: true);
}
