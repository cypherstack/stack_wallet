import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/models/exchange/response_objects/trade.dart';
import 'package:stackwallet/pages/cakepay/cakepay_send_from_view.dart';
import 'package:stackwallet/pages/exchange_view/choose_address_from_stack_view.dart';
import 'package:stackwallet/pages/exchange_view/send_from_view.dart';
import 'package:stackwallet/pages/shopinbit/shopinbit_send_from_view.dart';
import 'package:stackwallet/pages_desktop_specific/desktop_exchange/subwidgets/desktop_choose_address_from_stack.dart';
import 'package:stackwallet/wallets/wallet/wallet_mixin_interfaces/accounts_interface.dart';

import '../send_view/support/fake_wallets.dart';
import '../send_view/support/send_view_harness.dart';

class _Trade extends Fake implements Trade {}

class _Closed extends FakeMoneroWallet {
  _Closed() {
    accountSession.invalidate();
  }
  final lifecycle = <String>[];
  Completer<void>? opening;
  bool fail = false;
  @override
  bool get shouldAutoSync => false;
  @override
  Future<void> init({bool? isRestore, int? wordCount}) async {
    lifecycle.add('init');
  }

  @override
  Future<void> open() async {
    lifecycle.add('open');
    await opening?.future;
    if (fail) throw StateError('native details');
    accountSession.replace([
      for (final number in ['0', '1'])
        WalletAccount(
          ref: WalletAccountRef(walletId, number),
          label: 'Spare',
          receivingAddress: 'address$number',
          balance: testBalance('2', 12),
        ),
    ]);
  }

  @override
  Future<void> exit() async {
    lifecycle.add('exit');
    accountSession.invalidate();
  }
}

class _ViewOnlyInfo extends TestWalletInfo {
  _ViewOnlyInfo(super.walletId, super.coin);

  @override
  bool get isViewOnly => true;
}

class _ViewOnly extends _Closed {
  late final _info = _ViewOnlyInfo(walletId, cryptoCurrency);

  @override
  _ViewOnlyInfo get info => _info;
}

Widget _card(_Closed wallet) => SendFromCard(
  walletId: wallet.walletId,
  amount: testBalance('1', 12).total,
  address: 'fixture',
  trade: _Trade(),
);

void main() {
  setUpAll(setUpSendViews);
  for (final name in [
    'Exchange',
    'CakePay',
    'ShopInBit',
    'Payout',
    'Desktop payout',
  ]) {
    testWidgets(
      '$name opens only the requested wallet and can change accounts',
      (tester) async {
        final wallet = _Closed();
        final coin = wallet.cryptoCurrency;
        await pumpSendView(
          tester,
          wallet: wallet,
          desktop: name == 'Desktop payout',
          view: switch (name) {
            'CakePay' => CakePaySendFromView(
              coin: coin,
              address: 'fixture',
              orderId: 'test',
            ),
            'ShopInBit' => ShopInBitSendFromView(
              coin: coin,
              address: 'fixture',
              apiTicketId: 1,
            ),
            'Payout' => ChooseAddressFromStackView(coin: coin),
            'Desktop payout' => DesktopChooseAddressFromStack(coin: coin),
            _ => _card(wallet),
          },
        );

        expect(wallet.lifecycle, isEmpty);
        for (final number in ['1', '0']) {
          await tester.tap(find.text('Accounts'));
          await tester.pumpAndSettle();
          expect(wallet.lifecycle, ['init', 'open']);
          await tester.tap(find.text('Spare (#$number)'));
          await tester.pumpAndSettle();
          expect(wallet.accountSession.source?.ref.accountId, number);
          expect(
            find.text('${wallet.info.name} • Spare (#$number)'),
            findsOneWidget,
          );
        }
        await tester.pumpWidget(const SizedBox());
        await tester.pumpAndSettle();
        expect(wallet.lifecycle, ['init', 'open', 'exit']);
      },
    );
  }

  testWidgets('retry after a failed wallet open, without exposing details', (
    tester,
  ) async {
    final wallet = _Closed()..fail = true;
    await pumpSendView(
      tester,
      wallet: wallet,
      desktop: false,
      view: _card(wallet),
    );
    await tester.tap(find.text('Accounts'));
    await tester.pumpAndSettle();
    expect(find.text('Unable to open accounts. Try again.'), findsOneWidget);
    expect(find.textContaining('native details'), findsNothing);
    expect(wallet.lifecycle, ['init', 'open', 'exit']);
    wallet.fail = false;
    await tester.tap(find.text('Accounts'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Spare (#1)'));
    await tester.pumpAndSettle();
    expect(wallet.accountSession.source?.ref.accountId, '1');
    expect(wallet.lifecycle, ['init', 'open', 'exit', 'init', 'open']);
  });

  testWidgets('leaving while loading releases only the newly opened wallet', (
    tester,
  ) async {
    final opening = Completer<void>();
    final wallet = _Closed()..opening = opening;
    await pumpSendView(
      tester,
      wallet: wallet,
      desktop: false,
      view: _card(wallet),
    );
    await tester.tap(find.text('Accounts'));
    await tester.pump();
    expect(wallet.lifecycle, ['init', 'open']);
    expect(find.text('Loading accounts…'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    opening.complete();
    await tester.pumpAndSettle();
    expect(wallet.lifecycle, ['init', 'open', 'exit']);
  });

  testWidgets('a shared open wallet stays open on dismissal', (tester) async {
    final wallet = _Closed();
    await wallet.open();
    wallet.accountSession.select(wallet.accountSession.accounts.first.ref);
    await pumpSendView(
      tester,
      wallet: wallet,
      desktop: false,
      view: _card(wallet),
    );
    await tester.tap(find.text('Accounts'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Spare (#1)'));
    await tester.pumpAndSettle();
    expect(wallet.accountSession.source?.ref.accountId, '1');
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    expect(wallet.lifecycle, ['open']);
  });

  testWidgets('wallet without accounts retains its direct payment action', (
    tester,
  ) async {
    final wallet = FakeNamecoinWallet();
    await pumpSendView(
      tester,
      wallet: wallet,
      desktop: false,
      view: SendFromCard(
        walletId: wallet.walletId,
        amount: testBalance('1', 8).total,
        address: 'fixture',
        trade: _Trade(),
      ),
    );
    expect(find.text('Accounts'), findsNothing);
    expect(find.text(wallet.info.name), findsOneWidget);
  });
  testWidgets('an old frame cannot prepare a payment after an account switch', (
    tester,
  ) async {
    final wallet = _Closed();
    await wallet.open();
    final session = wallet.accountSession;
    session.select(session.accounts.first.ref);
    await pumpSendView(
      tester,
      wallet: wallet,
      desktop: false,
      view: _card(wallet),
    );
    session.select(session.accounts.last.ref);
    session.select(session.accounts.first.ref);
    await tester.tap(
      find.byKey(Key('walletsSheetItemButtonKey_${wallet.walletId}')),
    );
    await tester.pumpAndSettle();
    expect(wallet.prepared, isNull);
    expect(wallet.lifecycle, ['open']);
  });
  testWidgets('a view-only wallet never opens for payment', (tester) async {
    final wallet = _ViewOnly();
    await pumpSendView(
      tester,
      wallet: wallet,
      desktop: false,
      view: _card(wallet),
    );
    expect(find.text('${wallet.info.name} • View only'), findsOneWidget);
    expect(find.text('Accounts'), findsNothing);
    expect(
      find.byKey(Key('walletsSheetItemButtonKey_${wallet.walletId}')),
      findsNothing,
    );
    expect(wallet.lifecycle, isEmpty);
  });
}
