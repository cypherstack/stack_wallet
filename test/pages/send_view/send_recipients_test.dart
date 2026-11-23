import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/pages/send_view/frost_ms/recipient.dart';
import 'package:stackwallet/pages/send_view/send_view.dart';
import 'package:stackwallet/pages_desktop_specific/my_stack_view/wallet_view/sub_widgets/desktop_send.dart';

import 'support/fake_wallets.dart';
import 'support/send_view_cases.dart';
import 'support/send_view_harness.dart';

void main() {
  setUpAll(setUpSendViews);

  group("several recipients", () {
    const request = "monero:address0;address1?tx_amount=1;2.5";
    const withData = "monero:address0?tx_amount=1&op_return=68656c6c6f";
    const invalidAmounts = "Invalid payment request amounts";
    final balance = testBalance("10", 12);
    final funded = SendViews(
      coinCases,
      wallet: FakeMoneroWallet.new,
      balance: balance,
    );
    final remove = find.text("Remove", findRichText: true);
    final addRecipient = find.text("Add recipient", findRichText: true);

    Finder inRecipient(int index, Key key) => find.descendant(
      of: find.byType(Recipient).at(index),
      matching: find.byKey(key),
    );

    /// The warning leaves after a few seconds.
    Future<void> waitOutWarning(SendForm f) async {
      await f.tester.pump(const Duration(seconds: 5));
      await f.tester.pumpAndSettle();
    }

    /// Types [text] over the address [current] of a recipient.
    Future<void> retype(SendForm f, String current, String text) async {
      await f.tester.enterText(find.widgetWithText(TextField, current), text);
      await f.tester.pumpAndSettle();
    }

    Future<void> enterTwoRecipients(SendForm f) async {
      await f.tap(addRecipient);
      for (final index in [0, 1]) {
        await f.tester.enterText(
          inRecipient(index, f.view.addressField),
          "address${index + 1}",
        );
        await f.tester.enterText(
          inRecipient(index, f.view.cryptoAmountField),
          "1",
        );
      }
      await f.tester.pumpAndSettle();
    }

    onMonero.test("a payment request for several recipients shows a form for "
        "each and their total", (f) async {
      await f.type(request);
      expect(find.text("Recipient 1"), findsOneWidget);
      expect(find.text("Recipient 2"), findsOneWidget);
      expect(find.widgetWithText(TextField, "address1"), findsOneWidget);
      expect(f.amount, "3.5");
    });

    onMonero.test("every recipient needs a valid address for the "
        "preview", (f) async {
      await f.type("monero:address0;bad?tx_amount=1;2");
      expect(f.previewEnabled, isFalse);

      await retype(f, "bad", "address1");
      expect(f.previewEnabled, isTrue);
    });

    onMonero.test("adding a recipient makes the address and the amount the "
        "first one", (f) async {
      await f.type("address0");
      await f.typeAmount("1");
      await f.tap(addRecipient);
      expect(find.text("Recipient 2"), findsOneWidget);
      expect(find.widgetWithText(TextField, "address0"), findsOneWidget);
      expect(
        f.tester
            .widget<TextField>(inRecipient(0, f.view.cryptoAmountField))
            .controller!
            .text,
        "1",
      );
    });

    onMonero.test("the Add recipient button adds a form", (f) async {
      await f.type(request);
      await f.tap(find.text("Add recipient"));
      expect(find.text("Recipient 3"), findsOneWidget);
      expect(f.previewEnabled, isFalse);
    });

    onMonero.test("removing all but one recipient returns to its address and "
        "amount", (f) async {
      await f.type(request);
      await f.tap(remove.last);
      expect(find.text("Recipient 1"), findsNothing);
      expect(f.address, "address0");
      expect(f.amount, "1");
    });

    onMonero.test("removing the invalid recipient of two leaves a valid "
        "address", (f) async {
      await f.type("monero:address0;bad?tx_amount=1;2");
      await f.tap(remove.last);
      expect(find.text("Invalid address"), findsNothing);
      expect(f.previewEnabled, isTrue);
    });

    onMonero.test("removing one of three recipients updates the "
        "total", (f) async {
      await f.type("monero:address0;address1;address2?tx_amount=1;2;3");
      await f.tap(remove.last);
      expect(find.byType(Recipient), findsNWidgets(2));
      expect(f.amount, "3");
    });

    onMonero.test("a recipient's amount updates the total", (f) async {
      await f.type(request);
      await f.tester.enterText(inRecipient(1, f.view.cryptoAmountField), "3");
      await f.tester.pumpAndSettle();
      expect(f.amount, "4");
    });

    onMonero.test("a payment request with an invalid amount clears the form "
        "with a warning", (f) async {
      await f.type("address0");
      await f.typeAmount("1");
      await f.type("monero:address0;address1?tx_amount=1;0");

      expect(find.text(invalidAmounts), findsOneWidget);
      expect(find.text("Recipient 1"), findsNothing);
      expect(f.address, "");
      expect(f.amount, "");
      await f.typeAmount("1");
      expect(f.previewEnabled, isFalse);
      await waitOutWarning(f);
    });

    funded.test("the preview sends to every recipient", (f) async {
      await f.type(request);
      await f.preview();

      final recipients = f.fake.prepared?.recipients;
      expect(recipients?.map((r) => r.address), ["address0", "address1"]);
      expect(recipients?.map((r) => r.amount.decimal.toString()), ["1", "2.5"]);
    });

    funded.test("a sent payment leaves one empty address", (f) async {
      await f.type(request);
      await f.preview();
      await sent(f.tester);
      expect(find.byType(Recipient), findsNothing);
      expect(f.address, "");
    });

    group("a payment request typed in a recipient", () {
      const three = "monero:address5;address6;address7?tx_amount=1;1;1";

      onMonero.test("is dropped once cancelled", (f) async {
        await f.type(request);
        await retype(f, "address0", three);
        await f.tap(find.text("Cancel"));
        expect(find.byType(Recipient), findsNWidgets(2));
      });

      onMonero.test("replaces the recipients once confirmed", (f) async {
        await f.type(request);
        await retype(f, "address0", three);
        await f.tap(find.text("Replace"));
        expect(find.text("Recipient 3"), findsOneWidget);
        expect(find.widgetWithText(TextField, "address7"), findsOneWidget);
        expect(f.amount, "3");
      });

      onMonero.test("keeps the recipients with a warning for an invalid "
          "amount", (f) async {
        await f.type(request);
        await retype(f, "address0", "monero:address5;address6?tx_amount=1;0");
        expect(find.text(invalidAmounts), findsOneWidget);
        expect(find.widgetWithText(TextField, "address0"), findsOneWidget);
        await waitOutWarning(f);
      });
    });

    group("the OP_RETURN data of a payment request", () {
      onMonero.test("is dropped by a request for several "
          "recipients", (f) async {
        await f.type(withData);
        await f.type(request);
        expect(f.previewEnabled, isTrue);
      });

      SendViews([mobileCoin], wallet: FakeMoneroWallet.new).test("is dropped "
          "by a request with an invalid amount", (f) async {
        await f.type(withData);
        await f.type("monero:address0;address1?tx_amount=1;0");
        await waitOutWarning(f);
        await enterTwoRecipients(f);
        expect(f.previewEnabled, isTrue);
      });
    });

    group("the note of a payment request", () {
      const rent = "monero:address0?tx_amount=1&tx_description=Rent";
      final desktop = SendViews(
        [desktopCoin],
        wallet: FakeMoneroWallet.new,
        balance: balance,
      );

      Future<void> replacedBySeveral(SendForm f) async {
        await f.type(rent);
        await f.type(request);
        await f.preview();
        expect(noteSent(f.tester), "");
      }

      funded.test("is its message", (f) async {
        await f.type("$request&tx_description=Rent");
        await f.preview();
        expect(noteSent(f.tester), "Rent");
      });

      funded.test("is the message of a request typed in a "
          "recipient", (f) async {
        await f.type(request);
        await retype(
          f,
          "address0",
          "monero:address5;address6?tx_amount=1;1&tx_description=Rent",
        );
        await f.tap(find.text("Replace"));
        await f.preview();
        expect(noteSent(f.tester), "Rent");
      });

      desktop.test(
        "is dropped by a request for several "
        "recipients",
        replacedBySeveral,
      );

      desktop.test("is dropped by the clear button", (f) async {
        await f.type(rent);
        await f.clearAddress();
        await enterTwoRecipients(f);
        await f.preview();
        expect(noteSent(f.tester), "");
      });

      desktop.test("is dropped by a request with an invalid "
          "amount", (f) async {
        await f.type(rent);
        await f.type("monero:address0;address1?tx_amount=1;0");
        await waitOutWarning(f);
        await enterTwoRecipients(f);
        await f.preview();
        expect(noteSent(f.tester), "");
      });
    });

    for (final (view, type) in [
      (mobileCoin, SendView),
      (desktopCoin, DesktopSend),
    ]) {
      SendViews([view], wallet: FakeMoneroWallet.new).test("an edit that "
          "keeps every recipient valid rebuilds no send view", (f) async {
        await f.type(request);
        await f.tester.enterText(
          find.widgetWithText(TextField, "address1"),
          "address12",
        );
        expect(f.tester.element(find.byType(type)).dirty, isFalse);
      });
    }

    group("the fee", () {
      final desktop = SendViews([desktopCoin], wallet: FakeMoneroWallet.new);

      desktop.test("follows a payment request with an invalid amount at "
          "once", (f) async {
        await f.type("address0");
        await f.typeAmount("1");
        await settle(f.tester);
        expect(find.textContaining("~0.00002"), findsOneWidget);

        await f.tester.enterText(
          find.byKey(f.view.addressField),
          "monero:address0;address1?tx_amount=1;0",
        );
        await pumpBriefly(f.tester);

        expect(find.textContaining("~0.00002"), findsNothing);
        await waitOutWarning(f);
      });

      desktop.test("follows the last recipient left at once", (f) async {
        await f.type(request);
        await settle(f.tester);
        final estimates = f.fake.feeEstimateAmounts.length;

        await f.tester.tap(remove.last);
        await pumpBriefly(f.tester);

        expect(
          f.fake.feeEstimateAmounts
              .sublist(estimates)
              .map((a) => a.decimal.toString()),
          ["1"],
        );
        await f.tester.pumpAndSettle();
      });
    });

    SendViews(
      coinCases,
      wallet: FakeMoneroWallet.new,
      clipboard: HeldClipboard.new,
    ).test("a paste the clipboard answers once recipients were added leaves "
        "them", (f) async {
      await f.tester.tap(find.byKey(f.view.pasteAddressButton));
      await f.tap(addRecipient);

      (f.clipboard as HeldClipboard).answer("monero:address5?tx_amount=1");
      await f.tester.pumpAndSettle();

      expect(find.byType(Recipient), findsNWidgets(2));
      expect(f.previewEnabled, isFalse);
    });
  });
}
