import 'package:stackwallet/utilities/enums/derive_path_type_enum.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/wallet/impl/dash_wallet.dart';

import 'derivative_fixture.dart';

class _Wallet extends DashWallet<Dash> with TestDerivative<Dash> {
  _Wallet() : super(CryptoCurrencyNetwork.main);
}

// Independent bip_utils BIP32 script hashes for m/purpose'/5'/1'/0/2.
void main() => verifyDerivative(_Wallet.new, {
  DerivePathType.bip44:
      'cca328f09cb3597b121cfe2e8a357cf01c014f9095c757e4298099823da7039d',
});
