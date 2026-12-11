import 'dart:ui' show SemanticsAction;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:keyboard_dismisser/keyboard_dismisser.dart';
import 'package:platform/platform.dart';
import 'package:stackwallet/models/isar/stack_theme.dart';
import 'package:stackwallet/themes/stack_colors.dart';
import 'package:stackwallet/utilities/amount/amount_input_formatter.dart';
import 'package:stackwallet/utilities/util.dart';
import 'package:stackwallet/widgets/amount_keypad/amount_keypad.dart';
import 'package:stackwallet/widgets/amount_keypad/amount_keypad_host.dart';

import '../sample_data/theme_json.dart';

const _amountField = Key("amountField");
const _otherField = Key("otherField");
const _noKeyboardField = Key("noKeyboardField");
const _inset = Key("inset");

/// The app root as main.dart builds it: a tap anywhere closes the keyboard,
/// an observer is registered ahead of the app's own, and the host is in
/// [MaterialApp.builder].
class _App extends StatefulWidget {
  const _App({required this.home, this.appKey, this.navigatorKey});

  final Widget home;
  final Key? appKey;
  final GlobalKey<NavigatorState>? navigatorKey;

  @override
  State<_App> createState() => _AppState();
}

class _AppState extends State<_App> with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Future<bool> didPopRoute() async => AmountKeypadHost.dismiss();

  @override
  Widget build(BuildContext context) {
    return KeyboardDismisser(
      child: MaterialApp(
        key: widget.appKey,
        navigatorKey: widget.navigatorKey,
        theme: ThemeData(
          extensions: [
            StackColors.fromStackColorTheme(
              StackTheme.fromJson(json: lightThemeJsonMap),
            ),
          ],
        ),
        builder: (context, child) => AmountKeypadHost(child: child!),
        home: widget.home,
      ),
    );
  }
}

class _Screen extends StatelessWidget {
  const _Screen({
    required this.controller,
    this.locale = "en_US",
    this.decimals = 8,
    this.spaceAbove = 0,
    this.readOnly = false,
    this.onChanged,
  });

  final TextEditingController controller;
  final String locale;
  final int decimals;
  final double spaceAbove;
  final bool readOnly;
  final ValueChanged<String>? onChanged;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SingleChildScrollView(
        child: Column(
          children: [
            SizedBox(height: spaceAbove),
            TextField(
              key: _amountField,
              controller: controller,
              readOnly: readOnly,
              keyboardType: TextInputType.none,
              inputFormatters: [
                AmountInputFormatter(
                  controller: controller,
                  decimals: decimals,
                  locale: locale,
                ),
              ],
              onChanged: onChanged,
            ),
            const TextField(key: _otherField),
            // No system keyboard, but not an amount field.
            const TextField(
              key: _noKeyboardField,
              keyboardType: TextInputType.none,
            ),
            Text("${MediaQuery.viewInsetsOf(context).bottom}", key: _inset),
            SizedBox(height: spaceAbove),
          ],
        ),
      ),
    );
  }
}

/// Two amount fields, one above the other.
class _TwoFieldScreen extends StatelessWidget {
  const _TwoFieldScreen({required this.first, required this.second});

  final TextEditingController first;
  final TextEditingController second;

  @override
  Widget build(BuildContext context) {
    Widget field(Key key, TextEditingController controller) => TextField(
      key: key,
      controller: controller,
      keyboardType: TextInputType.none,
      inputFormatters: [
        AmountInputFormatter(
          controller: controller,
          decimals: 8,
          locale: "en_US",
        ),
      ],
    );

    return Scaffold(
      body: Column(
        children: [
          field(const Key("firstField"), first),
          field(const Key("secondField"), second),
        ],
      ),
    );
  }
}

