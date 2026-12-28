import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../db/isar/main_db.dart';
import '../../models/isar/models/blockchain_data/utxo.dart';
import '../../providers/global/wallets_provider.dart';
import '../../wallets/wallet/intermediate/cryptonote_accounts.dart';
import '../../widgets/stack_dialog.dart';

Future<bool> setOutputsFrozen(
  BuildContext context,
  WidgetRef ref,
  Iterable<UTXO> outputs, {
  required bool frozen,
}) async {
  if (outputs.isEmpty) return false;
  try {
    final wallet = ref.read(pWallets).getWallet(outputs.first.walletId);
    if (wallet is CryptonoteAccounts) {
      await wallet.setOutputsFrozen(outputs, frozen: frozen);
    } else {
      await MainDB.instance.putUTXOs([
        for (final u in outputs) u.copyWith(isBlocked: frozen),
      ]);
    }
    return true;
  } catch (_) {
    if (context.mounted) {
      await showDialog<void>(
        context: context,
        builder: (_) => const StackOkDialog(
          title: 'Could not update all outputs',
          message:
              'Refresh coin control and check the frozen outputs '
              'before sending.',
        ),
      );
    }
    return false;
  }
}
