import 'package:nanodart/nanodart.dart';

import 'bip39_currency.dart';

abstract class NanoCurrency extends Bip39Currency {
  NanoCurrency(super.network);

  String get defaultRepresentative;

  int get nanoAccountType;

  /// SLIP-0044 coin type for the BIP39 path m/44'/coin'/index'.
  int get bip44CoinType;

  // Only BIP39 derivation uses it. See NanoDerivation.
  @override
  bool get hasMnemonicPassphraseSupport => true;

  @override
  int get targetBlockTimeSeconds => 1; // TODO: Verify this

  @override
  bool get hasBuySupport => false;

  @override
  bool get torSupport => true;

  @override
  int get defaultSeedPhraseLength => 24;

  // 24 words can be either scheme; every other length is BIP39.
  @override
  List<int> get possibleMnemonicLengths => [
    defaultSeedPhraseLength,
    12,
    15,
    18,
    21,
  ];

  @override
  bool validateAddress(String address) =>
      NanoAccounts.isValid(nanoAccountType, address);

  @override
  String get genesisHash =>
      throw UnimplementedError("Not used in nano based coins");
}
