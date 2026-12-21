import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../providers/global/secure_store_provider.dart';
import '../../../../providers/global/wallets_provider.dart';
import '../../../../themes/stack_colors.dart';
import '../../../../utilities/logger.dart';
import '../../../../utilities/logout_wallet.dart';
import '../../../../utilities/show_loading.dart';
import '../../../../utilities/text_styles.dart';
import '../../../../wallets/isar/providers/all_wallets_info_provider.dart';
import '../../../../wallets/isar/providers/wallet_info_provider.dart';
import '../../../../widgets/stack_dialog.dart';
import '../../../home_view/home_view.dart';

Future<void> confirmMobileWalletDeletion(
  BuildContext context,
  WidgetRef ref,
  String walletId,
) async {
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) {
      final colors = Theme.of(context).extension<StackColors>()!;
      return StackDialog(
        title: "Thanks! Your wallet will be deleted.",
        leftButton: TextButton(
          style: colors.getSecondaryEnabledButtonStyle(context),
          onPressed: () => Navigator.pop(context),
          child: Text(
            "Cancel",
            style: STextStyles.button(context)
                .copyWith(color: colors.accentColorDark),
          ),
        ),
        rightButton: TextButton(
          style: colors.getPrimaryEnabledButtonStyle(context),
          onPressed: () => Navigator.pop(context, true),
          child: Text("Ok", style: STextStyles.button(context)),
        ),
      );
    },
  );
  if (confirmed != true || !context.mounted) return;

  await deleteWalletWithProgress(context, ref, walletId);
  if (context.mounted) {
    Navigator.of(context).popUntil(ModalRoute.withName(HomeView.routeName));
  }
}

/// Leave the wallet screen on either outcome. The service unloads the
/// wallet before deleting its data.
Future<bool> deleteWalletWithProgress(
  BuildContext context,
  WidgetRef ref,
  String walletId,
) async {
  clearCurrentWallet(ref);
  final deleted = await showLoading<bool>(
    context: context,
    rootNavigator: true,
    message: "Deleting wallet...",
    whileFutureAlt: () async {
      final wallets = ref.read(pWallets);
      try {
        await wallets.deleteWallet(
          ref.read(pWalletInfo(walletId)),
          ref.read(secureStoreProvider),
        );
        return true;
      } catch (error, stack) {
        Logging.instance.e(
          "Wallet deletion failed (${error.runtimeType})",
          stackTrace: stack,
        );
        if (context.mounted &&
            !wallets.wallets.any((wallet) => wallet.walletId == walletId)) {
          final unavailable = ref.read(pUnavailableWalletIds.notifier);
          unavailable.state = {...unavailable.state, walletId};
        }
        return false;
      }
    },
  );
  if (deleted == true) return true;

  if (context.mounted) {
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const StackOkDialog(
        desktopPopRootNavigator: true,
        maxWidth: 480,
        title: "Wallet deletion failed",
        message:
            "Some wallet data may still be on this device. "
            "Keep your backup safe and restart the app. "
            "If the wallet is still listed after that, delete it again.",
      ),
    );
  }
  return false;
}
