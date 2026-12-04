import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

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
  /// recorded them.
  Future<List<zcash.ZcashWalletSend>> loadSends() async {
    final reply = await readOperation('sends');
    return reply == null ? const [] : zcash.ZcashWalletSend.listFromJson(reply);
  }
}
