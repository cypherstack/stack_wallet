import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../utilities/logout_wallet.dart';
import '../../exit_to_my_stack_button.dart';
import '../../my_stack_view.dart';

/// The [ExitToMyStackButton] of a page above an open wallet.
class LogoutToMyStackButton extends ConsumerWidget {
  const LogoutToMyStackButton({super.key, required this.walletId});

  final String walletId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return ExitToMyStackButton(
      onPressed: () {
        logoutWallet(ref, walletId);
        Navigator.of(context)
            .popUntil(ModalRoute.withName(MyStackView.routeName));
      },
    );
  }
}
