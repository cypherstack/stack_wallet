import 'package:nanodart/nanodart.dart';

import 'bip39_currency.dart';

abstract class NanoCurrency extends Bip39Currency {
  NanoCurrency(super.network);

  String get defaultRepresentative;

  int get nanoAccountType;

  /// SLIP-0044 coin type for the BIP39 derivation path m/44'/coin'/index'.
  int get bip44CoinType;

  @override
  bool get hasMnemonicPassphraseSupport => false;

  @override
  int get targetBlockTimeSeconds => 1; // TODO: Verify this

  @override
  bool get hasBuySupport => false;

  @override
  bool get torSupport => true;

  @override
  int get defaultSeedPhraseLength => 24;

  @override
  List<int> get possibleMnemonicLengths => [defaultSeedPhraseLength, 12];

  @override
  bool validateAddress(String address) =>
      NanoAccounts.isValid(nanoAccountType, address);

  @override
  String get genesisHash =>
      throw UnimplementedError("Not used in nano based coins");
}
