import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/pages_desktop_specific/my_stack_view/wallet_view/sub_widgets/delete_wallet_keys_popup.dart';
import 'package:stackwallet/pages_desktop_specific/my_stack_view/wallet_view/sub_widgets/desktop_delete_wallet_dialog.dart';
import 'package:stackwallet/pages_desktop_specific/my_stack_view/wallet_view/sub_widgets/wallet_options_button.dart';

import '../buy_flow/harness.dart';
import '../wallet_creation/drivers/desktop_driver.dart';
import 'steps.dart';

void main() {
  buyFlowTest('a deleted wallet is no longer the current one', (t) async {
    await t.launch();
    final app = await openWallet(t, DesktopDriver(t.ui));

    t.ui.stage = 'delete the wallet';
    await t.ui.tap(find.byType(WalletOptionsButton));
    await t.ui.tapText('Delete wallet');
    await t.ui.enter(
      find.byKey(const Key('desktopDeleteWalletPasswordFieldKey')),
      testPassword,
    );
    await t.ui.tapText(
      'Continue',
      within: find.byType(DesktopDeleteWalletDialog),
    );
    await t.ui.tapText('View Backup Key');
    await t.ui.tapText('Continue', within: find.byType(DeleteWalletKeysPopup));
    await t.ui.tapText('Continue', within: find.byType(ConfirmDelete));
    await expectLoggedOut(t, app);

    t.ui.stage = 'return to My Stack';
    await t.ui.tap(find.byKey(const ValueKey('myStack')));
  });
}
