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
      expect(node.torEnabled, isTrue);
    }
    expect(mainnet.torSupport, isTrue);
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

  group('a restore from a date', () {
    test('starts no later than the chain was on the day after an upgrade, '
        'and not much earlier', () {
      const blocksIn10Days = 10 * 24 * 3600 ~/ 75;
      for (final (date, height) in [
        (DateTime.utc(2019, 12, 12), 653600), // Blossom
        (DateTime.utc(2020, 11, 19), 1046400), // Canopy
        (DateTime.utc(2022, 6, 1), 1687104), // NU5
        (DateTime.utc(2024, 11, 24), 2726400), // NU6
        (DateTime.utc(2026, 11, 6), 3543405), // NU7
      ]) {
        final estimate = mainnet.restoreHeightFromDate(date);
        expect(estimate, lessThanOrEqualTo(height), reason: '$date');
        expect(estimate, greaterThan(height - blocksIn10Days), reason: '$date');
      }
    });

    test('counts the 25-second blocks after NU7 at a slower pace, so that '
        'a chain behind its target is not overshot', () {
      final day = DateTime.utc(2027, 3, 1);
      expect(
        mainnet.restoreHeightFromDate(day.add(const Duration(days: 1))) -
            mainnet.restoreHeightFromDate(day),
        24 * 3600 ~/ 30,
      );
      // A chain a tenth slower than its target for a year has more blocks
      // than the estimate counts.
      final nu7 = DateTime.utc(2026, 11, 6);
      final yearOn = DateTime.utc(2027, 11, 6);
      expect(
        mainnet.restoreHeightFromDate(yearOn),
        lessThan(3543405 + yearOn.difference(nu7).inSeconds ~/ 27.5),
      );
    });

    test('never starts before Sapling activation', () {
      expect(mainnet.saplingActivationHeight, 419200);
      expect(mainnet.restoreHeightFromDate(DateTime.utc(2016, 10, 28)), 419200);
      expect(mainnet.restoreHeightFromDate(DateTime.utc(2018, 11, 1)), 419200);
      expect(
        mainnet.restoreHeightFromDate(DateTime.utc(2019, 6, 1)),
        greaterThan(419200),
      );
    });

    test('on testnet and regtest, starts at Sapling activation', () {
      final date = DateTime.utc(2026, 12, 1);
      expect(testnet.restoreHeightFromDate(date), 280000);
      expect(regtest.restoreHeightFromDate(date), 1);
    });
  });
}
