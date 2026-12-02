import 'package:flutter_test/flutter_test.dart';
import 'package:nanodart/nanodart.dart';
import 'package:stackwallet/wallets/wallet/wallet_mixin_interfaces/nano_interface.dart';

// Vectors from docs.nano.org/integration-guides/key-management.
const _vector24 =
    'edge defense waste choose enrich upon flee junk siren film clown '
    'finish luggage leader kid quick brick print evidence swap drill '
    'paddle truly occur';
const _vector12 =
    'company public remove bread fashion tortoise ahead shrimp onion '
    'prefer waste blade';

Future<String> _address(String mnemonic, String passphrase, int index) async {
  final key = await nanoBip39PrivateKey(
    mnemonic: mnemonic,
    passphrase: passphrase,
    coinType: 165,
    index: index,
  );
  return NanoAccounts.createAccount(
    NanoAccountType.NANO,
    NanoKeys.createPublicKey(key),
  );
}

void main() {
  test('24 word vector with a passphrase', () async {
    expect(
      await nanoBip39PrivateKey(
        mnemonic: _vector24,
        passphrase: 'some password',
        coinType: 165,
      ),
      '3be4fc2ef3f3b7374e6fc4fb6e7bb153f8a2998b3b3dab50853eabe128024143'
          .toUpperCase(),
    );
    expect(
      await _address(_vector24, 'some password', 0),
      'nano_1pu7p5n3ghq1i1p4rhmek41f5add1uh34xpb94nkbxe8g4a6x1p69emk8y1d',
    );
    expect(
      await _address(_vector24, 'some password', 1),
      'nano_3phqgrqbso99xojkb1bijmfryo7dy1k38ep1o3k3yrhb7rqu1h1k47yu78gz',
    );
  });

  test('12 word vector', () async {
    expect(
      await _address(_vector12, '', 0),
      'nano_16tfkg33dxndscjt3sdnzqjkdz4d5cxfmhbxf87zxycp8gtnzytqmcosi3zr',
    );
    expect(
      await _address(_vector12, '', 2),
      'nano_3z9drscninzf193671dtqwfo1n7riw14z5hayogi3jy8pqz143txaghe4gbk',
    );
  });
}
