/// Parsing shared by Slatepack entry points and MWC format checks.
abstract final class SlatepackText {
  static final RegExp _armoredFrame = RegExp(
    r"BEGINSLATE(PACK|_BIN)\.[\s\S]*?ENDSLATE\1\.?",
  );
  static final RegExp _frameMarker = RegExp(
    r"(?:BEGIN|END)SLATE(?:PACK|_BIN)\b",
  );

  /// Whether [text] consists of exactly one armored Slatepack frame.
  static bool isArmored(String text) {
    final trimmed = text.trim();
    return _armoredFrame.firstMatch(trimmed)?.group(0) == trimmed;
  }

  /// Number of armored Slatepack frames found in [text].
  ///
  /// Returns 0 for plain JSON objects (`{...}`) so embedded text inside JSON
  /// fields is not mistaken for armored frames.
  static int armoredFrameCount(String text) {
    final trimmed = text.trim();
    if (trimmed.startsWith("{") && trimmed.endsWith("}")) return 0;
    return _armoredFrame.allMatches(trimmed).length;
  }

  /// Removes surrounding prose from an armored Slatepack.
  ///
  /// Plain slate JSON and unrecognized text (including multiple concatenated
  /// frames) are only trimmed so ambiguous inputs fail validation instead of
  /// silently taking the first frame.
  static String normalize(String text) {
    final trimmed = text.trim();
    if (trimmed.startsWith("{") && trimmed.endsWith("}")) return trimmed;
    final matches = _armoredFrame.allMatches(trimmed).toList();
    if (matches.length == 1) {
      final match = matches.single;
      final hasStrayMarker =
          _frameMarker.hasMatch(trimmed.substring(0, match.start)) ||
          _frameMarker.hasMatch(trimmed.substring(match.end));
      if (!hasStrayMarker) {
        return match.group(0)!;
      }
    }
    return trimmed;
  }
}
