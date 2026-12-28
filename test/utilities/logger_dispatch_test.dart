import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:logger/logger.dart';
import 'package:stackwallet/utilities/logger.dart';

void main() {
  test('a missing isolate port writes one fallback line without recursion', () {
    final lines = <String>[];
    runZoned(
      () =>
          Logging.instance.logToIsolate(Level.warning, 'example', toFile: true),
      zoneSpecification: ZoneSpecification(
        print: (_, _, _, line) => lines.add(line),
      ),
    );
    expect(lines, hasLength(1));
    expect(lines.single, contains('LOGGING FAILED'));
    expect(lines.single, contains('example'));
  });

  test('a broken console cannot recursively dispatch the fallback', () {
    var calls = 0;
    runZoned(
      () =>
          Logging.instance.logToIsolate(Level.error, 'example', toFile: false),
      zoneSpecification: ZoneSpecification(
        print: (_, _, _, _) {
          calls++;
          throw StateError('console unavailable');
        },
      ),
    );
    expect(calls, 1);
  });
}
