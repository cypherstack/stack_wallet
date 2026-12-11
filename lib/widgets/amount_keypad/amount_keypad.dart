import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../../themes/stack_colors.dart';
import '../../utilities/assets.dart';
import '../../utilities/constants.dart';
import '../../utilities/text_styles.dart';

/// The in-app number pad for amount fields: the ten digits, one decimal
/// separator and backspace, on a sheet at the bottom of the screen.
///
/// Each number and separator key types its label.
class AmountKeypad extends StatefulWidget {
  const AmountKeypad({
    super.key,
    required this.decimalSeparator,
    required this.bottomSafeArea,
    required this.onCharacter,
    required this.onBackspace,
  });

  /// The separator the key shows and types. Null leaves that key
  /// out, for a field that takes whole numbers only.
  final String? decimalSeparator;

  /// The height of the system area at the bottom of the screen that the sheet
  /// extends under.
  final double bottomSafeArea;

  final ValueChanged<String> onCharacter;
  final VoidCallback onBackspace;

  static const _keyHeight = 50;
  static const _gap = 8;
  static const _topPadding = 16;
  static const _bottomPadding = 8;
  static const _sidePadding = 16.0;

  /// The preferred height of the keys and spacing above [bottomSafeArea].
  static const double height =
      _topPadding + 4.0 * _keyHeight + 3 * _gap + _bottomPadding;

  static Key keyFor(String character) => Key("amountKeypadKey_$character");
  static const separatorKey = Key("amountKeypadSeparatorKey");
  static const backspaceKey = Key("amountKeypadBackspaceKey");

  @override
  State<AmountKeypad> createState() => _AmountKeypadState();
}

/// The touches on the pad that wait to press their key, in the order they
/// began. A touch waits when it starts where the system takes swipes.
class _WaitingTouches {
  final _touches = <({int pointer, VoidCallback press})>[];

  void add(int pointer, VoidCallback press) =>
      _touches.add((pointer: pointer, press: press));

  /// Forgets the touch of [pointer], and returns whether it was waiting.
  bool remove(int pointer) {
    final count = _touches.length;
    _touches.removeWhere((touch) => touch.pointer == pointer);
    return _touches.length != count;
  }

  /// Presses the key of every waiting touch, in the order they began.
  void pressAll() {
    final touches = List.of(_touches);
    _touches.clear();
    for (final touch in touches) {
      touch.press();
    }
  }
}

class _AmountKeypadState extends State<AmountKeypad> {
  final _waitingTouches = _WaitingTouches();

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<StackColors>()!;
    final style = STextStyles.w500_16(context).copyWith(fontSize: 20);

    Widget digit(String d) => _AmountKeypadKey(
      key: AmountKeypad.keyFor(d),
      waitingTouches: _waitingTouches,
      onPressed: () => widget.onCharacter(d),
      child: Text(d, style: style),
    );

