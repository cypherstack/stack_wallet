import "package:flutter_test/flutter_test.dart";
import "package:stackwallet/app_config.dart";
import "package:stackwallet/wallets/crypto_currency/crypto_currency.dart";

void main() {
  final coin = Monero(CryptoCurrencyNetwork.stage);

  test("is a test network coin of its own", () {
    expect(coin.identifier, "moneroStagenet");
    expect(coin.mainNetId, "monero");
    expect(coin.prettyName, "sMonero");
    expect(coin.ticker, "sXMR");
    expect(coin.network.isTestNet, isTrue);
    expect(AppConfig.getCryptoCurrencyFor(coin.identifier), coin);
    expect(
      coin.defaultBlockExplorer("abc"),
      Uri.parse("https://stagenet.xmrchain.net/tx/abc"),
    );
  });

  test("ships an untrusted default node", () {
    final node = coin.defaultNode(isPrimary: true);

    expect(node.host, "http://node3.monerodevs.org");
    expect(node.port, 38089);
    expect(node.useSSL, isFalse);
    expect(node.trusted, isFalse);
    expect(node.coinName, coin.identifier);
  });

  // wallet2 (monero-wallet-rpc validate_address) gave the verdict for each.
  test("validates stagenet addresses only", () {
    const standard =
        "51sbLsg3J6WVp94FTL8a7ZF1necALFgyrf5iEq1qimCQdpRkCnvYsDiHXFKFs1mgx"
        "kXqkpNQ7jGmk54sDTXM462vRPCoCSt";
    for (final valid in [
      standard,
      // subaddress
      "7Abytm8ALcw8FqY6CN2DjWiCPZz9QwmJBZURKj4fcYcCY4FcYas5JDSauov46qyd1"
          "487PV2SnRy7heShW5nwt9mP8nm8RGt",
      // integrated
      "5BaGMgVXuN2Vp94FTL8a7ZF1necALFgyrf5iEq1qimCQdpRkCnvYsDiHXFKFs1mgx"
          "kXqkpNQ7jGmk54sDTXM462vd8WWVLS5NRL1xFubBN",
      // A valid "111" in the encoding (payment ID 0088000000000000).
      "5BaGMgVXuN2Vp94FTL8a7ZF1necALFgyrf5iEq1qimCQdpRkCnvYsDiHXFKFs1mgx"
          "kXqkpNQ7jGmk54sDTXM462vd8VTjMW5Eb9111zd9P",
    ]) {
      expect(coin.validateAddress(valid), isTrue, reason: valid);
    }

    for (final invalid in [
      // testnet standard and subaddress
      "A1dPgbuoBQJPP17FZuikpxGYYgU3P8sv4ZQB1e15nWxQgbJH69j1zqqCnRH6BbJqt"
          "iePfiNtH8Ut86GaU8p8MnFNMJoiMp1",
      "Baw6uy8ZHyBAnKJG4VZAAXXXR19Ax2bp9AthZYkhA5AN3xkWz4HhX8T8C8iGBKxs1"
          "dc8zmRGuDdrBRNwBdEpqm221sYnAt6",
      // mainnet
      "44AFFq5kSiGBoZ4NMDwYtN18obc8AemS33DBLWs3H7otXft3XjrpDtQGv7SqSsaBY"
          "Bb98uNbr2VBBEt7f2wfn3RVGQBEP3A",
      // the standard address with its first block spelled 2^64 higher
      "oqPnuXJJxavVp94FTL8a7ZF1necALFgyrf5iEq1qimCQdpRkCnvYsDiHXFKFs1mgx"
          "kXqkpNQ7jGmk54sDTXM462vRPCoCSt",
      // a spend key that is not a curve point, under a good checksum
      "5BVcsJzWHY2jpXCZedGfVQjpXCZedGfVQjpXCZedGfVQjfyHh3ap9apHXFKFs1mgx"
          "kXqkpNQ7jGmk54sDTXM462vRNiazR6",
      // Correct checksum but an all-zero spend key or view key.
      "51q9LNeqbRR111111111111111111111111111111111129m9Cn36MvHXFKFs1mgx"
          "kXqkpNQ7jGmk54sDTXM462vRReo1kE",
      "51sbLsg3J6WVp94FTL8a7ZF1necALFgyrf5iEq1qimCQdoGz4b9Wmro1111111111"
          "1111111111111111111111111pu2Dj",
      // one wrong character, one missing
      standard.replaceRange(10, 11, "Z"),
      standard.substring(1),
      "",
      "not an address",
      "5" * 1000000,
    ]) {
      expect(coin.validateAddress(invalid), isFalse, reason: invalid);
    }
  });

  // Stagenet blocks have come slower than one every two minutes, so a plain
  // count from genesis lands above the chain and a wallet would skip blocks.
  test("estimates a height below the chain for a date", () {
    // (height, block timestamp) read from a stagenet node.
    for (final (height, timestamp) in [
      (500000, 1579568732),
      (1000000, 1641236677),
      (1500000, 1702483578),
      (2000000, 1764246150),
      (2275000, 1797633413),
    ]) {
      final estimate = coin.heightFromDate(
        DateTime.fromMillisecondsSinceEpoch(timestamp * 1000),
      );
      expect(estimate, lessThanOrEqualTo(height));
      expect(estimate, greaterThan(height - 70000));
    }
  });
}
