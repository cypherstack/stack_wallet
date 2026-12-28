import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/address.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';
import 'package:stackwallet/wallets/wallet/wallet_mixin_interfaces/hd_accounts_interface.dart';
import 'package:stackwallet/pages/receive_view/receive_view.dart';
import 'package:stackwallet/pages/wallet_view/sub_widgets/account_address_reuse_tile.dart';
import 'package:stackwallet/pages/wallet_view/sub_widgets/wallet_accounts.dart';
import 'package:stackwallet/pages_desktop_specific/my_stack_view/wallet_view/sub_widgets/desktop_receive.dart';
import 'package:stackwallet/widgets/desktop/primary_button.dart';
import 'package:stackwallet/widgets/qr.dart';
import 'package:stackwallet/providers/global/locale_provider.dart';
import 'package:stackwallet/services/locale_service.dart';
import 'package:stackwallet/providers/global/wallets_provider.dart';
import 'package:stackwallet/providers/wallet/send_fee_providers.dart';
import 'package:stackwallet/providers/wallet/wallet_accounts.dart';
import 'package:stackwallet/utilities/enums/fee_rate_type_enum.dart';
import 'package:stackwallet/wallets/isar/providers/wallet_info_provider.dart';
import 'package:stackwallet/wallets/wallet/wallet_mixin_interfaces/accounts_interface.dart';

import '../../wallets/support/xelis_test_fakes.dart';
import '../send_view/support/fake_wallets.dart';
import '../send_view/support/send_view_cases.dart';
import '../send_view/support/send_view_harness.dart';

class _Wallet extends FakeMoneroWallet {
  _Wallet() {
    accountSession.replace([account('0'), account('1')]);
  }

  bool allowSpending = true;
  bool legacy = false;
  @override
  bool get isViewOnly => !allowSpending;

  @override
  Set<AccountOperation> get accountOperations {
    if (legacy) return const {};
    return super.accountOperations
      ..removeWhere((op) => op == AccountOperation.spend && !allowSpending);
  }

  WalletAccount account(String id, [String label = 'Savings']) => WalletAccount(
    ref: WalletAccountRef(walletId, id),
    label: label,
    balance: testBalance('2', 12),
    receivingAddress: 'address$id',
  );

  @override
  Future<WalletAccountRef> createAccount(String label) async {
    final created = account('2', label);
    accountSession.replace([...accountSession.accounts, created]);
    return created.ref;
  }
}

class _TypedWallet extends _Wallet implements HDAccountsInterface {
  String suffix = '';

  @override
  bool get isPrimarySource => accountSession.selected?.ref.accountId == '0';

  @override
  Future<Address> typedReceivingAddress(
    WalletAccountRef ref,
    AddressType type,
  ) async => Address(
    walletId: ref.walletId,
    type: type,
    value: '${ref.accountId}/${type.name}$suffix',
    subType: AddressSubType.receiving,
    derivationIndex: 0,
    derivationPath: null,
    publicKey: [],
  );
}

