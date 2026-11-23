import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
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

/// The ways a text reaches the address field besides its paste button.
final _entries = <(String, Future<void> Function(SendForm, String))>[
  ("scanned", (form, text) => form.scan(text)),
  ("pasted from the keyboard", (form, text) => form.type(text)),
];

const _opReturn = "amount=0.1&op_return=68656c6c6f";
final _invalidRequest = contains(contains("Invalid payment URI"));

void main() {
  late final String sparkAddress;
  final splRequest =
      "solana:$solAddress?amount=2&spl-token=${testSolContract.address}";

  setUpAll(() async {
    await setUpSendViews();
    sparkAddress = await registerTestSparkName();
  });

  group("payment requests", () {
    allCases.test("a scanned payment request fills the address and the "
        "amount", (f) async {
      await f.scan("${f.request}?amount=2");
      expect(f.address, f.view.address);
      expect(f.amount, "2");
    });

    solTokenCases.test("a scanned payment request for the token is the "
        "first line of the code", (f) async {
      await f.scan("$splRequest\nnote");
      expect(f.address, solAddress);
      expect(f.amount, "2");
    });

    for (final (how, enter) in _entries) {
      coinCases.test("a payment request $how keeps the parameters after a "
          "line break of its message", (f) async {
        await enter(f, "bitcoin:$btcAddress?message=Rent\nMay&amount=2");
        expect(f.address, btcAddress);
        expect(f.amount, "2");
      });
    }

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

      coinCases.test("keeps the preview disabled outside Firo", (f) async {
        await f.type("bitcoin:$btcAddress?$_opReturn");
        expect(f.previewEnabled, isFalse);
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
    });

    group("the memo of a payment request", () {
      onFiro.test("to a Spark address is its "
          "message", (f) async {
        await f.type("firo:$sparkAddress?message=Rent");
        expect(f.memo, "Rent");
      });

      onSolana.test("stays as typed before a request without "
          "one", (f) async {
        await f.typeMemo("Gift");
        await f.type("solana:$solAddress?amount=1");
        expect(f.memo, "Gift");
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
    });
  });
}
