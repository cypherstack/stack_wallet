import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:platform/platform.dart' as platform;
import 'package:stackwallet/models/isar/models/address_label.dart';
import 'package:stackwallet/models/isar/stack_theme.dart';
import 'package:stackwallet/pages_desktop_specific/my_stack_view/wallet_view/sub_widgets/desktop_receive.dart';
import 'package:stackwallet/providers/global/wallets_provider.dart';
import 'package:stackwallet/providers/ui/preview_tx_button_state_provider.dart';
import 'package:stackwallet/providers/wallet/address_label_provider.dart';
import 'package:stackwallet/services/wallets.dart';
import 'package:stackwallet/themes/stack_colors.dart';
import 'package:stackwallet/themes/theme_providers.dart';
import 'package:stackwallet/utilities/enums/slatepack_method.dart';
import 'package:stackwallet/utilities/util.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/isar/providers/wallet_info_provider.dart';
import 'package:stackwallet/wallets/wallet/impl/epiccash_wallet.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';
import 'package:stackwallet/widgets/desktop/primary_button.dart';
import 'package:stackwallet/widgets/qr.dart';
import 'package:stackwallet/widgets/slatepack_method_toggle.dart';

import '../../sample_data/theme_json.dart';

const _walletId = 'desktop-slatepack-wallet';
const _address = 'esZrAddressThatMustNotAppearInSlatepackMode';

final _addressLabel = pAddressLabel((walletId: _walletId, address: _address))
    .overrideWithValue(
      AddressLabel(
        walletId: _walletId,
        addressString: _address,
        value: 'Trading',
        tags: null,
      ),
    );

class _Wallet extends EpiccashWallet {
  _Wallet(this._info) : super(CryptoCurrencyNetwork.main);

  final WalletInfo _info;

  @override
  String get walletId => _info.walletId;

  @override
  WalletInfo get info => _info;
}

/// As a Grin wallet: its receive QR is the bare address.
class _RawQrWallet extends _Wallet {
  _RawQrWallet(super._info);

  @override
  bool get receiveQrIsRawAddress => true;
}

class _Wallets extends Fake implements Wallets {
  _Wallets(this.wallet);

  final Wallet wallet;

  @override
  Wallet getWallet(String walletId) => wallet;
}