void main() {
  setUpAll(setUpSendViews);

  test('a legacy backend opts out only with at most one account', () {
    final wallet = _Wallet()..legacy = true;
    final id = wallet.walletId;
    final scope = ProviderContainer(
      overrides: [
        pWallets.overrideWithValue(ConfirmationWallets(wallet)),
        pWalletCoin(id).overrideWithValue(wallet.cryptoCurrency),
        pWalletBalance(id).overrideWithValue(testBalance('4', 12)),
        pWalletReceivingAddress(id).overrideWithValue('wallet-default'),
      ],
    );
    addTearDown(scope.dispose);
    final session = wallet.accountSession;
    session.replace([wallet.account('0')]);
    expect(scope.read(pWalletAccounts(id)), isNull);
    expect(scope.read(pAccountReceivingAddress(id)), 'wallet-default');
    expect(
      scope.read(pAccountSendBalance(id)).total,
      testBalance('4', 12).total,
    );
    session.replace([wallet.account('0'), wallet.account('1')]);
    expect(scope.read(pWalletAccounts(id)), isNotNull);
    expect(scope.read(pAccountReceivingAddress(id)), isEmpty);
    expect(scope.read(pAccountSendBalance(id)).spendable.raw, BigInt.zero);
    wallet.legacy = false;
    session.select(session.accounts.last.ref);
    expect(scope.read(pAccountReceivingAddress(id)), 'address1');
  });

  test(
    'overview cannot spend or receive, selection never changes portfolio',
    () {
      final wallet = _Wallet();
      final id = wallet.walletId;
      final scope = ProviderContainer(
        overrides: [
          pWallets.overrideWithValue(ConfirmationWallets(wallet)),
          pWalletCoin(id).overrideWithValue(wallet.cryptoCurrency),
          pWalletBalance(id).overrideWithValue(testBalance('4', 12)),
          pWalletReceivingAddress(id).overrideWithValue('wallet-default'),
        ],
      );
      addTearDown(scope.dispose);
      final session = wallet.accountSession;
      expect(scope.read(pAccountReceivingAddress(id)), isEmpty);
      expect(scope.read(pAccountSendBalance(id)).spendable.raw, BigInt.zero);
      session.select(session.accounts.last.ref);
      expect(scope.read(pAccountReceivingAddress(id)), 'address1');
      expect(
        scope.read(pAccountDisplayBalance(id)).total,
        testBalance('2', 12).total,
      );
      expect(scope.read(pWalletBalance(id)).total, testBalance('4', 12).total);
      wallet.allowSpending = false;
      session.replace(session.accounts);
      expect(scope.read(pAccountSendBalance(id)).spendable.raw, BigInt.zero);
      expect(scope.read(pAccountReceivingAddress(id)), 'address1');
      expect(scope.read(pAccountDisplayBalance(id)).spendable.raw, BigInt.zero);
      session.invalidate();
      expect(scope.read(pAccountReceivingAddress(id)), isEmpty);
    },
  );

  test(
    'HD address types and primary-only features follow the selected account',
    () async {
      final wallet = _TypedWallet();
      final id = wallet.walletId;
      final scope = ProviderContainer(
        overrides: [pWallets.overrideWithValue(ConfirmationWallets(wallet))],
      );
      addTearDown(scope.dispose);
      final accounts = wallet.accountSession;
      expect(scope.read(pAccountAllowsWalletFeatures(id)), isFalse);
      accounts.select(accounts.accounts.first.ref);
      expect(scope.read(pAccountAllowsWalletFeatures(id)), isTrue);
      final first = (source: accounts.source!, type: AddressType.p2pkh);
      expect(await scope.read(pTypedAccountAddress(first).future), '0/p2pkh');
      accounts.select(accounts.accounts.last.ref);
      final second = (source: accounts.source!, type: AddressType.p2wpkh);
      expect(scope.read(pAccountAllowsWalletFeatures(id)), isFalse);
      expect(await scope.read(pTypedAccountAddress(second).future), '1/p2wpkh');
      await expectLater(
        scope.read(pTypedAccountAddress(first).future),
        throwsStateError,
      );
    },
  );

  test('fee request is rejected after switching away and back', () async {
    final wallet = _Wallet();
    final id = wallet.walletId;
    final session = wallet.accountSession;
    final scope = ProviderContainer(
      overrides: [
        pWallets.overrideWithValue(ConfirmationWallets(wallet)),
        pWalletCoin(id).overrideWithValue(wallet.cryptoCurrency),
      ],
    );
    addTearDown(scope.dispose);
    session.select(session.accounts.last.ref);
    final fees = SendFeeRates(scope.read, walletId: id, isToken: false);
    final hold = wallet.holdFeeRateFetches = Completer<void>();
    final stale = fees.estimate(scope.read, FeeRateType.average);
    session.select(session.accounts.first.ref);
    session.select(session.accounts.last.ref);
    hold.complete();
    await expectLater(stale, throwsStateError);
    expect(wallet.feeEstimates, 0);
    await fees.estimate(scope.read, FeeRateType.average);
    session.select(session.accounts.first.ref);
    await fees.estimate(scope.read, FeeRateType.average);
    expect(wallet.feeEstimates, 2);
  });

  for (final view in coinCases) {
    final export = find.text(view.desktop ? 'Save' : 'Share');
    Future<void> generate(WidgetTester tester, Wallet wallet) async {
      final id = wallet.walletId;
      await pumpSendView(
        tester,
        wallet: wallet,
        desktop: view.desktop,
        overrides: [pWalletReceivingAddress(id).overrideWithValue('legacy')],
        view: view.desktop
            ? DesktopReceive(walletId: id)
            : ReceiveView(walletId: id),
      );
      final link = find.text(
        view.desktop ? 'Create new QR code' : 'Advanced options',
        findRichText: true,
      );
      await tester.ensureVisible(link);
      await tester.tap(link);
      await tester.pumpAndSettle();
      final button = find.widgetWithText(PrimaryButton, 'Generate QR code');
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(export, findsOneWidget);
    }

    testWidgets('payment link cannot outlive an account switch on $view', (
      tester,
    ) async {
      final wallet = _Wallet();
      final session = wallet.accountSession;
      session.select(session.accounts.last.ref);
      await generate(tester, wallet);
      bool showsOldRequest() => tester
          .widgetList<QR>(find.byType(QR))
          .any((qr) => qr.data.contains('address1'));
      expect(showsOldRequest(), isTrue);
      session.select(session.accounts.first.ref);
      await tester.pumpAndSettle();
      expect(showsOldRequest(), isFalse);
      expect(export, findsNothing);
    });

    testWidgets('payment link expires on HD address rotation on $view', (
      tester,
    ) async {
      final wallet = _TypedWallet();
      final session = wallet.accountSession;
      session.select(session.accounts.last.ref);
      final source = session.source;
      await generate(tester, wallet);
      wallet.suffix = '-new';
      session.replace(session.accounts);
      await tester.pumpAndSettle();
      expect(session.source, same(source));
      expect(export, findsNothing);
    });

    testWidgets(
      'payment link fails closed when accounts become available on $view',
      (tester) async {
        final wallet = _Wallet()..legacy = true;
        wallet.accountSession.replace([wallet.account('0')]);
        await generate(tester, wallet);
        wallet.accountSession.replace([
          wallet.account('0'),
          wallet.account('1'),
        ]);
        await tester.pumpAndSettle();
        expect(export, findsNothing);
      },
    );

    testWidgets('legacy wallets can still generate a payment link on $view', (
      tester,
    ) async {
      final wallet = FakeEthereumWallet();
      await generate(tester, wallet);
      expect(
        tester
            .widgetList<QR>(find.byType(QR))
            .any((qr) => qr.data.contains('legacy')),
        isTrue,
      );
    });

    testWidgets('receive never uses the aggregate address on $view', (
      tester,
    ) async {
      final wallet = _Wallet();
      final id = wallet.walletId;
      final session = wallet.accountSession;
      await pumpSendView(
        tester,
        wallet: wallet,
        desktop: view.desktop,
        overrides: [pWalletReceivingAddress(id).overrideWithValue('aggregate')],
        view: view.desktop
            ? DesktopReceive(walletId: id)
            : ReceiveView(walletId: id),
      );
      expect(find.byType(QR), findsNothing);
      session.select(session.accounts.last.ref);
      await tester.pumpAndSettle();
      expect(tester.widget<QR>(find.byType(QR)).data, 'monero:address1');
      session.select(session.accounts.first.ref);
      await tester.pumpAndSettle();
      expect(tester.widget<QR>(find.byType(QR)).data, 'monero:address0');
      session.select(null);
      await tester.pumpAndSettle();
      expect(find.byType(QR), findsNothing);
    });

    testWidgets('reuse requires the same account after approval on $view', (
      tester,
    ) async {
      final wallet = _Wallet();
      final session = wallet.accountSession;
      await pumpSendView(
        tester,
        wallet: wallet,
        desktop: view.desktop,
        view: AccountAddressReuseTile(wallet.walletId),
      );
      final tile = find.byType(SwitchListTile);
      expect(tester.widget<SwitchListTile>(tile).onChanged, isNull);
      session.select(session.accounts.last.ref);
      await tester.pumpAndSettle();
      await tester.tap(tile);
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Enable reuse for Savings (#1)?'),
        findsOneWidget,
      );
      session.select(session.accounts.first.ref);
      session.select(session.accounts.last.ref);
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();
      expect(tester.widget<SwitchListTile>(tile).value, isFalse);
      expect(tester.takeException(), isNull);
    });

    testWidgets('account labels and localized totals at large text on $view', (
      tester,
    ) async {
      final wallet = _Wallet();
      final locale = LocaleService()..useDecimalSeparator(',');
      tester.platformDispatcher.textScaleFactorTestValue = 1.8;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await pumpSendView(
        tester,
        wallet: wallet,
        desktop: view.desktop,
        overrides: [
          localeServiceChangeNotifierProvider.overrideWithValue(locale),
        ],
        view: WalletAccountSelector(wallet.walletId),
        balance: testBalance('4.25', 12),
      );
      if (!view.desktop) tester.view.physicalSize = const Size(340, 680);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Accounts'));
      await tester.pumpAndSettle();
      final aggregate = find.textContaining('4,25');
      final list = find.descendant(
        of: find.byType(Dialog),
        matching: find.byType(Scrollable),
      );
      await tester.scrollUntilVisible(aggregate, 150, scrollable: list);
      await tester.pumpAndSettle();
      expect(aggregate, findsOneWidget);
      final second = find.text('Savings (#1)');
      await tester.scrollUntilVisible(second, 150, scrollable: list);
      await tester.pumpAndSettle();
      expect(find.bySemanticsLabel(RegExp(r'Savings \(#1\)')), findsWidgets);
      await tester.tap(second);
      await tester.pumpAndSettle();
      expect(wallet.accountSession.selected?.ref.accountId, '1');
    });

    testWidgets('selects duplicate labels and creates an account on $view', (
      tester,
    ) async {
      final wallet = _Wallet();
      await pumpSendView(
        tester,
        wallet: wallet,
        desktop: view.desktop,
        view: WalletAccountSelector(wallet.walletId),
        balance: testBalance('4', 12),
      );
      if (!view.desktop) tester.view.physicalSize = const Size(340, 640);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Accounts'));
      await tester.pumpAndSettle();
      expect(find.text('Savings (#0)'), findsOneWidget);
      await tester.tap(find.text('Savings (#1)'));
      await tester.pumpAndSettle();
      expect(wallet.accountSession.selected?.ref.accountId, '1');
      await tester.tap(find.text('Accounts'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Create account'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextFormField), 'Daily');
      await tester.pump();
      await tester.tap(find.text('Create'));
      await tester.pumpAndSettle();
      expect(wallet.accountSession.selected?.ref.accountId, '2');
      expect(find.text('Daily (#2)'), findsWidgets);
    });

    testWithoutAnimation(
      'blocks stale drafts and pins transfer source on $view',
      (tester) async {
        final wallet = _Wallet();
        final session = wallet.accountSession;
        await view.pump(tester, wallet: wallet, balance: testBalance('4', 12));
        expect(find.byType(AccountRequired), findsOneWidget);
        session.select(session.accounts.last.ref);
        await tester.pumpAndSettle();
        expect(find.text('From Savings (#1)'), findsOneWidget);
        await tester.tap(find.textContaining('Transfer between accounts'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Savings (#0)'));
        await settle(tester);
        expect(
          tester
              .widget<TextField>(find.byKey(view.addressField))
              .controller!
              .text,
          'address0',
        );
        await enterField(tester, view.cryptoAmountField, '1');
        await settle(tester);
        await view.preview(tester);
        expect(wallet.prepared?.accountSource, same(session.source));
        expect(wallet.prepared?.recipients?.single.address, 'address0');
        session.select(session.accounts.first.ref);
        await tester.pumpAndSettle();
        expect(find.byType(AccountRequired), findsWidgets);
      },
    );
  }
}
