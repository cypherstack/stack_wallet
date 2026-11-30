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

/// Pumps [view], opens its address book with [button] and picks a contact
/// named Bob in it.
Future<void> _pickContact(
  WidgetTester tester,
  SendViewCase view,
  Finder button,
  String? other,
) async {
  final wallet = view.defaultWallet();
  await view.pump(
    tester,
    wallet: wallet,
    overrides: [
      pWallets.overrideWithValue(_ListedWallets(wallet)),
      addressBookServiceProvider.overrideWithValue(_EmptyAddressBook()),
    ],
  );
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
}

void main() {
  late final String sparkAddress;
  final desktopCases = [desktopCoin, desktopEthToken, desktopSolToken];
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

    allCases.test("a scanned address is the first line of the code", (f) async {
      await f.scan("${f.view.address}\nnote");
      expect(f.address, f.view.address);
    });

    allCases.test("a closed scanner leaves the address empty", (f) async {
      await f.tap(find.byKey(f.view.scanButton));
      expect(f.address, "");
    });

    [mobileCoin, mobileEthToken, mobileSolToken].test("an address pasted "
        "from the keyboard over two lines is joined", (f) async {
      final half = f.view.address.length ~/ 2;
      await f.type(
        "${f.view.address.substring(0, half)}\n"
        "${f.view.address.substring(half)}",
      );
      await f.typeAmount("0.001");
      expect(f.address, f.view.address);
      expect(f.previewEnabled, isTrue);
    });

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

    for (final view in desktopCases) {
      testWithoutAnimation("a contact restored from a backup shows its label "
          "once picked in the address book ($view)", (tester) async {
        await _pickContact(tester, view, find.byType(AddressBookIcon), "");

        expect(fieldText(tester, view.addressField), "Bob");
      });
    }
  });
}
