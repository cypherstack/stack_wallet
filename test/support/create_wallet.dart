import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';

CreateWallet createWalletWith(Wallet Function(WalletInfo info) create) =>
    ({
      required walletInfo,
      required mainDB,
      required secureStorageInterface,
      required nodeService,
      required prefs,
      mnemonic,
      mnemonicPassphrase,
      privateKey,
      viewOnlyData,
    }) async => create(walletInfo);
