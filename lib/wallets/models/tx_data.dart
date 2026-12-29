import 'dart:typed_data';

import 'package:solana/encoder.dart' show Instruction;
import 'package:tezart/tezart.dart' as tezart;
import 'package:web3dart/web3dart.dart' as web3dart;

import '../../models/input.dart';
import '../../models/isar/models/blockchain_data/v2/transaction_v2.dart';
import '../../models/isar/models/isar_models.dart';
import '../../models/paynym/paynym_account_lite.dart';
import '../../utilities/amount/amount.dart';
import '../../utilities/enums/fee_rate_type_enum.dart';
import '../../utilities/extensions/impl/uint8_list.dart';
import '../../widgets/eth_fee_form.dart';
import '../../wl_gen/interfaces/cs_monero_interface.dart'
    show CsPendingTransaction;
import '../../wl_gen/interfaces/xelis_types.dart';
import '../isar/models/spark_coin.dart';
import '../wallet/wallet_mixin_interfaces/accounts_interface.dart';
import 'name_op_state.dart';
import 'tx_recipient.dart';

export 'tx_recipient.dart';

enum TxType {
  regular,
  mweb,
  mwebPegIn,
  mwebPegOut;

  bool isMweb() => switch (this) {
    TxType.mweb => true,
    TxType.mwebPegIn => true,
    TxType.mwebPegOut => true,
    _ => false,
  };
}

class TxData {
  final AccountSource? accountSource;
  final FeeRateType? feeRateType;
  final BigInt? feeRateAmount;
  final int? satsPerVByte;

  final Amount? fee;
  final int? vSize;

  final String? raw;

  final List<String> txids;

  /// Only available when this send contains exactly one transaction.
  String? get txid => txids.length == 1 ? txids.single : null;
  final String? txHash;

  final String? note;
  final String? noteOnChain;

  final String? memo;

  final List<TxRecipient>? recipients;

  /// The OpenAlias, trimmed and lowercased, that the recipient's address was
  /// resolved from.
  final String? openAlias;

  final Set<BaseInput>? utxos;
  final List<BaseInput>? usedUTXOs;

  final String? changeAddress;

  // frost specific
  final String? frostMSConfig;
  final List<String>? frostSigners;

  // paynym specific
  final PaynymAccountLite? paynymAccountLite;

  // eth & token specific
  final EthEIP1559Fee? ethEIP1559Fee;
  final web3dart.Transaction? web3dartTransaction;
  final int? nonce;
  final BigInt? chainId;

  // Solana token-specific.
  final List<Instruction>? solInstructions;

  /// The Solana Pay references of the request paid, which the transfer must
  /// hold.
  final List<String>? solanaReferences;

  // wownero and monero specific
  final CsPendingTransaction? pendingTransaction;

  // salvium
  final CsPendingTransaction? pendingSalviumTransaction;

  // tezos specific
  final tezart.OperationsList? tezosOperationsList;

  // firo spark specific
  final List<({String address, Amount amount, String memo, bool isChange})>?
  sparkRecipients;
  final List<TxData>? sparkMints;
  final List<TxData>? sparkSpends;
  final List<SparkCoin>? usedSparkCoins;
  final ({
    String additionalInfo,
    String name,
    Address sparkAddress,
    int validBlocks,
  })?
  sparkNameInfo;
  final Uint8List? vExtraData;
  final int? overrideVersion;

  // xelis specific
  final String? otherData;
  final XelisPreparedTransaction? xelisPreparedTransaction;
  final bool xelisSendAll;

  /// Only an explicit Send all allows the Zcash fee to reduce the payment.
  final bool zcashSendAll;

  final TransactionV2? tempTx;

  /// The armored Slatepack a send produced. Left out of [toString].
  final String? slatepack;

  // grin http sends
  final bool grinClearnetAcknowledged;
  final bool grinPlaintextAcknowledged;

  final bool ignoreCachedBalanceChecks;
  final bool subtractFeeFromAmount;

  // Namecoin Name related
  final NameOpState? opNameState;

  final TxType type;

