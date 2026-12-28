enum ScanFailure { cameraPermissionDenied, scannerError }

class ScanResult {
  const ScanResult({required this.rawContent}) : failure = null;

  const ScanResult.failed(ScanFailure reason)
    : failure = reason,
      rawContent = null;

  /// Null when the user closed the scanner or the scan failed.
  final String? rawContent;
  final ScanFailure? failure;
}
