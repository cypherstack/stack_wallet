import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:mutex/mutex.dart';

import '../utilities/logger.dart';
import '../wallets/wallet/intermediate/cryptonote_accounts.dart';
import '../wallets/wallet/intermediate/cryptonote_wallet.dart';
import '../wallets/wallet/wallet_mixin_interfaces/accounts_interface.dart';
import '../wl_gen/interfaces/cs_monero_interface.dart'
    show CsRecipient, CsOutput;

enum ChurnStatus { waiting, running, failed, success }

class ChurningService extends ChangeNotifier {
  AccountSource? _source;
  int _account = 0;

  void bindSource() {
    final w = wallet;
    if (w is CryptonoteAccounts) {
      _source = w.accountSession.source;
      _account = w.requireSpendAccount(_source);
    }
  }

  bool get _sourceCurrent {
    final w = wallet;
    return w is! CryptonoteAccounts ||
        (_source != null &&
            identical(_source, w.accountSession.source) &&
            w.accountOperations.contains(AccountOperation.spend));
  }

  ChurningService({required this.wallet});

  final CryptonoteWallet wallet;
  String get walletId => wallet.walletId;

  int rounds = 1; // default
  bool ignoreErrors = false; // default

  bool _running = false;

  ChurnStatus waitingForUnlockedBalance = ChurnStatus.waiting;
  ChurnStatus makingChurnTransaction = ChurnStatus.waiting;
  ChurnStatus completedStatus = ChurnStatus.waiting;
  int roundsCompleted = 0;
  bool done = false;
  Object? lastSeenError;

  Future<bool> _canChurn() async {
    if (wallet.wallet != null &&
        await wallet.internalGetUnlockedBalance(accountIndex: _account) >
            BigInt.zero) {
      return true;
    } else {
      return false;
    }
  }

  String? confirmsInfo;
  Future<void> _updateConfirmsInfo() async {
    final currentHeight = wallet.currentKnownChainHeight;
    if (currentHeight < 1) {
      return;
    }

    final outputs = wallet.wallet == null
        ? <CsOutput>[]
        : await wallet.internalGetOutputs(refresh: true);
    final required = wallet.cryptoCurrency.minConfirms;

    int lowestNumberOfConfirms = required;

    for (final output in outputs.where(
      (e) =>
          !e.isFrozen &&
          !e.spent &&
          (_source == null || e.accountIndex == _account),
    )) {
      final confirms = currentHeight - output.height;

      lowestNumberOfConfirms = min(lowestNumberOfConfirms, confirms);
    }

    final bool shouldNotify;
    if (lowestNumberOfConfirms == required) {
      shouldNotify = confirmsInfo != null;
      confirmsInfo = null;
    } else {
      final prev = confirmsInfo;
      confirmsInfo = "($lowestNumberOfConfirms/$required)";
      shouldNotify = confirmsInfo != prev;
    }

    if (_running && _timerRunning && shouldNotify) {
      notifyListeners();
    }
  }

  Timer? _confirmsTimer;
  bool _timerRunning = false;
  void _stopConfirmsTimer() {
    _timerRunning = false;
    _confirmsTimer?.cancel();
    confirmsInfo = null;
    _confirmsTimer = null;
  }

  void _startConfirmsTimer() {
    _confirmsTimer?.cancel();
    _confirmsTimer = Timer.periodic(
      const Duration(seconds: 5),
      (_) => _updateConfirmsInfo(),
    );
  }

  final _pause = Mutex();
  bool get isPaused => _pause.isLocked;
  void unpause() {
    if (_pause.isLocked) _pause.release();
  }

  Future<void> churn() async {
    if (rounds < 0 || _running) {
      // TODO: error?
      return;
    }

    if (!_sourceCurrent) {
      completedStatus = ChurnStatus.failed;
      lastSeenError = StateError('Select an account to churn');
      stopChurning();
      return;
    }
    _running = true;
    waitingForUnlockedBalance = ChurnStatus.running;
    makingChurnTransaction = ChurnStatus.waiting;
    completedStatus = ChurnStatus.waiting;
    roundsCompleted = 0;
    done = false;
    lastSeenError = null;
    notifyListeners();

    final roundsToDo = rounds;
    final continuous = rounds == 0;

    bool complete() => !continuous && roundsCompleted >= roundsToDo;

    while (!complete() && _running) {
      if (!_sourceCurrent) {
        _stopConfirmsTimer();
        completedStatus = ChurnStatus.failed;
        lastSeenError = StateError('Source account changed');
        stopChurning();
        return;
      }
      if (await _canChurn()) {
        waitingForUnlockedBalance = ChurnStatus.success;
        makingChurnTransaction = ChurnStatus.running;
        notifyListeners();

        try {
          _stopConfirmsTimer();
          Logging.instance.i("Doing churn #${roundsCompleted + 1}");
          await _churnTxSimple();
          waitingForUnlockedBalance = ChurnStatus.success;
          makingChurnTransaction = ChurnStatus.success;
          roundsCompleted++;
          notifyListeners();
        } catch (e, s) {
          Logging.instance.e(
            "Churning round #${roundsCompleted + 1} failed",
            error: e,
            stackTrace: s,
          );
          lastSeenError = e;
          makingChurnTransaction = ChurnStatus.failed;
          notifyListeners();
          if (!ignoreErrors) {
            await _pause.acquire();
            await _pause.protect(() async {});

            if (!_running) {
              completedStatus = ChurnStatus.failed;
              // exit if stop option chosen on error
              return;
            }
          }
        }
      } else {
        Logging.instance.i("Can't churn yet, waiting...");
      }

      if (!complete() && _running) {
        _startConfirmsTimer();
        waitingForUnlockedBalance = ChurnStatus.running;
        makingChurnTransaction = ChurnStatus.waiting;
        completedStatus = ChurnStatus.waiting;
        notifyListeners();
        // sleep
        await Future<void>.delayed(const Duration(seconds: 30));
      }
    }

    waitingForUnlockedBalance = ChurnStatus.success;
    makingChurnTransaction = ChurnStatus.success;
    completedStatus = ChurnStatus.success;
    done = true;
    _running = false;
    notifyListeners();
    Logging.instance.i("Churning complete");
  }

  void stopChurning() {
    done = true;
    _running = false;
    notifyListeners();
    unpause();
  }

  Future<void> _churnTxSimple() async {
    final address = await wallet.internalGetAddress(
      accountIndex: _account,
      addressIndex: 0,
    );

    final height = await wallet.chainHeight;

    if (!_sourceCurrent || !_running) throw StateError('Churn cancelled');
    final w = wallet;
    if (w is CryptonoteAccounts) await w.checkFrozenInputs(_source);
    if (!_running) throw StateError('Churn cancelled');
    final pending = await wallet.internalCreateTx(
      output: CsRecipient(
        address,
        BigInt.zero, // Doesn't matter if `sweep` is true
      ),
      priority: wallet.getTxPriorityNormal(),
      accountIndex: _account,
      sweep: true,
      minConfirms: wallet.cryptoCurrency.minConfirms,
      currentHeight: height,
    );

    if (w is CryptonoteAccounts) {
      try {
        await w.checkFrozenInputs(_source);
        if (!_running || !_sourceCurrent || pending.accountIndex != _account) {
          throw StateError('Churn cancelled');
        }
      } catch (_) {
        if (w.wallet != null) await w.accountApi.discardTx(w.wallet!, pending);
        rethrow;
      }
    }
    await wallet.internalCommitTx(pending);
  }
}
