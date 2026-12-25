import 'package:flutter_test/flutter_test.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
// Test-only substitution of the wakelock plugin's platform layer.
// ignore: depend_on_referenced_packages
import 'package:wakelock_plus_platform_interface/wakelock_plus_platform_interface.dart';

/// Stands in for the wake lock, which the app takes on every platform but
/// Linux and which a test has no plugin for, until the test is done.
void standInForWakelock() {
  final wakelock = wakelockPlusPlatformInstance;
  wakelockPlusPlatformInstance = _Wakelock();
  addTearDown(() => wakelockPlusPlatformInstance = wakelock);
}

class _Wakelock extends WakelockPlusPlatformInterface {
  bool on = false;

  @override
  Future<void> toggle({required bool enable}) async => on = enable;

  @override
  Future<bool> get enabled async => on;
}
