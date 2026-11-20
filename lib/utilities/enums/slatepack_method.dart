/// How a Mimblewimble transaction is exchanged with the other party.
enum SlatepackMethod {
  /// Manual slatepack exchange (copy/paste, QR codes, files).
  slatepack("Slatepack"),

  /// Automatic exchange through the coin's relay server (epicbox, mwcmqs).
  relay("Automatic");

  const SlatepackMethod(this.label);

  /// Label on the method toggle.
  final String label;
}
