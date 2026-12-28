import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/address.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/utxo.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/v2/transaction_v2.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/wallet/impl/monero_wallet.dart';
import 'package:stackwallet/wl_gen/interfaces/cs_monero_interface.dart';

import 'package:stackwallet/models/isar/models/blockchain_data/transaction.dart'
    show TransactionSchema;
import 'package:stackwallet/models/input.dart';
import 'package:stackwallet/utilities/amount/amount.dart';
import 'package:stackwallet/utilities/enums/fee_rate_type_enum.dart';
import 'package:stackwallet/wallets/models/tx_data.dart';
import 'package:stackwallet/wl_gen/interfaces/cs_salvium_interface.dart'
    show WrappedWallet;

import '../support/isar_test_utils.dart';

// Real native address and database. Only the payment boundary is synthetic.
// A forged preview must fail before it reaches commitTx.
class _Payments implements CsAccountApi {
  int submissions = 0;
  int cancellations = 0;

  @override
  int getTxPriorityMedium() => 2;
  @override
  Future<bool> isSynced(WrappedWallet wallet) async => true;
  @override
  BigInt getUnlockedBalance(WrappedWallet wallet, {int accountIndex = 0}) =>
      BigInt.from(100);
  @override
  Future<CsPendingTransaction> createTx(
    WrappedWallet wallet, {
    required CsRecipient output,
    required int priority,
    required bool sweep,
    List<StandardInput>? preferredInputs,
    required int accountIndex,
    required int minConfirms,
    required int currentHeight,
  }) async => CsPendingTransaction(Object(), output.amount, BigInt.one, [
    'first',
    'second',
  ], accountIndex: accountIndex);
  @override
  Future<void> commitTx(WrappedWallet wallet, CsPendingTransaction tx) async {
    submissions++;
    throw const SocketException('Offline');
  }

  @override
  Future<void> discardTx(WrappedWallet wallet, CsPendingTransaction tx) async {
    cancellations++;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TestWallet extends MoneroWallet {
  _TestWallet(this.walletId) : super(CryptoCurrencyNetwork.stage);
  @override
  final String walletId;
  CsAccountApi? payments;
  @override
  CsAccountApi get accountApi => payments ?? super.accountApi;
  @override
  Future<int> get chainHeight async => 42;
}

void main() {
  test(
    'account input edits, stale drafts and failed submission cannot be retried',
    () async {
      final dir = await Directory.systemTemp.createTemp(
        'stack-account-payment-',
      );
      addTearDown(() => dir.delete(recursive: true));
      await initializeTestIsar();
      final db = await Isar.open([
        WalletInfoSchema,
        AddressSchema,
        TransactionSchema,
        UTXOSchema,
        TransactionV2Schema,
      ], directory: dir.path);
      addTearDown(() => db.close());
      await MainDB.instance.initMainDB(mock: db);
      final walletUnderTest = _TestWallet('original')..mainDB = MainDB.instance;
      await db.writeTxn(
        () => db.walletInfo.put(
          WalletInfo.createNew(
            coin: walletUnderTest.cryptoCurrency,
            name: 'original',
            walletIdOverride: walletUnderTest.walletId,
          ),
        ),
      );
      final wallet = await walletUnderTest.getCreatedWallet(
        path: p.join(dir.path, 'source'),
        password: 'ephemeral',
        wordCount: 16,
        seedOffset: '',
      );
      walletUnderTest.wallet = wallet;
      addTearDown(() => csMonero.close(wallet));

      await walletUnderTest.refreshAccounts();
      final api = _Payments();
      walletUnderTest.payments = api;
      final source = walletUnderTest.accountSession.source;
      final payment = TxData(
        accountSource: source,
        feeRateType: FeeRateType.average,
        recipients: [
          TxRecipient(
            address: walletUnderTest.accountSession.selected!.receivingAddress,
            amount: Amount(rawValue: BigInt.from(20), fractionDigits: 12),
            isChange: false,
            addressType: AddressType.cryptonote,
          ),
        ],
      );
      final ready = await walletUnderTest.prepareSend(txData: payment);
      expect(ready.txid, isNull);
      expect(ready.txids, ['first', 'second']);
      expect(ready.txids.clear, throwsUnsupportedError);
      for (final edited in [
        ready.copyWith(utxos: <BaseInput>{}),
        ready.copyWith(openAlias: 'changed.invalid'),
        ready.copyWith(feeRateType: FeeRateType.fast),
        ready.copyWith(memo: 'edited'),
        ready.copyWith(txids: ['replacement']),
        ready.copyWith(fee: Amount(rawValue: BigInt.two, fractionDigits: 12)),
        ready.copyWith(
          recipients: [ready.recipients!.first.copyWith(isChange: true)],
        ),
      ]) {
        await expectLater(
          walletUnderTest.confirmSend(txData: edited),
          throwsStateError,
        );
      }
      expect(api.submissions, 0);
      walletUnderTest.accountSession.select(null);
      walletUnderTest.accountSession.select(source!.ref);
      await expectLater(
        walletUnderTest.confirmSend(txData: ready),
        throwsStateError,
      );
      expect(api.cancellations, 1);
      final next = await walletUnderTest.prepareSend(
        txData: payment.copyWith(
          accountSource: walletUnderTest.accountSession.source,
        ),
      );
      await expectLater(
        walletUnderTest.confirmSend(
          txData: next.copyWith(note: 'private note'),
        ),
        throwsA(isA<SocketException>()),
      );
      await expectLater(
        walletUnderTest.confirmSend(txData: next),
        throwsStateError,
      );
      expect(api.submissions, 1);
    },
    skip: !const bool.fromEnvironment('TEST_NATIVE_MONERO'),
  );
}
