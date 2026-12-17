import '../buy_flow/harness.dart';
import '../wallet_creation/drivers/mobile_driver.dart';
import 'steps.dart';

void main() {
  buyFlowTest('a wallet left with the back button closes', (t) async {
    await t.launch();
    final driver = MobileDriver(t.ui);
    final app = await openWallet(t, driver);

    t.ui.stage = 'leave with the back button';
    await driver.backToHome();
    await expectLoggedOut(t, app);
  }, phone: true);
}
