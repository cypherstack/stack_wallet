import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../providers/global/wallets_provider.dart';
import '../widgets/desktop/primary_button.dart';
import '../widgets/dialogs/basic_dialog.dart';

/// Shows what made the loading of the wallets fail at startup, if it did.
Future<void> showWalletsLoadFailure(BuildContext context, WidgetRef ref) async {
  final error = ref.read(pWallets).loadError;
  if (error == null) return;
  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (context) => BasicDialog(
      title: "Wallets could not be loaded",
      message: error.toString(),
      desktopHeight: double.infinity,
      rightButton: PrimaryButton(
        label: "OK",
        onPressed: () => Navigator.of(context).pop(),
      ),
    ),
  );
}
