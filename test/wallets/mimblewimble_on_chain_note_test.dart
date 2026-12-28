import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/wallets/wallet/supporting/mimblewimble_on_chain_note.dart';

void main() {
  test("skips the other participant's placeholder on a send", () {
    for (final placeholder in [null, '', 'null']) {
      expect(
        mimblewimbleOnChainNote([placeholder, 'thanks for lunch']),
        'thanks for lunch',
      );
    }
  });

  test('returns no note when no participant left a message', () {
    expect(mimblewimbleOnChainNote(['null', 'null']), isNull);
    expect(mimblewimbleOnChainNote(['', null]), isNull);
    expect(mimblewimbleOnChainNote([]), isNull);
    expect(mimblewimbleOnChainNote(null), isNull);
  });

  test('keeps the first authored message intact', () {
    expect(mimblewimbleOnChainNote([' first ', 'second']), ' first ');
  });
}
