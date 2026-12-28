import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:coinlib_flutter/coinlib_flutter.dart' as coinlib;
import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/electrumx_rpc/electrumx_client.dart';
import 'package:stackwallet/models/isar/models/transaction_note.dart';
import 'package:stackwallet/models/input.dart';
import 'package:stackwallet/models/keys/view_only_wallet_data.dart';
import 'package:stackwallet/wallets/wallet/wallet_mixin_interfaces/extended_keys_interface.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/v2/input_v2.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/v2/output_v2.dart';
import 'package:stackwallet/wallets/models/account_activity.dart';
import 'package:stackwallet/wallets/models/account_address_reuse.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/address.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/transaction.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/utxo.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/v2/transaction_v2.dart';
import 'package:stackwallet/utilities/enums/derive_path_type_enum.dart';
import 'package:stackwallet/utilities/amount/amount.dart';
import 'package:stackwallet/wallets/wallet/wallet_mixin_interfaces/hd_accounts.dart';
import 'package:stackwallet/wallets/wallet/wallet_mixin_interfaces/rbf_interface.dart';
import 'package:stackwallet/models/isar/ordinal.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/models/tx_data.dart';
import 'package:stackwallet/wallets/wallet/impl/bitcoin_wallet.dart';
import 'package:stackwallet/wallets/wallet/wallet_mixin_interfaces/accounts_interface.dart';

import '../support/isar_test_utils.dart';

class _SignedParent extends Fake implements ElectrumXClient {
  _SignedParent(this.payment);
  final TxData payment;

  @override
  Future<Map<String, dynamic>> getTransaction({
    required String txHash,
    bool verbose = true,
    String? requestID,
  }) async {
    expect(txHash == payment.tempTx!.txid, isTrue);
    expect(verbose, isFalse);
    return {'rawtx': payment.raw!};
  }
}

class TestBitcoin extends BitcoinWallet<Bitcoin> {
  TestBitcoin() : super(CryptoCurrencyNetwork.main) {
    mainDB = MainDB.instance;
  }

  @override
  String get walletId => 'synthetic';
  @override
  Future<int> get chainHeight async => 500;
  @override
  Future<coinlib.HDPrivateKey> getRootHDNode() async =>
      coinlib.HDPrivateKey.fromSeed(
        Uint8List.fromList(List.generate(32, (i) => i)),
      );

  @override
  Future<bool> get serverCanBatch async => true;
  @override
  Future<void> refresh() async => updateBalance();
  final used = <String>{};
  @override
  Future<int> fetchTxCount({required String addressScriptHash}) async =>
      used.contains(addressScriptHash) ? 1 : 0;
  @override
  Future<List<int>> fetchTxCountBatched({
    required List<String> addresses,
  }) async => [
    for (final address in addresses)
      used.contains(cryptoCurrency.addressToScriptHash(address: address))
          ? 1
          : 0,
  ];
}

class _WatchOnly extends TestBitcoin {
  _WatchOnly(this.data);
  final ViewOnlyWalletData data;

  @override
  bool get isViewOnly => true;
  @override
  ViewOnlyWalletType get viewOnlyType => data.type;
  @override
  Future<ViewOnlyWalletData> getViewOnlyWalletData() async => data;
  @override
  Future<coinlib.HDPrivateKey> getRootHDNode() =>
      throw StateError('A watch-only wallet cannot derive private keys');
}

Future<Isar> setupDb(HDAccounts wallet) async {
  final root = await Directory.systemTemp.createTemp('hd-wallet-');
  addTearDown(() => root.delete(recursive: true));
  final isar = await Isar.open(
    [
      AddressSchema,
      TransactionSchema,
      TransactionV2Schema,
      TransactionNoteSchema,
      UTXOSchema,
      OrdinalSchema,
      WalletInfoSchema,
    ],
    directory: root.path,
    name: 'hd-accounts-test',
    inspector: false,
  );
  addTearDown(() => isar.close());
  await MainDB.instance.initMainDB(mock: isar);
  await isar.writeTxn(
    () => isar.walletInfo.put(
      WalletInfo.createNew(
        coin: wallet.cryptoCurrency,
        name: 'synthetic',
        walletIdOverride: wallet.walletId,
      ).copyWith(cachedChainHeight: 500),
    ),
  );
  return isar;
}

