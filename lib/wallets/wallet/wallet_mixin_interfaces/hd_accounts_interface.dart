import '../../../models/isar/models/blockchain_data/address.dart';
import 'accounts_interface.dart';

/// Each HD account retains its own cursor per address format and chain.
abstract interface class HDAccountsInterface implements AccountsInterface {
  bool get isPrimarySource;

  Future<Address> typedReceivingAddress(
    WalletAccountRef account,
    AddressType type,
  );
}
