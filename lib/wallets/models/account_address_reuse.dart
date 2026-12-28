import '../isar/models/wallet_info.dart';

/// Only the original account inherits a wallet's pre-accounts opt-in.
/// Like the other preferences in WalletInfo, this survives an encrypted backup.
String accountReuseKey(String id) => id == '0'
    ? WalletInfoKeys.reuseAddress
    : '${WalletInfoKeys.reuseAddress}.$id';
