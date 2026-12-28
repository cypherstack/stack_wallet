import 'package:flutter/widgets.dart';
import 'package:stackwallet/utilities/barcode_scanner_interface.dart';

class FakeScanner implements BarcodeScannerInterface {
  FakeScanner([this.rawContent]);

  String? rawContent;
  int scans = 0;

  @override
  Future<ScanResult> scan({required BuildContext context}) async {
    scans++;
    return ScanResult(rawContent: rawContent);
  }
}
