import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/models/isar/models/contact_entry.dart';
import 'package:stackwallet/models/paynym/paynym_account_lite.dart';
import 'package:stackwallet/models/send_view_auto_fill_data.dart';
import 'package:stackwallet/pages/send_view/send_view.dart';
import 'package:stackwallet/pages_desktop_specific/my_stack_view/wallet_view/sub_widgets/address_book_address_chooser/address_book_address_chooser.dart';
import 'package:stackwallet/pages_desktop_specific/my_stack_view/wallet_view/sub_widgets/desktop_send.dart';
import 'package:stackwallet/providers/global/address_book_service_provider.dart';
import 'package:stackwallet/providers/global/wallets_provider.dart';
import 'package:stackwallet/providers/ui/preview_tx_button_state_provider.dart';
import 'package:stackwallet/services/address_book_service.dart';
import 'package:stackwallet/utilities/enums/slatepack_method.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';
import 'package:stackwallet/widgets/icon_widgets/addressbook_icon.dart';
import 'package:stackwallet/widgets/slatepack_method_toggle.dart';

import '../../wallets/support/xelis_test_fakes.dart' show ConfirmationWallets;
import 'support/fake_wallets.dart';
import 'support/send_view_cases.dart';
import 'support/send_view_harness.dart';

/// The real address book reads its contacts from a database.
class _EmptyAddressBook extends AddressBookService {
  @override
  List<ContactEntry> get contacts => const [];

  @override
  Future<void> updateMyStackContact(Iterable<Wallet> wallets) async {}
}

/// Gives the address book its wallets, which it lists as contacts.
class _ListedWallets extends ConfirmationWallets {
  _ListedWallets(super.wallet);

  @override
  List<Wallet> get wallets => [wallet];
}

/// Pumps [view], does [before] if given, opens its address book with
/// [button] and picks a contact named Bob in it.
Future<Wallet> _pickContact(
  WidgetTester tester,
  SendViewCase view,
  Finder button,
  String? other, {
  Future<void> Function()? before,
}) async {
  final wallet = view.defaultWallet();
  await view.pump(
    tester,
    wallet: wallet,
    overrides: [
      pWallets.overrideWithValue(_ListedWallets(wallet)),
      addressBookServiceProvider.overrideWithValue(_EmptyAddressBook()),
    ],
  );
  await before?.call();
  await tester.tap(button);
  await tester.pumpAndSettle();
  Navigator.of(tester.element(find.byType(AddressBookAddressChooser))).pop(
    ContactAddressEntry()
      ..coinName = wallet.cryptoCurrency.identifier
      ..address = view.address
      ..label = "Bob"
      ..other = other,
  );
  await tester.pumpAndSettle();
  return wallet;
}

