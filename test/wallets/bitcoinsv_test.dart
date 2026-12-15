import "package:bip39/bip39.dart" as bip39;
import "package:coinlib_flutter/coinlib_flutter.dart" as coinlib;
import "package:flutter_test/flutter_test.dart";
import "package:stackwallet/models/isar/models/blockchain_data/address.dart";
import "package:stackwallet/utilities/enums/derive_path_type_enum.dart";
import "package:stackwallet/wallets/crypto_currency/crypto_currency.dart";
import "package:stackwallet/wallets/wallet/impl/bitcoinsv_wallet.dart";

// The expected addresses and script hashes were computed separately with the
// BSV Association's SDK (@bsv/sdk 4.2.2) from the BIP39 test mnemonic.
const _mnemonic =
    "abandon abandon abandon abandon abandon abandon "
    "abandon abandon abandon abandon abandon about";

void main() {
  setUpAll(coinlib.loadCoinlib);

  final bsv = Bitcoinsv(CryptoCurrencyNetwork.main);

  test("uses BSV's SLIP-44 coin type", () {
    expect(
      bsv.constructDerivePath(
        derivePathType: DerivePathType.bip44,
        chain: 0,
        index: 0,
      ),
      "m/44'/236'/0'/0/0",
    );
    expect(
      bsv.constructDerivePath(
        derivePathType: DerivePathType.bip44,
        chain: 1,
        index: 7,
      ),
      "m/44'/236'/0'/1/7",
    );
  });

  test("uses transaction version 1", () {
    expect(bsv.transactionVersion, 1);
  });

  test("accepts P2PKH addresses", () {
    const address = "1K6LZdwpKT5XkEZo2T2kW197aMXYbYMc4f";
    expect(bsv.validateAddress(address), isTrue);
    expect(bsv.getAddressType(address), AddressType.p2pkh);
    expect(bsv.addressType(address: address), DerivePathType.bip44);
  });

  test("rejects addresses BSV cannot pay", () {
    // P2SH outputs have been invalid since Genesis and BSV has no SegWit.
    const rejected = [
      "3J98t1WpEZ73CNmQviecrnyiWrnqRhWNLy",
      "bc1qc5ymmsay89r6gr4fy2kklvrkuvzyln4shdvjhf",
      "bc1p5d7rjq7g6rdk2yhzks9smlaqtedr4dekq08ge8ztwac72sfr9rusxg3297",
      "bitcoincash:qr95sy3j9xwd2ap32xkykttr4cvcu7as4y0qverfuy",
      "mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn",
      "1K6LZdwpKT5XkEZo2T2kW197aMXYbYMc4g",
      "",
    ];
    for (final address in rejected) {
      expect(bsv.validateAddress(address), isFalse, reason: address);
    }
  });

  test("computes ElectrumX script hashes", () {
    expect(
      bsv.addressToScriptHash(address: "1K6LZdwpKT5XkEZo2T2kW197aMXYbYMc4f"),
      "c41e4d821f9aef2fdd4daad9837d1f10f4924475936182900a17f9df3ca8d1ec",
    );
    expect(
      bsv.addressToScriptHash(address: "125GFsvYsDtyzGkExfsX8DoHuXu2UsMUEZ"),
      "c8244a5d042df78e05f74e4ba93c0e2494b6a613951ada57c4dc6746ad2b77f3",
    );
  });

  test("keeps 1 satoshi coins out of coin selection", () async {
    final wallet = BitcoinsvWallet<Bitcoinsv>(CryptoCurrencyNetwork.main);

    final token = await wallet.checkBlockUTXO({"value": 1}, null, {}, null);
    expect(token.blocked, isTrue);
    expect(token.blockedReason, isNotNull);

    final coin = await wallet.checkBlockUTXO({"value": 2}, null, {}, null);
    expect(coin.blocked, isFalse);
  });

  test("derives the same addresses as the BSV SDK", () {
    final root = coinlib.HDPrivateKey.fromSeed(bip39.mnemonicToSeed(_mnemonic));

    String addressAt(int chain, int index) {
      final key = root.derivePath(
        bsv.constructDerivePath(
          derivePathType: DerivePathType.bip44,
          chain: chain,
          index: index,
        ),
      );
      return bsv
          .getAddressForPublicKey(
            publicKey: key.publicKey,
            derivePathType: DerivePathType.bip44,
          )
          .address
          .toString();
    }

    expect(addressAt(0, 0), "1K6LZdwpKT5XkEZo2T2kW197aMXYbYMc4f");
    expect(addressAt(0, 1), "1DhquSu6ky8QQnf88b1d3tRYeUkMLASZg9");
    expect(addressAt(1, 0), "125GFsvYsDtyzGkExfsX8DoHuXu2UsMUEZ");
  });
}
