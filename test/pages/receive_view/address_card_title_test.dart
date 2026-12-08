import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/address.dart';
import 'package:stackwallet/pages/receive_view/addresses/address_card.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';

void main() {
  test('the addresses of a Zcash wallet are listed by their kind until '
      'they have a label', () {
    final zcash = Zcash(CryptoCurrencyNetwork.main);

    expect(
      addressTitle(zcash, AddressType.zcashUnified, ''),
      'Unified address',
    );
    expect(
      addressTitle(zcash, AddressType.zcashSapling, ''),
      'Sapling address',
    );
    expect(addressTitle(zcash, AddressType.p2pkh, ''), 'Transparent address');
  });

  test('an address with a label is listed by it', () {
    final zcash = Zcash(CryptoCurrencyNetwork.main);

    expect(addressTitle(zcash, AddressType.zcashUnified, 'Shop'), 'Shop');
    expect(addressTitle(zcash, AddressType.zcashSapling, 'Old'), 'Old');
    expect(addressTitle(zcash, AddressType.p2pkh, 'Exchange'), 'Exchange');
    expect(
      addressTitle(
        Bitcoin(CryptoCurrencyNetwork.main),
        AddressType.p2wpkh,
        'Savings',
      ),
      'Savings',
    );
  });

  test('the address of another coin has no label', () {
    expect(
      addressTitle(Bitcoin(CryptoCurrencyNetwork.main), AddressType.p2wpkh, ''),
      'No label',
    );
  });
}
