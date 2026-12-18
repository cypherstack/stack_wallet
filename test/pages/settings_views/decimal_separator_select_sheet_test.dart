import 'dart:ui' show Tristate;

import 'package:cs_locale/cs_locale.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/models/isar/stack_theme.dart';
import 'package:stackwallet/pages/settings_views/global_settings_view/advanced_views/advanced_settings_view.dart';
import 'package:stackwallet/pages/settings_views/global_settings_view/advanced_views/decimal_separator_select_sheet.dart';
import 'package:stackwallet/pages_desktop_specific/settings/settings_menu/advanced_settings/advanced_settings.dart';
import 'package:stackwallet/pages_desktop_specific/settings/settings_menu/advanced_settings/decimal_separator_dialog.dart';
import 'package:stackwallet/providers/global/locale_provider.dart';
import 'package:stackwallet/providers/global/prefs_provider.dart';
import 'package:stackwallet/services/locale_service.dart';
import 'package:stackwallet/themes/stack_colors.dart';
import 'package:stackwallet/themes/theme_providers.dart';
import 'package:stackwallet/utilities/prefs.dart';

import '../../sample_data/theme_json.dart';

/// The preferences the Advanced settings read.
class _Prefs extends ChangeNotifier implements Prefs {
  String? _decimalSeparator;

  @override
  String? get decimalSeparator => _decimalSeparator;

  @override
  set decimalSeparator(String? value) {
    _decimalSeparator = value;
    notifyListeners();
  }

  @override
  bool get showTestNetCoins => false;

  @override
  bool get enableCoinControl => false;

  @override
  bool get enableExchange => true;

