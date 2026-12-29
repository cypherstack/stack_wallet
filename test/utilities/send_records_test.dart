import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/utilities/send_records.dart';

void main() {
  test('a record that cannot be saved does not keep the others from '
      'it', () async {
    for (final failing in [0, 1, 2]) {
      final saved = <int>[];
      final all = await saveSendRecords([
        for (var i = 0; i < 3; i++)
          () async {
            if (i == failing) throw StateError('disk full');
            saved.add(i);
          },
      ]);
      expect(all, isFalse);
      expect(saved, [0, 1, 2]..remove(failing));
    }
    expect(await saveSendRecords([() async {}]), isTrue);
    expect(await saveSendRecords(const []), isTrue);
  });
}