UTXO funding(Address address, String hash, int value) => UTXO(
  walletId: address.walletId,
  txid: hash,
  vout: 0,
  value: value,
  name: '',
  isBlocked: false,
  blockedReason: null,
  isCoinbase: false,
  blockHash: 'block',
  blockHeight: 1,
  blockTime: 1,
  address: address.value,
);

Future<void> verifyAccountRotation(HDAccounts wallet, Set<String> used) async {
  final primary = wallet.accountSession.accounts.single.ref;
  await wallet.generateNewChangeAddress();
  final sibling = await wallet.createAccount('Sibling');
  Future<List<int>> useCurrent(WalletAccountRef ref) async {
    wallet.accountSession.select(ref);
    final addresses = [
      (await wallet.getCurrentReceivingAddress())!,
      (await wallet.getCurrentChangeAddress())!,
    ];
    for (final row in addresses) {
      used.add(wallet.cryptoCurrency.addressToScriptHash(address: row.value));
    }
    return addresses.map((row) => row.derivationIndex).toList();
  }

  // A pre-upgrade preference only applies to the original account.
  final old = await useCurrent(primary);
  expect(await useCurrent(sibling), [0, 0]);
  await wallet.info.updateOtherData(
    newEntries: {WalletInfoKeys.reuseAddress: true},
    isar: wallet.mainDB.isar,
  );
  wallet.accountSession.select(null);
  await wallet.checkReceivingAddressForTransactions();
  await wallet.checkChangeAddressForTransactions();
  expect(await useCurrent(primary), old);
  expect(await useCurrent(sibling), [1, 1]);

  // The same script family/index on a sibling cannot suppress rotation here.
  await wallet.info.updateOtherData(
    newEntries: {
      WalletInfoKeys.reuseAddress: false,
      accountReuseKey(sibling.accountId): true,
    },
    isar: wallet.mainDB.isar,
  );
  await wallet.checkReceivingAddressForTransactions();
  await wallet.checkChangeAddressForTransactions();
  expect(await useCurrent(primary), old.map((i) => i + 1).toList());
  expect(await useCurrent(sibling), [1, 1]);
}

// Expected Electrum script hashes were generated independently with
// bip_utils and validated against Core descriptors for these branch paths.
Future<void> verifyVectors(HDAccounts wallet, String asset) async {
  final values =
      jsonDecode(await File(asset).readAsString()) as Map<String, dynamic>;
  for (final entry in values.entries) {
    final parts = entry.key.split(':').map(int.parse).toList();
    final path = DerivePathType.values.byName('bip${parts[0]}');
    final address = await wallet.deriveWalletAddress(
      account: parts[1],
      chain: parts[2],
      index: parts[3],
      derivePathType: path,
    );
    expect(
      wallet.cryptoCurrency.addressToScriptHash(address: address.value),
      entry.value,
      reason: entry.key,
    );
  }
}

