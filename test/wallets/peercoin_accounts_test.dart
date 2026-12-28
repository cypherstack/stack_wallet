import 'package:stackwallet/utilities/enums/derive_path_type_enum.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/wallet/impl/peercoin_wallet.dart';

import 'derivative_fixture.dart';

class _Wallet extends PeercoinWallet<Peercoin> with TestDerivative<Peercoin> {
  _Wallet() : super(CryptoCurrencyNetwork.main);
}

// Independent bip_utils BIP32 script hashes for m/purpose'/6'/1'/0/2.
void main() => verifyDerivative(_Wallet.new, {
  DerivePathType.bip44:
      '143b631200d13afa2ae2513e1200a384685c18337be15961acbd07905b8ad4ea',
  DerivePathType.bip84:
      'dda78523b1146c467844b92de38855a139b1a1db807c62d87431b15d5da7bbd4',
});
