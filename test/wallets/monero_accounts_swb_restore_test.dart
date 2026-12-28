import 'dart:convert';
import 'dart:io';

import 'package:cs_monero/cs_monero.dart' as cs;
import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/address.dart';
import 'package:stackwallet/models/isar/models/transaction_note.dart';
import 'package:stackwallet/pages/settings_views/global_settings_view/stack_backup_views/helpers/restore_create_backup.dart';
import 'package:stackwallet/utilities/prefs.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info_meta.dart';
import 'package:stackwallet/wallets/models/account_address_reuse.dart';
import 'package:stackwallet/wallets/wallet/impl/monero_wallet.dart';
import 'package:stackwallet/wallets/wallet/intermediate/cryptonote_accounts.dart';
import 'package:stackwallet/wl_gen/interfaces/cs_monero_interface.dart';

import 'support/monero_swb_harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'encrypted SWB remaps Monero accounts and rolls back only new wallets',
    () async {
      final (:dir, :db, :wallets, :secure, :shop, :state, :roundTrip) =
          await setUpMoneroBackup();
      const network = CryptoCurrencyNetwork.stage;
      final coin = Monero(network);
      final backup = await SWB.createStackWalletJSON(secureStorage: secure);
      final template = MoneroWallet(network);
      final source = await template.getCreatedWallet(
        path: '${dir.path}/source',
        password: '',
        wordCount: 25,
        seedOffset: '',
      );
      final mnemonic = await csMonero.getSeed(source);
      await csMonero.close(source);
      backup['wallets'] = [
        {
          'id': 'original-wallet',
          'name': 'Original',
          'mnemonic': mnemonic,
          'coinName': coin.identifier,
          'restoreHeight': 1,
          'notes': {'fixture-hash': 'preserve me'},
        },
      ];
      final legacy = state();
      expect(
        await SWB.restoreStackWalletJSON(
          await roundTrip(backup),
          legacy,
          secure,
          shop,
        ),
        isTrue,
      );
      expect(legacy.succeeded, isTrue);
      final first = legacy.wallets.single as MoneroWallet;
      expect(first.walletId, 'original-wallet');
      await first.refreshAccounts();
      final sourceAccount = first.accountSession.accounts.single;
      final added = await first.createAccount('Spare');
      first.accountSession.select(added);
      await first.generateNewReceivingAddress();
      final issued = (await first.getCurrentReceivingAddress())!.value;
      await first.renameAccount(added, 'Travel');
      final hidden = await first.createAccount('Unused');
      await first.hideAccount(hidden, true);
      expect(first.info.otherData[AccountMetadata.key] != null, isTrue);

      expect(accountReuseKey('0'), WalletInfoKeys.reuseAddress);
      await first.info.updateOtherData(
        newEntries: {accountReuseKey(added.accountId): true},
        isar: db.isar,
      );
      final export = await SWB.createStackWalletJSON(secureStorage: secure);
      final decrypted = await roundTrip(export);
      final imported = state();
      expect(
        await SWB.restoreStackWalletJSON(decrypted, imported, secure, shop),
        isTrue,
      );
      expect(imported.succeeded, isTrue);
      final second = imported.wallets.single as MoneroWallet;
      await second.refreshAccounts();
      expect(second.walletId, isNot(first.walletId));
      final restored = second.accountSession;
      expect(restored.source, isNull);
      expect(second.info.otherData[accountReuseKey('0')], isNot(true));
      expect(second.info.otherData[accountReuseKey('1')], isTrue);
      expect(second.info.otherData[accountReuseKey('2')], isNot(true));
      expect(
        restored.accounts[0].receivingAddress == sourceAccount.receivingAddress,
        isTrue,
      );
      expect(restored.accounts[1].label, 'Travel');
      expect(restored.accounts[2].hidden, isTrue);
      expect(() => restored.select(added), throwsStateError);
      restored.select(restored.accounts[1].ref);
      expect(
        (await second.getCurrentReceivingAddress())!.value == issued,
        isTrue,
      );

      final keptKeys = (await secure.keys).toSet();
      Future<void> expectDeleted(MoneroWallet removed) async {
        expect(
          await db.isar.walletInfo.getByWalletId(removed.walletId),
          isNull,
        );
        expect(
          await db.isar.walletInfoMeta.getByWalletId(removed.walletId),
          isNull,
        );
        expect(removed.wallet, isNull);
        expect(
          await Directory('${dir.path}/wallets/monero/${removed.walletId}')
              .exists(),
          isFalse,
        );
        expect(
          await db.isar.addresses
              .where()
              .walletIdEqualTo(removed.walletId)
              .count(),
          0,
        );
        expect(
          await db.isar.transactionNotes
              .where()
              .walletIdEqualTo(removed.walletId)
              .count(),
          0,
        );
      }

      // Cancel once the wallet has been restored, and again while wallet2
      // is still recovering it. Both must settle before cancellation returns.
      for (final early in [false, true]) {
        final cancelled = state();
        Future<void>? rollback;
        cancelled.addListener(() {
          final ready = early
              ? cancelled.wallets.isNotEmpty
              : cancelled.succeeded;
          if (ready && rollback == null) {
            rollback = SWB.cancelRestore();
          }
        });
        expect(
          await SWB.restoreStackWalletJSON(decrypted, cancelled, secure, shop),
          isFalse,
        );
        await rollback!.timeout(const Duration(seconds: 25));
        final removed = cancelled.wallets.single as MoneroWallet;

        await expectDeleted(removed);
        expect(setEquals((await secure.keys).toSet(), keptKeys), isTrue);
      }
      expect(wallets.wallets.map((w) => w.walletId).toSet(), {
        first.walletId,
        second.walletId,
      });
      for (final kept in [first, second]) {
        expect(kept.info.otherData[AccountMetadata.key] != null, isTrue);
        expect(
          await db.isar.transactionNotes
              .where()
              .walletIdEqualTo(kept.walletId)
              .count(),
          1,
        );
        expect(await kept.info.isMnemonicVerified(db.isar), isTrue);
      }

      // Invalid account metadata can fail recovery after wallet2 created its
      // files. Keep the failure visible in the UI and discard the new handle.
      final malformed = jsonDecode(decrypted) as Map<String, dynamic>;
      final row = (malformed['wallets'] as List).single as Map;
      row['otherDataJsonString'] = jsonEncode({
        AccountMetadata.key: [null],
      });
      final rejected = state();
      await SWB.restoreStackWalletJSON(
        jsonEncode(malformed),
        rejected,
        secure,
        shop,
      );
      expect(rejected.succeeded, isFalse);
      await expectDeleted(rejected.wallets.single as MoneroWallet);
      expect(setEquals((await secure.keys).toSet(), keptKeys), isTrue);

      // The progress screen registers the same list again on dismissal.
      await wallets.loadAfterStackRestore(
        Prefs.instance,
        rejected.wallets,
        true,
      );
      expect(wallets.wallets.length, 2);

      // Reopening schedules a background refresh. Delete immediately while
      // the poll is still using wallet2, then verify complete cleanup.
      await second.open();
      final native = second.wallet!.get<cs.Wallet>();
      expect(second.refreshMutex.isLocked, isTrue);
      await wallets
          .deleteWallet(second.info, secure)
          .timeout(const Duration(seconds: 20));
      expect(native.isClosed(), isTrue);
      await expectDeleted(second);
      expect(wallets.wallets.single, same(first));
      expect(first.info.otherData[AccountMetadata.key] != null, isTrue);
      expect(await first.info.isMnemonicVerified(db.isar), isTrue);
    },
    skip:
        !Platform.isLinux || !const bool.fromEnvironment('TEST_NATIVE_MONERO'),
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