  final bool salviumStakeTx;

  // Generic OP_RETURN data (hex string) - for Rosen Bridge and other protocols
  final String? opReturnData;

  TxData({
    this.accountSource,
    this.feeRateType,
    this.feeRateAmount,
    this.satsPerVByte,
    this.fee,
    this.vSize,
    this.raw,
    String? txid,
    List<String>? txids,
    this.txHash,
    this.note,
    this.noteOnChain,
    this.memo,
    this.recipients,
    this.openAlias,
    this.utxos,
    this.usedUTXOs,
    this.changeAddress,
    this.frostMSConfig,
    this.frostSigners,
    this.paynymAccountLite,
    this.ethEIP1559Fee,
    this.web3dartTransaction,
    this.nonce,
    this.chainId,
    this.solInstructions,
    this.solanaReferences,
    this.pendingTransaction,
    this.pendingSalviumTransaction,
    this.tezosOperationsList,
    this.sparkRecipients,
    this.otherData,
    this.xelisPreparedTransaction,
    this.xelisSendAll = false,
    this.zcashSendAll = false,
    this.sparkMints,
    this.sparkSpends,
    this.usedSparkCoins,
    this.tempTx,
    this.slatepack,
    this.grinClearnetAcknowledged = false,
    this.grinPlaintextAcknowledged = false,
    this.ignoreCachedBalanceChecks = false,
    this.subtractFeeFromAmount = false,
    this.opNameState,
    this.sparkNameInfo,
    this.vExtraData,
    this.overrideVersion,
    this.opReturnData,
    this.type = TxType.regular,
    this.salviumStakeTx = false,
  }) : txids = List.unmodifiable(txids ?? (txid == null ? <String>[] : [txid]));

  Amount? get amount {
    if (recipients != null && recipients!.isNotEmpty) {
      final sum = recipients!
          .map((e) => e.amount)
          .reduce((total, amount) => total += amount);

      // special xmr/wow check
      if (pendingTransaction?.amount != null && fee != null) {
        if (pendingTransaction!.amount + fee!.raw == sum.raw) {
          return Amount(
            rawValue: pendingTransaction!.amount,
            fractionDigits: recipients!.first.amount.fractionDigits,
          );
        }
      }
      if (pendingSalviumTransaction?.amount != null && fee != null) {
        if (pendingSalviumTransaction!.amount + fee!.raw == sum.raw) {
          return Amount(
            rawValue: pendingSalviumTransaction!.amount,
            fractionDigits: recipients!.first.amount.fractionDigits,
          );
        }
      }

      return sum;
    }

    return null;
  }

  Amount? get amountSpark =>
      sparkRecipients != null && sparkRecipients!.isNotEmpty
      ? sparkRecipients!
            .map((e) => e.amount)
            .reduce((total, amount) => total += amount)
      : null;

  Amount? get amountWithoutChange {
    if (recipients != null && recipients!.isNotEmpty) {
      if (recipients!.where((e) => !e.isChange).isEmpty) {
        return Amount(
          rawValue: BigInt.zero,
          fractionDigits: recipients!.first.amount.fractionDigits,
        );
      } else {
        final sum = recipients!
            .where((e) => !e.isChange)
            .map((e) => e.amount)
            .reduce((total, amount) => total += amount);

        // special xmr/wow check
        if (pendingTransaction?.amount != null && fee != null) {
          if (pendingTransaction!.amount + fee!.raw == sum.raw) {
            return Amount(
              rawValue: pendingTransaction!.amount,
              fractionDigits: recipients!.first.amount.fractionDigits,
            );
          }
        }
        if (pendingSalviumTransaction?.amount != null && fee != null) {
          if (pendingSalviumTransaction!.amount + fee!.raw == sum.raw) {
            return Amount(
              rawValue: pendingSalviumTransaction!.amount,
              fractionDigits: recipients!.first.amount.fractionDigits,
            );
          }
        }

        return sum;
      }
    } else {
      return null;
    }
  }

