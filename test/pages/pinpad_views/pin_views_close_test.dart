import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/pages/pinpad_views/create_pin_view.dart';
import 'package:stackwallet/pages/pinpad_views/lock_screen_view.dart';
import 'package:stackwallet/providers/global/secure_store_provider.dart';
import 'package:stackwallet/utilities/flutter_secure_storage_interface.dart';
import 'package:stackwallet/widgets/custom_buttons/app_bar_icon_button.dart';
import 'package:stackwallet/widgets/custom_pin_put/pin_keyboard.dart';

import '../send_view/support/fake_wallets.dart';
import '../send_view/support/send_view_harness.dart';

class _Prefs extends HarnessPrefs {
  @override
  bool get isInitialized => true;

  @override
  int lastUnlocked = 0;

  @override
  bool useBiometrics = false;

  // In debug mode, a second PIN creation fails once a PIN is set.
  @override
  bool get hasPin => false;

  @override
  set hasPin(bool _) {}

  @override
  bool get autoPin => false;

  @override
  bool get randomizePIN => false;
}

void main() {
  setUpAll(setUpSendViews);

  final arrow = find.byType(AppBarBackButton);
  final submitKey = find.byType(SubmitKey);

  for (final (taps, first, second) in [
    ("two taps on its arrow", arrow, arrow),
    ("a tap on its submit key, then its arrow", submitKey, arrow),
    ("two taps on its submit key", submitKey, submitKey),
  ]) {
    for (final (name, view) in [
      (
        "PIN",
        LockscreenView(
          showBackButton: true,
          // After a tap on the arrow, an unlock must be ignored. Here it would
          // throw, as no route is named "".
          popOnSuccess: second == submitKey,
          routeOnSuccess: "",
          biometricsAuthenticationTitle: "",
          biometricsLocalizedReason: "",
          biometricsCancelButtonString: "",
        ),
      ),
      ("new PIN", const CreatePinView(popOnSuccess: true)),
    ]) {
      for (final (speed, testView) in [
        ("with", testWidgets),
        ("without", testWithoutAnimation),
      ]) {
        testView("only the $name view closes after $taps, $speed "
            "animations", (tester) async {
          final secrets = FakeSecureStorage();
          await secrets.write(key: kPinKey, value: "1111");
          await pumpSendView(
            tester,
            wallet: FakeBitcoinWallet(),
            desktop: false,
            overrides: [secureStoreProvider.overrideWithValue(secrets)],
            prefs: _Prefs(),
            view: const Text("Home"),
          );
          final navigator = Navigator.of(tester.element(find.text("Home")));
          for (final page in [const Text("Settings"), view]) {
            unawaited(
              navigator.push(MaterialPageRoute<void>(builder: (_) => page)),
            );
          }
          await tester.pumpAndSettle();
          Future<void> enterPin() async {
            for (var i = 0; i < 4; i++) {
              await tester.tap(find.widgetWithText(NumberKey, "1"));
            }
            await tester.pumpAndSettle();
          }

          await enterPin();
          if (view is CreatePinView) {
            await tester.tap(submitKey);
            await tester.pumpAndSettle();
            await enterPin();
          }

          // Most of these taps take effect after a delay. Without animations,
          // the pause and the short steps let the view be removed before the
          // last delay ends.
          await tester.tap(first);
          await tester.pump(const Duration(milliseconds: 20));
          await tester.tap(second);
          for (var i = 0; i < 30; i++) {
            await tester.pump(const Duration(milliseconds: 10));
          }
          await tester.pumpAndSettle();

          expect(arrow, findsNothing);
          expect(find.text("Settings"), findsOneWidget);
        });
      }
    }
  }
}