/// Test an isolated, already matured local regtest outpoint. Only submit to
/// testmempoolaccept. These tests never broadcast or contact a public service.
Future<void> verifyRegtest(HDAccounts wallet, String file) async {
  final fixture =
      jsonDecode(await File(file).readAsString()) as Map<String, dynamic>;
  final primary = wallet.accountSession.accounts.single.ref;
  final target = (await wallet.getCurrentReceivingAddress())!;
  final ref = await wallet.createAccount('Source');
  wallet.accountSession.select(ref);
  final source = (await wallet.getCurrentReceivingAddress())!;
  final coin = UTXO(
    walletId: wallet.walletId,
    txid: fixture['txid'] as String,
    value: fixture['value'] as int,
    vout: fixture['vout'] as int,
    name: '',
    isBlocked: false,
    blockedReason: null,
    isCoinbase: true,
    blockHash: 'regtest',
    blockHeight: fixture['height'] as int,
    blockTime: 1,
    address: source.value,
  );
  await MainDB.instance.putUTXOs([coin]);
  await wallet.updateBalance();
  await wallet.info.updateOtherData(
    newEntries: {WalletInfoKeys.enableOptInRbf: true},
    isar: MainDB.instance.isar,
  );
  final payment = TxData(
    accountSource: wallet.accountSession.source,
    feeRateAmount: BigInt.from(10000),
    recipients: [
      TxRecipient(
        address: target.value,
        amount: Amount(rawValue: BigInt.from(1000000), fractionDigits: 8),
        addressType: target.type,
        isChange: false,
      ),
    ],
    utxos: {StandardInput(coin)},
  );
  final tx = await wallet.prepareSend(txData: payment);
  expect(tx.usedUTXOs!.single.id == coin.txid, isTrue);
  expect(tx.accountSource, same(wallet.accountSession.source));
  final sweep = await wallet.prepareSend(
    txData: payment.copyWith(
      recipients: [
        TxRecipient(
          address: target.value,
          addressType: target.type,
          isChange: false,
          amount: Amount(rawValue: BigInt.from(coin.value), fractionDigits: 8),
        ),
      ],
    ),
  );
  expect(sweep.usedUTXOs!.single.id == coin.txid, isTrue);
  expect(
    sweep.fee!.raw + sweep.recipients!.single.amount.raw,
    BigInt.from(coin.value),
  );
  final packages = [
    [tx],
    [sweep],
  ];
  wallet.electrumXClient = _SignedParent(tx);
  final replacement = await (wallet as RbfInterface).prepareRbfSend(
    oldTransaction: tx.tempTx!,
    newRate: 30,
  );
  expect(replacement.fee!.raw > tx.fee!.raw, isTrue);
  expect(replacement.accountSource, same(wallet.accountSession.source));
  expect(replacement.usedUTXOs!.single.id == coin.txid, isTrue);
  packages.add([replacement]);

  if (wallet is TestBitcoin) {
    // Core can verify a parent+child package together without broadcasting.
    final parent = tx.tempTx!;
    final change = tx.recipients!.singleWhere((r) => r.isChange);
    final output = parent.outputs.indexWhere(
      (o) => o.addresses.contains(change.address),
    );
    final pending = UTXO(
      walletId: wallet.walletId,
      txid: parent.txid,
      vout: output,
      value: change.amount.raw.toInt(),
      name: '',
      isBlocked: false,
      blockedReason: null,
      isCoinbase: false,
      blockHash: null,
      blockHeight: null,
      blockTime: null,
      address: change.address,
    );
    await MainDB.instance.putUTXOs([pending]);
    final child = await wallet.prepareSend(
      txData: payment.copyWith(utxos: {StandardInput(pending)}),
    );
    expect(child.usedUTXOs!.single.id == parent.txid, isTrue);
    packages.add([tx, child]);
  }
  wallet.accountSession.select(primary);
  for (final draft in packages.expand((p) => p)) {
    await expectLater(wallet.confirmSend(txData: draft), throwsStateError);
  }
  await expectLater(wallet.confirmSend(txData: tx), throwsStateError);
  await expectLater(
    wallet.prepareSend(
      txData: payment.copyWith(accountSource: wallet.accountSession.source),
    ),
    throwsStateError,
  );
  final unfunded = TxData(
    accountSource: wallet.accountSession.source,
    recipients: payment.recipients,
    feeRateAmount: payment.feeRateAmount,
  );
  expect(await wallet.feeCandidates(), isEmpty);
  await expectLater(
    wallet.prepareSend(txData: unfunded),
    throwsA(isA<Exception>()),
  );
  wallet.accountSession.select(ref);
  await expectLater(
    wallet.confirmSend(
      txData: tx.copyWith(accountSource: wallet.accountSession.source),
    ),
    throwsStateError,
  );
  for (final package in packages) {
    final process = await Process.start(fixture['cli'] as String, [
      '-regtest',
      '-datadir=${fixture["data"]}',
      '-rpcport=${fixture["port"]}',
      '-stdin',
      'testmempoolaccept',
    ]);
    process.stdin.writeln(jsonEncode(package.map((d) => d.raw!).toList()));
    await process.stdin.close();
    final result = await process.stdout.transform(utf8.decoder).join();
    expect(await process.exitCode, 0);
    final responses = jsonDecode(result) as List;
    expect(responses.length, package.length);
    for (final response in responses.cast<Map<String, dynamic>>()) {
      expect(
        response['allowed'],
        isTrue,
        reason: response['reject-reason'] as String?,
      );
    }
  }
}

