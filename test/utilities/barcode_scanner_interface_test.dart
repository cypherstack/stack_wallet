import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qr_code_scanner_plus/qr_code_scanner_plus.dart';
import 'package:stackwallet/models/isar/stack_theme.dart';
import 'package:stackwallet/themes/stack_colors.dart';
import 'package:stackwallet/themes/theme_providers.dart';
import 'package:stackwallet/utilities/barcode_scanner_interface.dart';
import 'package:stackwallet/widgets/desktop/qr_code_scanner_dialog.dart';
import 'package:stackwallet/widgets/qr_scanner.dart';

import '../sample_data/theme_json.dart';

class _Controller extends Fake implements QRViewController {}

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
Future<List<String>> _loggedByScan(WidgetTester tester, ScanResult? scanned) {
  return _logged(() async {
    await tester.pumpWidget(const MaterialApp(home: SizedBox()));
    final scan = const _Scanner().scan(
      context: tester.element(find.byType(SizedBox)),
    );
    await tester.pumpAndSettle();
    Navigator.of(tester.element(find.text("scanner page"))).pop(scanned);
    await tester.pumpAndSettle();
    final result = await scan;
    expect(result.failure, isNull);
    expect(result.rawContent, scanned?.rawContent);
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

  testWidgets("a successful scan returns and logs the exact debug payload", (
    tester,
  ) async {
    const text = "  example:data\n";
    final lines = await _loggedByScan(
      tester,
      const ScanResult(rawContent: text),
    );
    expect(lines, contains(contains("qrResult content: $text")));
  });

  for (final (platform, canRequestAgain) in [
    (TargetPlatform.iOS, false),
    (TargetPlatform.android, true),
    (TargetPlatform.android, false),
  ]) {
    testWidgets(
      'camera denial on $platform (can request again: $canRequestAgain)',
      (tester) async {
        final messenger = tester.binding.defaultBinaryMessenger;
        const permissions = MethodChannel(
          'flutter.baseflow.com/permissions/methods',
        );
        final calls = <String>[];
        messenger.setMockMethodCallHandler(permissions, (call) async {
          calls.add(call.method);
          return call.method == 'openAppSettings' || canRequestAgain;
        });
        addTearDown(
          () => messenger.setMockMethodCallHandler(permissions, null),
        );
        // Provide the native view ID without creating a camera.
        messenger.setMockMethodCallHandler(
          SystemChannels.platform_views,
          (call) async => 1,
        );
        addTearDown(
          () => messenger.setMockMethodCallHandler(
            SystemChannels.platform_views,
            null,
          ),
        );

        final theme = StackTheme.fromJson(json: lightThemeJsonMap);
        const host = Key('scanner host');
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              themeProvider.overrideWithValue(StateController(theme)),
            ],
            child: MaterialApp(
              theme: ThemeData(
                extensions: [StackColors.fromStackColorTheme(theme)],
              ),
              home: const SizedBox(key: host),
            ),
          ),
        );
        final scan = const BarcodeScannerWrapper().scan(
          context: tester.element(find.byKey(host)),
        );
        await tester.pump();
        final onPermissionSet = tester
            .widget<QRView>(find.byType(QRView))
            .onPermissionSet!;
        onPermissionSet(_Controller(), true);
        expect(find.byType(QrScanner), findsOneWidget);
        onPermissionSet(_Controller(), false);
        await tester.pumpAndSettle();

        expect(find.byType(QrScanner), findsNothing);
        if (canRequestAgain) {
          expect(find.text("Open settings?"), findsNothing);
        } else {
          expect(find.text("Open settings?"), findsOneWidget);
          await tester.tap(find.text("Continue"));
          await tester.pumpAndSettle();
        }
        expect((await scan).failure, ScanFailure.cameraPermissionDenied);
        expect(calls, [
          if (platform == TargetPlatform.android)
            'shouldShowRequestPermissionRationale',
          if (!canRequestAgain) 'openAppSettings',
        ]);
      },
      variant: TargetPlatformVariant.only(platform),
    );
  }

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
    expect(result.failure, ScanFailure.scannerError);
    expect(lines, contains(contains("QR code scan failed")));
  });
}
