import 'package:stackwallet/utilities/enums/derive_path_type_enum.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/wallet/impl/dogecoin_wallet.dart';

import 'derivative_fixture.dart';

class _Wallet extends DogecoinWallet<Dogecoin> with TestDerivative<Dogecoin> {
  _Wallet() : super(CryptoCurrencyNetwork.main);
}

// Independent bip_utils BIP32 script hashes for m/purpose'/3'/1'/0/2.
void main() => verifyDerivative(_Wallet.new, {
  DerivePathType.bip44:
      'c9d5c51740074365b3ed8f544df4bb6968a5d758dee6c1b745a8823338010b35',
});
