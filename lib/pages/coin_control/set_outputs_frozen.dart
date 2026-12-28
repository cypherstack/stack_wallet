import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../db/isar/main_db.dart';
import '../../models/isar/models/blockchain_data/utxo.dart';
import '../../providers/global/wallets_provider.dart';
import '../../wallets/models/account_activity.dart';
import '../../wallets/wallet/intermediate/cryptonote_accounts.dart';
import '../../wallets/wallet/wallet.dart';
import '../../wallets/wallet/wallet_mixin_interfaces/accounts_interface.dart';
import '../../wallets/wallet/wallet_mixin_interfaces/hd_accounts_interface.dart';
import '../../widgets/stack_dialog.dart';

Future<bool> setOutputsFrozen(
  BuildContext context,
  WidgetRef ref,
  Iterable<UTXO> outputs, {
  required String walletId,
  required AccountSource? source,
  required bool frozen,
}) async {
  if (outputs.isEmpty) return false;
  try {
    await updateOutputFreeze(
      ref.read(pWallets).getWallet(walletId),
      outputs.toList(),
      source: source,
      frozen: frozen,
    );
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

Future<void> updateOutputFreeze(
  Wallet wallet,
  List<UTXO> outputs, {
  required AccountSource? source,
  required bool frozen,
}) async {
  final id = wallet.walletId;
  if (outputs.isEmpty || outputs.any((u) => u.walletId != id)) {
    throw StateError('Wrong wallet for output selection');
  }
  if (wallet is CryptonoteAccounts) {
    wallet.accountSession.requireSource(source);
    return wallet.setOutputsFrozen(outputs, frozen: frozen);
  }
  if (wallet is! HDAccountsInterface) {
    return MainDB.instance.putUTXOs([
      for (final u in outputs) u.copyWith(isBlocked: frozen),
    ]);
  }

  final accounts = wallet as HDAccountsInterface;
  final session = accounts.accountSession;
  final owner = session.requireSource(source);
  if (!accounts.accountOperations.contains(AccountOperation.spend)) {
    throw StateError('Read-only account');
  }

  // A rescan or refresh may have changed the selected rows while the
  // details screen was open. Keep all current fields except the freeze bit.
  final db = MainDB.instance.isar;
  await db.writeTxn(() async {
    final changes = <UTXO>[];
    for (final old in outputs) {
      final live = await db.utxos.get(old.id);
      if (live == null ||
          live != old ||
          live.used == true ||
          old.accountRef != owner ||
          live.accountRef != owner ||
          live.value != old.value ||
          live.address != old.address ||
          live.blockedReason != old.blockedReason ||
          old.isBlocked == frozen ||
          live.isBlocked == frozen) {
        throw StateError('Stale or invalid account output selection');
      }
      changes.add(live.copyWith(isBlocked: frozen));
    }
    session.requireSource(source);
    await db.utxos.putAll(changes);
    session.requireSource(source);
  });
  if (identical(session.source, source)) session.invalidateDrafts();
  await wallet.updateBalance();
}
