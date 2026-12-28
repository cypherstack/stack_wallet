import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:platform/platform.dart' as platform;
import 'package:stackwallet/models/isar/models/blockchain_data/address.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/utxo.dart';
import 'package:stackwallet/models/isar/stack_theme.dart';
import 'package:stackwallet/pages/coin_control/zcash_coin_move.dart';
import 'package:stackwallet/pages/send_view/confirm_transaction_view.dart';
import 'package:stackwallet/providers/global/prefs_provider.dart';
import 'package:stackwallet/providers/global/wallets_provider.dart';
import 'package:stackwallet/services/wallets.dart';
import 'package:stackwallet/themes/stack_colors.dart';
import 'package:stackwallet/themes/theme_service.dart';
import 'package:stackwallet/utilities/amount/amount.dart';
import 'package:stackwallet/utilities/amount/amount_formatter.dart';
import 'package:stackwallet/utilities/amount/amount_unit.dart';
import 'package:stackwallet/utilities/prefs.dart';
import 'package:stackwallet/utilities/util.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/providers/wallet_info_provider.dart';
import 'package:stackwallet/wallets/models/tx_data.dart';
import 'package:stackwallet/wallets/wallet/impl/zcash_wallet.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_send.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';

import '../../sample_data/theme_json.dart';
import '../send_view/support/fake_wallets.dart' show LegacyZcashAccounts;

final _coin = Zcash(CryptoCurrencyNetwork.main);

Amount _zatoshis(int value) =>
    Amount(rawValue: BigInt.from(value), fractionDigits: _coin.fractionDigits);

final _utxo = UTXO(
  walletId: 'zcash',
  txid: 'aa' * 32,
  vout: 1,
  value: 250000,
  name: '',
  isBlocked: false,
  blockedReason: null,
  isCoinbase: false,
  blockHash: null,
  blockHeight: 900,
  blockTime: null,
);

