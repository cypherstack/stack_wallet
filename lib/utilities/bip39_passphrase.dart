import 'package:unorm_dart/unorm_dart.dart' as unorm;

/// The text to hash into a BIP39 seed for [passphrase].
///
/// BIP39 hashes the NFKD form of the passphrase. The bip39 package hashes it
/// as given, and Stack Wallet passed it through unchanged until wallets
/// started carrying `WalletInfoKeys.bip39PassphraseNfkd`. A passphrase with a
/// precomposed character (é as U+00E9), a ligature, or a full width form
/// therefore gave other addresses than Electrum, Sparrow, Trezor or Ledger.
/// [nfkd] is false for wallets made that way, so their addresses stay put.
String bip39SeedPassphrase(String passphrase, {required bool nfkd}) =>
    nfkd ? unorm.nfkd(passphrase) : passphrase;

/// Whether old and standard derivation differ for [passphrase].
bool bip39PassphraseChangesUnderNfkd(String passphrase) =>
    unorm.nfkd(passphrase) != passphrase;