void main() {
  // A font that finishes loading in the middle of a test schedules a frame
  // the test does not expect.
  setUpAll(() async {
    GoogleFonts.inter(fontWeight: FontWeight.w500);
    GoogleFonts.inter(fontWeight: FontWeight.w700);
    await GoogleFonts.pendingFonts();
  });

  TextEditingController testController([String text = ""]) {
    final controller = TextEditingController(text: text);
    addTearDown(controller.dispose);
    return controller;
  }

  Future<void> press(WidgetTester tester, String keys) async {
    for (final key in keys.split("")) {
      await tester.tap(
        find.byKey(
          key == "<"
              ? AmountKeypad.backspaceKey
              : int.tryParse(key) == null
              ? AmountKeypad.separatorKey
              : AmountKeypad.keyFor(key),
        ),
      );
      await tester.pump();
    }
  }

  String inset(WidgetTester tester) =>
      tester.widget<Text>(find.byKey(_inset)).data!;

  /// A screen with an amount field, opened on top of another screen, with
  /// the pad up.
  Future<void> openScreenWithPad(WidgetTester tester) async {
    final controller = testController();
    await tester.pumpWidget(
      _App(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => _Screen(controller: controller),
              ),
            ),
            child: const Text("Open"),
          ),
        ),
      ),
    );
    await tester.tap(find.text("Open"));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(_amountField));
    await tester.pumpAndSettle();
    expect(find.byType(AmountKeypad), findsOneWidget);
  }

  /// Android's back swipe, as the system reports it to the app.
  Future<void> swipeBack(WidgetTester tester) async {
    Future<void> send(String method, [double? progress]) =>
        tester.binding.defaultBinaryMessenger.handlePlatformMessage(
          "flutter/backgesture",
          const StandardMethodCodec().encodeMethodCall(
            MethodCall(
              method,
              progress == null
                  ? null
                  : {
                      "touchOffset": [5 + 200 * progress, 300.0],
                      "progress": progress,
                      "swipeEdge": 0,
                    },
            ),
          ),
          (_) {},
        );

    await send("startBackGesture", 0);
    await tester.pump();
    await send("updateBackGestureProgress", 0.5);
    await tester.pump();
    await send("commitBackGesture");
    await tester.pumpAndSettle();
  }

  testWidgets("the pad serves a focused amount field and no other field", (
    tester,
  ) async {
    await tester.pumpWidget(_App(home: _Screen(controller: testController())));
    expect(find.byType(AmountKeypad), findsNothing);
    expect(inset(tester), "0.0");

    await tester.tap(find.byKey(_amountField));
    await tester.pumpAndSettle();
    expect(find.byType(AmountKeypad), findsOneWidget);
    // The screen is told the pad's height the way it is told the keyboard's.
    expect(inset(tester), "${AmountKeypad.height}");

    await tester.tap(find.byKey(_otherField));
    await tester.pumpAndSettle();
    expect(find.byType(AmountKeypad), findsNothing);
    expect(inset(tester), "0.0");

    await tester.tap(find.byKey(_amountField));
    await tester.pumpAndSettle();
    expect(find.byType(AmountKeypad), findsOneWidget);

    await tester.tap(find.byKey(_noKeyboardField));
    await tester.pumpAndSettle();
    expect(find.byType(AmountKeypad), findsNothing);
  });

  testWidgets("keys reach the field through its formatter and onChanged", (
    tester,
  ) async {
    final controller = testController();
    final changes = <String>[];
    await tester.pumpWidget(
      _App(
        home: _Screen(controller: controller, onChanged: changes.add),
      ),
    );
    await tester.tap(find.byKey(_amountField));
    await tester.pumpAndSettle();

    await press(tester, "1.5");
    expect(controller.text, "1.5");
    expect(changes, ["1", "1.", "1.5"]);

    // The formatter refuses a second separator, as it does when it is typed.
    await press(tester, ".");
    expect(controller.text, "1.5");
    expect(changes, ["1", "1.", "1.5"]);

    await press(tester, "0<<<");
    expect(controller.text, "1");
  });

  testWidgets("the separator key shows and types the field's own separator", (
    tester,
  ) async {
    final controller = testController();
    await tester.pumpWidget(
      _App(
        home: _Screen(controller: controller, locale: "de_DE"),
      ),
    );
    await tester.tap(find.byKey(_amountField));
    await tester.pumpAndSettle();

    expect(
      find.descendant(
        of: find.byKey(AmountKeypad.separatorKey),
        matching: find.text(","),
      ),
      findsOneWidget,
    );
    await press(tester, "1,5");
    expect(controller.text, "1,5");
  });

  testWidgets("a field that takes whole numbers has no separator key", (
    tester,
  ) async {
    final controller = testController();
    await tester.pumpWidget(
      _App(home: _Screen(controller: controller, decimals: 0)),
    );
    await tester.tap(find.byKey(_amountField));
    await tester.pumpAndSettle();

    expect(find.byKey(AmountKeypad.separatorKey), findsNothing);
    await press(tester, "120");
    expect(controller.text, "120");
  });

  testWidgets("keys edit at the cursor and replace a selection", (
    tester,
  ) async {
    final controller = testController("12345");
    await tester.pumpWidget(_App(home: _Screen(controller: controller)));
    await tester.tap(find.byKey(_amountField));
    await tester.pumpAndSettle();

    controller.selection = const TextSelection.collapsed(offset: 2);
    await press(tester, "9");
    expect(controller.text, "129345");
    expect(controller.selection, const TextSelection.collapsed(offset: 3));

    await press(tester, "<");
    expect(controller.text, "12345");
    expect(controller.selection, const TextSelection.collapsed(offset: 2));

    controller.selection = const TextSelection(baseOffset: 1, extentOffset: 4);
    await press(tester, "<");
    expect(controller.text, "15");

    controller.selection = const TextSelection(baseOffset: 0, extentOffset: 2);
    await press(tester, "7");
    expect(controller.text, "7");

    controller.selection = const TextSelection.collapsed(offset: 0);
    await press(tester, "<");
    expect(controller.text, "7");
  });

  testWidgets("holding backspace keeps deleting until it is released", (
    tester,
  ) async {
    final controller = testController("123456789");
    await tester.pumpWidget(_App(home: _Screen(controller: controller)));
    await tester.tap(find.byKey(_amountField));
    await tester.pumpAndSettle();

    final hold = await tester.startGesture(
      tester.getCenter(find.byKey(AmountKeypad.backspaceKey)),
    );
    // One press, then a pause before it repeats.
    await tester.pump(const Duration(milliseconds: 400));
    expect(controller.text, "12345678");
    await tester.pump(const Duration(milliseconds: 500));
    final whileHeld = controller.text;
    expect(whileHeld.length, lessThan(8));

    await hold.up();
    await tester.pump(const Duration(seconds: 1));
    expect(controller.text, whileHeld);
  });

  testWidgets("each key is a button a screen reader can name and press", (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final controller = testController("12");
    await tester.pumpWidget(_App(home: _Screen(controller: controller)));
    await tester.tap(find.byKey(_amountField));
    await tester.pumpAndSettle();

    expect(
      tester.getSemantics(find.byKey(AmountKeypad.keyFor("7"))),
      isSemantics(label: "7", isButton: true, hasTapAction: true),
    );
    expect(
      tester.getSemantics(find.byKey(AmountKeypad.separatorKey)),
      isSemantics(
        label: "Decimal separator, period",
        isButton: true,
        hasTapAction: true,
      ),
    );
    expect(
      tester.getSemantics(find.byKey(AmountKeypad.backspaceKey)),
      isSemantics(label: "Backspace", isButton: true, hasTapAction: true),
    );

    tester.semantics.tap(find.semantics.byLabel("7"));
    await tester.pump();
    expect(controller.text, "127");
    tester.semantics.tap(find.semantics.byLabel("Backspace"));
    await tester.pump();
    expect(controller.text, "12");
    tester.semantics.performAction(
      find.semantics.byLabel("Amount keypad"),
      SemanticsAction.dismiss,
    );
    await tester.pumpAndSettle();
    expect(find.byType(AmountKeypad), findsNothing);
    semantics.dispose();
  });

  testWidgets("a field low on the screen is scrolled above the pad", (
    tester,
  ) async {
    await tester.pumpWidget(
      _App(home: _Screen(controller: testController(), spaceAbove: 500)),
    );
    final screenHeight = tester.getSize(find.byType(MaterialApp)).height;
    expect(
      tester.getRect(find.byKey(_amountField)).bottom,
      greaterThan(screenHeight - AmountKeypad.height),
    );

    await tester.tap(find.byKey(_amountField));
    await tester.pumpAndSettle();
    expect(
      tester.getRect(find.byKey(_amountField)).bottom,
      lessThanOrEqualTo(screenHeight - AmountKeypad.height),
    );
  });

  testWidgets("the system back button closes the pad before the screen", (
    tester,
  ) async {
    await openScreenWithPad(tester);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(AmountKeypad), findsNothing);
    expect(find.byKey(_amountField), findsOneWidget);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byKey(_amountField), findsNothing);
  });

  testWidgets("the system back closes the pad before a screen's own back "
      "handling", (tester) async {
    // As on the home screen, whose Swap and Buy tabs have amount fields.
    var onWillPop = 0;
    await tester.pumpWidget(
      _App(
        // ignore: deprecated_member_use
        home: WillPopScope(
          onWillPop: () async {
            onWillPop++;
            return false;
          },
          child: _Screen(controller: testController()),
        ),
      ),
    );
    await tester.tap(find.byKey(_amountField));
    await tester.pumpAndSettle();
    expect(find.byType(AmountKeypad), findsOneWidget);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(AmountKeypad), findsNothing);
    expect(onWillPop, 0);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(onWillPop, 1);
  });

  testWidgets(
    "a swipe from the edge of the screen over the pad types nothing",
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(400, 800);
      // Where Android takes its back swipes.
      tester.view.systemGestureInsets = const FakeViewPadding(
        left: 30,
        right: 30,
      );
      addTearDown(tester.view.reset);

      final controller = testController("0.5");
      await tester.pumpWidget(_App(home: _Screen(controller: controller)));
      await tester.tap(find.byKey(_amountField));
      await tester.pumpAndSettle();
      controller.selection = const TextSelection.collapsed(offset: 3);

      final four = tester.getRect(find.byKey(AmountKeypad.keyFor("4")));
      final atLeftEdge = Offset(four.left + 4, four.center.dy);
      expect(atLeftEdge.dx, lessThan(30));

      // The system takes the swipe, and the app sees the touch cancelled.
      final swipe = await tester.startGesture(atLeftEdge);
      await tester.pump(const Duration(milliseconds: 50));
      await swipe.cancel();
      await tester.pump();
      expect(controller.text, "0.5");

      // A tap there types the key once it is let go.
      final tap = await tester.startGesture(atLeftEdge);
      await tester.pump();
      expect(controller.text, "0.5");
      await tap.up();
      await tester.pump();
      expect(controller.text, "0.54");

      // Away from the edge a key still types as soon as it is touched.
      final middle = await tester.startGesture(
        tester.getCenter(find.byKey(AmountKeypad.keyFor("5"))),
      );
      await tester.pump();
      expect(controller.text, "0.545");
      await middle.up();
      await tester.pump();
      expect(controller.text, "0.545");

      final backspace = tester.getRect(find.byKey(AmountKeypad.backspaceKey));
      final atRightEdge = Offset(backspace.right - 4, backspace.center.dy);
      expect(atRightEdge.dx, greaterThan(400 - 30));

      final swipeBack = await tester.startGesture(atRightEdge);
      await tester.pump(const Duration(milliseconds: 50));
      await swipeBack.cancel();
      await tester.pump();
      expect(controller.text, "0.545");

      // Held there, backspace deletes once the hold is long enough, and goes
      // on deleting.
      final hold = await tester.startGesture(atRightEdge);
      await tester.pump(const Duration(milliseconds: 400));
      expect(controller.text, "0.545");
      await tester.pump(const Duration(milliseconds: 120));
      expect(controller.text, "0.54");
      await tester.pump(const Duration(milliseconds: 200));
      expect(controller.text.length, lessThan(4));
      final whileHeld = controller.text;
      await hold.up();
      await tester.pump();
      expect(controller.text, whileHeld);
    },
  );

  testWidgets("keys touched at the edge and elsewhere are typed in the order "
      "they were touched", (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(400, 800);
    tester.view.systemGestureInsets = const FakeViewPadding(
      left: 30,
      right: 30,
    );
    addTearDown(tester.view.reset);

    final controller = testController("12");
    await tester.pumpWidget(_App(home: _Screen(controller: controller)));
    await tester.tap(find.byKey(_amountField));
    await tester.pumpAndSettle();
    controller.selection = const TextSelection.collapsed(offset: 2);

    Offset leftEdgeOf(Key key) {
      final rect = tester.getRect(find.byKey(key));
      return Offset(rect.left + 4, rect.center.dy);
    }

    Offset rightEdgeOf(Key key) {
      final rect = tester.getRect(find.byKey(key));
      return Offset(rect.right - 4, rect.center.dy);
    }

    // "4" at the edge, then "5" before the first finger is lifted.
    final first = await tester.startGesture(
      leftEdgeOf(AmountKeypad.keyFor("4")),
      pointer: 1,
    );
    await tester.pump(const Duration(milliseconds: 40));
    final second = await tester.startGesture(
      tester.getCenter(find.byKey(AmountKeypad.keyFor("5"))),
      pointer: 2,
    );
    await tester.pump(const Duration(milliseconds: 40));
    await second.up();
    await tester.pump(const Duration(milliseconds: 40));
    await first.up();
    await tester.pump();
    expect(controller.text, "1245");

    // Backspace at the edge, then "3": the backspace goes first.
    final back = await tester.startGesture(
      rightEdgeOf(AmountKeypad.backspaceKey),
      pointer: 3,
    );
    await tester.pump(const Duration(milliseconds: 40));
    final three = await tester.startGesture(
      tester.getCenter(find.byKey(AmountKeypad.keyFor("3"))),
      pointer: 4,
    );
    await tester.pump(const Duration(milliseconds: 40));
    await back.up();
    await three.up();
    await tester.pump();
    expect(controller.text, "1243");
  });

  testWidgets("Android's back swipe closes the pad before the screen", (
    tester,
  ) async {
    await openScreenWithPad(tester);

    await swipeBack(tester);
    expect(find.byType(AmountKeypad), findsNothing);
    expect(find.byKey(_amountField), findsOneWidget);

    await swipeBack(tester);
    expect(find.byKey(_amountField), findsNothing);
  });

  testWidgets("the back swipe leaves the screen once the pad has gone", (
    tester,
  ) async {
    await openScreenWithPad(tester);

    await tester.tap(find.byKey(_otherField));
    await tester.pumpAndSettle();
    expect(find.byType(AmountKeypad), findsNothing);

    await swipeBack(tester);
    expect(find.byKey(_amountField), findsNothing);
  });

  testWidgets(
    "on iOS the pad does not hold back the screen",
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    (tester) async {
      await openScreenWithPad(tester);
      final route = ModalRoute.of(tester.element(find.byKey(_amountField)))!;
      expect(route.popDisposition, RoutePopDisposition.pop);
    },
  );

  testWidgets("a tap on the pad that misses a key leaves the pad up", (
    tester,
  ) async {
    final controller = testController();
    await tester.pumpWidget(
      _App(home: _Screen(controller: controller, decimals: 0)),
    );
    await tester.tap(find.byKey(_amountField));
    await tester.pumpAndSettle();

    final pad = tester.getRect(find.byType(AmountKeypad));
    final one = tester.getRect(find.byKey(AmountKeypad.keyFor("1")));
    final two = tester.getRect(find.byKey(AmountKeypad.keyFor("2")));
    final zero = tester.getRect(find.byKey(AmountKeypad.keyFor("0")));
    final misses = {
      "between two keys": Offset((one.right + two.left) / 2, one.center.dy),
      "above the keys": Offset(pad.center.dx, (pad.top + one.top) / 2),
      "where the separator key would be": Offset(one.center.dx, zero.center.dy),
    };
    for (final MapEntry(key: where, value: position) in misses.entries) {
      await tester.tapAt(position);
      await tester.pumpAndSettle();
      expect(find.byType(AmountKeypad), findsOneWidget, reason: where);
    }
    expect(controller.text, "");

    // A tap on the screen still closes the pad, as it closes the keyboard.
    await tester.tapAt(Offset(pad.center.dx, pad.top - 40));
    await tester.pumpAndSettle();
    expect(find.byType(AmountKeypad), findsNothing);
  });

  testWidgets("keys pressed one after the other are typed in that order", (
    tester,
  ) async {
    final controller = testController();
    await tester.pumpWidget(_App(home: _Screen(controller: controller)));
    await tester.tap(find.byKey(_amountField));
    await tester.pumpAndSettle();

    // Two thumbs: the second key is pressed and let go while the first is
    // still down.
    final first = await tester.startGesture(
      tester.getCenter(find.byKey(AmountKeypad.keyFor("1"))),
      pointer: 1,
    );
    await tester.pump(const Duration(milliseconds: 40));
    final second = await tester.startGesture(
      tester.getCenter(find.byKey(AmountKeypad.keyFor("2"))),
      pointer: 2,
    );
    await tester.pump(const Duration(milliseconds: 40));
    await second.up();
    await tester.pump(const Duration(milliseconds: 40));
    await first.up();
    await tester.pumpAndSettle();

    expect(controller.text, "12");
    expect(find.byType(AmountKeypad), findsOneWidget);
  });

  testWidgets("a key can be let go after the pad has gone", (tester) async {
    final controller = testController("123456789");
    await tester.pumpWidget(_App(home: _Screen(controller: controller)));
    await tester.tap(find.byKey(_amountField));
    await tester.pumpAndSettle();

    final hold = await tester.startGesture(
      tester.getCenter(find.byKey(AmountKeypad.backspaceKey)),
    );
    await tester.pump(const Duration(milliseconds: 100));
    expect(controller.text, "12345678");

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(AmountKeypad), findsNothing);
    await tester.pump(const Duration(seconds: 1));
    expect(controller.text, "12345678");

    await hold.up();
    await tester.pump();
  });

  testWidgets("a held key stops when the finger slides off it", (tester) async {
    final controller = testController("123456789");
    await tester.pumpWidget(_App(home: _Screen(controller: controller)));
    await tester.tap(find.byKey(_amountField));
    await tester.pumpAndSettle();
    final backspace = tester.getCenter(find.byKey(AmountKeypad.backspaceKey));

    // A small wobble on the key keeps it held.
    final wobble = await tester.startGesture(backspace);
    await tester.pump(const Duration(milliseconds: 100));
    await wobble.moveBy(const Offset(4, 3));
    await tester.pump(const Duration(milliseconds: 800));
    expect(controller.text.length, lessThan(8));
    await wobble.up();
    await tester.pump();

    controller.text = "123456789";
    final slide = await tester.startGesture(backspace);
    await tester.pump(const Duration(milliseconds: 100));
    expect(controller.text, "12345678");
    await slide.moveTo(const Offset(100, 50));
    await tester.pump(const Duration(seconds: 1));
    expect(controller.text, "12345678");
    await slide.up();
    await tester.pump();
  });

  testWidgets("a key held for one field does not go on in the next", (
    tester,
  ) async {
    final first = testController("111111");
    final second = testController("222222");
    await tester.pumpWidget(
      _App(
        home: _TwoFieldScreen(first: first, second: second),
      ),
    );
    await tester.tap(find.byKey(const Key("secondField")));
    await tester.pumpAndSettle();

    // One thumb holds backspace while the other taps the first field.
    final hold = await tester.startGesture(
      tester.getCenter(find.byKey(AmountKeypad.backspaceKey)),
      pointer: 1,
    );
    await tester.pump(const Duration(milliseconds: 100));
    final tap = await tester.startGesture(
      tester.getCenter(find.byKey(const Key("firstField"))),
      pointer: 2,
    );
    await tap.up();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(milliseconds: 500));

    expect(second.text, "22222");
    expect(first.text, "111111");
    await hold.up();
    await tester.pumpAndSettle();
  });

  testWidgets("a held key stops when the app is taken down under it", (
    tester,
  ) async {
    final controller = testController("123456789");
    await tester.pumpWidget(_App(home: _Screen(controller: controller)));
    await tester.tap(find.byKey(_amountField));
    await tester.pumpAndSettle();

    await tester.startGesture(
      tester.getCenter(find.byKey(AmountKeypad.backspaceKey)),
    );
    await tester.pump(const Duration(milliseconds: 700));
    // The finger is never lifted: the test fails if the key's repeat is
    // still pending once the pad has gone.
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets("two fingers on one key press it twice", (tester) async {
    final controller = testController();
    await tester.pumpWidget(_App(home: _Screen(controller: controller)));
    await tester.tap(find.byKey(_amountField));
    await tester.pumpAndSettle();

    final one = tester.getCenter(find.byKey(AmountKeypad.keyFor("1")));
    final first = await tester.startGesture(one, pointer: 1);
    await tester.pump(const Duration(milliseconds: 40));
    final second = await tester.startGesture(one, pointer: 2);
    await tester.pump(const Duration(milliseconds: 40));
    await first.up();
    await second.up();
    await tester.pumpAndSettle();

    expect(controller.text, "11");
  });

  testWidgets("a pasted amount goes through the field's rules", (tester) async {
    String clipboard = "";
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async => switch (call.method) {
        "Clipboard.getData" => {"text": clipboard},
        "Clipboard.hasStrings" => {"value": clipboard.isNotEmpty},
        _ => null,
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );

    final controller = testController();
    await tester.pumpWidget(_App(home: _Screen(controller: controller)));
    await tester.tap(find.byKey(_amountField));
    await tester.pumpAndSettle();
    final field = tester.state<EditableTextState>(
      find.byType(EditableText).first,
    );

    Future<void> paste(String text) async {
      clipboard = text;
      expect(field.showToolbar(), isTrue);
      await tester.pumpAndSettle();
      await tester.tap(find.text("Paste"));
      await tester.pumpAndSettle();
    }

    // The formatter refuses grouping, as it does when it is typed.
    await paste("1,234.56");
    expect(controller.text, "");

    await paste("0.25");
    expect(controller.text, "0.25");
    expect(find.byType(AmountKeypad), findsOneWidget);
  });

  testWidgets("typing on the pad closes the field's edit menu", (tester) async {
    final controller = testController("12");
    await tester.pumpWidget(_App(home: _Screen(controller: controller)));
    await tester.tap(find.byKey(_amountField));
    await tester.pumpAndSettle();

    // The menu at the cursor, with nothing selected.
    final field = tester.state<EditableTextState>(
      find.byType(EditableText).first,
    );
    expect(field.showToolbar(), isTrue);
    await tester.pumpAndSettle();
    expect(find.text("Select all"), findsOneWidget);

    await press(tester, "5");
    await tester.pumpAndSettle();
    expect(controller.text, "125");
    expect(find.text("Select all"), findsNothing);
  });

  testWidgets("the pad follows a field that turns read-only with focus", (
    tester,
  ) async {
    final controller = testController("1");
    await tester.pumpWidget(_App(home: _Screen(controller: controller)));
    await tester.tap(find.byKey(_amountField));
    await tester.pumpAndSettle();
    await press(tester, "2");
    expect(controller.text, "12");
    RoutePopDisposition disposition() =>
        ModalRoute.of(tester.element(find.byKey(_amountField)))!.popDisposition;
    expect(disposition(), RoutePopDisposition.doNotPop);

    await tester.pumpWidget(
      _App(home: _Screen(controller: controller, readOnly: true)),
    );
    await tester.pump();
    // The pad is still sliding away, and its keys no longer reach the field.
    expect(find.byType(AmountKeypad), findsOneWidget);
    await press(tester, "5");
    expect(controller.text, "12");
    await tester.pumpAndSettle();
    expect(find.byType(AmountKeypad), findsNothing);
    expect(disposition(), isNot(RoutePopDisposition.doNotPop));

    await tester.pumpWidget(_App(home: _Screen(controller: controller)));
    await tester.pumpAndSettle();
    expect(find.byType(AmountKeypad), findsOneWidget);
    expect(disposition(), RoutePopDisposition.doNotPop);
    await press(tester, "3");
    expect(controller.text, "123");
  });

  testWidgets("the pad follows a change of the field's separator", (
    tester,
  ) async {
    final controller = testController();
    await tester.pumpWidget(_App(home: _Screen(controller: controller)));
    await tester.tap(find.byKey(_amountField));
    await tester.pumpAndSettle();
    expect(find.byKey(AmountKeypad.separatorKey), findsOneWidget);

    Finder separator(String character) => find.descendant(
      of: find.byKey(AmountKeypad.separatorKey),
      matching: find.text(character),
    );
    expect(separator("."), findsOneWidget);

    await tester.pumpWidget(
      _App(
        home: _Screen(controller: controller, locale: "de_DE"),
      ),
    );
    await tester.pumpAndSettle();
    expect(separator(","), findsOneWidget);
    await press(tester, "1,5");
    expect(controller.text, "1,5");

    controller.clear();
    await tester.pumpWidget(
      _App(home: _Screen(controller: controller, decimals: 0)),
    );
    await tester.pumpAndSettle();
    expect(find.byType(AmountKeypad), findsOneWidget);
    expect(find.byKey(AmountKeypad.separatorKey), findsNothing);
  });

  testWidgets("the pad comes back when the app is built again", (tester) async {
    // main.dart gives MaterialApp a new key when the theme changes, which
    // builds a new host under a field that keeps its focus.
    final controller = testController();
    final navigatorKey = GlobalKey<NavigatorState>();
    Widget app() => _App(
      appKey: GlobalKey(),
      navigatorKey: navigatorKey,
      home: _Screen(controller: controller),
    );
    await tester.pumpWidget(app());
    await tester.tap(find.byKey(_amountField));
    await tester.pumpAndSettle();
    await press(tester, "4");

    await tester.pumpWidget(app());
    // Not even for a frame does the pad go.
    expect(find.byType(AmountKeypad), findsOneWidget);
    expect(inset(tester), "${AmountKeypad.height}");
    await tester.pumpAndSettle();
    expect(find.byType(AmountKeypad), findsOneWidget);
    expect(
      ModalRoute.of(tester.element(find.byKey(_amountField)))!.popDisposition,
      RoutePopDisposition.doNotPop,
    );
    await press(tester, "2");
    expect(controller.text, "42");
  });

  testWidgets("short windows keep the keys inside the safe area", (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(640, 200);
    tester.view.viewPadding = const FakeViewPadding(
      left: 42,
      right: 36,
      bottom: 12,
    );
    addTearDown(tester.view.reset);
    final controller = testController();
    final locale = Util.deviceNumberFormat(
      locale: "en_US",
      decimalSeparator: "::",
    );
    await tester.pumpWidget(
      _App(
        home: _Screen(controller: controller, locale: locale),
      ),
    );
    await tester.tap(find.byKey(_amountField));
    await tester.pumpAndSettle();

    final first = tester.getRect(find.byKey(AmountKeypad.keyFor("1")));
    final last = tester.getRect(find.byKey(AmountKeypad.backspaceKey));
    expect(first.left, greaterThanOrEqualTo(42));
    expect(first.top, greaterThan(0));
    expect(last.right, lessThanOrEqualTo(640 - 36));
    expect(last.bottom, lessThanOrEqualTo(200 - 12));
    await press(tester, "1:5");
    expect(controller.text, "1::5");
    await press(tester, "<<");
    expect(controller.text, "1");
  });

  testWidgets("the pad extends under the system area below it", (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(400, 800);
    tester.view.padding = const FakeViewPadding(bottom: 34);
    tester.view.viewPadding = const FakeViewPadding(bottom: 34);
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_App(home: _Screen(controller: testController())));
    await tester.tap(find.byKey(_amountField));
    await tester.pumpAndSettle();

    expect(inset(tester), "${AmountKeypad.height + 34}");
    expect(tester.getRect(find.byType(AmountKeypad)).bottom, 800);
    expect(
      tester.getRect(find.byKey(AmountKeypad.keyFor("0"))).bottom,
      lessThanOrEqualTo(800 - 34),
    );
  });

  test("only a mobile layout asks for the pad", () {
    final platformBefore = Util.layoutPlatform;
    final screenWidthBefore = Util.screenWidth;
    final isIpadBefore = Util.isIpad;
    addTearDown(() {
      Util.layoutPlatform = platformBefore;
      Util.screenWidth = screenWidthBefore;
      Util.isIpad = isIpadBefore;
    });

    TextInputType? on(String system, {double? screenWidth, bool? isIpad}) {
      Util.layoutPlatform = FakePlatform(operatingSystem: system);
      Util.screenWidth = screenWidth;
      Util.isIpad = isIpad;
      return AmountKeypadHost.keyboardType;
    }

    expect(on("android"), TextInputType.none);
    expect(on("ios", isIpad: false), TextInputType.none);
    // A Linux phone.
    expect(on("linux", screenWidth: 400), TextInputType.none);

    expect(on("linux", screenWidth: 1920), isNull);
    expect(on("macos"), isNull);
    expect(on("windows"), isNull);
    expect(on("ios", isIpad: true), isNull);
  });
}
