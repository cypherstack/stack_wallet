import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/utilities/default_nodes.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

void main() {
  final mainnet = Zcash(CryptoCurrencyNetwork.main);
  final testnet = Zcash(CryptoCurrencyNetwork.test);
  final regtest = Zcash.regtest();

  test('each network has its own identity', () {
    expect([mainnet, testnet, regtest].map((coin) => coin.identifier), [
      'zcash',
      'zcashTestNet',
      'zcashRegtest',
    ]);
    expect(
      [mainnet, testnet, regtest].map((coin) => coin.nativeNetwork),
      zcash.ZcashNetwork.values,
    );
    expect([mainnet, testnet, regtest].map((coin) => coin.mainNetId).toSet(), {
      'zcash',
    });
  });

  test('regtest is a test network that is not testnet', () {
    expect(regtest.network, CryptoCurrencyNetwork.test);
    expect(regtest, isNot(testnet));
    expect(regtest.hashCode, isNot(testnet.hashCode));
    expect(regtest, Zcash.regtest());
    expect(testnet, Zcash(CryptoCurrencyNetwork.test));
    expect({mainnet, testnet, regtest, Zcash.regtest()}, hasLength(3));
  });

  test('other Stack Wallet networks are refused', () {
    expect(() => Zcash(CryptoCurrencyNetwork.stage), throwsArgumentError);
    expect(() => Zcash(CryptoCurrencyNetwork.test4), throwsArgumentError);
  });

  test('default nodes are lightwalletd endpoints for the right chain', () {
    final nodes = {
      for (final coin in [mainnet, testnet, regtest])
        coin: coin.defaultNode(isPrimary: true),
    };

    expect(
      nodes.values.map((node) => '${node.host}:${node.port} ${node.useSSL}'),
      [
        'zec.rocks:443 true',
        'testnet.zec.rocks:443 true',
        '127.0.0.1:9067 false',
      ],
    );
    for (final MapEntry(key: coin, value: node) in nodes.entries) {
      expect(node.coinName, coin.identifier);
      expect(node.id, DefaultNodes.buildId(coin));
      expect(node.isPrimary, isTrue);
      expect(node.clearnetEnabled, isTrue);
      expect(node.torEnabled, isFalse);
    }
    expect(mainnet.torSupport, isFalse);
  });

  test('mainnet and testnet transactions have an explorer', () {
    const txid =
        '0123456789abcdef0123456789abcdef'
        '0123456789abcdef0123456789abcdef';

    expect(
      mainnet.defaultBlockExplorer(txid),
      Uri.https('mainnet.zcashexplorer.app', '/transactions/$txid'),
    );
    expect(
      testnet.defaultBlockExplorer(txid),
      Uri.https('testnet.zcashexplorer.app', '/transactions/$txid'),
    );
    expect(() => regtest.defaultBlockExplorer(txid), throwsUnsupportedError);
  });
}
