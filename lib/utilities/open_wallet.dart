import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/isar/models/contract.dart';
import '../providers/providers.dart';
import '../wallets/crypto_currency/crypto_currency.dart';
import '../wallets/isar/providers/eth/current_token_wallet_provider.dart';
import '../wallets/isar/providers/solana/current_sol_token_wallet_provider.dart';
import '../wallets/wallet/impl/sub_wallets/eth_token_wallet.dart';
import '../wallets/wallet/impl/sub_wallets/solana_token_wallet.dart';
import '../wallets/wallet/intermediate/external_wallet.dart';
import '../wallets/wallet/wallet.dart';
import '../widgets/desktop/primary_button.dart';
import '../widgets/dialogs/basic_dialog.dart';
import '../widgets/dialogs/tor_warning_dialog.dart';
import 'logger.dart';
import 'logout_wallet.dart';
import 'route_presentation.dart';
import 'show_loading.dart';
import 'show_node_tor_settings_mismatch.dart';
import 'util.dart';

final _loadingWalletIds = <String>{};

/// Returns whether the caller can go on to the wallet view.
Future<bool> openWallet(
  BuildContext context,
  WidgetRef ref,
  Wallet wallet,
) async {
  if (!await showTorSupportWarning(context, ref, wallet.cryptoCurrency) ||
      !context.mounted) {
    return false;
  }
  final canContinue = await checkShowNodeTorSettingsMismatch(
    context: context,
    currency: wallet.cryptoCurrency,
    prefs: ref.read(prefsChangeNotifierProvider),
    nodeService: ref.read(nodeServiceChangeNotifierProvider),
    allowCancel: true,
  );
  if (!canContinue || !context.mounted) return false;
  // A second tap can land before the loading dialog covers the opener.
  if (!_loadingWalletIds.add(wallet.walletId)) return false;
  final opener = modalRouteOfUnwatched(context);
  final isOpenerOnTop = opener?.isCurrent ?? false;
  await showLoading(
    whileFuture: startWallet(wallet),
    context: context,
    message: "Opening ${wallet.info.name}",
    rootNavigator: Util.isDesktop,
  );
  _loadingWalletIds.remove(wallet.walletId);
  if (!context.mounted) {
    exitUnlessKeptSynced(wallet, wallet.prefs);
    return false;
  }
  // The pop of a caller reaches the route on top of the opener.
  if (isOpenerOnTop && !opener!.isCurrent) {
    exitUnlessKeptSynced(wallet, wallet.prefs);
    return false;
  }
  return true;
}

/// Returns false when the warning was cancelled.
Future<bool> showTorSupportWarning(
  BuildContext context,
  WidgetRef ref,
  CryptoCurrency currency,
) async {
  if (!ref.read(prefsChangeNotifierProvider).useTor || currency.torSupport) {
    return true;
  }
  return await showDialog<bool>(
        context: context,
        builder: (_) => TorWarningDialog(coin: currency),
      ) ??
      false;
}

Future<void> startWallet(Wallet wallet) => wallet is ExternalWallet
    ? wallet.init().then((_) => wallet.open())
    : wallet.init();

/// Returns false when [tokenWallet] cannot be initialized.
///
/// An Ethereum token counts as opened after the failure dialog: its view shows
/// its balance and history, and only a send uses the contract.
Future<bool> openTokenWallet(
  BuildContext context,
  WidgetRef ref,
  Wallet tokenWallet, {
  bool opaqueBG = false,
}) async {
  final Contract token;
  final StateController<Wallet?> current;
  switch (tokenWallet) {
    case SolanaTokenWallet():
      current = ref.read(solanaTokenServiceStateProvider.state);
      token = tokenWallet.solContract;
    case EthTokenWallet():
      current = ref.read(tokenServiceStateProvider.state);
      token = tokenWallet.tokenContract;
    default:
      throw ArgumentError.value(tokenWallet, "tokenWallet", "no token wallet");
  }
  // The loading dialog stays until no route covers it.
  final loading = await runWithLoadingOverlay<void>(
    context: context,
    message: "Loading ${token.name}",
    opaqueBG: opaqueBG,
    action: () {
      unawaited(current.state?.exit());
      current.state = tokenWallet;
      return tokenWallet.init();
    },
  );
  if (loading.error == null) return loading.canPresentResult;
  Logging.instance.e(
    "Failed to load token ${token.name} (${token.address})",
    error: loading.error,
    stackTrace: loading.stackTrace,
  );
  if (!loading.canPresentResult || !context.mounted) return false;
  await showDialog<void>(
    barrierDismissible: false,
    context: context,
    builder: (context) => BasicDialog(
      title: "Failed to load token data",
      message: tokenWallet is EthTokenWallet
          ? "The token opens with its last known balance and history. "
                "A send will try to load its data again."
          : null,
      desktopHeight: double.infinity,
      desktopWidth: 450,
      rightButton: PrimaryButton(
        label: "OK",
        onPressed: () => Navigator.of(context).pop(),
      ),
    ),
  );
  return tokenWallet is EthTokenWallet;
}
