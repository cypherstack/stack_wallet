import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stackwallet/main.dart' as app;
import 'package:stackwallet/pages/add_wallet_views/add_wallet_view/add_wallet_view.dart';
import 'package:stackwallet/pages/add_wallet_views/name_your_wallet_view/name_your_wallet_view.dart';
import 'package:stackwallet/pages/add_wallet_views/restore_wallet_view/confirm_recovery_dialog.dart';
import 'package:stackwallet/pages/add_wallet_views/restore_wallet_view/restore_options_view/restore_options_view.dart';
import 'package:stackwallet/pages/add_wallet_views/restore_wallet_view/restore_options_view/sub_widgets/restore_from_date_picker.dart';
import 'package:stackwallet/pages/add_wallet_views/restore_wallet_view/restore_options_view/sub_widgets/restore_options_next_button.dart';
import 'package:stackwallet/pages/add_wallet_views/restore_wallet_view/restore_wallet_view.dart';
import 'package:stackwallet/pages/add_wallet_views/restore_wallet_view/sub_widgets/restore_succeeded_dialog.dart';
import 'package:stackwallet/pages/wallet_view/sub_widgets/wallet_accounts.dart';
import 'package:stackwallet/providers/global/node_service_provider.dart';
import 'package:stackwallet/providers/global/prefs_provider.dart';
import 'package:stackwallet/providers/ui/verify_recovery_phrase/mnemonic_word_count_state_provider.dart';
import 'package:stackwallet/services/notifications_api.dart';
import 'package:stackwallet/services/wallets.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/wallet/impl/monero_wallet.dart';
import 'package:stackwallet/widgets/desktop/primary_button.dart';

