import '../../../models/isar/models/blockchain_data/address.dart';
import '../../../models/node_model.dart';
import '../../../utilities/default_nodes.dart';
import '../../../utilities/enums/derive_path_type_enum.dart';
import '../../../wl_gen/interfaces/lib_xelis_interface.dart';
import '../crypto_currency.dart';
import '../intermediate/electrum_currency.dart';

class Xelis extends ElectrumCurrency {
  Xelis(super.network) {
    _idMain = "xelis";
    _uriScheme = "xelis";
    switch (network) {
      case CryptoCurrencyNetwork.main:
        _id = _idMain;
        _name = "Xelis";
        _ticker = "XEL";
      case CryptoCurrencyNetwork.test:
        _id = "xelisTestNet";
        _name = "tXelis";
        _ticker = "XET";
      case CryptoCurrencyNetwork.stage:
        _id = "xelisStageNet";
        _name = "sXelis";
        _ticker = "XET";
      default:
        throw Exception("Unsupported network: $network");
    }
  }

  late final String _id;
  @override
  String get identifier => _id;

  late final String _idMain;
  @override
  String get mainNetId => _idMain;

  late final String _name;
  @override
  String get prettyName => _name;

  late final String _uriScheme;
  @override
  String get uriScheme => _uriScheme;

  late final String _ticker;
  @override
  String get ticker => _ticker;

  @override
  NodeModel defaultNode({required bool isPrimary}) {
    switch (network) {
      case CryptoCurrencyNetwork.main:
        return NodeModel(
          host: "us-node.xelis.io",
          port: 443,
          name: DefaultNodes.defaultName,
          id: DefaultNodes.buildId(this),
          useSSL: true,
          enabled: true,
          coinName: identifier,
          isFailover: true,
          isDown: false,
          torEnabled: false,
          clearnetEnabled: true,
          isPrimary: isPrimary,
        );

      case CryptoCurrencyNetwork.test:
        return NodeModel(
          host: "testnet-node.xelis.io",
          port: 443,
          name: DefaultNodes.defaultName,
          id: DefaultNodes.buildId(this),
          useSSL: true,
          enabled: true,
          coinName: identifier,
          isFailover: true,
          isDown: false,
          torEnabled: false,
          clearnetEnabled: true,
          isPrimary: isPrimary,
        );

      case CryptoCurrencyNetwork.stage:
        return NodeModel(
          host: "stagenet-node.xelis.io",
          port: 443,
          name: DefaultNodes.defaultName,
          id: DefaultNodes.buildId(this),
          useSSL: true,
          enabled: true,
          coinName: identifier,
          isFailover: true,
          isDown: false,
          torEnabled: false,
          clearnetEnabled: true,
          isPrimary: isPrimary,
        );

      default:
        throw Exception("Unsupported network: $network");
    }
  }

  @override
  int get minConfirms => 1;

  @override
  bool get torSupport => false;

  @override
  bool get appliesNodeTorSettings => false;

  @override
  bool validateAddress(String address) {
    try {
      return libXelis.isAddressValid(address: address, network: network);
    } catch (_) {
      return false;
    }
  }

  @override
  String get genesisHash => throw UnimplementedError();

  @override
  int get defaultSeedPhraseLength => 25;

  @override
  int get fractionDigits => 8;

  @override
  bool get hasBuySupport => false;

  @override
  bool get hasMnemonicPassphraseSupport => false;

  @override
  List<int> get possibleMnemonicLengths => [defaultSeedPhraseLength];

  @override
  AddressType get defaultAddressType => defaultDerivePathType.getAddressType();

  @override
  BigInt get satsPerCoin => BigInt.from(10).pow(fractionDigits);

  @override
  int get targetBlockTimeSeconds => 15;

  @override
  DerivePathType get defaultDerivePathType => DerivePathType.xelis;

  @override
  Uri defaultBlockExplorer(String txid) {
    switch (network) {
      case CryptoCurrencyNetwork.main:
        return Uri.parse("https://explorer.xelis.io/tx/$txid");
      case CryptoCurrencyNetwork.test:
        return Uri.parse("https://testnet-explorer.xelis.io/tx/$txid");
      case CryptoCurrencyNetwork.stage:
        return Uri.parse("https://stagenet-explorer.xelis.io/tx/$txid");
      default:
        throw Exception(
          "Unsupported network for defaultBlockExplorer(): $network",
        );
    }
  }

  @override
  AddressType? getAddressType(String address) {
    if (validateAddress(address)) {
      return AddressType.xelis;
    }
    return null;
  }
}
