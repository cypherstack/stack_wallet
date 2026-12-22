import 'dart:async';

import 'package:flutter/material.dart';

import '../../../utilities/route_presentation.dart';
import '../../../utilities/util.dart';
import '../../../wallets/wallet/impl/zcash_wallet.dart';
import '../../../wallets/wallet/wallet.dart';
import '../../../widgets/conditional_parent.dart';
import '../../../widgets/desktop/desktop_dialog.dart';
import 'building_transaction_dialog.dart';

/// The [BuildingTransactionDialog] over the screen that asked for a
/// transaction, from [BuildingTransactionRoute.show] until [close].
///
/// Building can take minutes, in which another route can come over the
/// dialog, as the lock screen does. [close] takes away the dialog's own route
/// and no other: it waits for the dialog to be on top again.
class BuildingTransactionRoute {
  BuildingTransactionRoute.show(
    this._owner, {
    required Wallet wallet,
    required bool isSpark,
  }) : _wallet = wallet,
       _navigator = Navigator.of(_owner, rootNavigator: true) {
    _route = CurrentAwareDialogRoute<void>(
      context: _owner,
      themes: InheritedTheme.capture(from: _owner, to: _navigator.context),
      useSafeArea: false,
      barrierDismissible: false,
      builder: (_) => PopScope(
        canPop: false,
        child: ConditionalParent(
          condition: Util.isDesktop,
          builder: (child) => DesktopDialog(
            maxWidth: 400,
            maxHeight: double.infinity,
            child: Padding(padding: const EdgeInsets.all(32), child: child),
          ),
          child: BuildingTransactionDialog(
            coin: wallet.cryptoCurrency,
            isSpark: isSpark,
            progress: wallet is ZcashWallet ? wallet.preparationProgress : null,
            onCancel: () {
              _cancel();
              if (_route.isCurrent) _navigator.pop();
            },
          ),
        ),
      ),
    );
    unawaited(
      _navigator.push(_route).whenComplete(() {
        // Taken away with the screen under it.
        if (!_finished) _cancel();
      }),
    );
  }

  final BuildContext _owner;
  final Wallet _wallet;
  final NavigatorState _navigator;
  late final CurrentAwareDialogRoute<void> _route;
  bool _finished = false;

  bool get isCancelled => _isCancelled;
  bool _isCancelled = false;

  void _cancel() {
    if (_isCancelled) return;
    _isCancelled = true;
    final wallet = _wallet;
    if (wallet is ZcashWallet) wallet.cancelPreparation();
  }

  /// Closes the dialog once no other route is over it. False when the user
  /// cancelled or the screen that asked is gone: what was prepared is then to
  /// be released, and nothing shown.
  Future<bool> close() async {
    _finished = true;
    final closed = await dismissCurrentAwareDialogRoute(
      navigator: _navigator,
      route: _route,
    );
    return closed && _owner.mounted;
  }
}