import 'drivers/desktop_driver.dart';
import 'drivers/mobile_driver.dart';
import 'harness.dart';
import 'storage.dart';
import 'ui.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'restore a funded secondary stagenet account',
    (tester) async {
      if (!const bool.fromEnvironment("IS_INTEGRATION_TEST") ||
          !const bool.fromEnvironment("TEST_STAGE_APP")) {
        fail("Use a disposable integration test installation.");
      }
      final storage = await TestStorage.prepare(reopen: false);
      final file = File(const String.fromEnvironment('STAGE_DATA'));
      final fixture =
          jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      final words = (fixture['mnemonic'] as String).split(' ');
      expect([16, 25], contains(words.length));
      final height = fixture['height'] as int;
      final coin = Monero(CryptoCurrencyNetwork.stage);
      final ui = TestUI(tester);
      final driver = storage.mobile ? MobileDriver(ui) : DesktopDriver(ui);
      final scenario = CreationScenario(ui, storage, driver);
      await NotificationApi.init(requestPermissions: false);
      if (!storage.mobile) {
        await tester.binding.setSurfaceSize(const Size(1920, 1080));
      }
      runZonedGuarded(() => app.main(const []), (e, s) => ui.errors.add(e));
      try {
        await scenario.onboard();
        final container = ProviderScope.containerOf(
          tester.element(driver.home),
        );
        final nodes = container.read(nodeServiceChangeNotifierProvider);
        const port = int.fromEnvironment('STAGE_PORT', defaultValue: 38081);
        final node = coin
            .defaultNode(isPrimary: true)
            .copyWith(
              host: 'http://127.0.0.1',
              port: port,
              loginName: null,
              trusted: false,
              isFailover: false,
            );
        await nodes.save(node, null, true);
        await nodes.setPrimaryNodeFor(coin: coin, node: node);
        expect(nodes.getPrimaryNodeFor(currency: coin)?.port, port);
        container.read(prefsChangeNotifierProvider).showTestNetCoins = true;
        ui.stage = 'monero: select stagenet';
        await driver.addWallet();
        await ui.waitFor(find.byType(AddWalletView));
        await ui.enter(
          find.descendant(
            of: find.byType(AddWalletView),
            matching: find.byType(TextField),
          ),
          coin.prettyName,
        );
        await ui.tap(
          find.byKey(
            Key('coinSelectItemButtonKey_${coin.prettyName}${coin.ticker}'),
          ),
        );
        await ui.tapText('Next');
        await ui.tapText('Restore wallet');
        await ui.waitFor(find.byType(NameYourWalletView));
        await ui.enter(
          find.descendant(
            of: find.byType(NameYourWalletView),
            matching: find.byType(TextField),
          ),
          'Test recovery',
        );
        await ui.tapText('Next');
        ui.stage = 'monero: restore options';
        await ui.waitFor(find.byType(RestoreOptionsView));
        container.read(mnemonicWordCountStateProvider.state).state =
            words.length;
        await ui.pump();
        var expectedHeight = height;
        if (words.length == 25 && const bool.fromEnvironment('STAGE_BY_DATE')) {
          final now = DateTime.now();
          expectedHeight = coin.heightFromDate(
            DateTime(now.year, now.month, now.day),
          );
          expect(
            expectedHeight,
            inInclusiveRange(1, height),
            reason:
                'The date case requires a freshly funded disposable wallet.',
          );
          await ui.tap(find.byType(RestoreFromDatePicker));
          await ui.waitFor(find.text('Ok'));
          await ui.tap(find.text('${now.day}').hitTestable().first);
          await ui.tapText('Ok');
        } else if (words.length == 25) {
          await ui.tapText('Use block height');
          await ui.enter(
            find
                .descendant(
                  of: find.byType(SeedRestoreOption),
                  matching: find.byType(TextField),
                )
                .first,
            '$height',
          );
          await ui.pump();
        }
        await ui.tap(find.byType(RestoreOptionsNextButton));
        await ui.waitFor(find.byType(RestoreWalletView));
        ui.stage = 'monero: restore entry';
        final fields = find.descendant(
          of: find.byType(RestoreWalletView),
          matching: find.byType(TextFormField),
        );
        await ui.waitFor(fields);
        expect(fields.evaluate().length, words.length);
        for (var i = 0; i < words.length; i++) {
          await ui.enter(fields.at(i), words[i]);
        }
        await ui.tap(
          find.widgetWithText(
            PrimaryButton,
            storage.mobile ? 'Restore' : 'Restore wallet',
          ),
        );
        await ui.waitFor(find.byType(ConfirmRecoveryDialog));
        await ui.tap(
          find.descendant(
            of: find.byType(ConfirmRecoveryDialog),
            matching: find.text('Restore'),
          ),
        );
        ui.stage = 'monero: wait for recovery';
        await ui.until(
          () => find.byType(RestoreSucceededDialog).evaluate().isNotEmpty,
          'successful recovery',
          timeout: const Duration(minutes: 8),
        );
        await ui.tap(
          find.descendant(
            of: find.byType(RestoreSucceededDialog),
            matching: find.text(storage.mobile ? 'Ok' : 'OK'),
          ),
        );
        await ui.waitFor(driver.home);
        final w = Wallets.sharedInstance.wallets.single as MoneroWallet;
        expect(w.info.coin, coin);
        if (words.length == 25) {
          expect(w.info.restoreHeight, expectedHeight);
        }
        await driver.openWallet(w);
        ui.stage = 'monero: account discovery';
        final session = w.accountSession;
        final expected = (fixture['balances'] as List<dynamic>)
            .cast<String>()
            .map(BigInt.parse)
            .toList();
        expect(expected[0], BigInt.zero);
        expect(expected[1], greaterThan(BigInt.zero));
        final walletTotal = expected.fold(
          BigInt.zero,
          (sum, item) => sum + item,
        );
        await ui.until(
          () {
            if (session.accounts.length < 2 ||
                w.info.cachedBalance.total.raw != walletTotal) {
              return false;
            }
            for (var i = 0; i < expected.length; ++i) {
              final observed = i < session.accounts.length
                  ? session.accounts[i].balance.total.raw
                  : BigInt.zero;
              if (observed != expected[i]) return false;
            }
            return true;
          },
          'secondary funds',
          timeout: const Duration(minutes: 8),
        );
        expect(session.accounts[0].balance.total.raw, BigInt.zero);
        expect(session.source, isNull);
        expect(await w.getCurrentReceivingAddress(), isNull);
        await ui.tap(find.byType(WalletAccountSelector).first);
        final label = find.byWidgetPredicate(
          (item) =>
              item is Text &&
              (item.data == 'Account 1' ||
                  item.data?.endsWith(' (#1)') == true),
        );
        await ui.tap(label.first);
        expect(session.source?.ref.accountId, '1');
        final receiving = await w.getCurrentReceivingAddress();
        expect(
          receiving?.value == session.accounts[1].receivingAddress,
          isTrue,
        );
        expect(
          receiving!.value == session.accounts[0].receivingAddress,
          isFalse,
        );
        await driver.verifyReceiveAddress(w, receiving.value);
        final total = w.info.cachedBalance.total.raw;
        expect(
          total,
          session.accounts.fold(BigInt.zero, (s, a) => s + a.balance.total.raw),
        );
        ui.report(
          'STAGE words=${words.length} total=$total '
          'secondary=${session.accounts[1].balance.total.raw}',
        );
        await driver.backToHome();
        await ui.pump();
      } finally {
        for (final w in Wallets.sharedInstance.wallets) {
          w.shouldAutoSync = false;
          await w.exit();
        }
      }
    },
    skip: !const bool.fromEnvironment('TEST_STAGE_APP'),
    timeout: const Timeout(Duration(minutes: 22)),
  );
}
