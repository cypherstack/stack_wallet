import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:decimal/decimal.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/balance.dart';
import 'package:stackwallet/models/exchange/response_objects/trade.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/address.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/transaction.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/v2/transaction_v2.dart';
import 'package:stackwallet/models/isar/models/transaction_note.dart';
import 'package:stackwallet/models/send_view_auto_fill_data.dart';
import 'package:stackwallet/models/trade_wallet_lookup.dart';
import 'package:stackwallet/pages/cakepay/cakepay_confirm_send_view.dart';
import 'package:stackwallet/pages/exchange_view/confirm_change_now_send.dart';
import 'package:stackwallet/pages/send_view/confirm_transaction_view.dart';
import 'package:stackwallet/pages/send_view/frost_ms/recipient.dart';
import 'package:stackwallet/pages/send_view/send_view.dart';
import 'package:stackwallet/pages/send_view/sub_widgets/building_transaction_dialog.dart';
import 'package:stackwallet/pages/send_view/sub_widgets/sending_transaction_dialog.dart';
import 'package:stackwallet/pages/send_view/sub_widgets/transaction_fee_selection_sheet.dart';
import 'package:stackwallet/pages/shopinbit/shopinbit_confirm_send_view.dart';
import 'package:stackwallet/pages/slatepack/slatepack_dialog.dart';
import 'package:stackwallet/pages_desktop_specific/my_stack_view/wallet_view/sub_widgets/desktop_auth_send.dart';
import 'package:stackwallet/pages_desktop_specific/my_stack_view/wallet_view/sub_widgets/desktop_send.dart';
import 'package:stackwallet/providers/db/main_db_provider.dart';
import 'package:stackwallet/providers/desktop/storage_crypto_handler_provider.dart';
import 'package:stackwallet/providers/exchange/trade_sent_from_stack_lookup_provider.dart';
import 'package:stackwallet/providers/ui/fee_rate_type_state_provider.dart';
import 'package:stackwallet/providers/ui/preview_tx_button_state_provider.dart';
import 'package:stackwallet/providers/wallet/public_private_balance_state_provider.dart';
import 'package:stackwallet/services/event_bus/events/global/wallet_sync_status_changed_event.dart';
import 'package:stackwallet/services/event_bus/global_event_bus.dart';
import 'package:stackwallet/services/trade_sent_from_stack_service.dart';
import 'package:stackwallet/utilities/amount/amount.dart';
import 'package:stackwallet/utilities/send_records.dart';
import 'package:stackwallet/utilities/clipboard_interface.dart';
import 'package:stackwallet/utilities/desktop_password_service.dart';
import 'package:stackwallet/utilities/enums/fee_rate_type_enum.dart';
import 'package:stackwallet/utilities/enums/slatepack_method.dart';
import 'package:stackwallet/wallets/isar/providers/wallet_info_provider.dart';
import 'package:stackwallet/wallets/models/tx_data.dart';
import 'package:stackwallet/wallets/wallet/impl/zcash_wallet.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';
import 'package:stackwallet/widgets/custom_buttons/blue_text_button.dart';
import 'package:stackwallet/widgets/desktop/desktop_fee_dialog.dart';
import 'package:stackwallet/widgets/eth_fee_form.dart';
import 'package:stackwallet/widgets/fee_slider.dart';
import 'package:stackwallet/widgets/slatepack_method_toggle.dart';
import 'package:tuple/tuple.dart';
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

import '../../support/isar_test_utils.dart';
import 'support/fake_wallets.dart';
import 'support/send_view_cases.dart';
import 'support/send_view_harness.dart';

/// Whether the button that previews the send or creates the slate is enabled.
bool sendButtonEnabled(WidgetTester tester) => tester
    .widget<TextButton>(
      find.ancestor(
        of: find.textContaining(RegExp("^(Preview|Create slate)")),
        matching: find.byType(TextButton),
      ),
    )
    .enabled;

