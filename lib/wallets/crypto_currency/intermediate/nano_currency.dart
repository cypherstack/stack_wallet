import 'package:nanodart/nanodart.dart';

import 'bip39_currency.dart';

abstract class NanoCurrency extends Bip39Currency {
  NanoCurrency(super.network);

  String get defaultRepresentative;

  int get nanoAccountType;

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

  // nanodart reads the mnemonic as the raw 32 byte seed, so only 24 words
  // can derive keys.
  @override
  List<int> get possibleMnemonicLengths => [defaultSeedPhraseLength];

  @override
  bool validateAddress(String address) =>
      NanoAccounts.isValid(nanoAccountType, address);

  @override
  String get genesisHash =>
      throw UnimplementedError("Not used in nano based coins");
}