Future<void> verifyTransfer(HDAccounts wallet) async {
  final first = wallet.accountSession.accounts.single.ref;
  final original = (await wallet.getCurrentReceivingAddress())!;
  final second = await wallet.createAccount('Receiver');
  wallet.accountSession.select(second);
  final target = (await wallet.getCurrentReceivingAddress())!;
  final db = MainDB.instance.isar;
  final tx = TransactionV2(
    walletId: wallet.walletId,
    txid: 'synthetic',
    hash: '',
    timestamp: 1,
    blockHash: null,
    height: null,
    version: 2,
    type: TransactionType.outgoing,
    subType: TransactionSubType.none,
    otherData: null,
    inputs: [
      InputV2.isarCantDoRequiredInDefaultConstructor(
        scriptSigHex: null,
        scriptSigAsm: null,
        sequence: null,
        outpoint: null,
        addresses: [original.value],
        valueStringSats: '200000003',
        witness: null,
        innerRedeemScriptAsm: null,
        coinbase: null,
        walletOwns: true,
      ),
    ],
    outputs: [
      OutputV2.isarCantDoRequiredInDefaultConstructor(
        scriptPubKeyHex: '',
        addresses: [target.value],
        valueStringSats: '100000001',
        walletOwns: true,
      ),
      OutputV2.isarCantDoRequiredInDefaultConstructor(
        scriptPubKeyHex: '',
        addresses: [original.value],
        valueStringSats: '99999900',
        walletOwns: true,
      ),
    ],
  );
  await db.writeTxn(() => db.transactionV2s.put(tx));
  await wallet.refreshAccounts();
  final stored = (await db.transactionV2s.where().findAll()).single;
  final debit = stored.forAccount(first)!;
  final credit = stored.forAccount(second)!;
  expect(debit.type, TransactionType.outgoing);
  expect(credit.type, TransactionType.incoming);
  expect(debit.getFee(fractionDigits: 8).decimal.toString(), '0.00000102');
  expect(credit.getFee(fractionDigits: 8).raw, BigInt.zero);
  expect(
    debit
        .getAmountSentFromThisWallet(fractionDigits: 8, subtractFee: true)
        .decimal
        .toString(),
    '1.00000001',
  );
  expect(
    credit.getAmountReceivedInThisWallet(fractionDigits: 8).decimal.toString(),
    '1.00000001',
  );
  expect(credit.inputs.single.walletOwns, isFalse);
  expect(credit.outputs.map((o) => o.walletOwns), [true, false]);
  expect(debit.outputs.map((o) => o.walletOwns), [false, true]);
  expect(stored.outputs.every((o) => o.walletOwns), isTrue);
  await expectLater(
    (wallet as RbfInterface).prepareRbfSend(
      oldTransaction: credit,
      newRate: 10,
    ),
    throwsStateError,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await initializeTestIsar();
    await coinlib.loadCoinlib();
  });
  late TestBitcoin wallet;
  setUp(() async {
    wallet = TestBitcoin();
    await setupDb(wallet);
    await wallet.checkSaveInitialReceivingAddress();
    await wallet.refreshAccounts();
  });

  test(
    'receiving and change address reuse only applies to the chosen account',
    () => verifyAccountRotation(wallet, wallet.used),
  );

  test(
    'watch-only account imports keep their public path and forbid spending',
    () async {
      final second = await wallet.createAccount('Watching');
      wallet.accountSession.select(second);
      final external = await wallet.typedReceivingAddress(
        second,
        AddressType.p2wpkh,
      );
      final pub = (await wallet.getXPubs()).xpubs.singleWhere(
        (p) => p.path.startsWith("m/84'"),
      );
      final db = MainDB.instance.isar;
      for (final path in [pub.path, "m/84'/0'/0'"]) {
        await db.writeTxn(() => db.addresses.clear());
        final watcher = _WatchOnly(
          ExtendedKeysViewOnlyWalletData(
            walletId: wallet.walletId,
            xPubs: [XPub(path: path, encoded: pub.encoded)],
          ),
        );
        await watcher.checkSaveInitialReceivingAddress();
        await watcher.refreshAccounts();
        expect(watcher.accountSession.selected!.ref, second);
        expect(watcher.info.mainAddressType, AddressType.p2wpkh);
        expect(
          (await watcher.typedReceivingAddress(
                second,
                AddressType.p2wpkh,
              )).value ==
              external.value,
          isTrue,
        );
        await expectLater(
          watcher.createAccount('Other'),
          throwsUnsupportedError,
        );
        await expectLater(
          watcher.prepareSend(txData: TxData()),
          throwsStateError,
        );
        await expectLater(
          watcher.typedReceivingAddress(second, AddressType.p2tr),
          throwsStateError,
        );
        expect(
          watcher.accountOperations.contains(AccountOperation.spend),
          isFalse,
        );
        watcher.used.add(
          watcher.cryptoCurrency.addressToScriptHash(address: external.value),
        );
        await watcher.info.updateOtherData(
          newEntries: {accountReuseKey(second.accountId): true},
          isar: db,
        );
        await watcher.checkReceivingAddressForTransactions();
        expect(
          (await watcher.getCurrentReceivingAddress())!.derivationIndex,
          0,
        );
        await watcher.generateNewReceivingAddress();
        expect(
          (await watcher.getCurrentReceivingAddress())!.derivationIndex,
          1,
        );
      }
    },
  );

  test('watching one address never derives a different script type', () async {
    final primary = wallet.accountSession.accounts.single.ref;
    final external = await wallet.typedReceivingAddress(
      primary,
      AddressType.p2pkh,
    );
    final db = MainDB.instance.isar;
    await db.writeTxn(() => db.addresses.clear());
    await MainDB.instance.putAddress(external);
    final watcher = _WatchOnly(
      AddressViewOnlyWalletData(
        walletId: wallet.walletId,
        address: external.value,
      ),
    );
    await watcher.refreshAccounts();
    expect(watcher.info.mainAddressType, AddressType.p2pkh);
    expect(
      (await watcher.typedReceivingAddress(primary, AddressType.p2pkh)).value ==
          external.value,
      isTrue,
    );
    await expectLater(
      watcher.typedReceivingAddress(primary, AddressType.p2tr),
      throwsStateError,
    );
    await expectLater(watcher.getPrivateKey(external), throwsStateError);
  });

  test(
    'Bitcoin projects both accounts from one payment and one fee',
    () => verifyTransfer(wallet),
  );

  test(
    'address cursors survive restoring only the encrypted metadata',
    () async {
      final a = await wallet.createAccount('Savings');
      wallet.accountSession.select(a);
      await wallet.generateNewReceivingAddress();
      await wallet.generateNewChangeAddress();
      final external = (await wallet.getCurrentReceivingAddress())!;
      final change = (await wallet.getCurrentChangeAddress())!;
      final db = MainDB.instance.isar;
      await db.writeTxn(() => db.addresses.clear());
      final restored = TestBitcoin();
      await restored.refreshAccounts();
      restored.accountSession.select(a);
      expect(
        (await restored.getCurrentReceivingAddress())!.value == external.value,
        isTrue,
      );
      expect(
        (await restored.getCurrentChangeAddress())!.value == change.value,
        isTrue,
      );
      expect((await restored.accountAddresses(a)).length, 4);
    },
  );

  test(
    'Bitcoin BIP44, 49, 84 and 86 script vectors',
    () => verifyVectors(wallet, 'test/support/bitcoin_hd_vectors.json'),
  );
  const fixture = String.fromEnvironment('BITCOIN_HD_REGTEST');
  test(
    'Bitcoin Core accepts the signed account 1 payment',
    () => verifyRegtest(wallet, fixture),
    skip: fixture.isEmpty,
  );

  test(
    'keeps indices, public export and labels local to each account',
    () async {
      final first = wallet.accountSession.accounts.single;
      final old = (await wallet.getCurrentReceivingAddress())!;
      final next = await wallet.createAccount('Trip');
      expect(wallet.accountSession.source, isNull);
      expect(await wallet.getCurrentReceivingAddress(), isNull);
      await expectLater(wallet.getXPubs(), throwsStateError);
      wallet.accountSession.select(next);
      final second = (await wallet.getCurrentReceivingAddress())!;
      expect(second.derivationPath!.value, "m/86'/0'/1'/0/0");
      expect(old.value == second.value, isFalse);
      final change = (await wallet.getCurrentChangeAddress())!;
      expect(change.derivationPath!.value, "m/86'/0'/1'/1/0");
      final keys = await wallet.getXPubs();
      expect(keys.xpubs.every((e) => e.path.endsWith("/1'")), isTrue);
      expect(
        keys.xpubs.every((e) => e.source == wallet.accountSession.source),
        isTrue,
      );
      await wallet.generateNewReceivingAddress();
      expect((await wallet.getCurrentReceivingAddress())!.derivationIndex, 1);
      await expectLater(
        wallet.typedReceivingAddress(first.ref, AddressType.p2tr),
        throwsStateError,
      );
      await wallet.renameAccount(next, 'Renamed');
      wallet.accountSession.select(first.ref);
      expect(
        (await wallet.getCurrentReceivingAddress())!.value == old.value,
        isTrue,
      );
      expect(
        keys.xpubs.every((e) => e.source != wallet.accountSession.source),
        isTrue,
      );
      await wallet.hideAccount(next, true);
      final reopened = TestBitcoin();
      await reopened.refreshAccounts();
      expect(reopened.accountSession.lookup(next).label, 'Renamed');
      expect(reopened.accountSession.lookup(next).hidden, isTrue);
      expect(() => reopened.accountSession.select(next), throwsStateError);
      expect(
        () => reopened.accountSession.select(
          const WalletAccountRef('foreign', '0'),
        ),
        throwsStateError,
      );
    },
  );

  test('signs only a registered address of the selected account', () async {
    final primary = wallet.accountSession.accounts.single.ref;
    final source = await wallet.typedReceivingAddress(
      primary,
      AddressType.p2pkh,
    );
    final next = await wallet.createAccount('Savings');
    wallet.accountSession.select(next);
    await expectLater(
      wallet.signMessage('synthetic', address: source),
      throwsStateError,
    );
    wallet.accountSession.select(primary);
    final signature = await wallet.signMessage('synthetic', address: source);
    expect(
      await wallet.verifyMessage(
        'synthetic',
        address: source.value,
        signature: signature,
      ),
      isTrue,
    );
    final forged = source.copyWith(value: 'not registered');
    await expectLater(
      wallet.signMessage('synthetic', address: forged),
      throwsStateError,
    );
  });

  test(
    'account selection limits automatic, explicit and stale inputs',
    () async {
      final one = wallet.accountSession.accounts.single.ref;
      final address = (await wallet.getCurrentReceivingAddress())!;
      final two = await wallet.createAccount('Second');
      wallet.accountSession.select(two);
      final other = (await wallet.getCurrentReceivingAddress())!;
      final coins = [
        funding(address, 'source', 10000),
        funding(other, 'sibling', 70000),
      ];
      await MainDB.instance.putUTXOs(coins);
      await wallet.updateBalance();
      expect(
        wallet.accountSession.selected!.balance.spendable.raw.toInt(),
        70000,
      );
      expect(wallet.info.cachedBalance.spendable.raw.toInt(), 80000);
      expect((await wallet.automaticInputCandidates()).single.txid, 'sibling');
      await expectLater(
        wallet.addSigningKeys(coins.map(StandardInput.new).toList()),
        throwsStateError,
      );
      final source = wallet.accountSession.source;
      await expectLater(
        wallet.prepareNotificationTx(
          selectedTxFeeRate: BigInt.one,
          targetPaymentCodeString: '',
        ),
        throwsStateError,
      );
      await expectLater(
        wallet.addSigningKeys([
          StandardInput(coins.first.copyWith(address: other.value)),
        ]),
        throwsStateError,
      );
      wallet.accountSession.select(one);
      await expectLater(
        wallet.confirmSend(txData: TxData(accountSource: source)),
        throwsStateError,
      );
      expect((await wallet.automaticInputCandidates()).single.txid, 'source');
    },
  );

  Future<TxData> preparePayment() async {
    final address = (await wallet.getCurrentReceivingAddress())!;
    final coin = funding(address, '7a' * 32, 10000000);
    await MainDB.instance.putUTXOs([coin]);
    await wallet.updateBalance();
    final second = await wallet.createAccount('Recipient');
    wallet.accountSession.select(wallet.accountSession.accounts.first.ref);
    return wallet.prepareSend(
      txData: TxData(
        accountSource: wallet.accountSession.source,
        feeRateAmount: BigInt.from(10000),
        recipients: [
          TxRecipient(
            address: wallet.accountSession.lookup(second).receivingAddress,
            addressType: address.type,
            amount: Amount(rawValue: BigInt.from(1000000), fractionDigits: 8),
            isChange: false,
          ),
        ],
        utxos: {StandardInput(coin)},
      ),
    );
  }

  test(
    'rejects a frozen outpoint even through a stale unblocked copy',
    () async {
      final draft = await preparePayment();
      final input = draft.usedUTXOs!.single as StandardInput;
      await MainDB.instance.putUTXO(input.utxo.copyWith(isBlocked: true));
      await expectLater(
        wallet.checkHdInputs([input], draft.accountSource),
        throwsStateError,
      );
      await expectLater(
        wallet.prepareSend(txData: draft.copyWith(utxos: {input})),
        throwsStateError,
      );
      await expectLater(wallet.confirmSend(txData: draft), throwsStateError);
    },
  );

  test('review binds signed recipients, fee, inputs and source', () async {
    final draft = await preparePayment();
    final recipient = draft.recipients!.firstWhere((r) => !r.isChange);
    for (final changed in [
      draft.copyWith(fee: recipient.amount),
      draft.copyWith(recipients: [recipient.copyWith(amount: draft.fee)]),
      draft.copyWith(recipients: [recipient.copyWith(address: 'changed')]),
      draft.copyWith(recipients: [recipient.copyWith(isChange: true)]),
      draft.copyWith(usedUTXOs: []),
      draft.copyWith(openAlias: 'different'),
      draft.copyWith(raw: 'changed'),
    ]) {
      await expectLater(wallet.confirmSend(txData: changed), throwsStateError);
    }
    expect(() => draft.recipients!.clear(), throwsUnsupportedError);
    expect(() => draft.usedUTXOs!.clear(), throwsUnsupportedError);
    wallet.requireHdDraft(draft.copyWith(note: 'Local note', noteOnChain: ''));
    expect(() => wallet.requireHdDraft(draft), throwsStateError);
  });

  test(
    'cancelling a prepared HD payment invalidates the signed draft',
    () async {
      final draft = await preparePayment();
      await wallet.cancelSend(txData: draft.copyWith(note: 'Optional note'));
      expect(() => wallet.requireHdDraft(draft), throwsStateError);
    },
  );

  test(
    'preserves proven legacy addresses without trusting missing paths',
    () async {
      final db = MainDB.instance.isar;
      final original = await wallet.deriveWalletAddress(
        chain: 0,
        index: 7,
        derivePathType: DerivePathType.bip44,
      );
      final unrelated = await wallet.deriveWalletAddress(
        account: 2,
        chain: 0,
        index: 8,
        derivePathType: DerivePathType.bip44,
      );
      final legacy = [
        for (final a in [original, unrelated])
          Address(
            walletId: a.walletId,
            value: a.value,
            publicKey: const [],
            derivationIndex: a.derivationIndex,
            derivationPath: null,
            type: a.type,
            subType: a.subType,
            otherData: 'preserve',
          ),
      ];
      await db.writeTxn(() async {
        await db.addresses.putAll(legacy);
        final info = (await db.walletInfo.where().findFirst())!;
        await db.walletInfo.put(info.copyWith(otherDataJsonString: '{}'));
      });
      await MainDB.instance.putUTXOs([
        funding(original, 'aa' * 32, 5000000),
        funding(unrelated, 'bb' * 32, 6000000),
      ]);
      final migrated = TestBitcoin();
      await migrated.refreshAccounts();
      final primary = migrated.accountSession.accounts.single;
      expect(primary.balance.spendable.raw.toInt(), 5000000);
      final restored = await migrated.typedReceivingAddress(
        primary.ref,
        original.type,
      );
      expect(restored.value == original.value, isTrue);
      expect(restored.id, legacy.first.id);
      expect(restored.otherData, 'preserve');
      expect(restored.derivationPath?.value, original.derivationPath?.value);
      expect(restored.publicKey, original.publicKey);
      await migrated.createAccount('Savings');
      migrated.accountSession.select(primary.ref);
      final next = await migrated.generateNextReceivingAddress(
        derivePathType: DerivePathType.bip44,
      );
      expect(next.derivationIndex, 8);
      expect(next.value != unrelated.value, isTrue);
      final unverified = (await db.addresses.get(legacy.last.id))!;
      expect(unverified.derivationPath, isNull);
      await expectLater(migrated.getPrivateKey(unverified), throwsStateError);
    },
  );

  test(
    'finds a known HD address beyond both account and address gaps',
    () async {
      final external = await wallet.deriveWalletAddress(
        account: 3,
        chain: 0,
        index: 75,
        derivePathType: DerivePathType.bip84,
      );
      final old = wallet.accountSession.source;
      wallet.used.add(
        wallet.cryptoCurrency.addressToScriptHash(address: external.value),
      );
      await MainDB.instance.putUTXOs([funding(external, '9d' * 32, 123456)]);
      expect(wallet, isA<AccountRecovery>());
      final recovery = wallet as AccountRecovery;
      for (final (account, address) in [(-1, 0), (0, -1), (65, 0), (3, 500)]) {
        await expectLater(
          recovery.recoverAccount(account: account, address: address),
          throwsRangeError,
        );
      }
      await recovery.recoverAccount(account: 3, address: 75);
      expect(wallet.accountSession.accounts.length, 4);
      expect(() => wallet.accountSession.requireSource(old), throwsStateError);
      final restored = wallet.accountSession.accounts.last;
      expect(restored.balance.spendable.raw.toInt(), 123456);
      final addresses = await wallet.accountAddresses(restored.ref);
      expect(addresses.any((a) => a.value == external.value), isTrue);
      final reopened = TestBitcoin();
      await reopened.refreshAccounts();
      expect(
        reopened.accountSession
            .lookup(restored.ref)
            .balance
            .spendable
            .raw
            .toInt(),
        123456,
      );
      final watcher = _WatchOnly(
        AddressViewOnlyWalletData(
          walletId: wallet.walletId,
          address: external.value,
        ),
      );
      await expectLater(
        (watcher as AccountRecovery).recoverAccount(account: 1, address: 0),
        throwsUnsupportedError,
      );
    },
  );

  test('restore scans a full gap after each saved address cursor', () async {
    final second = await wallet.createAccount('Backup');
    final records = wallet.info.otherData['hdAccountsV1'] as List;
    final gap = wallet.cryptoCurrency.maxUnusedAddressGap;
    (records.last as Map)['bip84/0'] = gap + 3;
    await wallet.info.updateOtherData(
      newEntries: {'hdAccountsV1': records},
      isar: MainDB.instance.isar,
    );
    final root = await wallet.getRootHDNode();
    const type = DerivePathType.bip84;
    final funded = await wallet.deriveWalletAddress(
      account: int.parse(second.accountId),
      chain: 0,
      index: gap * 2,
      derivePathType: type,
    );
    wallet.used.add(
      wallet.cryptoCurrency.addressToScriptHash(address: funded.value),
    );
    final results = [
      await wallet.checkGapsBatched(12, root, type, 0, account: 1),
      await wallet.checkGapsLinearly(root, type, 0, account: 1),
    ];
    for (final result in results) {
      expect(result.index, funded.derivationIndex);
      expect(result.addresses.length, greaterThanOrEqualTo(gap * 3 + 1));
      expect(result.addresses.length, lessThan(gap * 3 + 13));
    }
    final other = await wallet.checkGapsLinearly(root, type, 1, account: 1);
    expect(other.addresses.length, lessThanOrEqualTo(gap + 1));
  });

  test(
    'discovers used change in a nonzero account and stops at a gap',
    () async {
      final coin = wallet.cryptoCurrency;
      final path = coin.constructDerivePath(
        derivePathType: DerivePathType.bip84,
        account: 1,
        chain: 1,
        index: 2,
      );
      final key = (await wallet.getRootHDNode()).derivePath(path);
      final item = coin.getAddressForPublicKey(
        publicKey: key.publicKey,
        derivePathType: DerivePathType.bip84,
      );
      wallet.used.add(
        coin.addressToScriptHash(address: item.address.toString()),
      );
      await wallet.discoverHdAccounts(
        await wallet.getRootHDNode(),
        canBatch: true,
      );
      await wallet.refreshAccounts();
      expect(wallet.accountSession.accounts.length, 2);
      final second = wallet.accountSession.accounts.last.ref;
      final addresses = await wallet.accountAddresses(second);
      expect(addresses.any((a) => a.derivationPath?.value == path), isTrue);
    },
  );
}
