import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/address.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/transaction.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/utxo.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/v2/transaction_v2.dart';
import 'package:stackwallet/pages/settings_views/global_settings_view/stack_backup_views/helpers/restore_create_backup.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/wallet/impl/monero_wallet.dart';
import 'package:stackwallet/wallets/wallet/intermediate/cryptonote_accounts.dart';
import 'package:stackwallet/wl_gen/interfaces/cs_monero_interface.dart';

import '../support/isar_test_utils.dart';
import 'support/xelis_test_fakes.dart' show SessionPrefs;

class _TestWallet extends MoneroWallet {
  _TestWallet(this.walletId) : super(CryptoCurrencyNetwork.stage);
  @override
  final String walletId;
  final reading = Completer<void>();
  Completer<void>? hold;

  @override
  Future<Address> addressFor({required int index, int account = 0}) async {
    final address = await super.addressFor(index: index, account: account);
    if (hold != null) {
      if (!reading.isCompleted) reading.complete();
      await hold!.future;
    }
    return address;
  }
}

void main() {
  test(
    'migrate legacy receive cursor and restore encrypted metadata under a new ID',
    () async {
      final dir = await Directory.systemTemp.createTemp(
        'stack-account-backup-',
      );
      addTearDown(() => dir.delete(recursive: true));
      await initializeTestIsar();
      Future<Isar> open() => Isar.open([
        WalletInfoSchema,
        AddressSchema,
        TransactionSchema,
        UTXOSchema,
        TransactionV2Schema,
      ], directory: dir.path);
      var db = await open();
      addTearDown(() => db.close());
      await MainDB.instance.initMainDB(mock: db);
      final old = _TestWallet('original')..mainDB = MainDB.instance;
      await db.writeTxn(
        () => db.walletInfo.put(
          WalletInfo.createNew(
            coin: old.cryptoCurrency,
            name: 'original',
            walletIdOverride: old.walletId,
          ),
        ),
      );
      final wallet = await old.getCreatedWallet(
        path: p.join(dir.path, 'source'),
        password: 'ephemeral',
        wordCount: 16,
        seedOffset: '',
      );
      old.wallet = wallet;
      addTearDown(() => csMonero.close(wallet));
      final seed = await csMonero.getSeed(wallet);
      final root = await csMonero.getAddress(wallet);
      // The pre-feature app stored derived receiving addresses independently of
      // wallet2's issued address count. Use the exact same Isar schema.
      final legacy = await old.addressFor(index: 4);
      await old.mainDB.putAddress(legacy);
      await old.info.updateReceivingAddress(newAddress: legacy.value, isar: db);
      await db.close();
      db = await open();
      await MainDB.instance.initMainDB(mock: db);
      await old.refreshAccounts();
      expect(
        (await old.getCurrentReceivingAddress())!.value == legacy.value,
        isTrue,
      );
      final ref = await old.createAccount('Daily');
      old.accountSession.select(ref);
      await old.generateNewReceivingAddress();
      final issued = await old.getCurrentReceivingAddress();
      expect(issued!.derivationIndex, 1);
      final empty = await old.createAccount('Unused');
      await old.hideAccount(empty, true);
      final backup = await SWB.encryptStackWalletWithPassphrase(
        'test backup',
        jsonEncode({
          'wallets': [
            {
              'id': old.walletId,
              'otherDataJsonString': old.info.otherDataJsonString,
            },
          ],
        }),
      );
      expect(backup.contains('Daily'), isFalse);
      final restored = await SWB.decryptStackWalletStringWithPassphrase((
        passphrase: 'test backup',
        encryptedText: backup,
      ));
      final decoded = jsonDecode(restored!) as Map<String, dynamic>;
      final record =
          (decoded['wallets'] as List<dynamic>).single as Map<String, dynamic>;
      final imported = _TestWallet('replacement')..mainDB = MainDB.instance;
      await db.writeTxn(
        () => db.walletInfo.put(
          WalletInfo.createNew(
            coin: old.cryptoCurrency,
            name: 'restored',
            walletIdOverride: imported.walletId,
            otherDataJsonString: record['otherDataJsonString'] as String,
          ),
        ),
      );
      final recovered = await imported.getRestoredWallet(
        path: p.join(dir.path, 'restored'),
        password: 'ephemeral',
        mnemonic: seed,
        seedOffset: '',
      );
      addTearDown(() => csMonero.close(recovered));
      imported.wallet = recovered;
      expect((await csMonero.getAddress(recovered)) == root, isTrue);
      // Resume an interrupted metadata replay with one account already created.
      await csMonero.createAccount(recovered, '');
      await imported.refreshAccounts();
      await imported.refreshAccounts();
      final accounts = imported.accountSession;
      expect(accounts.source, isNull);
      expect(accounts.accounts.length, 3);
      expect(accounts.accounts[1].label, 'Daily');
      expect(accounts.accounts[2].hidden, isTrue);
      expect(() => accounts.select(ref), throwsStateError);
      accounts.select(accounts.accounts[1].ref);
      expect(
        (await imported.getCurrentReceivingAddress())!.value == issued.value,
        isTrue,
      );
      await imported.generateNewReceivingAddress();
      expect((await imported.getCurrentReceivingAddress())!.derivationIndex, 2);
      expect((await old.getCurrentReceivingAddress())!.derivationIndex, 1);
      expect(old.info.otherData[AccountMetadata.key], isNotNull);
      expect(imported.info.cachedBalance.total.raw, BigInt.zero);
      await db.writeTxn(() async {
        await db.addresses
            .where()
            .walletIdEqualTo(imported.walletId)
            .deleteAll();
        await db.walletInfo.deleteByWalletId(imported.walletId);
      });
      expect(await db.walletInfo.getByWalletId(imported.walletId), isNull);
      expect(old.info.otherData[AccountMetadata.key], isNotNull);
      expect(
        (await old.accountAddresses(ref))
            .every((a) => a.id != Isar.autoIncrement),
        isTrue,
      );

      // An old refresh cannot restore a closed session even though exit()
      // keeps the same wallet2 handle for a subsequent reopen.
      old.prefs = SessionPrefs();
      old.hold = Completer<void>();
      final refresh = old.refreshAccounts();
      await old.reading.future;
      await old.exit();
      old.hold!.complete();
      await refresh;
      expect(old.accountSession.accounts, isEmpty);
      expect(old.accountSession.source, isNull);
      await old.updateBalance(shouldUpdateUtxos: false);
      expect(old.accountSession.accounts, isEmpty);
      await old.refreshAccounts();
      expect(old.accountSession.accounts, hasLength(3));
      expect(old.accountSession.source, isNull);
    },
    skip: !const bool.fromEnvironment('TEST_NATIVE_MONERO'),
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
