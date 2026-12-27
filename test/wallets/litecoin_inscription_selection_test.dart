import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:coinlib_flutter/coinlib_flutter.dart' as coinlib;
import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/electrumx_rpc/cached_electrumx_client.dart';
import 'package:stackwallet/models/input.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/address.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/transaction.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/utxo.dart';
import 'package:stackwallet/models/isar/ordinal.dart';
import 'package:stackwallet/utilities/amount/amount.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/models/tx_data.dart';
import 'package:stackwallet/wallets/wallet/impl/litecoin_wallet.dart';

import '../support/isar_test_utils.dart';

class _Transactions extends Fake implements CachedElectrumXClient {
  @override
  Future<Map<String, dynamic>> getTransaction({
    required String txHash,
    required CryptoCurrency cryptoCurrency,
    bool verbose = true,
  }) async => {
    'txid': txHash,
    'blockhash': 'block',
    'blocktime': 1,
    'vout': [
      {'n': 0},
    ],
  };
}

class _Wallet extends LitecoinWallet<Litecoin> {
  _Wallet(this.ordServerBaseUrl, [this.walletId = 'ltc'])
    : super(CryptoCurrencyNetwork.main) {
    mainDB = MainDB.instance;
  }

  @override
  final String ordServerBaseUrl;

  @override
  final String walletId;

  @override
  Future<int> get chainHeight async => 100;

  Future<TxData> payment(int amount, {bool sendAll = false}) => coinSelection(
    txData: TxData(
      feeRateAmount: BigInt.from(1000),
      recipients: [
        TxRecipient(
          address: _recipient,
          amount: Amount(rawValue: BigInt.from(amount), fractionDigits: 8),
          isChange: false,
          addressType: AddressType.p2wpkh,
        ),
      ],
    ),
    coinControl: false,
    isSendAll: sendAll,
    isSendAllCoinControlUtxos: false,
  );

  @override
  Future<Address?> getCurrentChangeAddress() async => _ChangeAddress();

  @override
  Future<void> checkChangeAddressForTransactions() async {}

  @override
  Future<List<BaseInput>> addSigningKeys(List<BaseInput> inputs) async =>
      inputs;

  @override
  coinlib.Input standardInputToCoinlibInput(
    StandardInput input, {
    int sequence = 0xffffffff,
  }) => _Input(coinlib.OutPoint.fromHex(input.utxo.txid, input.utxo.vout));

  @override
  Future<TxData> buildTransaction({
    required TxData txData,
    required List<BaseInput> inputsWithKeys,
  }) async => txData.copyWith(vSize: 250);
}

const _recipient = 'ltc1qg42tkwuuxefutzxezdkdel39gfstuap288mfea';

class _ChangeAddress extends Fake implements Address {
  @override
  String get value => _recipient;
}

class _Input extends Fake implements coinlib.Input {
  _Input(this.prevOut);
  @override
  final coinlib.OutPoint prevOut;
  @override
  int get signedSize => 148;
}

