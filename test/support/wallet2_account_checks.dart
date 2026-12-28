import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/address.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/transaction.dart'
    show TransactionSchema;
import 'package:stackwallet/models/isar/models/blockchain_data/utxo.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/v2/transaction_v2.dart';
import 'package:stackwallet/wallets/crypto_currency/intermediate/cryptonote_currency.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/wallet/intermediate/cryptonote_accounts.dart';
import 'package:stackwallet/wallets/wallet/intermediate/cryptonote_wallet.dart';
import 'package:stackwallet/wl_gen/interfaces/cs_salvium_interface.dart'
    show WrappedWallet;

import 'isar_test_utils.dart';

Future<void> checkWallet2Accounts(
  CryptonoteWallet<CryptonoteCurrency> wallet, {
  required Future<WrappedWallet> Function(String path) create,
  required Future<WrappedWallet> Function(String path) reopen,
  required Future<WrappedWallet> Function(String path, String mnemonic) restore,
  required String Function(WrappedWallet wallet) seed,
  required Future<void> Function(WrappedWallet wallet) close,
}) async {
  final dir = await Directory.systemTemp.createTemp('accounts-');
  addTearDown(() => dir.delete(recursive: true));
  await initializeTestIsar();
  final isar = await Isar.open([
    WalletInfoSchema,
    AddressSchema,
    TransactionSchema,
    UTXOSchema,
    TransactionV2Schema,
  ], directory: dir.path);
  addTearDown(() => isar.close());
  await MainDB.instance.initMainDB(mock: isar);
  wallet.mainDB = MainDB.instance;
  final w = wallet as CryptonoteAccounts<CryptonoteCurrency>;
  await isar.writeTxn(() async {
    await isar.walletInfo.put(
      WalletInfo.createNew(
        coin: wallet.cryptoCurrency,
        walletIdOverride: wallet.walletId,
        name: 'Disposable',
        restoreHeight: 0,
      ),
    );
  });
  final path = '${dir.path}/empty';
  var native = await create(path);
  wallet.wallet = native;
  addTearDown(() async {
    final active = wallet.wallet;
    wallet.wallet = null;
    if (active != null) await close(active);
  });

  await w.refreshAccounts();
  final session = w.accountSession;
  final first = session.accounts.single;
  final mnemonic = seed(native);
  final old = session.source;
  final second = await w.createAccount('Secondary');
  expect(session.source, isNull);
  expect(() => w.requireSpendAccount(old), throwsStateError);
  expect(await w.getCurrentReceivingAddress(), isNull);
  session.select(second);
  final address = await w.getCurrentReceivingAddress();
  await w.generateNewReceivingAddress();
  final next = await w.getCurrentReceivingAddress();
  expect(next!.derivationIndex, 1);
  expect(next.value != address!.value, isTrue);
  expect(
    session.lookup(first.ref).receivingAddress == first.receivingAddress,
    isTrue,
  );
  expect(w.requireSpendAccount(session.source), 1);
  await w.renameAccount(second, 'Renamed');
  await w.hideAccount(second, true);
  expect(session.source, isNull);
  expect(() => session.select(second), throwsStateError);
  expect(wallet.wallet, same(native));
  await w.updateTransactions();
  await w.updateBalance();
  expect(wallet.info.cachedBalance.total.raw, BigInt.zero);

  session.invalidate();
  wallet.wallet = null;
  await close(native);
  native = await reopen(path);
  wallet.wallet = native;
  await w.refreshAccounts();
  expect(session.lookup(second).hidden, isTrue);
  expect(session.lookup(second).label, 'Renamed');
  await w.hideAccount(second, false);
  session.select(second);
  expect((await w.getCurrentReceivingAddress())!.value == next.value, isTrue);

  // Simulate a backup restore with the wallet's metadata but a fresh
  // wallet2 database. The seed alone cannot recover labels or empty rows.
  session.invalidate();
  wallet.wallet = null;
  await close(native);
  native = await restore('${dir.path}/restored', mnemonic);
  wallet.wallet = native;
  await w.refreshAccounts();
  expect(session.source, isNull);
  expect(session.lookup(second).label, 'Renamed');
  session.select(second);
  expect((await w.getCurrentReceivingAddress())!.value == next.value, isTrue);
  final rows = await w.accountApi.getAccounts(native);
  expect(rows.map((e) => e.addressCount), [1, 2]);
  expect(rows[1].label, 'Renamed');

  await expectLater(w.extendAccountScan(270, 0), throwsRangeError);
  await w.extendAccountScan(2, 2);
  final recovered = await w.accountApi.getAccounts(native);
  expect(recovered.map((e) => e.addressCount), [1, 2, 3]);
  expect((await w.getCurrentReceivingAddress())!.value == next.value, isTrue);
}
