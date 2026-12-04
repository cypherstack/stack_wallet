import 'zcash_account_session.dart';
import 'zcash_send.dart';

typedef ZcashDatabaseCall = Future<Map<String, Object?>> Function(
  Map<String, Object?> request,
);

/// The database checked the inputs and cannot replay this transaction now.
/// Keep its reservation in case the chain changes again.
class ZcashReplayIneligible implements Exception {
  const ZcashReplayIneligible();
}

/// A process restart loses the authority to report a definitive first refusal.
/// The wallet retains its spend and the original wire encoding in that case.
Future<ZcashSubmissionAcknowledgement> submitZcashDelivery({
  required ZcashDatabaseCall invoke,
  required String txid,
  required Future<void>? Function() checkNetwork,
  required void Function() check,
  required Future<ZcashSubmissionAcknowledgement> Function(String) submit,
  bool retry = false,
  bool migration = false,
  String? token,
  String? raw,
}) async {
  final identity = {'op': 'delivery', 'txid': txid};
  final Map<String, Object?> delivery;
  try {
    delivery = await invoke({
      ...identity,
      'action': 'begin',
      'retry': retry,
      'migration': migration,
      if (!retry && token != null) 'token': token,
      'hex': ?raw,
    });
  } catch (_) {
    // A lost response is not a failed commit. Only a definitive negative
    // answer from this wallet can release a first, unsubmitted reservation.
    if (!retry && token != null) {
      final state = await invoke({...identity, 'action': 'status'});
      if (state['delivery_status'] == 'absent') {
        throw const ZcashNotSubmittedException(
          'The proposal is no longer current. Prepare it again.',
        );
      }
    }
    rethrow;
  }
  if (retry && delivery['replay_ineligible'] == true) {
    throw const ZcashReplayIneligible();
  }
  final bytes = delivery['hex']! as String;
  final attempt = delivery['attempt']! as String;
  Future<void> finish(String action) async {
    await invoke({...identity, 'action': action, 'attempt': attempt});
  }

  late final ZcashSubmissionAcknowledgement response;
  try {
    if (raw != null && bytes != raw.toLowerCase()) {
      throw StateError('Wallet returned a different transaction');
    }
    try {
      final network = checkNetwork();
      if (network != null) await network;
    } catch (_) {
      throw const ZcashNotSubmittedException(
        'The Wi-Fi connection could not be confirmed',
      );
    }
    check();
    response = await submit(bytes);
  } catch (error) {
    if (error is ZcashBroadcastRejectedException &&
        ZcashProductionWalletSendService.nodeHasIt(error)) {
      await finish('accepted');
    } else if (delivery['initial'] == true &&
        (error is ZcashNotSubmittedException ||
            error is ZcashBroadcastRejectedException)) {
      await finish('refused');
    } else {
      await finish('unknown');
    }
    rethrow;
  }
  await finish('accepted');
  return response;
}
