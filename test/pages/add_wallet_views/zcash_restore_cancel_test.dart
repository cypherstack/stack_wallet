import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:platform/platform.dart' as platform;
import 'package:stackwallet/models/isar/stack_theme.dart';
import 'package:stackwallet/models/node_model.dart';
import 'package:stackwallet/pages/add_wallet_views/restore_wallet_view/restore_wallet_view.dart';
import 'package:stackwallet/pages/add_wallet_views/restore_wallet_view/sub_widgets/restoring_dialog.dart';
import 'package:stackwallet/providers/global/secure_store_provider.dart';
import 'package:stackwallet/providers/providers.dart';
import 'package:stackwallet/services/node_service.dart';
import 'package:stackwallet/services/wallets.dart';
import 'package:stackwallet/services/zcash_sapling_parameters.dart';
import 'package:stackwallet/themes/stack_colors.dart';
import 'package:stackwallet/themes/theme_service.dart';
import 'package:stackwallet/utilities/clipboard_interface.dart';
import 'package:stackwallet/utilities/flutter_secure_storage_interface.dart';
import 'package:stackwallet/utilities/util.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';

import '../../sample_data/theme_json.dart';
import '../../support/wakelock_stand_in.dart';
import '../../wallets/support/xelis_test_fakes.dart';
import '../../wallets/support/zcash_test_coins.dart';

void main() {
  listZcashCoins();

  testWidgets('cancelling a restore closes its dialog when the wallet cannot '
      'be deleted yet', (tester) async {
    final layout = Util.layoutPlatform;
    Util.layoutPlatform = platform.FakePlatform(operatingSystem: 'android');
    addTearDown(() => Util.layoutPlatform = layout);
    standInForWakelock();
    final parameters = ZcashSaplingParameters.instance;
    ZcashSaplingParameters.instance = _InstalledParameters();
    addTearDown(() => ZcashSaplingParameters.instance = parameters);
    tester.view.physicalSize = const Size(1200, 4000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final theme = StackTheme.fromJson(json: lightThemeJsonMap);
    final wallets = _BusyWallets();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          pThemeService.overrideWithValue(_Themes(theme)),
          pWallets.overrideWithValue(wallets),
          secureStoreProvider.overrideWithValue(_WaitingSecrets()),
          nodeServiceChangeNotifierProvider.overrideWithValue(_Nodes()),
          prefsChangeNotifierProvider.overrideWithValue(SessionPrefs()),
        ],
        child: MaterialApp(
          theme: ThemeData(
            extensions: [StackColors.fromStackColorTheme(theme)],
          ),
          home: RestoreWalletView(
            walletName: 'restored',
            coin: Zcash(CryptoCurrencyNetwork.main),
            seedWordsLength: 12,
            mnemonicPassphrase: '',
            restoreBlockHeight: 2000000,
            clipboard: _Phrase(),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const Key('restoreWalletPasteButton')));
    await tester.pump();
    await tester.tap(find.text('Restore'));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Restore').last);
    // The dialog's arrows never settle.
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(RestoringDialog), findsOneWidget);

    await tester.tap(find.text('Cancel'));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(wallets.deleted.single.name, 'restored');
    expect(find.byType(RestoringDialog), findsNothing);
  });
}

class _Themes extends Fake implements ThemeService {
  _Themes(this.theme);

  final StackTheme theme;

  @override
  StackTheme? getTheme({required String themeId}) => theme;
}

class _InstalledParameters extends ZcashSaplingParameters {
  @override
  Future<bool> isInstalled() async => true;
}

class _Phrase extends Fake implements ClipboardInterface {
  @override
  Future<ClipboardData?> getData(String format) async => const ClipboardData(
    text:
        'abandon abandon abandon abandon abandon abandon abandon abandon '
        'abandon abandon abandon about',
  );
}

/// Whose files are busy.
class _BusyWallets extends Fake implements Wallets {
  final deleted = <WalletInfo>[];

  @override
  Future<void> deleteWallet(WalletInfo info, SecureStorageInterface _) async {
    deleted.add(info);
    throw StateError('busy');
  }
}

/// Holds up the restore, as a keyring does that asks to be unlocked.
class _WaitingSecrets extends MemorySecrets {
  @override
  dynamic noSuchMethod(Invocation invocation) => invocation.memberName == #write
      ? Completer<void>().future
      : super.noSuchMethod(invocation);
}

class _Nodes extends Fake implements NodeService {
  @override
  NodeModel? getPrimaryNodeFor({required CryptoCurrency currency}) =>
      currency.defaultNode(isPrimary: true);

  @override
  void addListener(VoidCallback listener) {}

  @override
  void removeListener(VoidCallback listener) {}
}
