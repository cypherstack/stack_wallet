import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

import 'zcash_database_delivery.dart';
import 'zcash_wallet_persistence.dart';

final class ZcashEncryptedPendingSendStore extends ZcashWalletDatabase {
  ZcashEncryptedPendingSendStore({
    required super.path,
    required super.walletId,
    required super.network,
    required super.accountFingerprint,
    required super.secureStorage,
    super.regtestNu63ActivationHeight,
  });

  @override
  String get kind => 'pending';

  /// The sends the wallet submitted, mined ones included, as its database
  /// recorded them. [database] stands in for it.
  Future<List<zcash.ZcashWalletSend>> loadSends([
    ZcashDatabaseCall? database,
  ]) async {
    final reply = database == null
        ? await readOperation('sends')
        : await database({'op': 'sends'});
    return reply == null ? const [] : zcash.ZcashWalletSend.listFromJson(reply);
  }
}