void main() {
  testWidgets('slatepack mode replaces the desktop address and QR', (
    tester,
  ) async {
    final previousPlatform = Util.layoutPlatform;
    final previousWidth = Util.screenWidth;
    Util.layoutPlatform = platform.FakePlatform(operatingSystem: 'linux');
    Util.screenWidth = 1400;
    addTearDown(() {
      Util.layoutPlatform = previousPlatform;
      Util.screenWidth = previousWidth;
    });

    final info = WalletInfo.createNew(
      coin: Epiccash(CryptoCurrencyNetwork.main),
      name: 'Epic Cash',
      walletIdOverride: _walletId,
    ).copyWith(cachedReceivingAddress: _address);
    final wallet = _Wallet(info);
    final theme = StackTheme.fromJson(json: lightThemeJsonMap);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          pWallets.overrideWithValue(_Wallets(wallet)),
          pWalletInfo(_walletId).overrideWithValue(info),
          pWalletReceivingAddress(_walletId).overrideWithValue(_address),
          _addressLabel,
          pSelectedSlatepackMethod(_walletId).overrideWithProvider(
            StateProvider<SlatepackMethod?>((ref) => SlatepackMethod.slatepack),
          ),
          themeProvider.overrideWithProvider(
            StateProvider<StackTheme>((ref) => theme),
          ),
        ],
        child: MaterialApp(
          theme: ThemeData(
            extensions: [StackColors.fromStackColorTheme(theme)],
          ),
          home: const Scaffold(
            body: SizedBox(
              width: 520,
              child: DesktopReceive(walletId: _walletId),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Import Slate'), findsNWidgets(2));
    expect(find.text('Enter Slate JSON'), findsOneWidget);
    expect(find.text(_address), findsNothing);
    expect(find.text('Trading'), findsNothing);
    expect(find.text('Create new QR code'), findsNothing);
    expect(find.byType(QR), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'desktop receive preserves pasted slatepack text across mode switches',
    (tester) async {
      final previousPlatform = Util.layoutPlatform;
      final previousWidth = Util.screenWidth;
      Util.layoutPlatform = platform.FakePlatform(operatingSystem: 'linux');
      Util.screenWidth = 1400;
      addTearDown(() {
        Util.layoutPlatform = previousPlatform;
        Util.screenWidth = previousWidth;
      });
      tester.view.physicalSize = const Size(1400, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final info = WalletInfo.createNew(
        coin: Epiccash(CryptoCurrencyNetwork.main),
        name: 'Epic Cash',
        walletIdOverride: _walletId,
      ).copyWith(cachedReceivingAddress: _address);
      final wallet = _Wallet(info);
      final theme = StackTheme.fromJson(json: lightThemeJsonMap);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            pWallets.overrideWithValue(_Wallets(wallet)),
            pWalletInfo(_walletId).overrideWithValue(info),
            pWalletReceivingAddress(_walletId).overrideWithValue(_address),
            _addressLabel,
            pSelectedSlatepackMethod(_walletId).overrideWithProvider(
              StateProvider<SlatepackMethod?>(
                (ref) => SlatepackMethod.slatepack,
              ),
            ),
            themeProvider.overrideWithProvider(
              StateProvider<StackTheme>((ref) => theme),
            ),
          ],
          child: MaterialApp(
            theme: ThemeData(
              extensions: [StackColors.fromStackColorTheme(theme)],
            ),
            home: const Scaffold(
              body: SingleChildScrollView(
                child: SizedBox(
                  width: 520,
                  child: DesktopReceive(walletId: _walletId),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      const pasted = '{"id":"keep-me"}';
      await tester.enterText(
        find.byKey(const Key('slatepackInputField')),
        pasted,
      );
      await tester.pump();
      expect(
        tester.widget<PrimaryButton>(find.byType(PrimaryButton)).enabled,
        isTrue,
      );

      // Toggle from Slate -> Automatic, then back to Slate.
      await tester.tap(find.byType(SlatepackMethodToggle));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('slatepackInputField')), findsNothing);
      expect(find.text(_address), findsOneWidget);
      expect(find.text('Trading'), findsOneWidget);
      expect(find.byType(QR), findsOneWidget);

      await tester.tap(find.byType(SlatepackMethodToggle));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('slatepackInputField')), findsOneWidget);
      expect(find.text(pasted), findsOneWidget);
      expect(find.text('Trading'), findsNothing);
      expect(
        tester.widget<PrimaryButton>(find.byType(PrimaryButton)).enabled,
        isTrue,
      );
      expect(tester.takeException(), isNull);
    },
  );

  for (final raw in [false, true]) {
    testWidgets(
      raw
          ? 'a bare address QR offers no payment URI QR codes'
          : 'a URI QR offers more payment URI QR codes',
      (tester) async {
        final previousPlatform = Util.layoutPlatform;
        final previousWidth = Util.screenWidth;
        Util.layoutPlatform = platform.FakePlatform(operatingSystem: 'linux');
        Util.screenWidth = 1400;
        addTearDown(() {
          Util.layoutPlatform = previousPlatform;
          Util.screenWidth = previousWidth;
        });
        tester.view.physicalSize = const Size(1400, 1200);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final info = WalletInfo.createNew(
          coin: Epiccash(CryptoCurrencyNetwork.main),
          name: 'Epic Cash',
          walletIdOverride: _walletId,
        ).copyWith(cachedReceivingAddress: _address);
        final wallet = raw ? _RawQrWallet(info) : _Wallet(info);
        final theme = StackTheme.fromJson(json: lightThemeJsonMap);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              pWallets.overrideWithValue(_Wallets(wallet)),
              pWalletInfo(_walletId).overrideWithValue(info),
              pWalletReceivingAddress(_walletId).overrideWithValue(_address),
              _addressLabel,
              pSelectedSlatepackMethod(_walletId).overrideWithProvider(
                StateProvider<SlatepackMethod?>((ref) => null),
              ),
              themeProvider.overrideWithProvider(
                StateProvider<StackTheme>((ref) => theme),
              ),
            ],
            child: MaterialApp(
              theme: ThemeData(
                extensions: [StackColors.fromStackColorTheme(theme)],
              ),
              home: const Scaffold(
                body: SingleChildScrollView(
                  child: SizedBox(
                    width: 520,
                    child: DesktopReceive(walletId: _walletId),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final qr = tester.widget<QR>(find.byType(QR));
        expect(qr.data == _address, raw);
        expect(
          find.text('Create new QR code'),
          raw ? findsNothing : findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      },
    );
  }
}
