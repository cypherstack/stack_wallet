import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grin_native/grin_native.dart';
import 'package:isar_community/isar.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/address.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/v2/transaction_v2.dart';
import 'package:stackwallet/services/event_bus/events/global/tor_connection_status_changed_event.dart';
import 'package:stackwallet/utilities/amount/amount.dart';
import 'package:stackwallet/utilities/enums/slatepack_method.dart';
import 'package:stackwallet/wallets/models/tx_data.dart';
import 'package:stackwallet/wallets/wallet/impl/grin_wallet.dart';
import 'package:stackwallet/wallets/wallet/supporting/grin/grin_errors.dart';
import 'package:stackwallet/wallets/wallet/wallet_mixin_interfaces/slatepack_interface.dart';

import '../support/grin_fakes.dart';

void main() {
  useGrinCoinConfig();
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dataRoot;
  late Directory isarRoot;
  late Isar isar;
  late GrinHarness h;

  setUpAll(() async => dataRoot = await setUpGrinTests());
  tearDownAll(() => dataRoot.delete(recursive: true));
  setUp(() async {
    isarRoot = await Directory.systemTemp.createTemp('stack_grin_isar_');
    isar = await openTestIsar(isarRoot);
    h = await GrinHarness.create();
  });
  tearDown(() async {
    await h.dispose();
    await isar.close();
    await isarRoot.delete(recursive: true);
  });

  Amount grin(int nano) =>
      Amount(rawValue: BigInt.from(nano), fractionDigits: 9);

  TxData send(
    String address, {
    SlatepackMethod? method,
    bool clearnetAck = false,
    bool plaintextAck = false,
  }) => TxData(
    recipients: [
      TxRecipient(
        address: address,
        amount: grin(1000000000),
        isChange: false,
        addressType: AddressType.mimbleWimble,
      ),
    ],
    otherData: method == null ? null : slatepackMethodOtherData(method),
    grinClearnetAcknowledged: clearnetAck,
    grinPlaintextAcknowledged: plaintextAck,
  );

  Future<void> torOn() async {
    h.prefs.tor = true;
    h.tor.current = TorConnectionStatus.connected;
  }

  test('a slatepack send to a grin1 address is encrypted, asks for a proof '
      'and expires', () async {
    await h.wallet.init();
    final prepared = await h.wallet.prepareSend(
      txData: send('grin1friend', method: SlatepackMethod.slatepack),
    );
    expect(prepared.slatepackMethod, SlatepackMethod.slatepack);
    expect(prepared.fee, grin(23500000));
    final sent = await h.wallet.confirmSend(txData: prepared);
    final args = h.backend.api.initSends.single;
    expect(args.recipientAddress, 'grin1friend');
    expect(args.ttlBlocks, GrinWallet.slatepackTtlBlocks);
    expect(args.minimumConfirmations, 10);
    expect(sent.txid, 'slate-S1');
    expect(sent.slatepack, startsWith('BEGINSLATEPACK.'));
    expect(sent.toString(), isNot(contains('BEGINSLATEPACK')));
    expect(h.backend.api.httpSends, isEmpty);
  });

  test('a send that does not ask for a Slatepack is refused for a grin1 '
      'address', () async {
    // As an exchange's send does: nothing would hand the S1 to the payee.
    await h.wallet.init();
    await expectLater(
      h.wallet.prepareSend(txData: send('grin1friend')),
      throwsA(predicate((e) => e.toString().contains('Send screen'))),
    );
    await expectLater(
      h.wallet.confirmSend(txData: send('grin1friend')),
      throwsA(predicate((e) => e.toString().contains('Send screen'))),
    );
    expect(h.backend.api.initSends, isEmpty);
  });

  test('a plain slatepack send has no recipient address', () async {
    await h.wallet.init();
    final prepared = await h.wallet.prepareSend(
      txData: send('', method: SlatepackMethod.slatepack),
    );
    await h.wallet.confirmSend(txData: prepared);
    expect(h.backend.api.initSends.single.recipientAddress, isNull);
  });

  test('an onion or grin1 HTTP send without Tor is refused before anything '
      'happens', () async {
    await h.wallet.init();
    for (final target in ['http://abc.onion', 'grin1friend']) {
      await expectLater(
        h.wallet.confirmSend(
          txData: send(target, method: SlatepackMethod.http),
        ),
        throwsA(isA<GrinWalletException>()),
        reason: target,
      );
    }
    expect(h.backend.api.httpSends, isEmpty);
  });

  test(
    'a clearnet send with Tor off needs the IP disclosure accepted',
    () async {
      await h.wallet.init();
      await expectLater(
        h.wallet.confirmSend(txData: send('https://wallet.example')),
        throwsA(isA<GrinWalletException>()),
      );
      expect(h.backend.api.httpSends, isEmpty);

      await h.wallet.confirmSend(
        txData: send('https://wallet.example', clearnetAck: true),
      );
      final args = h.backend.api.httpSends.single;
      expect(args.post, isTrue);
      expect(args.ttlBlocks, GrinWallet.slatepackTtlBlocks);
    },
  );

  test('http:// needs the plaintext warning even over Tor', () async {
    await torOn();
    await h.wallet.init();
    await expectLater(
      h.wallet.confirmSend(txData: send('http://wallet.example')),
      throwsA(isA<GrinWalletException>()),
    );
    expect(h.backend.api.httpSends, isEmpty);
    await h.wallet.confirmSend(
      txData: send('http://wallet.example', plaintextAck: true),
    );
    expect(h.backend.api.httpSends, hasLength(1));
  });

  test(
    'Tor on but down refuses an HTTP send even with the kill switch off',
    () async {
      h.prefs.tor = true;
      h.prefs.killSwitch = false;
      h.tor.current = TorConnectionStatus.disconnected;
      await h.wallet.init();
      await expectLater(
        h.wallet.confirmSend(
          txData: send(
            'https://wallet.example',
            clearnetAck: true,
            plaintextAck: true,
          ),
        ),
        throwsA(isA<GrinWalletException>()),
      );
      expect(h.backend.api.httpSends, isEmpty);
    },
  );

  test('an onion send over Tor goes out', () async {
    await torOn();
    await h.wallet.init();
    await h.wallet.confirmSend(txData: send('http://abc.onion'));
    expect(
      h.backend.api.httpSends.single.recipientUrlOrAddress,
      'http://abc.onion',
    );
  });

  test('send all takes the fee out of the amount', () async {
    await h.wallet.init();
    h.backend.api.balance = balanceOf(spendable: 1000000000);
    final prepared = await h.wallet.prepareSend(
      txData: send(
        'grin1friend',
        method: SlatepackMethod.slatepack,
      ).copyWith(subtractFeeFromAmount: true),
    );
    expect(prepared.recipients!.single.amount, grin(1000000000 - 23500000));
    await h.wallet.confirmSend(txData: prepared);
    final args = h.backend.api.initSends.single;
    expect(args.amount, BigInt.from(1000000000));
    expect(args.amountIncludesFee, isTrue);
    expect(args.selectionStrategyIsAll, isTrue);
    expect(args.expectedFee, BigInt.from(23500000));
    expect(args.expectedAmount, BigInt.from(1000000000 - 23500000));
  });

  test('send all is quoted on what the library counts as spendable, which '
      'the cached balance can be behind', () async {
    await h.wallet.init();
    final api = h.backend.api;
    api.balance = balanceOf(spendable: 400000000);
    await h.wallet.updateBalance();
    // A deposit matured since.
    api.balance = balanceOf(spendable: 1000000000);
    final txData = send('grin1friend', method: SlatepackMethod.slatepack);
    final prepared = await h.wallet.prepareSend(
      txData: txData.copyWith(
        recipients: [
          txData.recipients!.single.copyWith(amount: grin(400000000)),
        ],
      ),
    );
    expect(prepared.recipients!.single.amount, grin(1000000000 - 23500000));
    expect(prepared.fee, grin(23500000));
    await h.wallet.confirmSend(txData: prepared);
    final args = api.initSends.single;
    expect(args.amount, BigInt.from(1000000000));
    expect(args.selectionStrategyIsAll, isTrue);
  });

  test('a send all quote that keeps leaving change is refused', () async {
    await h.wallet.init();
    final api = h.backend.api;
    var spendable = 1000000000;
    api.balance = balanceOf(spendable: spendable);
    // Each block between reading the balance and the estimate matures more.
    api.beforeEstimate = () =>
        api.balance = balanceOf(spendable: spendable += 100000000);
    await expectLater(
      h.wallet.prepareSend(
        txData: send(
          'grin1friend',
          method: SlatepackMethod.slatepack,
        ).copyWith(subtractFeeFromAmount: true),
      ),
      throwsA(
        isA<GrinWalletException>().having(
          (e) => e.message,
          'message',
          contains('spendable balance is changing'),
        ),
      ),
    );
    expect(api.calls.where((c) => c == 'estimateFee'), hasLength(3));
  });

  test('a send whose fee changed after review is refused before anything '
      'is locked or sent', () async {
    await torOn();
    await h.wallet.init();
    final api = h.backend.api;
    api.balance = balanceOf(spendable: 1000000000);
    GrinFeeEstimate feeOf(int fee) => GrinFeeEstimate(
      fee: BigInt.from(fee),
      amount: BigInt.zero,
      netAmount: BigInt.zero,
      total: BigInt.zero,
      inputsCount: 1,
      changeOutputs: 1,
    );
    for (final (target, method) in [
      ('grin1friend', SlatepackMethod.slatepack),
      ('http://abc.onion', SlatepackMethod.http),
    ]) {
      for (final all in [false, true]) {
        api.fee = feeOf(10000000);
        final prepared = await h.wallet.prepareSend(
          txData: send(
            target,
            method: method,
          ).copyWith(subtractFeeFromAmount: all),
        );
        // The wallet's outputs changed: the inputs selected now cost more.
        api.fee = feeOf(23500000);
        await expectLater(
          h.wallet.confirmSend(txData: prepared),
          throwsA(
            isA<GrinWalletException>().having(
              (e) => e.termsChanged,
              'termsChanged',
              isTrue,
            ),
          ),
          reason: '$target, send all: $all',
        );
      }
    }
    expect(api.initSends, isEmpty);
    expect(api.httpSends, isEmpty);
    final http = api.sendAttempts.whereType<GrinHttpSendArgs>().last;
    expect(http.post, isTrue);
    expect(http.amount, BigInt.from(1000000000));
    expect(http.expectedFee, BigInt.from(10000000));
    expect(http.expectedAmount, BigInt.from(1000000000 - 10000000));
  });

  test('a slatepack can only be encrypted to a grin1 address', () async {
    await h.wallet.init();
    await expectLater(
      h.wallet.prepareSend(
        txData: send('https://x.example', method: SlatepackMethod.slatepack),
      ),
      throwsA(isA<GrinWalletException>()),
    );
  });

  test('insufficient funds becomes InsufficientBalanceException', () async {
    await h.wallet.init();
    h.backend.api.estimateError = grinError(10);
    await expectLater(
      h.wallet.estimateFeeFor(grin(5), BigInt.one),
      throwsA(
        isA<Exception>().having(
          (e) => e.runtimeType.toString(),
          'type',
          'InsufficientBalanceException',
        ),
      ),
    );
    expect(await h.wallet.estimateFeeFor(grin(0), BigInt.one), grin(0));
  });

  test('a send that fails part way has its transaction in the history '
      'before the error is shown', () async {
    await torOn();
    await h.wallet.init();
    final api = h.backend.api;
    api.transactions = GrinTxList(
      refreshedFromNode: false,
      transactions: [
        entryOf(
          id: 3,
          slateId: 'slate-http',
          state: GrinSlateState.s3,
          debited: 2000000000,
          credited: 900000000,
          hasStoredTx: true,
        ),
      ],
    );
    api.sendError = grinError(
      9,
      details: {'slate_id': 'slate-http', 'finalized': true},
    );
    await expectLater(
      h.wallet.confirmSend(txData: send('http://abc.onion')),
      throwsA(isA<GrinWalletException>()),
    );
    expect(
      await isar.transactionV2s.filter().txidEqualTo('slate-http').findFirst(),
      isNotNull,
    );
    expect(api.transactionRefreshes.first, isFalse);
  });

  test('a confirmed send with no change gets the height of its kernel, '
      'looked up once', () async {
    await h.wallet.init();
    final api = h.backend.api;
    final sendAll = entryOf(
      id: 4,
      slateId: 'slate-all',
      state: GrinSlateState.s3,
      debited: 2000000000,
      confirmed: true,
      kernelExcess: '08bb',
    );
    api.transactions = GrinTxList(
      refreshedFromNode: true,
      transactions: [sendAll],
    );
    api.kernelError = grinError(9);
    await h.wallet.updateTransactions();
    Future<int?> height() async =>
        (await isar.transactionV2s
                .filter()
                .txidEqualTo('slate-all')
                .findFirst())!
            .height;
    expect(await height(), isNull, reason: 'not the chain height');

    api.kernelError = null;
    api.kernelHeights['08bb'] = 3900123;
    await h.wallet.updateTransactions();
    expect(await height(), 3900123);
    expect(api.kernelLookups.last, (excess: '08bb', minHeight: 1));

    await h.wallet.updateTransactions();
    expect(api.kernelLookups, hasLength(2), reason: 'the height is stored');
    expect(await height(), 3900123);
  });
}