void main() {
  setUpAll(initializeTestIsar);

  test(
    'partial refresh keeps inscriptions and only verified inputs are selected',
    () async {
      final dir = await Directory.systemTemp.createTemp();
      var db = await Isar.open([
        UTXOSchema,
        OrdinalSchema,
      ], directory: dir.path);
      addTearDown(() async {
        await db.close();
        await dir.delete(recursive: true);
      });
      await MainDB.instance.initMainDB(mock: db);

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      var recovered = false;
      var offline = false;
      var modernMetadata = false;
      var status = '';
      var sameChain = true;
      var offlineRequests = 0;
      server.listen((req) async {
        final response = req.response;
        if (offline) {
          offlineRequests++;
          response.statusCode = 502;
          await response.close();
          return;
        }
        switch (req.uri.path) {
          case '/output/funded:0':
            response.write(
              jsonEncode({
                'transaction': 'funded',
                'indexed': true,
                'inscriptions': <String>[],
              }),
            );
          case '/output/funded:1':
          case '/output/funded:5':
            if (recovered) {
              response.write(
                jsonEncode({
                  'transaction': 'funded',
                  'indexed': true,
                  'inscriptions': <String>[],
                }),
              );
            } else {
              response.statusCode = 502;
            }
          case '/output/funded:2':
            response.write(
              jsonEncode({
                'transaction': 'funded',
                'inscriptions': ['inscribed'],
              }),
            );
          case '/output/older:3':
            response.write(
              jsonEncode({'transaction': 'older', 'inscriptions': <String>[]}),
            );
          case '/output/funded:7':
            response.write(
              jsonEncode({
                'outpoint': 'funded:7',
                'inscriptions': ['metadata-missing'],
              }),
            );
          case '/inscription/inscribed':
            response.write(
              jsonEncode({
                if (modernMetadata) ...{
                  'id': 'inscribed',
                  'number': 2,
                } else ...{
                  'inscription_id': 'inscribed',
                  'inscription_number': 2,
                },
                'satpoint': 'funded:2:0',
              }),
            );
          case '/status':
            response.write(status);
          case '/blockheight':
            response.write('10');
          case '/blockhash/10':
            response.write(sameChain ? 'block' : 'other fork');
          case '/blockhash/9':
            response.write(recovered ? 'block' : 'other fork');
          case '/output/funded:4':
            response.write(
              jsonEncode({'indexed': true, 'inscriptions': <String>[]}),
            );
          case '/output/funded:6':
            response.write(
              jsonEncode({
                'outpoint': 'funded:6',
                'confirmations': 0,
                'indexed': true,
                'inscriptions': <String>[],
              }),
            );
          default:
            response.statusCode = 404;
        }
        await response.close();
      });
      final wallet = _Wallet('http://127.0.0.1:${server.port}');
      await db.writeTxn(() async {
        await db.utxos.putAll([
          for (var vout = 0; vout < 8; vout++)
            UTXO(
              walletId: wallet.walletId,
              txid: vout == 3 ? 'older' : 'funded',
              vout: vout,
              value: 100000,
              name: '',
              isBlocked: false,
              blockedReason: null,
              isCoinbase: false,
              blockHash: 'block',
              blockHeight: vout == 3 ? 9 : 10,
              blockTime: 1,
              otherData: vout == 0 ? '{"keep":1}' : null,
            ),
        ]);
        await db.ordinals.putAll([
          for (final vout in [1, 2, 9])
            Ordinal(
              walletId: wallet.walletId,
              inscriptionId: vout == 2 ? 'inscribed' : 'known-$vout',
              inscriptionNumber: vout,
              content: 'saved',
              utxoTXID: 'funded',
              utxoVOUT: vout,
            ),
        ]);
      });
      // Some ord versions still report indexed outputs with an empty list
      // when inscription indexing is disabled.
      recovered = true;
      for (final unverified in [
        '{"inscription_index":false,"unrecoverably_reorged":false}',
        '{"inscriptions":42,"unrecoverably_reorged":false}',
        '{"inscription_index":true,"unrecoverably_reorged":true}',
        'OK',
      ]) {
        status = unverified;
        expect(
          await wallet.automaticInputCandidates(),
          isEmpty,
          reason: status,
        );
      }
      recovered = false;
      status = '{"inscription_index":true,"unrecoverably_reorged":false}';
      sameChain = false;
      expect(await wallet.automaticInputCandidates(), isEmpty);
      sameChain = true;
      wallet.electrumXCachedClient = _Transactions();
      final parsed = await wallet.parseUTXO(
        jsonUTXO: {
          'tx_hash': 'funded',
          'tx_pos': 0,
          'height': 10,
          'value': 100000,
        },
      );
      expect(parsed.checkedInscriptionIds, isEmpty);
      final all = await MainDB.instance.getUTXOs(wallet.walletId).findAll();
      await MainDB.instance.updateUTXOs(wallet.walletId, [
        for (final u in all) u.vout == 0 ? parsed : u,
      ]);
      final merged = (await db.utxos.getByTxidWalletIdVout(
        'funded',
        wallet.walletId,
        0,
      ))!;
      expect(jsonDecode(merged.otherData!)['keep'], 1);
      expect(merged.checkedInscriptionIds, isEmpty);

      await wallet.refreshInscriptions();
      expect(
        (await db.ordinals.where().findAll()).map((o) => o.utxoVOUT),
        unorderedEquals([1, 2]),
      );
      expect((await wallet.automaticInputCandidates()).map((u) => u.vout), [0]);

      // The one verified input cannot fund this ordinary payment on its own.
      await expectLater(
        wallet.payment(110000),
        throwsA(
          isA<Exception>().having(
            (e) => e.toString(),
            'reason',
            allOf(
              contains('waiting for an inscription check'),
              contains('coin control'),
            ),
          ),
        ),
      );

      await expectLater(
        wallet.payment(1000000000),
        throwsA(
          isA<Exception>().having(
            (e) => e.toString(),
            'reason',
            contains('Insufficient balance'),
          ),
        ),
      );

      // Refreshing another wallet tracking the same output keeps both records.
      final other = _Wallet(wallet.ordServerBaseUrl, 'watch-only');
      final sharedOutput = (await db.utxos.where().findAll()).firstWhere(
        (u) => u.vout == 2,
      );
      await db.writeTxn(
        () => db.utxos.put(
          sharedOutput.copyWith(
            id: Isar.autoIncrement,
            walletId: other.walletId,
          ),
        ),
      );
      modernMetadata = true;
      await other.refreshInscriptions();
      await other.refreshInscriptions();
      expect(
        (await db.ordinals.filter().inscriptionIdEqualTo('inscribed').findAll())
            .map((o) => o.walletId),
        unorderedEquals([wallet.walletId, other.walletId]),
      );

      // Even a later empty reply must not clear a known unspent inscription.
      recovered = true;
      await wallet.refreshInscriptions();
      expect(
        (await wallet.automaticInputCandidates()).map((u) => u.vout),
        unorderedEquals([0, 3, 5]),
      );
      offline = true;
      await db.close();
      db = await Isar.open([UTXOSchema, OrdinalSchema], directory: dir.path);
      await MainDB.instance.initMainDB(mock: db);
      final restarted = _Wallet(wallet.ordServerBaseUrl);
      expect(
        (await restarted.automaticInputCandidates()).map((u) => u.vout),
        unorderedEquals([0, 3, 5]),
      );
      // The first unchecked output and the index status both received 502.
      expect(offlineRequests, 2);
      expect(
        (await restarted.automaticInputCandidates()).map((u) => u.vout),
        unorderedEquals([0, 3, 5]),
      );
      expect(offlineRequests, 2);
      final restored = await MainDB.instance
          .getUTXOs(wallet.walletId)
          .findAll();
      final parsedPositive = restored.singleWhere((u) => u.vout == 7);
      expect(parsedPositive.checkedInscriptionIds, ['metadata-missing']);
      final checked = restored.singleWhere((u) => u.vout == 5);
      expect(checked.copyWith(vout: 99).checkedInscriptionIds, isNull);
      expect(
        checked.copyWith(walletId: 'another wallet').checkedInscriptionIds,
        isNull,
      );
      expect(checked.copyWith(blockHeight: 11).checkedInscriptionIds, isNull);

      // A normal sync can change a block at the same height or lose the
      // confirmation entirely. Neither output is then usable offline.
      await MainDB.instance.updateUTXOs(wallet.walletId, [
        for (final u in restored)
          if (u.vout == 5)
            u.copyWith(blockHash: 'different block')
          else if (u.vout == 3)
            u.copyWith(replaceBlock: true)
          else
            u,
      ]);
      expect((await restarted.automaticInputCandidates()).map((u) => u.vout), [
        0,
      ]);
      final unconfirmed = (await db.utxos.getByTxidWalletIdVout(
        'older',
        wallet.walletId,
        3,
      ))!;
      expect(unconfirmed.blockHeight, isNull);
      expect(unconfirmed.blockHash, isNull);
      expect(unconfirmed.checkedInscriptionIds, isNull);
    },
  );
  test(
    'automatic payments explain why an unfrozen Ordinal is withheld',
    () async {
      final dir = await Directory.systemTemp.createTemp();
      final db = await Isar.open([
        UTXOSchema,
        OrdinalSchema,
      ], directory: dir.path);
      addTearDown(() async {
        await db.close();
        await dir.delete(recursive: true);
      });
      await MainDB.instance.initMainDB(mock: db);
      final wallet = _Wallet('http://127.0.0.1:0');
      final coin = UTXO(
        walletId: wallet.walletId,
        txid: 'funded',
        vout: 0,
        value: 100000,
        name: '',
        isBlocked: false,
        blockedReason: null,
        isCoinbase: false,
        blockHash: 'block',
        blockHeight: 10,
        blockTime: 1,
      );
      final frozen = coin.copyWith(isBlocked: true, blockedReason: 'Ordinal');
      await MainDB.instance.putUTXO(frozen);
      final insufficient = throwsA(
        isA<Exception>().having(
          (e) => e.toString(),
          'reason',
          'Exception: Insufficient balance',
        ),
      );
      await expectLater(wallet.payment(50000), insufficient);

      await MainDB.instance.putUTXO(frozen.copyWith(isBlocked: false));
      expect(await wallet.automaticInputCandidates(), isEmpty);
      final protected = throwsA(
        isA<Exception>().having(
          (e) => e.toString(),
          'reason',
          allOf(contains('after you unfreeze'), contains('coin control')),
        ),
      );
      await expectLater(wallet.payment(50000), protected);
      await expectLater(wallet.payment(coin.value, sendAll: true), protected);
      await expectLater(wallet.payment(coin.value + 1), insufficient);

      final clean = coin.copyWith(vout: 1).withInscriptionCheck([]);
      await MainDB.instance.putUTXO(clean);
      // The clean coin covers the amount, but a fee would need the Ordinal.
      await expectLater(wallet.payment(clean.value), protected);
    },
  );

  group('automatic sends with a cached inscription check', () {
    late Isar db;
    late _Wallet wallet;
    late UTXO checked;
    late UTXO unchecked;
    late List<String> requests;
    late bool offline;
    final waitingForCheck = throwsA(
      isA<Exception>().having(
        (e) => e.toString(),
        'reason',
        contains('waiting for an inscription check'),
      ),
    );

    setUp(() async {
      final dir = await Directory.systemTemp.createTemp();
      db = await Isar.open([
        UTXOSchema,
        OrdinalSchema,
        AddressSchema,
        TransactionSchema,
      ], directory: dir.path);
      addTearDown(() async {
        await db.close();
        await dir.delete(recursive: true);
      });
      await MainDB.instance.initMainDB(mock: db);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      wallet = _Wallet('http://127.0.0.1:${server.port}');
      final coin = UTXO(
        walletId: wallet.walletId,
        txid: 'a' * 64,
        vout: 0,
        value: 100000,
        name: '',
        isBlocked: false,
        blockedReason: null,
        isCoinbase: false,
        blockHash: 'block',
        blockHeight: 10,
        blockTime: 1,
      );
      checked = coin.withInscriptionCheck([]);
      unchecked = coin.copyWith(vout: 1);
      await db.writeTxn(() => db.utxos.putAll([checked, unchecked]));
      requests = [];
      offline = true;
      server.listen((req) async {
        requests.add(req.uri.path);
        final res = req.response;
        if (offline) {
          res.statusCode = 503;
        } else if (req.uri.path == '/output/${unchecked.txid}:1') {
          res.write(
            jsonEncode({
              'outpoint': '${unchecked.txid}:1',
              'indexed': true,
              'inscriptions': <String>[],
            }),
          );
        } else if (req.uri.path == '/blockhash/10') {
          res.write('block');
        } else if (req.uri.path == '/status') {
          res.write('{"inscription_index":true,"unrecoverably_reorged":false}');
        } else {
          res.statusCode = 404;
        }
        await res.close();
      });
    });

    test('prepares a funded payment without contacting ord', () async {
      final tx = await wallet.payment(50000);
      expect(tx.usedUTXOs!.cast<StandardInput>().map((i) => i.utxo), [checked]);
      expect(tx.fee!.raw, BigInt.from(250));
      expect(requests, isEmpty);
    });

    test(
      'withholds the unchecked input when the fee needs it offline',
      () async {
        await expectLater(wallet.payment(checked.value - 1), waitingForCheck);
        expect(requests, ['/output/${unchecked.txid}:1', '/status']);
        expect(
          (await db.utxos.get(unchecked.id))!.checkedInscriptionIds,
          isNull,
        );
      },
    );

    test(
      'withholds a previously verified input after its block changes',
      () async {
        await db.writeTxn(
          () => db.utxos.put(checked.copyWith(blockHash: 'fork')),
        );
        await expectLater(wallet.payment(50000), waitingForCheck);
        expect(requests, contains('/status'));
      },
    );

    test(
      'verifies an additional input when the measured fee needs it',
      () async {
        offline = false;
        // This covers coinlib's estimate but falls short of the built size.
        final tx = await wallet.payment(checked.value - 225);
        expect(
          tx.usedUTXOs!.cast<StandardInput>().map((i) => i.utxo),
          unorderedEquals([checked, unchecked]),
        );
        expect(tx.fee!.raw, BigInt.from(250));
        expect(requests, [
          '/output/${unchecked.txid}:1',
          '/blockhash/10',
          '/status',
        ]);
      },
    );
  });

  test('a coin frozen during its lookup stays out of the payment', () async {
    final dir = await Directory.systemTemp.createTemp();
    final db = await Isar.open([
      UTXOSchema,
      OrdinalSchema,
    ], directory: dir.path);
    addTearDown(() async {
      await db.close();
      await dir.delete(recursive: true);
    });
    await MainDB.instance.initMainDB(mock: db);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final started = Completer<void>();
    final resume = Completer<void>();
    server.listen((req) async {
      switch (req.uri.path) {
        case '/output/funded:0':
          started.complete();
          await resume.future;
          req.response.write(
            '{"outpoint":"funded:0","indexed":true,"inscriptions":[]}',
          );
        case '/blockhash/10':
          req.response.write('block');
        case '/status':
          req.response.write(
            '{"inscription_index":true,"unrecoverably_reorged":false}',
          );
        default:
          req.response.statusCode = 404;
      }
      await req.response.close();
    });
    final wallet = _Wallet('http://127.0.0.1:${server.port}');
    final coin = UTXO(
      walletId: wallet.walletId,
      txid: 'funded',
      vout: 0,
      value: 100000,
      name: '',
      isBlocked: false,
      blockedReason: null,
      isCoinbase: false,
      blockHash: 'block',
      blockHeight: 10,
      blockTime: 1,
    );
    await MainDB.instance.putUTXO(coin);
    final selection = wallet.automaticInputCandidates();
    await started.future;
    await MainDB.instance.putUTXO(coin.copyWith(isBlocked: true, name: 'Keep'));
    resume.complete();
    expect(await selection, isEmpty);
    final stored = (await db.utxos.get(coin.id))!;
    expect(stored.isBlocked, isTrue);
    expect(stored.name, 'Keep');
    expect(stored.checkedInscriptionIds, isEmpty);
  });
}
