import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:platform/platform.dart' as platform;
import 'package:stackwallet/models/isar/stack_theme.dart';
import 'package:stackwallet/models/slatepack_models.dart';
import 'package:stackwallet/pages/slatepack/slatepack_view.dart';
import 'package:stackwallet/providers/global/wallets_provider.dart';
import 'package:stackwallet/themes/stack_colors.dart';
import 'package:stackwallet/themes/theme_providers.dart';
import 'package:stackwallet/utilities/amount/amount.dart';
import 'package:stackwallet/utilities/amount/amount_formatter.dart';
import 'package:stackwallet/utilities/amount/amount_unit.dart';
import 'package:stackwallet/utilities/stack_file_system.dart';
import 'package:stackwallet/utilities/util.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/wallet/impl/epiccash_wallet.dart';
import 'package:stackwallet/widgets/background.dart';
import 'package:stackwallet/widgets/desktop/primary_button.dart';

import '../../sample_data/theme_json.dart';
import '../../wallets/support/xelis_test_fakes.dart';

/// Epic Cash wallet whose inspection waits for [gate] and then reports a
/// finalized slate, which the import flow answers with a plain message.
class _SlowWallet extends EpiccashWallet {
  _SlowWallet({this.state = SlateState.s3, this.receiveResponse})
    : super(CryptoCurrencyNetwork.main);

  final SlateState state;
  final SlatepackResult? receiveResponse;
  final gate = Completer<void>();
  int inspections = 0;

  @override
  Future<SlateInspection> inspectSlatepack(String armored) async {
    inspections++;
    await gate.future;
    return SlateInspection(
      state: state,
      slateId: "test-slate",
      slateJson: "{}",
      amount: Amount(rawValue: BigInt.from(100), fractionDigits: 8),
      fee: Amount(rawValue: BigInt.one, fractionDigits: 8),
    );
  }

  @override
  Future<({Amount amount, Amount fee, bool isSend, bool isCancelled})?>
  localTxForSlate(String slateId) async => null;

  @override
  Future<SlatepackResult> receiveSlatepack(SlateInspection inspection) async =>
      receiveResponse ?? SlatepackResult(success: false, error: "unused");
}

