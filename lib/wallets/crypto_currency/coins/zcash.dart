import 'package:meta/meta.dart';
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

import '../../../models/isar/models/blockchain_data/address.dart';
import '../../../models/node_model.dart';
import '../../../utilities/default_nodes.dart';
import '../../../utilities/enums/derive_path_type_enum.dart';
import '../crypto_currency.dart';
import '../intermediate/bip39_currency.dart';

class Zcash extends Bip39Currency {
  /// The tests of the wallet run on short chains, which name their own
  /// [saplingActivationHeight].
  Zcash(super.network, {@visibleForTesting int? saplingActivationHeight}) {
    switch (network) {
      case CryptoCurrencyNetwork.main:
        _identifier = 'zcash';
        _prettyName = 'Zcash';
        _ticker = 'ZEC';
        nativeNetwork = zcash.ZcashNetwork.mainnet;
        this.saplingActivationHeight = saplingActivationHeight ?? 419200;
      case CryptoCurrencyNetwork.test:
        _identifier = 'zcashTestNet';
        _prettyName = 'tZcash';
        _ticker = 'tZEC';
        nativeNetwork = zcash.ZcashNetwork.testnet;
        this.saplingActivationHeight = saplingActivationHeight ?? 280000;
      default:
        throw ArgumentError.value(network, 'network', 'Unsupported network');
    }
  }

  /// A local regtest chain, for tests that drive a real node. Stack Wallet
  /// has no regtest network of its own, so this is a test network with
  /// regtest's address encodings and consensus rules.
  @visibleForTesting
  Zcash.regtest() : super(CryptoCurrencyNetwork.test) {
    _identifier = 'zcashRegtest';
    _prettyName = 'Zcash Regtest';
    _ticker = 'rZEC';
    nativeNetwork = zcash.ZcashNetwork.regtest;
    saplingActivationHeight = 1;
  }

  late final String _identifier;
  late final String _prettyName;
  late final String _ticker;

  /// The network as the Zcash backend names it.
  late final zcash.ZcashNetwork nativeNetwork;

  /// The height Sapling activated at. A wallet holds nothing older. It is not
  /// read from the node, which can leave it out.
  late final int saplingActivationHeight;

  // Regtest shares Stack Wallet's test network with testnet, so the base
  // comparison by type and network would make the two equal.
  @override
  bool operator ==(Object other) =>
      other is Zcash && other.nativeNetwork == nativeNetwork;

  @override
  int get hashCode => Object.hash(Zcash, nativeNetwork);

  @override
  String get identifier => _identifier;

  @override
  String get mainNetId => 'zcash';

  @override
  String get prettyName => _prettyName;

  @override
  String get ticker => _ticker;

  @override
  String get uriScheme => 'zcash';

  @override
  int get minConfirms => 1;

  @override
  int get minCoinbaseConfirms => 100;

  @override
  String get genesisHash => throw UnimplementedError('Not used for Zcash');

  /// Whether [address] is one this wallet can pay: a Unified, Sapling or
  /// transparent address of this network. Sprout and TEX addresses decode,
  /// but a shielded payment cannot go to them.
  @override
  bool validateAddress(String address) => getAddressType(address) != null;

  @override
  AddressType? getAddressType(String address) {
    try {
      return switch (zcash
          .decodeNativeAddress(address: address, network: nativeNetwork)
          .receiverType) {
        zcash.ZcashAddressReceiverType.unified => AddressType.zcashUnified,
        zcash.ZcashAddressReceiverType.sapling => AddressType.zcashSapling,
        zcash.ZcashAddressReceiverType.p2pkh => AddressType.p2pkh,
        zcash.ZcashAddressReceiverType.p2sh => AddressType.p2sh,
        _ => null,
      };
    } on StateError {
      return null;
    } on FormatException {
      return null;
    }
  }

