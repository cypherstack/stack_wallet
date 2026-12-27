import 'package:flutter_test/flutter_test.dart';
import 'package:grin_native/grin_native.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/address.dart';
import 'package:stackwallet/pages/exchange_view/choose_address_from_stack_view.dart';
import 'package:stackwallet/wallets/crypto_currency/coins/grin_checkpoints.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';

import '../support/grin_fakes.dart';

void main() {
  final backend = FakeGrinBackend();
  final main = Grin(CryptoCurrencyNetwork.main, addressBackend: backend);
  final test_ = Grin(CryptoCurrencyNetwork.test, addressBackend: backend);

  test('fields', () {
    expect(main.identifier, 'grin');
    expect(test_.identifier, 'grinTestNet');
    expect(main.mainNetId, 'grin');
    expect(test_.mainNetId, 'grin');
    expect(main.ticker, 'GRIN');
    expect(test_.ticker, 'tGRIN');
    expect(main.prettyName, 'Grin');
    expect(main.uriScheme, 'grin');
    expect(main.minConfirms, 10);
    expect(main.minCoinbaseConfirms, 1441);
    expect(main.fractionDigits, 9);
    expect(main.satsPerCoin, BigInt.from(1000000000));
    expect(main.defaultSeedPhraseLength, 24);
    expect(main.possibleMnemonicLengths, [24, 12]);
    expect(main.hasMnemonicPassphraseSupport, isFalse);
    expect(main.hasBuySupport, isFalse);
    expect(main.torSupport, isTrue);
    expect(main.defaultAddressType, AddressType.mimbleWimble);
    expect(main.grinNetwork, GrinNetwork.mainnet);
    expect(test_.grinNetwork, GrinNetwork.testnet);
    expect(() => main.defaultDerivePathType, throwsUnsupportedError);
    expect(() => main.defaultBlockExplorer('x'), throwsUnsupportedError);
    expect(() => Grin(CryptoCurrencyNetwork.stage), throwsException);
  });

  test('default nodes, including testnet, never throw', () {
    final m = main.defaultNode(isPrimary: false);
    expect(m.host, 'https://grin.stackwallet.com');
    expect(m.port, 3413);
    expect(m.useSSL, isTrue);
    expect(m.torEnabled && m.clearnetEnabled, isTrue);
    expect(m.isPrimary, isFalse, reason: 'isPrimary is passed through');
    expect(m.nodeApiSecret, isNull);
    expect(main.defaultNode(isPrimary: true).isPrimary, isTrue);

    final t = test_.defaultNode(isPrimary: true);
    expect(t.host, 'http://127.0.0.1');
    expect(t.port, 13413);
    expect(t.useSSL, isFalse);
    expect(t.coinName, 'grinTestNet');
  });

  test('validateAddress uses the backend and rejects the other network', () {
    expect(main.validateAddress('grin1abc'), isTrue);
    expect(main.validateAddress('tgrin1abc'), isFalse);
    expect(test_.validateAddress('tgrin1abc'), isTrue);
    expect(main.validateAddress('http://x.onion'), isTrue);
    expect(main.validateAddress('https://wallet.example'), isTrue);
    expect(main.validateAddress('nonsense'), isFalse);
    expect(main.addressKind('grin1abc'), GrinAddressKind.slatepack);
    expect(main.addressKind('nonsense'), isNull);
    expect(main.getAddressType('grin1abc'), AddressType.mimbleWimble);
    expect(main.getAddressType('nonsense'), isNull);
  });

  test('validateAddress is false when the native library is missing', () {
    final throwing = Grin(
      CryptoCurrencyNetwork.main,
      addressBackend: _ThrowingBackend(),
    );
    expect(throwing.validateAddress('grin1abc'), isFalse);
  });

  test('an exchange is never offered a Grin wallet address', () {
    expect(exchangeAddressUnavailableReason(main), contains('Slatepack'));
    expect(
      exchangeAddressUnavailableReason(Bitcoin(CryptoCurrencyNetwork.main)),
      isNull,
    );
  });

  test('a swap fills in a wallet address only for its own coin, and never '
      'a Grin one', () {
    final btc = Bitcoin(CryptoCurrencyNetwork.main);
    expect(
      canFillExchangeAddressFromWallet(walletCoin: btc, ticker: 'btc'),
      isTrue,
    );
    // A swap started from a Grin wallet with no GRIN listing has Bitcoin.
    expect(
      canFillExchangeAddressFromWallet(walletCoin: main, ticker: 'BTC'),
      isFalse,
    );
    expect(
      canFillExchangeAddressFromWallet(walletCoin: main, ticker: 'GRIN'),
      isFalse,
    );
  });

  test('isSlatepack', () {
    expect(main.isSlatepack(' BEGINSLATEPACK. abc ENDSLATEPACK. '), isTrue);
    expect(main.isSlatepack('BEGINSLATEPACK. abc'), isFalse);
  });

  test('heightFromDate never starts above a block mined on that date', () {
    // Mainnet block 400 was mined at 02:23:33 UTC on 16 January 2019, and
    // testnet block 2,000,000 at 08:34:28 UTC on 29 December 2023.
    expect(main.heightFromDate(DateTime.utc(2019, 1, 16)), lessThan(400));
    expect(
      test_.heightFromDate(DateTime.utc(2023, 12, 29)),
      lessThanOrEqualTo(2000000),
    );
    expect(main.heightFromDate(DateTime.utc(2000)), 0);
    expect(test_.heightFromDate(DateTime.utc(2000)), 0);

    for (final (coin, checkpoints) in [
      (main, grinMainnetCheckpoints),
      (test_, grinTestnetCheckpoints),
    ]) {
      expect(checkpoints.first.$1, 0);
      for (var i = 1; i < checkpoints.length; i++) {
        expect(checkpoints[i].$1, greaterThan(checkpoints[i - 1].$1));
        expect(checkpoints[i].$2, greaterThan(checkpoints[i - 1].$2));
      }
      for (final (height, time) in checkpoints) {
        DateTime at(int seconds) =>
            DateTime.fromMillisecondsSinceEpoch(seconds * 1000, isUtc: true);
        // A checkpoint is used from a day after its block.
        expect(coin.heightFromDate(at(time + 86400)), height);
        expect(
          coin.heightFromDate(at(time + 86399)),
          lessThan(height == 0 ? 1 : height),
        );
      }
      expect(coin.heightFromDate(DateTime.utc(2100)), checkpoints.last.$1);
    }
  });

  test('estimatedBlockTime is near the real time of a block', () {
    int at(DateTime date) => date.millisecondsSinceEpoch ~/ 1000;
    // The blocks above, and the first mainnet day ran fast.
    expect(
      main.estimatedBlockTime(400),
      closeTo(at(DateTime.utc(2019, 1, 16, 2, 23, 33)), 6 * 3600),
    );
    expect(
      test_.estimatedBlockTime(2000000),
      closeTo(at(DateTime.utc(2023, 12, 29, 8, 34, 28)), 6 * 3600),
    );
    for (final (coin, checkpoints) in [
      (main, grinMainnetCheckpoints),
      (test_, grinTestnetCheckpoints),
    ]) {
      for (final (height, time) in checkpoints) {
        expect(coin.estimatedBlockTime(height), time);
      }
      final (lastHeight, lastTime) = checkpoints.last;
      expect(coin.estimatedBlockTime(lastHeight + 1440), lastTime + 86400);
    }
  });
}

class _ThrowingBackend extends FakeGrinBackend {
  @override
  GrinAddressValidation validateAddressSync(
    String address,
    GrinNetwork network,
  ) => throw StateError('GRIN not enabled');
}
