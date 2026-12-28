import 'dart:async';
import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:platform/platform.dart' as platform;
import 'package:stackwallet/models/isar/stack_theme.dart';
import 'package:stackwallet/models/slatepack_models.dart';
import 'package:stackwallet/pages/receive_view/sub_widgets/slatepack_entry_dialog.dart';
import 'package:stackwallet/pages/slatepack/slatepack_dialog.dart';
import 'package:stackwallet/pages/slatepack/slatepack_popup.dart';
import 'package:stackwallet/pages/slatepack/slatepack_summary_dialog.dart';
import 'package:stackwallet/themes/stack_colors.dart';
import 'package:stackwallet/utilities/amount/amount_formatter.dart';
import 'package:stackwallet/utilities/amount/amount_unit.dart';
import 'package:stackwallet/utilities/clipboard_interface.dart';
import 'package:stackwallet/utilities/slatepack_terms.dart';
import 'package:stackwallet/utilities/util.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/widgets/stack_dialog.dart';

import '../../sample_data/theme_json.dart';

void main() {
  void useAndroidLayout() {
    final previousPlatform = Util.layoutPlatform;
    Util.layoutPlatform = platform.FakePlatform(operatingSystem: 'android');
    addTearDown(() => Util.layoutPlatform = previousPlatform);
  }

  test('slatepack text uses a platform-native monospace family', () {
    expect(slatepackMonospaceFontFamily(TargetPlatform.iOS), 'Menlo');
    expect(slatepackMonospaceFontFamily(TargetPlatform.macOS), 'Menlo');
    expect(slatepackMonospaceFontFamily(TargetPlatform.windows), 'Consolas');
    expect(slatepackMonospaceFontFamily(TargetPlatform.android), 'monospace');
    expect(slatepackMonospaceFontFamily(TargetPlatform.fuchsia), 'monospace');
    expect(slatepackMonospaceFontFamily(TargetPlatform.linux), 'monospace');
  });

  test("uses a coin-specific file name", () {
    const slate = SlatepackDialog(
      terms: SlatepackTerms.slate,
      slatepack: '{}',
      state: SlateState.s1,
      slateId: "epic-id",
    );
    const slatepack = SlatepackDialog(
      terms: SlatepackTerms.slatepack,
      slatepack: "BEGINSLATEPACK. test. ENDSLATEPACK.",
      state: SlateState.s2,
      slateId: "mwc-id",
    );
    const unnamedSlate = SlatepackDialog(
      terms: SlatepackTerms.slate,
      slatepack: '{}',
      state: SlateState.unknown,
    );

    expect(slate.fileName, "epic-id.S1.slate");
    expect(slatepack.fileName, "mwc-id.S2.slatepack");
    expect(unnamedSlate.fileName, "slate.slate");
  });

  test("uses coin-specific screen wording", () {
    const slate = SlatepackDialog(
      terms: SlatepackTerms.slate,
      slatepack: '{}',
      state: SlateState.s1,
    );
    const slatepack = SlatepackDialog(
      terms: SlatepackTerms.slatepack,
      slatepack: "BEGINSLATEPACK. test. ENDSLATEPACK.",
      state: SlateState.s1,
    );

    expect(slate.instructions, contains("on the Slate screen"));
    expect(slate.instructions, isNot(contains("Slatepack screen")));
    expect(slatepack.instructions, contains("on the Slatepack screen"));
  });

  testWidgets("Share anchors the share sheet to the Share button", (
    tester,
  ) async {
    useAndroidLayout();
    tester.view.physicalSize = const Size(1400, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final previousWidth = Util.screenWidth;
    Util.screenWidth = 400;
    addTearDown(() => Util.screenWidth = previousWidth);

    const channel = MethodChannel("dev.fluttercommunity.plus/share");
    final calls = <MethodCall>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return "";
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final theme = StackTheme.fromJson(json: lightThemeJsonMap);
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: ThemeData(
            extensions: [StackColors.fromStackColorTheme(theme)],
          ),
          home: const Scaffold(
            body: SlatepackDialog(
              terms: SlatepackTerms.slate,
              slatepack: '{"slate": true}',
              state: SlateState.s1,
              slateId: "test-slate",
            ),
          ),
        ),
      ),
    );

    expect(find.text("Save"), findsNothing);
    await tester.tap(find.text("Share"));
    await tester.pump();

    expect(calls, hasLength(1));
    final args = calls.single.arguments as Map;
    expect(args["text"], '{"slate": true}');
    final origin = Rect.fromLTWH(
      args["originX"] as double,
      args["originY"] as double,
      args["originWidth"] as double,
      args["originHeight"] as double,
    );
    expect(origin.isEmpty, isFalse);
    expect(origin.contains(tester.getCenter(find.text("Share"))), isTrue);
    expect(
      (Offset.zero & tester.view.physicalSize).contains(origin.topLeft),
      isTrue,
    );
  });

  testWidgets('actions fit at 360 dp with 115 percent text', (tester) async {
    useAndroidLayout();
    tester.view.physicalSize = const Size(360, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final previousWidth = Util.screenWidth;
    Util.screenWidth = 360;
    addTearDown(() => Util.screenWidth = previousWidth);

    final theme = StackTheme.fromJson(json: lightThemeJsonMap);
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: ThemeData(
            extensions: [StackColors.fromStackColorTheme(theme)],
          ),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(1.15)),
            child: child!,
          ),
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showSlatepackPopup<void>(
                  context: context,
                  barrierDismissible: false,
                  child: const SlatepackDialog(
                    terms: SlatepackTerms.slatepack,
                    slatepack: 'BEGINSLATEPACK. test. ENDSLATEPACK.',
                    state: SlateState.s1,
                    slateId: 'test-slate',
                  ),
                ),
                child: const Text('Show'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Show'));
    await tester.pumpAndSettle();

    expect(find.text('Copy'), findsOneWidget);
    expect(find.text('Share'), findsOneWidget);
    expect(find.text('Save'), findsNothing);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(SlatepackDialog), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('mobile popup stays above the keyboard', (tester) async {
    useAndroidLayout();
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetViewInsets);

    final theme = StackTheme.fromJson(json: lightThemeJsonMap);
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: ThemeData(
            extensions: [StackColors.fromStackColorTheme(theme)],
          ),
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showSlatepackPopup<void>(
                  context: context,
                  child: const TextField(key: Key('slate-input')),
                ),
                child: const Text('Show'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Show'));
    await tester.pumpAndSettle();
    final before = tester.getBottomRight(find.byKey(const Key('slate-input')));

    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<StackDialogBase>(find.byType(StackDialogBase))
          .keyboardPaddingAmount,
      300,
    );
    final after = tester.getBottomRight(find.byKey(const Key('slate-input')));

    expect(after.dy, lessThanOrEqualTo(500));
    expect(after.dy, lessThan(before.dy - 250));
    expect(tester.takeException(), isNull);
  });

  testWidgets('mobile receive entry stays above the keyboard', (tester) async {
    useAndroidLayout();
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetViewInsets);

    final theme = StackTheme.fromJson(json: lightThemeJsonMap);
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: ThemeData(
            extensions: [StackColors.fromStackColorTheme(theme)],
          ),
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showSlatepackEntryDialog(
                  context: context,
                  terms: SlatepackTerms.slatepack,
                ),
                child: const Text('Import'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Import'));
    await tester.pumpAndSettle();
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await tester.pumpAndSettle();

    expect(find.byType(SlatepackEntryDialog), findsOneWidget);
    expect(
      tester
          .widget<StackDialogBase>(find.byType(StackDialogBase))
          .keyboardPaddingAmount,
      300,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('Epic slates omit encryption status', (tester) async {
    final theme = StackTheme.fromJson(json: lightThemeJsonMap);
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: ThemeData(
            extensions: [StackColors.fromStackColorTheme(theme)],
          ),
          home: const Scaffold(
            body: SlatepackDialog(
              terms: SlatepackTerms.slate,
              slatepack: '{}',
              state: SlateState.s1,
              showEncryptionStatus: false,
            ),
          ),
        ),
      ),
    );

    expect(find.text('Not encrypted'), findsNothing);
    expect(find.textContaining('Encrypted to'), findsNothing);
  });

  testWidgets('Copy writes the slatepack to clipboard', (tester) async {
    useAndroidLayout();
    tester.view.physicalSize = const Size(400, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final copied = <String>[];
    final clipboard = _RecordingClipboard(copied);
    final theme = StackTheme.fromJson(json: lightThemeJsonMap);
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: ThemeData(
            extensions: [StackColors.fromStackColorTheme(theme)],
          ),
          home: Scaffold(
            body: SingleChildScrollView(
              child: SlatepackDialog(
                terms: SlatepackTerms.slatepack,
                slatepack: 'BEGINSLATEPACK. copied. ENDSLATEPACK.',
                state: SlateState.s1,
                clipboard: clipboard,
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Copy'));
    await tester.pump();
    expect(copied, ['BEGINSLATEPACK. copied. ENDSLATEPACK.']);

    // Let the floating copy confirmation flushbar timer finish.
    await tester.pump(const Duration(seconds: 4));
    expect(tester.takeException(), isNull);
  });

  testWidgets('iPad layout shows Share and hides Save', (tester) async {
    final previousPlatform = Util.layoutPlatform;
    final previousWidth = Util.screenWidth;
    final previousIpad = Util.isIpad;
    Util.layoutPlatform = platform.FakePlatform(operatingSystem: 'ios');
    Util.screenWidth = 1024;
    Util.isIpad = true;
    addTearDown(() {
      Util.layoutPlatform = previousPlatform;
      Util.screenWidth = previousWidth;
      Util.isIpad = previousIpad;
    });
    tester.view.physicalSize = const Size(1024, 1366);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final theme = StackTheme.fromJson(json: lightThemeJsonMap);
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: ThemeData(
            extensions: [StackColors.fromStackColorTheme(theme)],
          ),
          home: const Scaffold(
            body: SingleChildScrollView(
              child: SlatepackDialog(
                terms: SlatepackTerms.slatepack,
                slatepack: 'BEGINSLATEPACK. ipad. ENDSLATEPACK.',
                state: SlateState.s1,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Copy'), findsOneWidget);
    expect(find.text('Share'), findsOneWidget);
    expect(find.text('Save'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('iPhone layout shows Share and hides Save', (tester) async {
    final previousPlatform = Util.layoutPlatform;
    final previousWidth = Util.screenWidth;
    final previousIpad = Util.isIpad;
    Util.layoutPlatform = platform.FakePlatform(operatingSystem: 'ios');
    Util.screenWidth = 390;
    Util.isIpad = false;
    addTearDown(() {
      Util.layoutPlatform = previousPlatform;
      Util.screenWidth = previousWidth;
      Util.isIpad = previousIpad;
    });
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final theme = StackTheme.fromJson(json: lightThemeJsonMap);
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: ThemeData(
            extensions: [StackColors.fromStackColorTheme(theme)],
          ),
          home: const Scaffold(
            body: SingleChildScrollView(
              child: SlatepackDialog(
                terms: SlatepackTerms.slatepack,
                slatepack: 'BEGINSLATEPACK. iphone. ENDSLATEPACK.',
                state: SlateState.s1,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Copy'), findsOneWidget);
    expect(find.text('Share'), findsOneWidget);
    expect(find.text('Save'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('desktop layout hides Share and shows amount and fee', (
    tester,
  ) async {
    final previousPlatform = Util.layoutPlatform;
    final previousWidth = Util.screenWidth;
    final previousIpad = Util.isIpad;
    Util.layoutPlatform = platform.FakePlatform(operatingSystem: 'linux');
    Util.screenWidth = 1400;
    Util.isIpad = false;
    addTearDown(() {
      Util.layoutPlatform = previousPlatform;
      Util.screenWidth = previousWidth;
      Util.isIpad = previousIpad;
    });
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final theme = StackTheme.fromJson(json: lightThemeJsonMap);
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: ThemeData(
            extensions: [StackColors.fromStackColorTheme(theme)],
          ),
          home: const Scaffold(
            body: Center(
              child: SizedBox(
                width: 600,
                child: SingleChildScrollView(
                  child: SlatepackDialog(
                    terms: SlatepackTerms.slatepack,
                    slatepack: 'BEGINSLATEPACK. desktop. ENDSLATEPACK.',
                    state: SlateState.s2,
                    slateId: 'slate-desktop-1',
                    formattedAmount: '1.25 MWC',
                    formattedFee: '0.008 MWC',
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Copy'), findsOneWidget);
    expect(find.text('Share'), findsNothing);
    expect(find.text('Save'), findsOneWidget);
    expect(find.text('Amount'), findsOneWidget);
    expect(find.text('1.25 MWC'), findsOneWidget);
    expect(find.text('Fee'), findsOneWidget);
    expect(find.text('0.008 MWC'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  for (final scale in [1.0, 1.5]) {
    testWidgets(
      'iPad Slide Over popup lays out Copy and Share without overflow at '
      '${scale}x text scale',
      (tester) async {
        final previousPlatform = Util.layoutPlatform;
        final previousWidth = Util.screenWidth;
        final previousIpad = Util.isIpad;
        Util.layoutPlatform = platform.FakePlatform(operatingSystem: 'ios');
        Util.screenWidth = 1024;
        Util.isIpad = true;
        addTearDown(() {
          Util.layoutPlatform = previousPlatform;
          Util.screenWidth = previousWidth;
          Util.isIpad = previousIpad;
        });
        tester.view.physicalSize = const Size(320, 1000);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final theme = StackTheme.fromJson(json: lightThemeJsonMap);
        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              theme: ThemeData(
                extensions: [StackColors.fromStackColorTheme(theme)],
              ),
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context)
                    .copyWith(textScaler: TextScaler.linear(scale)),
                child: child!,
              ),
              home: Scaffold(
                body: Builder(
                  builder: (context) => TextButton(
                    onPressed: () {
                      unawaited(
                        showSlatepackPopup<void>(
                          context: context,
                          child: const SlatepackDialog(
                            terms: SlatepackTerms.slatepack,
                            slatepack:
                                'BEGINSLATEPACK. slideover. ENDSLATEPACK.',
                            state: SlateState.s1,
                          ),
                        ),
                      );
                    },
                    child: const Text('Open'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();

        expect(find.text('Copy'), findsOneWidget);
        expect(find.text('Share'), findsOneWidget);
        expect(find.text('Save'), findsNothing);
        if (scale > 1.0) {
          expect(
            tester.getTopLeft(find.text('Share')).dy,
            greaterThan(tester.getBottomLeft(find.text('Copy')).dy),
          );
        } else {
          expect(
            tester.getCenter(find.text('Share')).dy,
            moreOrLessEquals(tester.getCenter(find.text('Copy')).dy),
          );
        }
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    '380dp phone popup lays out Copy and Share on one row without Save',
    (tester) async {
      useAndroidLayout();
      final previousWidth = Util.screenWidth;
      Util.screenWidth = 380;
      addTearDown(() => Util.screenWidth = previousWidth);
      tester.view.physicalSize = const Size(380, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final theme = StackTheme.fromJson(json: lightThemeJsonMap);
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: ThemeData(
              extensions: [StackColors.fromStackColorTheme(theme)],
            ),
            home: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () {
                    unawaited(
                      showSlatepackPopup<void>(
                        context: context,
                        child: const SlatepackDialog(
                          terms: SlatepackTerms.slatepack,
                          slatepack: 'BEGINSLATEPACK. narrow. ENDSLATEPACK.',
                          state: SlateState.s1,
                        ),
                      ),
                    );
                  },
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      expect(find.text('Copy'), findsOneWidget);
      expect(find.text('Share'), findsOneWidget);
      expect(find.text('Save'), findsNothing);
      expect(
        tester.getCenter(find.text('Share')).dy,
        moreOrLessEquals(tester.getCenter(find.text('Copy')).dy),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'desktop Save writes slatepack via FilePicker and handles cancel',
    (tester) async {
      final previousPlatform = Util.layoutPlatform;
      final previousWidth = Util.screenWidth;
      final previousIpad = Util.isIpad;
      FilePicker? previousPicker;
      try {
        previousPicker = FilePicker.platform;
      } catch (_) {}
      final picker = _FakeFilePicker()
        ..nextResult = '/tmp/slate-desktop-1.S2.slatepack';
      FilePicker.platform = picker;
      Util.layoutPlatform = platform.FakePlatform(operatingSystem: 'linux');
      Util.screenWidth = 1400;
      Util.isIpad = false;
      addTearDown(() {
        FilePicker.platform = previousPicker ?? _UnimplementedFilePicker();
        Util.layoutPlatform = previousPlatform;
        Util.screenWidth = previousWidth;
        Util.isIpad = previousIpad;
      });
      tester.view.physicalSize = const Size(1400, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final theme = StackTheme.fromJson(json: lightThemeJsonMap);
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: ThemeData(
              extensions: [StackColors.fromStackColorTheme(theme)],
            ),
            home: const Scaffold(
              body: Center(
                child: SizedBox(
                  width: 600,
                  child: SingleChildScrollView(
                    child: SlatepackDialog(
                      terms: SlatepackTerms.slatepack,
                      slatepack: 'BEGINSLATEPACK. desktop. ENDSLATEPACK.',
                      state: SlateState.s2,
                      slateId: 'slate-desktop-1',
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Save'));
      await tester.pump();
      expect(picker.calls, hasLength(1));
      expect(picker.calls.single.dialogTitle, 'Save slatepack');
      expect(picker.calls.single.fileName, 'slate-desktop-1.S2.slatepack');
      expect(
        picker.calls.single.bytes,
        utf8.encode('BEGINSLATEPACK. desktop. ENDSLATEPACK.'),
      );
      expect(picker.calls.single.lockParentWindow, isTrue);
      expect(
        find.text('Saved to /tmp/slate-desktop-1.S2.slatepack'),
        findsOneWidget,
      );
      await tester.pump(const Duration(seconds: 4));

      picker.nextResult = null;
      await tester.tap(find.text('Save'));
      await tester.pump();
      expect(picker.calls, hasLength(2));
      expect(find.textContaining('Saved to'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  group('SlatepackEntryDialog', () {
    Future<void> pumpEntryHost(
      WidgetTester tester,
      void Function(String?) onResult,
    ) async {
      useAndroidLayout();
      tester.view.physicalSize = const Size(400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final theme = StackTheme.fromJson(json: lightThemeJsonMap);
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: ThemeData(
              extensions: [StackColors.fromStackColorTheme(theme)],
            ),
            home: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () async {
                    final result = await showSlatepackEntryDialog(
                      context: context,
                      terms: SlatepackTerms.slatepack,
                    );
                    onResult(result);
                  },
                  child: const Text('OpenEntry'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('OpenEntry'));
      await tester.pumpAndSettle();
    }

    testWidgets('submits trimmed text and Cancel returns null', (tester) async {
      String? submitted = 'unset';
      await pumpEntryHost(tester, (v) => submitted = v);

      await tester.enterText(find.byType(TextField), '  slate-payload  ');
      await tester.pump();
      await tester.tap(find.text('Import'));
      await tester.pumpAndSettle();
      expect(submitted, 'slate-payload');
      expect(find.text('OpenEntry'), findsOneWidget);

      await tester.tap(find.text('OpenEntry'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(submitted, isNull);
      expect(find.text('OpenEntry'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'double-tap Import or dismiss during unfocus delay never pops host',
      (tester) async {
        String? submitted = 'unset';
        await pumpEntryHost(tester, (v) => submitted = v);

        await tester.tap(find.byType(TextField));
        await tester.enterText(find.byType(TextField), 'payload');
        await tester.pump();

        // Tap Import while focused, then tap Import & Cancel again inside 75ms.
        await tester.tap(find.text('Import'));
        await tester.pump(const Duration(milliseconds: 10));
        await tester.tap(find.text('Import'), warnIfMissed: false);
        await tester.tap(find.text('Cancel'), warnIfMissed: false);
        await tester.pumpAndSettle();

        expect(submitted, 'payload');
        expect(find.text('OpenEntry'), findsOneWidget);

        // Now pop via Navigator before the 75ms unfocus delay completes.
        submitted = 'unset';
        await tester.tap(find.text('OpenEntry'));
        await tester.pumpAndSettle();
        await tester.tap(find.byType(TextField));
        await tester.enterText(find.byType(TextField), 'payload2');
        await tester.pump();

        await tester.tap(find.text('Import'));
        await tester.pump(const Duration(milliseconds: 10));
        Navigator.of(tester.element(find.byType(SlatepackEntryDialog))).pop();
        await tester.pumpAndSettle();

        expect(submitted, isNull);
        expect(find.text('OpenEntry'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('SlatepackSummaryDialog', () {
    for (final desktop in [false, true]) {
      testWidgets(
        'stacks action buttons without overflow on 320dp at 1.5x scale '
        '(${desktop ? 'iPad Slide Over' : 'mobile'})',
        (tester) async {
          final previousPlatform = Util.layoutPlatform;
          final previousWidth = Util.screenWidth;
          final previousIpad = Util.isIpad;
          Util.layoutPlatform = platform.FakePlatform(
            operatingSystem: desktop ? 'ios' : 'android',
          );
          Util.screenWidth = desktop ? 1024 : 320;
          Util.isIpad = desktop;
          addTearDown(() {
            Util.layoutPlatform = previousPlatform;
            Util.screenWidth = previousWidth;
            Util.isIpad = previousIpad;
          });
          tester.view.physicalSize = const Size(320, 700);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);

          bool? result;
          final coin = Mimblewimblecoin(CryptoCurrencyNetwork.main);
          final theme = StackTheme.fromJson(json: lightThemeJsonMap);
          await tester.pumpWidget(
            ProviderScope(
              overrides: [
                pAmountFormatter(coin).overrideWithValue(
                  AmountFormatter(
                    unit: AmountUnit.normal,
                    locale: 'en_US',
                    coin: coin,
                    maxDecimals: coin.fractionDigits,
                  ),
                ),
              ],
              child: MaterialApp(
                theme: ThemeData(
                  extensions: [StackColors.fromStackColorTheme(theme)],
                ),
                builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(context)
                      .copyWith(textScaler: const TextScaler.linear(1.5)),
                  child: child!,
                ),
                home: Scaffold(
                  body: Builder(
                    builder: (context) => TextButton(
                      onPressed: () async {
                        result = await showSlatepackPopup<bool>(
                          context: context,
                          child: SlatepackSummaryDialog(
                            title: 'Receive slatepack',
                            coin: coin,
                            actionLabel: 'Receive',
                          ),
                        );
                      },
                      child: const Text('OpenSummary'),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.tap(find.text('OpenSummary'));
          await tester.pumpAndSettle();

          expect(find.text('Receive'), findsOneWidget);
          expect(find.text('Cancel'), findsOneWidget);
          expect(
            tester.getTopLeft(find.text('Cancel')).dy,
            greaterThan(tester.getBottomLeft(find.text('Receive')).dy),
          );
          expect(tester.takeException(), isNull);

          await tester.tap(find.text('Receive'));
          await tester.pumpAndSettle();
          expect(result, isTrue);
          expect(tester.takeException(), isNull);
        },
      );
    }
  });
}

class _RecordingClipboard extends Fake implements ClipboardInterface {
  _RecordingClipboard(this.copied);

  final List<String> copied;

  @override
  Future<void> setData(ClipboardData data) async {
    if (data.text != null) copied.add(data.text!);
  }
}

class _UnimplementedFilePicker extends FilePicker {}

class _FakeFilePicker extends FilePicker {
  String? nextResult;
  final List<
    ({
      String? dialogTitle,
      String? fileName,
      Uint8List? bytes,
      bool lockParentWindow,
    })
  >
  calls = [];

  @override
  Future<String?> saveFile({
    String? dialogTitle,
    String? fileName,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Uint8List? bytes,
    bool lockParentWindow = false,
  }) async {
    calls.add((
      dialogTitle: dialogTitle,
      fileName: fileName,
      bytes: bytes,
      lockParentWindow: lockParentWindow,
    ));
    return nextResult;
  }
}
