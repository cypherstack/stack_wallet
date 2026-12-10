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
/// Every key types exactly the character it shows.
class AmountKeypad extends StatelessWidget {
  const AmountKeypad({
    super.key,
    required this.decimalSeparator,
    required this.bottomSafeArea,
    required this.onCharacter,
    required this.onBackspace,
  });

  /// The character the separator key shows and types. Null leaves that key
  /// out, for a field that takes whole numbers only.
  final String? decimalSeparator;

  /// The height of the system area at the bottom of the screen that the sheet
  /// extends under.
  final double bottomSafeArea;

  final ValueChanged<String> onCharacter;
  final VoidCallback onBackspace;

  static const _keyHeight = 50.0;
  static const _gap = 8.0;
  static const _topPadding = 16.0;
  static const _bottomPadding = 8.0;
  static const _sidePadding = 16.0;

  /// The height of the pad, not counting [bottomSafeArea].
  static const double height =
      _topPadding + 4 * _keyHeight + 3 * _gap + _bottomPadding;

  static Key keyFor(String character) => Key("amountKeypadKey_$character");
  static const separatorKey = Key("amountKeypadSeparatorKey");
  static const backspaceKey = Key("amountKeypadBackspaceKey");

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<StackColors>()!;
    final style = STextStyles.w500_16(context).copyWith(fontSize: 20);

    Widget digit(String d) => _AmountKeypadKey(
      key: keyFor(d),
      onPressed: () => onCharacter(d),
      child: Text(d, style: style),
    );

    Widget row(List<Widget> keys) => Row(
      children: [
        for (final (index, key) in keys.indexed) ...[
          if (index > 0) const SizedBox(width: _gap),
          Expanded(child: key),
        ],
      ],
    );

    final separator = decimalSeparator;

    return Material(
      type: MaterialType.transparency,
      // A number pad reads left to right in every language.
      child: Directionality(
        textDirection: TextDirection.ltr,
        // The keys have a fixed height.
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
                _sidePadding,
                _topPadding,
                _sidePadding,
                _bottomPadding + bottomSafeArea,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  row([digit("1"), digit("2"), digit("3")]),
                  const SizedBox(height: _gap),
                  row([digit("4"), digit("5"), digit("6")]),
                  const SizedBox(height: _gap),
                  row([digit("7"), digit("8"), digit("9")]),
                  const SizedBox(height: _gap),
                  row([
                    if (separator == null)
                      const SizedBox(height: _keyHeight)
                    else
                      _AmountKeypadKey(
                        key: separatorKey,
                        semanticsLabel: "Decimal separator",
                        onPressed: () => onCharacter(separator),
                        child: Text(
                          separator,
                          style: style.copyWith(fontWeight: FontWeight.w700),
                        ),
                      ),
                    digit("0"),
                    _AmountKeypadKey(
                      key: backspaceKey,
                      semanticsLabel: "Backspace",
                      repeats: true,
                      onPressed: onBackspace,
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
    required this.onPressed,
    required this.child,
    this.semanticsLabel,
    this.repeats = false,
  });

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
    HapticFeedback.lightImpact();
    widget.onPressed();
  }

  // A key acts when it is touched, not when it is let go, so keys pressed
  // one after the other are typed in that order even if the first is let go
  // last. Each touch presses it, also a second finger on a key already held.
  void _onPointerDown(PointerDownEvent event) {
    if (event.buttons != kPrimaryButton) {
      return;
    }
    setState(() => _pointers.add(event.pointer));
    _press();
    if (widget.repeats) {
      _repeatTimer?.cancel();
      _repeatTimer = Timer(kLongPressTimeout, () {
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
    _release(event.pointer);
  }

  void _onPointerGone(PointerEvent event) => _release(event.pointer);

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
        onPointerUp: _onPointerGone,
        onPointerCancel: _onPointerGone,
        child: Container(
          height: AmountKeypad._keyHeight,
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
            child: widget.child,
          ),
        ),
      ),
    );
  }
}
