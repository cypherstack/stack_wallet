import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/pages/settings_views/global_settings_view/stack_backup_views/create_backup_view.dart';
import 'package:stackwallet/providers/global/wallets_provider.dart';
import 'package:stackwallet/services/wallets.dart';
import 'package:stackwallet/wallets/isar/providers/all_wallets_info_provider.dart';
import 'package:stackwallet/widgets/desktop/primary_button.dart';
import 'package:stackwallet/widgets/dialogs/basic_dialog.dart';

import '../../../support/wallet_opening_fakes.dart';
import '../../send_view/support/fake_wallets.dart';
import '../../send_view/support/send_view_harness.dart';

/// Its loading failed as a whole, before its wallets were listed.
class _UnlistedWallets extends FailedWallets {
  _UnlistedWallets() : super({});

  @override
  Object? get loadError => Exception("database unreadable");
}

/// Fills the backup form in, then asks for the backup.
Future<void> _askForBackup(WidgetTester tester, Type createButton) async {
  final fields = find.byType(TextField);
  tester.widget<TextField>(fields.first).controller!.text =
      Directory.systemTemp.path;
  await tester.enterText(fields.at(1), "passphrase");
  await tester.enterText(fields.at(2), "passphrase");
  await tester.pump();

  await tester.tap(find.widgetWithText(createButton, "Create backup"));
  await tester.pumpAndSettle();
}

void main() {
  setUpAll(setUpSendViews);

  for (final (desktop, layout, createButton) in [
    (false, "mobile", TextButton),
    (true, "desktop", PrimaryButton),
  ]) {
    for (final (answer, loading) in [
      ("Cancel", findsNothing),
      ("Continue", findsOneWidget),
    ]) {
      testWidgets("$answer on the wallets a backup leaves out "
          "($layout)", (tester) async {
        final wallet = FakeBitcoinWallet();
        // The backup reads the wallets of the app itself.
        Wallets.sharedInstance.failedWalletIds.add(wallet.walletId);
        addTearDown(Wallets.sharedInstance.failedWalletIds.clear);
        await pumpWithFailedWallet(
          tester,
          wallet: wallet,
          desktop: desktop,
          view: const CreateBackupView(),
        );
        await _askForBackup(tester, createButton);
        expect(find.textContaining(wallet.info.name), findsOneWidget);

        await tester.tap(
          find.descendant(
            of: find.byType(BasicDialog),
            matching: find.text(answer),
          ),
        );
        await tester.pump();

        expect(find.text("Encrypting backup"), loading);
        // A refusal is shown once the loading dialog closes, after one second
        // at least.
        await tester.pump(const Duration(seconds: 1));
        await tester.pump();
        expect(find.textContaining("left out"), findsNothing);
      });
    }

    testWidgets("a backup after a loading that listed no wallet asks before "
        "leaving them out ($layout)", (tester) async {
      await pumpSendView(
        tester,
        wallet: FakeBitcoinWallet(),
        desktop: desktop,
        view: const CreateBackupView(),
        overrides: [
          pWallets.overrideWithValue(_UnlistedWallets()),
          pAllWalletsInfo.overrideWithValue([]),
        ],
      );

      await _askForBackup(tester, createButton);
      expect(
        find.textContaining("The wallets could not be loaded"),
        findsOneWidget,
      );

      await tester.tap(
        find.descendant(
          of: find.byType(BasicDialog),
          matching: find.text("Cancel"),
        ),
      );
      await tester.pump();
      expect(find.text("Encrypting backup"), findsNothing);
    });
  }
}
