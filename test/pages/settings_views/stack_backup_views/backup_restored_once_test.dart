import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/pages/settings_views/global_settings_view/stack_backup_views/restore_from_encrypted_string_view.dart';
import 'package:stackwallet/pages/settings_views/global_settings_view/stack_backup_views/restore_from_file_view.dart';
import 'package:stackwallet/pages_desktop_specific/password/forgotten_passphrase_restore_from_swb.dart';

import '../../send_view/support/fake_wallets.dart';
import '../../send_view/support/send_view_harness.dart';

void main() {
  setUpAll(setUpSendViews);

  for (final (name, view, desktop) in [
    ("opened file", const RestoreFromEncryptedStringView(encrypted: ""), false),
    ("chosen file", const RestoreFromFileView(), false),
    ("chosen file on desktop", const RestoreFromFileView(), true),
    ("forgotten passphrase", const ForgottenPassphraseRestoreFromSWB(), true),
  ]) {
    testWidgets("a double tap decrypts a backup once, and a failure allows "
        "another try: $name", (tester) async {
      final directory = Directory.systemTemp.createTempSync();
      addTearDown(() => directory.deleteSync(recursive: true));
      final file = File("${directory.path}/backup.swb")..writeAsStringSync("");
      await pumpSendView(
        tester,
        wallet: FakeBitcoinWallet(),
        desktop: desktop,
        view: view,
      );
      final button = find.text("Restore");
      final dialog = find.textContaining("Decrypting");

      Future<void> fillIn(String text) async {
        final fields = find.byType(TextField);
        for (final field in tester.widgetList<TextField>(fields)) {
          field.controller!.text = text;
          field.onChanged?.call(text);
        }
        // Some views wait for an open keyboard to close. A second tap during
        // this wait must be ignored too.
        await tester.showKeyboard(fields.last);
      }

      Future<void> waitFor(Finder finder) async {
        for (var i = 0; i < 100 && finder.evaluate().isEmpty; i++) {
          await tester.pump(const Duration(milliseconds: 100));
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
        }
        expect(finder, findsOneWidget);
      }

      if (view is! RestoreFromEncryptedStringView) {
        await fillIn("${file.path} missing");
        await tester.tap(button);
        await waitFor(find.text("Backup file does not exist"));
        await tester.pumpAndSettle(const Duration(seconds: 5));
      }

      await fillIn(file.path);
      await tester.tap(button);
      await tester.tap(button);
      await waitFor(dialog);
      await waitFor(find.text("Failed to decrypt backup file"));
      await tester.pumpAndSettle(const Duration(seconds: 5));

      await fillIn(file.path);
      await tester.tap(button);
      await waitFor(dialog);
    });
  }
}
