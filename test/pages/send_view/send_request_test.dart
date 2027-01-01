import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/pages/send_view/confirm_transaction_view.dart';
import 'package:stackwallet/providers/wallet/public_private_balance_state_provider.dart';
import 'package:stackwallet/utilities/amount/amount.dart';
import 'package:stackwallet/utilities/amount/amount_formatter.dart';
import 'package:stackwallet/utilities/amount/amount_unit.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';

import 'support/fake_wallets.dart';
import 'support/send_view_cases.dart';
import 'support/send_view_harness.dart';

/// Fails where a payment request fills in its amount.
class _FailingAmountFormatter extends AmountFormatter {
  _FailingAmountFormatter(CryptoCurrency coin)
    : super(
        unit: AmountUnit.normal,
        locale: "en_US",
        coin: coin,
        maxDecimals: coin.fractionDigits,
      );

  @override
  String formatEditable(Amount amount) => throw StateError("no format");
}

/// The ways a text reaches the address field with its line breaks.
final _entries = <(String, Future<void> Function(SendForm, String))>[
  ("scanned", (form, text) => form.scan(text)),
  ("pasted", (form, text) => form.paste(text)),
  ("pasted from the keyboard", (form, text) => form.type(text)),
];

const _opReturn = "amount=0.1&op_return=68656c6c6f";
final _invalidRequest = contains(contains("Invalid payment URI"));
const _litecoin = "litecoin:ltc1qg42tkwuuxefutzxezdkdel39gfstuap288mfea";

/// A refused payment request fills no amount and stays in the address field
/// with the [reason] it is refused.
void _expectRefused(SendForm form, String reason) {
  expect(form.amount, "");
  expect(find.text(reason), findsOneWidget);
  expect(find.text("Invalid address"), findsNothing);
}

