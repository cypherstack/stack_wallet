import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/models/isar/stack_theme.dart';
import 'package:stackwallet/pages/settings_views/wallet_settings_view/wallet_settings_wallet_settings/xpub_view.dart';
import 'package:stackwallet/providers/global/wallets_provider.dart';
import 'package:stackwallet/services/wallets.dart';
import 'package:stackwallet/themes/stack_colors.dart';
import 'package:stackwallet/themes/theme_providers.dart';
import 'package:stackwallet/wallets/isar/providers/wallet_info_provider.dart';
import 'package:stackwallet/wallets/wallet/wallet_mixin_interfaces/extended_keys_interface.dart';
import 'package:stackwallet/widgets/qr.dart';

import '../../sample_data/theme_json.dart';
import '../send_view/support/fake_wallets.dart';
import '../send_view/support/send_view_harness.dart';

class _Wallets extends Fake implements Wallets {
  final wallet = FakeBitcoinWallet();
  @override
  FakeBitcoinWallet getWallet(String walletId) => wallet;
}

void main() {
  setUpAll(loadButtonFont);
  testWidgets(
    'switching accounts invalidates the public key QR and copy button',
    (tester) async {
      tester.view.physicalSize = const Size(1600, 2400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final wallets = _Wallets();
      final wallet = wallets.wallet;
      final source = wallet.accountSession.source!;
      final theme = StackTheme.fromJson(json: lightThemeJsonMap);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            themeProvider.overrideWithProvider(StateProvider((ref) => theme)),
            pWallets.overrideWithValue(wallets),
            pWalletName(wallet.walletId).overrideWithValue('Test'),
          ],
          child: MaterialApp(
            theme: ThemeData(
              extensions: [StackColors.fromStackColorTheme(theme)],
            ),
            home: XPubView(
              walletId: wallet.walletId,
              xpubData: (
                fingerprint: 'test',
                xpubs: [
                  XPub(
                    path: "m/84'/0'/0'",
                    encoded: 'synthetic',
                    source: source,
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(QR), findsOneWidget);
      expect(find.text('Copy'), findsOneWidget);
      wallet.accountSession.select(null);
      await tester.pump();
      expect(find.text('Account changed'), findsOneWidget);
      expect(find.byType(QR), findsNothing);
      expect(find.text('Copy'), findsNothing);
      wallet.accountSession.select(source.ref);
      await tester.pump();
      expect(find.byType(QR), findsNothing);
    },
  );
}
