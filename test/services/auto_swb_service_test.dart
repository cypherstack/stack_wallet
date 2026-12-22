import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/services/auto_swb_service.dart';
import 'package:stackwallet/utilities/enums/backup_frequency_type.dart';
import 'package:stackwallet/utilities/flutter_secure_storage_interface.dart';

import '../support/wallet_logout_fakes.dart';

/// Counts the backups it is asked for.
class _Service extends AutoSWBService {
  _Service() : super(secureStorageInterface: FakeSecureStorage());

  var backups = 0;

  @override
  Future<void> doBackup() async => backups++;
}

void main() {
  test("a backup at every app start is made when the service starts", () {
    final service = _Service();

    service.start(
      FakePrefs(
        isAutoBackupEnabled: true,
        backupFrequencyType: BackupFrequencyType.everyAppStart,
      ),
    );

    expect(service.backups, 1);
    expect(service.isActivePeriodicTimer, isFalse);
  });

  test("a backup every ten minutes is made ten minutes after the service "
      "starts", () {
    fakeAsync((async) {
      final service = _Service();

      service.start(
        FakePrefs(
          isAutoBackupEnabled: true,
          backupFrequencyType: BackupFrequencyType.everyTenMinutes,
        ),
      );
      expect(service.backups, 0);
      async.elapse(const Duration(minutes: 10));

      expect(service.backups, 1);
      service.dispose();
    });
  });

  test("a backup after closing a wallet is left to that closing", () {
    final service = _Service();

    service.start(
      FakePrefs(
        isAutoBackupEnabled: true,
        backupFrequencyType: BackupFrequencyType.afterClosingAWallet,
      ),
    );

    expect(service.backups, 0);
    expect(service.isActivePeriodicTimer, isFalse);
  });

  test("no backup is made while automatic backups are off", () {
    final service = _Service();

    service.start(
      FakePrefs(backupFrequencyType: BackupFrequencyType.everyAppStart),
    );

    expect(service.backups, 0);
  });
}
