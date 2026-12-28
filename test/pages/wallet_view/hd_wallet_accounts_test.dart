import 'package:coinlib_flutter/coinlib_flutter.dart' as coinlib;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/paymint/fee_object_model.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/utxo.dart';
import 'package:stackwallet/pages/coin_control/coin_control_view.dart';
import 'package:stackwallet/pages/coin_control/utxo_card.dart';
import 'package:stackwallet/pages/receive_view/receive_view.dart';
import 'package:stackwallet/pages/wallet_view/sub_widgets/wallet_accounts.dart';
import 'package:stackwallet/pages_desktop_specific/coin_control/desktop_coin_control_use_dialog.dart';
import 'package:stackwallet/pages_desktop_specific/coin_control/utxo_row.dart';
import 'package:stackwallet/pages_desktop_specific/my_stack_view/wallet_view/sub_widgets/desktop_receive.dart';
import 'package:stackwallet/providers/global/wallets_provider.dart';
import 'package:stackwallet/providers/wallet/send_fee_providers.dart';
import 'package:stackwallet/providers/wallet/wallet_accounts.dart';
import 'package:stackwallet/utilities/enums/fee_rate_type_enum.dart';
import 'package:stackwallet/wallets/isar/providers/wallet_info_provider.dart';
import 'package:stackwallet/wallets/models/account_activity.dart';
import 'package:stackwallet/wallets/models/tx_data.dart';
import 'package:stackwallet/wallets/wallet/wallet_mixin_interfaces/accounts_interface.dart';
import 'package:stackwallet/widgets/qr.dart';

import '../../wallets/hd_accounts_test.dart' as fixture;
import '../../wallets/support/xelis_test_fakes.dart';
import '../send_view/support/fake_wallets.dart';
import '../send_view/support/send_view_cases.dart';
import '../send_view/support/send_view_harness.dart';

class _Bitcoin extends fixture.TestBitcoin {
  @override
  Future<FeeObject> get fees async => testFees;
  TxData? prepared;
  @override
  Future<TxData> prepareSend({required TxData txData}) async {
    return prepared = await super.prepareSend(txData: txData);
  }
}

// Isar completes on the real event loop. Drive frames as well so the
// Future's continuations in the widget test clock can make progress.
Future<void> _waitForNative(
  WidgetTester tester,
  bool Function() ready,
  String operation,
) async {
  final timer = Stopwatch()..start();
  while (!ready()) {
    if (timer.elapsed >= const Duration(seconds: 20)) {
      fail('Timed out waiting for $operation');
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 20));
  }
}

