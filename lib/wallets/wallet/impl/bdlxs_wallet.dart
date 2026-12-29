import 'package:isar_community/isar.dart';

import '../../../models/isar/models/blockchain_data/address.dart';
import '../../../models/isar/models/blockchain_data/transaction.dart';
import '../../../models/isar/models/blockchain_data/v2/input_v2.dart';
import '../../../models/isar/models/blockchain_data/v2/output_v2.dart';
import '../../../models/isar/models/blockchain_data/v2/transaction_v2.dart';
import '../../../models/paymint/fee_object_model.dart';
import '../../../utilities/amount/amount.dart';
import '../../../utilities/logger.dart';
import '../../crypto_currency/crypto_currency.dart';
import '../intermediate/bip39_hd_wallet.dart';
import '../wallet_mixin_interfaces/coin_control_interface.dart';
import '../wallet_mixin_interfaces/electrumx_interface.dart';
import '../wallet_mixin_interfaces/extended_keys_interface.dart';

class BdlxsWallet extends Bip39HDWallet<Bdlxs>
    with
        ElectrumXInterface<Bdlxs>,
        ExtendedKeysInterface<Bdlxs>,
        CoinControlInterface<Bdlxs> {
  BdlxsWallet(CryptoCurrencyNetwork network) : super(Bdlxs(network));

  @override
  int get isarTransactionVersion => 2;

  @override
  FilterOperation? get changeAddressFilterOperation =>
      FilterGroup.and(standardChangeAddressFilters);

  @override
  FilterOperation? get receivingAddressFilterOperation =>
      FilterGroup.and(standardReceivingAddressFilters);

  @override
  Future<List<Address>> fetchAddressesForElectrumXScan() => mainDB
      .getAddresses(walletId)
      .filter()
      .not()
      .group(
        (q) => q
            .typeEqualTo(AddressType.nonWallet)
            .or()
            .subTypeEqualTo(AddressSubType.nonWallet),
      )
      .findAll();

  @override
  Future<void> updateTransactions() async {
    final walletAddresses = (await fetchAddressesForElectrumXScan())
        .map((address) => address.value)
        .toSet();

    final history = await fetchHistory(walletAddresses);
    final seenTxids = <String>{};
    final txns = <TransactionV2>[];
    for (final entry in history) {
      final txid = entry["tx_hash"] as String;
      if (!seenTxids.add(txid)) {
        continue;
      }

      final storedTx = await mainDB.isar.transactionV2s
          .where()
          .txidWalletIdEqualTo(txid, walletId)
          .findFirst();
      if ((storedTx?.height ?? 0) > 0) {
        continue;
      }

      final txData = await electrumXCachedClient.getTransaction(
        txHash: txid,
        cryptoCurrency: cryptoCurrency,
      );
      final List<InputV2> inputs = [];
      for (final jsonInput in txData["vin"] as List) {
        final map = Map<String, dynamic>.from(jsonInput as Map);

        final List<String> addresses = [];
        String valueStringSats = "0";
        OutpointV2? outpoint;

        final coinbase = map["coinbase"] as String?;

        if (coinbase == null) {
          final prevTxid = map["txid"] as String;
          final vout = map["vout"] as int;

          final inputTx = await electrumXCachedClient.getTransaction(
            txHash: prevTxid,
            cryptoCurrency: cryptoCurrency,
          );

          final prevOutJson = Map<String, dynamic>.from(
            (inputTx["vout"] as List).firstWhere((e) => e["n"] == vout) as Map,
          );

          final prevOut = OutputV2.fromElectrumXJson(
            prevOutJson,
            decimalPlaces: cryptoCurrency.fractionDigits,
            isFullAmountNotSats: true,
            walletOwns: false,
          );

          outpoint = OutpointV2.isarCantDoRequiredInDefaultConstructor(
            txid: prevTxid,
            vout: vout,
          );
          valueStringSats = prevOut.valueStringSats;
          addresses.addAll(prevOut.addresses);
        }

        inputs.add(
          InputV2.isarCantDoRequiredInDefaultConstructor(
            scriptSigHex: map["scriptSig"]?["hex"] as String?,
            scriptSigAsm: map["scriptSig"]?["asm"] as String?,
            sequence: map["sequence"] as int?,
            outpoint: outpoint,
            valueStringSats: valueStringSats,
            addresses: addresses,
            witness: map["witness"] as String?,
            coinbase: coinbase,
            innerRedeemScriptAsm: map["innerRedeemscriptAsm"] as String?,
            walletOwns: addresses.any(walletAddresses.contains),
          ),
        );
      }

      final List<OutputV2> outputs = [];
      for (final outputJson in txData["vout"] as List) {
        final output = OutputV2.fromElectrumXJson(
          Map<String, dynamic>.from(outputJson as Map),
          decimalPlaces: cryptoCurrency.fractionDigits,
          isFullAmountNotSats: true,
          walletOwns: false,
        );
        outputs.add(
          output.copyWith(
            walletOwns: output.addresses.any(walletAddresses.contains),
          ),
        );
      }

      final sent = inputs.any((input) => input.walletOwns);
      final received = outputs.any((output) => output.walletOwns);
      final TransactionType type;
      if (sent) {
        type = received && outputs.every((output) => output.walletOwns)
            ? TransactionType.sentToSelf
            : TransactionType.outgoing;
      } else if (received) {
        type = TransactionType.incoming;
      } else {
        Logging.instance.e(
          "Unexpected tx found (ignoring it): ${txData["txid"]}",
        );
        continue;
      }

      final tx = TransactionV2(
        walletId: walletId,
        blockHash: txData["blockhash"] as String?,
        hash: txData["hash"] as String,
        txid: txData["txid"] as String,
        height: entry["height"] as int?,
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

  @override
  Future<({String? blockedReason, bool blocked, String? utxoLabel})>
  checkBlockUTXO(
    Map<String, dynamic> jsonUTXO,
    String? scriptPubKeyHex,
    Map<String, dynamic> jsonTX,
    String? utxoOwnerAddress,
  ) async => (blockedReason: null, blocked: false, utxoLabel: null);

  BigInt _clampFeeRate(BigInt rate) {
    final minimum = cryptoCurrency.defaultFeeRate;
    return rate < minimum ? minimum : rate;
  }

  @override
  Future<FeeObject> get fees async {
    final estimates = await super.fees;
    return FeeObject(
      numberOfBlocksFast: estimates.numberOfBlocksFast,
      numberOfBlocksAverage: estimates.numberOfBlocksAverage,
      numberOfBlocksSlow: estimates.numberOfBlocksSlow,
      fast: _clampFeeRate(estimates.fast),
      medium: _clampFeeRate(estimates.medium),
      slow: _clampFeeRate(estimates.slow),
    );
  }

  @override
  Amount roughFeeEstimate(
    int inputCount,
    int outputCount,
    BigInt feeRatePerKB,
  ) {
    // P2WPKH inputs and up to 43 bytes per output for a P2WSH recipient.
    final vSize = (42 + (272 * inputCount) + (172 * outputCount) + 3) ~/ 4;
    return Amount(
      rawValue: _estimateFee(vSize, feeRatePerKB),
      fractionDigits: cryptoCurrency.fractionDigits,
    );
  }

  @override
  int estimateTxFee({required int vSize, required BigInt feeRatePerKB}) =>
      _estimateFee(vSize, feeRatePerKB).toInt();

  BigInt _estimateFee(int vSize, BigInt rate) {
    final kb = BigInt.from(1000);
    return (_clampFeeRate(rate) * BigInt.from(vSize) + kb - BigInt.one) ~/ kb;
  }
}
