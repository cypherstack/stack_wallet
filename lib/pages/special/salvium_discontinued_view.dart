import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../../app_config.dart';
import '../../pages_desktop_specific/my_stack_view/wallet_view/sub_widgets/desktop_delete_wallet_dialog.dart';
import '../../pages_desktop_specific/my_stack_view/wallet_view/sub_widgets/unlock_wallet_keys_desktop.dart';
import '../../providers/global/wallets_provider.dart';
import '../../route_generator.dart';
import '../../themes/stack_colors.dart';
import '../../utilities/assets.dart';
import '../../utilities/text_styles.dart';
import '../../utilities/util.dart';
import '../../wallets/isar/providers/wallet_info_provider.dart';
import '../../wallets/wallet/impl/salvium_wallet.dart';
import '../../widgets/background.dart';
import '../../widgets/custom_buttons/app_bar_icon_button.dart';
import '../../widgets/desktop/desktop_app_bar.dart';
import '../../widgets/desktop/desktop_scaffold.dart';
import '../../widgets/desktop/primary_button.dart';
import '../../widgets/desktop/secondary_button.dart';
import '../pinpad_views/lock_screen_view.dart';
import '../settings_views/wallet_settings_view/wallet_backup_views/wallet_backup_view.dart';
import '../settings_views/wallet_settings_view/wallet_settings_wallet_settings/delete_wallet_warning_view.dart';

/// Shown instead of the wallet view when a Salvium wallet is opened, as
/// Salvium is no longer supported. All that is left to do with the wallet is to
/// back up its recovery phrase and delete it.
class SalviumDiscontinuedView extends ConsumerWidget {
  const SalviumDiscontinuedView({super.key, required this.walletId});

  final String walletId;

  /// The desktop flows ask for the password themselves.
  Future<bool?> _showDesktopDialog(BuildContext context, String routeName) =>
      showDialog<bool?>(
        context: context,
        barrierDismissible: false,
        builder: (context) => Navigator(
          initialRoute: routeName,
          onGenerateRoute: RouteGenerator.generateRoute,
          onGenerateInitialRoutes: (_, __) => [
            RouteGenerator.generateRoute(
              RouteSettings(name: routeName, arguments: walletId),
            ),
          ],
        ),
      );

  Future<void> _showRecoveryData(BuildContext context, WidgetRef ref) async {
    if (Util.isDesktop) {
      await _showDesktopDialog(context, UnlockWalletKeysDesktop.routeName);
      return;
    }

    final wallet = ref.read(pWallets).getWallet(walletId) as SalviumWallet;

    final String route;
    final Object args;
    if (wallet.isViewOnly) {
      route = MobileKeyDataView.routeName;
      args = (
        walletId: walletId,
        keyData: await wallet.getViewOnlyWalletData(),
      );
    } else {
      route = WalletBackupView.routeName;
      args = (walletId: walletId, mnemonic: await wallet.getMnemonicAsWords());
    }

    if (context.mounted) {
      await Navigator.push(
        context,
        RouteGenerator.getRoute<void>(
          shouldUseMaterialRoute: RouteGenerator.useMaterialPageRoute,
          builder: (_) => LockscreenView(
            routeOnSuccessArguments: args,
            showBackButton: true,
            routeOnSuccess: route,
            biometricsCancelButtonString: "CANCEL",
            biometricsLocalizedReason: "Authenticate to view recovery phrase",
            biometricsAuthenticationTitle: "View recovery phrase",
          ),
          settings: const RouteSettings(name: "/viewRecoverPhraseLockscreen"),
        ),
      );
    }
  }

  /// Uses the regular delete wallet flow, which shows the recovery phrase one
  /// last time before deleting.
  Future<void> _deleteWallet(BuildContext context) async {
    if (Util.isDesktop) {
      final deleted = await _showDesktopDialog(
        context,
        DesktopDeleteWalletDialog.routeName,
      );
      if (deleted == true && context.mounted) {
        Navigator.of(context).pop();
      }
      return;
    }

    // Returns to the home view once the wallet is deleted.
    await Navigator.push(
      context,
      RouteGenerator.getRoute<void>(
        shouldUseMaterialRoute: RouteGenerator.useMaterialPageRoute,
        builder: (_) => LockscreenView(
          routeOnSuccessArguments: walletId,
          showBackButton: true,
          routeOnSuccess: DeleteWalletWarningView.routeName,
          biometricsCancelButtonString: "CANCEL",
          biometricsLocalizedReason: "Authenticate to delete wallet",
          biometricsAuthenticationTitle: "Delete wallet",
        ),
        settings: const RouteSettings(name: "/deleteWalletLockscreen"),
      ),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isDesktop = Util.isDesktop;
    final colors = Theme.of(context).extension<StackColors>()!;
    final walletName = ref.watch(pWalletName(walletId));
    final recoveryData =
        ref.watch(pWalletInfo(walletId).select((value) => value.isViewOnly))
        ? "keys"
        : "recovery phrase";

    final content = Column(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          "Salvium is no longer supported",
          textAlign: TextAlign.center,
          style: isDesktop
              ? STextStyles.desktopH2(context)
              : STextStyles.pageTitleH2(context),
        ),
        const SizedBox(height: 16),
        Text(
          "${AppConfig.appName} no longer supports Salvium, so this wallet "
          "can no longer be opened, synced or used to send funds.\n\n"
          "To keep access to your funds, back up this wallet's $recoveryData "
          "and restore it in another Salvium wallet.",
          textAlign: TextAlign.center,
          style: isDesktop
              ? STextStyles.desktopTextSmall(context)
              : STextStyles.subtitle(context),
        ),
        const SizedBox(height: 32),
        PrimaryButton(
          label: "Show $recoveryData",
          buttonHeight: isDesktop ? ButtonHeight.l : null,
          onPressed: () => _showRecoveryData(context, ref),
        ),
        const SizedBox(height: 16),
        SecondaryButton(
          label: "Delete wallet",
          buttonHeight: isDesktop ? ButtonHeight.l : null,
          onPressed: () => _deleteWallet(context),
        ),
      ],
    );

    if (isDesktop) {
      return DesktopScaffold(
        appBar: DesktopAppBar(
          background: colors.popupBG,
          leading: Expanded(
            child: Row(
              children: [
                const SizedBox(width: 32),
                AppBarIconButton(
                  size: 32,
                  color: colors.textFieldDefaultBG,
                  shadows: const [],
                  icon: SvgPicture.asset(
                    Assets.svg.arrowLeft,
                    width: 18,
                    height: 18,
                    colorFilter: ColorFilter.mode(
                      colors.topNavIconPrimary,
                      BlendMode.srcIn,
                    ),
                  ),
                  onPressed: Navigator.of(context).pop,
                ),
                const SizedBox(width: 12),
                Text(walletName, style: STextStyles.desktopH3(context)),
                const Spacer(),
              ],
            ),
          ),
          useSpacers: false,
          isCompactHeight: true,
        ),
        body: SizedBox(width: 480, child: content),
      );
    }

    return Background(
      child: Scaffold(
        backgroundColor: colors.background,
        appBar: AppBar(
          leading: AppBarBackButton(
            onPressed: () => Navigator.of(context).pop(),
          ),
          title: Text(walletName, style: STextStyles.navBarTitle(context)),
        ),
        body: SafeArea(
          child: Padding(padding: const EdgeInsets.all(16), child: content),
        ),
      ),
    );
  }
}
