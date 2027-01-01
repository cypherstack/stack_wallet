import "dart:async";
import "dart:io";
import "dart:typed_data";

import "package:bip39/bip39.dart" as bip39;
import "package:coinlib_flutter/coinlib_flutter.dart" as coinlib;
import "package:flutter_test/flutter_test.dart";
import "package:isar_community/isar.dart";
import "package:stackwallet/db/isar/main_db.dart";
import "package:stackwallet/electrumx_rpc/cached_electrumx_client.dart";
import "package:stackwallet/electrumx_rpc/electrumx_client.dart";
import "package:stackwallet/models/input.dart";
import "package:stackwallet/models/isar/models/blockchain_data/address.dart";
import "package:stackwallet/models/isar/models/blockchain_data/transaction.dart";
import "package:stackwallet/models/isar/models/blockchain_data/utxo.dart";
import "package:stackwallet/models/isar/models/blockchain_data/v2/transaction_v2.dart";
import "package:stackwallet/utilities/amount/amount.dart";
import "package:stackwallet/utilities/enums/derive_path_type_enum.dart";
import "package:stackwallet/wallets/crypto_currency/crypto_currency.dart";
import "package:stackwallet/wallets/models/tx_data.dart";
import "package:stackwallet/wallets/wallet/impl/bitcoinsv_wallet.dart";
import "package:stackwallet/wallets/wallet/wallet_mixin_interfaces/electrumx_interface.dart";

import "../hive/hive_ce_test_utils.dart";
import "../support/isar_test_utils.dart";

const _mnemonic =
    "abandon abandon abandon abandon abandon abandon "
    "abandon abandon abandon abandon abandon about";

// The first receiving and change addresses of the mnemonic.
const _receiving = "1K6LZdwpKT5XkEZo2T2kW197aMXYbYMc4f";
const _change = "125GFsvYsDtyzGkExfsX8DoHuXu2UsMUEZ";
const _other = "1DhquSu6ky8QQnf88b1d3tRYeUkMLASZg9";

const _signedTransaction =
    "010000000111111111111111111111111111111111111111111111111111111111111111"
    "11010000006a4730440220477b4426245abc031545a2e905858b604f7a4b91c39e788af5"
    "2311ae1f8ba08102205851cf3ad7a26e61cefa3a5add99c9c9baf99e1959e8654a0220af"
    "b5e70de46a412103ded5f2bd986575aa364aafdf80756d8e215752f38a6ab217923a9dc3"
    "14d37c71ffffffff0260ea0000000000001976a9148b5af8994e7dbfa309dfc55e6213ea"
    "774d21d4fe88ac5e9b0000000000001976a9140bc6866eeb46b524a5087f5158aa4312ba"
    "66e40a88ac00000000";

final _bsv = Bitcoinsv(CryptoCurrencyNetwork.main);

coinlib.HDPrivateKey _key(int chain) =>
    coinlib.HDPrivateKey.fromSeed(bip39.mnemonicToSeed(_mnemonic)).derivePath(
      _bsv.constructDerivePath(
        derivePathType: DerivePathType.bip44,
        chain: chain,
        index: 0,
      ),
    );

final _receivingHash = _bsv.addressToScriptHash(address: _receiving);
final _changeHash = _bsv.addressToScriptHash(address: _change);

String _txid(int n) => n.toRadixString(16).padLeft(64, "0");

List<int> _uint(int value, int bytes) => [
  for (var i = 0; i < bytes; i++) value >> (8 * i) & 0xff,
];

/// Serves [transactions], and the hex of those in [raw]. The ids in [failures]
/// throw their error instead.
class _Server extends Fake implements ElectrumXClient {
  final transactions = <String, Map<String, dynamic>>{};
  final raw = <String, String>{};
  final history = <String, List<String>>{};
  final unspent = <String, List<Map<String, dynamic>>>{};
  final failures = <String, Object>{};
  int rawRequests = 0;

