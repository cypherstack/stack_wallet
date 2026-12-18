import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../utilities/amount/amount_input_formatter.dart';
import '../../utilities/util.dart';
import 'amount_keypad.dart';

/// Shows [AmountKeypad] in place of the system keyboard while an amount field
/// has focus. One host serves the whole app, from [MaterialApp.builder].
///
/// A field opts in by passing [keyboardType] as its keyboard type and having
/// an [AmountInputFormatter]. It stays an ordinary text field: a key press
/// reaches it the way a typed key does, so its input formatters and
/// `onChanged` run, and its cursor, selection and edit menu keep working.
///
/// While the pad is up the host reports its height as the bottom view inset,
/// so the screen below resizes as it does for the system keyboard.
class AmountKeypadHost extends StatefulWidget {
  const AmountKeypadHost({super.key, required this.child});

  final Widget child;

  /// The keyboard type of an amount field. On mobile it asks for no system
  /// keyboard, which is what brings up the pad. Desktop keeps its default.
  static TextInputType? get keyboardType =>
      Util.isDesktop ? null : TextInputType.none;

  /// Closes the pad if it is up, and returns whether it was. For the system's
  /// back, which closes a system keyboard before it leaves the screen.
  static bool dismiss() {
    final host = _AmountKeypadHostState._current;
    if (host == null || host._field == null) {
      return false;
    }
    FocusManager.instance.primaryFocus?.unfocus();
    return true;
  }

  @override
  State<AmountKeypadHost> createState() => _AmountKeypadHostState();
}

/// Keeps a screen from being swiped away while the pad is up on it.
class _PadIsUp extends PopEntry<Object?> {
  @override
  final ValueNotifier<bool> canPopNotifier = ValueNotifier(false);

  @override
  void onPopInvokedWithResult(bool didPop, Object? result) {
    if (!didPop) {
      AmountKeypadHost.dismiss();
    }
  }
}

