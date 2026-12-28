import 'package:stackwallet/utilities/enums/derive_path_type_enum.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/wallet/impl/fact0rn_wallet.dart';

import 'derivative_fixture.dart';

class _Wallet extends Fact0rnWallet<Fact0rn> with TestDerivative<Fact0rn> {
  _Wallet() : super(CryptoCurrencyNetwork.main);
}

// Independent bip_utils BIP32 script hashes for m/purpose'/42069'/1'/0/2.
void main() => verifyDerivative(_Wallet.new, {
  DerivePathType.bip84:
      'e23f114083b3e072270b69e9cdbccf9c5f65977df02f4c4ff21c4ce5b2f9ec41',
});
