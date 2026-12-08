import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_memo.dart';

String _hex(List<int> bytes) =>
    [for (final byte in bytes) byte.toRadixString(16).padLeft(2, '0')].join();

void main() {
  const more = '(This transaction has more memo text, which is not shown.)';

  test('a memo on file is read as ZIP 302 text', () {
    expect(zcashMemoText(_hex(utf8.encode('for bob'))), 'for bob');
    // As the chain holds it: padded with zeros to 512 bytes.
    expect(
      zcashMemoText(_hex([...utf8.encode('grüße'), ...List.filled(505, 0)])),
      'grüße',
    );
    // None, the empty memo, bytes that are not text, and what is not hex.
    expect(zcashMemoText(null), isNull);
    expect(zcashMemoText(''), isNull);
    expect(zcashMemoText(_hex([0xf6, ...List.filled(511, 0)])), isNull);
    expect(zcashMemoText(_hex(List.filled(512, 0))), isNull);
    expect(zcashMemoText(_hex([0xff, 0x01])), isNull);
    expect(zcashMemoText(_hex([0xc3, 0x28])), isNull);
    expect(zcashMemoText('zz'), isNull);
    expect(zcashMemoText('abc'), isNull);
  });

  test('only valid ZIP 302 text contributes to the visible memo', () {
    String shown(List<int> bytes) =>
        joinZcashMemos([zcashMemoText(_hex(bytes))]);
    expect(shown(utf8.encode('\uFEFFgrüße')), 'grüße');
    expect(shown(List.filled(512, 65)), 'A' * 512);
    expect(shown(List.filled(513, 65)), isEmpty);
    for (final bytes in [
      List.filled(512, 0),
      [0xf5, 65],
      [0xf6, 65],
      [0xff, 65],
      [0xc3, 0x28],
    ]) {
      expect(shown(bytes), isEmpty);
    }
    expect(zcashMemoText('-1'), isNull);
    expect(zcashMemoText('41+1'), isNull);
  });

  test('a memo is shown without what would hide or reorder its text', () {
    // Bidirectional overrides and embeddings, isolates, and marks.
    expect(zcashMemoDisplayText('pay \u202Eevil\u202C me'), 'pay evil me');
    expect(zcashMemoDisplayText('\u202A\u202B\u202Dx\u202C'), 'x');
    expect(zcashMemoDisplayText('\u2066a\u2067b\u2068c\u2069'), 'abc');
    expect(zcashMemoDisplayText('\u200Ea\u200Fb\u061C'), 'ab');
    // Zero-width characters that join nothing.
    expect(zcashMemoDisplayText('\u200Ba\u2060b\u2062c\uFEFF'), 'abc');
    // Soft hyphens, annotation marks, tags, and other separators.
    expect(zcashMemoDisplayText('a\u00ADb\uFFF9c\uFFFB'), 'abc');
    expect(zcashMemoDisplayText('ok\u{E0068}\u{E0069}\u{E007F}'), 'ok');
    expect(zcashMemoDisplayText('a\u2028b\u2029c'), 'a\nb\nc');
    // Control characters but the tab and the line feed.
    expect(zcashMemoDisplayText('a\u0000b\u0007c\u001Bd\u007Fe'), 'abcde');
    expect(zcashMemoDisplayText('a\u0085b\u009Bc'), 'abc');
    expect(zcashMemoDisplayText('a\tb\nc'), 'a\tb\nc');
    expect(zcashMemoDisplayText('a\r\nb\rc'), 'a\nb\nc');
    // What emoji and scripts need stays.
    expect(zcashMemoDisplayText('👨\u200D👩\u200D👧'), '👨\u200D👩\u200D👧');
    expect(zcashMemoDisplayText('می\u200Cخواهم'), 'می\u200Cخواهم');
    expect(zcashMemoDisplayText('grüße 😀'), 'grüße 😀');
  });

  test('the memos of several outputs are shown as one text', () {
    expect(joinZcashMemos(['thanks', 'and again']), 'thanks\n\nand again');
    // Repeats, and those left blank, go.
    expect(
      joinZcashMemos(['thanks', null, 'thanks\u200B', ' \u202E', 'more']),
      'thanks\n\nmore',
    );
    expect(joinZcashMemos([]), '');
    expect(joinZcashMemos([null, '\u2066']), '');
    // What joins or varies nothing shows nothing.
    expect(joinZcashMemos(['\u200D', '\uFE0F \u200C', '\u3164']), '');
  });

  test('memos past a length are left out, and the text says so', () {
    final long = joinZcashMemos([
      for (var i = 0; i < 2000; i++) '$i'.padRight(500, 'x'),
    ]);
    expect(long.length, lessThan(9000));
    expect(long, startsWith('0xxx'));
    expect(long, endsWith(more));
    // One memo of one line is always shown whole.
    expect(joinZcashMemos(['y' * 512]), 'y' * 512);
  });

  test('memos of many lines are cut short, and the text says so', () {
    // What blank lines alone make tall is shown whole.
    expect(joinZcashMemos(['a${'\n' * 510}b']), 'a\n\nb');
    expect(joinZcashMemos(['a\n \n\t\n\nb\nc\n\nd\n']), 'a\n\nb\nc\n\nd\n');
    for (final count in [1, 16]) {
      final tall = joinZcashMemos([
        for (var i = 0; i < count; i++) '$i${'\n.' * 255}',
      ]);
      expect(tall.split('\n').length, lessThan(110));
      expect(tall, startsWith('0\n.\n.\n'));
      expect(tall, endsWith('\n.\n\n$more'));
    }
    expect(joinZcashMemos(['1\n2\n3', '4\n5']), '1\n2\n3\n\n4\n5');
  });
}
