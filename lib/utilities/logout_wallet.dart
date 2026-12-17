import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../providers/global/active_wallet_provider.dart';
import '../providers/global/auto_swb_service_provider.dart';
import '../providers/providers.dart';
import '../providers/ui/transaction_filter_provider.dart';
import '../wallets/wallet/wallet.dart';
import 'enums/backup_frequency_type.dart';
import 'enums/sync_type_enum.dart';
import 'logger.dart';
import 'prefs.dart';

void logoutWallet(WidgetRef ref, String walletId) {
  clearCurrentWallet(ref);
  // A deletion that failed has already unloaded the wallet.
  final wallet = ref
      .read(pWallets)
      .wallets
      .where((e) => e.walletId == walletId)
      .firstOrNull;
  if (wallet == null) {
    Logging.instance.w("Logout of wallet $walletId, which is not loaded");
    return;
  }

  wallet.shouldAutoSync = false;
  final prefs = ref.read(prefsChangeNotifierProvider);
  if (prefs.isAutoBackupEnabled &&
      prefs.backupFrequencyType == BackupFrequencyType.afterClosingAWallet) {
    unawaited(ref.read(autoSWBServiceProvider).doBackup());
  }

  exitUnlessKeptSynced(wallet, prefs);
}

void exitUnlessKeptSynced(Wallet wallet, Prefs prefs) {
  switch (prefs.syncType) {
    case SyncingType.currentWalletOnly:
      unawaited(wallet.exit());
    case SyncingType.selectedWalletsAtStartup:
      if (!prefs.walletIdsSyncOnStartup.contains(wallet.walletId)) {
        unawaited(wallet.exit());
      }
    case SyncingType.allWalletsOnStartup:
      break;
  }
}

void clearCurrentWallet(WidgetRef ref) {
  ref.read(transactionFilterProvider.state).state = null;
  ref.read(currentWalletIdProvider.notifier).state = null;
}