class _AmountKeypadHostState extends State<AmountKeypadHost>
    with SingleTickerProviderStateMixin {
  static _AmountKeypadHostState? _current;

  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 250),
  );
  late final CurvedAnimation _slide = CurvedAnimation(
    parent: _controller,
    curve: Curves.easeOutCubic,
    reverseCurve: Curves.easeInCubic,
  );

  /// The focused amount field, while there is one.
  EditableTextState? _field;

  /// What the separator key shows. Kept while the pad slides away.
  String? _decimalSeparator;

  final _padIsUp = _PadIsUp();

  /// The screen [_padIsUp] is registered on.
  ModalRoute<Object?>? _route;

  bool _syncScheduled = false;

  @override
  void initState() {
    super.initState();
    // The app builds a new host when its theme changes, while a field can
    // keep its focus. The new host carries on where the old one was, so the
    // pad does not drop out for a frame.
    final previous = _current;
    if (previous != null && previous.mounted) {
      _field = previous._field;
      _decimalSeparator = previous._decimalSeparator;
      _controller.value = previous._controller.value;
    }
    _current = this;
    FocusManager.instance.addListener(_onFocusChanged);
    _syncAfterNextFrame();
    _controller.addStatusListener((status) {
      if (status == AnimationStatus.completed) {
        _showFieldAfterLayout();
      }
    });
    if (_field != null) {
      _controller.forward();
    } else {
      _controller.reverse();
    }
  }

  @override
  void dispose() {
    if (_current == this) {
      _current = null;
    }
    FocusManager.instance.removeListener(_onFocusChanged);
    _keepRoute(null);
    _padIsUp.canPopNotifier.dispose();
    _slide.dispose();
    _controller.dispose();
    super.dispose();
  }

  static AmountInputFormatter? _formatterOf(EditableTextState field) => field
      .widget
      .inputFormatters
      ?.whereType<AmountInputFormatter>()
      .firstOrNull;

  void _onFocusChanged() {
    _syncAfterNextFrame();
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  /// Resolves focus after layout, once fields have moved or unmounted.
  void _sync() {
    if (!mounted) return;
    final context = FocusManager.instance.primaryFocus?.context;
    final focused = context != null && context.mounted
        ? context.findAncestorStateOfType<EditableTextState>()
        : null;
    EditableTextState? field;
    var separator = _decimalSeparator;
    if (focused != null &&
        focused.mounted &&
        focused.widget.keyboardType == TextInputType.none) {
      final formatter = _formatterOf(focused);
      if (formatter != null) {
        // A focused amount field can turn read-only and back again.
        _syncAfterNextFrame();
        if (!focused.widget.readOnly) {
          field = focused;
          separator = formatter.allowsFraction
              ? formatter.decimalSeparator
              : null;
        }
      }
    }
    _keepRoute(
      field != null && defaultTargetPlatform == TargetPlatform.android
          ? ModalRoute.of(field.context)
          : null,
    );
    final isOtherField = field != _field;
    if (!isOtherField && separator == _decimalSeparator) {
      return;
    }

    setState(() {
      _field = field;
      _decimalSeparator = separator;
    });
    if (!isOtherField) {
      return;
    }
    if (field == null) {
      _controller.reverse();
    } else if (_controller.isCompleted) {
      _showFieldAfterLayout();
    } else {
      _controller.forward();
    }
  }

  void _syncAfterNextFrame() {
    if (_syncScheduled) {
      return;
    }
    _syncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _syncScheduled = false;
      _sync();
    });
  }

  /// Android's back swipe pops a screen without asking anyone first. While the
  /// pad is up on [route] that swipe is turned off, so it arrives as the
  /// system's back does and closes the pad.
  void _keepRoute(ModalRoute<Object?>? route) {
    if (route == _route) {
      return;
    }
    _route?.unregisterPopEntry(_padIsUp);
    _route = route;
    route?.registerPopEntry(_padIsUp);
  }

  /// Scrolls the field into view above the pad, once the screen has been laid
  /// out around the pad.
  void _showFieldAfterLayout() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final field = _field;
      if (!mounted || field == null || !field.mounted) {
        return;
      }
      // The whole text field, not only the line of text inside it.
      BuildContext target = field.context;
      field.context.visitAncestorElements((element) {
        if (element.widget is TextField) {
          target = element;
          return false;
        }
        return true;
      });
      Scrollable.ensureVisible(
        target,
        duration: const Duration(milliseconds: 150),
        alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
      );
    });
  }

  /// Applies an edit to the field as a typed key would, so the field's input
  /// formatters decide whether it is accepted.
  void _edit(
    EditableTextState? field,
    TextEditingValue? Function(TextEditingValue value, TextSelection selection)
    edit,
  ) {
    // A key acts only on the field the pad was shown for, and only while the
    // pad is still up for it: a key held down as focus moves on does nothing
    // in the next field.
    if (field == null ||
        field != _field ||
        !field.mounted ||
        !field.widget.focusNode.hasPrimaryFocus ||
        field.widget.readOnly) {
      return;
    }
    final value = field.textEditingValue;
    final edited = edit(
      value,
      value.selection.isValid
          ? value.selection
          : TextSelection.collapsed(offset: value.text.length),
    );
    if (edited != null) {
      // Typing closes the edit menu.
      field.hideToolbar(false);
      field.userUpdateTextEditingValue(edited, SelectionChangedCause.keyboard);
    }
  }

  void _type(EditableTextState? field, String character) => _edit(
    field,
    (value, selection) => TextEditingValue(
      text: value.text.replaceRange(selection.start, selection.end, character),
      selection: TextSelection.collapsed(
        offset: selection.start + character.length,
      ),
    ),
  );

  void _backspace(EditableTextState? field) => _edit(field, (value, selection) {
    var start = selection.start;
    var end = selection.end;
    if (selection.isCollapsed) {
      if (start == 0) return null;
      start--;
    }
    final separator = _decimalSeparator;
    if (separator != null && separator.length > 1) {
      final index = value.text.indexOf(separator);
      if (index >= 0 && start < index + separator.length && end > index) {
        start = min(start, index);
        end = max(end, index + separator.length);
      }
    }
    return TextEditingValue(
      text: value.text.replaceRange(start, end, ""),
      selection: TextSelection.collapsed(offset: start),
    );
  });

  @override
  Widget build(BuildContext context) {
    final mediaQuery = MediaQuery.of(context);
    final bottomSafeArea = mediaQuery.viewPadding.bottom;
    // Keep room for the focused field in landscape and split-screen.
    final usableHeight = max(
      0.0,
      mediaQuery.size.height - mediaQuery.viewPadding.vertical,
    );
    final padHeight =
        min(AmountKeypad.height, usableHeight * 2 / 3) + bottomSafeArea;

    return AnimatedBuilder(
      animation: _slide,
      child: widget.child,
      builder: (context, child) {
        final field = _field;
        final shown = padHeight * _slide.value;
        final inset = max(mediaQuery.viewInsets.bottom, shown);
        return Stack(
          fit: StackFit.expand,
          children: [
            MediaQuery(
              data: mediaQuery.copyWith(
                viewInsets: mediaQuery.viewInsets.copyWith(bottom: inset),
                padding: mediaQuery.padding.copyWith(
                  bottom: max(0.0, bottomSafeArea - inset),
                ),
              ),
              child: child!,
            ),
            if (!_controller.isDismissed)
              Positioned(
                left: 0,
                right: 0,
                bottom: shown - padHeight,
                height: padHeight,
                // A tap on a key is not a tap outside the field.
                child: TextFieldTapRegion(
                  child: Semantics(
                    container: true,
                    explicitChildNodes: true,
                    label: "Amount keypad",
                    onDismiss: AmountKeypadHost.dismiss,
                    child: AmountKeypad(
                      // New keys for each field, so a key held down for one
                      // field stops repeating when the next one takes the pad.
                      key: ObjectKey(field),
                      decimalSeparator: _decimalSeparator,
                      bottomSafeArea: bottomSafeArea,
                      onCharacter: (character) => _type(field, character),
                      onBackspace: () => _backspace(field),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}
