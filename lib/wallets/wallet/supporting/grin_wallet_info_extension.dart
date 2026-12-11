import 'dart:convert';

import 'package:isar_community/isar.dart';

import '../../isar/models/wallet_info.dart';

extension GrinWalletInfoExtension on WalletInfo {
  GrinWalletData? get grinData {
    final data = otherData[WalletInfoKeys.grinData];
    if (data is! String) return null;
    try {
      return GrinWalletData.fromMap(
        Map<String, dynamic>.from(jsonDecode(data) as Map),
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> updateGrinData({
    required GrinWalletData grinData,
    required Isar isar,
  }) async {
    await updateOtherData(
      newEntries: {WalletInfoKeys.grinData: jsonEncode(grinData.toMap())},
      isar: isar,
    );
  }
}

/// Grin state Stack keeps beside the native wallet.
class GrinWalletData {
  const GrinWalletData({
    required this.creationHeight,
    this.pendingScanFrom,
    this.logEpoch,
  });

  /// The height the wallet was created or restored from.
  final int creationHeight;

  /// Where an unfinished scan resumes, or null when none is pending.
  final int? pendingScanFrom;

  /// A random tag of the native wallet, new each time it is created. The
  /// txids of log entries without a slate include it, because a new wallet
  /// numbers its log from zero: a note on an entry of an earlier wallet
  /// must not land on whatever the new one numbers the same.
  final String? logEpoch;

  Map<String, dynamic> toMap() => {
    "creationHeight": creationHeight,
    "pendingScanFrom": pendingScanFrom,
    "logEpoch": logEpoch,
  };

  factory GrinWalletData.fromMap(Map<String, dynamic> map) => GrinWalletData(
    creationHeight: map["creationHeight"] as int,
    pendingScanFrom: map["pendingScanFrom"] as int?,
    logEpoch: map["logEpoch"] as String?,
  );

  GrinWalletData withPendingScanFrom(int? height) => GrinWalletData(
    creationHeight: creationHeight,
    pendingScanFrom: height,
    logEpoch: logEpoch,
  );

  GrinWalletData withLogEpoch(String epoch) => GrinWalletData(
    creationHeight: creationHeight,
    pendingScanFrom: pendingScanFrom,
    logEpoch: epoch,
  );

  @override
  String toString() =>
      "GrinWalletData(creationHeight: $creationHeight, "
      "pendingScanFrom: $pendingScanFrom, "
      "logEpoch: $logEpoch)";
}
