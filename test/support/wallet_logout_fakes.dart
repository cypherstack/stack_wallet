import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/models/isar/stack_theme.dart';
import 'package:stackwallet/pages/home_view/home_view.dart';
import 'package:stackwallet/providers/global/active_wallet_provider.dart';
import 'package:stackwallet/providers/global/prefs_provider.dart';
import 'package:stackwallet/providers/global/wallets_provider.dart';
import 'package:stackwallet/services/wallets.dart';
import 'package:stackwallet/themes/stack_colors.dart';
import 'package:stackwallet/themes/theme_service.dart';
import 'package:stackwallet/utilities/enums/backup_frequency_type.dart';
import 'package:stackwallet/utilities/enums/sync_type_enum.dart';
import 'package:stackwallet/utilities/flutter_secure_storage_interface.dart';
import 'package:stackwallet/utilities/prefs.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/isar/providers/wallet_info_provider.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';

import '../sample_data/theme_json.dart';

class FakePrefs extends ChangeNotifier implements Prefs {
  FakePrefs({
    this.syncType = SyncingType.allWalletsOnStartup,
    this.isAutoBackupEnabled = false,
    this.backupFrequencyType = BackupFrequencyType.afterClosingAWallet,
    this.walletIdsSyncOnStartup = const [],
  });

  @override
  final SyncingType syncType;

  @override
  final bool isAutoBackupEnabled;

  @override
  final BackupFrequencyType backupFrequencyType;

  @override
  final List<String> walletIdsSyncOnStartup;

  @override
  AutoLockInfo get autoLockInfo => (enabled: false, minutes: 1);

  @override
  bool get enableExchange => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeWallet implements Wallet {
  var exits = 0;

  @override
  String get walletId => "wallet";

  @override
  bool shouldAutoSync = true;

  @override
  Future<void> exit() async => exits++;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeWallets implements Wallets {
  FakeWallets(this.wallets);

  @override
  List<Wallet> wallets;

  @override
  Wallet getWallet(String walletId) =>
      wallets.firstWhere((e) => e.walletId == walletId);

  Object? deletionError;

  @override
  Future<void> deleteWallet(
    WalletInfo info,
    SecureStorageInterface secureStorage,
  ) async {
    // The real service unloads the wallet before deleting its data.
    wallets.removeWhere((wallet) => wallet.walletId == info.walletId);
    if (deletionError case final error?) throw error;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeThemeService implements ThemeService {
  @override
  StackTheme? getTheme({required String themeId}) =>
      StackTheme.fromJson(json: lightThemeJsonMap);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Shows [page] above the route named [home], with [wallet] open under the
/// syncing preference that closes it on logout.
Future<ProviderContainer> pumpWithOpenWallet(
  WidgetTester tester,
  FakeWallet wallet,
  Widget page, {
  String home = HomeView.routeName,
  List<Override> overrides = const [],
}) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        prefsChangeNotifierProvider.overrideWithValue(
          FakePrefs(syncType: SyncingType.currentWalletOnly),
        ),
        pWallets.overrideWithValue(FakeWallets([wallet])),
        pThemeService.overrideWithValue(_FakeThemeService()),
        pWalletInfo.overrideWithProvider(
          (walletId) => Provider(
            (_) => WalletInfo.createNew(
              coin: Bitcoin(CryptoCurrencyNetwork.main),
              name: "Wallet",
              walletIdOverride: walletId,
            ),
          ),
        ),
        pWalletName.overrideWithProvider((_) => Provider((_) => "Wallet")),
        ...overrides,
      ],
      child: MaterialApp(
        theme: ThemeData(
          extensions: [
            StackColors.fromStackColorTheme(
              StackTheme.fromJson(json: lightThemeJsonMap),
            ),
          ],
        ),
        onGenerateRoute: (_) => null,
        onGenerateInitialRoutes: (_) => [
          MaterialPageRoute(
            settings: RouteSettings(name: home),
            builder: (_) => const Text("home"),
          ),
          MaterialPageRoute(builder: (_) => page),
        ],
      ),
    ),
  );
  final app = ProviderScope.containerOf(
    tester.element(find.byType(MaterialApp)),
  );
  app.read(currentWalletIdProvider.notifier).state = wallet.walletId;
  return app;
}