  Amount? get amountSparkWithoutChange {
    if (sparkRecipients != null && sparkRecipients!.isNotEmpty) {
      if (sparkRecipients!.where((e) => !e.isChange).isEmpty) {
        return Amount(
          rawValue: BigInt.zero,
          fractionDigits: sparkRecipients!.first.amount.fractionDigits,
        );
      } else {
        return sparkRecipients!
            .where((e) => !e.isChange)
            .map((e) => e.amount)
            .reduce((total, amount) => total += amount);
      }
    } else {
      return null;
    }
  }

  int? get estimatedSatsPerVByte => fee != null && vSize != null
      ? (fee!.raw ~/ BigInt.from(vSize!)).toInt()
      : null;

  TxData copyWith({
    AccountSource? accountSource,
    XelisPreparedTransaction? xelisPreparedTransaction,
    bool? xelisSendAll,
    bool? zcashSendAll,
    FeeRateType? feeRateType,
    BigInt? feeRateAmount,
    int? satsPerVByte,
    Amount? fee,
    int? vSize,
    String? raw,
    String? txid,
    List<String>? txids,
    String? txHash,
    String? note,
    String? noteOnChain,
    String? memo,
    String? otherData,
    String? opReturnData,
    Set<BaseInput>? utxos,
    List<BaseInput>? usedUTXOs,
    List<TxRecipient>? recipients,
    String? openAlias,
    String? frostMSConfig,
    List<String>? frostSigners,
    String? changeAddress,
    PaynymAccountLite? paynymAccountLite,
    EthEIP1559Fee? ethEIP1559Fee,
    web3dart.Transaction? web3dartTransaction,
    int? nonce,
    BigInt? chainId,
    List<Instruction>? solInstructions,
    List<String>? solanaReferences,
    CsPendingTransaction? pendingTransaction,
    CsPendingTransaction? pendingSalviumTransaction,
    int? jMintValue,
    List<int>? spendCoinIndexes,
    int? height,
    TransactionType? txType,
    TransactionSubType? txSubType,
    List<Map<String, dynamic>>? mintsMapLelantus,
    tezart.OperationsList? tezosOperationsList,
    List<({String address, Amount amount, String memo, bool isChange})>?
    sparkRecipients,
    List<TxData>? sparkMints,
    List<TxData>? sparkSpends,
    List<SparkCoin>? usedSparkCoins,
    TransactionV2? tempTx,
    String? slatepack,
    bool? grinClearnetAcknowledged,
    bool? grinPlaintextAcknowledged,
    bool? ignoreCachedBalanceChecks,
    bool? subtractFeeFromAmount,
    NameOpState? opNameState,
    ({
      String additionalInfo,
      String name,
      Address sparkAddress,
      int validBlocks,
    })?
    sparkNameInfo,
    Uint8List? vExtraData,
    int? overrideVersion,
    TxType? type,
  }) {
    return TxData(
      accountSource: accountSource ?? this.accountSource,
      feeRateType: feeRateType ?? this.feeRateType,
      feeRateAmount: feeRateAmount ?? this.feeRateAmount,
      satsPerVByte: satsPerVByte ?? this.satsPerVByte,
      fee: fee ?? this.fee,
      vSize: vSize ?? this.vSize,
      raw: raw ?? this.raw,
      txids: txids ?? (txid == null ? this.txids : [txid]),
      txHash: txHash ?? this.txHash,
      note: note ?? this.note,
      noteOnChain: noteOnChain ?? this.noteOnChain,
      memo: memo ?? this.memo,
      otherData: otherData ?? this.otherData,
      utxos: utxos ?? this.utxos,
      usedUTXOs: usedUTXOs ?? this.usedUTXOs,
      recipients: recipients ?? this.recipients,
      openAlias: openAlias ?? this.openAlias,
      frostMSConfig: frostMSConfig ?? this.frostMSConfig,
      frostSigners: frostSigners ?? this.frostSigners,
      changeAddress: changeAddress ?? this.changeAddress,
      paynymAccountLite: paynymAccountLite ?? this.paynymAccountLite,
      ethEIP1559Fee: ethEIP1559Fee ?? this.ethEIP1559Fee,
      web3dartTransaction: web3dartTransaction ?? this.web3dartTransaction,
      nonce: nonce ?? this.nonce,
      chainId: chainId ?? this.chainId,
      solInstructions: solInstructions ?? this.solInstructions,
      solanaReferences: solanaReferences ?? this.solanaReferences,
      pendingTransaction: pendingTransaction ?? this.pendingTransaction,
      xelisPreparedTransaction:
          xelisPreparedTransaction ?? this.xelisPreparedTransaction,
      xelisSendAll: xelisSendAll ?? this.xelisSendAll,
      zcashSendAll: zcashSendAll ?? this.zcashSendAll,
      pendingSalviumTransaction:
          pendingSalviumTransaction ?? this.pendingSalviumTransaction,
      tezosOperationsList: tezosOperationsList ?? this.tezosOperationsList,
      sparkRecipients: sparkRecipients ?? this.sparkRecipients,
      sparkMints: sparkMints ?? this.sparkMints,
      sparkSpends: sparkSpends ?? this.sparkSpends,
      usedSparkCoins: usedSparkCoins ?? this.usedSparkCoins,
      tempTx: tempTx ?? this.tempTx,
      slatepack: slatepack ?? this.slatepack,
      grinClearnetAcknowledged:
          grinClearnetAcknowledged ?? this.grinClearnetAcknowledged,
      grinPlaintextAcknowledged:
          grinPlaintextAcknowledged ?? this.grinPlaintextAcknowledged,
      ignoreCachedBalanceChecks:
          ignoreCachedBalanceChecks ?? this.ignoreCachedBalanceChecks,
      subtractFeeFromAmount:
          subtractFeeFromAmount ?? this.subtractFeeFromAmount,
      opNameState: opNameState ?? this.opNameState,
      sparkNameInfo: sparkNameInfo ?? this.sparkNameInfo,
      vExtraData: vExtraData ?? this.vExtraData,
      overrideVersion: overrideVersion ?? this.overrideVersion,
      opReturnData: opReturnData ?? this.opReturnData,
      type: type ?? this.type,
    );
  }

