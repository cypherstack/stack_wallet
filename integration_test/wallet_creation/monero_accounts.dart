import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/pages/wallet_view/sub_widgets/wallet_accounts.dart';
import 'package:stackwallet/services/wallets.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';
import 'package:stackwallet/wallets/wallet/wallet_mixin_interfaces/accounts_interface.dart';

import 'drivers/platform_driver.dart';
import 'ui.dart';

/// Extend the empty, disposable wallet scenario only after it has passed the
/// original create, restart, root address and recovery identity checks.
Future<void> checkMoneroAccounts(
  TestUI ui,
  PlatformDriver driver,
  Wallet wallet,
  String original,
) async {
  ui.stage = 'monero: create secondary account';
  final session = (wallet as AccountsInterface).accountSession;
  final initialCount = Wallets.sharedInstance.wallets.length;
  expect(session.accounts.length, 1);
  await ui.tap(find.byType(WalletAccountSelector).first);
  await ui.tapText('Create account');
  await ui.enter(
    find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(TextFormField),
    ),
    'Travel',
  );
  await ui.tapText('Create');
  await ui.until(
    () => session.accounts.length == 2 && session.selected?.label == 'Travel',
    'second account',
  );
  await ui.tapText('All accounts');
  await ui.until(() => session.source == null, 'overview');
  expect(await wallet.getCurrentReceivingAddress(), isNull);
  await ui.tap(find.byType(WalletAccountSelector).first);
  await ui.tapText('Travel (#1)');
  await ui.until(() => session.selected?.label == 'Travel', 'select account');
  final next = (await wallet.getCurrentReceivingAddress())!.value;
  expect(next.isNotEmpty && next != original, isTrue);
  expect(wallet.info.cachedReceivingAddress.isEmpty, isTrue);
  expect(Wallets.sharedInstance.wallets.length, initialCount);
  await driver.verifyReceiveAddress(wallet, next);
}