void main() {
  late final String sparkAddress;
  final splRequest =
      "solana:$solAddress?amount=2&spl-token=${testSolContract.address}";

  setUpAll(() async {
    await setUpSendViews();
    sparkAddress = await registerTestSparkName();
  });

  group("payment requests", () {
    coinCases.test("a scanned payment request fills the address and the "
        "amount", (f) async {
      await f.scan("${f.request}?amount=2");
      expect(f.address, f.view.address);
      expect(f.amount, "2");
    });

    [mobileEthToken].test("a scanned payment request may follow a line "
        "break", (f) async {
      await f.scan(
        "\nethereum:${testEthContract.address}/transfer?address=$ethAddress"
        "&uint256=2e6",
      );
      expect(f.address, ethAddress);
      expect(f.amount, "2");
    });

    allCases.test("a scanned payment request is the first line of the "
        "code", (f) async {
      await f.scan("${f.request}\r\nPay me");
      expect(f.address, f.view.address);
    });

    solTokenCases.test("a scanned payment request for the token is the "
        "first line of the code", (f) async {
      await f.scan("$splRequest\nnote");
      expect(f.address, solAddress);
      expect(f.amount, "2");
    });

    for (final (how, enter) in _entries) {
      coinCases.test("a payment request $how leaves out the lines after "
          "its message", (f) async {
        await enter(
          f,
          "bitcoin:$btcAddress?amount=2&message=Rent\n"
          "see https://shop.example/?ref=1&amount=500",
        );
        expect(f.address, btcAddress);
        expect(f.amount, "2");
      });
    }

    allCases.test("a scanned payment request for another coin is not "
        "applied", (f) async {
      await f.scan("$_litecoin?amount=2");
      _expectRefused(f, "This payment request is for Litecoin");
    });

    coinCases.test("a payment request for another coin pasted from the "
        "keyboard keeps the amount", (f) async {
      await f.typeAmount("0.5");
      await f.type("$_litecoin?amount=2");
      expect(f.amount, "0.5");
    });

    group("for Bitcoin SV", () {
      const bsvAddress = "1K6LZdwpKT5XkEZo2T2kW197aMXYbYMc4f";

      onBitcoinsv.test("a scanned address fills the address", (f) async {
        await f.scan(bsvAddress);
        expect(f.address, bsvAddress);
        expect(find.text("Invalid address"), findsNothing);
        expect(f.amount, "");
      });

      for (final (how, enter) in _entries) {
        onBitcoinsv.test("a payment request with sv $how fills the address "
            "and the amount", (f) async {
          await enter(f, "bitcoin:$bsvAddress?sv&amount=2");
          expect(f.address, bsvAddress);
          expect(f.amount, "2");
        });

        onBitcoinsv.test("a payment request without sv $how is not "
            "applied", (f) async {
          await enter(f, "bitcoin:$bsvAddress?amount=2");
          _expectRefused(f, "This payment request is for Bitcoin");
        });

        coinCases.test("a payment request with sv $how is not applied to "
            "Bitcoin", (f) async {
          await enter(f, "bitcoin:$bsvAddress?sv&amount=2");
          _expectRefused(f, "This payment request is for Bitcoin SV");
        });
      }
    });

    group("the log", () {
      [mobileCoin].test("holds a scanned payment request with an invalid "
          "amount", (f) async {
        final logged = await logs(
          () => f.scan("bitcoin:$btcAddress?amount=abc"),
        );
        expect(logged, _invalidRequest);
      });

      coinCases.test("holds a payment request with an invalid amount "
          "pasted from the keyboard", (f) async {
        final logged = await logs(
          () => f.type("bitcoin:$btcAddress?amount=abc"),
        );
        expect(logged, _invalidRequest);
      });

      for (final (view, message) in [
        (mobileCoin, "Failed to apply uri in SendView"),
        (desktopCoin, "Error applying URI"),
      ]) {
        SendViews(
          [view],
          overrides: [
            pAmountFormatter.overrideWithProvider(
              (coin) => Provider((_) => _FailingAmountFormatter(coin)),
            ),
          ],
        ).test("holds a payment request that fails to apply", (f) async {
          final logged = await logs(
            () => f.type("bitcoin:$btcAddress?amount=1"),
          );
          expect(logged, contains(contains(message)));
        });
      }

      [mobileSolToken].test("holds a scanned payment request for another "
          "coin", (f) async {
        final logged = await logs(() => f.scan("$_litecoin?amount=2"));
        expect(logged, contains(contains("scheme: litecoin")));
      });

      addressViews.test("holds no invalid payment request for a scanned "
          "address", (f) async {
        final logged = await logs(() => f.scan(f.view.address));
        expect(logged, isNot(_invalidRequest));
      });

      coinCases.test("holds no invalid payment request for a pasted "
          "address", (f) async {
        final logged = await logs(() => f.paste(f.view.address));
        expect(logged, isNot(_invalidRequest));
      });

      for (final (where, text) in [
        ("below it", "$btcAddress\nmemo: rent"),
        ("on its line", "$btcAddress memo: rent"),
      ]) {
        [mobileCoin].test("holds no invalid payment request for a scanned "
            "address with a note $where", (f) async {
          final logged = await logs(() => f.scan(text));
          expect(logged, isNot(_invalidRequest));
        });
      }

      onEpicCash.test("holds no invalid payment request for an address "
          "with a port", (f) async {
        await f.type("address1@box:44");
        final logged = await logs(() => f.type("address1@box:443"));
        expect(logged, isNot(_invalidRequest));
      });

      [mobileCoin].test("holds no payment request for another coin while "
          "it is typed", (f) async {
        await f.type("$_litecoin?amount");
        final logged = await logs(() async {
          await f.type("$_litecoin?amount=");
          await f.type("$_litecoin?amount=2");
        });
        expect(logged, isNot(_invalidRequest));
        expect(logged, isNot(contains(contains("left unapplied"))));
      });
    });

    ethTokenCases.test("a scanned transfer request of the ERC-20 token "
        "fills its payee", (f) async {
      await f.scan(
        "ethereum:${testEthContract.address.toLowerCase()}@1/transfer"
        "?address=$ethAddress&uint256=1000000",
      );
      expect(f.address, ethAddress);
    });

    [desktopCoin].test("the fee follows a pasted payment request at "
        "once", (f) async {
      await f.tester.pumpAndSettle();
      await f.copy("bitcoin:$btcAddress?amount=0.5");

      await f.tester.tap(find.byKey(f.view.pasteAddressButton));
      await pumpBriefly(f.tester);

      expect(
        f.fake.feeEstimateAmounts.map((a) => a.decimal.toString()),
        contains("0.5"),
      );
      await f.tester.pumpAndSettle();
    });

    onFiro.test("an exchange address in a payment request warns "
        "once", (f) async {
      await f.type("firo:$firoExchangeAddress?amount=0.1");
      expect(find.text("Firo exchange address detected"), findsOneWidget);
    });

    SendViews(
      coinCases,
      wallet: FakeEpiccashWallet.new,
      balance: testBalance("10", 8),
    ).test(
      "the address of a pasted payment request is sent without its scheme",
      (f) async {
        await f.paste("epic:https://address1@box.example//?amount=1");
        await f.preview();
        expect(
          f.fake.prepared?.recipients?.single.address,
          "address1@box.example",
        );
      },
    );

    group("OP_RETURN data in a payment request", () {
      onFiro.test("blocks the preview from the Private balance "
          "alone", (f) async {
        await f.type("firo:$firoAddress?$_opReturn");
        expect(f.previewEnabled, isFalse);

        await sendFrom(f.tester, "Public balance");
        expect(f.previewEnabled, isTrue);
      });

      SendViews([mobileCoin], wallet: FakeFiroWallet.new).test(
        "shows as metadata from the Public "
        "balance",
        (f) async {
          await sendFrom(f.tester, "Public balance");
          await f.type("firo:$firoAddress?$_opReturn");
          expect(
            find.textContaining("Transaction includes metadata"),
            findsOneWidget,
          );
        },
      );

      onFiro.test("blocks the preview to a Spark address from the Public "
          "balance", (f) async {
        await sendFrom(f.tester, "Public balance");
        await f.type("firo:$sparkAddress?$_opReturn");
        expect(f.previewEnabled, isFalse);
        expect(
          find.textContaining("a payment to a Spark address cannot carry"),
          findsOneWidget,
        );
      });

      coinCases.test("keeps the preview disabled outside Firo", (f) async {
        await f.type("bitcoin:$btcAddress?$_opReturn");
        expect(f.previewEnabled, isFalse);
      });

      coinCases.test("tells why the preview is disabled outside "
          "Firo", (f) async {
        await f.type("bitcoin:$btcAddress?$_opReturn");
        expect(
          find.textContaining("cannot be sent from this wallet"),
          findsOneWidget,
        );
        expect(find.textContaining("Spark"), findsNothing);
      });

      SendViews(
        coinCases,
        overrides: [
          publicPrivateBalanceStateProvider.overrideWithProvider(
            StateProvider((_) => BalanceType.public),
          ),
        ],
      ).test("shows as unsent outside Firo once the Public balance was "
          "picked", (f) async {
        await f.type("bitcoin:$btcAddress?$_opReturn");
        expect(
          find.textContaining("cannot be sent from this wallet"),
          findsOneWidget,
        );
        expect(
          find.textContaining("Transaction includes metadata"),
          findsNothing,
        );
      });

      coinCases.test("is dropped by another address typed after "
          "it", (f) async {
        await f.type("bitcoin:$btcAddress?$_opReturn");
        await f.type(otherBtcAddress);
        expect(f.previewEnabled, isTrue);
      });

      coinCases.test("is dropped by a payment request without "
          "any", (f) async {
        await f.type("bitcoin:$btcAddress?$_opReturn");
        await f.type("bitcoin:$otherBtcAddress?amount=0.1");
        expect(f.previewEnabled, isTrue);
      });

      onFiro.test("is dropped by the clear "
          "button", (f) async {
        await f.type("firo:$firoAddress?$_opReturn");
        expect(find.textContaining("Bridge data detected"), findsOneWidget);

        await f.clearAddress();
        expect(find.textContaining("Bridge data detected"), findsNothing);
      });

      coinCases.test("stays for a space typed after its "
          "address", (f) async {
        await f.type("bitcoin:$btcAddress?$_opReturn");
        await f.type("$btcAddress ");
        expect(f.previewEnabled, isFalse);
        expect(find.text("Invalid address"), findsNothing);
      });
    });

    group("the memo of a payment request", () {
      onFiro.test("to a Spark address is its "
          "message", (f) async {
        await f.type("firo:$sparkAddress?message=Rent");
        expect(f.memo, "Rent");
      });

      for (final (how, enter) in _entries) {
        onFiro.test("to a Spark address $how leaves out the lines after its "
            "message", (f) async {
          await enter(f, "firo:$sparkAddress?message=Rent\nThanks!");
          expect(f.memo, "Rent");
        });
      }

      onSolana.test("stays as typed before a request without "
          "one", (f) async {
        await f.typeMemo("Gift");
        await f.type("solana:$solAddress?amount=1");
        expect(f.memo, "Gift");
      });

      onFiro.test("is dropped by a request to a Spark address without "
          "a message", (f) async {
        await f.type("firo:$sparkAddress?message=Rent");
        await f.type("firo:$sparkAddress?amount=0.1");
        expect(f.memo, "");
      });

      onFiro.test("is dropped by a Spark name typed after "
          "it", (f) async {
        await f.type("firo:$sparkAddress?message=Rent");
        await f.type("alice");
        expect(f.memo, "");
      });
    });

    group("the note sent for a payment request", () {
      final funded = SendViews(coinCases, balance: testBalance("1", 8));

      funded.test("is its label when it has no "
          "message", (f) async {
        await f.type("bitcoin:$btcAddress?amount=0.001&label=Bob");
        await f.preview();
        expect(noteSent(f.tester), "Bob");
      });

      funded.test("is its message before its "
          "label", (f) async {
        await f.type("bitcoin:$btcAddress?amount=0.001&label=Bob&message=Rent");
        await f.preview();
        expect(noteSent(f.tester), "Rent");
      });

      funded.test("leaves out the lines after a pasted "
          "request", (f) async {
        await f.paste("bitcoin:$btcAddress?amount=0.001&message=Rent\nThanks!");
        await f.preview();
        expect(noteSent(f.tester), "Rent");
      });

      group("in the desktop view", () {
        const request = "bitcoin:$btcAddress?amount=0.001&message=Rent";
        final desktop = SendViews([desktopCoin], balance: testBalance("1", 8));

        desktop.test("is dropped by another address typed after "
            "it", (f) async {
          await f.type(request);
          await f.type(otherBtcAddress);
          await f.preview();
          expect(noteSent(f.tester), "");
        });

        desktop.test("stays for a space typed after its "
            "address", (f) async {
          await f.type(request);
          await f.type("$btcAddress ");
          await f.preview();
          expect(noteSent(f.tester), "Rent");
        });

        desktop.test("is dropped by a request without a "
            "message", (f) async {
          await f.type(request);
          await f.type("bitcoin:$otherBtcAddress?amount=0.001");
          await f.preview();
          expect(noteSent(f.tester), "");
        });
      });
    });
  });

  group("a payment request on any screen", () {
    allCases.test("of a scheme of no coin is an invalid address", (f) async {
      await f.scan("https://example.com/pay?amount=1");
      expect(f.amount, "");
      expect(find.text("Invalid address"), findsOneWidget);
      expect(find.textContaining("This payment request"), findsNothing);
    });

    coinCases.test("with more decimals than the coin is refused", (f) async {
      await f.scan("bitcoin:$btcAddress?amount=0.123456789");
      _expectRefused(
        f,
        "The amount of this payment request has more decimals than BTC "
        "allows",
      );
    });

    onSolana.test("fills in the memo it asks for", (f) async {
      await f.scan("solana:$solAddress?amount=1&memo=Order-123");
      expect(f.memo, "Order-123");
    });

    onStellar.test("fills in the memo it asks for", (f) async {
      await f.scan("stellar:${f.view.address}?amount=1&memo=Order-123");
      expect(f.memo, "Order-123");
    });

    solTokenCases.test("fills in the memo it asks for on a token's "
        "screen", (f) async {
      await f.scan("$splRequest&memo=Order-123");
      expect(f.memo, "Order-123");
    });

    ethTokenCases.test("with a memo is refused on a token's screen without "
        "a memo field", (f) async {
      await f.scan(
        "ethereum:${testEthContract.address}/transfer?address=$ethAddress"
        "&memo=Order-123",
      );
      _expectRefused(
        f,
        "This payment request has a memo, which cannot be sent from here",
      );
    });

    for (final (how, enter) in [
      ...(_entries),
      ("typed", (SendForm form, String text) => form.type(text)),
    ]) {
      ethTokenCases.test("$how on a token's screen gives its "
          "address", (f) async {
        await enter(f, "ethereum:$ethAddress");
        expect(f.address, ethAddress);
      });
    }
  });

  group("a BIP 21 payment request", () {
    for (final (why, query, reason) in [
      (
        "a required parameter it does not read",
        "amount=1&req-ext=1",
        "This payment request needs \"ext\", which this wallet does not "
            "support",
      ),
      (
        "a proof of payment",
        "amount=1&req-pop=app%3a",
        "This payment request asks for a proof of payment, which this "
            "wallet cannot give",
      ),
    ]) {
      coinCases.test("is refused for $why", (f) async {
        await f.type("bitcoin:$btcAddress?$query");
        _expectRefused(f, reason);
      });
    }

    coinCases.test("is refused for a payment by Lightning alone", (f) async {
      await f.paste("bitcoin:?lightning=lnbc420bogusinvoice");
      _expectRefused(
        f,
        "This payment request has no address: it is paid by means this "
        "wallet does not support, such as Lightning",
      );
    });

    coinCases.test("fills in an amount it requires", (f) async {
      await f.type("bitcoin:$btcAddress?req-amount=0.5");
      expect((f.address, f.amount), (btcAddress, "0.5"));
    });

    coinCases.test("leaves its refusal for an address typed after "
        "it", (f) async {
      await f.type("bitcoin:$btcAddress?req-ext=1");
      await f.type(btcAddress);
      expect(find.textContaining("This payment request"), findsNothing);
      expect(find.text("Invalid address"), findsNothing);
    });
  });

  group("the Spark memo of a Firo payment request", () {
    onFiro.test("drops the control characters of its message", (f) async {
      await f.type("firo:$sparkAddress?message=Rent%0AMay%09");
      expect(f.memo, "RentMay");
    });

    for (final (memo, isValid) in [
      // 31 bytes.
      ("${"\u00e9" * 15}a", true),
      // 32 bytes in 16 characters.
      ("\u00e9" * 16, false),
    ]) {
      onFiro.test("of ${memo.length} characters "
          "${isValid ? "is" : "is not"} sent", (f) async {
        await f.type(
          "firo:$sparkAddress?amount=0.1"
          "&message=${Uri.encodeQueryComponent(memo)}",
        );

        expect(f.memo, memo);
        expect(f.previewEnabled, isValid);
        expect(
          find.text("Memo exceeds the 31 byte limit"),
          isValid ? findsNothing : findsOneWidget,
        );
      });
    }

    onFiro.test("typed stops at 31 bytes", (f) async {
      await f.type(sparkAddress);
      await f.typeMemo("\u00e9" * 20);
      expect(f.memo, "\u00e9" * 15);
    });

    for (final balance in ["Private balance", "Public balance"]) {
      onFiro.test("is sent with the payment from the $balance", (f) async {
        await sendFrom(f.tester, balance);
        await f.scan("firo:$sparkAddress?amount=0.001&message=Rent%20May");
        expect(f.memo, "Rent May");
        await f.preview();
        expect(f.fake.prepared?.sparkRecipients?.single.memo, "Rent May");
      });
    }
  });

  onMonero.test("a Monero payment request with a payment ID is "
      "refused", (f) async {
    await f.scan(
      "monero:${f.view.address}?tx_amount=1&tx_payment_id=${"ab" * 32}",
    );
    _expectRefused(
      f,
      "This payment request has a payment ID, which this wallet cannot send",
    );
  });

  group("an EIP-681 payment request", () {
    final contract = testEthContract.address;
    final transfer = "ethereum:$contract/transfer?address=$ethAddress";

    onEthereum.test("for ether fills in its value", (f) async {
      await f.scan("ethereum:$ethAddress?value=2.014e18");
      expect(f.address, ethAddress);
      expect(f.amount, "2.014");
    });

    for (final (what, query) in [
      ("with an amount", "&uint256=1e6"),
      ("without an amount", ""),
    ]) {
      onEthereum.test("for a token $what is refused", (f) async {
        await f.scan("$transfer$query");
        _expectRefused(f, "This payment request is for a token, not ETH");
      });
    }

    onEthereum.test("for another network is refused", (f) async {
      await f.scan("ethereum:$ethAddress@137?value=1e18");
      _expectRefused(
        f,
        "This payment request is for another network (chain ID 137)",
      );
    });

    for (final (how, enter) in [
      ...(_entries),
      ("typed", (SendForm form, String text) => form.type(text)),
    ]) {
      ethTokenCases.test("for the token $how fills in its amount in the "
          "token's decimals", (f) async {
        await enter(f, "$transfer&uint256=2.5e6");
        expect(f.address, ethAddress);
        expect(f.amount, "2.5");
      });
    }

    ethTokenCases.test("for the token names it in any case", (f) async {
      await f.scan(
        "ethereum:0x${contract.substring(2).toUpperCase()}/transfer"
        "?address=$ethAddress&uint256=1e6",
      );
      expect(f.amount, "1");
    });

    ethTokenCases.test("for ether with an amount is refused on a token's "
        "screen", (f) async {
      await f.scan("ethereum:$ethAddress?value=1e18");
      _expectRefused(f, "This payment request is for ETH, not USDT");
    });

    ethTokenCases.test("for another token is refused", (f) async {
      await f.scan(
        "ethereum:0x${"1" * 40}/transfer?address=$ethAddress&uint256=1",
      );
      _expectRefused(f, "This payment request is for another token, not USDT");
    });
  });

  group("a Solana Pay payment request", () {
    final mint = testSolContract.address;

    for (final (what, query) in [
      ("with an amount", "amount=1&"),
      ("without an amount", ""),
    ]) {
      onSolana.test("for a token $what is refused", (f) async {
        await f.scan("solana:$solAddress?${query}spl-token=$mint");
        _expectRefused(f, "This payment request is for a token, not SOL");
      });
    }

    for (final (how, enter) in [
      ...(_entries),
      ("typed", (SendForm form, String text) => form.type(text)),
    ]) {
      solTokenCases.test("for the token $how fills in its amount", (f) async {
        await enter(f, splRequest);
        expect(f.address, solAddress);
        expect(f.amount, "2");
      });
    }

    final funded = SendViews(
      coinCases,
      wallet: FakeSolanaWallet.new,
      balance: testBalance("10", 9),
    );
    const reference = "82ZJ7nbGpixjeDCmEhUcmwXYfvurzAgGdtSMuHnUgyny";

    funded.test("with a reference sends it with the payment", (f) async {
      await f.scan("solana:$solAddress?amount=1&reference=$reference");
      await f.preview();
      expect(f.fake.prepared?.solanaReferences, [reference]);
    });

    funded.test("with a reference leaves it for an address typed "
        "after it", (f) async {
      await f.scan("solana:$solAddress?amount=1&reference=$reference");
      await f.type("mvines9iiHiQTysrwkJjGf2gb9Ex9jXJX8ns3qwf2kN");
      await f.typeAmount("1");
      await f.preview();
      expect(f.fake.prepared?.solanaReferences, isEmpty);
    });

    solTokenCases.test("for SOL with an amount is refused on a token's "
        "screen", (f) async {
      await f.scan("solana:$solAddress?amount=1");
      _expectRefused(f, "This payment request is for SOL, not USDT");
    });

    for (final (what, query) in [
      ("a memo", "memo=Order-1"),
      ("a reference", "reference=$reference"),
    ]) {
      solTokenCases.test("for SOL with $what is refused on a token's "
          "screen", (f) async {
        await f.scan("solana:$solAddress?$query");
        _expectRefused(f, "This payment request is for SOL, not USDT");
      });
    }

    solTokenCases.test("for another token is refused", (f) async {
      await f.scan("solana:$solAddress?amount=1&spl-token=$solAddress");
      _expectRefused(f, "This payment request is for another token, not USDT");
    });
  });

  group("a Stellar memo", () {
    onStellar.test("over 28 bytes in a payment request blocks the "
        "preview", (f) async {
      await f.scan("stellar:$xlmAddress?amount=1&memo=${"a" * 29}");

      expect(f.memo, "a" * 29);
      expect(f.previewEnabled, isFalse);
      expect(find.text("Memo exceeds the 28 byte limit"), findsOneWidget);
    });

    onStellar.test("of 28 bytes in a payment request is sent", (f) async {
      await f.scan("stellar:$xlmAddress?amount=1&memo=${"a" * 28}");

      expect(f.previewEnabled, isTrue);
      expect(find.text("Memo exceeds the 28 byte limit"), findsNothing);
    });

    onStellar.test("typed stops at 28 bytes", (f) async {
      await f.type(xlmAddress);
      await f.typeMemo("\u00e9" * 20);
      expect(f.memo, "\u00e9" * 14);
    });
  });

  group("the note of a payment request on a desktop token screen", () {
    final views = SendViews([desktopEthToken, desktopSolToken]);
    // The note is added to the payment once it is prepared.
    String? note(SendForm f) => f.tester
        .widget<ConfirmTransactionView>(find.byType(ConfirmTransactionView))
        .txData
        .note;

    views.test("is saved with its payment", (f) async {
      await f.scan("${f.request}?message=Rent");
      await f.typeAmount("1");
      await f.preview();

      expect(note(f), "Rent");
    });

    views.test("is dropped by an address typed after it", (f) async {
      await f.scan("${f.request}?message=Rent");
      await f.type("");
      await f.type(f.view.address);
      await f.typeAmount("1");
      await f.preview();

      expect(note(f), "");
    });

    views.test("is dropped by a payment request without one", (f) async {
      await f.scan("${f.request}?message=Rent");
      await f.type(f.request);
      await f.typeAmount("1");
      await f.preview();

      expect(note(f), "");
    });

    views.test("is not saved with the next payment", (f) async {
      await f.scan("${f.request}?message=Rent");
      await f.typeAmount("1");
      await f.preview();
      await sent(f.tester);

      await f.type(f.view.address);
      await f.typeAmount("1");
      await f.preview();

      expect(note(f), "");
    });
  });

  group("a SEP-0007 payment request", () {
    onStellar.test("fills in its address, amount and memo", (f) async {
      await f.scan(
        "web+stellar:pay?destination=${f.view.address}&amount=1.5"
        "&memo=Order-123&memo_type=MEMO_TEXT",
      );
      expect(f.address, f.view.address);
      expect(f.amount, "1.5");
      expect(f.memo, "Order-123");
    });

    onStellar.test("for the test network is refused on the main "
        "network", (f) async {
      await f.scan(
        "web+stellar:pay?destination=${f.view.address}&amount=1"
        "&network_passphrase=Test%20SDF%20Network%20%3B%20September%202015",
      );
      _expectRefused(f, "This payment request is for another network");
    });
  });
}
