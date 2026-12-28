import 'dart:typed_data';

import 'package:coinlib_flutter/coinlib_flutter.dart' as coinlib;
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/input.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/address.dart';
import 'package:stackwallet/utilities/amount/amount.dart';
import 'package:stackwallet/utilities/enums/derive_path_type_enum.dart';
import 'package:stackwallet/wallets/crypto_currency/interfaces/electrumx_currency_interface.dart';
import 'package:stackwallet/wallets/models/tx_data.dart';
import 'package:stackwallet/wallets/wallet/supporting/owned_input_signatures.dart';
import 'package:stackwallet/wallets/wallet/wallet_mixin_interfaces/hd_accounts.dart';
import 'package:stackwallet/wallets/wallet/wallet_mixin_interfaces/rbf_interface.dart';

import '../support/isar_test_utils.dart';
import 'hd_accounts_test.dart' as shared;

/// A synthetic wallet with no node or RPC configured. The sole history is
/// the branch script supplied by the independent fixture.
mixin TestDerivative<T extends ElectrumXCurrencyInterface> on HDAccounts<T> {
  @override
  String get walletId => 'synthetic';

  @override
  Future<int> get chainHeight async => 500;

  @override
  Future<coinlib.HDPrivateKey> getRootHDNode() async =>
      coinlib.HDPrivateKey.fromSeed(
        Uint8List.fromList(List.generate(32, (i) => i)),
      );

  final used = <String>{};
  @override
  Future<int> fetchTxCount({required String addressScriptHash}) async =>
      used.contains(addressScriptHash) ? 1 : 0;
}

void verifyDerivative(
  TestDerivative Function() create,
  Map<DerivePathType, String> scripts,
) {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await initializeTestIsar();
    await coinlib.loadCoinlib();
  });
  late TestDerivative wallet;
  setUp(() async {
    wallet = create()..mainDB = MainDB.instance;
    await shared.setupDb(wallet);
    await wallet.checkSaveInitialReceivingAddress();
    await wallet.refreshAccounts();
  });

  test('discovers account 1 from independent script hashes', () async {
    expect(wallet, isNot(isA<RbfInterface>()));
    final coin = wallet.cryptoCurrency;
    expect(scripts.keys.toSet(), coin.supportedDerivationPathTypes.toSet());
    wallet.used.addAll(scripts.values);
    await wallet.discoverHdAccounts(
      await wallet.getRootHDNode(),
      canBatch: false,
    );
    await wallet.refreshAccounts();
    expect(wallet.accountSession.accounts.length, 2);
    final second = wallet.accountSession.accounts.last.ref;
    final addresses = await wallet.accountAddresses(second);
    for (final entry in scripts.entries) {
      expect(
        addresses
            .where((a) => a.type == entry.key.getAddressType())
            .any(
              (a) => coin.addressToScriptHash(address: a.value) == entry.value,
            ),
        isTrue,
      );
    }
  });

  test(
    'keeps labels, address cursors, change and public export on recovery',
    () async {
      final first = wallet.accountSession.accounts.single.ref;
      final primary = (await wallet.getCurrentReceivingAddress())!;
      final second = await wallet.createAccount('Savings');
      wallet.accountSession.select(second);
      await wallet.generateNewReceivingAddress();
      await wallet.generateNewChangeAddress();
      final external = (await wallet.getCurrentReceivingAddress())!;
      final change = (await wallet.getCurrentChangeAddress())!;
      expect(primary.value == external.value, isFalse);
      final keys = await wallet.getXPubs();
      expect(keys.xpubs.every((k) => k.path.endsWith("/1'")), isTrue);
      final db = MainDB.instance.isar;
      await db.writeTxn(() => db.addresses.clear());
      final restored = create()..mainDB = MainDB.instance;
      await restored.refreshAccounts();
      restored.accountSession.select(second);
      expect(restored.accountSession.selected!.label, 'Savings');
      expect(
        (await restored.getCurrentReceivingAddress())!.value == external.value,
        isTrue,
      );
      expect(
        (await restored.getCurrentChangeAddress())!.value == change.value,
        isTrue,
      );
      restored.accountSession.select(first);
      expect(
        (await restored.getCurrentReceivingAddress())!.value == primary.value,
        isTrue,
      );
    },
  );

  test(
    'only signs the funded account and keeps its change within that account',
    () async {
      final first = wallet.accountSession.accounts.single.ref;
      final target = (await wallet.getCurrentReceivingAddress())!;
      final second = await wallet.createAccount('Source');
      wallet.accountSession.select(second);
      final address = (await wallet.getCurrentReceivingAddress())!;
      final change = (await wallet.getCurrentChangeAddress())!;
      final utxo = shared.funding(address, 'ab' * 32, 100000000);
      await MainDB.instance.putUTXOs([utxo]);
      await wallet.updateBalance();
      final digits = wallet.cryptoCurrency.fractionDigits;
      TxData payment(int amount) => TxData(
        accountSource: wallet.accountSession.source,
        feeRateAmount: BigInt.from(10000),
        recipients: [
          TxRecipient(
            address: target.value,
            addressType: target.type,
            isChange: false,
            amount: Amount(
              rawValue: BigInt.from(amount),
              fractionDigits: digits,
            ),
          ),
        ],
      );
      final tx = await wallet.prepareSend(txData: payment(5000000));
      expect(tx.usedUTXOs!.single.id == utxo.txid, isTrue);
      expect(
        tx.recipients!.singleWhere((r) => r.isChange).address == change.value,
        isTrue,
      );
      final temp = tx.tempTx!;
      final size = verifyOwnedInputSignatures(
        txid: temp.txid,
        rawTxHex: tx.raw!,
        inputs: temp.inputs,
        outputs: temp.outputs,
        network: wallet.cryptoCurrency.networkParams,
      );
      expect(size.vSize, greaterThan(0));
      final sweep = await wallet.prepareSend(txData: payment(utxo.value));
      expect(
        sweep.recipients!.single.amount.raw + sweep.fee!.raw,
        BigInt.from(utxo.value),
      );
      wallet.accountSession.select(first);
      expect(await wallet.feeCandidates(), isEmpty);
      expect(
        wallet.accountSession.selected!.balance.spendable.raw,
        BigInt.zero,
      );
      await expectLater(
        wallet.prepareSend(txData: payment(5000000)),
        throwsA(isA<Exception>()),
      );
      await expectLater(
        wallet.prepareSend(
          txData: payment(5000000).copyWith(utxos: {StandardInput(utxo)}),
        ),
        throwsStateError,
      );
      await expectLater(wallet.confirmSend(txData: tx), throwsStateError);
    },
  );
}
