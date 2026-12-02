import 'dart:async';

import 'package:flutter/material.dart';

import '../../../../themes/stack_colors.dart';
import '../../../../utilities/logger.dart';
import '../../../../utilities/text_styles.dart';
import '../../../../utilities/util.dart';
import '../../../../wallets/crypto_currency/crypto_currency.dart';
import '../../../../wallets/wallet/wallet_mixin_interfaces/nano_interface.dart';
import '../../../../widgets/stack_dialog.dart';

/// Picks the derivation for a 24 word Nano or Banano restore. If the node
/// shows exactly one of the two first addresses in use, that one is used.
/// Otherwise the user picks. Returns null if [context] is gone or
/// [isCancelled] returns true before the dialog would open.
Future<NanoDerivation?> chooseNanoRestoreDerivation({
  required BuildContext context,
  required NanoInterface wallet,
  bool Function()? isCancelled,
}) async {
  final legacy = await wallet.nanoAddressFor(NanoDerivation.legacy);
  final bip39 = await wallet.nanoAddressFor(NanoDerivation.bip39);

  ({bool legacy, bool bip39})? used;
  try {
    final results = await Future.wait([
      wallet.nanoAccountIsUsed(legacy),
      wallet.nanoAccountIsUsed(bip39),
    ]).timeout(const Duration(seconds: 30));
    used = (legacy: results[0], bip39: results[1]);
  } catch (e, s) {
    Logging.instance.w(
      "Could not check which Nano derivation is in use",
      error: e,
      stackTrace: s,
    );
  }

  if (used != null) {
    final pick = pickNanoDerivation(
      legacyUsed: used.legacy,
      bip39Used: used.bip39,
    );
    if (pick != null) return pick;
  }

  if (!context.mounted || (isCancelled?.call() ?? false)) return null;
  return showDialog<NanoDerivation>(
    context: context,
    useSafeArea: false,
    barrierDismissible: false,
    builder: (_) => NanoDerivationDialog(
      coin: wallet.cryptoCurrency,
      legacyAddress: legacy,
      bip39Address: bip39,
      used: used,
    ),
  );
}

class NanoDerivationDialog extends StatelessWidget {
  const NanoDerivationDialog({
    super.key,
    required this.coin,
    required this.legacyAddress,
    required this.bip39Address,
    required this.used,
  });

  final CryptoCurrency coin;
  final String legacyAddress;
  final String bip39Address;

  /// Which first addresses the node reported as used, or null if it could
  /// not be asked.
  final ({bool legacy, bool bip39})? used;

  static String legacyWallets(CryptoCurrency coin) => coin is Banano
      ? "Kalium, Banano Vault, or a 24 word Stack Wallet backup"
      : "Natrium, Nautilus (Import Standard), Nault (Nano Mnemonic), "
            "Cake Wallet with seed type Nano, or a 24 word Stack Wallet "
            "backup";

  static String bip39Wallets(CryptoCurrency coin) => coin is Banano
      ? "Ledger (Banano app)"
      : "Ledger, Trust Wallet, Nault (BIP39 Mnemonic), Nautilus (Import HD), "
            "or Cake Wallet with seed type BIP39";

  String get _message {
    final status = switch (used) {
      null => "Stack Wallet could not check the network.",
      (legacy: true, bip39: true) => "Both addresses below have been used.",
      _ => "Neither address below has been used yet.",
    };
    return "This phrase is valid in two formats, and each gives a different "
        "wallet. $status Pick the wallet the phrase came from, or the "
        "address your other wallet shows.";
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      child: StackDialogBase(
        width: Util.isDesktop ? 580 : null,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              "Which wallet is this from?",
              style: STextStyles.pageTitleH2(context),
            ),
            const SizedBox(height: 8),
            Text(_message, style: STextStyles.smallMed14(context)),
            const SizedBox(height: 16),
            _Option(
              key: const Key("nanoDerivationLegacyOption"),
              title: "Legacy ${coin.ticker} seed",
              wallets: legacyWallets(coin),
              address: legacyAddress,
              onPressed: () => Navigator.of(context).pop(NanoDerivation.legacy),
            ),
            const SizedBox(height: 12),
            _Option(
              key: const Key("nanoDerivationBip39Option"),
              title: "BIP39",
              wallets: bip39Wallets(coin),
              address: bip39Address,
              onPressed: () => Navigator.of(context).pop(NanoDerivation.bip39),
            ),
          ],
        ),
      ),
    );
  }
}

class _Option extends StatelessWidget {
  const _Option({
    super.key,
    required this.title,
    required this.wallets,
    required this.address,
    required this.onPressed,
  });

  final String title;
  final String wallets;
  final String address;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<StackColors>()!;
    return Material(
      color: colors.textFieldDefaultBG,
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onPressed,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, style: STextStyles.titleBold12(context)),
              const SizedBox(height: 4),
              Text(wallets, style: STextStyles.itemSubtitle12(context)),
              const SizedBox(height: 8),
              Text(
                address,
                style: STextStyles.w500_12(context)
                    .copyWith(color: colors.textSubtitle1),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
