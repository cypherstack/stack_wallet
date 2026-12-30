import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/main.dart';
import 'package:stackwallet/pages/pinpad_views/create_pin_view.dart';
import 'package:stackwallet/pages/settings_views/global_settings_view/stack_backup_views/helpers/restore_create_backup.dart';
import 'package:stackwallet/pages/settings_views/global_settings_view/stack_backup_views/stack_backup_view.dart';
import 'package:stackwallet/pages/settings_views/global_settings_view/stack_backup_views/sub_views/stack_restore_progress_view.dart';
import 'package:stackwallet/providers/global/secure_store_provider.dart';
import 'package:stackwallet/providers/global/shopin_bit_service_provider.dart';
import 'package:stackwallet/providers/providers.dart';
import 'package:stackwallet/services/shopinbit/shopinbit_service.dart';
import 'package:stackwallet/services/wallets.dart';
import 'package:stackwallet/utilities/flutter_secure_storage_interface.dart';

import '../../../support/wallet_logout_fakes.dart' show FakeWallets;
import '../../send_view/support/fake_wallets.dart';
import '../../send_view/support/send_view_harness.dart';

class _ShopInBit extends Fake implements ShopInBitService {}

class _NoPin extends HarnessPrefs {
  @override
  bool get hasPin => false;
}

class _NavKey extends LabeledGlobalKey<NavigatorState> {
  _NavKey(this._context) : super(null);

  final BuildContext Function() _context;

  @override
  BuildContext? get currentContext => _context();
}

/// Opens the view of a restore over one that shows "File", which is over one
/// that shows "Backups".
Future<NavigatorState> _openRestore(
  WidgetTester tester, {
  required bool desktop,
  required Future<bool?> Function() end,
  required Future<bool> Function() cancel,
  void Function()? onWalletsRead,
}) async {
  late NavigatorState navigator;
  StackRestore? started;
  await pumpSendView(
    tester,
    wallet: FakeBitcoinWallet(),
    desktop: desktop,
    overrides: [
      pWallets.overrideWithProvider(
        Provider<Wallets>((_) {
          onWalletsRead?.call();
          return FakeWallets([]);
        }),
      ),
      secureStoreProvider.overrideWithValue(FakeSecureStorage()),
      pShopinBitService.overrideWithValue(_ShopInBit()),
      pNavKey.overrideWithValue(_NavKey(() => navigator.context)),
    ],
    prefs: _NoPin(),
    onGenerateRoute: (settings) => MaterialPageRoute<void>(
      settings: settings,
      builder: (_) => Text(settings.name!),
    ),
    view: Consumer(
      builder: (context, _, _) {
        navigator = Navigator.of(context);
        return const SizedBox();
      },
    ),
  );
  for (final (name, view) in [
    (StackBackupView.routeName, const Text("Backups")),
    ("file", const Text("File")),
    (
      "restore",
      Scaffold(
        body: StackRestoreProgressView(
          jsonString: '{"wallets": []}',
          restore: (_, _, _, _, {restore}) {
            started = restore;
            return end();
          },
          cancelRestore: (restore) async =>
              restore == started && await cancel(),
        ),
      ),
    ),
  ]) {
    unawaited(
      navigator.push(
        MaterialPageRoute<void>(
          settings: RouteSettings(name: name),
          builder: (_) => view,
        ),
      ),
    );
  }
  await tester.pumpAndSettle();
  return navigator;
}

