import 'dart:convert';

import '../../models/isar/models/blockchain_data/transaction.dart';
import '../../models/isar/models/blockchain_data/v2/output_v2.dart';
import '../../models/isar/models/blockchain_data/v2/transaction_v2.dart';
import '../../utilities/amount/amount.dart';
import '../../wl_gen/interfaces/cs_monero_interface.dart';
import 'account_activity.dart';

/// wallet2 reports outgoing amounts excluding the network fee and change.
/// Payments to another account appear again as incoming rows under the same
/// hash. Incoming rows can repeat the sender's fee. Charge it only once.
TransactionV2 cryptonoteTransaction({
  required String walletId,
  required int fractionDigits,
  required List<CsTransaction> rows,
  required List<CsOutput> outputs,
  TransactionV2? previous,
}) {
  final spend = rows.where((row) => row.isSpend).singleOrNull;
  if (spend == null && rows.any((r) => r.isSpend)) {
    throw StateError('Ambiguous source on a single transaction');
  }
  final main = spend ?? rows.first;
  final effects = <String, AccountActivity>{};
  var credit = BigInt.zero;
  final debit = spend?.amount ?? BigInt.zero;
  final fee = spend?.fee ?? BigInt.zero;
  for (final row in rows) {
    if (row.hash != main.hash) {
      throw ArgumentError('Different transaction hashes');
    }
    final id = row.accountIndex.toString();
    final old = effects[id];
    final incoming = row.isSpend ? BigInt.zero : row.amount;
    credit += incoming;
    effects[id] = AccountActivity(
      credit: (old?.credit ?? BigInt.zero) + incoming,
      debit: row.isSpend ? debit : old?.debit ?? BigInt.zero,
      fee: row.isSpend ? fee : old?.fee ?? BigInt.zero,
    );
  }
  String amount(BigInt value) =>
      Amount(rawValue: value, fractionDigits: fractionDigits).toJsonString();
  final owned = outputs.map((output) => output.address).toSet();
  final metadata = previous?.otherData;
  return TransactionV2(
    walletId: walletId,
    blockHash: null,
    hash: main.hash,
    txid: main.hash,
    timestamp: main.timeStamp.millisecondsSinceEpoch ~/ 1000,
    height: main.isPoolPending ? 0 : main.blockHeight,
    inputs: const [],
    outputs: [
      for (final output in outputs)
        OutputV2.isarCantDoRequiredInDefaultConstructor(
          scriptPubKeyHex: '',
          valueStringSats: output.value.toString(),
          addresses: [output.address],
          walletOwns: true,
        ),
      for (final dest in main.transfers)
        if (!owned.contains(dest.address))
          OutputV2.isarCantDoRequiredInDefaultConstructor(
            scriptPubKeyHex: '',
            valueStringSats: dest.amount.toString(),
            addresses: [dest.address],
            walletOwns: false,
          ),
    ],
    version: -1,
    type: spend == null ? TransactionType.incoming : TransactionType.outgoing,
    subType: TransactionSubType.none,
    otherData: jsonEncode({
      if (metadata != null) ...jsonDecode(metadata) as Map<String, dynamic>,
      TxV2OdKeys.overrideFee: amount(fee),
      TxV2OdKeys.moneroAmount: amount((credit - debit).abs()),
      if (spend != null || effects.length == 1)
        TxV2OdKeys.moneroAccountIndex: main.accountIndex
      else
        TxV2OdKeys.moneroAccountIndex: null,
      TxV2OdKeys.isMoneroTransaction: true,
      if (main.salviumData case final data?) ...{
        TxV2OdKeys.salviumTypeInt: data.type,
        TxV2OdKeys.salviumTypeString: data.typeDisplay,
        'salviumAsset': data.asset,
      },
      AccountActivity.key: effects,
      'wallet2Rows': [
        for (final r in rows)
          {
            'account': r.accountIndex,
            'minors': r.addressIndexes.toList()..sort(),
            'amount': r.amount.toString(),
            'spend': r.isSpend,
          },
      ],
    }),
  );
}
