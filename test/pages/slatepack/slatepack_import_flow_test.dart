import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/models/balance.dart';
import 'package:stackwallet/models/isar/stack_theme.dart';
import 'package:stackwallet/models/slatepack_models.dart';
import 'package:stackwallet/pages/pinpad_views/lock_screen_view.dart';
import 'package:stackwallet/pages/slatepack/slatepack_dialog.dart';
import 'package:stackwallet/pages/slatepack/slatepack_import_flow.dart';
import 'package:stackwallet/pages_desktop_specific/my_stack_view/wallet_view/sub_widgets/desktop_auth_send.dart';
import 'package:stackwallet/providers/global/wallets_provider.dart';
import 'package:stackwallet/themes/stack_colors.dart';
import 'package:stackwallet/themes/theme_providers.dart';
import 'package:stackwallet/utilities/amount/amount.dart';
import 'package:stackwallet/utilities/amount/amount_formatter.dart';
import 'package:stackwallet/utilities/amount/amount_unit.dart';
import 'package:stackwallet/utilities/slatepack_text.dart';
import 'package:stackwallet/utilities/stack_file_system.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/providers/wallet_info_provider.dart';
import 'package:stackwallet/wallets/wallet/impl/epiccash_wallet.dart';
import 'package:stackwallet/wallets/wallet/impl/mimblewimblecoin_wallet.dart';
import 'package:stackwallet/wallets/wallet/wallet_mixin_interfaces/slatepack_interface.dart';
import 'package:stackwallet/widgets/custom_loading_overlay.dart';
import 'package:stackwallet/widgets/rounded_container.dart';

import '../../sample_data/theme_json.dart';
import '../../wallets/support/xelis_test_fakes.dart';

/// Epic Cash wallet whose inspection is canned, so run() can be driven
/// without a native wallet.
class _InspectOnlyWallet extends EpiccashWallet {
  _InspectOnlyWallet(
    this.state, {
    this.invoices = false,
    this.localIsSend,
    this.localIsCancelled = false,
    this.localGate,
    this.receiveGate,
    this.finalizeGate,
    this.receiveError,
    this.senderAddress,
    this.finalizeResult,
  }) : super(CryptoCurrencyNetwork.main);

  /// When set, receiving waits for it and then succeeds, or throws
  /// [receiveError] if that is set.
  final Completer<void>? receiveGate;
  final Completer<void>? finalizeGate;
  final Exception? receiveError;
  final String? senderAddress;
  final FinalizeResult? finalizeResult;

  @override
  String get walletId => "test-wallet";

  final SlateState state;
  final bool invoices;

  @override
  bool get supportsInvoices => invoices;

  /// Direction of the wallet's own transaction for the slate. Null when the
  /// wallet has none.
  final bool? localIsSend;
  final bool localIsCancelled;

  /// When set, the local-history lookup waits for it.
  final Completer<void>? localGate;
  int receiveCalls = 0;
  int finalizeCalls = 0;
  int refreshCalls = 0;
  SlateInspection? actionInspection;

  /// What the flow handed to the wallet.
  final seen = <String>[];

  @override
  Future<SlateInspection> inspectSlatepack(String armored) async {
    seen.add(armored);
    return SlateInspection(
      state: state,
      slateId: "test-slate",
      slateJson: '{"id":"test-slate"}',
      amount: Amount(rawValue: BigInt.from(100), fractionDigits: 8),
      fee: Amount(rawValue: BigInt.one, fractionDigits: 8),
      senderAddress: senderAddress,
    );
  }

  @override
  Future<({Amount amount, Amount fee, bool isSend, bool isCancelled})?>
  localTxForSlate(String slateId) async {
    await localGate?.future;
    return localIsSend == null
        ? null
        : (
            amount: Amount(rawValue: BigInt.from(100), fractionDigits: 8),
            fee: Amount(rawValue: BigInt.one, fractionDigits: 8),
            isSend: localIsSend!,
            isCancelled: localIsCancelled,
          );
  }

  @override
  Future<SlatepackResult> receiveSlatepack(SlateInspection inspection) async {
    receiveCalls++;
    actionInspection = inspection;
    if (receiveGate == null) {
      return SlatepackResult(success: false, error: "not in tests");
    }
    await receiveGate!.future;
    if (receiveError != null) throw receiveError!;
    return SlatepackResult(
      success: true,
      slatepack: '{"response": true}',
      slateId: "test-slate",
      state: SlateState.s2,
    );
  }

