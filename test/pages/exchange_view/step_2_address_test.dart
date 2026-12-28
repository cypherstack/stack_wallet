import 'package:decimal/decimal.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:platform/platform.dart';
import 'package:stackwallet/models/exchange/incomplete_exchange.dart';
import 'package:stackwallet/models/isar/exchange_cache/currency.dart';
import 'package:stackwallet/models/isar/stack_theme.dart';
import 'package:stackwallet/pages/exchange_view/exchange_step_views/step_2_view.dart';
import 'package:stackwallet/pages_desktop_specific/desktop_exchange/exchange_steps/step_scaffold.dart';
import 'package:stackwallet/pages_desktop_specific/desktop_exchange/exchange_steps/subwidgets/desktop_step_2.dart';
import 'package:stackwallet/providers/global/barcode_scanner_provider.dart';
import 'package:stackwallet/themes/stack_colors.dart';
import 'package:stackwallet/themes/theme_providers.dart';
import 'package:stackwallet/utilities/clipboard_interface.dart';
import 'package:stackwallet/utilities/enums/exchange_rate_type_enum.dart';
import 'package:stackwallet/utilities/util.dart';

import '../../sample_data/theme_json.dart';
import '../../utilities/fake_scanner.dart';
import '../send_view/support/fake_wallets.dart';
import '../send_view/support/send_view_cases.dart' show fieldText;
import '../send_view/support/send_view_harness.dart';

class _Currency implements Currency {
  _Currency(this.ticker);

  @override
  final String ticker;

  @override
  String get exchangeName => "exchange";

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

const _toField = Key("recipientExchangeStep2ViewAddressFieldKey");
const _refundField = Key("refundExchangeStep2ViewAddressFieldKey");
const _pasteButton = Key("sendViewPasteAddressFieldButtonKey");
const _scanButton = Key("sendViewScanQrButtonKey");

const _tokenRequest =
    "solana:$solAddress?spl-token=EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v";
const _tokenRefusal = "This payment request is for a token, not SOL";

void main() {
  late IncompleteExchangeModel model;
  late FakeScanner scanner;
  late FakeClipboard clipboard;

  setUpAll(setUpSendViews);

  setUp(() {
    // Bitcoin is sent, to receive Solana.
    model = IncompleteExchangeModel(
      sendCurrency: _Currency("BTC"),
      receiveCurrency: _Currency("SOL"),
      rateInfo: "",
      sendAmount: Decimal.one,
      receiveAmount: Decimal.one,
      rateType: ExchangeRateType.estimated,
      reversed: false,
      walletInitiated: false,
    );
    scanner = FakeScanner();
    clipboard = FakeClipboard();
  });

  Future<void> pump(WidgetTester tester, {required bool desktop}) async {
    tester.view.physicalSize = desktop
        ? const Size(1600, 1200)
        : const Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final previousPlatform = Util.layoutPlatform;
    addTearDown(() => Util.layoutPlatform = previousPlatform);
    Util.layoutPlatform = FakePlatform(
      operatingSystem: desktop ? "linux" : "android",
    );
    final theme = StackTheme.fromJson(json: lightThemeJsonMap);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          pBarcodeScanner.overrideWithValue(scanner),
          themeProvider.overrideWithProvider(StateProvider((ref) => theme)),
          desktopExchangeModelProvider.overrideWithProvider(
            ChangeNotifierProvider((_) => model),
          ),
        ],
        child: MaterialApp(
          theme: ThemeData(
            extensions: [StackColors.fromStackColorTheme(theme)],
          ),
          home: desktop
              ? Scaffold(
                  body: SingleChildScrollView(
                    child: DesktopStep2(
                      enableNextChanged: (_) {},
                      clipboard: clipboard,
                    ),
                  ),
                )
              : Step2View(model: model, clipboard: clipboard),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  /// Pastes [text] with the paste button of the recipient field, or of the
  /// refund field under it.
  Future<void> paste(
    WidgetTester tester,
    String text, {
    bool refund = false,
  }) async {
    await clipboard.setData(ClipboardData(text: text));
    final buttons = find.byKey(_pasteButton);
    await tester.ensureVisible(refund ? buttons.last : buttons.first);
    await tester.tap(refund ? buttons.last : buttons.first);
    await tester.pumpAndSettle();
  }

  for (final desktop in [false, true]) {
    final layout = desktop ? "desktop" : "mobile";

    testWithoutAnimation("a pasted payment request the recipient coin cannot "
        "be paid with shows why ($layout)", (tester) async {
      await pump(tester, desktop: desktop);
      await paste(tester, _tokenRequest);

      expect(fieldText(tester, _toField), _tokenRequest);
      expect(find.text(_tokenRefusal), findsOneWidget);

      await tester.enterText(find.byKey(_toField), solAddress);
      await tester.pumpAndSettle();

      expect(find.text(_tokenRefusal), findsNothing);
    });

    testWithoutAnimation("a pasted payment request for the refund coin "
        "gives its address ($layout)", (tester) async {
      await pump(tester, desktop: desktop);
      await paste(tester, "bitcoin:$btcAddress?amount=1\nThanks", refund: true);

      expect(fieldText(tester, _refundField), btcAddress);
      expect(model.refundAddress, btcAddress);
    });

    testWithoutAnimation("a pasted payment request refused for the refund "
        "coin shows why ($layout)", (tester) async {
      await pump(tester, desktop: desktop);
      await paste(tester, _litecoinRequest, refund: true);

      expect(fieldText(tester, _refundField), _litecoinRequest);
      expect(find.text("This payment request is for Litecoin"), findsOneWidget);
      expect(find.text(_tokenRefusal), findsNothing);
    });
  }

  testWithoutAnimation("a scanned payment request the recipient coin cannot "
      "be paid with shows why", (tester) async {
    await pump(tester, desktop: false);
    scanner.rawContent = _tokenRequest;
    await tester.tap(find.byKey(_scanButton).first);
    await tester.pumpAndSettle();

    expect(fieldText(tester, _toField), _tokenRequest);
    expect(find.text(_tokenRefusal), findsOneWidget);
  });

  testWithoutAnimation("a scanned payment request refused for the refund "
      "coin shows why", (tester) async {
    await pump(tester, desktop: false);
    scanner.rawContent = _litecoinRequest;
    await tester.ensureVisible(find.byKey(_scanButton).last);
    await tester.tap(find.byKey(_scanButton).last);
    await tester.pumpAndSettle();

    expect(fieldText(tester, _refundField), _litecoinRequest);
    expect(find.text("This payment request is for Litecoin"), findsOneWidget);
  });
}

const _litecoinRequest = "litecoin:ltc1qg42tkwuuxefutzxezdkdel39gfstuap288mfea";
