import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/pages_desktop_specific/my_stack_view/wallet_view/sub_widgets/delete_wallet_keys_popup.dart';

import '../buy_flow/harness.dart';
import '../wallet_creation/drivers/desktop_driver.dart';
import 'steps.dart';

void main() {
  buyFlowTest('a deleted wallet is no longer the current one', (t) async {
    await t.launch();
    final app = await openWallet(t, DesktopDriver(t.ui));

    t.ui.stage = 'delete the wallet';
    await openDesktopDeleteConfirmation(t);
    await t.ui.tapText('Continue', within: find.byType(ConfirmDelete));
    await expectLoggedOut(t, app);

    t.ui.stage = 'return to My Stack';
    await t.ui.tap(find.byKey(const ValueKey('myStack')));
  });
}
