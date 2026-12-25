import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/utilities/address_utils.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';

void main() {
  const String firoAddress = "a6ESWKz7szru5syLtYAPRhHLdKvMq3Yt1j";
  const btcAddress = "bc1qu58svs9983e2vuyqh7gq7ratf8k5qehz5k0cn5";
  const litecoin = "litecoin:ltc1qg42tkwuuxefutzxezdkdel39gfstuap288mfea";
  final bitcoin = Bitcoin(CryptoCurrencyNetwork.main);
  const requestFor = AddressUtils.paymentRequestFor;

  test("condense address", () {
    final condensedAddress = AddressUtils.condenseAddress(firoAddress);
    expect(condensedAddress, "a6ESW...3Yt1j");
  });

  test("parse a valid uri string A", () {
    const uri = "dogecoin:$firoAddress?amount=50&label=eggs";
    final result = AddressUtils.parsePaymentUri(uri);
    expect(result, isNotNull);
    expect(result!.scheme, "dogecoin");
    expect(result.address, firoAddress);
    expect(result.amount, "50");
    expect(result.label, "eggs");
  });

  test("parse a valid uri string B", () {
    const uri = "firo:$firoAddress?amount=50&message=eggs+are+good";
    final result = AddressUtils.parsePaymentUri(uri);
    expect(result, isNotNull);
    expect(result!.scheme, "firo");
    expect(result.address, firoAddress);
    expect(result.amount, "50");
    expect(result.message, "eggs are good");
  });

  test("parse a valid uri string C", () {
    const uri = "bitcoin:$firoAddress?amount=50.1&message=eggs%20are%20good%21";
    final result = AddressUtils.parsePaymentUri(uri);
    expect(result, isNotNull);
    expect(result!.scheme, "bitcoin");
    expect(result.address, firoAddress);
    expect(result.amount, "50.1");
    expect(result.message, "eggs are good!");
  });

  test("the printed request names its coin", () {
    final request = AddressUtils.parsePaymentUri("bitcoin:$firoAddress");

    expect(request.toString(), contains("coin: Instance of 'Bitcoin'"));
  });

  test("parse uri with malformed amount rejects the whole uri", () {
    // Payment URI amounts are machine-format plain decimals (BIP21 style):
    // no signs, no exponents, no grouping or locale separators, no units.
    const malformed = [
      "-5",
      "%2B5", // literal "+5"; a raw "+" is query-encoding for a space
      "1e3",
      "1E3",
      "1e-3",
      "1.2.3",
      "5%20BTC",
      "1,220.0", // grouped
      "1,5", // comma decimal
      "1.220,00", // European format
      "1%20220.0", // space grouped
      "5.", // trailing separator
      "5,",
      ".",
      "", // explicitly present but empty
      "0x10",
      "NaN",
      "Infinity",
      "abc",
    ];
    for (final amount in malformed) {
      expect(
        AddressUtils.parsePaymentUri("bitcoin:$firoAddress?amount=$amount"),
        isNull,
        reason: "amount=$amount",
      );
    }
  });

  test("parse uri with valid amount preserves it verbatim", () {
    const valid = [
      "5",
      "007",
      "1220.0",
      "1.220",
      "0.5",
      ".5",
      "0.00000001",
      "123456789.123456789",
    ];
    for (final amount in valid) {
      final result = AddressUtils.parsePaymentUri(
        "bitcoin:$firoAddress?amount=$amount",
      );
      expect(result?.amount, amount, reason: "amount=$amount");
    }

    // Surrounding whitespace is trimmed, not rejected.
    final padded = AddressUtils.parsePaymentUri(
      "bitcoin:$firoAddress?amount=%201.5%20",
    );
    expect(padded?.amount, "1.5");

    // A raw "+" in a query decodes to a space, so "+5" arrives as " 5" and
    // trims to a valid "5". A literal plus sign (%2B5) is rejected above.
    final plusAsSpace = AddressUtils.parsePaymentUri(
      "bitcoin:$firoAddress?amount=+5",
    );
    expect(plusAsSpace?.amount, "5");
  });

  test("parse query parameters exactly once", () {
    const uri = "bitcoin:$firoAddress?label=Save%25&amount=1.5";
    final result = AddressUtils.parsePaymentUri(uri);
    expect(result!.label, "Save%");
    expect(result.amount, "1.5");
  });

  test("parse an invalid uri string", () {
    const uri = "firo$firoAddress?amount=50&label=eggs";
    final result = AddressUtils.parsePaymentUri(uri);
    expect(result, isNull);
  });

  test("parse an invalid string", () {
    const uri = "$firoAddress?amount=50&label=eggs";
    final result = AddressUtils.parsePaymentUri(uri);
    expect(result, isNull);
  });

  test("parse an invalid uri string", () {
    const uri = ":::  8 \\ %23";
    expect(AddressUtils.parsePaymentUri(uri), isNull);
  });

  test("parse double prefix type address", () {
    const uri =
        "bitcoin:xel:$firoAddress?amount=50.1&message=eggs%20are%20good%21";
    final result = AddressUtils.parsePaymentUri(uri);
    expect(result, isNotNull);
    expect(result!.scheme, "bitcoin");
    expect(result.address, "xel:$firoAddress");
    expect(result.amount, "50.1");
    expect(result.message, "eggs are good!");
  });

  test("distinguish CashAddr payment URIs from prefixed addresses", () {
    const address = "qpm2qsznhks23z7629mms6s4cwef74vcwvy22gdx6a";

    for (final scheme in ["bitcoincash", "bchtest", "ecash", "ectest"]) {
      expect(AddressUtils.parsePaymentUri("$scheme:$address"), isNull);

      final result = AddressUtils.parsePaymentUri(
        "$scheme:$address?amount=1.25",
      );
      expect(result?.scheme, scheme);
      expect(result?.address, "$scheme:$address");
      expect(result?.amount, "1.25");
    }

    final uppercase = AddressUtils.parsePaymentUri(
      "BITCOINCASH:${address.toUpperCase()}?amount=1.25",
    );
    expect(uppercase?.address, "bitcoincash:$address");

    expect(AddressUtils.parsePaymentUri("xel:$address?amount=1.25"), isNull);

    final xelis = AddressUtils.parsePaymentUri(
      "xelis:xel:$address?amount=1.25",
    );
    expect((xelis?.address, xelis?.amount), ("xel:$address", "1.25"));
  });

  test("parse payment URI memo and destination-tag aliases", () {
    const aliases = {
      "tx_payment_id": "payment-id",
      "memo": "memo-value",
      "dt": "12345",
      "destination_tag": "destination-tag",
    };

    for (final entry in aliases.entries) {
      final result = AddressUtils.parsePaymentUri(
        "ripple:$firoAddress?${entry.key}=${entry.value}",
      );
      expect(result?.memo, entry.value, reason: entry.key);
    }

    final fallback = AddressUtils.parsePaymentUri(
      "ripple:$firoAddress?memo=&dt=54321",
    );
    expect(fallback?.memo, "54321");

    // Memo and amount combine.
    final combined = AddressUtils.parsePaymentUri(
      "ripple:$firoAddress?amount=1.5&dt=12345",
    );
    expect((combined?.amount, combined?.memo), ("1.5", "12345"));

    // A malformed amount rejects the whole URI; the memo does not survive.
    expect(
      AddressUtils.parsePaymentUri("ripple:$firoAddress?amount=1,5&dt=12345"),
      isNull,
    );
  });

  test("a line of another kind after a request is left out", () {
    for (final later in [
      "Note: for the invoice",
      "https://shop.example/order/1",
      "$litecoin?amount=3",
    ]) {
      final request = requestFor(
        bitcoin,
        "bitcoin:$btcAddress?amount=0.01\n$later",
      );

      expect(request?.address, btcAddress, reason: later);
      expect(request?.amount, "0.01", reason: later);
    }
  });

  test("a parameter named scheme leaves the scheme of a request", () {
    const query = "?scheme=litecoin&amount=1";
    final request = requestFor(bitcoin, "bitcoin:$btcAddress$query");
    expect((request?.scheme, request?.address), ("bitcoin", btcAddress));

    const cashAddr = "qpm2qsznhks23z7629mms6s4cwef74vcwvy22gdx6a";
    expect(
      AddressUtils.parsePaymentUri("bitcoincash:$cashAddr$query")?.address,
      "bitcoincash:$cashAddr",
    );
  });

  test("a line after a request that ends in its message is left out", () {
    for (final later in [
      "Thanks!",
      "see https://shop.example/?ref=1&amount=500",
    ]) {
      final request = requestFor(
        bitcoin,
        "bitcoin:$btcAddress?amount=2&message=Rent\n$later",
      );

      expect((request?.message, request?.amount), ("Rent", "2"), reason: later);
    }
  });

  test("a line break written in a message is part of it", () {
    final request = requestFor(
      bitcoin,
      "bitcoin:$btcAddress?message=Rent%0AMay&amount=2",
    );

    expect((request?.message, request?.amount), ("Rent\nMay", "2"));
  });

  test("format an epicbox address without its trailing slashes", () {
    expect(
      AddressUtils().formatEpicCashAddress("https://address1@box.example//"),
      "address1@box.example",
    );
  });

  test("encode a list of (mnemonic) words/strings as a json object", () {
    final List<String> list = [
      "hello",
      "word",
      "something",
      "who",
      "green",
      "seven",
    ];
    final result = AddressUtils.encodeQRSeedData(list);
    expect(
      result,
      '{"mnemonic":["hello","word","something","who","green","seven"]}',
    );
  });

  test("decode a valid json string to Map<String, dynamic>", () {
    const jsonString =
        '{"mnemonic":["hello","word","something","who","green","seven"]}';
    final result = AddressUtils.decodeQRSeedData(jsonString);
    expect(result, {
      "mnemonic": ["hello", "word", "something", "who", "green", "seven"],
    });
  });

  test("decode an invalid json string to Map<String, dynamic>", () {
    const jsonString =
        '{"mnemonic":"hello","word","something","who","green","seven"]}';

    expect(AddressUtils.decodeQRSeedData(jsonString), {});
  });

  test("build a uri string with empty params", () {
    expect(
      AddressUtils.buildUriString(
        Firo(CryptoCurrencyNetwork.main).uriScheme,
        firoAddress,
        {},
      ),
      "firo:$firoAddress",
    );
  });

  test("build a uri string with one param", () {
    expect(
      AddressUtils.buildUriString(
        Firo(CryptoCurrencyNetwork.main).uriScheme,
        firoAddress,
        {"amount": "10.0123"},
      ),
      "firo:$firoAddress?amount=10.0123",
    );
  });

  test("build a uri string with some params", () {
    expect(
      AddressUtils.buildUriString(
        Firo(CryptoCurrencyNetwork.main).uriScheme,
        firoAddress,
        {"amount": "10.0123", "message": "Some kind of message!"},
      ),
      "firo:$firoAddress?amount=10.0123&message=Some%20kind%20of%20message!",
    );
  });

  test("build a standard payment URI", () {
    expect(
      AddressUtils.buildPaymentUriString(
        scheme: "firo",
        address: firoAddress,
        amount: "10.0123",
        message: "Some kind of message!",
      ),
      "firo:$firoAddress?amount=10.0123&message=Some%20kind%20of%20message!",
    );
  });

  test("build Monero-family payment URIs with standard query parameters", () {
    for (final scheme in ["monero", "wownero"]) {
      final uri = AddressUtils.buildPaymentUriString(
        scheme: scheme,
        address: firoAddress,
        amount: "1.25",
        message: "Some kind of message!",
      );

      expect(
        uri,
        "$scheme:$firoAddress?tx_amount=1.25&"
        "tx_description=Some%20kind%20of%20message!",
      );
      expect(uri, isNot(contains("#")));

      final parsed = AddressUtils.parsePaymentUri(uri);
      expect(parsed?.amount, "1.25");
      expect(parsed?.message, "Some kind of message!");
    }
  });

  group("Monero multi-recipient payment URIs", () {
    const addressA = "4AdUndXHHZ6cfufTMvppY6JwXNouMBzSkbLYfpAV5Usx";
    const addressB = "8BnERTpvL5MbCLtj5n9No7J5oE5hHiB3tVCK5cjSvCsx";

    test("parses addresses, amounts, and names per recipient", () {
      final result = AddressUtils.parsePaymentUri(
        "monero:$addressA;$addressB?tx_amount=1.5;0.25"
        "&recipient_name=Alice;Bob&tx_description=Dinner",
        allowMultipleRecipients: true,
      );

      expect(result, isNotNull);
      expect(result!.isMultiRecipient, isTrue);
      expect(result.recipients.map((e) => e.address), [addressA, addressB]);
      expect(result.recipients.map((e) => e.amount), ["1.5", "0.25"]);
      expect(result.recipients.map((e) => e.label), ["Alice", "Bob"]);
      expect(result.message, "Dinner");
      expect(result.address, addressA);
      expect(result.amount, "1.5");
    });

    test("names are optional", () {
      final result = AddressUtils.parsePaymentUri(
        "monero:$addressA;$addressB?tx_amount=1;2",
        allowMultipleRecipients: true,
      );

      expect(result!.recipients.map((e) => e.label), [null, null]);
    });

    test("decodes each value of a list on its own", () {
      final result = AddressUtils.parsePaymentUri(
        "monero:$addressA;$addressB?recipient_name=Smith%3B%20Co;Bob%20B."
        "&tx_amount=0.09;0.01&tx_description=Great%20stream",
        allowMultipleRecipients: true,
      );

      expect(result!.recipients.map((e) => e.address), [addressA, addressB]);
      expect(result.recipients.map((e) => e.amount), ["0.09", "0.01"]);
      expect(result.recipients.map((e) => e.label), ["Smith; Co", "Bob B."]);
      expect(result.message, "Great stream");

      expect(
        AddressUtils.parsePaymentUri(
          "monero:$addressA;$addressB?tx_amount=1;2"
          "&recipient_name=Alice;Smith%3BCo",
          allowMultipleRecipients: true,
        )!.recipients.map((e) => e.label),
        ["Alice", "Smith;Co"],
      );

      // Values that are not lists are split and re-joined; a `;` in them,
      // encoded or not, must survive.
      final withMessage = AddressUtils.parsePaymentUri(
        "monero:$addressA;$addressB?tx_amount=1;2"
        "&tx_description=Lunch;%20tips%3B%20etc",
        allowMultipleRecipients: true,
      );
      expect(withMessage?.message, "Lunch; tips; etc");
    });

    test("a percent-encoded semicolon is not a separator", () {
      for (final uri in [
        "monero:$addressA;$addressB?tx_amount=0.09%3B0.01",
        "monero:$addressA;$addressB?tx_amount=1;2&recipient_name=Alice%3BBob",
      ]) {
        expect(
          AddressUtils.parsePaymentUri(uri, allowMultipleRecipients: true),
          isNull,
          reason: uri,
        );
      }
    });

    test("parses more than two recipients", () {
      const addressC = "4C7oeS1rq4w7TxjdBdz2Z6rxDBsJtUpDjN9X8fKCnQsx";
      final result = AddressUtils.parsePaymentUri(
        "monero:$addressA;$addressB;$addressC?tx_amount=1;.5;0.000000000001"
        "&recipient_name=Alice;;Carol",
        allowMultipleRecipients: true,
      );

      expect(result!.recipients.map((e) => e.address), [
        addressA,
        addressB,
        addressC,
      ]);
      expect(result.recipients.map((e) => e.amount), [
        "1",
        ".5",
        "0.000000000001",
      ]);
      expect(result.recipients.map((e) => e.label), ["Alice", null, "Carol"]);
    });

    test("is rejected unless multiple recipients are allowed", () {
      expect(
        AddressUtils.parsePaymentUri(
          "monero:$addressA;$addressB?tx_amount=1;2",
        ),
        isNull,
      );
    });

    test("rejects malformed recipient lists", () {
      for (final uri in [
        "monero:$addressA;$addressB",
        "monero:$addressA;$addressB?tx_amount=1",
        "monero:$addressA;$addressB?tx_amount=1;2;3",
        "monero:$addressA;$addressB?tx_amount=1;abc",
        "monero:$addressA;$addressB?tx_amount=1;",
        "monero:$addressA;$addressB?tx_amount=1;2&recipient_name=Alice",
        "monero:$addressA;?tx_amount=1;2",
        "monero:$addressA?tx_amount=1;2",
        "monero:$addressA?tx_amount=1%3B2",
      ]) {
        expect(
          AddressUtils.parsePaymentUri(uri, allowMultipleRecipients: true),
          isNull,
          reason: uri,
        );
      }
    });

    test("single recipient URIs are unchanged", () {
      final result = AddressUtils.parsePaymentUri(
        "monero:$addressA?tx_amount=1.5&recipient_name=Alice;Co",
        allowMultipleRecipients: true,
      );

      expect(result!.isMultiRecipient, isFalse);
      expect(result.address, addressA);
      expect(result.amount, "1.5");
      expect(result.label, "Alice;Co");

      expect(
        AddressUtils.parsePaymentUri(
          "monero:$addressA?recipient_name=Alice%3BCo",
          allowMultipleRecipients: true,
        )?.label,
        "Alice;Co",
      );
    });

    test("other schemes do not split recipients", () {
      expect(
        AddressUtils.parsePaymentUri(
          "ripple:$addressA;$addressB?tx_amount=1;2",
          allowMultipleRecipients: true,
        ),
        isNull,
      );
    });
  });

  test("web URLs are send addresses, not payment URIs", () {
    for (final input in [
      "http:",
      "http://",
      "http://127.0.0.1:3415",
      "https://wallet.example.com/v2/foreign",
      "HTTPS://wallet.example.com",
    ]) {
      expect(AddressUtils.parsePaymentUri(input), isNull, reason: input);
    }
    // Ordinary payment URIs still parse.
    expect(
      AddressUtils.parsePaymentUri(
        "bitcoin:1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa?amount=0.1",
      )?.address,
      "1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa",
    );
  });

  group("Zcash payment requests (ZIP 321)", () {
    const shielded =
        "u1qpatys4zruk99pg59gcscrt7y6akvl9vrhcfyhm9yxvxz7h87q6n8cgrzzpe9zru"
        "68uq39uhmlpp5uefxu0su5uqyqfe5zp3tycn0ecl";
    const transparent = "t1PKtYdJJHhc3Pxowmznkg7vdTwnhEsCvR4";
    // "Thank you" as base64url.
    const memo = "VGhhbmsgeW91";

    test("keeps the memo and the amount of a payment", () {
      final result = AddressUtils.parsePaymentUri(
        "zcash:$shielded?amount=1.5&memo=$memo&message=Rent&label=Landlord",
      );
      expect(result, isNotNull);
      expect(result!.scheme, "zcash");
      expect(result.address, shielded);
      expect(result.amount, "1.5");
      expect(result.memo, "Thank you");
      expect(result.message, "Rent");
      expect(result.label, "Landlord");
      expect(result.isMultiRecipient, isFalse);
    });

    test("keeps every recipient where several are taken", () {
      const uri =
          "zcash:?address=$transparent&amount=0.0001"
          "&address.1=$shielded&amount.1=2&label.1=Second";
      final result = AddressUtils.parsePaymentUri(
        uri,
        allowMultipleRecipients: true,
      );
      expect(result, isNotNull);
      expect(result!.recipients.map((recipient) => recipient.address), [
        transparent,
        shielded,
      ]);
      expect(result.recipients.map((recipient) => recipient.amount), [
        "0.0001",
        "2",
      ]);
      expect(result.recipients[1].label, "Second");
      // Where one is taken, none is: a recipient is not dropped.
      expect(AddressUtils.parsePaymentUri(uri), isNull);
    });

    test("refuses a request it cannot pay as it is written", () {
      for (final uri in [
        // A required parameter it does not know.
        "zcash:$shielded?amount=1&req-futurefeature=1",
        // A memo to a transparent address.
        "zcash:$transparent?memo=$memo",
        // A memo that is not text.
        "zcash:$shielded?memo=9g",
        // A memo of one of several recipients.
        "zcash:?address=$shielded&memo=$memo&address.1=$transparent",
        // More than 512 bytes of memo.
        "zcash:$shielded?memo=${"QUFB" * 171}",
        // An amount with more than eight decimals.
        "zcash:$shielded?amount=0.000000001",
      ]) {
        expect(
          AddressUtils.parsePaymentUri(uri, allowMultipleRecipients: true),
          isNull,
          reason: uri,
        );
      }
    });

    test("a request the wallet writes reads back as it was written", () {
      final uri = AddressUtils.buildPaymentUriString(
        scheme: "zcash",
        address: shielded,
        amount: "1.5",
        message: "Rent for May + June",
      );
      expect(
        uri,
        "zcash:$shielded?amount=1.5&message=Rent%20for%20May%20%2B%20June",
      );
      final result = AddressUtils.parsePaymentUri(uri);
      expect(result!.amount, "1.5");
      expect(result.message, "Rent for May + June");
      // Other coins keep the form they had.
      expect(
        AddressUtils.buildUriString("firo", firoAddress, {"message": "a/b"}),
        "firo:$firoAddress?message=a/b",
      );
    });

    test("an address alone is a payment to it", () {
      final result = AddressUtils.parsePaymentUri("zcash:$shielded");
      expect(result!.address, shielded);
      expect(result.amount, isNull);
      expect(result.memo, isNull);
    });
  });
}
