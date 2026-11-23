import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/services.dart';

class Utf8ByteLengthLimitingTextInputFormatter extends TextInputFormatter {
  Utf8ByteLengthLimitingTextInputFormatter(
    this.maxBytes, {
    this.tryMinifyJson = false,
  }) : assert(maxBytes == -1 || maxBytes > 0);

  final int maxBytes;
  final bool tryMinifyJson;

  static String _maybeTryMinify(String text, bool tryMinifyJson) {
    if (tryMinifyJson) {
      try {
        final json = jsonDecode(text);
        final minified = jsonEncode(json);
        return minified;
      } catch (_) {}
    }

    return text;
  }

  static TextEditingValue truncate(
    TextEditingValue value,
    int maxBytes,
    bool tryMinifyJson,
  ) {
    final String text = _maybeTryMinify(value.text, tryMinifyJson);
    final encoded = utf8.encode(text);

    if (encoded.length <= maxBytes) {
      return value;
    }

    int validLength = maxBytes;
    while (validLength > 0 && (encoded[validLength] & 0xC0) == 0x80) {
      validLength--;
    }

    final truncated = utf8.decode(encoded.sublist(0, validLength));

    return TextEditingValue(
      text: truncated,
      selection: value.selection.copyWith(
        baseOffset: math.min(value.selection.start, truncated.length),
        extentOffset: math.min(value.selection.end, truncated.length),
      ),
      composing:
          !value.composing.isCollapsed &&
              truncated.length > value.composing.start
          ? TextRange(
              start: value.composing.start,
              end: math.min(value.composing.end, truncated.length),
            )
          : TextRange.empty,
    );
  }

  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) {
    if (maxBytes == -1 ||
        utf8
                .encode(_maybeTryMinify(newValue.text, tryMinifyJson))
                .lengthInBytes <=
            maxBytes) {
      return newValue;
    }

    assert(maxBytes > 0);

    if (utf8
                .encode(_maybeTryMinify(oldValue.text, tryMinifyJson))
                .lengthInBytes ==
            maxBytes &&
        oldValue.selection.isCollapsed) {
      return oldValue;
    }

    return truncate(newValue, maxBytes, tryMinifyJson);
  }
}

/// Comes first among a field's formatters, to see the edit as typed.
class KeyPressFormatter extends TextInputFormatter {
  bool isLastEditKeyPress = false;

  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) {
    isLastEditKeyPress = _changedLength(oldValue.text, newValue.text) <= 1;
    return newValue;
  }
}

/// The length of the longer of the parts in which [a] and [b] differ.
int _changedLength(String a, String b) {
  final shorter = math.min(a.length, b.length);
  var start = 0;
  while (start < shorter && a.codeUnitAt(start) == b.codeUnitAt(start)) {
    start++;
  }
  var end = 0;
  while (end < shorter - start &&
      a.codeUnitAt(a.length - 1 - end) == b.codeUnitAt(b.length - 1 - end)) {
    end++;
  }
  return math.max(a.length, b.length) - start - end;
}

/// The cursor keeps its place in [part].
TextEditingValue keptPart(TextEditingValue typed, String part) {
  if (part == typed.text) {
    return typed;
  }
  final start = typed.text.indexOf(part);
  return TextEditingValue(
    text: part,
    selection: TextSelection.collapsed(
      offset: start < 0
          ? part.length
          : (typed.selection.baseOffset - start).clamp(0, part.length),
    ),
  );
}
