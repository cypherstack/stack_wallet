import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/models/transaction_filter.dart';
import 'package:stackwallet/providers/global/active_wallet_provider.dart';
import 'package:stackwallet/providers/global/auto_swb_service_provider.dart';
import 'package:stackwallet/providers/global/prefs_provider.dart';
import 'package:stackwallet/providers/global/wallets_provider.dart';
import 'package:stackwallet/providers/ui/transaction_filter_provider.dart';
import 'package:stackwallet/services/auto_swb_service.dart';
import 'package:stackwallet/utilities/enums/backup_frequency_type.dart';
import 'package:stackwallet/utilities/enums/sync_type_enum.dart';
import 'package:stackwallet/utilities/logout_wallet.dart';

import '../support/wallet_logout_fakes.dart';

class _FakeAutoSWBService extends ChangeNotifier implements AutoSWBService {
  var backups = 0;

  @override
  Future<void> doBackup() async => backups++;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Logs [wallet] out under [prefs] and returns the backups it started.
Future<int> _logout(
  WidgetTester tester,
  FakeWallet wallet,
  FakePrefs prefs, {
  bool loaded = true,
}) async {
  final backups = _FakeAutoSWBService();
  late WidgetRef ref;
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        prefsChangeNotifierProvider.overrideWithValue(prefs),
        autoSWBServiceProvider.overrideWithValue(backups),
        pWallets.overrideWithValue(FakeWallets([if (loaded) wallet])),
      ],
      child: Consumer(
        builder: (_, r, _) {
          ref = r;
          return const SizedBox();
        },
      ),
    ),
  );
  ref.read(currentWalletIdProvider.notifier).state = wallet.walletId;
  ref.read(transactionFilterProvider.notifier).state = TransactionFilter(
    sent: true,
    received: false,
    trade: false,
    from: null,
    to: null,
    amount: null,
    keyword: "",
  );

  logoutWallet(ref, wallet.walletId);
  await tester.pump();

  expect(ref.read(currentWalletIdProvider), isNull);
  expect(ref.read(transactionFilterProvider), isNull);
  expect(wallet.shouldAutoSync, !loaded);
  return backups.backups;
}

void main() {
  testWidgets("clears the current wallet and its transaction filter", (
    tester,
  ) async {
    final wallet = FakeWallet();
    final backups = await _logout(tester, wallet, FakePrefs());

    expect(backups, 0);
    expect(wallet.exits, 0);
  });

  testWidgets("only forgets a wallet that is no longer loaded", (tester) async {
    final wallet = FakeWallet();
    final prefs = FakePrefs(
      isAutoBackupEnabled: true,
      syncType: SyncingType.currentWalletOnly,
    );

    await expectLater(
      () async =>
          expect(await _logout(tester, wallet, prefs, loaded: false), 0),
      prints(contains("not loaded")),
    );
    expect(wallet.exits, 0);
  });

  testWidgets("backs up when auto backup runs after closing a wallet", (
    tester,
  ) async {
    for (final (prefs, expected) in [
      (FakePrefs(isAutoBackupEnabled: true), 1),
      (
        FakePrefs(
          isAutoBackupEnabled: true,
          backupFrequencyType: BackupFrequencyType.everyTenMinutes,
        ),
        0,
      ),
      (FakePrefs(), 0),
    ]) {
      expect(await _logout(tester, FakeWallet(), prefs), expected);
    }
  });

  testWidgets("closes the wallet according to the syncing preference", (
    tester,
  ) async {
    for (final (prefs, exits) in [
      (FakePrefs(syncType: SyncingType.currentWalletOnly), 1),
      (FakePrefs(syncType: SyncingType.selectedWalletsAtStartup), 1),
      (
        FakePrefs(
          syncType: SyncingType.selectedWalletsAtStartup,
          walletIdsSyncOnStartup: ["wallet"],
        ),
        0,
      ),
      (FakePrefs(syncType: SyncingType.allWalletsOnStartup), 0),
    ]) {
      final wallet = FakeWallet();
      await _logout(tester, wallet, prefs);
      expect(wallet.exits, exits, reason: "${prefs.syncType}");
    }
  });
}
