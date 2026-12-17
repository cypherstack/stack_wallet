import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/pages_desktop_specific/my_stack_view/wallet_view/sub_widgets/delete_wallet_keys_popup.dart';

import '../buy_flow/harness.dart';
import '../wallet_creation/drivers/desktop_driver.dart';
import 'steps.dart';

void main() {
  buyFlowTest('failed deletion returns to My Stack after confirmation', (
    t,
  ) async {
    await t.launch();
    final driver = DesktopDriver(t.ui);
    final app = await openWallet(t, driver);

    t.ui.stage = 'confirm deletion with unavailable storage';
    await openDesktopDeleteConfirmation(t);
    await expectFailedDeletion(
      t,
      app,
      driver,
      find.descendant(
        of: find.byType(ConfirmDelete),
        matching: find.text('Continue'),
      ),
    );
  });
}