void main() {
  setUpAll(setUpSendViews);

  Future<void> enterAmount(
    WidgetTester tester,
    SendViewCase view,
    String amount,
  ) async {
    await enterField(tester, view.cryptoAmountField, amount);
    // Leaving the field applies the amount at once.
    FocusManager.instance.primaryFocus?.unfocus();
    await settle(tester);
  }

  Future<void> receive(
    WidgetTester tester,
    Wallet wallet,
    Balance balance,
  ) async {
    (wallet.info as TestWalletInfo).balance = balance;
    ProviderScope.containerOf(tester.element(find.byType(Scaffold).first))
        .refresh(pWalletBalance(wallet.walletId));
    await settle(tester);
  }

  Future<void> setSyncStatus(
    WidgetTester tester,
    FakeSyncDependentFeeWallet wallet,
    WalletSyncStatus status,
  ) async {
    wallet.isSynced = status == WalletSyncStatus.synced;
    GlobalEventBus.instance.fire(
      WalletSyncStatusChangedEvent(
        status,
        wallet.walletId,
        wallet.cryptoCurrency,
      ),
    );
    await settle(tester);
  }

  Finder inFeeChoice(Finder finder) => find.descendant(
    of: find.byWidgetPredicate(
      (widget) =>
          widget is TransactionFeeSelectionSheet || widget is DesktopFeeDialog,
    ),
    matching: finder,
  );

  Future<void> failHeldFeeRates(WidgetTester tester, FakeWallet fees) async {
    final held = fees.holdFeeRateFetches!;
    fees.holdFeeRateFetches = null;
    held.completeError(Exception("node down"));
    await settle(tester);
  }

  Future<RecordedRoutes> pumpCoinControl(WidgetTester tester) async {
    final routes = RecordedRoutes();
    await mobileCoin.pump(
      tester,
      balance: testBalance("1", 8),
      prefs: HarnessPrefs(enableCoinControl: true),
      onGenerateRoute: routes.generate,
    );
    await enterField(tester, mobileCoin.addressField, btcAddress);
    return routes;
  }

  final ethFeeViews = [
    (mobileCoin, "0.000042"),
    (desktopCoin, ""),
    (mobileEthToken, "0.00013"),
    (desktopEthToken, ""),
  ];

  group("the fee shown", () {
    for (final view in coinCases) {
      testWithoutAnimation("covers the OP_RETURN output of a public Firo send "
          "($view)", (tester) async {
        await view.pump(
          tester,
          wallet: FakeFiroWallet(),
          overrides: [
            publicPrivateBalanceStateProvider.overrideWithProvider(
              StateProvider((_) => BalanceType.public),
            ),
          ],
        );
        await enterField(
          tester,
          view.addressField,
          "firo:$firoExchangeAddress?amount=0.1&op_return=68656c6c6f",
        );
        await settle(tester);
        expect(find.textContaining("0.00001320"), findsOneWidget);

        await view.openFeeChoice(tester, "0.00001320");

        // Each rate's estimate plus its fee for the 16-vbyte OP_RETURN output.
        expect(find.textContaining("0.00001980"), findsOneWidget);
        expect(find.textContaining("0.00001320"), findsWidgets);
        expect(find.textContaining("0.00000660"), findsOneWidget);
      });

      testWithoutAnimation("follows the balance sent from ($view Firo)", (
        tester,
      ) async {
        await view.pump(tester, wallet: FakeFiroWallet());
        await enterAmount(tester, view, "0.1");
        expect(find.textContaining("0.00002000"), findsOneWidget);

        await sendFrom(tester, "Public balance");
        await settle(tester);

        expect(find.textContaining("0.00001000"), findsOneWidget);
        expect(find.textContaining("0.00002000"), findsNothing);
      });

      testWithoutAnimation("is calculated when reviewing ($view Xelis)", (
        tester,
      ) async {
        final wallet = FakeXelisWallet();
        await view.pump(tester, wallet: wallet);
        await enterAmount(tester, view, "0.12345678");

        await tester.tap(find.text("Calculated when reviewing"));
        await tester.pumpAndSettle();

        expect(find.text("Transaction fee"), findsOneWidget);
        expect(find.text("Calculated when reviewing"), findsOneWidget);
        expect(find.byType(TransactionFeeSelectionSheet), findsNothing);
        expect(find.text("Edit", findRichText: true), findsNothing);
        expect(wallet.feeRateFetches, 0);
        expect(wallet.feeEstimates, 0);
      });

      testWithoutAnimation(
        "is absent for a coin without fees ($view Epic Cash)",
        (tester) async {
          final wallet = FakeEpiccashWallet();
          await view.pump(tester, wallet: wallet);
          await enterField(tester, view.cryptoAmountField, "1");
          await settle(tester);

          expect(find.textContaining("Transaction fee"), findsNothing);
          expect(wallet.feeRateFetches, 0);
        },
      );

      testWithoutAnimation("is labelled as an estimate until Custom is picked "
          "($view)", (tester) async {
        await view.pump(tester);
        expect(find.text("Transaction fee (estimated)"), findsOneWidget);

        await view.openFeeChoice(tester, "0.00002000");
        await pick(tester, "Custom");

        expect(find.text("Transaction fee"), findsOneWidget);
      });

      testWithoutAnimation("is estimated for the whole balance with Send all "
          "($view)", (tester) async {
        final wallet = FakeBitcoinWallet();
        await view.pump(tester, wallet: wallet, balance: testBalance("1", 8));

        await tester.tap(find.text("Send all BTC", findRichText: true));
        FocusManager.instance.primaryFocus?.unfocus();
        await settle(tester);

        expect(
          wallet.feeEstimateAmounts.last,
          Amount.tryParseCanonicalAmount("1", fractionDigits: 8),
        );
      });

      testWithoutAnimation(
        "is estimated for the amount at the picked level ($view)",
        (tester) async {
          final wallet = FakeBitcoinWallet();
          await view.pump(tester, wallet: wallet);
          await view.openFeeChoice(tester, "0.00002000");
          await pick(tester, "Fast");

          await enterAmount(tester, view, "0.2");

          expect(
            wallet.feeEstimateAmounts.last,
            Amount.tryParseCanonicalAmount("0.2", fractionDigits: 8),
          );
          expect(find.textContaining("0.00003000"), findsOneWidget);
        },
      );

      testWithoutAnimation(
        "follows the funds the wallet can spend ($view Solana)",
        (tester) async {
          final wallet = FakeSolanaWallet();
          await view.pump(tester, wallet: wallet);
          await enterAmount(tester, view, "1");

          await receive(tester, wallet, testBalance("1", 9));

          expect(find.textContaining("0.000015000"), findsOneWidget);
        },
      );

      for (final (coin, newWallet, fee, balance)
          in <(String, FakeSyncDependentFeeWallet Function(), String, Balance)>[
            ("Monero", FakeMoneroWallet.new, "0.00002", testBalance("10", 12)),
            ("Wownero", FakeWowneroWallet.new, "0.0002", testBalance("10", 11)),
          ]) {
        testWithoutAnimation(
          "follows the wallet once it has synchronized ($view $coin)",
          (tester) async {
            final wallet = newWallet()..isSynced = false;
            await view.pump(tester, wallet: wallet, balance: balance);
            await enterAmount(tester, view, "1");
            expect(find.textContaining("Calculating"), findsOneWidget);

            await setSyncStatus(tester, wallet, WalletSyncStatus.synced);

            expect(find.textContaining(fee), findsOneWidget);
          },
        );
      }

      testWithoutAnimation(
        "stays while the synchronized wallet refreshes ($view Monero)",
        (tester) async {
          final wallet = FakeMoneroWallet();
          await view.pump(
            tester,
            wallet: wallet,
            balance: testBalance("10", 12),
          );
          await enterAmount(tester, view, "1");

          await setSyncStatus(tester, wallet, WalletSyncStatus.syncing);
          await enterAmount(tester, view, "1");

          expect(find.textContaining("0.00002"), findsOneWidget);
        },
      );

      testWithoutAnimation(
        "is estimated for the recipients' total ($view Monero)",
        (tester) async {
          final wallet = FakeMoneroWallet();
          await view.pump(tester, wallet: wallet);
          await enterField(
            tester,
            view.addressField,
            "monero:address0;address1?tx_amount=1;2",
          );
          await settle(tester);

          await tester.enterText(
            find.descendant(
              of: find.byType(Recipient).first,
              matching: find.byKey(view.cryptoAmountField),
            ),
            "5",
          );
          await settle(tester);

          expect(
            wallet.feeEstimateAmounts.last,
            Amount.tryParseCanonicalAmount("7", fractionDigits: 12),
          );
        },
      );
    }

    testWithoutAnimation("is the slow rate's fee (mobile Solana token)", (
      tester,
    ) async {
      await mobileSolToken.pump(tester, balance: testBalance("1", 9));
      await enterField(tester, mobileSolToken.cryptoAmountField, "1");
      await settle(tester);

      expect(find.text("Slow"), findsOneWidget);
      expect(find.text("~0.000010000 SOL"), findsOneWidget);
    });
  });

  group("the fee choice", () {
    for (final view in coinCases) {
      testWithoutAnimation("shows each level's confirmation time ($view)", (
        tester,
      ) async {
        await view.pump(tester);

        await view.openFeeChoice(tester, "0.00002000");

        expect(inFeeChoice(find.text("~10 minutes")), findsOneWidget);
        expect(inFeeChoice(find.text("~30 minutes")), findsOneWidget);
        expect(inFeeChoice(find.text("~1 hour")), findsOneWidget);
      });

      testWithoutAnimation(
        "shows the fees once the wallet has synchronized ($view Monero)",
        (tester) async {
          final wallet = FakeMoneroWallet()..isSynced = false;
          await view.pump(
            tester,
            wallet: wallet,
            balance: testBalance("10", 12),
          );
          await enterAmount(tester, view, "1");
          await view.openFeeChoice(tester, "Calculating");

          await setSyncStatus(tester, wallet, WalletSyncStatus.synced);

          expect(inFeeChoice(find.textContaining("0.00002")), findsOneWidget);
        },
      );

      testWithoutAnimation("leaves the form at the picked level and its fee "
          "($view)", (tester) async {
        final wallet = FakeBitcoinWallet();
        await view.pump(tester, wallet: wallet);
        await enterAmount(tester, view, "0.1");
        await view.openFeeChoice(tester, "0.00002000");
        final estimates = wallet.feeEstimates;

        await pick(tester, "Fast");

        expect(find.textContaining("Fast"), findsOneWidget);
        expect(find.textContaining("0.00003000"), findsOneWidget);
        expect(wallet.feeEstimates, estimates);
      });

      testWithoutAnimation("offers no custom rate for Solana ($view)", (
        tester,
      ) async {
        await view.pump(
          tester,
          wallet: FakeSolanaWallet(),
          balance: testBalance("1", 9),
        );
        await enterAmount(tester, view, "1");

        await view.openFeeChoice(tester, "0.000015000");

        expect(inFeeChoice(find.textContaining("0.000020000")), findsOneWidget);
        expect(find.text("Custom"), findsNothing);
      });

      testWithoutAnimation(
        "offers the edit fees for cryptonote coins ($view)",
        (tester) async {
          await view.pump(tester, wallet: FakeMoneroWallet());
          await enterAmount(tester, view, "1");

          await view.openFeeChoice(tester, "0.00002");

          expect(inFeeChoice(find.textContaining("0.00003")), findsOneWidget);
        },
      );

      testWithoutAnimation("is absent for Spark ($view Firo)", (tester) async {
        await view.pump(tester, wallet: FakeFiroWallet());
        await enterAmount(tester, view, "0.1");

        await tester.tap(find.textContaining("0.00002000").last);
        await tester.pumpAndSettle();

        expect(find.byType(TransactionFeeSelectionSheet), findsNothing);
        expect(find.text("Edit", findRichText: true), findsNothing);
      });
    }

    for (final (view, coin, wallet, fee, balance)
        in <(SendViewCase, String, Wallet Function(), String, Balance)>[
          (
            mobileCoin,
            "Stellar",
            FakeStellarWallet.new,
            "0.00001",
            testBalance("10", 7),
          ),
          (
            mobileCoin,
            "Cardano",
            FakeCardanoWallet.new,
            "0.17",
            testBalance("10", 6),
          ),
          (
            desktopCoin,
            "Cardano",
            FakeCardanoWallet.new,
            "0.17",
            testBalance("10", 6),
          ),
        ]) {
      testWithoutAnimation("is absent for $coin ($view)", (tester) async {
        await view.pump(tester, wallet: wallet(), balance: balance);
        await enterAmount(tester, view, "1");

        await tester.tap(find.textContaining(fee).last);
        await tester.pumpAndSettle();

        expect(find.byType(TransactionFeeSelectionSheet), findsNothing);
        expect(find.text("Edit", findRichText: true), findsNothing);
      });
    }

    for (final (view, fee) in ethFeeViews) {
      testWithoutAnimation("offers a custom Ethereum fee ($view)", (
        tester,
      ) async {
        await view.pump(tester, wallet: FakeEthereumWallet());
        await enterAmount(tester, view, "1");
        await view.openFeeChoice(tester, fee);

        await pick(tester, "Custom");

        expect(find.byType(EthFeeForm), findsOneWidget);
      });
    }

    testWithoutAnimation(
      "offers no custom rate once sent from the private balance "
      "(mobile Firo)",
      (tester) async {
        await mobileCoin.pump(tester, wallet: FakeFiroWallet());
        await sendFrom(tester, "Public balance");
        await settle(tester);
        await mobileCoin.openFeeChoice(tester, "0.00001000");
        await pick(tester, "Custom");

        await sendFrom(tester, "Private balance");

        expect(find.byType(FeeSlider), findsNothing);
      },
    );

    testWithoutAnimation("opens from an Edit click that ends the amount typing "
        "(desktop)", (tester) async {
      await desktopCoin.pump(tester);
      await enterField(tester, desktopCoin.cryptoAmountField, "0.01");
      final edit = find.ancestor(
        of: find.text("Edit", findRichText: true),
        matching: find.byType(CustomTextButton),
      );

      FocusManager.instance.primaryFocus?.unfocus();
      final click = await tester.startGesture(
        tester.getRect(edit).centerLeft + const Offset(4, 0),
      );
      await tester.pump();
      await click.up();
      await tester.pumpAndSettle();

      expect(find.byType(DesktopFeeDialog), findsOneWidget);
    });
  });

  group("the fee sent", () {
    for (final view in coinCases) {
      testWithoutAnimation("is the custom rate picked ($view)", (tester) async {
        final wallet = FakeBitcoinWallet();
        await view.pump(tester, wallet: wallet, balance: testBalance("1", 8));
        await enterField(tester, view.addressField, btcAddress);
        await enterField(tester, view.cryptoAmountField, "0.1");
        await settle(tester);
        await view.openFeeChoice(tester, "0.00002000");
        final rate = await setCustomRate(tester);
        await view.preview(tester);

        expect(rate, greaterThan(1));
        expect(wallet.prepared!.feeRateType, FeeRateType.custom);
        expect(wallet.prepared!.satsPerVByte, rate);
      });

      testWithoutAnimation(
        "starts the custom rate over once a level was picked "
        "($view)",
        (tester) async {
          final wallet = FakeBitcoinWallet();
          await view.pump(tester, wallet: wallet, balance: testBalance("1", 8));
          await enterField(tester, view.addressField, btcAddress);
          await enterAmount(tester, view, "0.1");
          await view.openFeeChoice(tester, "0.00002000");
          await setCustomRate(tester);
          await view.openFeeChoice(tester, "Custom");
          await pick(tester, "Fast");
          await view.openFeeChoice(tester, "0.00003000");

          await pick(tester, "Custom");
          final rate = sliderRate(tester);
          await view.preview(tester);

          expect(wallet.prepared!.satsPerVByte, rate);
        },
      );

      testWithoutAnimation(
        "starts the custom rate over once the private balance hid it "
        "($view Firo)",
        (tester) async {
          final wallet = FakeFiroWallet();
          await view.pump(tester, wallet: wallet, balance: testBalance("1", 8));
          await sendFrom(tester, "Public balance");
          await settle(tester);
          await view.openFeeChoice(tester, "0.00001000");
          await setCustomRate(tester);
          await sendFrom(tester, "Private balance");
          await sendFrom(tester, "Public balance");
          await enterField(tester, view.addressField, firoAddress);
          await enterAmount(tester, view, "0.1");

          final rate = sliderRate(tester);
          await view.preview(tester);

          expect(wallet.prepared!.satsPerVByte, rate);
        },
      );

      testWithoutAnimation(
        "starts at the Average level in a new send form ($view)",
        (tester) async {
          final wallet = FakeBitcoinWallet();
          await view.pump(tester, wallet: wallet, balance: testBalance("1", 8));
          await view.openFeeChoice(tester, "0.00002000");
          await pick(tester, "Fast");
          final navigator = Navigator.of(
            tester.element(find.byType(Scaffold).first),
          );
          unawaited(
            navigator.pushReplacement(
              MaterialPageRoute<void>(builder: (_) => const SizedBox()),
            ),
          );
          await tester.pumpAndSettle();
          unawaited(
            navigator.pushReplacement(
              MaterialPageRoute<void>(
                builder: (_) => Scaffold(body: view.view(wallet)),
              ),
            ),
          );
          await tester.pumpAndSettle();

          await enterField(tester, view.addressField, btcAddress);
          await enterAmount(tester, view, "0.1");
          await view.preview(tester);

          expect(wallet.prepared!.feeRateType, FeeRateType.average);
        },
      );
    }

    for (final (view, fee) in ethFeeViews) {
      Future<FakeWallet> pumpCustomEthFee(WidgetTester tester) async {
        final wallet = FakeEthereumWallet();
        await view.pump(tester, wallet: wallet, balance: testBalance("1", 18));
        await enterField(tester, view.addressField, testEthContract.address);
        await enterAmount(tester, view, "0.1");
        await view.openFeeChoice(tester, fee);
        await pick(tester, "Custom");
        await enterField(tester, const Key("ethMaxFeePerGasField"), "50");
        await enterField(
          tester,
          const Key("ethMaxPriorityFeePerGasField"),
          "2",
        );
        return view.feeEstimator(wallet);
      }

      testWithoutAnimation(
        "drops the custom Ethereum fee once a level is picked "
        "($view)",
        (tester) async {
          final sender = await pumpCustomEthFee(tester);
          await view.openFeeChoice(tester, "Custom");

          await pick(tester, "Fast");
          await view.preview(tester);

          expect(sender.prepared!.ethEIP1559Fee, isNull);
        },
      );

      testWithoutAnimation(
        "drops the custom Ethereum fee once another send form sets "
        "a level ($view)",
        (tester) async {
          final sender = await pumpCustomEthFee(tester);

          ProviderScope.containerOf(tester.element(find.byType(EthFeeForm)))
                  .read(pFeeRateType.notifier)
                  .state =
              FeeRateType.average;
          await tester.pumpAndSettle();
          await view.preview(tester);

          expect(sender.prepared!.ethEIP1559Fee, isNull);
        },
      );
    }
  });

  group("the fee sent to coin control", () {
    /// The amount coin control is opened with.
    Future<Object?> selectCoins(
      WidgetTester tester,
      RecordedRoutes routes,
    ) async {
      await tester.tap(find.text("Select coins", findRichText: true));
      await settle(tester);
      return (routes.arguments.single! as Tuple4).item3;
    }

    testWithoutAnimation("is the picked level's fee (mobile)", (tester) async {
      final routes = await pumpCoinControl(tester);
      await enterAmount(tester, mobileCoin, "0.1");
      await mobileCoin.openFeeChoice(tester, "0.00002000");
      await pick(tester, "Fast");

      expect(
        await selectCoins(tester, routes),
        Amount.tryParseCanonicalAmount("0.10003", fractionDigits: 8),
      );
    });

    testWithoutAnimation("is none with a custom fee (mobile)", (tester) async {
      final routes = await pumpCoinControl(tester);
      await enterAmount(tester, mobileCoin, "0.1");
      await mobileCoin.openFeeChoice(tester, "0.00002000");
      await pick(tester, "Custom");

      expect(
        await selectCoins(tester, routes),
        Amount.tryParseCanonicalAmount("0.1", fractionDigits: 8),
      );
    });
  });

  group("a failed fee", () {
    for (final (view, newWallet) in <(SendViewCase, Wallet Function())>[
      (mobileCoin, FakeBitcoinWallet.new),
      (desktopCoin, FakeBitcoinWallet.new),
      (mobileEthToken, FakeEthereumWallet.new),
      (desktopEthToken, FakeEthereumWallet.new),
    ]) {
      testWithoutAnimation("shows as calculating ($view)", (tester) async {
        final wallet = newWallet();
        final fees = view.feeEstimator(wallet)
          ..feeError = Exception("node down");
        await view.pump(tester, wallet: wallet);
        await enterAmount(tester, view, "1");
        final estimates = fees.feeEstimates;

        await enterField(tester, view.addressField, "a");
        await enterField(tester, view.addressField, "ab");

        expect(estimates, greaterThan(0));
        expect(fees.feeEstimates, estimates);
        expect(find.textContaining("Calculating"), findsOneWidget);
      });

      testWithoutAnimation("is estimated again once typing pauses ($view)", (
        tester,
      ) async {
        final wallet = newWallet();
        final fees = view.feeEstimator(wallet)..feeError = Exception("down");
        await view.pump(tester, wallet: wallet);
        await enterAmount(tester, view, "1");
        final estimates = fees.feeEstimates;

        await enterField(tester, view.cryptoAmountField, "2");
        await settle(tester);

        expect(fees.feeEstimates, estimates + 1);
      });

      testWithoutAnimation(
        "is estimated again when the amount field loses focus ($view)",
        (tester) async {
          final wallet = newWallet();
          final fees = view.feeEstimator(wallet)..feeError = Exception("down");
          await view.pump(tester, wallet: wallet);
          await enterAmount(tester, view, "1");
          final estimates = fees.feeEstimates;

          await enterAmount(tester, view, "1");

          expect(fees.feeEstimates, estimates + 1);
        },
      );
    }

    testWithoutAnimation("is fetched again by a balance switch (mobile Firo)", (
      tester,
    ) async {
      final wallet = FakeFiroWallet()..holdFeeRateFetches = Completer<void>();
      await mobileCoin.pump(tester, wallet: wallet);
      await enterAmount(tester, mobileCoin, "0.1");
      await sendFrom(tester, "Public balance");
      await sendFrom(tester, "Private balance");
      await failHeldFeeRates(tester, wallet);

      await sendFrom(tester, "Public balance");

      expect(find.textContaining("0.00001000"), findsOneWidget);
      expect(wallet.feeRateFetches, 2);
    });

    testWithoutAnimation(
      "is fetched again by a balance switch (desktop Firo)",
      (tester) async {
        final wallet = FakeFiroWallet()..failingFeeRateFetches = 2;
        await desktopCoin.pump(tester, wallet: wallet);
        await sendFrom(tester, "Public balance");
        await sendFrom(tester, "Private balance");

        await sendFrom(tester, "Public balance");

        expect(find.textContaining("0.00001000"), findsOneWidget);
        expect(wallet.feeRateFetches, 3);
      },
    );

    testWithoutAnimation(
      "falls back to the minimum fee (mobile Solana token)",
      (tester) async {
        final wallet = FakeSolanaWallet()..feeError = Exception("node down");
        await mobileSolToken.pump(tester, wallet: wallet);

        await enterField(tester, mobileSolToken.cryptoAmountField, "1");
        await settle(tester);

        expect(wallet.feeEstimates, greaterThan(0));
        expect(find.textContaining("0.000005"), findsOneWidget);
      },
    );

    testWithoutAnimation("is logged (mobile Solana token)", (tester) async {
      final wallet = FakeSolanaWallet()..feeError = Exception("node down");

      final logged = await logs(() async {
        await mobileSolToken.pump(
          tester,
          wallet: wallet,
          balance: testBalance("1", 9),
        );
        await enterAmount(tester, mobileSolToken, "1");
      });

      expect(
        logged,
        contains(contains("Failed to calculate Solana token fees")),
      );
    });

    testWithoutAnimation(
      "is fetched again once typing pauses (mobile Solana token)",
      (tester) async {
        final wallet = FakeSolanaWallet()..failingFeeRateFetches = 1;
        await mobileSolToken.pump(
          tester,
          wallet: wallet,
          balance: testBalance("1", 9),
        );

        await enterAmount(tester, mobileSolToken, "1");

        expect(wallet.feeRateFetches, 2);
        expect(find.text("~0.000010000 SOL"), findsOneWidget);
      },
    );
  });

  group("fee rates", () {
    for (final view in coinCases) {
      testWithoutAnimation("are fetched once for every amount ($view)", (
        tester,
      ) async {
        final wallet = FakeBitcoinWallet();
        await view.pump(tester, wallet: wallet);
        await enterAmount(tester, view, "0.1");

        await enterAmount(tester, view, "0.2");

        expect(wallet.feeRateFetches, 1);
      });

      testWithoutAnimation(
        "are fetched fresh each time the fee choice opens ($view)",
        (tester) async {
          final wallet = FakeBitcoinWallet();
          await view.pump(tester, wallet: wallet);
          await enterAmount(tester, view, "0.1");
          await view.openFeeChoice(tester, "0.00002000");
          await pick(tester, "Average");
          final fetches = wallet.feeRateFetches;
          wallet.feeRateFactor = 2;

          await view.openFeeChoice(tester, "0.00002000");

          expect(wallet.feeRateFetches, fetches + 1);
          expect(
            inFeeChoice(find.textContaining("0.00004000")),
            findsOneWidget,
          );
        },
      );
    }
  });

  group("fee estimates", () {
    for (final view in coinCases) {
      testWithoutAnimation("follow the amount typed last ($view)", (
        tester,
      ) async {
        final wallet = FakeBitcoinWallet();
        await view.pump(tester, wallet: wallet);
        final estimates = wallet.feeEstimateAmounts.length;

        await tester.enterText(find.byKey(view.cryptoAmountField), "0.1");
        await tester.pump(const Duration(milliseconds: 100));
        await tester.enterText(find.byKey(view.cryptoAmountField), "0.2");
        await settle(tester);

        expect(wallet.feeEstimateAmounts.sublist(estimates), [
          Amount.tryParseCanonicalAmount("0.2", fractionDigits: 8),
        ]);
      });

      testWithoutAnimation(
        "follow the recipients' total typed last ($view Monero)",
        (tester) async {
          final wallet = FakeMoneroWallet();
          await view.pump(tester, wallet: wallet);
          await enterField(
            tester,
            view.addressField,
            "monero:address0;address1?tx_amount=1;2",
          );
          await settle(tester);
          final estimates = wallet.feeEstimateAmounts.length;
          final amountField = find.descendant(
            of: find.byType(Recipient).first,
            matching: find.byKey(view.cryptoAmountField),
          );

          await tester.enterText(amountField, "5");
          await tester.pump(const Duration(milliseconds: 100));
          await tester.enterText(amountField, "6");
          await settle(tester);

          expect(wallet.feeEstimateAmounts.sublist(estimates), [
            Amount.tryParseCanonicalAmount("8", fractionDigits: 12),
          ]);
        },
      );
    }
  });

  group("the send view", () {
    for (final (name, walletFactory) in <(String, FakeWallet Function())>[
      ("Epic Cash", FakeEpiccashWallet.new),
      ("MWC", FakeMimblewimblecoinWallet.new),
    ]) {
      for (final view in coinCases) {
        testWithoutAnimation(
          "creates a manual slate directly without estimating or confirming "
          "($view $name)",
          (tester) async {
            final wallet = walletFactory();
            int slateCreates() => wallet is FakeEpiccashWallet
                ? wallet.slateCreates
                : (wallet as FakeMimblewimblecoinWallet).slateCreates;
            await view.pump(
              tester,
              wallet: wallet as Wallet,
              balance: testBalance("10", wallet.cryptoCurrency.fractionDigits),
              overrides: [
                pSelectedSlatepackMethod(wallet.walletId).overrideWithProvider(
                  StateProvider<SlatepackMethod?>(
                    (_) => SlatepackMethod.slatepack,
                  ),
                ),
              ],
            );
            await enterAmount(tester, view, "1");

            final createLabel = name == "Epic Cash"
                ? "Create slate"
                : "Create slatepack";
            expect(find.text(createLabel), findsOneWidget);

            await view.preview(tester, label: createLabel);

            expect(slateCreates(), 1);
            expect(wallet.prepared, isNull);
            expect(wallet.feeEstimates, 0);
            expect(find.byType(ConfirmTransactionView), findsNothing);
            expect(find.byType(DesktopAuthSend), findsNothing);
            expect(find.byType(SlatepackDialog), findsOneWidget);
          },
        );
      }
    }

    for (final view in coinCases) {
      testWithoutAnimation(
        "a recipient-capable manual slate still bypasses fee confirmation "
        "and PIN ($view)",
        (tester) async {
          final wallet = FakeRecipientSlateWallet();
          await view.pump(
            tester,
            wallet: wallet,
            balance: testBalance("10", 8),
            overrides: [
              pSelectedSlatepackMethod(wallet.walletId).overrideWithProvider(
                StateProvider<SlatepackMethod?>(
                  (_) => SlatepackMethod.slatepack,
                ),
              ),
            ],
          );
          await enterAmount(tester, view, "1");
          await enterField(
            tester,
            const Key("slatepackRecipientFieldKey"),
            "grin1recipient",
          );

          await view.preview(tester, label: "Create slate");

          expect(wallet.slateCreates, 1);
          expect(wallet.requestedSlateRecipient, "grin1recipient");
          expect(wallet.prepared, isNull);
          expect(wallet.feeEstimates, 0);
          expect(find.byType(ConfirmTransactionView), findsNothing);
          expect(find.byType(DesktopAuthSend), findsNothing);
          expect(find.byType(SlatepackDialog), findsOneWidget);
        },
      );

      testWithoutAnimation(
        "a manual-slate address entered on the Address tab uses the same "
        "direct flow ($view)",
        (tester) async {
          final wallet = FakeRecipientSlateWallet();
          await view.pump(
            tester,
            wallet: wallet,
            balance: testBalance("10", 8),
            overrides: [
              pSelectedSlatepackMethod(wallet.walletId).overrideWithProvider(
                StateProvider<SlatepackMethod?>((_) => SlatepackMethod.relay),
              ),
            ],
          );
          await enterField(
            tester,
            view.addressField,
            "https://manual-slate.example",
          );
          await enterAmount(tester, view, "1");

          expect(find.text("Create slate"), findsOneWidget);
          expect(find.textContaining("Transaction fee"), findsNothing);
          expect(find.text("Calculated when reviewing"), findsNothing);

          await view.preview(tester, label: "Create slate");

          expect(wallet.slateCreates, 1);
          expect(
            wallet.requestedSlateRecipient,
            "https://manual-slate.example",
          );
          expect(wallet.prepared, isNull);
          expect(wallet.feeEstimates, 0);
          expect(find.byType(ConfirmTransactionView), findsNothing);
          expect(find.byType(DesktopAuthSend), findsNothing);
          expect(find.byType(SlatepackDialog), findsOneWidget);
        },
      );
      testWithoutAnimation(
        "in Slatepack mode a manual-slate address left on the Address tab "
        "does not pick the recipient ($view)",
        (tester) async {
          final wallet = FakeRecipientSlateWallet();
          await view.pump(
            tester,
            wallet: wallet,
            balance: testBalance("10", 8),
            overrides: [
              pSelectedSlatepackMethod(wallet.walletId).overrideWithProvider(
                StateProvider<SlatepackMethod?>((_) => SlatepackMethod.relay),
              ),
            ],
          );
          await enterField(
            tester,
            view.addressField,
            "https://manual-slate.example",
          );
          ProviderScope.containerOf(
                tester.element(find.byKey(view.addressField)),
              ).read(pSelectedSlatepackMethod(wallet.walletId).notifier).state =
              SlatepackMethod.slatepack;
          await tester.pumpAndSettle();
          await enterAmount(tester, view, "1");
          await enterField(
            tester,
            const Key("slatepackRecipientFieldKey"),
            "grin1recipient",
          );

          await view.preview(tester, label: "Create slate");

          expect(wallet.slateCreates, 1);
          expect(wallet.requestedSlateRecipient, "grin1recipient");
        },
      );
    }

    for (final (coin, wallet) in <(String, Wallet Function())>[
      ("Epic Cash", FakeEpiccashWallet.new),
      ("Xelis", FakeXelisWallet.new),
    ]) {
      testWithoutAnimation("rebuilds nothing for an amount without a fee "
          "(mobile $coin)", (tester) async {
        await mobileCoin.pump(tester, wallet: wallet());
        await tester.enterText(find.byKey(mobileCoin.cryptoAmountField), "1");
        await tester.pump();

        await tester.binding.delayed(const Duration(seconds: 1));

        expect(tester.element(find.byType(SendView)).dirty, isFalse);
      });
    }

    testWithoutAnimation(
      "aborts instead of crashing if method switches during unfocus delay",
      (tester) async {
        final wallet = FakeEpiccashWallet();
        await mobileCoin.pump(
          tester,
          wallet: wallet,
          balance: testBalance("10", wallet.cryptoCurrency.fractionDigits),
          overrides: [
            pSelectedSlatepackMethod(wallet.walletId).overrideWithProvider(
              StateProvider<SlatepackMethod?>((_) => SlatepackMethod.slatepack),
            ),
          ],
        );
        await enterAmount(tester, mobileCoin, "1");

        await tester.tap(find.text("Create slate"));
        await tester.pump(const Duration(milliseconds: 20));
        ProviderScope.containerOf(tester.element(find.byType(SendView)))
                .read(pSelectedSlatepackMethod(wallet.walletId).notifier)
                .state =
            SlatepackMethod.relay;
        await settle(tester);

        expect(wallet.slateCreates, 0);
        expect(wallet.prepared, isNull);
        expect(tester.takeException(), isNull);
      },
    );

    for (final (name, walletFactory, validAddress)
        in <(String, Wallet Function(), String)>[
          ("Epic Cash", FakeEpiccashWallet.new, "alice@epicbox.example"),
          ("MWC", FakeMimblewimblecoinWallet.new, "mwc1validtestaddress"),
        ]) {
      for (final view in coinCases) {
        testWithoutAnimation(
          "switching method to slate and back keeps a valid address "
          "($view $name)",
          (tester) async {
            final wallet = walletFactory();
            await view.pump(
              tester,
              wallet: wallet,
              balance: testBalance("10", wallet.cryptoCurrency.fractionDigits),
              overrides: [
                pSelectedSlatepackMethod(wallet.walletId).overrideWithProvider(
                  StateProvider<SlatepackMethod?>((_) => SlatepackMethod.relay),
                ),
              ],
            );
            await enterField(tester, view.addressField, validAddress);
            await enterAmount(tester, view, "1");

            expect(find.text("Invalid address"), findsNothing);
            expect(sendButtonEnabled(tester), isTrue);

            await tester.tap(find.byType(SlatepackMethodToggle));
            await settle(tester);
            await tester.pump();
            await tester.pump();
            expect(find.text("Invalid address"), findsNothing);
            expect(sendButtonEnabled(tester), isTrue);

            await tester.tap(find.byType(SlatepackMethodToggle));
            await settle(tester);
            expect(find.text("Invalid address"), findsNothing);
            expect(sendButtonEnabled(tester), isTrue);
          },
        );
      }
    }

    for (final view in coinCases) {
      testWithoutAnimation(
        "hides an invalid address in slate mode and restores it on return "
        "($view Epic Cash)",
        (tester) async {
          final wallet = FakeEpiccashWallet();
          await view.pump(
            tester,
            wallet: wallet,
            balance: testBalance("10", wallet.cryptoCurrency.fractionDigits),
            overrides: [
              pSelectedSlatepackMethod(wallet.walletId).overrideWithProvider(
                StateProvider<SlatepackMethod?>((_) => SlatepackMethod.relay),
              ),
            ],
          );
          await enterField(tester, view.addressField, "not-a-valid-address");
          await enterAmount(tester, view, "1");

          expect(find.text("Invalid address"), findsOneWidget);
          expect(sendButtonEnabled(tester), isFalse);

          await tester.tap(find.byType(SlatepackMethodToggle));
          await settle(tester);
          expect(find.text("Invalid address"), findsNothing);
          expect(sendButtonEnabled(tester), isTrue);

          await tester.tap(find.byType(SlatepackMethodToggle));
          await settle(tester);
          expect(find.text("Invalid address"), findsOneWidget);
          expect(sendButtonEnabled(tester), isFalse);
        },
      );
    }

    for (final desktop in [false, true]) {
      testWithoutAnimation(
        "MWC address-book contact stays valid when switching to Automatic "
        "(${desktop ? 'desktop' : 'mobile'})",
        (tester) async {
          final wallet = FakeMimblewimblecoinWallet();
          final contactData = SendViewAutoFillData(
            address: "mwcmqs://contact.example",
            contactLabel: "Alice",
            amount: Decimal.one,
          );
          await pumpSendView(
            tester,
            wallet: wallet,
            desktop: desktop,
            balance: testBalance("10", wallet.cryptoCurrency.fractionDigits),
            view: desktop
                ? DesktopSend(
                    walletId: wallet.walletId,
                    autoFillData: contactData,
                  )
                : SendView(
                    walletId: wallet.walletId,
                    coin: wallet.cryptoCurrency,
                    autoFillData: contactData,
                  ),
          );
          await settle(tester);
          await tester.pump();
          await tester.pump();

          final container = ProviderScope.containerOf(
            tester.element(find.byType(SlatepackMethodToggle)),
          );
          expect(find.text("Invalid address"), findsNothing);
          expect(container.read(pIsSlatepack(wallet.walletId)), isTrue);

          await tester.tap(find.byType(SlatepackMethodToggle));
          await settle(tester);
          expect(container.read(pIsSlatepack(wallet.walletId)), isFalse);
          expect(find.text("Invalid address"), findsNothing);
          expect(sendButtonEnabled(tester), isTrue);
        },
      );
    }

    testWithoutAnimation(
      "DesktopSend does not persist stale payment-URI note on manual slatepack",
      (tester) async {
        final wallet = FakeEpiccashWallet();
        final db = _RecordingNotesDb();
        final clipboard = FakeClipboard();
        await clipboard.setData(
          const ClipboardData(
            text: "epic:alice@epicbox.example?amount=1&message=hidden",
          ),
        );
        await pumpSendView(
          tester,
          wallet: wallet,
          desktop: true,
          balance: testBalance("10", wallet.cryptoCurrency.fractionDigits),
          overrides: [
            mainDBProvider.overrideWithValue(db),
            pSelectedSlatepackMethod(wallet.walletId).overrideWithProvider(
              StateProvider<SlatepackMethod?>((_) => SlatepackMethod.relay),
            ),
          ],
          view: DesktopSend(walletId: wallet.walletId, clipboard: clipboard),
        );

        await tester.tap(
          find.byKey(const Key("sendViewPasteAddressFieldButtonKey")),
        );
        await settle(tester);

        await tester.tap(
          find.byKey(const Key("sendViewClearAddressFieldButtonKey")),
        );
        await settle(tester);

        await tester.tap(find.byType(SlatepackMethodToggle));
        await settle(tester);
        await desktopCoin.preview(tester, label: "Create slate");

        expect(wallet.slateCreates, 1);
        expect(wallet.lastMessage, isNull);
        expect(db.notes, isEmpty);
        expect(find.text("Local note not saved"), findsNothing);
        expect(find.byType(SlatepackDialog), findsOneWidget);
      },
    );
  });

  group("the Zcash memo field", () {
    late String shielded;
    setUpAll(() async {
      final seed = zcash.nativeMnemonicToSeed(
        'abandon abandon abandon abandon abandon abandon abandon abandon '
        'abandon abandon abandon about',
      );
      shielded = (await zcash.deriveAddress(
        seedHex: seed.seedHex,
        network: zcash.ZcashNetwork.mainnet,
      )).ua;
    });

    for (final view in coinCases) {
      testWithoutAnimation(
        "a route opened over a Zcash preview stays, and the confirmation waits for it ($view)",
        (tester) async {
          final wallet = _PreviewWallet();
          await view.pump(tester, wallet: wallet, balance: testBalance('3', 8));
          await enterField(tester, view.addressField, shielded);
          await enterAmount(tester, view, "1");
          await tester.tap(find.text(view.previewLabel));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));
          expect(wallet.prepared, isNotNull);
          final nav = Navigator.of(
            tester.element(find.byKey(view.addressField, skipOffstage: false)),
            rootNavigator: true,
          );
          final newer = MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('New page')),
          );
          unawaited(nav.push(newer));
          await tester.pumpAndSettle();
          expect(newer.isCurrent, isTrue);
          await tester.pump(const Duration(seconds: 3));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));
          expect([newer.isActive, newer.isCurrent], [true, true]);
          expect(find.byType(ConfirmTransactionView), findsNothing);

          nav.pop();
          await tester.pumpAndSettle();
          expect(find.byType(ConfirmTransactionView), findsOneWidget);
          expect(find.byType(BuildingTransactionDialog), findsNothing);
          expect(wallet.released, isNull);
        },
      );

      testWithoutAnimation(
        "a failed Zcash preview leaves the route over it, and is told once "
        "that is gone ($view)",
        (tester) async {
          final wallet = _PreviewWallet()..failure = StateError("No funds");
          await view.pump(tester, wallet: wallet, balance: testBalance('3', 8));
          await enterField(tester, view.addressField, shielded);
          await enterAmount(tester, view, "1");
          await tester.tap(find.text(view.previewLabel));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));
          final nav = Navigator.of(
            tester.element(find.byKey(view.addressField, skipOffstage: false)),
            rootNavigator: true,
          );
          final newer = MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('New page')),
          );
          unawaited(nav.push(newer));
          await tester.pump(const Duration(seconds: 3));
          await tester.pumpAndSettle();
          expect(newer.isCurrent, isTrue);
          expect(find.text("Transaction failed"), findsNothing);
          nav.pop();
          await tester.pumpAndSettle();
          expect(find.text("Transaction failed"), findsOneWidget);
          expect(find.byType(BuildingTransactionDialog), findsNothing);
        },
      );

      testWithoutAnimation(
        "a Zcash preview whose screen is gone is released ($view)",
        (tester) async {
          final wallet = _PreviewWallet();
          await view.pump(tester, wallet: wallet, balance: testBalance('3', 8));
          await enterField(tester, view.addressField, shielded);
          await enterAmount(tester, view, "1");
          await tester.tap(find.text(view.previewLabel));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));
          final nav = Navigator.of(
            tester.element(find.byKey(view.addressField, skipOffstage: false)),
            rootNavigator: true,
          );
          final other = MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('New page')),
          );
          unawaited(nav.pushAndRemoveUntil(other, (_) => false));
          await tester.pump(const Duration(seconds: 3));
          await tester.pumpAndSettle();
          expect(other.isCurrent, isTrue);
          expect(find.byType(ConfirmTransactionView), findsNothing);
          expect(wallet.released, isNotNull);
          expect(tester.takeException(), isNull);
        },
      );

      testWithoutAnimation(
        "a request without an amount drops that of the one before ($view)",
        (tester) async {
          await view.pump(tester, wallet: FakeZcashWallet());
          scannerOf(tester).rawContent = "zcash:$shielded?amount=2";
          await tester.tap(find.byKey(view.scanButton));
          await tester.pumpAndSettle();
          expect(fieldText(tester, view.cryptoAmountField), "2");
          await tester.tap(
            find.byKey(const Key("sendViewClearAddressFieldButtonKey")),
          );
          await tester.pumpAndSettle();
          scannerOf(tester).rawContent = "zcash:$shielded?memo=aGk";
          await tester.tap(find.byKey(view.scanButton));
          await tester.pumpAndSettle();
          expect(fieldText(tester, memoField), "hi");
          expect(fieldText(tester, view.cryptoAmountField), isEmpty);
          expect(view.previewEnabled(tester), isFalse);

          // An amount the user entered is not the request's.
          await enterAmount(tester, view, "3");
          await tester.tap(
            find.byKey(const Key("sendViewClearAddressFieldButtonKey")),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.byKey(view.scanButton));
          await tester.pumpAndSettle();
          expect(fieldText(tester, view.cryptoAmountField), "3");
        },
      );

      testWithoutAnimation("a scanned request fills the memo ($view)", (
        tester,
      ) async {
        await view.pump(tester, wallet: FakeZcashWallet());
        // "Thank you" as base64url.
        scannerOf(tester).rawContent =
            "zcash:$shielded?amount=2&memo=VGhhbmsgeW91";

        await tester.tap(find.byKey(view.scanButton));
        await tester.pumpAndSettle();

        expect(fieldText(tester, view.addressField), shielded);
        expect(fieldText(tester, view.cryptoAmountField), "2");
        expect(
          fieldText(tester, const Key("sendViewMemoFieldKey")),
          "Thank you",
        );

        // A request without a memo leaves none of the last one.
        await tester.tap(
          find.byKey(const Key("sendViewClearAddressFieldButtonKey")),
        );
        await tester.pumpAndSettle();
        scannerOf(tester).rawContent = "zcash:$shielded?amount=1";
        await tester.tap(find.byKey(view.scanButton));
        await tester.pumpAndSettle();
        expect(fieldText(tester, const Key("sendViewMemoFieldKey")), "");
      });

      testWithoutAnimation("a request's memo is not kept for another "
          "address ($view)", (tester) async {
        await view.pump(tester, wallet: FakeZcashWallet());
        scannerOf(tester).rawContent =
            "zcash:$shielded?amount=2&memo=VGhhbmsgeW91";
        await tester.tap(find.byKey(view.scanButton));
        await tester.pumpAndSettle();
        expect(
          fieldText(tester, const Key("sendViewMemoFieldKey")),
          "Thank you",
        );

        // The address is cleared: the memo was the request's, and goes.
        await tester.tap(
          find.byKey(const Key("sendViewClearAddressFieldButtonKey")),
        );
        await tester.pumpAndSettle();
        expect(fieldText(tester, const Key("sendViewMemoFieldKey")), "");

        // A memo the user wrote over the request's stays.
        await tester.tap(find.byKey(view.scanButton));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const Key("sendViewMemoFieldKey")),
          "Mine",
        );
        await tester.tap(
          find.byKey(const Key("sendViewClearAddressFieldButtonKey")),
        );
        await tester.pumpAndSettle();
        expect(fieldText(tester, const Key("sendViewMemoFieldKey")), "Mine");
      });

      testWithoutAnimation("a request without a memo empties a memo the "
          "user typed ($view)", (tester) async {
        await view.pump(tester, wallet: FakeZcashWallet());
        await enterField(tester, memoField, "Mine");

        scannerOf(tester).rawContent = "zcash:$shielded?amount=1";
        await tester.tap(find.byKey(view.scanButton));
        await tester.pumpAndSettle();

        expect(fieldText(tester, view.addressField), shielded);
        expect(fieldText(tester, memoField), "");
      });

      testWithoutAnimation("a typed memo stops at 512 bytes ($view)", (
        tester,
      ) async {
        await view.pump(tester, wallet: FakeZcashWallet());
        // 510 bytes, and a character of three: it does not fit whole.
        await enterField(tester, memoField, "${"a" * 510}€ and more");
        expect(fieldText(tester, memoField), "a" * 510);
      });

      testWithoutAnimation("a pasted memo over 512 bytes blocks the preview "
          "($view)", (tester) async {
        final wallet = FakeZcashWallet();
        final clipboard = FakeClipboard();
        final long = "${"a" * 510}€ and more";
        await clipboard.setData(ClipboardData(text: long));
        await pumpSendView(
          tester,
          wallet: wallet,
          desktop: view.desktop,
          view: view.desktop
              ? DesktopSend(walletId: wallet.walletId, clipboard: clipboard)
              : SendView(
                  walletId: wallet.walletId,
                  coin: wallet.cryptoCurrency,
                  clipboard: clipboard,
                ),
        );
        await enterField(tester, view.addressField, shielded);
        await enterField(tester, view.cryptoAmountField, "1");
        expect(view.previewEnabled(tester), isTrue);

        await tester.tap(
          find.byKey(
            Key(
              view.desktop
                  ? "sendViewPasteMemoButtonKey"
                  : "sendViewPasteMemoFieldButtonKey",
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(fieldText(tester, memoField), long);
        expect(view.previewEnabled(tester), isFalse);
        expect(find.text("Memo exceeds the 512 byte limit"), findsOneWidget);
      });

      const memoRefusal =
          "A transparent address cannot take a memo. Send without the memo, "
          "or to a shielded address.";

      testWithoutAnimation("a memo to a transparent address keeps the "
          "preview off, and says why ($view)", (tester) async {
        await view.pump(tester, wallet: FakeZcashWallet());
        // A P2PKH and a P2SH address.
        for (final address in [
          "t1PKtYdJJHhc3Pxowmznkg7vdTwnhEsCvR4",
          "t3JZe8uVCra9T1mot8DC99s7GVsDKFy2Xa2",
        ]) {
          await enterField(tester, view.addressField, address);
          await enterField(tester, view.cryptoAmountField, "1");
          await enterField(tester, memoField, "for the rent");
          expect(find.text(memoRefusal), findsOneWidget);
          expect(view.previewEnabled(tester), isFalse);

          // Without the memo, the send can be previewed.
          await tester.tap(
            find.byKey(
              Key(
                view.desktop
                    ? "sendViewPasteMemoButtonKey"
                    : "sendViewClearMemoFieldButtonKey",
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(fieldText(tester, memoField), "");
          expect(find.text(memoRefusal), findsNothing);
          expect(view.previewEnabled(tester), isTrue);
        }
      });

      testWithoutAnimation("a memo to a shielded address is not refused "
          "($view)", (tester) async {
        await view.pump(tester, wallet: FakeZcashWallet());
        await enterField(
          tester,
          view.addressField,
          "t1PKtYdJJHhc3Pxowmznkg7vdTwnhEsCvR4",
        );
        await enterField(tester, view.cryptoAmountField, "1");
        await enterField(tester, memoField, "for the rent");
        expect(find.text(memoRefusal), findsOneWidget);

        for (final address in [
          shielded,
          // A Sapling address.
          "zs1zt3mq96vp65l8ch54r78nc50ml68qsyg3pkteq8pn8sfgzakhgw4vqn6px5w08h"
              "rf2uzuam5kmj",
          // A Unified Address with an Orchard and a transparent receiver,
          // which ZIP 316 Revision 2 encodes with a t in front.
          "tu1wzsfz7253czsy4qmt5efnayvzu58nrhyw097g8gzuvfz73jdqp3uuesksugfrdxj4"
              "wvsezf8ax2tqc0ct26vakplq8ld5g36nxc0n9dcg2w0cu8p7f84su4de3ysusn6j"
              "pm9s9ef3evfqaq2xs2rd",
        ]) {
          await enterField(tester, view.addressField, address);
          expect(fieldText(tester, memoField), "for the rent");
          expect(find.text(memoRefusal), findsNothing);
          expect(view.previewEnabled(tester), isTrue);
        }
      });

      testWithoutAnimation("is emptied and hidden while there are several "
          "recipients ($view)", (tester) async {
        await view.pump(tester, wallet: FakeZcashWallet());
        const memo = Key("sendViewMemoFieldKey");
        await enterField(tester, memo, "for one");

        await tester.tap(
          find.byWidgetPredicate(
            (widget) =>
                widget is CustomTextButton && widget.text == "Add recipient",
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(memo), findsNothing);

        // Back to one recipient, the field is there, and empty.
        await tester.tap(
          find
              .byWidgetPredicate(
                (widget) =>
                    widget is CustomTextButton && widget.text == "Remove",
              )
              .last,
        );
        await tester.pumpAndSettle();
        expect(fieldText(tester, memo), "");
      });

      testWithoutAnimation("a request with a memo is refused by one of "
          "several recipients ($view)", (tester) async {
        await view.pump(tester, wallet: FakeZcashWallet());
        await tester.tap(
          find.byWidgetPredicate(
            (widget) =>
                widget is CustomTextButton && widget.text == "Add recipient",
          ),
        );
        await tester.pumpAndSettle();
        final request = "zcash:$shielded?amount=2&memo=VGhhbmsgeW91";
        scannerOf(tester).rawContent = request;

        await tester.tap(find.byKey(view.scanButton).last);
        await tester.pump(const Duration(milliseconds: 100));
        await tester.pumpAndSettle();

        // It stays in that recipient's field, with why.
        expect(find.text(request), findsOneWidget);
        expect(
          find.text(
            "This payment request has a memo, which cannot be sent to one of "
            "several recipients",
          ),
          findsOneWidget,
        );
        expect(find.text("Invalid address"), findsNothing);
        expect(find.byKey(const Key("sendViewMemoFieldKey")), findsNothing);
        expect(view.previewEnabled(tester), isFalse);
      });

      testWithoutAnimation("the fee estimate is given the addresses of the "
          "recipients ($view)", (tester) async {
        final wallet = FakeZcashWallet();
        await view.pump(tester, wallet: wallet);

        await tester.enterText(find.byKey(view.cryptoAmountField), "1");
        await tester.enterText(find.byKey(view.addressField), shielded);
        await tester.pumpAndSettle();
        expect(wallet.feeRecipients.last, [shielded]);

        await tester.tap(
          find.byWidgetPredicate(
            (widget) =>
                widget is CustomTextButton && widget.text == "Add recipient",
          ),
        );
        await tester.pumpAndSettle();
        expect(wallet.feeRecipients.last, [shielded, ""]);
      });

      const transparent = "t1PKtYdJJHhc3Pxowmznkg7vdTwnhEsCvR4";
      Future<void> scanRequest(WidgetTester tester, String request) async {
        scannerOf(tester).rawContent = request;
        await tester.tap(find.byKey(view.scanButton).last);
        await tester.pumpAndSettle();
      }

      for (final action in ['invoice', 'edit', 'send all']) {
        testWithoutAnimation(
          'Zcash at the spendable balance after $action ($view)',
          (tester) async {
            final wallet = _PreviewWallet();
            await view.pump(
              tester,
              wallet: wallet,
              balance: testBalance('3', 8),
            );
            if (action != 'invoice') {
              await enterField(tester, view.addressField, shielded);
            }
            await tester.tap(find.text('Send all ZEC', findRichText: true));
            await tester.pumpAndSettle();
            if (action == 'invoice') {
              await scanRequest(tester, 'zcash:$shielded?amount=3');
            } else if (action == 'edit') {
              await enterAmount(tester, view, '2');
              await enterAmount(tester, view, '3');
            }
            await tester.tap(find.text(view.previewLabel));
            await tester.pumpAndSettle();
            if (action == 'send all') {
              expect(
                find.textContaining('network fee will be deducted'),
                findsOneWidget,
              );
              await tester.tap(find.text('Yes'));
              await tester.pumpAndSettle();
            } else {
              expect(find.text('Confirm send all'), findsNothing);
            }
            expect(wallet.prepared!.zcashSendAll, action == 'send all');
            expect(
              wallet.prepared!.recipients!.single.amount,
              testBalance('3', 8).spendable,
            );
          },
        );
      }

      Future<void> clearAddress(WidgetTester tester) async {
        await tester.tap(
          find.byKey(const Key("sendViewClearAddressFieldButtonKey")).last,
        );
        await tester.pumpAndSettle();
      }

      Future<void> tapLink(WidgetTester tester, String text) async {
        await tester.tap(
          find
              .byWidgetPredicate((w) => w is CustomTextButton && w.text == text)
              .first,
        );
        await tester.pumpAndSettle();
      }

      String batch() =>
          "zcash:?address=$shielded&amount=1"
          "&address.1=$transparent&amount.1=2";

      testWithoutAnimation(
        "the amount left of a request for several is not kept for another "
        "request ($view)",
        (tester) async {
          await view.pump(
            tester,
            wallet: FakeZcashWallet(),
            balance: testBalance("10", 8),
          );
          await scanRequest(tester, batch());
          await tapLink(tester, "Remove");
          expect(fieldText(tester, view.cryptoAmountField), "2");

          await clearAddress(tester);
          await scanRequest(tester, "zcash:$shielded?memo=aGk");
          expect(fieldText(tester, memoField), "hi");
          expect(fieldText(tester, view.cryptoAmountField), isEmpty);
          expect(view.previewEnabled(tester), isFalse);

          // One the user entered is, also where it is the request's total.
          await clearAddress(tester);
          await scanRequest(tester, batch());
          await tapLink(tester, "Remove");
          await enterAmount(tester, view, "3");
          await clearAddress(tester);
          await scanRequest(tester, "zcash:$shielded?memo=aGk");
          expect(fieldText(tester, view.cryptoAmountField), "3");
          expect(view.previewEnabled(tester), isTrue);
        },
      );

      testWithoutAnimation(
        "one of several recipients does not keep the amount of a request for "
        "another ($view)",
        (tester) async {
          await view.pump(
            tester,
            wallet: FakeZcashWallet(),
            balance: testBalance("10", 8),
          );
          final amounts = find.descendant(
            of: find.byType(Recipient),
            matching: find.byKey(
              const Key("amountInputFieldCryptoTextFieldKey"),
            ),
          );
          String lastAmount() =>
              tester.widget<TextField>(amounts.last).controller!.text;
          const named = "zcash:$transparent?label=Replacement";

          await scanRequest(tester, batch());
          expect(lastAmount(), "2");
          expect(view.previewEnabled(tester), isTrue);
          await clearAddress(tester);
          await scanRequest(tester, named);
          expect(find.textContaining("Replacement"), findsOneWidget);
          expect(lastAmount(), isEmpty);
          expect(coinSendAmount(tester), isNull);
          expect(view.previewEnabled(tester), isFalse);

          // One the user entered is kept.
          await tester.enterText(amounts.last, "2");
          await tester.pumpAndSettle();
          await clearAddress(tester);
          await scanRequest(tester, named);
          expect(lastAmount(), "2");
          expect(view.previewEnabled(tester), isTrue);
        },
      );

      testWithoutAnimation(
        "a recipient added to a request leaves its amount the request's "
        "($view)",
        (tester) async {
          await view.pump(tester, wallet: FakeZcashWallet());
          await scanRequest(tester, "zcash:$shielded?amount=2");
          await tapLink(tester, "Add recipient");
          await tester.tap(
            find
                .byWidgetPredicate(
                  (w) => w is CustomTextButton && w.text == "Remove",
                )
                .last,
          );
          await tester.pumpAndSettle();
          expect(fieldText(tester, view.cryptoAmountField), "2");

          await clearAddress(tester);
          await scanRequest(tester, "zcash:$shielded");
          expect(fieldText(tester, view.cryptoAmountField), isEmpty);
        },
      );

      for (final (how, args) in <(String, ViewArgs?)>[
        ("a second send", null),
        (
          "a send to a contact",
          (
            paynym: null,
            clipboard: const ClipboardWrapper(),
            autoFill: SendViewAutoFillData(
              address: transparent,
              contactLabel: "Contact",
            ),
          ),
        ),
      ]) {
        testWithoutAnimation("$how over the form estimates each fee to the "
            "recipient of its own form ($view)", (tester) async {
          final wallet = FakeZcashWallet();
          await view.pump(tester, wallet: wallet);
          await enterField(tester, view.addressField, shielded);
          await enterField(tester, view.cryptoAmountField, "1");
          await settle(tester);
          expect(wallet.feeRecipients.last, [shielded]);

          final navigator = Navigator.of(
            tester.element(find.byKey(view.addressField)),
          );
          final second = args == null
              ? view.view(wallet)
              : view.view(wallet, args);
          unawaited(
            navigator.push(
              MaterialPageRoute<void>(
                builder: (_) => view.desktop
                    ? Scaffold(body: SingleChildScrollView(child: second))
                    : second,
              ),
            ),
          );
          await tester.pumpAndSettle();
          if (args == null) {
            await enterField(tester, view.addressField, transparent);
          }
          await enterField(tester, view.cryptoAmountField, "3");
          await settle(tester);
          expect(wallet.feeRecipients.last, [transparent]);

          navigator.pop();
          await tester.pumpAndSettle();
          await enterField(tester, view.cryptoAmountField, "2");
          await settle(tester);
          expect(wallet.feeRecipients.last, [shielded]);
        });
      }
    }
  });

  group("the dialog of a payment being sent", () {
    final txid = "ee" * 32;
    final txData = TxData(
      txid: txid,
      note: "rent",
      fee: Amount(rawValue: BigInt.from(10000), fractionDigits: 8),
      recipients: [
        TxRecipient(
          address: "destination",
          amount: Amount(rawValue: BigInt.from(40000), fractionDigits: 8),
          isChange: false,
          addressType: AddressType.zcashUnified,
        ),
      ],
    );
    final trade = Trade(
      uuid: "uuid",
      tradeId: "trade-1",
      rateType: "estimated",
      direction: "direct",
      timestamp: DateTime.utc(2026, 12, 10),
      updatedAt: DateTime.utc(2026, 12, 10),
      payInCurrency: "ZEC",
      payInAmount: "0.0004",
      payInAddress: "destination",
      payInNetwork: "",
      payInExtraId: "",
      payInTxid: "",
      payOutCurrency: "BTC",
      payOutAmount: "0.00001",
      payOutAddress: "payout-address",
      payOutNetwork: "",
      payOutExtraId: "",
      payOutTxid: "",
      refundAddress: "refund-address",
      refundExtraId: "",
      status: "Waiting",
      exchangeName: "Exolix",
    );
    var formCleared = 0;
    const home = Navigator.defaultRouteName;

    for (final (name, view) in <(String, Widget Function(String walletId))>[
      (
        "payment",
        (walletId) => ConfirmTransactionView(
          walletId: walletId,
          txData: txData,
          routeOnSuccessName: home,
          onSuccess: () => formCleared++,
        ),
      ),
      (
        "trade",
        (walletId) => ConfirmChangeNowSendView(
          walletId: walletId,
          txData: txData,
          routeOnSuccessName: home,
          trade: trade,
        ),
      ),
      (
        "gift card",
        (walletId) => CakePayConfirmSendView(
          walletId: walletId,
          txData: txData,
          routeOnSuccessName: home,
          orderId: "order-1",
        ),
      ),
      (
        "purchase",
        (walletId) => ShopInBitConfirmSendView(
          walletId: walletId,
          txData: txData,
          routeOnSuccessName: home,
          apiTicketId: 0,
        ),
      ),
    ]) {
      /// Confirms the payment, opens [newer] over the dialog with [open], and
      /// waits until the payment is sent, or got no answer.
      Future<NavigatorState> sendUnder(
        WidgetTester tester, {
        required _UnansweredZcashWallet wallet,
        required void Function(NavigatorState navigator) open,
      }) async {
        formCleared = 0;
        final db = _RecordingNotesDb();
        await pumpSendView(
          tester,
          wallet: wallet,
          desktop: true,
          view: const Text("Home"),
          overrides: [
            mainDBProvider.overrideWithValue(db),
            storageCryptoHandlerProvider.overrideWithValue(_AcceptingDps()),
            tradeSentFromStackLookupProvider.overrideWithValue(
              _RecordingTradeLookup(),
            ),
          ],
        );
        final navigator = tester.state<NavigatorState>(find.byType(Navigator));
        unawaited(
          navigator.push(
            DialogRoute<void>(
              context: navigator.context,
              builder: (_) => Material(child: view(wallet.walletId)),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text("Send"));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const Key("desktopLoginPasswordFieldKey")),
          "password",
        );
        await tester.pump();
        await tester.tap(find.text("Confirm"));
        await tester.pump(const Duration(seconds: 1));
        await tester.pump(const Duration(milliseconds: 500));
        expect(find.byType(SendingTransactionDialog), findsOneWidget);

        open(navigator);
        for (var i = 0; i < 12; i++) {
          await tester.pump(const Duration(seconds: 1));
        }
        // What belongs to it is kept meanwhile, and the wallet refreshes.
        expect(db.notes.map((note) => (note.txid, note.value)), [
          (txid, "rent"),
        ]);
        expect(wallet.refreshes, 1);
        expect(tester.takeException(), isNull);
        return navigator;
      }

      for (final accepted in [true, false]) {
        _UnansweredZcashWallet newWallet() =>
            accepted ? _AcceptedZcashWallet() : _UnansweredZcashWallet();
        MaterialPageRoute<void> newPage() => MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text("New page")),
        );

        testWithoutAnimation(
          "leaves a page over it, and what became of a $name is shown once "
          "that is gone (accepted=$accepted)",
          (tester) async {
            final newer = newPage();
            final navigator = await sendUnder(
              tester,
              wallet: newWallet(),
              open: (navigator) => unawaited(navigator.push(newer)),
            );
            expect(newer.isCurrent, isTrue);
            expect(formCleared, 0);

            navigator.pop();
            await tester.pumpAndSettle();
            expect(find.byType(SendingTransactionDialog), findsNothing);
            const unanswered = "Transaction may have been sent";
            if (accepted) {
              expect(find.text(unanswered), findsNothing);
              expect(find.text("Send"), findsNothing);
              expect(find.text("Home"), findsOneWidget);
            } else {
              expect(find.text(unanswered), findsOneWidget);
              await tester.tap(find.text("Ok"));
              await tester.pumpAndSettle();
            }
            expect(formCleared, name == "payment" ? 1 : 0);
          },
        );

        testWithoutAnimation(
          "that is gone with the screen of a $name shows nothing over what "
          "took their place (accepted=$accepted)",
          (tester) async {
            final newer = newPage();
            await sendUnder(
              tester,
              wallet: newWallet(),
              open: (navigator) =>
                  unawaited(navigator.pushAndRemoveUntil(newer, (_) => false)),
            );
            await tester.pumpAndSettle();
            expect(newer.isCurrent, isTrue);
            expect(find.text("New page"), findsOneWidget);
          },
        );
      }
    }
  });

  for (final accepted in [true, false]) {
    testWithoutAnimation(
      "a note that cannot be saved does not change what is said of the send (accepted=$accepted)",
      (tester) async {
        final wallet = accepted
            ? _AcceptedZcashWallet()
            : _UnansweredZcashWallet();
        final db = _FailingNotesDb();
        final txid = "ee" * 32;
        var formCleared = 0;
        var closed = 0;
        await pumpSendView(
          tester,
          wallet: wallet,
          desktop: true,
          view: ConfirmTransactionView(
            walletId: wallet.walletId,
            onSuccess: () => formCleared++,
            onSuccessInsteadOfRouteOnSuccess: () => closed++,
            txData: TxData(
              txid: txid,
              note: "rent",
              fee: Amount(rawValue: BigInt.from(10000), fractionDigits: 8),
              recipients: [
                TxRecipient(
                  address: "destination",
                  amount: Amount(
                    rawValue: BigInt.from(40000),
                    fractionDigits: 8,
                  ),
                  isChange: false,
                  addressType: AddressType.zcashUnified,
                ),
              ],
            ),
          ),
          overrides: [
            mainDBProvider.overrideWithValue(db),
            storageCryptoHandlerProvider.overrideWithValue(_AcceptingDps()),
          ],
        );

        await tester.tap(find.text("Send"));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const Key("desktopLoginPasswordFieldKey")),
          "password",
        );
        await tester.pump();
        await tester.tap(find.text("Confirm"));
        // The password check, and the send, which the sending dialog shows for
        // a while.
        for (var i = 0; i < 14; i++) {
          await tester.pump(const Duration(seconds: 1));
        }

        expect(find.text("Broadcast transaction failed"), findsNothing);
        expect(find.textContaining(sendRecordsNotSaved), findsOneWidget);
        if (accepted) {
          expect((formCleared, closed), (1, 1));
          // It closes, and not the page under it.
          await tester.tap(find.text("OK"));
          await tester.pumpAndSettle();
          expect(find.textContaining(sendRecordsNotSaved), findsNothing);
          expect(find.byType(ConfirmTransactionView), findsOneWidget);
        } else {
          expect(find.text("Transaction may have been sent"), findsOneWidget);
          await tester.tap(find.text("Ok"));
          await tester.pumpAndSettle();
          expect((formCleared, closed), (1, 1));
        }
        expect(wallet.refreshes, 1);
      },
    );
  }

  testWithoutAnimation("a Zcash send the node did not answer is not shown "
      "as failed, and keeps its note", (tester) async {
    final wallet = _UnansweredZcashWallet();
    final db = _RecordingNotesDb();
    final txid = "ee" * 32;
    var formCleared = 0;
    var closed = 0;
    await pumpSendView(
      tester,
      wallet: wallet,
      desktop: true,
      view: ConfirmTransactionView(
        walletId: wallet.walletId,
        onSuccess: () => formCleared++,
        onSuccessInsteadOfRouteOnSuccess: () => closed++,
        txData: TxData(
          txid: txid,
          note: "rent",
          fee: Amount(rawValue: BigInt.from(10000), fractionDigits: 8),
          recipients: [
            TxRecipient(
              address: "destination",
              amount: Amount(rawValue: BigInt.from(40000), fractionDigits: 8),
              isChange: false,
              addressType: AddressType.zcashUnified,
            ),
          ],
        ),
      ),
      overrides: [
        mainDBProvider.overrideWithValue(db),
        storageCryptoHandlerProvider.overrideWithValue(_AcceptingDps()),
      ],
    );

    await tester.tap(find.text("Send"));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key("desktopLoginPasswordFieldKey")),
      "password",
    );
    await tester.pump();
    await tester.tap(find.text("Confirm"));
    // The password check, and the send, which the sending dialog shows for
    // a while.
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(seconds: 1));
    }

    expect(find.text("Transaction may have been sent"), findsOneWidget);
    expect(find.text("Broadcast transaction failed"), findsNothing);
    expect(
      find.text(const ZcashSendUnansweredException(83).toString()),
      findsOneWidget,
    );
    expect(db.notes.map((note) => (note.txid, note.value)), [(txid, "rent")]);
    // The refresh that sends it again, as one that was sent starts it.
    expect(wallet.refreshes, 1);
    // The form is not cleared under the dialog that says what happened.
    expect((formCleared, closed), (0, 0));

    await tester.tap(find.text("Ok"));
    await tester.pumpAndSettle();
    // The send is not one to make again: the form it came from is cleared
    // and the confirmation closes, as after a send.
    expect((formCleared, closed), (1, 1));
  });

  for (final desktop in [false, true]) {
    testWithoutAnimation(
      "a trade's confirmation shows the deposit memo (desktop=$desktop)",
      (tester) async {
        final wallet = _UnansweredZcashWallet();
        final lookup = _RecordingTradeLookup();
        final txid = "ef" * 32;
        final trade = Trade(
          uuid: "uuid",
          tradeId: "trade-1",
          rateType: "estimated",
          direction: "direct",
          timestamp: DateTime.utc(2026, 12, 10),
          updatedAt: DateTime.utc(2026, 12, 10),
          payInCurrency: "ZEC",
          payInAmount: "0.0004",
          payInAddress: "destination",
          payInNetwork: "",
          payInExtraId: "deposit-103",
          payInTxid: "",
          payOutCurrency: "BTC",
          payOutAmount: "0.00001",
          payOutAddress: "payout-address",
          payOutNetwork: "",
          payOutExtraId: "",
          payOutTxid: "",
          refundAddress: "refund-address",
          refundExtraId: "",
          status: "Waiting",
          exchangeName: "Exolix",
        );
        await pumpSendView(
          tester,
          wallet: wallet,
          desktop: desktop,
          view: ConfirmChangeNowSendView(
            walletId: wallet.walletId,
            trade: trade,
            txData: TxData(
              txid: txid,
              memo: "deposit-103",
              fee: Amount(rawValue: BigInt.from(10000), fractionDigits: 8),
              recipients: [
                TxRecipient(
                  address: "destination",
                  amount: Amount(
                    rawValue: BigInt.from(40000),
                    fractionDigits: 8,
                  ),
                  isChange: false,
                  addressType: AddressType.zcashUnified,
                ),
              ],
            ),
          ),
          overrides: [
            mainDBProvider.overrideWithValue(_RecordingNotesDb()),
            storageCryptoHandlerProvider.overrideWithValue(_AcceptingDps()),
            tradeSentFromStackLookupProvider.overrideWithValue(lookup),
          ],
        );

        expect(find.text("destination"), findsOneWidget);
        expect(find.textContaining("deposit-103"), findsOneWidget);
      },
    );
  }

  testWithoutAnimation("a trade paid from Zcash and confirmed again after "
      "the node did not answer keeps one record of what paid it", (
    tester,
  ) async {
    final wallet = _UnansweredZcashWallet();
    final lookup = _RecordingTradeLookup();
    final txid = "ef" * 32;
    // A first payment expired before a block held it. The restore of a backup
    // added a wallet to its record, which does not know the payment.
    final expired = "ab" * 32;
    lookup.all.add(
      TradeWalletLookup(
        uuid: "expired",
        txid: expired,
        tradeId: "trade-1",
        walletIds: [wallet.walletId, "restored"],
      ),
    );
    final db = _RecordingNotesDb();
    await tester.runAsync(() async {
      await initializeTestIsar();
      final directory = await Directory.systemTemp.createTemp("trade_isar_");
      final isar = db.isar = await Isar.open(
        [TransactionV2Schema],
        directory: directory.path,
        name: "trade",
      );
      addTearDown(() async {
        await isar.close();
        await directory.delete(recursive: true);
      });
      await isar.writeTxn(
        () => isar.transactionV2s.put(
          TransactionV2(
            walletId: wallet.walletId,
            blockHash: null,
            hash: expired,
            txid: expired,
            timestamp: 1,
            height: null,
            inputs: const [],
            outputs: const [],
            version: 5,
            type: TransactionType.outgoing,
            subType: TransactionSubType.none,
            otherData: jsonEncode({TxV2OdKeys.isExpired: true}),
          ),
        ),
      );
    });
    final trade = Trade(
      uuid: "uuid",
      tradeId: "trade-1",
      rateType: "estimated",
      direction: "direct",
      timestamp: DateTime.utc(2026, 12, 10),
      updatedAt: DateTime.utc(2026, 12, 10),
      payInCurrency: "ZEC",
      payInAmount: "0.0004",
      payInAddress: "destination",
      payInNetwork: "",
      payInExtraId: "",
      payInTxid: "",
      payOutCurrency: "BTC",
      payOutAmount: "0.00001",
      payOutAddress: "payout-address",
      payOutNetwork: "",
      payOutExtraId: "",
      payOutTxid: "",
      refundAddress: "refund-address",
      refundExtraId: "",
      status: "Waiting",
      exchangeName: "Exolix",
    );
    await pumpSendView(
      tester,
      wallet: wallet,
      desktop: true,
      view: ConfirmChangeNowSendView(
        walletId: wallet.walletId,
        trade: trade,
        txData: TxData(
          txid: txid,
          fee: Amount(rawValue: BigInt.from(10000), fractionDigits: 8),
          recipients: [
            TxRecipient(
              address: "destination",
              amount: Amount(rawValue: BigInt.from(40000), fractionDigits: 8),
              isChange: false,
              addressType: AddressType.zcashUnified,
            ),
          ],
        ),
      ),
      overrides: [
        mainDBProvider.overrideWithValue(db),
        storageCryptoHandlerProvider.overrideWithValue(_AcceptingDps()),
        tradeSentFromStackLookupProvider.overrideWithValue(lookup),
      ],
    );

    // Confirmed twice: the node answers neither, and the user tries again.
    for (var attempt = 0; attempt < 2; attempt++) {
      await tester.tap(find.text("Send").last);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key("desktopLoginPasswordFieldKey")),
        "password",
      );
      await tester.pump();
      await tester.tap(find.text("Confirm"));
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect(find.text("Transaction may have been sent"), findsOneWidget);
      await tester.tap(find.text("Ok"));
      await tester.pumpAndSettle();
    }

    // The trade finds what paid it only while one record names it.
    expect(lookup.all.map((saved) => (saved.txid, saved.tradeId)), [
      (txid, "trade-1"),
    ]);
    expect(lookup.getTxidForTradeId("trade-1"), txid);
  });
}

