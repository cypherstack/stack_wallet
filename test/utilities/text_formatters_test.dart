import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/utilities/text_formatters.dart';

void main() {
  bool isKeyPress(String before, String after) {
    final formatter = KeyPressFormatter();
    formatter.formatEditUpdate(
      TextEditingValue(text: before),
      TextEditingValue(text: after),
    );
    return formatter.isLastEditKeyPress;
  }

  test("a character typed, deleted or typed over one is a key press", () {
    expect(isKeyPress("alce", "alice"), isTrue);
    expect(isKeyPress("alice", "alce"), isTrue);
    expect(isKeyPress("alice", "alyce"), isTrue);
  });

  test("a text pasted over one of its length is not a key press", () {
    expect(isKeyPress("xxxxx", "alice"), isFalse);
  });

  test("the cursor goes to the end of a part the typed text does not "
      "hold", () {
    final kept = keptPart(
      const TextEditingValue(
        text: "http://a@http://b",
        selection: TextSelection.collapsed(offset: 1),
      ),
      "a@b",
    );

    expect(kept.text, "a@b");
    expect(kept.selection.baseOffset, 3);
  });
}