  /// Adds a transaction paying [sats] to [_receiving], with [data] bytes in a
  /// second output, and lists its coin. Returns its id.
  String pay(int sats, {int data = 0, int? claimed}) {
    final script = coinlib.Address.fromString(
      _receiving,
      _bsv.networkParams,
    ).program.script.compiled;
    final writer = BytesBuilder()
      ..add([1, 0, 0, 0, 1])
      ..add(Uint8List(36))
      ..add([0, 0xff, 0xff, 0xff, 0xff, 2])
      ..add(_uint(sats, 8))
      ..add([script.length, ...script])
      ..add(_uint(0, 8))
      ..add([0xfe, ..._uint(data, 4)])
      ..add(Uint8List(data))
      ..add([0, 0, 0, 0]);
    final bytes = writer.toBytes();
    final txid = coinlib.bytesToHex(
      Uint8List.fromList(coinlib.sha256DoubleHash(bytes).reversed.toList()),
    );
    raw[txid] = coinlib.bytesToHex(bytes);
    transactions[txid] = _tx(
      txid,
      spends: _txid(99),
      outputs: [
        _output(
          0,
          sats / 100000000,
          _receiving,
          hex: coinlib.bytesToHex(script),
        ),
      ],
    );
    unspent.putIfAbsent(_receivingHash, () => []).add({
      "tx_hash": txid,
      "tx_pos": 0,
      "value": claimed ?? sats,
      "height": 100,
    });
    return txid;
  }

  void refuse(String txid, String refusal) =>
      failures[txid] = Exception("JSON-RPC error $refusal");

  @override
  Future<List<Map<String, dynamic>>> getHistory({
    required String scripthash,
    String? requestID,
  }) async => [
    for (final txid in history[scripthash] ?? <String>[])
      {"tx_hash": txid, "height": 100},
  ];

  @override
  Future<List<Map<String, dynamic>>> getUTXOs({
    required String scripthash,
    String? requestID,
  }) async => [...?unspent[scripthash]];

  @override
  Future<Map<String, dynamic>> getTransaction({
    required String txHash,
    bool verbose = true,
    String? requestID,
  }) async {
    final failure = failures[txHash];
    if (failure != null) throw failure;
    if (verbose) return {...transactions[txHash]!};
    rawRequests++;
    return {"rawtx": raw[txHash]!};
  }
}

class _Wallet extends BitcoinsvWallet<Bitcoinsv> {
  _Wallet(_Server server) : super(CryptoCurrencyNetwork.main) {
    mainDB = MainDB.instance;
    electrumXClient = server;
    electrumXCachedClient = CachedElectrumXClient(electrumXClient: server);
  }

  @override
  String get walletId => "bsv";

  @override
  Future<bool> get serverCanBatch async => false;
}

Map<String, dynamic> _output(
  int n,
  double value,
  String? address, {
  String hex = "00",
}) => {
  "n": n,
  "value": value,
  "scriptPubKey": {
    "hex": hex,
    "asm": hex,
    if (address != null) "addresses": [address],
  },
};

Map<String, dynamic> _tx(
  String txid, {
  required String spends,
  required List<Map<String, dynamic>> outputs,
  String scriptSig = "00",
}) => {
  "txid": txid,
  "hash": txid,
  "version": 1,
  "blockhash": "block",
  "blocktime": 1,
  "confirmations": 1,
  "vin": [
    {
      "txid": spends,
      "vout": 0,
      "sequence": 0xffffffff,
      "scriptSig": {"hex": scriptSig, "asm": scriptSig},
    },
  ],
  "vout": outputs,
};

