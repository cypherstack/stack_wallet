import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import '../buy_flow/harness.dart';
import '../wallet_creation/drivers/desktop_driver.dart';
import 'steps.dart';

void main() {
  buyFlowTest('a wallet left through the menu closes', (t) async {
    await t.launch();
    final app = await openWallet(t, DesktopDriver(t.ui));

    t.ui.stage = 'leave through the menu';
    await t.ui.tap(find.byKey(const ValueKey('myStack')));
    await expectLoggedOut(t, app);
  });
}
