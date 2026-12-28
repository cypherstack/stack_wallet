import 'package:blockchain_utils/base58/base58_xmr.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/crypto_currency/intermediate/cryptonote_address.dart';

void main() {
  // Exercise the key gate without requiring wallet2. The native validator
  // separately owns network, checksum and curve validation.
  String candidate({
    bool spend = true,
    bool view = true,
    bool integrated = false,
    List<int> prefix = const [0x80, 0x80, 1],
  }) => Base58XmrEncoder.encode([
    ...prefix,
    ...List.filled(31, 0),
    if (spend) 1 else 0,
    if (view) 1 else 0,
    ...List.filled(31, 0),
    if (integrated) ...List.filled(8, 0),
    ...List.filled(4, 0),
  ]);

  test('inspects both keys after the complete network prefix', () {
    final coin = Wownero(CryptoCurrencyNetwork.main);
    for (final prefix in [
      <int>[1],
      [128, 1],
      [255, 255, 1],
    ]) {
      for (final integrated in [false, true]) {
        final value = candidate(prefix: prefix, integrated: integrated);
        expect(value, contains('111'));
        expect(hasNonzeroAddressKeys(value), isTrue);
        expect(
          coin.validateAddress(
            candidate(prefix: prefix, spend: false, integrated: integrated),
          ),
          isFalse,
        );
        expect(
          coin.validateAddress(
            candidate(prefix: prefix, view: false, integrated: integrated),
          ),
          isFalse,
        );
      }
    }
  });

  test('rejects malformed zero blocks and embedded string terminators', () {
    for (final value in [
      '1110',
      '111',
      'x\x00y',
      '111' * 80,
      'x' * 129,
      Base58XmrEncoder.encode(List.filled(16, 0)),
    ]) {
      expect(hasNonzeroAddressKeys(value), isFalse);
    }
  });
}
