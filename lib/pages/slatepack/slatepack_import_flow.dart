import 'dart:async';

import 'package:flutter/material.dart';

import '../../models/slatepack_models.dart';
import '../../notifications/show_flush_bar.dart';
import '../../utilities/amount/amount.dart';
import '../../utilities/exception_message.dart';
import '../../utilities/logger.dart';
import '../../utilities/slatepack_text.dart';
import '../../wallets/wallet/wallet_mixin_interfaces/slatepack_interface.dart';
import 'slatepack_dialog.dart';
import 'slatepack_popup.dart';
import 'slatepack_summary_dialog.dart';

/// Where an imported slatepack goes.
enum SlatepackRoute {
  /// S1: answer it with an S2.
  receive,

  /// S2: finalize our send.
  finalizeSend,

  /// S3 or I3: nothing left to do.
  alreadyFinalized,

  /// I1 or I2. Epic Cash and MWC do not support invoice slates.
  invoicesUnsupported,

  /// State could not be worked out.
  unsupported,
}

/// Takes any slatepack the user pastes, scans or opens, works out what it
/// is and sends it to the matching screen.
abstract final class SlatepackImportFlow {
  // This lookup is local-only. A short defensive bound prevents a damaged
  // database or application shutdown from holding an import screen forever.
  static const _historyLookupTimeout = Duration(seconds: 3);

  static SlatepackRoute routeFor(SlateState state) => switch (state) {
    SlateState.s1 => SlatepackRoute.receive,
    SlateState.s2 => SlatepackRoute.finalizeSend,
    SlateState.i1 || SlateState.i2 => SlatepackRoute.invoicesUnsupported,
    SlateState.s3 || SlateState.i3 => SlatepackRoute.alreadyFinalized,
    SlateState.unknown => SlatepackRoute.unsupported,
  };

  /// Returns true once the slatepack has been acted on, so the caller can
  /// clear its input.
  static Future<bool> run({
    required BuildContext context,
    required SlatepackInterface wallet,
    required String text,
  }) async {
    final terms = wallet.slatepackTerms;
    final slatepack = SlatepackText.normalize(text);

    final readLoaded = await _withLoading(
      context,
      "Reading ${terms.noun}...",
      () async {
        final inspection = await wallet.inspectSlatepack(slatepack);
        final route = routeFor(inspection.state);
        var historyLookupFailed = false;
        final needsLocalHistory =
            route == SlatepackRoute.receive ||
            route == SlatepackRoute.finalizeSend;

        Future<({Amount amount, Amount fee, bool isSend, bool isCancelled})?>
        lookupLocal() async {
          try {
            return await wallet
                .localTxForSlate(inspection.slateId)
                .timeout(
                  _historyLookupTimeout,
                  onTimeout: () {
                    historyLookupFailed = true;
                    Logging.instance.w(
                      "Timed out looking up local transaction for slate "
                      "${inspection.slateId}",
                    );
                    return null;
                  },
                );
          } catch (e, s) {
            historyLookupFailed = true;
            Logging.instance.w(
              "Could not look up local transaction for slate "
              "${inspection.slateId}",
              error: e,
              stackTrace: s,
            );
            return null;
          }
        }

        final local = needsLocalHistory ? await lookupLocal() : null;
        return (
          inspection: inspection,
          route: route,
          // Only the wallet that started a send can finalize it.
          local: local,
          historyLookupFailed: historyLookupFailed,
        );
      },
      errorTitle: "Could not read ${terms.noun}",
    );
    if (readLoaded == null ||
        !readLoaded.canPresentResult ||
        !context.mounted) {
      return false;
    }

    final read = readLoaded.value;
    final inspection = read.inspection;
    final route = read.route;

    switch (route) {
      case SlatepackRoute.receive:
        if (read.historyLookupFailed) {
          await showSlatepackOkDialog(
            context: context,
            title: "Could not check wallet history",
            message:
                "The wallet is busy. Try importing this ${terms.noun} again.",
          );
          return false;
        }
        final local = read.local;
        if (local?.isCancelled == true) {
          final reason = local?.isSend == true
              ? "This transaction was cancelled. A cancelled send cannot be "
                    "received or finalized."
              : "This transaction's earlier receive was cancelled. Ask the "
                    "sender to create a new transaction.";
          await showSlatepackOkDialog(
            context: context,
            title: "Cannot receive this ${terms.noun}",
            message: reason,
          );
          return false;
        }
        if (local?.isSend == true) {
          await showSlatepackOkDialog(
            context: context,
            title: "Cannot receive this ${terms.noun}",
            message:
                "This wallet created the transaction. Share this ${terms.noun} "
                "with the other party, then import their response instead.",
          );
          return false;
        }
        if (local != null) {
          await showSlatepackOkDialog(
            context: context,
            title: "Cannot receive this ${terms.noun}",
            message: "This transaction is already in this wallet's history.",
          );
          return false;
        }
        return _receive(context, wallet, inspection);

      case SlatepackRoute.finalizeSend:
        final local = read.local;
        if (local != null && !local.isSend) {
          await showSlatepackOkDialog(
            context: context,
            title: "Cannot finalize this ${terms.noun}",
            message:
                "This ${terms.noun} belongs to a transaction this wallet "
                "received, not one it started. Only the wallet that "
                "started a send can finalize it.",
          );
          return false;
        }
        if (local?.isCancelled == true) {
          await showSlatepackOkDialog(
            context: context,
            title: "Cannot finalize this ${terms.noun}",
            message:
                "This transaction was cancelled. A cancelled send cannot be "
                "finalized.",
          );
          return false;
        }
        return _finalize(
          context,
          wallet,
          inspection,
          amount: local?.amount ?? inspection.amount,
          fee: local?.fee ?? inspection.fee,
          historyWarning: local == null,
          historyLookupTimedOut: read.historyLookupFailed,
        );

      case SlatepackRoute.invoicesUnsupported:
        await showSlatepackOkDialog(
          context: context,
          title: "Invoices not supported",
          message:
              "This ${terms.noun} is part of an invoice. "
              "${wallet.cryptoCurrency.prettyName} wallets do not support "
              "invoices.",
        );
        return false;

      case SlatepackRoute.alreadyFinalized:
        await showSlatepackOkDialog(
          context: context,
          title: "Already finalized",
          message:
              "This ${terms.noun} is already finalized. There is nothing left "
              "to do with it.",
        );
        return false;

      case SlatepackRoute.unsupported:
        await showSlatepackOkDialog(
          context: context,
          title: "Unsupported ${terms.noun}",
          message:
              "Could not tell which step of a transaction this ${terms.noun} "
              "belongs to.",
        );
        return false;
    }
  }

