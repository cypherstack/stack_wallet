import 'dart:convert';

import '../../models/isar/models/blockchain_data/transaction.dart';
import '../../models/isar/models/blockchain_data/utxo.dart';
import '../../models/isar/models/blockchain_data/v2/transaction_v2.dart';
import '../../utilities/amount/amount.dart';
import '../wallet/wallet_mixin_interfaces/accounts_interface.dart';

/// A wallet has one canonical transaction per hash. Store atomic units as
/// strings to retain precision across Isar, JSON and encrypted backups.
final class AccountActivity {
  AccountActivity({
    required this.credit,
    required this.debit,
    required this.fee,
  }) {
    if (credit.isNegative || debit.isNegative || fee.isNegative) {
      throw const FormatException('Invalid account activity');
    }
  }

  static const key = 'accountActivityV1';
  final BigInt credit;
  final BigInt debit;
  final BigInt fee;
  BigInt get net => credit - debit - fee;

  Map<String, String> toJson() => {
    'credit': credit.toString(),
    'debit': debit.toString(),
    'fee': fee.toString(),
  };

  factory AccountActivity.fromJson(Map<String, dynamic> data) =>
      AccountActivity(
        credit: BigInt.parse(data['credit'] as String),
        debit: BigInt.parse(data['debit'] as String),
        fee: BigInt.parse(data['fee'] as String),
      );
}

extension AccountOutput on UTXO {
  WalletAccountRef? get accountRef {
    if (otherData == null) return null;
    final data = jsonDecode(otherData!);
    if (data case {'accountId': final String id} when id.isNotEmpty) {
      return WalletAccountRef(walletId, id);
    }
    return null;
  }
}

extension AccountTransaction on TransactionV2 {
  AccountActivity? activityFor(WalletAccountRef account) {
    if (account.walletId != walletId || otherData == null) return null;
    final data = jsonDecode(otherData!) as Map<String, dynamic>;
    final entries = data[AccountActivity.key] as Map<String, dynamic>?;
    final entry = entries?[account.accountId] as Map<String, dynamic>?;
    return entry == null ? null : AccountActivity.fromJson(entry);
  }

  /// In-memory display projection. Never insert this into the wallet table.
  TransactionV2? forAccount(WalletAccountRef account) {
    final activity = activityFor(account);
    if (activity == null) return null;
    final data = jsonDecode(otherData!) as Map<String, dynamic>;
    final sent = activity.debit > BigInt.zero || activity.fee > BigInt.zero;
    final entries = data[AccountActivity.key] as Map<String, dynamic>;
    final entry = entries[account.accountId] as Map<String, dynamic>;
    if (entry case {
      'inputIndices': final List<dynamic> inputsForAccount,
      'outputIndices': final List<dynamic> outputsForAccount,
    }) {
      final ownedInputs = inputsForAccount.cast<int>().toSet();
      final ownedOutputs = outputsForAccount.cast<int>().toSet();
      // Keep the actual on-chain ordering for transaction details and RBF.
      // Only the selected account's inputs and outputs count as our own.
      return copyWith(
        type: sent ? TransactionType.outgoing : TransactionType.incoming,
        inputs: [
          for (final (i, input) in inputs.indexed)
            input.copyWith(walletOwns: ownedInputs.contains(i)),
        ],
        outputs: [
          for (final (i, output) in outputs.indexed)
            output.copyWith(walletOwns: ownedOutputs.contains(i)),
        ],
        otherData: jsonEncode({
          ...data,
          TxV2OdKeys.accountDisplayAmount:
              (sent ? activity.debit : activity.credit).toString(),
          TxV2OdKeys.accountDisplayFee: activity.fee.toString(),
        }),
      )..id = id;
    }
    final digits = getFee(fractionDigits: 0).fractionDigits;
    String amount(BigInt raw) =>
        Amount(rawValue: raw, fractionDigits: digits).toJsonString();
    return copyWith(
      type: sent ? TransactionType.outgoing : TransactionType.incoming,
      otherData: jsonEncode({
        ...data,
        TxV2OdKeys.moneroAmount: amount(
          sent ? activity.debit : activity.credit,
        ),
        TxV2OdKeys.overrideFee: amount(activity.fee),
      }),
    )..id = id;
  }
}
