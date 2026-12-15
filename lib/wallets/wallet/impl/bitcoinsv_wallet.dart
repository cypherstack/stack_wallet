import 'package:isar_community/isar.dart';

import '../../../models/isar/models/blockchain_data/address.dart';
import '../../../models/isar/models/blockchain_data/transaction.dart';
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

// BSV signs with SIGHASH_FORKID, as Bitcoin Cash does, so it reuses the
// BCashInterface signing path.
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

  // ===========================================================================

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

  // ===========================================================================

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

    final Set<String> historyTxids = allTxHashes
        .map((e) => e["tx_hash"] as String)
        .toSet();

    final List<Map<String, dynamic>> allTransactions = [];

    for (final txHash in allTxHashes) {
      final tx = await electrumXCachedClient.getTransaction(
        txHash: txHash["tx_hash"] as String,
        verbose: true,
        cryptoCurrency: cryptoCurrency,
      );

      // check for duplicates before adding to list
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
      // set to true if any inputs were detected as owned by this wallet
      bool wasSentFromThisWallet = false;

      // set to true if any outputs were detected as owned by this wallet
      bool wasReceivedInThisWallet = false;
      BigInt amountReceivedInThisWallet = BigInt.zero;
      BigInt changeAmountReceivedInThisWallet = BigInt.zero;

      // parse inputs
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

          final Map<String, dynamic> inputTx;
          if (historyTxids.contains(txid)) {
            inputTx = await electrumXCachedClient.getTransaction(
              txHash: txid,
              cryptoCurrency: cryptoCurrency,
            );
          } else {
            // The parent is not in this wallet's history, so this input
            // cannot be owned and only its value is shown. BSV parents can be
            // large data transactions a server will not return, which must
            // not stop the whole history refresh.
            try {
              inputTx = await electrumXCachedClient.getTransaction(
                txHash: txid,
                cryptoCurrency: cryptoCurrency,
              );
            } catch (e, s) {
              Logging.instance.w(
                "Could not fetch parent $txid of an incoming input",
                error: e,
                stackTrace: s,
              );
              inputs.add(
                InputV2.isarCantDoRequiredInDefaultConstructor(
                  scriptSigHex: map["scriptSig"]?["hex"] as String?,
                  scriptSigAsm: map["scriptSig"]?["asm"] as String?,
                  sequence: map["sequence"] as int?,
                  outpoint: OutpointV2.isarCantDoRequiredInDefaultConstructor(
                    txid: txid,
                    vout: vout,
                  ),
                  valueStringSats: "0",
                  addresses: [],
                  witness: null,
                  coinbase: null,
                  innerRedeemScriptAsm: null,
                  walletOwns: false,
                ),
              );
              continue;
            }
          }

          try {
            final prevOutJson = Map<String, dynamic>.from(
              (inputTx["vout"] as List).firstWhere((e) => e["n"] == vout)
                  as Map,
            );
            final prevOut = OutputV2.fromElectrumXJson(
              prevOutJson,
              decimalPlaces: cryptoCurrency.fractionDigits,
              walletOwns: false, // doesn't matter here as this is not saved
              isFullAmountNotSats: true,
            );

            outpoint = OutpointV2.isarCantDoRequiredInDefaultConstructor(
              txid: txid,
              vout: vout,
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
          // don't know yet if wallet owns. Need addresses first
          walletOwns: false,
        );

        if (allAddressesSet.intersection(input.addresses.toSet()).isNotEmpty) {
          wasSentFromThisWallet = true;
          input = input.copyWith(walletOwns: true);
        }

        inputs.add(input);
      }

      // parse outputs
      final List<OutputV2> outputs = [];
      for (final outputJson in txData["vout"] as List) {
        OutputV2 output = OutputV2.fromElectrumXJson(
          Map<String, dynamic>.from(outputJson as Map),
          decimalPlaces: cryptoCurrency.fractionDigits,
          // don't know yet if wallet owns. Need addresses first
          walletOwns: false,
          isFullAmountNotSats: true,
        );

        // if output was to my wallet, add value to amount received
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

      // at least one input was owned by this wallet
      if (wasSentFromThisWallet) {
        type = TransactionType.outgoing;

        if (wasReceivedInThisWallet &&
            changeAmountReceivedInThisWallet + amountReceivedInThisWallet ==
                totalOut) {
          // definitely sent all to self
          type = TransactionType.sentToSelf;
        }
      } else if (wasReceivedInThisWallet) {
        // only found outputs owned by this wallet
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
