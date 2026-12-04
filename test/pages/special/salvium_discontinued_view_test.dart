import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:platform/platform.dart' as platform;
import 'package:stackwallet/models/isar/models/blockchain_data/address.dart';
import 'package:stackwallet/models/isar/stack_theme.dart';
import 'package:stackwallet/pages/pinpad_views/lock_screen_view.dart';
import 'package:stackwallet/pages/settings_views/wallet_settings_view/wallet_settings_wallet_settings/delete_wallet_warning_view.dart';
import 'package:stackwallet/pages/special/salvium_discontinued_view.dart';
import 'package:stackwallet/pages/wallet_view/wallet_view.dart';
import 'package:stackwallet/pages_desktop_specific/my_stack_view/wallet_view/desktop_wallet_view.dart';
import 'package:stackwallet/pages_desktop_specific/my_stack_view/wallet_view/sub_widgets/desktop_delete_wallet_dialog.dart';
import 'package:stackwallet/providers/global/prefs_provider.dart';
import 'package:stackwallet/route_generator.dart';
import 'package:stackwallet/services/wallets.dart';
import 'package:stackwallet/themes/stack_colors.dart';
import 'package:stackwallet/themes/theme_providers.dart';
import 'package:stackwallet/utilities/prefs.dart';
import 'package:stackwallet/utilities/stack_file_system.dart';
import 'package:stackwallet/utilities/util.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/isar/providers/wallet_info_provider.dart';
import 'package:stackwallet/wallets/wallet/impl/salvium_wallet.dart';
import 'package:stackwallet/widgets/desktop/primary_button.dart';
import 'package:stackwallet/widgets/desktop/secondary_button.dart';

import '../../sample_data/theme_json.dart';

const _walletId = 'old-salvium-wallet';

class _Wallet extends SalviumWallet {
  _Wallet() : super(CryptoCurrencyNetwork.main);

  @override
  String get walletId => _walletId;
}

// What the lock screen reads when it opens.
class _Prefs extends ChangeNotifier implements Prefs {
  @override
  bool get isInitialized => true;
  @override
  bool get autoPin => false;
  @override
  bool get useBiometrics => false;
  @override
  bool get randomizePIN => false;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  setUpAll(() => Wallets.sharedInstance.addWallet(_Wallet()));

  for (final desktop in [false, true]) {
    for (final viewOnly in [false, true]) {
      testWidgets('opening a Salvium wallet shows the discontinued notice '
          '(desktop: $desktop, view only: $viewOnly)', (tester) async {
        final oldPlatform = Util.layoutPlatform;
        final oldThemesDir = StackFileSystem.themesDir;
        Util.layoutPlatform = platform.FakePlatform(
          operatingSystem: desktop ? 'linux' : 'android',
        );
        StackFileSystem.themesDir = Directory('test/sample_data').absolute;
        // The test font is about twice as wide as the app's.
        tester.view.physicalSize = desktop
            ? const Size(1200, 800)
            : const Size(600, 1000);
        tester.view.devicePixelRatio = 1;
        addTearDown(() {
          Util.layoutPlatform = oldPlatform;
          StackFileSystem.themesDir = oldThemesDir;
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final theme = StackTheme.fromJson(json: lightThemeJsonMap);
        final info = WalletInfo(
          walletId: _walletId,
          name: 'Old Salvium wallet',
          mainAddressType: AddressType.cryptonote,
          coinName: 'salvium',
          otherDataJsonString: jsonEncode({
            WalletInfoKeys.isViewOnlyKey: viewOnly,
          }),
        );
        final navigator = GlobalKey<NavigatorState>();

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              pWalletInfo(_walletId).overrideWithValue(info),
              pWalletName(_walletId).overrideWithValue(info.name),
              prefsChangeNotifierProvider.overrideWithValue(_Prefs()),
              themeProvider.overrideWithProvider(StateProvider((_) => theme)),
            ],
            child: MaterialApp(
              navigatorKey: navigator,
              theme: ThemeData(
                extensions: [StackColors.fromStackColorTheme(theme)],
              ),
              onGenerateRoute: RouteGenerator.generateRoute,
              home: const SizedBox(),
            ),
          ),
        );
        // ignore: unawaited_futures
        navigator.currentState!.pushNamed(
          desktop ? DesktopWalletView.routeName : WalletView.routeName,
          arguments: _walletId,
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.byType(SalviumDiscontinuedView), findsOneWidget);
        expect(find.byType(WalletView), findsNothing);
        expect(find.byType(DesktopWalletView), findsNothing);
        expect(find.text('Old Salvium wallet'), findsOneWidget);
        expect(find.text('Salvium is no longer supported'), findsOneWidget);
        expect(
          find.widgetWithText(
            PrimaryButton,
            viewOnly ? 'Show keys' : 'Show recovery phrase',
          ),
          findsOneWidget,
        );

        // Deleting goes through the regular, authenticated delete wallet flow.
        await tester.tap(find.widgetWithText(SecondaryButton, 'Delete wallet'));
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));

        expect(tester.takeException(), isNull);
        if (desktop) {
          final dialog = tester.widget<DesktopDeleteWalletDialog>(
            find.byType(DesktopDeleteWalletDialog),
          );
          expect(dialog.walletId, _walletId);
        } else {
          final lockscreen = tester.widget<LockscreenView>(
            find.byType(LockscreenView),
          );
          expect(lockscreen.routeOnSuccess, DeleteWalletWarningView.routeName);
          expect(lockscreen.routeOnSuccessArguments, _walletId);
        }

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      });
    }
  }
}
