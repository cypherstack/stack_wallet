import 'dart:convert';

import 'package:convert/convert.dart';

import 'zcash_wallet_persistence.dart';

/// Asks the wallet's database for the memos of one of its transactions.
typedef ZcashMemoReader = Future<DatabaseDocument> Function(
  DatabaseDocument request,
);

/// The text memos of a transaction's outputs as the one text its details
/// show: each one as [zcashMemoDisplayText] makes it, without those left
/// blank and without repeats, with a blank line between two. Empty when
/// none is left.
///
/// A memo with a blank line in it reads like two. The memos of one
/// transaction are all written by whoever made it, so that cannot pass one
/// person's words off as another's.
///
/// Anyone can pay the wallet with thousands of memos in one transaction, or
/// with memos of hundreds of short lines: what is past [_longestMemos]
/// characters or [_mostMemoLines] lines is left out, and the text says so.
String joinZcashMemos(Iterable<String?> memos) {
  final shown = <String>{};
  var length = 0;
  var whole = true;
  for (final memo in memos) {
    if (memo == null) continue;
    final text = zcashMemoDisplayText(memo);
    if (text.replaceAll(_showsNothing, '').isEmpty || shown.contains(text)) {
      continue;
    }
    length += text.length;
    whole = length <= _longestMemos;
    if (!whole) break;
    shown.add(text);
  }
  final lines = shown.join('\n\n').split('\n');
  if (whole && lines.length <= _mostMemoLines) return lines.join('\n');
  return [
    ...lines.take(_mostMemoLines),
    '',
    '(This transaction has more memo text, which is not shown.)',
  ].join('\n');
}

const _longestMemos = 8192;
const _mostMemoLines = 100;

/// Two blank lines and more, with the end of the line before them.
final _blankLines = RegExp(r'\n(?:[^\S\n]*\n){2,}');

/// White space, and what [zcashMemoDisplayText] leaves that shows nothing
/// without a character beside it: joiners, variation selectors, and the
/// fillers and blank of Hangul and Braille.
final _showsNothing = RegExp(
  r'[\s\u034F\u115F\u1160\u17B4\u17B5\u180B-\u180F\u200C\u200D\u2800'
  r'\u3164\uFE00-\uFE0F\uFFA0\u{E0100}-\u{E01EF}]',
  unicode: true,
);

/// [memo], which comes from the chain and so from anyone, without what
/// would change how the text around it reads while it shows nothing
/// itself: the control characters other than the tab and the line feed,
/// the bidirectional embeddings, overrides, isolates and marks, and the
/// zero-width space, the soft hyphen, the word joiner, the invisible
/// operators, the byte order mark, the annotation marks and the tags. A line
/// or paragraph separator becomes a line feed. A carriage return becomes a
/// line feed. A run of blank lines becomes one. The zero-width joiner and
/// non-joiner stay, as emoji and some scripts need them.
String zcashMemoDisplayText(String memo) => String.fromCharCodes(
  memo
      .replaceAll('\r\n', '\n')
      .replaceAll(RegExp('[\r\u2028\u2029]'), '\n')
      .runes
      .where((rune) => !_hiddenInMemo(rune)),
).replaceAll(_blankLines, '\n\n');

bool _hiddenInMemo(int rune) =>
    // C0 controls but the tab and the line feed, DEL, and C1 controls.
    (rune < 0x20 && rune != 0x09 && rune != 0x0A) ||
    (rune >= 0x7F && rune <= 0x9F) ||
    // The Arabic letter mark, the zero-width space, and the left-to-right
    // and right-to-left marks.
    rune == 0x061C ||
    rune == 0x200B ||
    rune == 0x200E ||
    rune == 0x200F ||
    // Embeddings and overrides, and their end.
    (rune >= 0x202A && rune <= 0x202E) ||
    // The word joiner and the invisible operators.
    (rune >= 0x2060 && rune <= 0x2064) ||
    // Isolates, and their end.
    (rune >= 0x2066 && rune <= 0x2069) ||
    // The soft hyphen, and the deprecated format characters.
    rune == 0x00AD ||
    (rune >= 0x206A && rune <= 0x206F) ||
    // The byte order mark, or zero-width no-break space.
    rune == 0xFEFF ||
    // Interlinear annotations, and tags.
    (rune >= 0xFFF9 && rune <= 0xFFFB) ||
    (rune >= 0xE0000 && rune <= 0xE007F);

/// The text of a memo given as the hex of its bytes, or null when it is
/// empty or is not text (ZIP 302).
String? zcashMemoText(String? memoHex) {
  if (memoHex == null || memoHex.isEmpty || memoHex.length > 512 * 2) {
    return null;
  }
  try {
    final bytes = hex.decode(memoHex);
    if (bytes.first >= 0xF5) return null;
    var end = bytes.length;
    while (end > 0 && bytes[end - 1] == 0) {
      end--;
    }
    return end == 0 ? null : utf8.decode(bytes.sublist(0, end));
  } on FormatException {
    return null;
  }
}