void main() {
  late Isar db;
  late Directory dir;
  late _Server server;
  late _Wallet wallet;

  setUpAll(() async {
    await initializeTestIsar();
    await coinlib.loadCoinlib();
  });

  setUp(() async {
    await setUpHiveCeTest();
    dir = await Directory.systemTemp.createTemp("bitcoinsv_wallet_test_");
    db = await Isar.open([
      AddressSchema,
      TransactionSchema,
      TransactionV2Schema,
      UTXOSchema,
    ], directory: dir.path);
    await MainDB.instance.initMainDB(mock: db);
    server = _Server();
    wallet = _Wallet(server);
    await db.writeTxn(
      () => db.addresses.putAll([
        for (final (value, subType) in [
          (_receiving, AddressSubType.receiving),
          (_change, AddressSubType.change),
        ])
          Address(
            walletId: wallet.walletId,
            value: value,
            publicKey: const [],
            derivationIndex: 0,
            derivationPath: null,
            type: AddressType.p2pkh,
            subType: subType,
          ),
      ]),
    );
  });

  tearDown(() async {
    await db.close();
    await dir.delete(recursive: true);
    await tearDownHiveCeTest();
  });

  Future<List<TransactionV2>> history() async {
    await wallet.updateTransactions();
    return db.transactionV2s.where().findAll();
  }

  // Server errors for a transaction that is too large to return.
  for (final refusal in [
    "-32600 (invalid request): response too large (over 20,000,000 bytes",
    "1: verbose transaction.get is limited to transactions under 1 MB; "
        "fetch it raw",
  ]) {
    group("when a large transaction gets the error $refusal,", () {
      final parent = _txid(1);
      final txid = _txid(2);

      test("the rest of the history is kept", () async {
        server
          ..history[_receivingHash] = [parent, txid]
          ..refuse(parent, refusal)
          ..transactions[_txid(3)] = _tx(
            _txid(3),
            spends: _txid(4),
            outputs: [_output(0, 2, _other)],
          )
          ..transactions[txid] = _tx(
            txid,
            spends: _txid(3),
            outputs: [_output(0, 1.99999, _receiving)],
          );

        final tx = (await history()).single;
        expect(tx.txid, txid);
        expect(tx.type, TransactionType.incoming);
        expect(tx.getFee(fractionDigits: 8).raw, BigInt.from(1000));
      });

      // The end of the script that spends a coin of _receiving.
      const script =
          "3044[ALL|FORKID] "
          "03ded5f2bd986575aa364aafdf80756d8e215752f38a6ab217923a9dc314d37c71";

      test("a payment from it is still received", () async {
        // Anyone can end a script with the public key of this wallet.
        server
          ..history[_receivingHash] = [txid]
          ..refuse(parent, refusal)
          ..transactions[txid] = _tx(
            txid,
            spends: parent,
            outputs: [_output(0, 1.5, _receiving), _output(1, 3, _other)],
            scriptSig: script,
          );

        final tx = (await history()).single;
        expect(tx.type, TransactionType.incoming);
        expect(
          tx.getAmountReceivedInThisWallet(fractionDigits: 8).raw,
          BigInt.from(150000000),
        );
        expect(tx.inputs.single.outpoint!.txid, parent);
        expect(tx.getFee(fractionDigits: 8).raw, lessThan(BigInt.zero));
      });

      for (final change in [_change, _receiving]) {
        test(
          "a payment from it with change to $change is still sent",
          () async {
            server
              ..history[_receivingHash] = [parent, txid]
              ..refuse(parent, refusal)
              ..transactions[txid] = _tx(
                txid,
                spends: parent,
                outputs: [_output(0, 1.5, _other), _output(1, 3, change)],
                scriptSig: script,
              );

            final tx = (await history()).single;
            expect(tx.type, TransactionType.outgoing);
            expect(tx.inputs.single.walletOwns, isTrue);
            expect(
              tx
                  .getAmountSentFromThisWallet(
                    fractionDigits: 8,
                    subtractFee: true,
                  )
                  .raw,
              BigInt.from(150000000),
            );
          },
        );
      }

      test("its coin is kept but blocked", () async {
        final coin = server.pay(5000);
        server
          ..history[_receivingHash] = [coin, parent]
          ..history[_changeHash] = [parent]
          ..unspent[_changeHash] = [
            {"tx_hash": parent, "tx_pos": 3, "value": 22579, "height": 100},
          ]
          ..refuse(parent, refusal);

        // The second refresh finds the coins stored by the first.
        for (var refresh = 0; refresh < 2; refresh++) {
          await wallet.updateUTXOs();
          final coins = await db.utxos.where().sortByVout().findAll();
          expect(coins.map((e) => (e.txid, e.vout, e.value, e.blockedReason)), [
            (coin, 0, 5000, null),
            (parent, 3, 22579, ElectrumXInterface.unverifiedCoinReason),
          ]);
          expect(coins.map((e) => e.isBlocked), [false, true]);
          expect(coins.last.address, _change);
        }
      });
    });
  }

  test("the value of a coin is read from its transaction", () async {
    server.pay(5000, claimed: 4000);
    await wallet.updateUTXOs();
    final coin = (await db.utxos.where().findAll()).single;
    expect(coin.value, 5000);
    expect(coin.isBlocked, isFalse);
  });

  test("a coin from a transaction over 1 MB is kept but blocked", () async {
    server.pay(5000, data: 1000000);
    await wallet.updateUTXOs();
    final coin = (await db.utxos.where().findAll()).single;
    expect(coin.value, 5000);
    expect(coin.isBlocked, isTrue);
    expect(coin.blockedReason, ElectrumXInterface.unverifiedCoinReason);

    // The user unblocks it. The transaction is not downloaded again.
    await MainDB.instance.putUTXO(coin.copyWith(isBlocked: false));
    await wallet.updateUTXOs();
    expect((await db.utxos.where().findAll()).single.isBlocked, isFalse);
    expect(server.rawRequests, 1);
  });

  for (final error in [
    const SocketException("lost"),
    TimeoutException("too slow"),
    Exception("JSON-RPC error -32600: excessive resource usage"),
  ]) {
    test("$error leaves the stored coins alone", () async {
      final txid = server.pay(5000);
      await wallet.updateUTXOs();
      expect(await db.utxos.count(), 1);

      server
        ..unspent[_receivingHash] = [
          {"tx_hash": _txid(2), "tx_pos": 0, "value": 7000, "height": 101},
        ]
        ..history[_receivingHash] = [_txid(2)]
        ..failures[_txid(2)] = error;
      expect(await wallet.updateUTXOs(), isFalse);
      expect((await db.utxos.where().findFirst())!.txid, txid);
      await expectLater(wallet.updateTransactions(), throwsA(same(error)));

      // The same for the parent of an input.
      server
        ..history[_receivingHash] = [_txid(3)]
        ..transactions[_txid(3)] = _tx(
          _txid(3),
          spends: _txid(2),
          outputs: [_output(0, 1, _receiving)],
        );
      await expectLater(wallet.updateTransactions(), throwsA(same(error)));
    });
  }

  test("long data scripts are not stored in full", () async {
    final txid = _txid(2);
    server
      ..history[_receivingHash] = [txid]
      ..transactions[_txid(1)] = _tx(
        _txid(1),
        spends: _txid(9),
        outputs: [_output(0, 1, _other)],
      )
      ..transactions[txid] = _tx(
        txid,
        spends: _txid(1),
        outputs: [
          _output(0, 0, null, hex: "006a${"ab" * 100000}"),
          _output(1, 0.9999, _receiving, hex: "76a914"),
        ],
        scriptSig: "ab" * 100000,
      );

    final bitcoin = await wallet.electrumXCachedClient.getTransaction(
      txHash: txid,
      cryptoCurrency: Bitcoin(CryptoCurrencyNetwork.main),
    );
    expect(bitcoin["vin"][0]["scriptSig"]["hex"], "ab" * 100000);

    final tx = (await history()).single;
    expect(tx.inputs.single.scriptSigHex!.length, 1000);
    final outputs = tx.outputs;
    expect(outputs.first.scriptPubKeyHex, startsWith("006aabab"));
    expect(outputs.first.scriptPubKeyHex.length, 1000);
    expect(outputs.first.scriptPubKeyAsm!.length, 1000);
    expect(outputs.last.scriptPubKeyHex, "76a914");
  });

  test("signs a transaction with SIGHASH_FORKID", () async {
    final result = await wallet.buildTransaction(
      txData: TxData(
        recipients: [
          TxRecipient(
            address: _other,
            amount: Amount(rawValue: BigInt.from(60000), fractionDigits: 8),
            isChange: false,
            addressType: AddressType.p2pkh,
          ),
          TxRecipient(
            address: _change,
            amount: Amount(rawValue: BigInt.from(39774), fractionDigits: 8),
            isChange: true,
            addressType: AddressType.p2pkh,
          ),
        ],
      ),
      inputsWithKeys: [
        StandardInput(
          UTXO(
            walletId: wallet.walletId,
            txid: "11" * 32,
            vout: 1,
            value: 100000,
            name: "",
            isBlocked: false,
            blockedReason: null,
            isCoinbase: false,
            blockHash: null,
            blockHeight: null,
            blockTime: null,
            address: _receiving,
          ),
          derivePathType: DerivePathType.bip44,
          key: _key(0),
        ),
      ],
    );

    expect(result.raw, _signedTransaction);
  });
}
