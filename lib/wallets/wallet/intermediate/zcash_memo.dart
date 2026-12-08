import 'dart:convert';
import 'dart:isolate';

import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

/// A transaction and what its memos are read with.
typedef ZcashMemoRequest = ({
  zcash.ZcashNetwork network,
  String transactionHex,
  String ufvk,
  int? minedHeight,
  int? regtestNu63ActivationHeight,
});

/// Reads the text memos of the outputs of a transaction that the wallet's
/// keys open: those paid to it, and those it paid, which are encrypted to
/// its outgoing viewing key.
typedef ZcashMemoReader = Future<List<String>> Function(
  ZcashMemoRequest request,
);

/// The reader the wallet uses: the backend's, in a background isolate,
/// which decrypts the transaction once.
Future<List<String>> readZcashMemos(ZcashMemoRequest request) =>
    Isolate.run(() => _read(request));

List<String> _read(ZcashMemoRequest request) {
  final memos = <String>[];
  for (final output in zcash.readNativeTransactionMemos(
    network: request.network,
    transactionHex: request.transactionHex,
    ufvk: request.ufvk,
    minedHeight: request.minedHeight,
    regtestNu63ActivationHeight: request.regtestNu63ActivationHeight,
  )) {
    final text = output.text;
    if (text != null && text.isNotEmpty && !memos.contains(text)) {
      memos.add(text);
    }
  }
  return memos;
}

/// The text memos of a transaction's outputs as the one text its details
/// show: each one as [zcashMemoDisplayText] makes it, without those left
/// blank and without repeats, with a blank line between two. Empty when
/// none is left.
///
/// A memo with a blank line in it reads like two. The memos of one
/// transaction are all written by whoever made it, so that cannot pass one
/// person's words off as another's.
String joinZcashMemos(Iterable<String?> memos) => {
  for (final memo in memos)
    if (memo != null) zcashMemoDisplayText(memo),
}.where((memo) => memo.trim().isNotEmpty).join('\n\n');

/// [memo], which comes from the chain and so from anyone, without what
/// would change how the text around it reads while it shows nothing
/// itself: the control characters other than the tab and the line feed,
/// the bidirectional embeddings, overrides, isolates and marks, and the
/// zero-width space, the word joiner, the invisible operators and the
/// byte order mark. A carriage return becomes a line feed. The zero-width
/// joiner and non-joiner stay, as emoji and some scripts need them.
String zcashMemoDisplayText(String memo) => String.fromCharCodes(
  memo
      .replaceAll('\r\n', '\n')
      .replaceAll('\r', '\n')
      .runes
      .where((rune) => !_hiddenInMemo(rune)),
);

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
    // The byte order mark, or zero-width no-break space.
    rune == 0xFEFF;

/// The text of a memo given as the hex of its bytes, or null when it is
/// empty or is not text (ZIP 302).
String? zcashMemoText(String? memoHex) {
  if (memoHex == null || memoHex.isEmpty || memoHex.length.isOdd) return null;
  final bytes = <int>[];
  for (var i = 0; i < memoHex.length; i += 2) {
    final byte = int.tryParse(memoHex.substring(i, i + 2), radix: 16);
    if (byte == null) return null;
    bytes.add(byte);
  }
  if (bytes.first >= 0xF5) return null;
  var end = bytes.length;
  while (end > 0 && bytes[end - 1] == 0) {
    end--;
  }
  if (end == 0) return null;
  try {
    return utf8.decode(bytes.sublist(0, end));
  } on FormatException {
    return null;
  }
}
