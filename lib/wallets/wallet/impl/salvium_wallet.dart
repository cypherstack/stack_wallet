import 'package:isar_community/isar.dart';

import '../../../models/paymint/fee_object_model.dart';
import '../../../utilities/amount/amount.dart';
import '../../crypto_currency/crypto_currency.dart';
import '../../models/tx_data.dart';
import '../wallet.dart';
import '../wallet_mixin_interfaces/mnemonic_interface.dart';
import '../wallet_mixin_interfaces/view_only_option_interface.dart';

/// Salvium is no longer supported. Existing Salvium wallets are still loaded
/// so that their recovery phrase can be shown, but they cannot sync or send.
class SalviumWallet extends Wallet<Salvium>
    with MnemonicInterface<Salvium>, ViewOnlyOptionInterface<Salvium> {
  SalviumWallet(CryptoCurrencyNetwork network) : super(Salvium(network));

  static Never _unsupported() =>
      throw UnsupportedError("Salvium is no longer supported");

  @override
  FilterOperation? get changeAddressFilterOperation => null;

  @override
  FilterOperation? get receivingAddressFilterOperation => null;

  @override
  Future<void> checkSaveInitialReceivingAddress() async {}

  @override
  Future<bool> pingCheck() async => false;

  @override
  Future<void> updateNode() async {}

  @override
  Future<void> updateChainHeight() async {}

  @override
  Future<void> updateTransactions() async {}

  @override
  Future<bool> updateUTXOs() async => false;

  @override
  Future<void> updateBalance() async {}

  // Restoring a Stack backup only needs to put the recovery data back.
  @override
  Future<void> recover({required bool isRescan}) async {}

  @override
  Future<void> recoverViewOnly() async {}

  @override
  Future<FeeObject> get fees async => _unsupported();

  @override
  Future<Amount> estimateFeeFor(Amount amount, BigInt feeRate) async =>
      _unsupported();

  @override
  Future<TxData> prepareSend({required TxData txData}) async => _unsupported();

  @override
  Future<TxData> confirmSend({required TxData txData}) async => _unsupported();
}
