import 'dart:async';

import 'package:flutter/material.dart';

import '../wallets/models/tx_data.dart';
import '../wallets/wallet/wallet.dart';
import '../widgets/stack_dialog.dart';
import 'logger.dart';
import 'util.dart';

/// Runs each of [saves], which keep on this device what belongs to a payment,
/// as its note. The payment has left or may have, so one that fails is logged,
/// and stops neither the others nor the caller. Returns whether all were
/// saved.
Future<bool> saveSendRecords(Iterable<Future<void> Function()> saves) async {
  var saved = true;
  for (final save in saves) {
    try {
      await save();
    } catch (e, s) {
      saved = false;
      Logging.instance.e(
        "Failed to save a record of a payment",
        error: e,
        stackTrace: s,
      );
    }
  }
  return saved;
}

const sendRecordsNotSaved =
    "This device could not save the note or other details kept with this "
    "payment. This does not affect the payment. Do not send it again.";

/// Says over whatever [navigator] shows that a payment was sent, but not all
/// that belongs to it was saved.
void warnSendRecordsNotSaved(NavigatorState navigator) {
  if (!navigator.mounted) return;
  unawaited(
    showDialog<void>(
      context: navigator.context,
      builder: (_) => StackOkDialog(
        title: "Payment sent",
        message: sendRecordsNotSaved,
        desktopPopRootNavigator: Util.isDesktop,
      ),
    ),
  );
}

/// Releases what [wallet] holds for [txData], unless it was sent. Called when
/// the screen that would have confirmed it closes.
void releasePreparedSend(Wallet wallet, TxData txData) => unawaited(
  wallet.cancelSend(txData: txData).catchError((Object e, StackTrace s) {
    Logging.instance.e(
      "Failed to release transaction preparation",
      error: e,
      stackTrace: s,
    );
  }),
);