    Widget row(List<Widget> keys) => Expanded(
      flex: AmountKeypad._keyHeight,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final (index, key) in keys.indexed) ...[
            if (index > 0) SizedBox(width: AmountKeypad._gap.toDouble()),
            Expanded(child: key),
          ],
        ],
      ),
    );

    final separator = widget.decimalSeparator;

    final safe = MediaQuery.viewPaddingOf(context);
    return Material(
      type: MaterialType.transparency,
      // A number pad reads left to right in every language.
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: MediaQuery.withClampedTextScaling(
          maxScaleFactor: 1.5,
          // A tap that misses a key is still a tap on the pad: without this
          // the app's tap-to-dismiss would take it and close the pad.
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            excludeFromSemantics: true,
            onTap: () {},
            child: Container(
              decoration: BoxDecoration(
                color: colors.popupBG,
                borderRadius: const BorderRadius.vertical(
                  top: Radius.circular(16),
                ),
                boxShadow: const [
                  BoxShadow(
                    color: Color(0x1F000000),
                    blurRadius: 18,
                    offset: Offset(0, -4),
                  ),
                ],
              ),
              padding: EdgeInsets.fromLTRB(
                safe.left + AmountKeypad._sidePadding,
                0,
                safe.right + AmountKeypad._sidePadding,
                widget.bottomSafeArea,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Spacer(flex: AmountKeypad._topPadding),
                  row([digit("1"), digit("2"), digit("3")]),
                  const Spacer(flex: AmountKeypad._gap),
                  row([digit("4"), digit("5"), digit("6")]),
                  const Spacer(flex: AmountKeypad._gap),
                  row([digit("7"), digit("8"), digit("9")]),
                  const Spacer(flex: AmountKeypad._gap),
                  row([
                    if (separator == null)
                      const SizedBox.shrink()
                    else
                      _AmountKeypadKey(
                        key: AmountKeypad.separatorKey,
                        waitingTouches: _waitingTouches,
                        semanticsLabel: switch (separator) {
                          "." => "Decimal separator, period",
                          "," => "Decimal separator, comma",
                          _ => "Decimal separator, $separator",
                        },
                        onPressed: () => widget.onCharacter(separator),
                        child: Text(
                          separator,
                          style: style.copyWith(fontWeight: FontWeight.w700),
                        ),
                      ),
                    digit("0"),
                    _AmountKeypadKey(
                      key: AmountKeypad.backspaceKey,
                      waitingTouches: _waitingTouches,
                      semanticsLabel: "Backspace",
                      repeats: true,
                      onPressed: widget.onBackspace,
                      child: SvgPicture.asset(
                        Assets.svg.delete,
                        width: 24,
                        height: 24,
                        colorFilter: ColorFilter.mode(
                          colors.textDark,
                          BlendMode.srcIn,
                        ),
                      ),
                    ),
                  ]),
                  const Spacer(flex: AmountKeypad._bottomPadding),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _AmountKeypadKey extends StatefulWidget {
  const _AmountKeypadKey({
    super.key,
    required this.waitingTouches,
    required this.onPressed,
    required this.child,
    this.semanticsLabel,
    this.repeats = false,
  });

  final _WaitingTouches waitingTouches;
  final VoidCallback onPressed;
  final Widget child;
  final String? semanticsLabel;

  /// Whether holding the key down presses it over and over.
  final bool repeats;

  @override
  State<_AmountKeypadKey> createState() => _AmountKeypadKeyState();
}

class _AmountKeypadKeyState extends State<_AmountKeypadKey> {
  /// The touches holding the key down.
  final _pointers = <int>{};
  Timer? _repeatTimer;

  @override
  void dispose() {
    _repeatTimer?.cancel();
    super.dispose();
  }

  void _press() {
    if (!mounted) {
      return;
    }
    HapticFeedback.lightImpact();
    widget.onPressed();
  }

  /// Whether [position] is where the system takes swipes, like Android's back
  /// gesture at the sides of the screen and its home gesture at the bottom.
  bool _inSystemGestureArea(Offset position) {
    final insets = MediaQuery.systemGestureInsetsOf(context);
    final size = MediaQuery.sizeOf(context);
    return position.dx < insets.left ||
        position.dx > size.width - insets.right ||
        position.dy > size.height - insets.bottom;
  }

  // A key acts when it is touched, not when it is let go, so keys pressed
  // one after the other are typed in that order even if the first is let go
  // last. Each touch presses it, also a second finger on a key already held.
  //
  // A touch that starts where the system takes swipes waits: it presses the
  // key when it is let go, when another key is touched, or, on backspace,
  // when it is held. A swipe the system takes over, which the app sees as a
  // cancelled touch, types nothing.
  void _onPointerDown(PointerDownEvent event) {
    if (event.buttons != kPrimaryButton) {
      return;
    }
    // A key touched now shows the touches still waiting were taps.
    widget.waitingTouches.pressAll();
    setState(() => _pointers.add(event.pointer));
    if (_inSystemGestureArea(event.position)) {
      widget.waitingTouches.add(event.pointer, _press);
    } else {
      _press();
    }
    if (widget.repeats) {
      _repeatTimer?.cancel();
      _repeatTimer = Timer(kLongPressTimeout, () {
        widget.waitingTouches.pressAll();
        _repeatTimer = Timer.periodic(
          const Duration(milliseconds: 80),
          (_) => widget.onPressed(),
        );
      });
    }
  }

  /// A touch that slides off the key lets go of it.
  void _onPointerMove(PointerMoveEvent event) {
    if (!mounted || !_pointers.contains(event.pointer)) {
      return;
    }
    final size = context.size;
    if (size != null &&
        (Offset.zero & size)
            .inflate(kTouchSlop)
            .contains(event.localPosition)) {
      return;
    }
    widget.waitingTouches.remove(event.pointer);
    _release(event.pointer);
  }

  void _onPointerUp(PointerUpEvent event) {
    if (widget.waitingTouches.remove(event.pointer)) {
      _press();
    }
    _release(event.pointer);
  }

  void _onPointerCancel(PointerCancelEvent event) {
    widget.waitingTouches.remove(event.pointer);
    _release(event.pointer);
  }

  void _release(int pointer) {
    if (!_pointers.contains(pointer)) {
      return;
    }
    // The pad can be gone before the key is let go.
    if (mounted) {
      setState(() => _pointers.remove(pointer));
    } else {
      _pointers.remove(pointer);
    }
    if (_pointers.isEmpty) {
      _repeatTimer?.cancel();
      _repeatTimer = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<StackColors>()!;
    final fill = colors.textFieldDefaultBG;

    return Semantics(
      button: true,
      label: widget.semanticsLabel,
      // A screen reader presses the key without touching it.
      onTap: _press,
      child: Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: _onPointerDown,
        onPointerMove: _onPointerMove,
        onPointerUp: _onPointerUp,
        onPointerCancel: _onPointerCancel,
        child: Container(
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: _pointers.isNotEmpty
                ? Color.alphaBlend(
                    colors.textDark.withValues(alpha: 0.12),
                    fill,
                  )
                : fill,
            borderRadius: BorderRadius.circular(
              Constants.size.circularBorderRadius,
            ),
          ),
          // A key with a label of its own is read by that, not by its symbol.
          child: ExcludeSemantics(
            excluding: widget.semanticsLabel != null,
            child: FittedBox(fit: BoxFit.scaleDown, child: widget.child),
          ),
        ),
      ),
    );
  }
}