  @override
  Future<void> refresh({bool doScan = true}) async {
    refreshCalls++;
  }

  @override
  Future<FinalizeResult> finalizeSlatepack(SlateInspection inspection) async {
    actionInspection = inspection;
    finalizeCalls++;
    await finalizeGate?.future;
    return finalizeResult ??
        FinalizeResult(success: false, error: "not in tests");
  }
}

class _SynchronousMwcWallet extends MimblewimblecoinWallet {
  _SynchronousMwcWallet({
    required this.onInspect,
    this.state = SlateState.s3,
    this.localGate,
  }) : super(CryptoCurrencyNetwork.main);

  final VoidCallback onInspect;
  final SlateState state;
  final Completer<void>? localGate;

  @override
  String get walletId => "test-wallet";

  @override
  Future<SlateInspection> inspectSlatepack(String armored) {
    onInspect();
    return Future.value(
      SlateInspection(state: state, slateId: 'mwc-slate', slateJson: '{}'),
    );
  }

  @override
  Future<({Amount amount, Amount fee, bool isSend, bool isCancelled})?>
  localTxForSlate(String slateId) async {
    await localGate?.future;
    return null;
  }
}

/// A real MWC wallet with only an id, for flows that never reach native code.
class _IdentifiedMwcWallet extends MimblewimblecoinWallet {
  _IdentifiedMwcWallet() : super(CryptoCurrencyNetwork.main);

  @override
  String get walletId => "test-wallet";
}