  @override
  bool get externalCalls => true;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A device that writes "1.234,5".
class _GermanDevice extends CsLocale {
  @override
  Future<LocaleSettings> current() async => const LocaleSettings(
    locale: Locale("de", "DE"),
    decimalSeparator: ",",
    groupingSeparator: ".",
  );
}

const _system = "System default (,)";
const _period = "Period (.)";
const _comma = "Comma (,)";

void main() {
  late _Prefs prefs;

  /// [home] in a themed app with the settings' providers.
  Future<void> pumpApp(WidgetTester tester, Widget home) async {
    prefs = _Prefs();
    final localeService = LocaleService(csLocale: _GermanDevice());
    addTearDown(localeService.dispose);
    await localeService.loadLocale();
    final theme = StackTheme.fromJson(json: lightThemeJsonMap);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          prefsChangeNotifierProvider.overrideWithValue(prefs),
          localeServiceChangeNotifierProvider.overrideWithValue(localeService),
          themeProvider.overrideWithValue(StateController(theme)),
        ],
        child: MaterialApp(
          theme: ThemeData(
            extensions: [StackColors.fromStackColorTheme(theme)],
          ),
          home: home,
        ),
      ),
    );
  }

  /// A screen with a button that opens [sheetOrDialog].
  Widget opener(Widget sheetOrDialog, {bool dialog = false}) => Builder(
    builder: (context) => Scaffold(
      body: TextButton(
        onPressed: () => dialog
            ? showDialog<void>(context: context, builder: (_) => sheetOrDialog)
            : showModalBottomSheet<void>(
                context: context,
                builder: (_) => sheetOrDialog,
              ),
        child: const Text("Open"),
      ),
    ),
  );

  Future<void> open(WidgetTester tester) async {
    await tester.tap(find.text("Open"));
    await tester.pumpAndSettle();
  }

  Finder row(String name) =>
      find.ancestor(of: find.text(name), matching: find.byType(Row)).first;

  Finder radioOf(String name) =>
      find.descendant(of: row(name), matching: find.byType(Radio<String?>));

  String? marked(WidgetTester tester) => tester
      .widget<RadioGroup<String?>>(find.byType(RadioGroup<String?>))
      .groupValue;

  test("names each choice", () {
    expect(decimalSeparatorName(null, ","), "System default (,)");
    expect(decimalSeparatorName(".", ","), "Period (.)");
    expect(decimalSeparatorName(",", "."), "Comma (,)");
  });

  testWidgets("each option's radio button stands for its own choice", (
    tester,
  ) async {
    await pumpApp(tester, opener(const DecimalSeparatorSelectSheet()));
    await open(tester);

    expect(tester.widget<Radio<String?>>(radioOf(_system)).value, isNull);
    expect(tester.widget<Radio<String?>>(radioOf(_period)).value, ".");
    expect(tester.widget<Radio<String?>>(radioOf(_comma)).value, ",");
    expect(marked(tester), isNull);
  });

  testWidgets("a tap anywhere on an option chooses it and closes the sheet", (
    tester,
  ) async {
    await pumpApp(tester, opener(const DecimalSeparatorSelectSheet()));

    await open(tester);
    await tester.tap(find.text(_period));
    await tester.pumpAndSettle();
    expect(prefs.decimalSeparator, ".");
    expect(find.byType(DecimalSeparatorSelectSheet), findsNothing);

    await open(tester);
    expect(marked(tester), ".");
    await tester.tap(radioOf(_comma));
    await tester.pumpAndSettle();
    expect(prefs.decimalSeparator, ",");
    expect(find.byType(DecimalSeparatorSelectSheet), findsNothing);

    // Also the radio button of the option already chosen.
    await open(tester);
    await tester.tap(radioOf(_comma));
    await tester.pumpAndSettle();
    expect(prefs.decimalSeparator, ",");
    expect(find.byType(DecimalSeparatorSelectSheet), findsNothing);
  });

  testWidgets("a screen reader reads each option as one checked or unchecked "
      "radio button", (tester) async {
    final semantics = tester.ensureSemantics();
    await pumpApp(tester, opener(const DecimalSeparatorSelectSheet()));
    await open(tester);

    expect(
      tester.getSemantics(row(_system)),
      isSemantics(
        label: _system,
        hasCheckedState: true,
        isChecked: true,
        isInMutuallyExclusiveGroup: true,
        hasTapAction: true,
      ),
    );
    expect(
      tester.getSemantics(row(_period)),
      isSemantics(
        label: _period,
        hasCheckedState: true,
        isChecked: false,
        isInMutuallyExclusiveGroup: true,
        hasTapAction: true,
      ),
    );

    tester.semantics.tap(find.semantics.byLabel(_period));
    await tester.pumpAndSettle();
    expect(prefs.decimalSeparator, ".");
    expect(find.byType(DecimalSeparatorSelectSheet), findsNothing);
    semantics.dispose();
  });

  testWidgets("every option can be reached with large text on a small phone", (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 568);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    await pumpApp(tester, opener(const DecimalSeparatorSelectSheet()));
    await open(tester);

    await tester.ensureVisible(find.text(_comma));
    await tester.pumpAndSettle();
    await tester.tap(find.text(_comma));
    await tester.pumpAndSettle();
    expect(prefs.decimalSeparator, ",");
  });

  testWidgets(
    "in the desktop dialog the arrow keys move the choice and a click closes",
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
    (tester) async {
      await pumpApp(
        tester,
        opener(const DecimalSeparatorDialog(), dialog: true),
      );
      await open(tester);

      // Tab along to the options.
      bool onAnOption() =>
          FocusManager.instance.primaryFocus?.context
              ?.findAncestorWidgetOfExactType<Radio<String?>>() !=
          null;
      for (var i = 0; i < 5 && !onAnOption(); i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
      }
      expect(onAnOption(), isTrue);
      expect(
        tester.getSemantics(row(_system)).flagsCollection.isFocused,
        Tristate.isTrue,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      expect(prefs.decimalSeparator, ".");
      expect(find.byType(DecimalSeparatorDialog), findsOneWidget);

      await tester.tap(find.text(_comma));
      await tester.pumpAndSettle();
      expect(prefs.decimalSeparator, ",");
      expect(find.byType(DecimalSeparatorDialog), findsNothing);
    },
  );

  testWidgets("the desktop options scroll in a short window", (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(480, 100);
    addTearDown(tester.view.reset);
    await pumpApp(tester, opener(const DecimalSeparatorDialog(), dialog: true));
    await open(tester);
    await tester.ensureVisible(find.text(_comma));
    await tester.pumpAndSettle();
    await tester.tap(find.text(_comma));
    await tester.pumpAndSettle();
    expect(prefs.decimalSeparator, ",");
  });

  testWidgets("the mobile Advanced settings show the choice and open the "
      "sheet, also on a small phone", (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 568);
    addTearDown(tester.view.reset);

    await pumpApp(tester, const AdvancedSettingsView());

    final decimalRow = find.textContaining(
      "Decimal separator",
      findRichText: true,
    );
    await tester.ensureVisible(decimalRow);
    await tester.pumpAndSettle();
    expect(find.textContaining(_system, findRichText: true), findsOneWidget);

    await tester.tap(decimalRow);
    await tester.pumpAndSettle();
    expect(find.byType(DecimalSeparatorSelectSheet), findsOneWidget);

    await tester.tap(find.text(_comma));
    await tester.pumpAndSettle();
    expect(find.textContaining(_comma, findRichText: true), findsOneWidget);
  });

  testWidgets("the settings row uses the device text scale", (tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await pumpApp(tester, const AdvancedSettingsView());
    final row = find.textContaining("Decimal separator", findRichText: true);
    expect(tester.widget<RichText>(row).textScaler.scale(15), 30);
  });

  testWidgets("the desktop Advanced settings show the choice and open the "
      "dialog", (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1200, 1000);
    addTearDown(tester.view.reset);

    await pumpApp(tester, const Scaffold(body: AdvancedSettings()));

    final decimalRow = find
        .ancestor(
          of: find.text("Decimal separator"),
          matching: find.byType(Row),
        )
        .first;
    expect(
      find.descendant(of: decimalRow, matching: find.text(_system)),
      findsOneWidget,
    );

    await tester.tap(
      find.descendant(of: decimalRow, matching: find.text("Change")),
    );
    await tester.pumpAndSettle();
    expect(find.byType(DecimalSeparatorDialog), findsOneWidget);

    await tester.tap(find.text(_period));
    await tester.pumpAndSettle();
    expect(find.byType(DecimalSeparatorDialog), findsNothing);
    expect(
      find.descendant(of: decimalRow, matching: find.text(_period)),
      findsOneWidget,
    );
  });
}
