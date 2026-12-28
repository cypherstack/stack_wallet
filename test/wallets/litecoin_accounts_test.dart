import 'dart:io';
import 'dart:typed_data';

import 'package:coinlib_flutter/coinlib_flutter.dart' as coinlib;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/db/drift/database.dart';
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/electrumx_rpc/electrumx_client.dart';
import 'package:stackwallet/models/input.dart';
import 'package:stackwallet/models/isar/ordinal.dart';
import 'package:stackwallet/models/paymint/fee_object_model.dart';
import 'package:stackwallet/utilities/stack_file_system.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/address.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/utxo.dart';
import 'package:stackwallet/utilities/enums/derive_path_type_enum.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/models/tx_data.dart';
import 'package:stackwallet/wallets/wallet/impl/litecoin_wallet.dart';

import '../support/isar_test_utils.dart';
import 'hd_accounts_test.dart' as shared;

class _OfflineClient extends Fake implements ElectrumXClient {
  final stopped = Exception('Stopped before broadcast');
  int calls = 0;

  @override
  Future<String> broadcastTransaction({
    required String rawTx,
    String? requestID,
  }) async {
    calls++;
    throw stopped;
  }
}

class TestLitecoin extends LitecoinWallet<Litecoin> {
  TestLitecoin() : super(CryptoCurrencyNetwork.main) {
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
  Future<FeeObject> get fees async => FeeObject(
    numberOfBlocksFast: 1,
    numberOfBlocksAverage: 2,
    numberOfBlocksSlow: 3,
    fast: BigInt.from(20000),
    medium: BigInt.from(10000),
    slow: BigInt.from(5000),
  );
  final used = <String>{};
  @override
  Future<int> fetchTxCount({required String addressScriptHash}) async =>
      used.contains(addressScriptHash) ? 1 : 0;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await initializeTestIsar();
    await coinlib.loadCoinlib();
  });
  late TestLitecoin wallet;
  setUp(() async {
    wallet = TestLitecoin();
    await shared.setupDb(wallet);
    await wallet.checkSaveInitialReceivingAddress();
    await wallet.refreshAccounts();
  });

  test(
    'Litecoin BIP44, 49 and 84 script vectors',
    () => shared.verifyVectors(wallet, 'test/support/litecoin_hd_vectors.json'),
  );

  const fixture = String.fromEnvironment('LITECOIN_HD_REGTEST');
  test(
    'Litecoin Core accepts an account 1 payment and send-all',
    () => shared.verifyRegtest(wallet, fixture),
    skip: fixture.isEmpty,
  );

  test(
    'Litecoin projects both accounts from one payment and one fee',
    () => shared.verifyTransfer(wallet),
  );

  test(
    'Litecoin restores transparent accounts, labels and branch cursors',
    () async {
      final old = (await wallet.getCurrentReceivingAddress())!;
      final first = wallet.accountSession.accounts.single.ref;
      final ref = await wallet.createAccount('Savings');
      wallet.accountSession.select(ref);
      await wallet.generateNewReceivingAddress();
      await wallet.generateNewChangeAddress();
      final address = (await wallet.getCurrentReceivingAddress())!;
      expect(address.derivationPath!.value, "m/84'/2'/1'/0/1");
      final keys = await wallet.getXPubs();
      expect(keys.xpubs.every((e) => e.path.endsWith("/1'")), isTrue);
      final db = MainDB.instance.isar;
      await db.writeTxn(() => db.addresses.clear());
      final restored = TestLitecoin();
      await restored.refreshAccounts();
      restored.accountSession.select(ref);
      expect(restored.accountSession.selected!.label, 'Savings');
      expect(
        (await restored.getCurrentReceivingAddress())!.value == address.value,
        isTrue,
      );
      expect(
        (await restored.getCurrentChangeAddress())!.derivationPath!.value,
        "m/84'/2'/1'/1/1",
      );
      restored.accountSession.select(first);
      expect(
        (await restored.getCurrentReceivingAddress())!.value == old.value,
        isTrue,
      );
    },
  );

  test(
    'linear discovery includes a sibling legacy script and stops at the gap',
    () async {
      final item = await wallet.deriveWalletAddress(
        account: 1,
        chain: 0,
        index: 2,
        derivePathType: DerivePathType.bip49,
      );
      wallet.used.add(
        wallet.cryptoCurrency.addressToScriptHash(address: item.value),
      );
      await wallet.discoverHdAccounts(
        await wallet.getRootHDNode(),
        canBatch: false,
      );
      await wallet.refreshAccounts();
      expect(wallet.accountSession.accounts.length, 2);
      final ref = wallet.accountSession.accounts.last.ref;
      expect(
        (await wallet.accountAddresses(ref)).any((a) => a.value == item.value),
        isTrue,
      );
    },
  );

  test(
    'rechecks frozen and spent MWEB outputs in the wallet database',
    () async {
      final directory = await Directory.systemTemp.createTemp('hd-mweb-test-');
      StackFileSystem.setDesktopOverrideDir(directory.path);
      addTearDown(() => directory.delete(recursive: true));
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (_) async => directory.path);
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final db = Drift.get(wallet.walletId);
      addTearDown(db.close);
      const row = MwebUtxo(
        outputId: 'out',
        address: 'synthetic',
        value: 1000000,
        height: 2,
        blockTime: 1,
        blocked: false,
        used: false,
      );
      final source = wallet.accountSession.source;
      Future<void> check() => wallet.checkHdInputs([MwebInput(row)], source);
      await db.into(db.mwebUtxos).insert(row);
      await expectLater(check(), throwsStateError);
      await wallet.info.updateOtherData(
        newEntries: {WalletInfoKeys.mwebEnabled: true},
        isar: MainDB.instance.isar,
      );
      await check();
      for (final changed in [
        row.copyWith(blocked: true),
        row.copyWith(used: true),
        row.copyWith(value: row.value + 1),
        row.copyWith(address: 'other'),
      ]) {
        await db.update(db.mwebUtxos).replace(changed);
        await expectLater(check(), throwsStateError);
      }
      await db.delete(db.mwebUtxos).go();
      await expectLater(check(), throwsStateError);
    },
  );

  test('allows only an explicitly approved locked inscription', () async {
    final receiving = (await wallet.getCurrentReceivingAddress())!;
    final ref = await wallet.createAccount('Owner');
    wallet.accountSession.select(ref);
    final address = (await wallet.getCurrentReceivingAddress())!;
    final coin = shared
        .funding(address, 'af' * 32, 1000000)
        .copyWith(isBlocked: true, blockedReason: 'Ordinal')
        .withInscriptionCheck(['test']);
    final db = MainDB.instance.isar;
    await MainDB.instance.putUTXOs([coin]);
    Future<TxData> prepare() => wallet.prepareOrdinalSend(
      ordinalUtxo: coin,
      recipientAddress: receiving.value,
    );
    await expectLater(prepare(), throwsStateError);
    await db.writeTxn(
      () => db.ordinals.put(
        Ordinal(
          walletId: wallet.walletId,
          inscriptionId: 'test',
          inscriptionNumber: 1,
          content: '',
          utxoTXID: coin.txid,
          utxoVOUT: coin.vout,
        ),
      ),
    );
    final draft = await prepare();
    expect(draft.usedUTXOs!.single.id == coin.txid, isTrue);
    await expectLater(
      wallet.checkHdInputs([
        StandardInput(coin.copyWith(isBlocked: false)),
      ], draft.accountSource),
      throwsStateError,
    );
    await expectLater(
      wallet.checkHdInputs(draft.usedUTXOs!, draft.accountSource),
      throwsStateError,
    );
    final client = _OfflineClient();
    wallet.electrumXClient = client;
    await MainDB.instance.putUTXO(coin.copyWith(blockedReason: 'Keep frozen'));
    await expectLater(wallet.confirmSend(txData: draft), throwsStateError);
    expect(client.calls, 0);
    await MainDB.instance.putUTXO(coin);
    await expectLater(
      wallet.confirmSend(txData: draft),
      throwsA(same(client.stopped)),
    );
    expect(client.calls, 1);
  });

  test(
    'MWEB and ordinal operations reject a foreign source before any RPC',
    () async {
      final primary = (await wallet.getCurrentReceivingAddress())!;
      final ref = await wallet.createAccount('Savings');
      wallet.accountSession.select(ref);
      final tx = TxData(accountSource: wallet.accountSession.source);
      await expectLater(wallet.prepareSendMweb(txData: tx), throwsStateError);
      await expectLater(wallet.anonymizeAllMweb(), throwsStateError);
      final coin = shared
          .funding(primary, 'ordinal', 10000)
          .withInscriptionCheck(['test']);
      await MainDB.instance.putUTXOs([coin]);
      await expectLater(
        wallet.prepareOrdinalSend(
          ordinalUtxo: coin,
          recipientAddress: primary.value,
        ),
        throwsStateError,
      );
      expect(await wallet.automaticInputCandidates(), isEmpty);
    },
  );
}
