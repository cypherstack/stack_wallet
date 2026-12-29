import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/models/exchange/response_objects/trade.dart';
import 'package:stackwallet/pages/exchange_view/send_from_view.dart';
import 'package:stackwallet/themes/coin_image_provider.dart';
import 'package:stackwallet/utilities/amount/amount.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/models/tx_data.dart';
import 'package:stackwallet/wallets/wallet/impl/zcash_wallet.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_send.dart';
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

import '../../wallets/support/zcash_test_coins.dart';
import '../send_view/support/fake_wallets.dart';
import '../send_view/support/send_view_harness.dart';

void main() {
  // Until #1565, an app config does not list Zcash.
  listZcashCoins();

  late String deposit;
  setUpAll(() async {
    await loadButtonFont();
    final seed = zcash.nativeMnemonicToSeed(
      'abandon abandon abandon abandon abandon abandon abandon abandon '
      'abandon abandon abandon about',
    );
    deposit = (await zcash.deriveAddress(
      seedHex: seed.seedHex,
      network: zcash.ZcashNetwork.mainnet,
    )).ua;
  });

  testWithoutAnimation('a trade paid from a Zcash wallet that was closed '
      'opens the wallet before the payment is prepared', (tester) async {
    final wallet = _ClosedZcashWallet();
    await pumpSendView(
      tester,
      wallet: wallet,
      desktop: false,
      view: SendFromCard(
        walletId: wallet.walletId,
        amount: Amount(rawValue: BigInt.from(40000), fractionDigits: 8),
        address: deposit,
        trade: _trade(deposit),
      ),
      overrides: [
        coinImageSecondaryProvider(wallet.cryptoCurrency)
            .overrideWithValue('dummy.svg'),
      ],
    );

    await tester.tap(
      find.byKey(Key('walletsSheetItemButtonKey_${wallet.walletId}')),
    );
    await tester.pump();
    await tester.pump();

    expect(wallet.calls, ['init', 'prepareSend']);
    expect(wallet.prepared!.recipients!.single.address, deposit);
    expect(find.text('Transaction failed'), findsNothing);

    await tester.tap(find.text('Cancel'));
    await tester.pump(const Duration(seconds: 3));
    expect(wallet.calls, ['init', 'prepareSend', 'cancelPreparation']);
    expect(find.text('Transaction failed'), findsNothing);
  });

  testWithoutAnimation(
    'a trade payment cancelled once it is prepared is released',
    (tester) async {
      final wallet = _ReadyWallet();
      await pumpSendView(
        tester,
        wallet: wallet,
        desktop: false,
        view: SendFromCard(
          walletId: wallet.walletId,
          amount: Amount(rawValue: BigInt.from(40000), fractionDigits: 8),
          address: deposit,
          trade: _trade(deposit),
        ),
        overrides: [
          coinImageSecondaryProvider(wallet.cryptoCurrency)
              .overrideWithValue('dummy.svg'),
        ],
      );

      await tester.tap(
        find.byKey(Key('walletsSheetItemButtonKey_${wallet.walletId}')),
      );
      await tester.pump();
      await tester.pump();

      expect(wallet.calls, ['init', 'prepareSend']);
      expect(wallet.prepared!.recipients!.single.address, deposit);
      expect(find.text('Transaction failed'), findsNothing);

      wallet._preparing.complete(wallet.prepared!);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text('Cancel'));
      await tester.pump(const Duration(seconds: 3));
      expect(wallet.discarded, same(wallet.prepared));
      expect(find.text('Transaction failed'), findsNothing);
    },
  );

  testWithoutAnimation('a trade that a Zcash wallet cannot pay says why in '
      'words, its amounts as the wallet shows them', (tester) async {
    final wallet = _ClosedZcashWallet()
      ..refusal = const ZcashTooManyNotesException(
        notes: 60,
        maximum: 50,
        sendableZatoshis: 120000000,
      );
    await pumpSendView(
      tester,
      wallet: wallet,
      desktop: false,
      view: SendFromCard(
        walletId: wallet.walletId,
        amount: Amount(rawValue: BigInt.from(40000), fractionDigits: 8),
        address: deposit,
        trade: _trade(deposit),
      ),
      overrides: [
        coinImageSecondaryProvider(wallet.cryptoCurrency)
            .overrideWithValue('dummy.svg'),
      ],
    );

    await tester.tap(
      find.byKey(Key('walletsSheetItemButtonKey_${wallet.walletId}')),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));

    expect(find.text('Transaction failed'), findsOneWidget);
    expect(
      find.textContaining('one transaction spends 50 at most'),
      findsOneWidget,
    );
    expect(find.textContaining('1.20000000 ZEC'), findsOneWidget);
    expect(find.textContaining('zatoshis'), findsNothing);
  });
}

Trade _trade(String deposit) => Trade(
  uuid: 'uuid',
  tradeId: 'trade-1',
  rateType: 'estimated',
  direction: 'direct',
  timestamp: DateTime.utc(2026, 12, 1),
  updatedAt: DateTime.utc(2026, 12, 1),
  payInCurrency: 'ZEC',
  payInAmount: '0.0004',
  payInAddress: deposit,
  payInNetwork: '',
  payInExtraId: '',
  payInTxid: '',
  payOutCurrency: 'BTC',
  payOutAmount: '0.00001',
  payOutAddress: 'payout-address',
  payOutNetwork: '',
  payOutExtraId: '',
  payOutTxid: '',
  refundAddress: 'refund-address',
  refundExtraId: '',
  status: 'Waiting',
  exchangeName: 'Exolix',
);

/// A Zcash wallet that leaving its view closed. It refuses a payment until
/// it is opened, as the wallet does.
class _ClosedZcashWallet extends FakeWallet<Zcash>
    with LegacyZcashAccounts
    implements ZcashWallet {
  _ClosedZcashWallet() : super(Zcash(CryptoCurrencyNetwork.main));

  @override
  bool isClosed = true;

  /// What the view asked of the wallet, in order.
  final calls = <String>[];

  final _preparing = Completer<TxData>();

  @override
  final preparationProgress = ValueNotifier<String?>(null);

  @override
  Future<void> init({bool? isRestore}) async {
    calls.add('init');
    isClosed = false;
  }

  /// What a payment is refused with, once the wallet is open.
  Object? refusal;

  @override
  Future<TxData> prepareSend({required TxData txData}) {
    if (isClosed) throw StateError('This Zcash wallet is closed');
    calls.add('prepareSend');
    if (refusal case final refusal?) return Future.error(refusal);
    prepared = txData;
    return _preparing.future;
  }

  @override
  void cancelPreparation() {
    calls.add('cancelPreparation');
    _preparing.completeError(StateError('The preparation was cancelled'));
  }
}

class _ReadyWallet extends _ClosedZcashWallet {
  TxData? discarded;

  @override
  void cancelPreparation() {
    if (!_preparing.isCompleted) super.cancelPreparation();
  }

  @override
  Future<void> checkPaysExactly(TxData prepared, Amount amount) async {
    expect(prepared.amount, amount);
  }

  @override
  Future<void> cancelSend({required TxData txData}) async {
    discarded = txData;
  }
}
