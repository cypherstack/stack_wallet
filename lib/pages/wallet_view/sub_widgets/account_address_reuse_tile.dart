import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../providers/db/main_db_provider.dart';
import '../../../providers/wallet/wallet_accounts.dart';
import '../../../wallets/isar/providers/wallet_info_provider.dart';
import '../../../wallets/models/account_address_reuse.dart';

/// Preserve the exact account selected when the privacy prompt opened.
class AccountAddressReuseTile extends ConsumerWidget {
  const AccountAddressReuseTile(this.walletId, {super.key});

  final String walletId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final snapshot = ref.watch(pWalletAccounts(walletId));
    final account = snapshot?.selected;
    final key = account == null ? null : accountReuseKey(account.ref.accountId);
    final info = ref.watch(pWalletInfo(walletId));
    return SwitchListTile(
      title: const Text('Reuse receiving address'),
      subtitle: Text(
        account == null
            ? 'Select an account in the wallet first.'
            : accountName(account),
      ),
      value: key != null && info.otherData[key] == true,
      onChanged: key == null || snapshot == null || !snapshot.canReceive
          ? null
          : (enabled) async {
              if (!snapshot.isCurrent) return;
              if (enabled) {
                final accepted = await showDialog<bool>(
                  context: context,
                  builder: (context) => AlertDialog(
                    title: const Text('Reuse receiving address?'),
                    content: Text(
                      'Reusing an address makes it easier to link payments. '
                      'Enable reuse for ${accountName(account!)}?',
                    ),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.pop(context, false),
                        child: const Text('Cancel'),
                      ),
                      TextButton(
                        onPressed: () => Navigator.pop(context, true),
                        child: const Text('Continue'),
                      ),
                    ],
                  ),
                );
                if (accepted != true) return;
              }
              if (!context.mounted || !snapshot.isCurrent) return;
              await info.updateOtherData(
                newEntries: {key: enabled},
                isar: ref.read(mainDBProvider).isar,
              );
            },
    );
  }
}