void main() {
  testWidgets("Continue starts one import however often it is pressed", (
    tester,
  ) async {
    final previousPlatform = Util.layoutPlatform;
    Util.layoutPlatform = platform.FakePlatform(operatingSystem: 'android');
    addTearDown(() => Util.layoutPlatform = previousPlatform);
    tester.view.physicalSize = const Size(1400, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    // The phone layout closes the keyboard and waits a moment before it
    // starts the import, which is when a second press can get in.
    final previousWidth = Util.screenWidth;
    Util.screenWidth = 400;
    addTearDown(() => Util.screenWidth = previousWidth);
    final previousThemes = StackFileSystem.themesDir;
    StackFileSystem.themesDir = Directory("test/sample_data").absolute;
    addTearDown(() => StackFileSystem.themesDir = previousThemes);
    final wallet = _SlowWallet();
    final theme = StackTheme.fromJson(json: lightThemeJsonMap);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          pWallets.overrideWithValue(ConfirmationWallets(wallet)),
          themeProvider.overrideWithProvider(StateProvider((ref) => theme)),
        ],
        child: MaterialApp(
          theme: ThemeData(
            extensions: [StackColors.fromStackColorTheme(theme)],
          ),
          home: const Scaffold(body: SlatepackView(walletId: "wallet-1")),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.descendant(of: find.byType(AppBar), matching: find.text("Slate")),
      findsOneWidget,
    );

    PrimaryButton button() =>
        tester.widget<PrimaryButton>(find.byType(PrimaryButton));

    expect(button().enabled, isFalse);
    await tester.enterText(find.byType(TextField), "{}");
    await tester.pump();
    expect(button().enabled, isTrue);

    // The second press lands before a frame has disabled the button, the
    // third while the keyboard is still closing.
    await tester.tap(find.text("Continue"));
    await tester.tap(find.text("Continue"), warnIfMissed: false);
    await tester.pump(const Duration(milliseconds: 20));
    expect(button().enabled, isFalse);
    await tester.tap(find.text("Continue"), warnIfMissed: false);

    // Keyboard delay, loading overlay delay, then the inspection.
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 400));
    expect(wallet.inspections, 1);

    wallet.gate.complete();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text("Already finalized"), findsOneWidget);
    await tester.tap(find.text("OK"));
    await tester.pump(const Duration(milliseconds: 400));

    expect(wallet.inspections, 1);
    // Nothing was acted on, so the text stays and Continue works again.
    expect(find.text("{}"), findsOneWidget);
    expect(button().enabled, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets("desktop layout omits Scaffold and clears input when done", (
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
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final previousThemes = StackFileSystem.themesDir;
    StackFileSystem.themesDir = Directory("test/sample_data").absolute;
    addTearDown(() => StackFileSystem.themesDir = previousThemes);

    final wallet = _SlowWallet(
      state: SlateState.s1,
      receiveResponse: SlatepackResult(
        success: true,
        slatepack: '{"response": true}',
        slateId: "test-slate",
        state: SlateState.s2,
      ),
    )..gate.complete();
    final theme = StackTheme.fromJson(json: lightThemeJsonMap);
    final coin = wallet.cryptoCurrency;

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          pWallets.overrideWithValue(ConfirmationWallets(wallet)),
          themeProvider.overrideWithProvider(StateProvider((ref) => theme)),
          pAmountFormatter(coin).overrideWithValue(
            AmountFormatter(
              unit: AmountUnit.normal,
              locale: "en_US",
              coin: coin,
              maxDecimals: coin.fractionDigits,
            ),
          ),
        ],
        child: MaterialApp(
          theme: ThemeData(
            extensions: [StackColors.fromStackColorTheme(theme)],
          ),
          home: const Scaffold(
            body: SizedBox(
              width: 600,
              height: 600,
              child: SlatepackView(walletId: "wallet-1"),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(Background), findsNothing);
    expect(find.byType(AppBar), findsNothing);

    await tester.enterText(find.byType(TextField), "{}");
    await tester.pump();
    await tester.tap(find.text("Continue"));
    await tester.pumpAndSettle();

    expect(find.text("Receive slate"), findsOneWidget);
    await tester.tap(find.text("Receive"));
    await tester.pumpAndSettle();
    expect(find.text("Response Slate"), findsOneWidget);
    await tester.tap(find.text("Done"));
    await tester.pumpAndSettle();

    // Acting on the slate cleared the input and disabled Continue.
    expect(find.text("{}"), findsNothing);
    expect(
      tester.widget<PrimaryButton>(find.byType(PrimaryButton)).enabled,
      isFalse,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets("clearing input during the unfocus delay cancels import", (
    tester,
  ) async {
    final previousPlatform = Util.layoutPlatform;
    Util.layoutPlatform = platform.FakePlatform(operatingSystem: 'android');
    addTearDown(() => Util.layoutPlatform = previousPlatform);
    tester.view.physicalSize = const Size(1400, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final previousWidth = Util.screenWidth;
    Util.screenWidth = 400;
    addTearDown(() => Util.screenWidth = previousWidth);
    final previousThemes = StackFileSystem.themesDir;
    StackFileSystem.themesDir = Directory("test/sample_data").absolute;
    addTearDown(() => StackFileSystem.themesDir = previousThemes);

    final wallet = _SlowWallet()..gate.complete();
    final theme = StackTheme.fromJson(json: lightThemeJsonMap);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          pWallets.overrideWithValue(ConfirmationWallets(wallet)),
          themeProvider.overrideWithProvider(StateProvider((ref) => theme)),
        ],
        child: MaterialApp(
          theme: ThemeData(
            extensions: [StackColors.fromStackColorTheme(theme)],
          ),
          home: const Scaffold(body: SlatepackView(walletId: "wallet-1")),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final field = find.byKey(const Key("slatepackInputField"));
    await tester.tap(field);
    await tester.enterText(field, "{}");
    await tester.pump();

    await tester.tap(find.text("Continue"));
    await tester.pump(const Duration(milliseconds: 20));
    await tester.tap(find.byKey(const Key("slatepackClearButton")));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pumpAndSettle();

    expect(wallet.inspections, 0);
    expect(find.text("Could not read slate"), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets("desktop SlatepackView completes inside a nested navigator", (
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
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final previousThemes = StackFileSystem.themesDir;
    StackFileSystem.themesDir = Directory("test/sample_data").absolute;
    addTearDown(() => StackFileSystem.themesDir = previousThemes);

    final wallet = _SlowWallet(
      state: SlateState.s1,
      receiveResponse: SlatepackResult(
        success: true,
        slatepack: '{"response": true}',
        slateId: "test-slate",
        state: SlateState.s2,
      ),
    )..gate.complete();
    final theme = StackTheme.fromJson(json: lightThemeJsonMap);
    final coin = wallet.cryptoCurrency;

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          pWallets.overrideWithValue(ConfirmationWallets(wallet)),
          themeProvider.overrideWithProvider(StateProvider((ref) => theme)),
          pAmountFormatter(coin).overrideWithValue(
            AmountFormatter(
              unit: AmountUnit.normal,
              locale: "en_US",
              coin: coin,
              maxDecimals: coin.fractionDigits,
            ),
          ),
        ],
        child: MaterialApp(
          theme: ThemeData(
            extensions: [StackColors.fromStackColorTheme(theme)],
          ),
          home: Navigator(
            onGenerateRoute: (_) => MaterialPageRoute<void>(
              builder: (_) => const Scaffold(
                body: SizedBox(
                  width: 600,
                  height: 600,
                  child: SlatepackView(walletId: "wallet-1"),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), "{}");
    await tester.pump();
    await tester.tap(find.text("Continue"));
    await tester.pumpAndSettle();

    expect(find.text("Receive slate"), findsOneWidget);
    await tester.tap(find.text("Receive"));
    await tester.pumpAndSettle();
    expect(find.text("Response Slate"), findsOneWidget);
    await tester.tap(find.text("Done"));
    await tester.pumpAndSettle();

    expect(find.text("{}"), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
