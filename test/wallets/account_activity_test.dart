import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/transaction.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/v2/transaction_v2.dart';
import 'package:stackwallet/wallets/models/account_activity.dart';
import 'package:stackwallet/wallets/models/cryptonote_history.dart';
import 'package:stackwallet/wallets/wallet/intermediate/cryptonote_accounts.dart';
import 'package:stackwallet/wallets/wallet/wallet_mixin_interfaces/accounts_interface.dart';
import 'package:stackwallet/wl_gen/interfaces/cs_monero_interface.dart';

const source = WalletAccountRef('wallet', '1');
const destination = WalletAccountRef('wallet', '2');
const unit = 1000000000000;
const fee = 100000000;

CsTransaction row(
  int account,
  int minor,
  int amount, {
  bool spend = false,
  bool pending = false,
}) => CsTransaction(
  displayLabel: '',
  description: '',
  fee: BigInt.from(fee),
  confirmations: pending ? 0 : 10,
  blockHeight: pending ? 0 : 1000,
  accountIndex: account,
  addressIndexes: {minor},
  paymentId: '',
  amount: BigInt.from(amount),
  isSpend: spend,
  hash: 'one-hash',
  key: '',
  timeStamp: DateTime.utc(2026),
  minConfirms: 10,
  isPoolPending: pending,
);

TransactionV2 combine(List<CsTransaction> rows, {TransactionV2? old}) =>
    cryptonoteTransaction(
      walletId: 'wallet',
      fractionDigits: 12,
      rows: rows,
      outputs: const [],
      previous: old,
    );

void main() {
  test('two owned credits share one debit and one fee', () {
    final tx = combine([
      row(2, 1, unit),
      row(1, 1, 2 * unit, spend: true),
      row(2, 3, unit),
    ]);
    final sent = tx.activityFor(source)!;
    final received = tx.activityFor(destination)!;
    expect(sent.net, BigInt.from(-2000100000000));
    expect(received.net, BigInt.from(2 * unit));
    expect(sent.net + received.net, BigInt.from(-fee));
    expect(tx.getFee(fractionDigits: 12).raw, BigInt.from(fee));
    expect(
      tx.getAmountSentFromThisWallet(fractionDigits: 12, subtractFee: true).raw,
      BigInt.zero,
    );
    expect(tx.forAccount(source)!.type, TransactionType.outgoing);
    final incoming = tx.forAccount(destination)!;
    expect(incoming.type, TransactionType.incoming);
    expect(incoming.getFee(fractionDigits: 12).raw, BigInt.zero);
    expect(
      incoming.getAmountReceivedInThisWallet(fractionDigits: 12).raw,
      BigInt.from(2 * unit),
    );
    expect(tx.forAccount(const WalletAccountRef('other', '1')), isNull);
  });

  test('mixed payments and confirmed legacy hashes reconcile idempotently', () {
    final rows = [row(1, 1, 3 * unit, spend: true), row(2, 1, unit)];
    final old = combine([row(2, 1, unit)]).copyWith(
      otherData: jsonEncode({
        TxV2OdKeys.memo: 'keep',
        TxV2OdKeys.moneroAccountIndex: 2,
      }),
    );
    expect(old.forAccount(source), isNull);
    final tx = combine(rows, old: old);
    expect(
      tx.getAmountSentFromThisWallet(fractionDigits: 12, subtractFee: true).raw,
      BigInt.from(2 * unit),
    );
    expect(tx.memo, 'keep');
    expect(combine(rows, old: tx).otherData, tx.otherData);
    final later = combine([row(2, 1, unit, pending: true)], old: tx);
    expect(later.height, 0);
    expect(later.activityFor(source), isNull);
    expect(combine(rows, old: later).otherData, tx.otherData);
  });

  test(
    'recovery metadata excludes wallet identity and rejects invalid cursors',
    () {
      const metadata = AccountMetadata('Empty', 3, true, {2: 'Invoices'});
      final backup = jsonDecode(jsonEncode([metadata]));
      expect(AccountMetadata.read(backup).single.toJson(), metadata.toJson());
      expect(AccountMetadata.read(null), isEmpty);
      for (final invalid in [
        [
          {...metadata.toJson(), 'last': -1},
        ],
        [
          {...metadata.toJson(), 'last': 100000000},
        ],
        [
          {
            ...metadata.toJson(),
            'labels': {'4': 'unknown'},
          },
        ],
        List.filled(257, metadata.toJson()),
      ]) {
        expect(() => AccountMetadata.read(invalid), throwsFormatException);
      }
    },
  );
}
