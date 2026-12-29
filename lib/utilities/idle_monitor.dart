import 'dart:async';
import 'dart:ui';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../wallets/wallet/impl/zcash_wallet.dart';
import 'logger.dart';

bool _unlockPromptOpen = false;

/// Revoke access before presenting authentication. A fast biometric unlock
/// must still wait for in-flight work to settle and the databases to close.
///
/// Work that ends under the lock screen can take it away: [prompt] is shown
/// again until the user authenticates. It must not need a context that such
/// work can take away too.
Future<void> lockWhileIdle(Future<bool?> Function() prompt) async {
  if (_unlockPromptOpen) return;
  _unlockPromptOpen = true;
  try {
    Future<void> authenticate() async {
      while (await prompt() != true) {}
    }

    await (
      ZcashWallet.lockApplication().catchError((Object e, StackTrace s) {
        Logging.instance.e(
          "Could not close every Zcash wallet",
          error: e,
          stackTrace: s,
        );
      }),
      authenticate(),
    ).wait;
    ZcashWallet.unlockApplication();
  } finally {
    _unlockPromptOpen = false;
  }
}

class IdleMonitor with WidgetsBindingObserver {
  final Duration timeout;
  final VoidCallback onIdle;

  final WidgetsBinding binding = WidgetsBinding.instance;

  IdleMonitor({required this.timeout, required this.onIdle});

  Timer? _idleTimer;
  bool _isAttached = false;
  void Function(PointerDataPacket)? _prevPointerHandler;
  KeyEventCallback? _keyboardHandler;

  void attach() {
    if (_isAttached) return;
    _isAttached = true;
    _resetTimer();
    _prevPointerHandler = binding.platformDispatcher.onPointerDataPacket;
    binding.platformDispatcher.onPointerDataPacket = (packet) {
      _onUserActivity();
      _prevPointerHandler?.call(packet);
    };
    _keyboardHandler = (event) {
      _onUserActivity();
      return false;
    };
    binding.keyboard.addHandler(_keyboardHandler!);
    binding.addObserver(this);
  }

  void detach() {
    if (!_isAttached) return;
    _isAttached = false;
    binding.platformDispatcher.onPointerDataPacket = _prevPointerHandler;
    if (_keyboardHandler != null) {
      binding.keyboard.removeHandler(_keyboardHandler!);
    }
    binding.removeObserver(this);
    _cancelTimer();
  }

  void _onUserActivity() {
    _resetTimer();
  }

  void _resetTimer() {
    _cancelTimer();
    _idleTimer = Timer(timeout, onIdle);
  }

  void _cancelTimer() {
    _idleTimer?.cancel();
    _idleTimer = null;
  }

  // @override
  // void didChangeAppLifecycleState(AppLifecycleState state) {
  //   if (!_isAttached) return;
  //   if (state == AppLifecycleState.paused ||
  //       state == AppLifecycleState.inactive ||
  //       state == AppLifecycleState.detached) {
  //     _cancelTimer();
  //   } else if (state == AppLifecycleState.resumed) {
  //     _resetTimer();
  //   }
  // }
}