  @override
  NodeModel defaultNode({required bool isPrimary}) {
    final (host, port, useSSL) = switch (nativeNetwork) {
      zcash.ZcashNetwork.mainnet => ('zec.rocks', 443, true),
      zcash.ZcashNetwork.testnet => ('testnet.zec.rocks', 443, true),
      zcash.ZcashNetwork.regtest => ('127.0.0.1', 9067, false),
    };
    return NodeModel(
      host: host,
      port: port,
      name: DefaultNodes.defaultName,
      id: DefaultNodes.buildId(this),
      useSSL: useSSL,
      enabled: true,
      coinName: identifier,
      isFailover: true,
      isDown: false,
      torEnabled: true,
      clearnetEnabled: true,
      isPrimary: isPrimary,
    );
  }

  // With Tor in use, the lightwalletd connection goes through Tor's SOCKS5
  // proxy, which also resolves the node's name.
  @override
  bool get torSupport => true;

  @override
  int get defaultSeedPhraseLength => 24;

  @override
  int get fractionDigits => 8;

  @override
  bool get hasBuySupport => false;

  @override
  bool get hasMnemonicPassphraseSupport => true;

  @override
  List<int> get possibleMnemonicLengths => const [12, 15, 18, 21, 24];

  @override
  AddressType get defaultAddressType => AddressType.zcashUnified;

  @override
  BigInt get satsPerCoin => BigInt.from(100000000);

  @override
  int get targetBlockTimeSeconds => 75;

  @override
  DerivePathType get defaultDerivePathType => throw UnsupportedError(
    'Zcash does not use a Bitcoin-style derivation path selector',
  );

  @override
  Uri defaultBlockExplorer(String txid) => switch (nativeNetwork) {
    zcash.ZcashNetwork.mainnet => Uri.https(
      'mainnet.zcashexplorer.app',
      '/transactions/$txid',
    ),
    zcash.ZcashNetwork.testnet => Uri.https(
      'testnet.zcashexplorer.app',
      '/transactions/$txid',
    ),
    zcash.ZcashNetwork.regtest => throw UnsupportedError(
      'Zcash regtest transactions do not have a public block explorer',
    ),
  };

  /// A height to restore a wallet made on [date] from. It errs low: a restore
  /// from too early a height takes longer, one from too late a height misses
  /// funds.
  ///
  /// Mainnet blocks come every 150 seconds before Blossom, every 75 seconds
  /// after it and every 25 seconds after NU7. The estimate counts them from
  /// the nearest of those upgrades to a week before [date]. Since NU7 it
  /// counts one every 30 seconds: the chain has no pace on record there yet,
  /// and counted at its target, a pace a tenth slower would put the estimate
  /// above the wallet's first block within three months. Testnet blocks
  /// keep no such pace, so a testnet restore from a date starts at Sapling
  /// activation, as does one from a date before it.
  int restoreHeightFromDate(DateTime date) {
    if (nativeNetwork != zcash.ZcashNetwork.mainnet) {
      return saplingActivationHeight;
    }
    // Each upgrade is put at the start of the day after its first block, so
    // that the estimate errs low.
    const blossomHeight = 653600;
    final blossom = DateTime.utc(2019, 12, 12);
    const nu7Height = 3543405;
    final nu7 = DateTime.utc(2026, 11, 6);
    final day = date.subtract(const Duration(days: 7));
    final int height;
    if (day.isBefore(blossom)) {
      height = blossomHeight - (blossom.difference(day).inSeconds / 150).ceil();
    } else if (day.isBefore(nu7)) {
      // The 75-second blocks at the pace the chain kept between the two.
      height =
          blossomHeight +
          (nu7Height - blossomHeight) *
              day.difference(blossom).inSeconds ~/
              nu7.difference(blossom).inSeconds;
    } else {
      height = nu7Height + day.difference(nu7).inSeconds ~/ 30;
    }
    return height < saplingActivationHeight ? saplingActivationHeight : height;
  }
}
