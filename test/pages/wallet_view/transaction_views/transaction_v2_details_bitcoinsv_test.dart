import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/transaction.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/v2/input_v2.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/v2/output_v2.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/v2/transaction_v2.dart';
import 'package:stackwallet/models/isar/stack_theme.dart';
import 'package:stackwallet/pages/wallet_view/transaction_views/tx_v2/transaction_v2_details_view.dart';
import 'package:stackwallet/providers/global/prefs_provider.dart';
import 'package:stackwallet/providers/global/wallets_provider.dart';
import 'package:stackwallet/providers/wallet/transaction_note_provider.dart';
import 'package:stackwallet/themes/stack_colors.dart';
import 'package:stackwallet/themes/theme_providers.dart';
import 'package:stackwallet/utilities/amount/amount_formatter.dart';
import 'package:stackwallet/utilities/amount/amount_unit.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/providers/wallet_info_provider.dart';
import 'package:stackwallet/wallets/wallet/impl/bitcoinsv_wallet.dart';

import '../../../sample_data/theme_json.dart';
import '../../../wallets/support/xelis_test_fakes.dart';

class _Wallet extends Fake implements BitcoinsvWallet<Bitcoinsv> {
  @override
  final cryptoCurrency = Bitcoinsv(CryptoCurrencyNetwork.main);

  @override
  String get walletId => 'fee';
}

void main() {
  for (final (name, inputValue, height, fee, block) in [
    ('the fee of a transaction', '150001000', 100, '0.00001000 BSV', '100'),
    ('no fee when an input value is missing', '0', 100, 'Unknown', '100'),
    (
      'no height before a block',
      '150001000',
      null,
      '0.00001000 BSV',
      'Pending',
    ),
  ]) {
    testWidgets('shows $name', (tester) async {
      final wallet = _Wallet();
      final transaction = TransactionV2(
        walletId: wallet.walletId,
        blockHash: 'block',
        hash: 'tx',
        txid: 'tx',
        timestamp: 0,
        height: height,
        inputs: [
          InputV2.isarCantDoRequiredInDefaultConstructor(
            scriptSigHex: null,
            scriptSigAsm: null,
            sequence: null,
            outpoint: null,
            addresses: const [],
            valueStringSats: inputValue,
            witness: null,
            innerRedeemScriptAsm: null,
            coinbase: null,
            walletOwns: false,
          ),
        ],
        outputs: [
          OutputV2.isarCantDoRequiredInDefaultConstructor(
            scriptPubKeyHex: '',
            valueStringSats: '150000000',
            addresses: const ['1K6LZdwpKT5XkEZo2T2kW197aMXYbYMc4f'],
            walletOwns: true,
          ),
        ],
        version: 1,
        type: TransactionType.incoming,
        subType: TransactionSubType.none,
        otherData: null,
      );
      final theme = StackTheme.fromJson(json: lightThemeJsonMap);

      tester.view.physicalSize = const Size(1400, 2000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            pWallets.overrideWithValue(ConfirmationWallets(wallet)),
            pWalletChainHeight(wallet.walletId).overrideWithValue(101),
            pTransactionNote((walletId: wallet.walletId, txid: 'tx'))
                .overrideWithValue(null),
            prefsChangeNotifierProvider.overrideWithValue(ConfirmationPrefs()),
            themeProvider.overrideWithProvider(StateProvider((ref) => theme)),
            pAmountFormatter(wallet.cryptoCurrency).overrideWithValue(
              AmountFormatter(
                unit: AmountUnit.normal,
                locale: 'en_US',
                coin: wallet.cryptoCurrency,
                maxDecimals: 8,
              ),
            ),
          ],
          child: MaterialApp(
            theme: ThemeData(
              extensions: [StackColors.fromStackColorTheme(theme)],
            ),
            home: TransactionV2DetailsView(
              transaction: transaction,
              walletId: wallet.walletId,
              coin: wallet.cryptoCurrency,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Transaction fee'), findsOneWidget);
      expect(find.text(fee), findsOneWidget);
      expect(find.text('Block height'), findsOneWidget);
      expect(find.text(block), findsOneWidget);
    });
  }
}
