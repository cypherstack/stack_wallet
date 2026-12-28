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

Future<_TestWallet> _newWallet() async {
  final dir = await Directory.systemTemp.createTemp('stack-account-payment-');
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

  return walletUnderTest;
}

// Model wallet2's exclusion of frozen outputs from balances. Account
// registration, receiving addresses and the persistence layer are real.
class _Coins extends _Payments {
  final frozen = <String>{};
  final mutations = <String>[];
  bool failSave = false;
  bool duplicate = false;

  CsOutput _coin(int major, int value, {bool spent = false}) {
    final id = spent ? 'spent' : 'key$major';
    return CsOutput(
      accountIndex: major,
      addressIndex: 0,
      address: 'address$major',
      hash: spent ? 'past' : 'same-transaction',
      keyImage: id,
      value: BigInt.from(value),
      isFrozen: spent || frozen.contains(id),
      isUnlocked: true,
      height: 11,
      spentHeight: spent ? 41 : null,
      vout: major,
      spent: spent,
      coinbase: false,
    );
  }

  @override
  Future<List<CsOutput>> getOutputs(
    WrappedWallet wallet, {
    bool refresh = false,
    bool includeSpent = false,
  }) async => [
    _coin(0, 100),
    if (duplicate) _coin(0, 100),
    _coin(1, 25),
    _coin(1, 99, spent: true),
  ];

  @override
  Future<List<CsAccount>> getAccounts(WrappedWallet wallet) async => [
    for (final o in [_coin(0, 100), _coin(1, 25)])
      (
        index: o.accountIndex,
        addressCount: 1,
        label: '',
        balance: o.isFrozen ? BigInt.zero : o.value,
        unlockedBalance: o.isFrozen ? BigInt.zero : o.value,
      ),
  ];

  @override
  Future<void> freezeOutput(WrappedWallet wallet, String keyImage) async {
    frozen.add(keyImage);
    mutations.add('block $keyImage');
  }

  @override
  Future<void> thawOutput(WrappedWallet wallet, String keyImage) async {
    frozen.remove(keyImage);
    mutations.add('unblock $keyImage');
  }

  @override
  Future<void> save(WrappedWallet wallet) async {
    if (failSave) throw StateError('Save failed');
  }
}

void main() {
  test(
    'account input edits, stale drafts and failed submission cannot be retried',
    () async {
      final walletUnderTest = await _newWallet();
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

  test(
    'stale thaws are ignored and conflicting blocks veto spending',
    () async {
      final w = await _newWallet();
      await csMonero.createAccount(w.wallet!, '');
      await w.refreshAccounts();
      final api = _Coins();
      w.payments = api;
      final session = w.accountSession;
      session.select(w.accountRef(0));
      Future<UTXO> row(int vout) => w.mainDB
          .getUTXOs(w.walletId)
          .findAll()
          .then((rows) => rows.singleWhere((u) => u.vout == vout));
      TxData send({UTXO? input}) => TxData(
        accountSource: session.source,
        feeRateType: FeeRateType.average,
        utxos: input == null ? null : {StandardInput(input)},
        recipients: [
          TxRecipient(
            address: session.selected!.receivingAddress,
            amount: Amount(rawValue: BigInt.from(20), fractionDigits: 12),
            isChange: false,
            addressType: AddressType.cryptonote,
          ),
        ],
      );

      await w.updateBalance();
      final initial = await row(0);
      final sibling = await row(1);
      final draft = await w.prepareSend(txData: send());
      await expectLater(
        w.setOutputsFrozen([initial, sibling], frozen: true),
        throwsStateError,
      );
      await expectLater(
        w.setOutputsFrozen([initial.copyWith(otherData: '{}')], frozen: true),
        throwsStateError,
      );
      expect(api.mutations, isEmpty);

      await w.setOutputsFrozen([initial], frozen: true);
      expect(api.mutations, ['block key0']);
      expect(api.cancellations, 1);
      await expectLater(w.confirmSend(txData: draft), throwsStateError);
      expect((await row(0)).isBlocked, isTrue);
      expect((await row(1)).isBlocked, isFalse);
      expect(session.selected!.balance.total.raw, BigInt.from(100));
      expect(session.selected!.balance.spendable.raw, BigInt.zero);
      expect(session.selected!.balance.pendingSpendable.raw, BigInt.zero);
      expect(session.selected!.balance.blockedTotal.raw, BigInt.from(100));
      api.duplicate = true;
      await w.refreshAccounts();
      api.duplicate = false;
      expect(w.info.cachedBalance.total.raw, BigInt.from(125));
      expect(w.info.cachedBalance.spendable.raw, BigInt.from(25));
      expect(w.info.cachedBalance.blockedTotal.raw, BigInt.from(100));

      // An initial database snapshot reporting a historical thaw cannot undo
      // the native freeze after reopening.
      expect(initial.userUnfroze, isTrue);
      await w.mainDB.putUTXO(initial);
      await w.updateBalance();
      expect((await row(0)).isBlocked, isTrue);
      expect(api.mutations, ['block key0']);

      // A native rescan can instead drop the flags. Only the affected account
      // must be stopped, with or without a manual selection.
      api.frozen.clear();
      await w.updateBalance();
      expect(w.info.cachedBalance.total.raw, BigInt.from(125));
      expect(w.info.cachedBalance.spendable.raw, BigInt.from(25));
      expect(w.info.cachedBalance.blockedTotal.raw, BigInt.from(100));
      await expectLater(w.availableBalance, throwsStateError);
      expect((await row(0)).isBlocked, isTrue);
      await expectLater(w.prepareSend(txData: send()), throwsStateError);
      await expectLater(
        w.prepareSend(txData: send(input: initial)),
        throwsStateError,
      );
      session.select(w.accountRef(1));
      await w.checkFrozenInputs(session.source);
      await expectLater(
        w.setOutputsFrozen([await row(0)], frozen: false),
        throwsStateError,
      );
      session.select(w.accountRef(0));
      await w.setOutputsFrozen([await row(0)], frozen: false);
      final ready = await w.prepareSend(txData: send());
      await w.mainDB.putUTXO(initial.copyWith(isBlocked: true));
      await expectLater(w.confirmSend(txData: ready), throwsStateError);
      expect(api.submissions, 0);

      api.frozen.add('key0');
      api.failSave = true;
      await expectLater(
        w.setOutputsFrozen([await row(0)], frozen: false),
        throwsStateError,
      );
      expect((await row(0)).isBlocked, isTrue);
      await expectLater(w.prepareSend(txData: send()), throwsStateError);
      api.failSave = false;
      await w.setOutputsFrozen([await row(0)], frozen: false);
      expect((await row(0)).isBlocked, isFalse);
      expect(api.mutations, ['block key0', 'unblock key0']);
    },
    skip: !const bool.fromEnvironment('TEST_NATIVE_MONERO'),
  );
}
