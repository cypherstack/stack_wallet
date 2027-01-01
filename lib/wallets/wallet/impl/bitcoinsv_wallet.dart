import 'package:coinlib_flutter/coinlib_flutter.dart' as coinlib;
import 'package:isar_community/isar.dart';

import '../../../models/isar/models/blockchain_data/address.dart';
import '../../../models/isar/models/blockchain_data/transaction.dart';
import '../../../models/isar/models/blockchain_data/utxo.dart';
import '../../../models/isar/models/blockchain_data/v2/input_v2.dart';
import '../../../models/isar/models/blockchain_data/v2/output_v2.dart';
import '../../../models/isar/models/blockchain_data/v2/transaction_v2.dart';
import '../../../utilities/amount/amount.dart';
import '../../../utilities/logger.dart';
import '../../crypto_currency/crypto_currency.dart';
import '../../crypto_currency/interfaces/electrumx_currency_interface.dart';
import '../intermediate/bip39_hd_wallet.dart';
import '../wallet_mixin_interfaces/bcash_interface.dart';
import '../wallet_mixin_interfaces/coin_control_interface.dart';
import '../wallet_mixin_interfaces/electrumx_interface.dart';
import '../wallet_mixin_interfaces/extended_keys_interface.dart';

// BCashInterface signs the transactions with SIGHASH_FORKID.
class BitcoinsvWallet<T extends ElectrumXCurrencyInterface>
    extends Bip39HDWallet<T>
    with
        ElectrumXInterface<T>,
        ExtendedKeysInterface<T>,
        BCashInterface<T>,
        CoinControlInterface<T> {
  @override
  int get isarTransactionVersion => 2;

  BitcoinsvWallet(CryptoCurrencyNetwork network)
    : super(Bitcoinsv(network) as T);

  @override
  FilterOperation? get changeAddressFilterOperation =>
      FilterGroup.and(standardChangeAddressFilters);

  @override
  FilterOperation? get receivingAddressFilterOperation =>
      FilterGroup.and(standardReceivingAddressFilters);

  @override
  Future<List<Address>> fetchAddressesForElectrumXScan() async {
    final allAddresses = await mainDB
        .getAddresses(walletId)
        .filter()
        .not()
        .typeEqualTo(AddressType.nonWallet)
        .and()
        .group(
          (q) => q
              .subTypeEqualTo(AddressSubType.receiving)
              .or()
              .subTypeEqualTo(AddressSubType.change),
        )
        .findAll();
    return allAddresses;
  }

  /// Whether the server refused to return a transaction because of its size.
  /// BSV transactions can hold megabytes of data, and one that is too large
  /// must not stop the whole refresh.
  static bool _isTooLarge(Object error) {
    final message = error.toString();
    return message.contains("response too large") ||
        message.contains("limited to transactions under");
  }

  /// The address of this wallet that signed [input], whose parent the server
  /// would not return. A script can end with the public key of anyone, so the
  /// parent must also be in the [history] of the address.
  String? _signerOf(
    Map<String, dynamic> input,
    List<Map<String, dynamic>> history,
  ) {
    try {
      final script = input["scriptSig"]["asm"] as String;
      final address = coinlib.P2PKHAddress.fromPublicKey(
        coinlib.ECPublicKey.fromHex(script.split(" ").last),
        version: cryptoCurrency.networkParams.p2pkhPrefix,
      ).toString();
      return history.any(
            (e) => e["tx_hash"] == input["txid"] && e["address"] == address,
          )
          ? address
          : null;
    } catch (_) {
      return null; // not the script of a P2PKH input
    }
  }

  @override
  Future<void> updateTransactions() async {
    final List<Address> allAddressesOld =
        await fetchAddressesForElectrumXScan();

    final Set<String> receivingAddresses = allAddressesOld
        .where((e) => e.subType == AddressSubType.receiving)
        .map((e) => e.value)
        .toSet();

    final Set<String> changeAddresses = allAddressesOld
        .where((e) => e.subType == AddressSubType.change)
        .map((e) => e.value)
        .toSet();

    final allAddressesSet = {...receivingAddresses, ...changeAddresses};

    final List<Map<String, dynamic>> allTxHashes = await fetchHistory(
      allAddressesSet,
    );

    final List<Map<String, dynamic>> allTransactions = [];

    for (final txHash in allTxHashes) {
      final Map<String, dynamic> tx;
      try {
        tx = await electrumXCachedClient.getTransaction(
          txHash: txHash["tx_hash"] as String,
          verbose: true,
          cryptoCurrency: cryptoCurrency,
        );
      } catch (e, s) {
        if (!_isTooLarge(e)) rethrow;
        Logging.instance.w(
          "Leaving ${txHash["tx_hash"]} out of the history",
          error: e,
          stackTrace: s,
        );
        continue;
      }

      if (allTransactions.indexWhere(
            (e) => e["txid"] == tx["txid"] as String,
          ) ==
          -1) {
        tx["height"] = txHash["height"];
        allTransactions.add(tx);
      }
    }

    final List<TransactionV2> txns = [];

    for (final txData in allTransactions) {
      bool wasSentFromThisWallet = false;
      bool wasReceivedInThisWallet = false;
      BigInt amountReceivedInThisWallet = BigInt.zero;
      BigInt changeAmountReceivedInThisWallet = BigInt.zero;

      final List<InputV2> inputs = [];
      for (final jsonInput in txData["vin"] as List) {
        final map = Map<String, dynamic>.from(jsonInput as Map);

        final List<String> addresses = [];
        String valueStringSats = "0";
        OutpointV2? outpoint;

        final coinbase = map["coinbase"] as String?;

        if (coinbase == null) {
          final txid = map["txid"] as String;
          final vout = map["vout"] as int;

          outpoint = OutpointV2.isarCantDoRequiredInDefaultConstructor(
            txid: txid,
            vout: vout,
          );

          Map<String, dynamic>? inputTx;
          try {
            inputTx = await electrumXCachedClient.getTransaction(
              txHash: txid,
              cryptoCurrency: cryptoCurrency,
            );
          } catch (e, s) {
            if (!_isTooLarge(e)) rethrow;
            // The value stays 0, which makes the fee wrong, mostly negative.
            Logging.instance.w(
              "Could not fetch the parent $txid of an input",
              error: e,
              stackTrace: s,
            );
            final address = _signerOf(map, allTxHashes);
            if (address != null) addresses.add(address);
          }

          if (inputTx != null) {
            try {
              final prevOutJson = Map<String, dynamic>.from(
                (inputTx["vout"] as List).firstWhere((e) => e["n"] == vout)
                    as Map,
              );
              final prevOut = OutputV2.fromElectrumXJson(
                prevOutJson,
                decimalPlaces: cryptoCurrency.fractionDigits,
                walletOwns: false,
                isFullAmountNotSats: true,
              );

              valueStringSats = prevOut.valueStringSats;
              addresses.addAll(prevOut.addresses);
            } catch (e, s) {
              Logging.instance.w(
                "Error getting prevOutJson: $e\nStack trace: $s",
                error: e,
                stackTrace: s,
              );
            }
          }
        }

        InputV2 input = InputV2.isarCantDoRequiredInDefaultConstructor(
          scriptSigHex: map["scriptSig"]?["hex"] as String?,
          scriptSigAsm: map["scriptSig"]?["asm"] as String?,
          sequence: map["sequence"] as int?,
          outpoint: outpoint,
          valueStringSats: valueStringSats,
          addresses: addresses,
          witness: null,
          coinbase: coinbase,
          innerRedeemScriptAsm: null,
          walletOwns: false,
        );

        if (allAddressesSet.intersection(input.addresses.toSet()).isNotEmpty) {
          wasSentFromThisWallet = true;
          input = input.copyWith(walletOwns: true);
        }

        inputs.add(input);
      }

      final List<OutputV2> outputs = [];
      for (final outputJson in txData["vout"] as List) {
        OutputV2 output = OutputV2.fromElectrumXJson(
          Map<String, dynamic>.from(outputJson as Map),
          decimalPlaces: cryptoCurrency.fractionDigits,
          walletOwns: false,
          isFullAmountNotSats: true,
        );

        if (receivingAddresses
            .intersection(output.addresses.toSet())
            .isNotEmpty) {
          wasReceivedInThisWallet = true;
          amountReceivedInThisWallet += output.value;
          output = output.copyWith(walletOwns: true);
        } else if (changeAddresses
            .intersection(output.addresses.toSet())
            .isNotEmpty) {
          wasReceivedInThisWallet = true;
          changeAmountReceivedInThisWallet += output.value;
          output = output.copyWith(walletOwns: true);
        }

        outputs.add(output);
      }

      final totalOut = outputs
          .map((e) => e.value)
          .fold(BigInt.zero, (value, element) => value + element);

      TransactionType type;

      if (wasSentFromThisWallet) {
        type = TransactionType.outgoing;

        if (wasReceivedInThisWallet &&
            changeAmountReceivedInThisWallet + amountReceivedInThisWallet ==
                totalOut) {
          type = TransactionType.sentToSelf;
        }
      } else if (wasReceivedInThisWallet) {
        type = TransactionType.incoming;
      } else {
        Logging.instance.e("Unexpected tx found (ignoring it)");
        Logging.instance.d("Unexpected tx found (ignoring it): $txData");
        continue;
      }

      final tx = TransactionV2(
        walletId: walletId,
        blockHash: txData["blockhash"] as String?,
        hash: txData["hash"] as String,
        txid: txData["txid"] as String,
        height: txData["height"] as int?,
        version: txData["version"] as int,
        timestamp:
            txData["blocktime"] as int? ??
            DateTime.timestamp().millisecondsSinceEpoch ~/ 1000,
        inputs: List.unmodifiable(inputs),
        outputs: List.unmodifiable(outputs),
        type: type,
        subType: TransactionSubType.none,
        otherData: null,
      );

      txns.add(tx);
    }

    await mainDB.updateOrPutTransactionV2s(txns);
  }

  /// A coin from a transaction the server would not return is kept with the
  /// server's values and blocked, as one that could not be verified.
  @override
  Future<UTXO> parseUTXO({required Map<String, dynamic> jsonUTXO}) async {
    final txid = jsonUTXO["tx_hash"] as String;
    final vout = jsonUTXO["tx_pos"] as int;
    final stored = await mainDB.isar.utxos
        .where()
        .txidWalletIdVoutEqualTo(txid, walletId, vout)
        .findFirst();

    // A confirmed coin that could not be verified is not downloaded again at
    // every refresh, as its transaction can be large. One the server refused to
    // return has no block hash, and is tried again.
    if (stored != null &&
        stored.blockedReason == ElectrumXInterface.unverifiedCoinReason &&
        stored.blockHash != null &&
        stored.blockHeight == jsonUTXO["height"] &&
        stored.value == jsonUTXO["value"]) {
      return stored;
    }

    try {
      return await super.parseUTXO(jsonUTXO: jsonUTXO);
    } catch (e, s) {
      if (!_isTooLarge(e)) rethrow;
      Logging.instance.w(
        "Could not fetch the transaction of an unspent output",
        error: e,
        stackTrace: s,
      );
    }

    return UTXO(
      walletId: walletId,
      txid: txid,
      vout: vout,
      value: jsonUTXO["value"] as int,
      name: "",
      isBlocked: true,
      blockedReason: ElectrumXInterface.unverifiedCoinReason,
      isCoinbase: false,
      blockHash: null,
      blockHeight: jsonUTXO["height"] as int?,
      blockTime: null,
      address: stored?.address ?? await _ownerOf(txid, vout),
    );
  }

  /// The address of this wallet that holds output [vout] of [txid].
  Future<String> _ownerOf(String txid, int vout) async {
    final addresses = await fetchAddressesForElectrumXScan();
    final history = await fetchHistory(addresses.map((e) => e.value));
    for (final entry in history.where((e) => e["tx_hash"] == txid)) {
      final address = entry["address"] as String;
      final unspent = await electrumXClient.getUTXOs(
        scripthash: cryptoCurrency.addressToScriptHash(address: address),
      );
      if (unspent.any((e) => e["tx_hash"] == txid && e["tx_pos"] == vout)) {
        return address;
      }
    }
    throw Exception("No address of this wallet holds output $vout of $txid");
  }

  /// 1Sat Ordinals and similar BSV token protocols live in outputs of exactly
  /// one satoshi. Those coins are kept out of automatic coin selection so a
  /// normal send cannot spend a token by accident. They can still be
  /// unblocked and spent by hand through coin control.
  @override
  Future<({String? blockedReason, bool blocked, String? utxoLabel})>
  checkBlockUTXO(
    Map<String, dynamic> jsonUTXO,
    String? scriptPubKeyHex,
    Map<String, dynamic> jsonTX,
    String? utxoOwnerAddress,
  ) async {
    if (jsonUTXO["value"] == 1) {
      return (
        blockedReason: "Possible token output (1 satoshi)",
        blocked: true,
        utxoLabel: null,
      );
    }

    return (blockedReason: null, blocked: false, utxoLabel: null);
  }

  @override
  Amount roughFeeEstimate(
    int inputCount,
    int outputCount,
    BigInt feeRatePerKB,
  ) {
    return Amount(
      rawValue: BigInt.from(
        ((148 * inputCount) + (34 * outputCount) + 10) *
            (feeRatePerKB.toInt() / 1000).ceil(),
      ),
      fractionDigits: info.coin.fractionDigits,
    );
  }

  @override
  int estimateTxFee({required int vSize, required BigInt feeRatePerKB}) {
    return (feeRatePerKB * BigInt.from(vSize) ~/ BigInt.from(1000)).toInt();
  }
}
