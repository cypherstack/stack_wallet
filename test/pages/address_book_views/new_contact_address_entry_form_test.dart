import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:platform/platform.dart';
import 'package:stackwallet/app_config.dart';
import 'package:stackwallet/models/isar/stack_theme.dart';
import 'package:stackwallet/pages/address_book_views/subviews/new_contact_address_entry_form.dart';
import 'package:stackwallet/providers/global/barcode_scanner_provider.dart';
import 'package:stackwallet/providers/ui/address_book_providers/address_entry_data_provider.dart';
import 'package:stackwallet/themes/coin_icon_provider.dart';
import 'package:stackwallet/themes/stack_colors.dart';
import 'package:stackwallet/themes/theme_providers.dart';
import 'package:stackwallet/utilities/clipboard_interface.dart';
import 'package:stackwallet/utilities/util.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';

import '../../sample_data/theme_json.dart';
import '../../utilities/fake_scanner.dart';
import '../send_view/support/fake_wallets.dart';
import '../send_view/support/send_view_cases.dart' show fieldText;
import '../send_view/support/send_view_harness.dart';

const _addressField = Key("addAddressBookEntryViewAddressField");
const _scanButton = Key("addAddressBookEntryScanQrButtonKey");
const _tokenRequest =
    "solana:$solAddress?spl-token=EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v";
const _tokenRefusal = "This payment request is for a token, not SOL";

void main() {
  late FakeScanner scanner;

  setUpAll(setUpSendViews);

  /// Pumps the form of a contact's address, with [coin] picked as its coin.
  Future<void> pump(WidgetTester tester, {CryptoCurrency? coin}) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final previousPlatform = Util.layoutPlatform;
    addTearDown(() => Util.layoutPlatform = previousPlatform);
    Util.layoutPlatform = FakePlatform(operatingSystem: "android");
    scanner = FakeScanner();
    final theme = StackTheme.fromJson(json: lightThemeJsonMap);
    final icon = File('test/sample_data/light/assets/dummy.svg').absolute.path;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          pBarcodeScanner.overrideWithValue(scanner),
          themeProvider.overrideWithProvider(StateProvider((ref) => theme)),
          for (final coin in AppConfig.coins)
            coinIconProvider(coin).overrideWithValue(icon),
        ],
        child: MaterialApp(
          theme: ThemeData(
            extensions: [StackColors.fromStackColorTheme(theme)],
          ),
          home: Scaffold(
            body: NewContactAddressEntryForm(id: 0, clipboard: FakeClipboard()),
          ),
        ),
      ),
    );
    ProviderScope.containerOf(
      tester.element(find.byType(NewContactAddressEntryForm)),
    ).read(addressEntryDataProvider(0)).coin = coin;
    await tester.pumpAndSettle();
  }

  Future<void> scan(WidgetTester tester, String content) async {
    scanner.rawContent = content;
    await tester.tap(find.byKey(_scanButton));
    await tester.pumpAndSettle();
  }

  testWithoutAnimation("a scanned payment request for the coin gives its "
      "address", (tester) async {
    await pump(tester, coin: Solana(CryptoCurrencyNetwork.main));
    await scan(tester, "solana:$solAddress?label=Bob");

    expect(fieldText(tester, _addressField), solAddress);
    expect(find.text("Invalid address"), findsNothing);
  });

  testWithoutAnimation("a scanned payment request the coin cannot be paid "
      "with shows why", (tester) async {
    await pump(tester, coin: Solana(CryptoCurrencyNetwork.main));
    await scan(tester, _tokenRequest);

    expect(fieldText(tester, _addressField), _tokenRequest);
    expect(find.text(_tokenRefusal), findsOneWidget);
    expect(find.text("Invalid address"), findsNothing);
  });

  testWithoutAnimation("the reason a scanned payment request is refused "
      "goes once the address is edited", (tester) async {
    await pump(tester, coin: Solana(CryptoCurrencyNetwork.main));
    await scan(tester, _tokenRequest);
    await tester.enterText(find.byKey(_addressField), "$_tokenRequest ");
    await tester.pumpAndSettle();

    expect(find.text(_tokenRefusal), findsNothing);
    expect(find.text("Invalid address"), findsOneWidget);
  });

  testWithoutAnimation("a scanned payment request that cannot be paid shows "
      "why before a coin is picked", (tester) async {
    await pump(tester);
    const request = "bitcoin:$btcAddress?req-pop=1";
    await scan(tester, request);

    expect(fieldText(tester, _addressField), request);
    expect(find.textContaining("This payment request"), findsOneWidget);
  });
}