void main() {
  setUpAll(setUpSendViews);

  testWidgets("a restore starts after Wallets.sharedInstance is set up", (
    tester,
  ) async {
    final calls = <String>[];
    await _openRestore(
      tester,
      desktop: false,
      onWalletsRead: () => calls.add("wallets"),
      end: () async {
        calls.add("restore");
        return true;
      },
      cancel: () async => false,
    );

    expect(calls, ["wallets", "restore"]);
  });

  final failure = find.text("Cancelling the restore failed");
  final tooLate = find.text("The restore was already complete");

  for (final (outcome, isReverted, message) in [
    ("that reverts the restore closes the", true, null),
    ("of a complete restore keeps the", false, tooLate),
    ("that fails keeps the", null, failure),
  ]) {
    for (final (layout, trigger) in [
      ("mobile", "button"),
      ("mobile", "back gesture"),
      ("desktop", "button"),
    ]) {
      final desktop = layout == "desktop";

      testWidgets("a cancellation $outcome view ($layout, $trigger)", (
        tester,
      ) async {
        final end = Completer<bool>();
        final navigator = await _openRestore(
          tester,
          desktop: desktop,
          end: () => end.future,
          cancel: () async {
            // A restore stopped by its cancellation ends with false.
            end.complete(isReverted == false);
            await end.future;
            return isReverted ?? (throw StateError("storage locked"));
          },
        );

        if (trigger == "button") {
          await tester.tap(find.text("Cancel restore process").last);
        } else {
          unawaited(navigator.maybePop());
        }
        await tester.pumpAndSettle();
        await tester.tap(find.text(desktop ? "Cancel anyway" : "Yes, cancel"));
        await tester.pumpAndSettle();

        expect(find.text("Cancelling restore. Please wait."), findsNothing);
        expect(
          find.byType(StackRestoreProgressView),
          message == null ? findsNothing : findsOneWidget,
        );
        expect(
          find.text(desktop ? "File" : "Backups"),
          message == null ? findsOneWidget : findsNothing,
        );
        expect(failure, message == failure ? findsOneWidget : findsNothing);
        expect(tooLate, message == tooLate ? findsOneWidget : findsNothing);
        if (message == null) return;

        await tester.tap(find.text("OK").last);
        await tester.pumpAndSettle();
        expect(message, findsNothing);
        expect(
          find.text("Cancel restore process"),
          message == failure ? findsWidgets : findsNothing,
        );
      });
    }
  }

  for (final (layout, answer) in [
    ("mobile", "Back"),
    ("desktop", "Keep restoring"),
  ]) {
    testWidgets('"$answer" keeps the restore ($layout)', (tester) async {
      var isCancelled = false;
      await _openRestore(
        tester,
        desktop: layout == "desktop",
        end: () => Completer<bool>().future,
        cancel: () async => isCancelled = true,
      );
      await tester.tap(find.text("Cancel restore process").last);
      await tester.pumpAndSettle();

      await tester.tap(find.text(answer));
      await tester.pumpAndSettle();

      expect(find.text(answer), findsNothing);
      expect(isCancelled, isFalse);
      expect(find.text("Cancel restore process"), findsWidgets);
    });
  }

  testWidgets("a backup file is refused while a restore is open", (
    tester,
  ) async {
    final navigator = await _openRestore(
      tester,
      desktop: false,
      end: () async => throw StateError("damaged"),
      cancel: () async => true,
    );
    final firstView = find.byType(Consumer, skipOffstage: false).first;
    final ref = tester.element(firstView) as WidgetRef;
    final message = find.text("Another restore is open");
    final nextView = find.text(CreatePinView.routeName);

    for (var i = 0; i < 2; i++) {
      unawaited(goToRestoreSWB(ref, "backup"));
      await tester.pumpAndSettle();
    }
    expect(message, findsOneWidget);
    await tester.tap(find.text("OK"));
    await tester.pumpAndSettle();
    expect(message, findsNothing);
    expect(nextView, findsNothing);

    // The view is closed but still mounted.
    navigator.pop();
    unawaited(goToRestoreSWB(ref, "backup"));
    await tester.pumpAndSettle();
    expect(message, findsNothing);
    expect(nextView, findsOneWidget);

    // The view is open but not built yet.
    unawaited(
      navigator.push(
        MaterialPageRoute<void>(
          builder: (_) => StackRestoreProgressView(
            jsonString: "{}",
            restore: (_, _, _, _, {restore}) => Completer<bool>().future,
          ),
        ),
      ),
    );
    unawaited(goToRestoreSWB(ref, "backup"));
    await tester.pumpAndSettle();
    expect(message, findsOneWidget);
    await tester.tap(find.text("OK"));
    await tester.pumpAndSettle();

    navigator
      ..pop()
      ..pop();
    await tester.pumpAndSettle();
    expect(nextView, findsNothing);
    unawaited(goToRestoreSWB(ref, "backup"));
    await tester.pumpAndSettle();
    expect(message, findsNothing);
    expect(nextView, findsOneWidget);
  });

  test("the app handles the path of an opened backup file itself", () async {
    final app = const MaterialAppWithTheme().createState();

    final isHandled = await (app as WidgetsBindingObserver)
        .didPushRouteInformation(
          RouteInformation(uri: Uri.parse("content://files/backup.swb")),
        );

    expect(isHandled, isTrue);
  });

  for (final (layout, done) in [("mobile", "OK"), ("desktop", "Done")]) {
    testWidgets("a complete restore shows its result ($layout)", (
      tester,
    ) async {
      await _openRestore(
        tester,
        desktop: layout == "desktop",
        end: () async => true,
        cancel: () async => false,
      );

      expect(find.text(done), findsOneWidget);
      expect(find.text("Cancel restore process"), findsNothing);
    });
  }

  for (final layout in ["mobile", "desktop"]) {
    for (final (outcome, isReverted) in [("ends", true), ("fails", false)]) {
      testWidgets(
        "a cancellation that $outcome under the lock screen leaves it "
        "on top ($layout)",
        (tester) async {
          final cancellation = Completer<bool>();
          final navigator = await _openRestore(
            tester,
            desktop: layout == "desktop",
            end: () async => throw StateError("damaged backup"),
            cancel: () => cancellation.future,
          );
          await tester.tap(find.text("Cancel restore process").last);
          await tester.pumpAndSettle();
          await tester.tap(
            find.text(layout == "desktop" ? "Cancel anyway" : "Yes, cancel"),
          );
          await tester.pump(const Duration(seconds: 1));
          expect(find.text("Cancelling restore. Please wait."), findsOneWidget);
          unawaited(
            navigator.push(
              MaterialPageRoute<void>(builder: (_) => const Text("Locked")),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(seconds: 1));

          isReverted
              ? cancellation.complete(true)
              : cancellation.completeError(StateError("storage locked"));
          await tester.pump();
          await tester.pump(const Duration(seconds: 1));
          expect(find.text("Locked"), findsOneWidget);

          navigator.pop();
          await tester.pumpAndSettle();
          expect(find.text("Cancelling restore. Please wait."), findsNothing);
          expect(
            find.text(layout == "desktop" ? "File" : "Backups"),
            isReverted ? findsOneWidget : findsNothing,
          );
          expect(failure, isReverted ? findsNothing : findsOneWidget);
        },
      );
    }
  }
}