  @override
  String toString() =>
      'TxData{'
      'feeRateType: $feeRateType, '
      'feeRateAmount: $feeRateAmount, '
      'satsPerVByte: $satsPerVByte, '
      'fee: $fee, '
      'vSize: $vSize, '
      'raw: $raw, '
      'txids: $txids, '
      'txHash: $txHash, '
      'note: $note, '
      'noteOnChain: $noteOnChain, '
      'memo: $memo, '
      'recipients: $recipients, '
      'utxos: $utxos, '
      'usedUTXOs: $usedUTXOs, '
      'frostSigners: $frostSigners, '
      'changeAddress: $changeAddress, '
      'paynymAccountLite: $paynymAccountLite, '
      'ethEIP1559Fee: $ethEIP1559Fee, '
      'web3dartTransaction: $web3dartTransaction, '
      'nonce: $nonce, '
      'chainId: $chainId, '
      'solInstructions: $solInstructions, '
      'solanaReferences: $solanaReferences, '
      'pendingTransaction: $pendingTransaction, '
      'pendingSalviumTransaction: $pendingSalviumTransaction, '
      'tezosOperationsList: $tezosOperationsList, '
      'sparkRecipients: $sparkRecipients, '
      'sparkMints: $sparkMints, '
      'sparkSpends: $sparkSpends, '
      'usedSparkCoins: $usedSparkCoins, '
      'otherData: $otherData, '
      'tempTx: $tempTx, '
      'ignoreCachedBalanceChecks: $ignoreCachedBalanceChecks, '
      'subtractFeeFromAmount: $subtractFeeFromAmount, '
      'opNameState: $opNameState, '
      'sparkNameInfo: $sparkNameInfo, '
      'vExtraData: ${vExtraData?.toHex}, '
      'overrideVersion: $overrideVersion, '
      'opReturnData: $opReturnData, '
      'type: $type, '
      '}';
}
