/// On a send the first participant may be the recipient, and the wallet
/// plugins sometimes encode a missing message as the literal string "null".
String? mimblewimbleOnChainNote(Iterable<String?>? messages) {
  for (final text in messages ?? const <String?>[]) {
    if (text != null && text.isNotEmpty && text != "null") {
      return text;
    }
  }
  return null;
}