class _RecordingNotesDb extends Fake implements MainDB {
  @override
  late Isar isar;

  final notes = <TransactionNote>[];

  @override
  Future<int> putTransactionNote(TransactionNote note) async {
    notes.add(note);
    return 1;
  }
}

/// A Zcash wallet whose node gives no answer to a send.
class _UnansweredZcashWallet extends FakeZcashWallet {
  int refreshes = 0;

  @override
  Future<TxData> confirmSend({required TxData txData}) =>
      Future.error(const ZcashSendUnansweredException(83));

  @override
  Future<void> refresh() async => refreshes++;
}

class _AcceptingDps extends Fake implements DPS {
  @override
  Future<bool> verifyPassphrase(String passphrase) async => true;
}

class _RecordingTradeLookup extends TradeSentFromStackService {
  @override
  final List<TradeWalletLookup> all = [];

  @override
  Future<void> save({required TradeWalletLookup tradeWalletLookup}) async {
    all.add(tradeWalletLookup);
    notifyListeners();
  }

  @override
  Future<void> delete({required TradeWalletLookup tradeWalletLookup}) async =>
      all.remove(tradeWalletLookup);
}

class _PreviewWallet extends FakeZcashWallet {
  Object? failure;
  TxData? released;

  @override
  final preparationProgress = ValueNotifier<String?>(null);

  @override
  void cancelPreparation() {}

  @override
  Future<TxData> prepareSend({required TxData txData}) async {
    if (failure case final failure?) throw failure;
    return super.prepareSend(txData: txData);
  }

  @override
  Future<void> cancelSend({required TxData txData}) async => released = txData;
}

class _FailingNotesDb extends Fake implements MainDB {
  @override
  Future<void> putTransactionNote(TransactionNote note) async {
    throw StateError("Could not save local note");
  }
}

class _AcceptedZcashWallet extends _UnansweredZcashWallet {
  @override
  Future<TxData> confirmSend({required TxData txData}) async => txData;
}