void main() {
  late platform.Platform originalPlatform;

  setUp(() => originalPlatform = Util.layoutPlatform);
  tearDown(() => Util.layoutPlatform = originalPlatform);

  /// Shows a page with a button that moves [_utxo] of [wallet]. On the
  /// desktop the page is in a navigator of its own, as coin control is in
  /// the navigator of the home view.
  Future<void> pump(WidgetTester tester, _Wallet wallet, String os) async {
    Util.layoutPlatform = platform.FakePlatform(operatingSystem: os);
    final theme = StackTheme.fromJson(json: lightThemeJsonMap);
    tester.view.physicalSize = const Size(1200, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final page = Scaffold(
      body: Builder(
        builder: (context) => TextButton(
          onPressed: () => moveZcashCoinsToIronwood(
            context,
            wallet: wallet,
            coins: [_utxo],
            onSuccess: () {},
          ),
          child: const Text('Move'),
        ),
      ),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          pThemeService.overrideWithValue(_TestThemeService(theme)),
          pWallets.overrideWithValue(_Wallets(wallet)),
          pWalletCoin('zcash').overrideWithValue(_coin),
          prefsChangeNotifierProvider.overrideWithValue(_Prefs()),
          pAmountFormatter(_coin).overrideWithValue(
            AmountFormatter(
              unit: AmountUnit.normal,
              locale: 'en_US',
              coin: _coin,
              maxDecimals: _coin.fractionDigits,
            ),
          ),
        ],
        child: MaterialApp(
          theme: ThemeData(
            extensions: [StackColors.fromStackColorTheme(theme)],
          ),
          home: os == 'android'
              ? page
              : Navigator(
                  onGenerateRoute: (_) =>
                      MaterialPageRoute<void>(builder: (_) => page),
                ),
        ),
      ),
    );
    await tester.tap(find.text('Move'));
    await tester.pump();
    expect(find.text('Preparing transaction'), findsOneWidget);
    expect(wallet.outpoints, {'${'aa' * 32}:1'});
  }

  for (final os in ['android', 'linux']) {
    testWidgets('$os: a move prepared while the app is locked keeps the '
        'lock, and is shown once the app is unlocked', (tester) async {
      final wallet = _Wallet();
      await pump(tester, wallet, os);

      // The lock screen is a page on a phone, and a dialog on the desktop.
      final root = tester.state<NavigatorState>(find.byType(Navigator).first);
      unawaited(
        os == 'android'
            ? root.push(
                MaterialPageRoute<void>(builder: (_) => const Text('Locked')),
              )
            : showDialog<void>(
                context: root.context,
                barrierDismissible: false,
                builder: (_) => const Text('Locked'),
              ),
      );
      // The dialog shows a running animation: no pumpAndSettle while it is
      // on the screen.
      await tester.pump(const Duration(seconds: 1));
      wallet.answer.complete();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      expect(
        ModalRoute.of(tester.element(find.text('Locked')))!.isCurrent,
        isTrue,
      );
      expect(
        find.text('Preparing transaction', skipOffstage: false),
        findsOneWidget,
      );
      expect(find.byType(ConfirmTransactionView), findsNothing);

      // The user unlocks the app.
      Navigator.of(tester.element(find.text('Locked'))).pop();
      for (var frame = 0; frame < 4; frame++) {
        await tester.pump(const Duration(milliseconds: 500));
      }

      expect(find.text('Preparing transaction'), findsNothing);
      expect(
        tester
            .widget<ConfirmTransactionView>(find.byType(ConfirmTransactionView))
            .txData
            .txid,
        wallet.txData.txid,
      );
      expect(wallet.cancelled, isEmpty);
      Navigator.of(
        tester.element(find.byType(ConfirmTransactionView)),
        rootNavigator: true,
      ).pop();
      await tester.pumpAndSettle();
    });

    testWidgets('$os: the coins that cannot be moved fit a small window, and '
        'the dialog can be closed', (tester) async {
      final wallet = _Wallet();
      await pump(tester, wallet, os);
      tester.view.physicalSize = os == 'android'
          ? const Size(360, 640)
          : const Size(1000, 600);
      wallet.answer.completeError(
        ZcashUnmovableCoinsException([
          for (var index = 0; index < 50; index++)
            (
              outpoint: '${'aa' * 32}:$index',
              valueZatoshis: index.isEven ? 250000 : null,
              reason: 'the wallet does not hold it',
            ),
        ]),
      );
      await tester.pumpAndSettle();

      expect(find.text('The coins were not moved'), findsOneWidget);
      // The phone's dialog scrolls as a whole.
      final ok = find.text(os == 'android' ? 'OK' : 'Ok');
      await tester.ensureVisible(ok);
      await tester.pumpAndSettle();
      await tester.tap(ok);
      await tester.pumpAndSettle();
      expect(find.text('The coins were not moved'), findsNothing);
      expect(wallet.cancelled, isEmpty);
    });

    for (final by in ['Cancel', 'a page that replaces all others']) {
      testWidgets('$os: $by closes the dialog and drops the move', (
        tester,
      ) async {
        final wallet = _Wallet();
        await pump(tester, wallet, os);

        if (by == 'Cancel') {
          await tester.tap(find.byKey(const Key('zcash_coin_move_cancel')));
        } else {
          unawaited(
            tester
                .state<NavigatorState>(find.byType(Navigator).first)
                .pushAndRemoveUntil(
                  MaterialPageRoute<void>(builder: (_) => const Text('Move')),
                  (_) => false,
                ),
          );
        }
        await tester.pumpAndSettle();
        expect(wallet.cancellation!.isCancelled, isTrue);
        expect(find.text('Preparing transaction'), findsNothing);
        expect(find.text('Move'), findsOneWidget);

        // A move the wallet had prepared before it saw the cancellation.
        wallet.answer.complete();
        await tester.pumpAndSettle();
        expect(find.byType(ConfirmTransactionView), findsNothing);
        expect(wallet.cancelled.single.txid, wallet.txData.txid);
      });
    }
  }
}

class _TestThemeService extends Fake implements ThemeService {
  _TestThemeService(this.theme);

  final StackTheme theme;

  @override
  StackTheme? getTheme({required String themeId}) => theme;
}

class _Wallets extends Fake implements Wallets {
  _Wallets(this.wallet);

  final Wallet wallet;

  @override
  Wallet getWallet(String walletId) => wallet;
}

class _Prefs extends ChangeNotifier implements Prefs {
  @override
  bool get externalCalls => false;

  @override
  String get currency => 'USD';

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Wallet extends Fake with LegacyZcashAccounts implements ZcashWallet {
  final cancelled = <TxData>[];
  final answer = Completer<void>();
  Set<String>? outpoints;
  ZcashPreparationCancellation? cancellation;

  final txData = TxData(
    raw: '00',
    txid: '77' * 32,
    vExtraData: Uint8List.fromList([1, 2, 3]),
    fee: _zatoshis(15000),
    recipients: [
      TxRecipient(
        address: 'u1own',
        amount: _zatoshis(235000),
        isChange: false,
        addressType: AddressType.zcashUnified,
      ),
    ],
  );

  @override
  String get walletId => 'zcash';

  @override
  Zcash get cryptoCurrency => _coin;

  @override
  final preparationProgress = ValueNotifier<String?>(null);

  @override
  Future<void> cancelSend({required TxData txData}) async =>
      cancelled.add(txData);

  @override
  Future<TxData> prepareCoinMoveToIronwood(
    Set<String> outpoints, {
    ZcashPreparationCancellation? cancellation,
  }) async {
    this.outpoints = outpoints;
    this.cancellation = cancellation;
    await answer.future;
    return txData;
  }
}
