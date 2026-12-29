import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:platform/platform.dart' as platform;
import 'package:stackwallet/models/isar/stack_theme.dart';
import 'package:stackwallet/pages/send_view/confirm_transaction_view.dart';
import 'package:stackwallet/providers/global/prefs_provider.dart';
import 'package:stackwallet/providers/global/wallets_provider.dart';
import 'package:stackwallet/themes/stack_colors.dart';
import 'package:stackwallet/themes/theme_providers.dart';
import 'package:stackwallet/utilities/amount/amount.dart';
import 'package:stackwallet/utilities/amount/amount_formatter.dart';
import 'package:stackwallet/utilities/amount/amount_unit.dart';
import 'package:stackwallet/utilities/stack_file_system.dart';
import 'package:stackwallet/utilities/util.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/providers/wallet_info_provider.dart';
import 'package:stackwallet/wallets/models/tx_data.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';

import '../../sample_data/theme_json.dart';
import '../../wallets/support/xelis_test_fakes.dart';
import 'support/fake_wallets.dart';

void main() {
  for (final desktop in [false, true]) {
    for (final (newWallet, memo) in <(Wallet Function(), String?)>[
      (FakeZcashWallet.new, 'for the invoice'),
      (FakeZcashWallet.new, ''),
      (FakeZcashWallet.new, null),
      // The row is for Zcash sends only.
      (FakeStellarWallet.new, 'for the invoice'),
    ]) {
      final wallet = newWallet();
      final coin = wallet.cryptoCurrency;
      testWidgets('confirmation memo desktop=$desktop '
          'coin=${coin.prettyName} memo=$memo', (tester) async {
        final previousPlatform = Util.layoutPlatform;
        final previousWidth = Util.screenWidth;
        final previousIpad = Util.isIpad;
        final previousThemes = StackFileSystem.themesDir;
        Util.layoutPlatform = platform.FakePlatform(
          operatingSystem: desktop ? 'macos' : 'android',
        );
        Util.screenWidth = null;
        Util.isIpad = false;
        StackFileSystem.themesDir = Directory('test/sample_data').absolute;
        tester.view.physicalSize = const Size(1400, 1800);
        tester.view.devicePixelRatio = 1;
        addTearDown(() {
          Util.layoutPlatform = previousPlatform;
          Util.screenWidth = previousWidth;
          Util.isIpad = previousIpad;
          StackFileSystem.themesDir = previousThemes;
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });
        final amount = Amount(rawValue: BigInt.from(1000), fractionDigits: 8);
        final theme = StackTheme.fromJson(json: lightThemeJsonMap);
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              pWallets.overrideWithValue(ConfirmationWallets(wallet)),
              pWalletCoin('review-test').overrideWithValue(coin),
              prefsChangeNotifierProvider.overrideWithValue(
                ConfirmationPrefs(),
              ),
              themeProvider.overrideWithProvider(StateProvider((ref) => theme)),
              pAmountFormatter(coin).overrideWithValue(
                AmountFormatter(
                  unit: AmountUnit.normal,
                  locale: 'en_US',
                  coin: coin,
                  maxDecimals: 8,
                ),
              ),
            ],
            child: MaterialApp(
              theme: ThemeData(
                extensions: [StackColors.fromStackColorTheme(theme)],
              ),
              home: Scaffold(
                body: ConfirmTransactionView(
                  walletId: 'review-test',
                  onSuccess: () {},
                  txData: TxData(
                    note: '',
                    noteOnChain: '',
                    memo: memo,
                    fee: Amount(rawValue: BigInt.from(125), fractionDigits: 8),
                    recipients: [
                      TxRecipient(
                        address: 'destination',
                        amount: amount,
                        isChange: false,
                        addressType: coin.defaultAddressType,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        // The memo is what the recipient reads: it is shown before the send
        // is confirmed, and a send without one has no row for it.
        final shown = find.byKey(const Key('confirmTransactionMemo'));
        if (memo == null || memo.isEmpty || coin is! Zcash) {
          expect(shown, findsNothing);
          expect(find.text('Memo'), findsNothing);
        } else {
          expect(tester.widget<SelectableText>(shown).data, memo);
          expect(find.text('Memo'), findsOneWidget);
        }
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      });
    }
  }
}
