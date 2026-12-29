import 'package:coinlib_flutter/coinlib_flutter.dart' as coinlib;

import '../../../models/isar/models/blockchain_data/address.dart';
import '../../../models/node_model.dart';
import '../../../utilities/amount/amount.dart';
import '../../../utilities/default_nodes.dart';
import '../../../utilities/enums/derive_path_type_enum.dart';
import '../crypto_currency.dart';
import '../interfaces/electrumx_currency_interface.dart';
import '../intermediate/bip39_hd_currency.dart';

class Bdlxs extends Bip39HDCurrency with ElectrumXCurrencyInterface {
  Bdlxs(super.network) {
    if (network != CryptoCurrencyNetwork.main) {
      throw UnsupportedError("Unsupported network: $network");
    }
  }

  @override
  String get identifier => mainNetId;

  @override
  String get mainNetId => "bdlxs";

  @override
  String get prettyName => "BDLXS";

  @override
  String get uriScheme => "bdlxs";

  @override
  String get ticker => "BXL";

  @override
  bool get torSupport => true;

  @override
  List<DerivePathType> get supportedDerivationPathTypes => [
    DerivePathType.bip84,
  ];

  @override
  String constructDerivePath({
    required DerivePathType derivePathType,
    int account = 0,
    required int chain,
    required int index,
  }) {
    if (derivePathType != DerivePathType.bip84) {
      throw UnsupportedError("DerivePathType $derivePathType not supported");
    }

    // The official wallet uses the ASCII value of BXL as its coin type.
    return "m/84'/4347980'/$account'/$chain/$index";
  }

  // Use the P2PKH dust threshold as a common limit for all output types.
  @override
  Amount get dustLimit =>
      Amount(rawValue: BigInt.from(546), fractionDigits: fractionDigits);

  @override
  String get genesisHash =>
      "00000000bc5af3eaeb3645bd8112dfcd58c3b6ef57817a5adf18a9829cdd267e";

  @override
  ({coinlib.Address address, AddressType addressType}) getAddressForPublicKey({
    required coinlib.ECPublicKey publicKey,
    required DerivePathType derivePathType,
  }) {
    if (derivePathType != DerivePathType.bip84) {
      throw UnsupportedError("DerivePathType $derivePathType not supported");
    }

    return (
      address: coinlib.P2WPKHAddress.fromPublicKey(
        publicKey,
        hrp: networkParams.bech32Hrp,
      ),
      addressType: AddressType.p2wpkh,
    );
  }

  @override
  int get minConfirms => 30;

  @override
  int get minCoinbaseConfirms => 100;

  @override
  coinlib.Network get networkParams => coinlib.Network(
    wifPrefix: 0xb5,
    p2pkhPrefix: 0x35,
    p2shPrefix: 0x49,
    privHDPrefix: 0x0488ade4,
    pubHDPrefix: 0x0488b21e,
    bech32Hrp: "bxl",
    messagePrefix: '\x18Bitcoin Signed Message:\n',
    minFee: BigInt.one,
    minOutput: dustLimit.raw,
    feePerKb: defaultFeeRate,
  );

  @override
  bool validateAddress(String address) => getAddressType(address) != null;

  @override
  AddressType? getAddressType(String address) {
    try {
      return switch (coinlib.Address.fromString(address, networkParams)) {
        coinlib.P2PKHAddress() => AddressType.p2pkh,
        coinlib.P2SHAddress() || coinlib.P2WSHAddress() => AddressType.p2sh,
        coinlib.P2WPKHAddress() => AddressType.p2wpkh,
        // Taproot and later witness versions are unsupported.
        _ => null,
      };
    } catch (_) {
      return null;
    }
  }

  @override
  NodeModel defaultNode({required bool isPrimary}) => NodeModel(
    host: "mine.bdl-pool.com",
    port: 22045,
    name: DefaultNodes.defaultName,
    id: DefaultNodes.buildId(this),
    useSSL: true,
    enabled: true,
    coinName: identifier,
    isFailover: true,
    isDown: false,
    torEnabled: true,
    clearnetEnabled: true,
    isPrimary: isPrimary,
  );

  @override
  int get defaultSeedPhraseLength => 24;

  @override
  int get fractionDigits => 8;

  @override
  bool get hasBuySupport => false;

  @override
  bool get hasMnemonicPassphraseSupport => true;

  @override
  List<int> get possibleMnemonicLengths => [defaultSeedPhraseLength, 12];

  @override
  AddressType get defaultAddressType => AddressType.p2wpkh;

  @override
  BigInt get satsPerCoin => BigInt.from(100000000);

  @override
  int get targetBlockTimeSeconds => 60;

  @override
  DerivePathType get defaultDerivePathType => DerivePathType.bip84;

  @override
  Uri defaultBlockExplorer(String txid) =>
      Uri.https("bdl-pool.com", "/").replace(fragment: "tx/$txid");

  @override
  int get transactionVersion => 2;

  @override
  BigInt get defaultFeeRate => BigInt.from(1000);
}