void main() {
  group("routeFor", () {
    test("standard send states", () {
      for (final invoices in [true, false]) {
        expect(
          SlatepackImportFlow.routeFor(
            SlateState.s1,
            supportsInvoices: invoices,
          ),
          SlatepackRoute.receive,
        );
        expect(
          SlatepackImportFlow.routeFor(
            SlateState.s2,
            supportsInvoices: invoices,
          ),
          SlatepackRoute.finalizeSend,
        );
        expect(
          SlatepackImportFlow.routeFor(
            SlateState.s3,
            supportsInvoices: invoices,
          ),
          SlatepackRoute.alreadyFinalized,
        );
        expect(
          SlatepackImportFlow.routeFor(
            SlateState.i3,
            supportsInvoices: invoices,
          ),
          SlatepackRoute.alreadyFinalized,
        );
        expect(
          SlatepackImportFlow.routeFor(
            SlateState.unknown,
            supportsInvoices: invoices,
          ),
          SlatepackRoute.unsupported,
        );
      }
    });

    test("invoice states depend on supportsInvoices", () {
      expect(
        SlatepackImportFlow.routeFor(SlateState.i1, supportsInvoices: true),
        SlatepackRoute.payInvoice,
      );
      expect(
        SlatepackImportFlow.routeFor(SlateState.i2, supportsInvoices: true),
        SlatepackRoute.finalizeInvoice,
      );
      expect(
        SlatepackImportFlow.routeFor(SlateState.i1, supportsInvoices: false),
        SlatepackRoute.invoicesUnsupported,
      );
      expect(
        SlatepackImportFlow.routeFor(SlateState.i2, supportsInvoices: false),
        SlatepackRoute.invoicesUnsupported,
      );
    });
  });

  test("SlateState.fromCode", () {
    expect(SlateState.fromCode("S1"), SlateState.s1);
    expect(SlateState.fromCode("i2"), SlateState.i2);
    expect(SlateState.fromCode(" S3 "), SlateState.s3);
    expect(SlateState.fromCode("X9"), SlateState.unknown);
    expect(SlateState.fromCode(null), SlateState.unknown);
  });

  group("normalize", () {
    const armored =
        "BEGINSLATEPACK. 4H1qx1wHe668tFW yC2gfL8PPd8kSgv. "
        "ENDSLATEPACK.";

    test("trims whitespace", () {
      expect(SlatepackText.normalize("  \n$armored\r\n "), armored);
      expect(SlatepackText.normalize(armored), armored);
    });

    test("drops text around the armored frame", () {
      expect(
        SlatepackText.normalize(
          "Here is the slatepack:\n\n$armored\n\nSend it back soon.",
        ),
        armored,
      );
      expect(SlatepackText.normalize("> $armored <"), armored);
    });

    test("unwraps a single armored frame when prose starts with {", () {
      expect(SlatepackText.normalize("{note} $armored"), armored);
    });

    test("keeps line breaks inside the frame", () {
      const wrapped =
          "BEGINSLATEPACK. 4H1qx1wHe668tFW\nyC2gfL8PPd8kSgv. ENDSLATEPACK.";
      expect(SlatepackText.normalize("Hi\n$wrapped\nBye"), wrapped);
    });

    test("accepts the binary markers and a missing final period", () {
      const binary = "BEGINSLATE_BIN. 4H1qx1wHe668tFW. ENDSLATE_BIN.";
      expect(SlatepackText.normalize("x $binary y"), binary);
      expect(
        SlatepackText.normalize(
          "BEGINSLATEPACK. 4H1qx1wHe668tFW. ENDSLATEPACK",
        ),
        "BEGINSLATEPACK. 4H1qx1wHe668tFW. ENDSLATEPACK",
      );
    });

    test("shares the same armored-frame recognition as the wallets", () {
      expect(SlatepackText.isArmored(armored), isTrue);
      expect(SlatepackText.isArmored("\n$armored\n"), isTrue);
      expect(SlatepackText.isArmored("prefix $armored"), isFalse);
      expect(SlatepackText.isArmored('{"id":"abc"}'), isFalse);
    });

    test("leaves concatenated frames untouched so validation fails", () {
      const two = "$armored\n$armored";
      expect(SlatepackText.normalize(two), two);
      expect(SlatepackText.isArmored(SlatepackText.normalize(two)), isFalse);
      expect(SlatepackText.armoredFrameCount(two), 2);
      expect(
        SlatepackText.armoredFrameCount("Reply:\n$armored\nOrig:\n$armored"),
        2,
      );
      expect(SlatepackText.armoredFrameCount("Hi $armored Bye"), 1);
      expect(SlatepackText.armoredFrameCount(armored), 1);
      expect(SlatepackText.armoredFrameCount("not a slatepack"), 0);
    });

    test("leaves JSON slates alone apart from trimming", () {
      const json = '{"id": "abc", "note": "BEGINSLATEPACK. x. ENDSLATEPACK."}';
      expect(SlatepackText.normalize(" $json\n"), json);
      expect(SlatepackText.armoredFrameCount(" $json\n"), 0);
    });

    test("leaves other text alone apart from trimming", () {
      expect(SlatepackText.normalize(" not a slatepack "), "not a slatepack");
      expect(
        SlatepackText.normalize("BEGINSLATEPACK. cut off"),
        "BEGINSLATEPACK. cut off",
      );
      expect(SlatepackText.normalize("  "), "");
    });
  });

  group("run", () {
    Future<bool?> runFlow(
      WidgetTester tester,
      SlatepackInterface wallet, {
      String text = "{}",
      ValueNotifier<bool>? shown,
      void Function(bool)? onDone,
    }) async {
      bool? outcome;
      final effectiveShown = shown ?? ValueNotifier(true);
      if (shown == null) addTearDown(effectiveShown.dispose);
      final coin = wallet.cryptoCurrency;
      // The loading overlay reads its indicator from the theme.
      final previousThemes = StackFileSystem.themesDir;
      StackFileSystem.themesDir = Directory("test/sample_data").absolute;
      addTearDown(() => StackFileSystem.themesDir = previousThemes);
      final theme = StackTheme.fromJson(json: lightThemeJsonMap);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            pWallets.overrideWithValue(ConfirmationWallets(wallet)),
            pWalletBalance(wallet.walletId)
                .overrideWithValue(Balance.zeroFor(currency: coin)),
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
            home: Scaffold(
              body: ValueListenableBuilder(
                valueListenable: effectiveShown,
                builder: (context, isShown, _) => !isShown
                    ? const SizedBox()
                    : Builder(
                        builder: (context) => TextButton(
                          onPressed: () async {
                            outcome = await SlatepackImportFlow.run(
                              context: context,
                              wallet: wallet,
                              text: text,
                            );
                            onDone?.call(outcome!);
                          },
                          child: const Text("go"),
                        ),
                      ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text("go"));
      // Loading overlay delay, then the inspection.
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
      return outcome;
    }

    Future<void> closeDialog(WidgetTester tester) async {
      await tester.tap(find.text("OK"));
      await tester.pump(const Duration(milliseconds: 400));
    }

    /// Presses Finalize and answers the unlock step it asks for.
    Future<void> tapFinalize(WidgetTester tester) async {
      await tester.tap(find.text("Finalize"));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
      final desktopAuth = find.byType(DesktopAuthSend);
      final auth = desktopAuth.evaluate().isNotEmpty
          ? desktopAuth
          : find.byType(LockscreenView);
      Navigator.of(tester.element(auth)).pop(true);
      // The flow waits for the unlock dialog to finish closing.
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
    }

    testWidgets('MWC inspection starts after the loading route is visible', (
      tester,
    ) async {
      double? routeOpacity;
      final wallet = _SynchronousMwcWallet(
        onInspect: () {
          final overlay = tester.element(find.byType(CustomLoadingOverlay));
          routeOpacity = ModalRoute.of(overlay)!.animation!.value;
        },
      );

      await runFlow(tester, wallet);

      expect(routeOpacity, 1);
      expect(find.text('Already finalized'), findsOneWidget);
      await closeDialog(tester);
    });

    testWidgets('MWC response with no local send does not show zero values', (
      tester,
    ) async {
      final wallet = _SynchronousMwcWallet(
        state: SlateState.s2,
        onInspect: () {},
      );

      await runFlow(tester, wallet);

      expect(find.text('Finalize slatepack'), findsOneWidget);
      expect(find.text('Encrypted'), findsOneWidget);
      expect(
        find.textContaining('amount and fee are unavailable'),
        findsOneWidget,
      );
      expect(find.textContaining('No matching send was found'), findsOneWidget);
      expect(find.textContaining('could not be checked'), findsNothing);
      expect(find.textContaining('0.000000000 MWC'), findsNothing);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
    });

    testWidgets("finalized slate shows a message", (tester) async {
      final wallet = _InspectOnlyWallet(SlateState.s3);
      await runFlow(tester, wallet);
      expect(find.text("Already finalized"), findsOneWidget);
      await closeDialog(tester);
      expect(wallet.receiveCalls + wallet.finalizeCalls, 0);
    });

    testWidgets("unknown slate is unsupported", (tester) async {
      final wallet = _InspectOnlyWallet(SlateState.unknown);
      await runFlow(tester, wallet);
      expect(find.text("Unsupported slate"), findsOneWidget);
      await closeDialog(tester);
    });

    testWidgets("invoice without invoice support", (tester) async {
      final wallet = _InspectOnlyWallet(SlateState.i1);
      await runFlow(tester, wallet);
      expect(find.text("Invoices not supported"), findsOneWidget);
      await closeDialog(tester);
    });

    testWidgets("response to a send this wallet did not start", (tester) async {
      final wallet = _InspectOnlyWallet(SlateState.s2);
      await runFlow(tester, wallet);
      expect(find.text("Finalize slate"), findsOneWidget);
      expect(find.textContaining("No matching send was found"), findsOneWidget);
      expect(find.textContaining("could not be checked"), findsNothing);
      expect(find.textContaining('other party'), findsOneWidget);
      expect(find.textContaining('with the sender'), findsNothing);
      final warning = find.byKey(const Key("slatepackHistoryWarning"));
      expect(warning, findsOneWidget);
      expect(tester.widget(warning), isA<RoundedContainer>());
      final warningContainer = tester.widget<RoundedContainer>(warning);
      final warningColors = Theme.of(tester.element(warning))
          .extension<StackColors>()!;
      expect(warningContainer.color, warningColors.warningBackground);
      expect(warningContainer.borderColor, isNull);
      expect(
        find.descendant(of: warning, matching: find.byType(Icon)),
        findsNothing,
      );
      final warningText = tester.widget<Text>(
        find.textContaining("No matching send was found"),
      );
      expect(warningText.style?.color, warningColors.warningForeground);
      expect(find.text("0.00000100 EPIC"), findsOneWidget);
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text("Cancel"));
      await tester.tap(find.text("Cancel"));
      await tester.pumpAndSettle();
      expect(wallet.finalizeCalls, 0);
    });

    testWidgets("this wallet cannot receive its own initial slate", (
      tester,
    ) async {
      final wallet = _InspectOnlyWallet(SlateState.s1, localIsSend: true);

      await runFlow(tester, wallet);

      expect(find.text("Cannot receive this slate"), findsOneWidget);
      expect(find.textContaining("This wallet created"), findsOneWidget);
      expect(find.text("Receive"), findsNothing);
      expect(wallet.receiveCalls, 0);
      await closeDialog(tester);
    });

    testWidgets('a stalled local-history lookup falls back to the summary', (
      tester,
    ) async {
      final wallet = _SynchronousMwcWallet(
        state: SlateState.s2,
        onInspect: () {},
        localGate: Completer<void>(),
      );

      await runFlow(tester, wallet);
      expect(find.byType(CustomLoadingOverlay), findsOneWidget);

      await tester.pump(const Duration(seconds: 2));
      expect(find.byType(CustomLoadingOverlay), findsOneWidget);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.text('Finalize slatepack'), findsOneWidget);
      expect(find.byKey(const Key('slatepackHistoryWarning')), findsOneWidget);
      expect(
        find.textContaining(
          "history could not be checked because the wallet "
          "is busy",
        ),
        findsOneWidget,
      );
      expect(
        find.textContaining('amount and fee are unavailable'),
        findsOneWidget,
      );
      expect(find.textContaining('No matching send was found'), findsNothing);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
    });

    testWidgets('a stalled lookup with slate values says they are unchecked', (
      tester,
    ) async {
      final wallet = _InspectOnlyWallet(
        SlateState.s2,
        localGate: Completer<void>(),
      );

      await runFlow(tester, wallet);
      await tester.pump(const Duration(seconds: 2));
      expect(find.byType(CustomLoadingOverlay), findsOneWidget);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.text('Finalize slate'), findsOneWidget);
      expect(find.byKey(const Key('slatepackHistoryWarning')), findsOneWidget);
      expect(find.textContaining('could not be checked'), findsOneWidget);
      expect(
        find.textContaining('come from the imported slate'),
        findsOneWidget,
      );
      expect(find.textContaining('No matching send was found'), findsNothing);
      await tester.ensureVisible(find.text('Cancel'));
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(wallet.finalizeCalls, 0);
    });

    testWidgets('a slow receive lookup still offers the summary', (
      tester,
    ) async {
      final gate = Completer<void>();
      final wallet = _InspectOnlyWallet(SlateState.s1, localGate: gate);

      await runFlow(tester, wallet);
      await tester.pump(const Duration(seconds: 2));
      expect(find.byType(CustomLoadingOverlay), findsOneWidget);
      expect(find.text('Could not check wallet history'), findsNothing);

      gate.complete();
      await tester.pumpAndSettle();

      expect(find.text('Receive slate'), findsOneWidget);
      expect(find.text('Receive'), findsOneWidget);
      expect(find.textContaining('busy'), findsNothing);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(wallet.receiveCalls, 0);
    });

    testWidgets('a receive lookup that never finishes is refused', (
      tester,
    ) async {
      final wallet = _InspectOnlyWallet(
        SlateState.s1,
        localGate: Completer<void>(),
      );

      await runFlow(tester, wallet);
      await tester.pump(const Duration(seconds: 2));
      expect(find.byType(CustomLoadingOverlay), findsOneWidget);
      expect(find.text('Could not check wallet history'), findsNothing);

      await tester.pump(const Duration(seconds: 1));
      await tester.pump();

      expect(find.text('Could not check wallet history'), findsOneWidget);
      expect(find.textContaining('The wallet is busy'), findsOneWidget);
      expect(find.text('Receive'), findsNothing);
      await closeDialog(tester);
      expect(wallet.receiveCalls, 0);
    });

    testWidgets('a slate already received is refused', (tester) async {
      final wallet = _InspectOnlyWallet(SlateState.s1, localIsSend: false);

      await runFlow(tester, wallet);

      expect(find.text('Cannot receive this slate'), findsOneWidget);
      expect(
        find.textContaining("already in this wallet's history"),
        findsOneWidget,
      );
      expect(find.text('Receive'), findsNothing);
      await closeDialog(tester);
      expect(wallet.receiveCalls, 0);
    });

    testWidgets('a slate whose receive was cancelled is refused consistently', (
      tester,
    ) async {
      final wallet = _InspectOnlyWallet(
        SlateState.s1,
        localIsSend: false,
        localIsCancelled: true,
      );

      await runFlow(tester, wallet);

      expect(find.text('Cannot receive this slate'), findsOneWidget);
      expect(find.textContaining('receive was cancelled'), findsOneWidget);
      expect(find.text('Receive'), findsNothing);
      await closeDialog(tester);
      expect(wallet.receiveCalls, 0);
    });

    testWidgets("this wallet's cancelled send cannot be received", (
      tester,
    ) async {
      final wallet = _InspectOnlyWallet(
        SlateState.s1,
        localIsSend: true,
        localIsCancelled: true,
      );

      await runFlow(tester, wallet);

      expect(find.text('Cannot receive this slate'), findsOneWidget);
      expect(
        find.textContaining('This transaction was cancelled'),
        findsOneWidget,
      );
      expect(find.textContaining('This wallet created'), findsNothing);
      expect(find.text('Receive'), findsNothing);
      await closeDialog(tester);
      expect(wallet.receiveCalls, 0);
    });

    for (final (paid, wording) in [
      (true, 'already paid this invoice'),
      (false, 'This wallet created the invoice'),
    ]) {
      testWidgets(
        'an invoice in the history is not paid again (paid by us: $paid)',
        (tester) async {
          final wallet = _InspectOnlyWallet(
            SlateState.i1,
            invoices: true,
            localIsSend: paid,
          );

          await runFlow(tester, wallet);

          expect(find.text('Cannot pay this invoice'), findsOneWidget);
          expect(find.textContaining(wording), findsOneWidget);
          await closeDialog(tester);
        },
      );
    }

    testWidgets('a hexadecimal slatepack sender is labelled as a key', (
      tester,
    ) async {
      final senderKey = List.filled(32, 'ab').join();
      final wallet = _InspectOnlyWallet(
        SlateState.s1,
        senderAddress: senderKey,
      );

      await runFlow(tester, wallet);

      expect(find.text('Sender key'), findsOneWidget);
      expect(find.text('From'), findsNothing);
      expect(find.text(senderKey), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
    });

    testWidgets('Epic summaries omit an inapplicable encryption row', (
      tester,
    ) async {
      final wallet = _InspectOnlyWallet(SlateState.s1);

      await runFlow(tester, wallet);

      expect(find.text('Receive slate'), findsOneWidget);
      expect(find.text('Encrypted'), findsNothing);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
    });

    testWidgets("response to a transaction this wallet received", (
      tester,
    ) async {
      final wallet = _InspectOnlyWallet(SlateState.s2, localIsSend: false);
      await runFlow(tester, wallet);
      expect(find.text("Cannot finalize this slate"), findsOneWidget);
      expect(
        find.textContaining("a transaction this wallet received"),
        findsOneWidget,
      );
      expect(find.text("Finalize"), findsNothing);
      await closeDialog(tester);
      expect(wallet.finalizeCalls, 0);
    });

    testWidgets("response to this wallet's cancelled send is refused", (
      tester,
    ) async {
      final wallet = _InspectOnlyWallet(
        SlateState.s2,
        localIsSend: true,
        localIsCancelled: true,
      );
      await runFlow(tester, wallet);
      expect(find.text("Cannot finalize this slate"), findsOneWidget);
      expect(find.textContaining("was cancelled"), findsOneWidget);
      expect(find.text("Finalize"), findsNothing);
      await closeDialog(tester);
      expect(wallet.finalizeCalls, 0);
    });

    testWidgets("response to this wallet's own send can be finalized", (
      tester,
    ) async {
      final wallet = _InspectOnlyWallet(SlateState.s2, localIsSend: true);
      await runFlow(tester, wallet);
      expect(find.text("Cannot finalize this slate"), findsNothing);
      expect(find.text("Finalize slate"), findsOneWidget);
      expect(find.byKey(const Key("slatepackHistoryWarning")), findsNothing);
      expect(find.text("0.00000100 EPIC"), findsOneWidget);
      await tapFinalize(tester);
      // Loading overlay delay, then the canned failure and its dialog.
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
      expect(wallet.finalizeCalls, 1);
      expect(wallet.refreshCalls, 0);
      await closeDialog(tester);
    });

    testWidgets("finalizing a send needs the unlock", (tester) async {
      final wallet = _InspectOnlyWallet(SlateState.s2, localIsSend: true);
      await runFlow(tester, wallet);
      await tester.tap(find.text("Finalize"));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
      expect(wallet.finalizeCalls, 0);
      final desktopAuth = find.byType(DesktopAuthSend);
      final auth = desktopAuth.evaluate().isNotEmpty
          ? desktopAuth
          : find.byType(LockscreenView);
      expect(auth, findsOneWidget);
      Navigator.of(tester.element(auth)).pop(false);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
      expect(wallet.finalizeCalls, 0);
      // Let the floating flushbar timer finish and remove its overlay entry.
      await tester.pump(const Duration(seconds: 4));
    });

    testWidgets('a finalized transaction reports an unacknowledged broadcast', (
      tester,
    ) async {
      final wallet = _InspectOnlyWallet(
        SlateState.s2,
        localIsSend: true,
        finalizeResult: FinalizeResult(
          success: true,
          slateId: 'test-slate',
          posted: false,
        ),
      );
      await runFlow(tester, wallet);
      await tapFinalize(tester);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.text('Broadcast not acknowledged'), findsOneWidget);
      expect(wallet.refreshCalls, 0);
      // The node may have taken it and the answer was lost.
      expect(find.textContaining('may still have it'), findsOneWidget);
      expect(find.textContaining('transaction details'), findsNothing);
      // Epic Cash offers Cancel at once.
      expect(find.textContaining('blocks'), findsNothing);
      await closeDialog(tester);
    });

    testWidgets(
      'a finalize with unknown broadcast status reports it honestly',
      (tester) async {
        final wallet = _InspectOnlyWallet(
          SlateState.s2,
          localIsSend: true,
          finalizeResult: FinalizeResult(
            success: true,
            slateId: 'test-slate',
            posted: null,
          ),
        );
        bool? done;
        await runFlow(tester, wallet, onDone: (v) => done = v);
        await tapFinalize(tester);
        await tester.pump(const Duration(milliseconds: 400));
        await tester.pump(const Duration(milliseconds: 400));
        await tester.pump(const Duration(milliseconds: 400));

        expect(done, isTrue);
        expect(find.text('Transaction finalized'), findsOneWidget);
        expect(find.text('OK'), findsNothing);
        expect(find.textContaining('broadcast'), findsNothing);
        expect(find.textContaining('did not acknowledge'), findsNothing);

        // Let the floating flushbar timer finish and remove its overlay entry.
        await tester.pump(const Duration(seconds: 4));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets("the wallet only sees the slatepack itself", (tester) async {
      const armored = "BEGINSLATEPACK. 4H1qx1wHe668tFW. ENDSLATEPACK.";
      final wallet = _InspectOnlyWallet(SlateState.s2, localIsSend: true);
      await runFlow(tester, wallet, text: "Here you go:\n$armored\nThanks\n");
      await tapFinalize(tester);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
      expect(wallet.seen, [armored]);
      expect(wallet.actionInspection?.slateJson, '{"id":"test-slate"}');
      await closeDialog(tester);
    });

    testWidgets("the response is shown even if the importing screen closed "
        "while the slate was received", (tester) async {
      tester.view.physicalSize = const Size(1400, 2400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final gate = Completer<void>();
      final wallet = _InspectOnlyWallet(SlateState.s1, receiveGate: gate);
      final shown = ValueNotifier(true);
      addTearDown(shown.dispose);
      bool? done;
      await runFlow(tester, wallet, shown: shown, onDone: (v) => done = v);
      expect(find.text("Receive slate"), findsOneWidget);
      await tester.tap(find.text("Receive"));
      // Summary closes, loading overlay delay, then the wallet is asked.
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
      expect(wallet.receiveCalls, 1);
      expect(find.byType(SlatepackDialog), findsNothing);
      expect(find.byType(CustomLoadingOverlay), findsOneWidget);

      shown.value = false;
      await tester.pump();
      expect(find.text("go"), findsNothing);

      gate.complete();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(SlatepackDialog), findsOneWidget);
      expect(find.text('{"response": true}'), findsOneWidget);
      expect(find.text('Not encrypted'), findsNothing);

      await tester.tap(find.text("Done"));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
      expect(done, isTrue);
      // Nothing is left over the app once the response is closed.
      expect(
        find.byType(CustomLoadingOverlay, skipOffstage: false),
        findsNothing,
      );
      expect(find.byType(ModalBarrier), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets("an error is shown even if the importing screen closed "
        "while the slate was received", (tester) async {
      final gate = Completer<void>();
      final wallet = _InspectOnlyWallet(
        SlateState.s1,
        receiveGate: gate,
        receiveError: Exception("the slate was refused"),
      );
      final shown = ValueNotifier(true);
      addTearDown(shown.dispose);
      bool? done;
      await runFlow(tester, wallet, shown: shown, onDone: (v) => done = v);
      await tester.tap(find.text("Receive"));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
      expect(wallet.receiveCalls, 1);

      shown.value = false;
      await tester.pump();
      gate.complete();
      for (
        var i = 0;
        i < 10 && find.text("the slate was refused").evaluate().isEmpty;
        i++
      ) {
        await tester.pump();
      }
      expect(find.text("the slate was refused"), findsOneWidget);
      expect(
        find.byType(CustomLoadingOverlay, skipOffstage: false),
        findsOneWidget,
        reason: 'the outgoing and incoming dialog fades should overlap',
      );
      await tester.pump(const Duration(milliseconds: 400));
      expect(
        find.byType(CustomLoadingOverlay, skipOffstage: false),
        findsNothing,
      );

      await closeDialog(tester);
      await tester.pump(const Duration(milliseconds: 400));
      expect(done, isFalse);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      "a finalized and broadcast transaction shows the success flushbar",
      (tester) async {
        final wallet = _InspectOnlyWallet(
          SlateState.s2,
          localIsSend: true,
          finalizeResult: FinalizeResult(
            success: true,
            slateId: "test-slate",
            posted: true,
          ),
        );
        bool? done;
        await runFlow(tester, wallet, onDone: (v) => done = v);
        await tapFinalize(tester);
        await tester.pump(const Duration(milliseconds: 400));
        await tester.pump(const Duration(milliseconds: 400));
        await tester.pump(const Duration(milliseconds: 400));

        expect(done, isTrue);
        expect(
          find.text("Transaction finalized and broadcast"),
          findsOneWidget,
        );
        expect(find.text("Broadcast not acknowledged"), findsNothing);
        expect(find.text("Transaction finalized"), findsNothing);

        // Let the floating flushbar timer finish and remove its overlay entry.
        await tester.pump(const Duration(seconds: 4));
        expect(tester.takeException(), isNull);
      },
    );

    for (final posted in [true, null]) {
      testWidgets('finalize does not throw when the importing screen closed '
          '(posted: $posted)', (tester) async {
        final gate = Completer<void>();
        final wallet = _InspectOnlyWallet(
          SlateState.s2,
          localIsSend: true,
          finalizeGate: gate,
          finalizeResult: FinalizeResult(
            success: true,
            slateId: 'test-slate',
            posted: posted,
          ),
        );
        final shown = ValueNotifier(true);
        addTearDown(shown.dispose);
        bool? done;
        await runFlow(tester, wallet, shown: shown, onDone: (v) => done = v);
        await tapFinalize(tester);
        await tester.pump(const Duration(milliseconds: 400));
        await tester.pump(const Duration(milliseconds: 400));
        expect(wallet.finalizeCalls, 1);

        shown.value = false;
        await tester.pump();
        expect(find.text('go'), findsNothing);

        gate.complete();
        await tester.pumpAndSettle();

        expect(done, isTrue);
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets("aborts without inspecting when covered by a lock screen", (
      tester,
    ) async {
      var inspectCalls = 0;
      final wallet = _SynchronousMwcWallet(onInspect: () => inspectCalls++);
      final theme = StackTheme.fromJson(json: lightThemeJsonMap);
      late BuildContext hostContext;

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            themeProvider.overrideWithProvider(StateProvider((ref) => theme)),
          ],
          child: MaterialApp(
            theme: ThemeData(
              extensions: [StackColors.fromStackColorTheme(theme)],
            ),
            home: Builder(
              builder: (context) {
                hostContext = context;
                return const Scaffold(body: Text("Host"));
              },
            ),
          ),
        ),
      );

      unawaited(
        Navigator.of(hostContext).push(
          MaterialPageRoute<void>(builder: (_) => const Text("lock route")),
        ),
      );
      await tester.pumpAndSettle();

      final result = await SlatepackImportFlow.run(
        context: hostContext,
        wallet: wallet,
        text: "{}",
      );
      expect(result, isFalse);
      expect(inspectCalls, 0);
      expect(tester.takeException(), isNull);
    });

    testWidgets("multiple pasted MWC slatepacks explain that two were found", (
      tester,
    ) async {
      final wallet = _IdentifiedMwcWallet();
      const reply =
          "Here is my response:\n"
          "BEGINSLATEPACK. 4H1qx1wHe668tFW. ENDSLATEPACK.\n\n"
          "On Mon you wrote:\n"
          "BEGINSLATEPACK. 9B2ry2xIf779uGX. ENDSLATEPACK.";

      bool? done;
      await runFlow(tester, wallet, text: reply, onDone: (v) => done = v);

      expect(find.text("Could not read slatepack"), findsOneWidget);
      expect(
        find.text("Found 2 slatepacks. Enter only one slatepack at a time."),
        findsOneWidget,
      );
      expect(find.textContaining("Invalid slatepack format"), findsNothing);
      await closeDialog(tester);
      expect(done, isFalse);
      expect(tester.takeException(), isNull);
    });

    testWidgets("invoice with invoice support opens the payment review", (
      tester,
    ) async {
      final wallet = _InspectOnlyWallet(SlateState.i1, invoices: true);
      await runFlow(tester, wallet);
      expect(find.text("Pay invoice"), findsWidgets);
    });
  });
}
