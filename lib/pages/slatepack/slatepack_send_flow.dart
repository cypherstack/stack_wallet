import 'dart:async';

import 'package:flutter/material.dart';

import '../../db/isar/main_db.dart';
import '../../models/isar/models/transaction_note.dart';
import '../../models/slatepack_models.dart';
import '../../utilities/amount/amount.dart';
import '../../utilities/exception_message.dart';
import '../../utilities/logger.dart';
import '../../utilities/route_presentation.dart';
import '../../wallets/wallet/wallet_mixin_interfaces/slatepack_interface.dart';
import 'slatepack_dialog.dart';
import 'slatepack_popup.dart';

/// Creates a manual Mimblewimble slate directly from either send screen.
///
/// A manual slate is the first step of an interactive transaction, not a
/// transaction ready to approve and broadcast. It therefore bypasses the
/// normal fee estimate, confirmation and PIN flow and shows the wallet's
/// actual amount and fee after creation.
abstract final class SlatepackSendFlow {
  static String _cancelOutcomeMessage(String cancelError) => cancelError.isEmpty
      ? "The transaction was cancelled."
      : "The transaction could not be cancelled "
            "(${stripExceptionPrefixes(cancelError)}). "
            "Cancel it from its details before trying again.";

  static Future<bool> run({
    required BuildContext context,
    required SlatepackInterface wallet,
    required Amount amount,
    String? recipientAddress,
    required String message,
    required String localNote,
    required MainDB db,
    required String Function(Amount) format,
  }) async {
    final terms = wallet.slatepackTerms;
    final root = Navigator.of(context, rootNavigator: true);

    var noteSaved = localNote.isEmpty;
    var shouldRefresh = false;

    final outcome = await runWithSlatepackLoadingOverlay<SlatepackResult>(
      context: context,
      message: "Building ${terms.noun}...",
      action: () async {
        final created = await wallet.createSlatepack(
          amount: amount,
          recipientAddress: recipientAddress,
          message: wallet.supportsOnChainNote && message.isNotEmpty
              ? message
              : null,
        );
        if (!created.success) {
          if (created.slateId != null && created.slateId!.isNotEmpty) {
            shouldRefresh = true;
          }
          throw Exception(
            stripExceptionPrefixes(
              created.error ?? "Failed to create ${terms.noun}",
            ),
          );
        }

        final missingPayload = created.slatepack?.trim().isEmpty ?? true;
        final slateId = created.slateId;
        final createdAmount = created.amount;
        final createdFee = created.fee;
        final missingFields =
            slateId == null ||
            slateId.isEmpty ||
            createdAmount == null ||
            createdFee == null;
        if (missingPayload || missingFields) {
          final cancelError = slateId == null || slateId.isEmpty
              ? "it has no slate id"
              : await wallet.cancelPendingTransactionAndPost(slateId);
          shouldRefresh =
              slateId != null && slateId.isNotEmpty && cancelError.isNotEmpty;
          if (!missingFields && missingPayload) {
            throw Exception(
              "The wallet did not return a ${terms.noun}. "
              "${_cancelOutcomeMessage(cancelError)}",
            );
          }
          throw Exception(
            "The wallet did not return the ${terms.noun}'s complete amount, "
            "fee, and identifier. ${_cancelOutcomeMessage(cancelError)}",
          );
        }

        if (createdAmount != amount) {
          final cancelError = await wallet.cancelPendingTransactionAndPost(
            slateId,
          );
          shouldRefresh = cancelError.isNotEmpty;
          throw Exception(
            "The ${terms.noun} was created for ${format(createdAmount)} "
            "instead of the requested ${format(amount)}. "
            "${_cancelOutcomeMessage(cancelError)}",
          );
        }

        shouldRefresh = true;
        if (!noteSaved) {
          try {
            await db.putTransactionNote(
              TransactionNote(
                walletId: wallet.walletId,
                txid: slateId,
                value: localNote,
              ),
            );
            noteSaved = true;
          } catch (e, s) {
            Logging.instance.w(
              "Could not save the local note for $slateId",
              error: e,
              stackTrace: s,
            );
          }
        }
        return created;
      },
    );

    if (outcome.aborted) return false;

    final result = outcome.value;
    if (outcome.error != null || result == null) {
      Logging.instance.w(
        "Could not create the ${terms.noun}",
        error: outcome.error,
        stackTrace: outcome.stackTrace,
      );
      if (outcome.canPresentResult && root.mounted) {
        await showSlatepackOkDialog(
          context: root.context,
          title: "Could not create the ${terms.noun}",
          message: stripExceptionPrefixes(
            outcome.error ?? "Failed to create ${terms.noun}",
          ),
          waitForDismissalAnimation: shouldRefresh,
        );
      }
      if (shouldRefresh) unawaited(wallet.refresh());
      return false;
    }

    if (!outcome.canPresentResult || !root.mounted) {
      Logging.instance.w(
        "Created ${terms.noun} ${result.slateId} after the flow closed.",
      );
      if (shouldRefresh) unawaited(wallet.refresh());
      return true;
    }

    await showSlatepackDialog(
      context: root.context,
      terms: terms,
      result: result,
      supportsEncryption: wallet.supportsSlatepackEncryption,
      formattedAmount: format(result.amount!),
      formattedFee: format(result.fee!),
      waitForDismissalAnimation: true,
    );
    if (!noteSaved &&
        root.mounted &&
        context.mounted &&
        isHostRouteCurrent(context, root)) {
      await showSlatepackOkDialog(
        context: root.context,
        title: "Local note not saved",
        message:
            "The transaction was created successfully, but its local "
            "note could not be saved.",
        waitForDismissalAnimation: shouldRefresh,
      );
    }
    if (shouldRefresh) unawaited(wallet.refresh());
    return true;
  }
}