void main() {
  setUpAll(() async {
    await setUpSendViews();
    await coinlib.loadCoinlib();
  });

  late _Bitcoin wallet;
  late String id;
  late WalletAccountRef primary;
  late WalletAccountRef second;
  setUp(() async {
    wallet = _Bitcoin()..prefs = HarnessPrefs();
    id = wallet.walletId;
    await fixture.setupDb(wallet);
    await wallet.init();
    primary = wallet.accountSession.accounts.single.ref;
    final firstAddress = (await wallet.getCurrentReceivingAddress())!;
    second = await wallet.createAccount('Savings');
    wallet.accountSession.select(second);
    final secondAddress = (await wallet.getCurrentReceivingAddress())!;
    await MainDB.instance.putUTXOs([
      fixture.funding(firstAddress, 'ab' * 32, 10000000),
      fixture.funding(secondAddress, 'cd' * 32, 20000000),
      fixture.funding(secondAddress, 'ef' * 32, 30000000),
      fixture.funding(secondAddress, 'fa' * 32, 40000000).copyWith(used: true),
    ]);
    await wallet.updateBalance();
  });

  test('max and fee quotes use the selected balance and input count', () async {
    final scope = ProviderContainer(
      overrides: [
        pWallets.overrideWithValue(ConfirmationWallets(wallet)),
        pWalletCoin(id).overrideWithValue(wallet.cryptoCurrency),
        pWalletBalance(id).overrideWithValue(wallet.info.cachedBalance),
      ],
    );
    addTearDown(scope.dispose);
    final fees = SendFeeRates(scope.read, walletId: id, isToken: false);
    for (final (ref, value, count) in [
      (second, 50000000, 2),
      (primary, 10000000, 1),
    ]) {
      wallet.accountSession.select(ref);
      final amount = scope.read(pAccountSendBalance(id)).spendable;
      expect(amount.raw.toInt(), value);
      final fee = await fees.estimate(
        scope.read,
        FeeRateType.average,
        amount: amount,
      );
      expect(fee, wallet.roughFeeEstimate(count, 1, testFees.medium));
    }
    wallet.accountSession.select(null);
    expect(scope.read(pAccountSendBalance(id)).spendable.raw, BigInt.zero);
    expect(scope.read(pAccountDisplayBalance(id)).total.raw.toInt(), 60000000);
  });

  for (final view in coinCases) {
    testWidgets('explains bounded HD recovery on $view', (tester) async {
      await pumpSendView(
        tester,
        wallet: wallet,
        desktop: view.desktop,
        view: WalletAccountSelector(wallet.walletId),
      );
      await tester.tap(find.text('Accounts'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Find a missing account'));
      await tester.pumpAndSettle();
      expect(find.textContaining('receiving and change'), findsOneWidget);
      expect(find.textContaining('0 to 499'), findsOneWidget);
      expect(find.textContaining('restore height'), findsNothing);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(wallet.accountSession.accounts.length, 2);
    });

    testWithoutAnimation(
      'HD send preview signs selected inputs and change on $view',
      (tester) async {
        await view.pump(
          tester,
          wallet: wallet,
          overrides: [pWalletChainHeight(id).overrideWithValue(500)],
        );
        expect(find.text('From Savings (#1)'), findsOneWidget);
        await tester.tap(find.textContaining('Transfer between accounts'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Account 0'));
        await tester.pumpAndSettle();
        await enterField(tester, view.cryptoAmountField, '0.01');
        await tester.tap(find.text(view.previewLabel));
        await tester.pump(const Duration(seconds: 3));
        await _waitForNative(
          tester,
          () => wallet.prepared != null,
          'signed payment preview',
        );
        final draft = wallet.prepared!;
        expect(draft.raw?.isNotEmpty, isTrue);
        expect(draft.usedUTXOs!.isNotEmpty, isTrue);
        expect(draft.accountSource, same(wallet.accountSession.source));
        expect(
          draft.usedUTXOs!.every(
            (e) =>
                e.address == wallet.accountSession.selected!.receivingAddress,
          ),
          isTrue,
        );
        final change = draft.recipients!.singleWhere((r) => r.isChange);
        final stored = await tester.runAsync(
          () => wallet.getCurrentChangeAddress(),
        );
        expect(change.address == stored?.value, isTrue);
        expect(
          draft.recipients!.singleWhere((r) => !r.isChange).address ==
              wallet.accountSession.lookup(primary).receivingAddress,
          isTrue,
        );
      },
    );

    testWidgets('filters coin control to the current HD account on $view', (
      tester,
    ) async {
      await pumpSendView(
        tester,
        wallet: wallet,
        desktop: view.desktop,
        overrides: [pWalletChainHeight(id).overrideWithValue(500)],
        view: view.desktop
            ? DesktopCoinControlUseDialog(walletId: id)
            : CoinControlView(walletId: id, type: CoinControlViewType.use),
      );
      final visible = view.desktop
          ? tester
                .widgetList<UtxoRow>(find.byType(UtxoRow))
                .map((r) => MainDB.instance.isar.utxos.getSync(r.data.utxoId)!)
          : tester
                .widgetList<UtxoCard>(find.byType(UtxoCard))
                .map((c) => c.utxo);
      expect(visible.length, 2);
      expect(visible.every((u) => u.accountRef == second), isTrue);
      wallet.accountSession.select(primary);
      await tester.pumpAndSettle();
      expect(find.textContaining('reopen coin control'), findsOneWidget);
    });

    testWidgets('HD receive QR follows the selected account on $view', (
      tester,
    ) async {
      wallet.accountSession.select(null);
      await pumpSendView(
        tester,
        wallet: wallet,
        desktop: view.desktop,
        view: view.desktop
            ? DesktopReceive(walletId: id)
            : ReceiveView(walletId: id),
      );
      expect(find.byType(QR), findsNothing);
      for (final ref in [second, primary]) {
        wallet.accountSession.select(ref);
        await tester.pump();
        await _waitForNative(
          tester,
          () => find.byType(QR).evaluate().isNotEmpty,
          'account receive QR',
        );
        final qr = tester.widget<QR>(find.byType(QR));
        expect(
          qr.data.contains(wallet.accountSession.selected!.receivingAddress),
          isTrue,
        );
      }
      wallet.accountSession.select(null);
      await tester.pumpAndSettle();
      expect(find.byType(QR), findsNothing);
    });
  }
}