void main() {
  late final String sparkAddress;
  final desktopCases = [desktopCoin, desktopEthToken, desktopSolToken];
  // The address fields keep the line breaks of a paste on every platform.
  final multiLineCases = [
    ...desktopCases,
    mobileCoin,
    mobileEthToken,
    mobileSolToken,
  ];
  final invalid = find.text("Invalid address");

  setUpAll(() async {
    await setUpSendViews();
    sparkAddress = await registerTestSparkName();
  });

  group("address handling", () {
    allCases.test("an invalid address shows an error", (f) async {
      await f.type("not an address");
      await f.typeAmount("0.001");
      expect(invalid, findsOneWidget);
      expect(f.previewEnabled, isFalse);
    });

    allCases.test("an address followed by a space is valid", (f) async {
      await f.type("${f.view.address} ");
      await f.typeAmount("0.001");
      expect(invalid, findsNothing);
      expect(f.previewEnabled, isTrue);
      expect(f.address, "${f.view.address} ");
    });

    allCases.test("a cleared address shows no error", (f) async {
      await f.type("not an address");
      await f.type("");
      expect(invalid, findsNothing);
    });

    allCases.test("a valid address without an amount keeps the preview "
        "disabled", (f) async {
      await f.type(f.view.address);
      expect(f.previewEnabled, isFalse);
    });

    for (final (view, type) in [
      (mobileCoin, SendView),
      (desktopCoin, DesktopSend),
    ]) {
      SendViews([view], wallet: FakeEpiccashWallet.new).test("an amount that "
          "leaves the preview enabled rebuilds no send view", (f) async {
        await f.type("address1");
        await f.typeAmount("1");
        await f.tester.enterText(find.byKey(view.cryptoAmountField), "12");
        expect(f.tester.element(find.byType(type)).dirty, isFalse);
      });
    }

    onEpicCash.test("a slate needs only an amount", (f) async {
      await f.tap(find.byType(SlatepackMethodToggle));
      bool createEnabled() => f.tester
          .widget<TextButton>(find.widgetWithText(TextButton, "Create slate"))
          .enabled;
      expect(createEnabled(), isFalse);

      await f.typeAmount("1");
      expect(createEnabled(), isTrue);
    });

    addressViews.test("a scanned address may follow a line break", (f) async {
      await f.scan("\n${f.view.address}");
      expect(f.address, f.view.address);
    });

    allCases.test("a scanned address is the first line of the code", (f) async {
      await f.scan("${f.view.address}\nnote");
      expect(f.address, f.view.address);
    });

    allCases.test("a closed scanner leaves the address empty", (f) async {
      await f.tap(find.byKey(f.view.scanButton));
      expect(f.address, "");
    });

    tokenCases.test("a pasted address loses the space and the lines after "
        "it", (f) async {
      await f.paste("${f.view.address} \nnote");
      expect(f.address, f.view.address);
      expect(invalid, findsNothing);
    });

    [desktopSolToken].test("an address typed with a space after it is sent "
        "without the space", (f) async {
      await f.type("$solAddress ");
      await f.typeAmount("0.001");
      await f.preview();
      expect(
        (f.wallet as FakeSolanaWallet)
            .tokenWallet
            .prepared
            ?.recipients
            ?.single
            .address,
        solAddress,
      );
    });

    multiLineCases.test("an address pasted from the keyboard over two lines "
        "keeps its first line", (f) async {
      final half = f.view.address.length ~/ 2;
      final firstLine = f.view.address.substring(0, half);
      await f.type("$firstLine\n${f.view.address.substring(half)}");
      await f.typeAmount("0.001");
      expect(f.address, firstLine);
      expect(invalid, findsOneWidget);
      expect(f.previewEnabled, isFalse);
    });

    multiLineCases.test("an address pasted from the keyboard with a line "
        "break at its end is valid", (f) async {
      await f.type("${f.view.address}\n");
      await f.typeAmount("0.001");
      expect(f.address, f.view.address);
      expect(invalid, findsNothing);
      expect(f.previewEnabled, isTrue);
    });

    multiLineCases.test("Enter ends the editing of the address", (f) async {
      await f.tester.showKeyboard(find.byKey(f.view.addressField));
      // The desktop engines add a line break on Enter for the newline
      // action alone.
      expect(
        f.tester.testTextInput.setClientArgs!["inputAction"],
        "TextInputAction.done",
      );
    });

    for (final view in coinCases) {
      testWithoutAnimation("returning from a second send previews the first "
          "form's amount ($view)", (tester) async {
        final wallet = FakeBitcoinWallet();
        await view.pump(tester, wallet: wallet, balance: testBalance("1", 8));
        await enterField(tester, view.addressField, btcAddress);
        await enterField(tester, view.cryptoAmountField, "0.001");

        final navigator = Navigator.of(
          tester.element(find.byKey(view.addressField)),
        );
        unawaited(
          navigator.push(
            MaterialPageRoute<void>(
              builder: (_) => view.desktop
                  ? Scaffold(
                      body: SingleChildScrollView(child: view.view(wallet)),
                    )
                  : view.view(wallet),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await enterField(tester, view.addressField, btcAddress);
        final emptyFormEnabled = view.previewEnabled(tester);
        await enterField(tester, view.cryptoAmountField, "0.002");
        navigator.pop();
        await tester.pumpAndSettle();

        await view.preview(tester);
        expect(
          wallet.prepared?.recipients?.single.amount.raw,
          BigInt.from(100000),
        );
        expect(emptyFormEnabled, isFalse);
      });

      testWithoutAnimation("returning from a second send sends the first "
          "form's OP_RETURN data ($view)", (tester) async {
        final wallet = FakeFiroWallet();
        await view.pump(tester, wallet: wallet);
        await sendFrom(tester, "Public balance");
        await enterField(
          tester,
          view.addressField,
          "firo:$firoAddress?amount=0.001&op_return=aaaa",
        );

        final navigator = Navigator.of(
          tester.element(find.byKey(view.addressField)),
        );
        unawaited(
          navigator.push(
            MaterialPageRoute<void>(
              builder: (_) => view.desktop
                  ? Scaffold(
                      body: SingleChildScrollView(child: view.view(wallet)),
                    )
                  : view.view(wallet),
            ),
          ),
        );
        await tester.pumpAndSettle();
        // An address without a payment request drops the data of its form.
        await enterField(tester, view.addressField, firoAddress);
        navigator.pop();
        await tester.pumpAndSettle();

        await view.preview(tester);
        expect(wallet.prepared?.opReturnData, "aaaa");
      });

      testWithoutAnimation("a valid address in one send form leaves the "
          "preview of another disabled ($view)", (tester) async {
        final wallet = FakeBitcoinWallet();
        await pumpSendView(
          tester,
          wallet: wallet,
          desktop: view.desktop,
          view: IndexedStack(children: [view.view(wallet), view.view(wallet)]),
        );

        await enterField(tester, view.addressField, btcAddress);
        await enterField(tester, view.cryptoAmountField, "0.001");

        expect(
          tester
              .widgetList<TextButton>(
                find.widgetWithText(
                  TextButton,
                  view.previewLabel,
                  skipOffstage: false,
                ),
              )
              .map((button) => button.enabled),
          [true, false],
        );
      });

      testWithoutAnimation("an exchange address stays blocked once another "
          "send form takes a plain address ($view)", (tester) async {
        final wallet = FakeFiroWallet();
        final shown = ValueNotifier(0);
        await pumpSendView(
          tester,
          wallet: wallet,
          desktop: view.desktop,
          view: ValueListenableBuilder(
            valueListenable: shown,
            builder: (_, index, _) => IndexedStack(
              index: index,
              children: [view.view(wallet), view.view(wallet)],
            ),
          ),
        );
        await enterField(tester, view.addressField, firoExchangeAddress);
        await tester.tap(find.text("OK"));
        await tester.pumpAndSettle();
        await enterField(tester, view.cryptoAmountField, "0.001");
        shown.value = 1;
        await tester.pumpAndSettle();
        await enterField(tester, view.addressField, firoAddress);

        shown.value = 0;
        await tester.pumpAndSettle();

        expect(view.previewEnabled(tester), isFalse);
      });
    }

    coinCases.test("the clear button empties the address", (f) async {
      await f.type(f.view.address);
      await f.typeAmount("0.001");
      await f.clearAddress();
      expect(f.address, "");
      expect(invalid, findsNothing);
      expect(f.previewEnabled, isFalse);
      expect(find.byKey(f.view.pasteAddressButton), findsOneWidget);
    });

    SendViews(coinCases, balance: testBalance("1", 8)).test("a sent payment "
        "leaves no valid address behind", (f) async {
      await f.type(f.view.address);
      await f.typeAmount("0.001");
      await f.preview();

      await sent(f.tester);
      await f.typeAmount("0.001");
      expect(f.address, "");
      expect(f.previewEnabled, isFalse);
    });

    coinCases.test("a wallet sending to one recipient offers no "
        "other", (f) async {
      expect(find.text("Add recipient", findRichText: true), findsNothing);
    });

    SendViews(
      coinCases,
      paynym: PaynymAccountLite("nym", "+alice", paymentCode, true),
    ).test("a PayNym send needs no address", (f) async {
      await f.typeAmount("0.001");
      expect(f.previewEnabled, isTrue);
    });

    group("a Firo send", () {
      const exchangeWarning = "Firo exchange address detected";

      onFiro.test("keeps the preview disabled for an invalid address from "
          "the Private balance", (f) async {
        await f.type("not an address");
        await f.typeAmount("0.001");
        expect(f.previewEnabled, isFalse);
      });

      onFiro.test("warns of an exchange address once the Private balance is "
          "picked", (f) async {
        await sendFrom(f.tester, "Public balance");
        await f.type(firoExchangeAddress);
        await sendFrom(f.tester, "Private balance");
        expect(find.text(exchangeWarning), findsOneWidget);
      });

      onFiro.test("can pay an exchange address from the Public "
          "balance", (f) async {
        await sendFrom(f.tester, "Public balance");
        await f.type(firoExchangeAddress);
        await f.typeAmount("0.001");
        expect(f.previewEnabled, isTrue);
      });

      onFiro.test("shows the exchange address warning again once "
          "dismissed", (f) async {
        await f.type(firoExchangeAddress);
        await f.tap(find.text("OK"));
        expect(find.text(exchangeWarning), findsNothing);

        await f.type("");
        await f.type(firoExchangeAddress);
        expect(find.text(exchangeWarning), findsOneWidget);
      });

      for (final balance in ["Private balance", "Public balance"]) {
        onFiro.test("pays a Spark address as a Spark recipient from the "
            "$balance", (f) async {
          await sendFrom(f.tester, balance);
          await f.type(sparkAddress);
          await f.typeAmount("0.001");
          await f.preview();
          expect(
            f.fake.prepared?.sparkRecipients?.single.address,
            sparkAddress,
          );
        });
      }

      onFiro.test("shows no character count in the Spark memo "
          "field", (f) async {
        await f.type(sparkAddress);
        expect(find.byKey(memoField), findsOneWidget);
        expect(find.textContaining("/31"), findsNothing);
      });

      onFiro.test("takes a typed Spark name as a Spark address", (f) async {
        await f.type("alice");
        expect(f.address, "alice");
        expect(invalid, findsNothing);
        expect(find.byKey(memoField), findsOneWidget);
      });

      onFiro.test("takes a scanned Spark name as a Spark address", (f) async {
        await f.scan("alice");
        expect(invalid, findsNothing);
        expect(find.byKey(memoField), findsOneWidget);
      });

      onFiro.test("takes a pasted Spark name as a Spark address", (f) async {
        await f.paste("alice");
        expect(invalid, findsNothing);
        expect(find.byKey(memoField), findsOneWidget);
      });

      onFiro.test("pays a Spark name at its Spark address", (f) async {
        await f.type("alice");
        await f.typeAmount("0.001");
        await f.preview();
        expect(f.fake.prepared?.sparkRecipients?.single.address, sparkAddress);
      });

      onFiro.test("logs no key typed after a Spark name", (f) async {
        await f.type("alice");
        final logged = await logs(() => f.type("alice:"));
        expect(logged, isNot(contains(contains("left unapplied"))));
      });

      onFiro.test("keeps the cursor in place while a Spark name is "
          "edited", (f) async {
        await f.type("alce");
        await f.edit("alice", 3);
        expect(f.caret, 3);

        await f.edit("alce", 2);
        expect(f.caret, 2);
      });
    });

    SendViews([mobileCoin], wallet: FakeEpiccashWallet.new).test("the cursor "
        "stays in place when its edit strips the address", (f) async {
      await f.type("ttps://address1@box");
      await f.edit("https://address1@box", 1);
      expect(f.address, "address1@box");
      expect(f.caret, 0);
    });

    for (final (coin, wallet, address, overrides)
        in <(String, Wallet Function(), String, List<Override>)>[
          ("Epic Cash", FakeEpiccashWallet.new, "address1@box.example", []),
          (
            "MimbleWimbleCoin",
            FakeMimblewimblecoinWallet.new,
            "mwc1address@box.example",
            [
              // Its address field shows with the automatic method.
              pSelectedSlatepackMethod(
                Mimblewimblecoin(CryptoCurrencyNetwork.main).identifier,
              ).overrideWithProvider(
                StateProvider<SlatepackMethod?>((_) => SlatepackMethod.relay),
              ),
            ],
          ),
        ]) {
      group("a $coin send", () {
        final views = SendViews(
          coinCases,
          wallet: wallet,
          overrides: overrides,
        );

        SendViews([desktopCoin], wallet: wallet, overrides: overrides).test(
          "keeps the first line of an address pasted from the keyboard",
          (f) async {
            await f.type("$address\nsecond line");
            expect(f.address, address);
          },
        );

        views.test("keeps the cursor in place while an address is "
            "edited", (f) async {
          await f.type("addess1");
          await f.edit("address1", 4);
          expect(f.caret, 4);
        });

        views.test("moves the cursor for a tap in the address while a word "
            "is composed", (f) async {
          await f.type("address");
          await f.edit(
            "address1",
            8,
            composing: const TextRange(start: 0, end: 8),
          );
          await f.edit("address1", 3);
          expect(f.caret, 3);
        });

        for (final (how, enter)
            in <(String, Future<void> Function(SendForm, String))>[
              ("typed", (f, text) => f.type(text)),
              ("pasted", (f, text) => f.paste(text)),
              ("scanned", (f, text) => f.scan(text)),
            ]) {
          views.test("takes a $how address without its scheme", (f) async {
            await enter(f, "https://$address/");
            expect(f.address, address);
            expect(invalid, findsNothing);
          });
        }

        views.test("takes the address of a pasted payment request without "
            "its scheme", (f) async {
          await f.paste(
            "${f.wallet.cryptoCurrency.uriScheme}:https://$address?amount=1",
          );
          expect(f.address, address);
          expect(invalid, findsNothing);
        });
      });
    }

    group("a prefilled contact", () {
      SendViews(
        coinCases,
        autoFill: SendViewAutoFillData(
          address: btcAddress,
          contactLabel: "Bob",
        ),
      ).test("shows the address error for a space typed after it", (f) async {
        await f.type("Bob ");
        expect(invalid, findsOneWidget);
      });

      SendViews(
        coinCases,
        autoFill: SendViewAutoFillData(
          address: "not an address",
          contactLabel: "Bob",
        ),
      ).test("shows the address error for an invalid address", (f) async {
        expect(invalid, findsOneWidget);
      });

      final epicCash = SendViews(
        coinCases,
        wallet: FakeEpiccashWallet.new,
        balance: testBalance("10", 8),
        autoFill: SendViewAutoFillData(
          address: "address1@box",
          contactLabel: "Bob",
        ),
      );

      epicCash.test("is still paid after a tap in the address "
          "field", (f) async {
        await f.typeAmount("1");
        await f.tap(find.byKey(f.view.addressField));
        await f.preview();
        expect(f.fake.prepared?.recipients?.single.address, "address1@box");
      });

      epicCash.test("is still paid after a space typed in the address "
          "field", (f) async {
        await f.typeAmount("1");
        await f.type("Bob ");
        await f.preview();
        expect(f.fake.prepared?.recipients?.single.address, "address1@box");
      });
    });

    testWithoutAnimation("a contact picked in the address book can be sent to "
        "($desktopCoin)", (tester) async {
      await _pickContact(
        tester,
        desktopCoin,
        find.byKey(const Key("sendViewAddressBookButtonKey")),
        null,
      );
      await enterField(tester, desktopCoin.cryptoAmountField, "0.001");

      expect(desktopCoin.previewEnabled(tester), isTrue);
    });

    testWithoutAnimation("a contact picked in the address book after a "
        "payment is paid without that payment's reference "
        "($desktopSolToken)", (tester) async {
      final wallet = await _pickContact(
        tester,
        desktopSolToken,
        find.byType(AddressBookIcon),
        null,
        before: () async {
          await desktopSolToken.scan(
            tester,
            "solana:mvines9iiHiQTysrwkJjGf2gb9Ex9jXJX8ns3qwf2kN?amount=1"
            "&spl-token=${testSolContract.address}"
            "&reference=82ZJ7nbGpixjeDCmEhUcmwXYfvurzAgGdtSMuHnUgyny",
          );
          await desktopSolToken.preview(tester);
          await sent(tester);
        },
      );
      await enterField(tester, desktopSolToken.cryptoAmountField, "1");
      await desktopSolToken.preview(tester);

      final prepared = (wallet as FakeSolanaWallet).tokenWallet.prepared;
      expect(prepared?.recipients?.single.address, solAddress);
      expect(prepared?.solanaReferences, isEmpty);
    });

    for (final view in desktopCases) {
      testWithoutAnimation("a contact restored from a backup shows its label "
          "once picked in the address book ($view)", (tester) async {
        await _pickContact(tester, view, find.byType(AddressBookIcon), "");

        expect(fieldText(tester, view.addressField), "Bob");
      });
    }

    final solana = SendViews(
      coinCases,
      wallet: FakeSolanaWallet.new,
      balance: testBalance("10", 9),
    );

    solana.test("the memo of a Solana payment is sent", (f) async {
      await f.type(solAddress);
      await f.typeAmount("1");
      await f.typeMemo("Order-123");
      await f.preview();
      expect(f.fake.prepared?.memo, "Order-123");
    });

    solana.test("a Solana payment without a memo sends none", (f) async {
      await f.type(solAddress);
      await f.typeAmount("1");
      await f.preview();
      expect(f.fake.prepared?.memo, isNull);
    });
  });

  // An Epic Cash wallet sends to a listener at an HTTP address, which is no
  // payment request.
  group("an Epic Cash HTTP address", () {
    for (final address in [
      "http://192.168.1.10:3415",
      "https://epic.example.com:3415",
      "http://192.168.1.10:3415/v2/foreign",
    ]) {
      for (final (how, enter) in <(String, Future<void> Function(SendForm))>[
        ("typed", (f) => f.type(address)),
        ("pasted", (f) => f.paste(address)),
        ("scanned", (f) => f.scan(address)),
      ]) {
        onEpicCash.test("$how is sent to as it is: $address", (f) async {
          await enter(f);
          await f.typeAmount("0.5");
          expect(f.address, address);
          expect(find.text("Invalid address"), findsNothing);
          expect(f.previewEnabled, isTrue);
          await f.preview();
          expect(f.fake.prepared?.recipients?.single.address, address);
        });
      }
    }
  });
}