  static Future<bool> _receive(
    BuildContext context,
    SlatepackInterface wallet,
    SlateInspection inspection,
  ) async {
    final terms = wallet.slatepackTerms;

    final confirmed = await showSlatepackPopup<bool>(
      context: context,
      child: SlatepackSummaryDialog(
        title: "Receive ${terms.noun}",
        coin: wallet.cryptoCurrency,
        actionLabel: "Receive",
        amount: inspection.amount,
        details: [
          if (inspection.senderAddress != null &&
              inspection.senderAddress!.trim().isNotEmpty)
            (
              RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(inspection.senderAddress!)
                  ? "Sender key"
                  : "From",
              inspection.senderAddress!,
            ),
          if (wallet.supportsSlatepackEncryption)
            ("Encrypted", inspection.isEncrypted ? "Yes" : "No"),
          if (inspection.ttlCutoffHeight != null)
            ("Expires at block", inspection.ttlCutoffHeight.toString()),
          if (inspection.slateId.isNotEmpty) ("Slate ID", inspection.slateId),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return false;

    // Looked up before the wallet is asked, so the response can still be
    // shown if the screen that started the import is gone by then.
    final root = Navigator.of(context, rootNavigator: true);

    final loaded = await _withLoading(
      context,
      "Processing ${terms.noun}...",
      () async {
        final r = await wallet.receiveSlatepack(inspection);
        if (!r.success || (r.slatepack?.trim().isEmpty ?? true)) {
          final error = r.error?.trim();
          throw Exception(
            error == null || error.isEmpty
                ? "Failed to receive ${terms.noun}"
                : error,
          );
        }
        return r;
      },
      errorTitle: "${terms.title} receive error",
    );
    if (loaded == null) return false;
    final result = loaded.value;

    if (!loaded.canPresentResult) {
      Logging.instance.w(
        "Received ${terms.noun} ${result.slateId} after overlay route "
        "closed; skipping response presentation.",
      );
      return true;
    }

    // The transaction is received now and the sender cannot finalize it
    // without the response, so the response is shown wherever it still can
    // be.
    if (context.mounted) {
      await showSlatepackDialog(
        context: context,
        terms: terms,
        result: result,
        supportsEncryption: wallet.supportsSlatepackEncryption,
      );
    } else if (root.mounted) {
      Logging.instance.w(
        "Received ${terms.noun} ${result.slateId} after the screen that "
        "imported it had closed. Showing the response from the root "
        "navigator.",
      );
      await showSlatepackDialog(
        context: root.context,
        terms: terms,
        result: result,
        supportsEncryption: wallet.supportsSlatepackEncryption,
      );
    } else {
      Logging.instance.e(
        "Received ${terms.noun} ${result.slateId} but there was nowhere left "
        "to show the response.",
      );
    }
    return true;
  }

  static Future<bool> _finalize(
    BuildContext context,
    SlatepackInterface wallet,
    SlateInspection inspection, {
    required Amount? amount,
    required Amount? fee,
    required bool historyWarning,
    required bool historyLookupTimedOut,
  }) async {
    final terms = wallet.slatepackTerms;

    final noValues = amount == null && fee == null;
    final String? warning;
    if (!historyWarning) {
      warning = null;
    } else if (historyLookupTimedOut) {
      warning = noValues
          ? "This wallet's history could not be checked because the wallet "
                "is busy. The amount and fee are unavailable. Verify this "
                "${terms.noun} with the other party before finalizing."
          : "This wallet's history could not be checked because the wallet "
                "is busy. Values shown below come from the imported "
                "${terms.noun}; values not shown are unavailable. Review "
                "them with the other party before finalizing.";
    } else {
      warning = noValues
          ? "No matching send was found in this wallet's history. The "
                "amount and fee are unavailable. Verify this "
                "${terms.noun} with the other party before finalizing."
          : "No matching send was found in this wallet's history. "
                "Values shown below come from the imported "
                "${terms.noun}; values not shown are unavailable. "
                "Review them with the other party before finalizing.";
    }

    // An S2 may carry amount 0, so the summary shows [amount] and [fee] from
    // our own record of the send.
    final confirmed = await showSlatepackPopup<bool>(
      context: context,
      child: SlatepackSummaryDialog(
        title: "Finalize ${terms.noun}",
        coin: wallet.cryptoCurrency,
        actionLabel: "Finalize",
        amount: amount,
        fee: fee,
        warning: warning,
        details: [
          if (inspection.slateId.isNotEmpty) ("Slate ID", inspection.slateId),
          if (wallet.supportsSlatepackEncryption)
            ("Encrypted", inspection.isEncrypted ? "Yes" : "No"),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return false;

    final root = Navigator.of(context, rootNavigator: true);

    final loaded = await _withLoading(
      context,
      "Finalizing ${terms.noun}...",
      () async {
        final r = await wallet.finalizeSlatepack(inspection);
        if (!r.success) {
          final error = r.error?.trim();
          throw Exception(
            error == null || error.isEmpty ? "Finalize failed" : error,
          );
        }
        return r;
      },
      errorTitle: "${terms.title} finalize error",
    );
    if (loaded == null) return false;
    final result = loaded.value;

    if (!loaded.canPresentResult) {
      Logging.instance.w(
        "Finalized ${terms.noun} ${inspection.slateId} after overlay route "
        "closed. Broadcast: ${result.posted}.",
      );
      return true;
    }

    if (result.posted == false) {
      final dialogContext = context.mounted
          ? context
          : (root.mounted ? root.context : null);
      if (dialogContext == null || !dialogContext.mounted) {
        Logging.instance.w(
          "Finalized ${terms.noun} ${inspection.slateId} with no context to "
          "show broadcast warning. Broadcast: ${result.posted}.",
        );
        return true;
      }

      await showSlatepackOkDialog(
        context: dialogContext,
        title: "Finalized, not broadcast",
        message:
            "The transaction is finalized but the node did not accept it yet. "
            "Check the node connection and transaction history before "
            "creating a replacement.",
      );
      return true;
    }

    if (context.mounted &&
        Overlay.maybeOf(context, rootOverlay: true) != null) {
      unawaited(
        showFloatingFlushBar(
          type: FlushBarType.success,
          message: result.posted == true
              ? "Transaction finalized and broadcast"
              : "Transaction finalized",
          context: context,
        ),
      );
    } else {
      Logging.instance.w(
        "Finalized ${terms.noun} ${inspection.slateId} after the screen "
        "that imported it had closed. Broadcast: ${result.posted}.",
      );
    }
    return true;
  }

  /// Runs [action] under a loading overlay. Shows the error and returns null
  /// when it throws.
  static Future<({T value, bool canPresentResult})?> _withLoading<T>(
    BuildContext context,
    String message,
    Future<T> Function() action, {
    required String errorTitle,
  }) async {
    final root = Navigator.of(context, rootNavigator: true);

    final outcome = await runWithSlatepackLoadingOverlay<T>(
      context: context,
      message: message,
      action: action,
    );
    if (outcome.aborted) return null;

    if (outcome.error != null || outcome.value == null) {
      Logging.instance.w(
        errorTitle,
        error: outcome.error,
        stackTrace: outcome.stackTrace,
      );
      if (outcome.canPresentResult) {
        final stripped = outcome.error == null
            ? ""
            : stripExceptionPrefixes(outcome.error!);
        final text = outcome.error == null
            ? "Unexpected result without an error"
            : (stripped.isEmpty ? "An unexpected error occurred" : stripped);
        final errorContext = context.mounted
            ? context
            : (root.mounted ? root.context : null);
        if (errorContext != null && errorContext.mounted) {
          await showSlatepackOkDialog(
            context: errorContext,
            title: errorTitle,
            message: text,
          );
        }
      }
      return null;
    }
    return (
      value: outcome.value as T,
      canPresentResult: outcome.canPresentResult,
    );
  }
}
