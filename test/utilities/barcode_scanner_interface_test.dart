import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/utilities/barcode_scanner_interface.dart';
import 'package:stackwallet/widgets/desktop/qr_code_scanner_dialog.dart';
import 'package:stackwallet/widgets/qr_scanner.dart';

/// The shared scanner showing a page that needs no camera.
class _Scanner extends BarcodeScannerWrapper {
  const _Scanner();

  @override
  Widget get scanner => const Text("scanner page");
}

Future<List<String>> _logged(Future<void> Function() body) async {
  final lines = <String>[];
  await runZoned(
    body,
    zoneSpecification: ZoneSpecification(
      print: (_, _, _, line) => lines.add(line),
    ),
  );
  return lines;
}

/// Scans from a screen and closes the scanner with [scanned].
Future<List<String>> _loggedByScan(WidgetTester tester, String? scanned) {
  return _logged(() async {
    await tester.pumpWidget(const MaterialApp(home: SizedBox()));
    final scan = const _Scanner().scan(
      context: tester.element(find.byType(SizedBox)),
    );
    await tester.pumpAndSettle();
    Navigator.of(tester.element(find.text("scanner page"))).pop(scanned);
    await tester.pumpAndSettle();
    await scan;
  });
}

void main() {
  testWidgets(
    "Android and iOS open the Scan QR code page",
    (tester) async {
      expect(const BarcodeScannerWrapper().scanner, isA<QrScanner>());
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
    }),
  );

  testWidgets("Linux, macOS and Windows open the Scan QR code dialog", (
    tester,
  ) async {
    expect(const BarcodeScannerWrapper().scanner, isA<QrCodeScannerDialog>());
  }, variant: TargetPlatformVariant.desktop());

  testWidgets("a closed scanner is logged", (tester) async {
    final lines = await _loggedByScan(tester, null);

    expect(lines, contains(contains("Qr scanning cancelled")));
  });

  testWidgets("a scanner that fails to open is logged and scans nothing", (
    tester,
  ) async {
    await tester.pumpWidget(const SizedBox());
    late final ScanResult result;

    final lines = await _logged(() async {
      result = await const _Scanner().scan(
        context: tester.element(find.byType(SizedBox)),
      );
    });

    expect(result.rawContent, isNull);
    expect(lines, contains(contains("Error opening QR code scanner dialog")));
  });
}
