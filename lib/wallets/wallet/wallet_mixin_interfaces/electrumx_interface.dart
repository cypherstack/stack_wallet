import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:coinlib_flutter/coinlib_flutter.dart' as coinlib;
import 'package:flutter/foundation.dart' show listEquals;
import 'package:isar_community/isar.dart';
import 'package:meta/meta.dart';

import '../../../db/drift/database.dart';
import '../../../electrumx_rpc/cached_electrumx_client.dart';
import '../../../electrumx_rpc/electrumx_client.dart';
import '../../../models/coinlib/exp2pkh_address.dart';
import '../../../models/input.dart';
import '../../../models/isar/models/blockchain_data/v2/input_v2.dart';
import '../../../models/isar/models/blockchain_data/v2/output_v2.dart';
import '../../../models/isar/models/blockchain_data/v2/transaction_v2.dart';
import '../../../models/isar/models/isar_models.dart';
import '../../../models/keys/view_only_wallet_data.dart';
import '../../../models/paymint/fee_object_model.dart';
import '../../../utilities/amount/amount.dart';
import '../../../utilities/enums/derive_path_type_enum.dart';
import '../../../utilities/enums/fee_rate_type_enum.dart';
import '../../../utilities/extensions/extensions.dart';
import '../../../utilities/logger.dart';
import '../../../utilities/paynym_is_api.dart';
import '../../../utilities/tor_plain_net_option_enum.dart';
import '../../crypto_currency/coins/firo.dart';
import '../../crypto_currency/interfaces/electrumx_currency_interface.dart';
import '../../hardware/psbt_builder.dart';
import '../../isar/models/wallet_info.dart';
import '../../models/tx_data.dart';
import '../impl/bitcoin_wallet.dart';
import '../impl/firo_wallet.dart';
import '../impl/peercoin_wallet.dart';
import '../intermediate/bip39_hd_wallet.dart';
import '../supporting/owned_input_signatures.dart';
import 'cpfp_interface.dart';
import 'electrum_fee_planner.dart';
import 'mweb_fee_utils.dart';
import 'mweb_interface.dart';
import 'paynym_interface.dart';
import 'rbf_interface.dart';
import 'sign_verify_interface.dart';
import 'view_only_option_interface.dart';

@visibleForTesting
bool isMwebPegoutOutput(List<dynamic> outputs, int vout) {
  if (vout <= 0) {
    return false;
  }

  for (final output in outputs) {
    if (output is! Map || output["n"] != 0) {
      continue;
    }

    final scriptPubKey = output["scriptPubKey"];
    if (scriptPubKey is! Map) {
      return false;
    }

    if (scriptPubKey["type"] == "witness_mweb_hogaddr") {
      return true;
    }

    final scriptHex = scriptPubKey["hex"];
    return scriptHex is String &&
        RegExp(r'^5820[0-9a-fA-F]{64}$').hasMatch(scriptHex);
  }

  return false;
}

mixin ElectrumXInterface<T extends ElectrumXCurrencyInterface>
    on Bip39HDWallet<T>
    implements ViewOnlyOptionInterface<T>, SignVerifyInterface {
  late ElectrumXClient electrumXClient;
  late CachedElectrumXClient electrumXCachedClient;

  int? get maximumFeerate => null;

  double? refreshingPercent;

  static const _kServerBatchCutoffVersion = [1, 6];
  List<int>? _serverVersion;
  Future<bool> get serverCanBatch async {
    // Firo server added batching without incrementing version number...
    if (cryptoCurrency is Firo) {
      return true;
    }

    try {
      _serverVersion ??= _parseServerVersion(
        (await electrumXClient.getServerFeatures().timeout(
              const Duration(seconds: 2),
            ))["server_version"]
            as String,
      );
    } catch (_) {
      // ignore failure as it doesn't matter
    }

    if (_serverVersion != null && _serverVersion!.length > 2) {
      if (_serverVersion![0] > _kServerBatchCutoffVersion[0]) {
        return true;
      }
      if (_serverVersion![1] > _kServerBatchCutoffVersion[1]) {
        return true;
      }
    }
    return false;
  }

  Future<List<TxRecipient>> helperRecipientsConvert(
    List<String> addrs,
    List<BigInt> satValues,
  ) async {
    final List<TxRecipient> results = [];

    for (int i = 0; i < addrs.length; i++) {
      // assume address is valid at this point so if getAddressType fails for
      // some reason default to unknown
      final type =
          cryptoCurrency.getAddressType(addrs[i]) ?? AddressType.unknown;

      results.add(
        TxRecipient(
          address: addrs[i],
          amount: Amount(
            rawValue: satValues[i],
            fractionDigits: cryptoCurrency.fractionDigits,
          ),
          isChange:
              (await mainDB.isar.addresses
                  .where()
                  .walletIdEqualTo(walletId)
                  .filter()
                  .subTypeEqualTo(AddressSubType.change)
                  .and()
                  .valueEqualTo(addrs[i])
                  .valueProperty()
                  .findFirst()) !=
              null,
          addressType: type,
        ),
      );
    }

    return results;
  }

  Future<List<UTXO>> automaticInputCandidates({
    bool checkUnverified = true,
    void Function(UTXO)? onUnverified,
    void Function(UTXO)? onInscribed,
  }) => mainDB
      .getUTXOs(walletId)
      .filter()
      .isBlockedEqualTo(false)
      .group((q) => q.usedIsNull().or().usedEqualTo(false))
      .findAll();

  Future<TxData> coinSelection({
    required TxData txData,
    required bool coinControl,
    required bool isSendAll,
    required bool isSendAllCoinControlUtxos,
    List<BaseInput>? utxos,
    BigInt? minimumFeeAmount,
    bool checkUnverified = false,
  }) async {
    Logging.instance.d("Starting coinSelection ----------");

    // TODO: multiple recipients one day
    assert(txData.recipients!.length == 1);
    if (txData.recipients!.length != 1) {
      throw Exception(
        "Transactions with more than one recipient are not supported",
      );
    }

    if (coinControl && utxos == null) {
      throw Exception("Coin control used where utxos is null!");
    }

    Future<Address> changeAddress() async {
      if (txData.type == TxType.mweb || txData.type == TxType.mwebPegOut) {
        return (await (this as MwebInterface).getMwebChangeAddress())!;
      } else {
        return (await getCurrentChangeAddress())!;
      }
    }

    final recipientAddress = txData.recipients!.first.address;
    final satoshiAmountToSend = txData.amount!.raw;
    final int? satsPerVByte = txData.satsPerVByte;
    final selectedTxFeeRate = txData.feeRateAmount!;

    final List<BaseInput> availableOutputs;
    final unverified = <UTXO>[];
    final inscribed = <UTXO>[];

    if (txData.type == TxType.mweb || txData.type == TxType.mwebPegOut) {
      if (utxos == null) {
        final db = Drift.get(walletId);
        final mwebUtxos = await (db.select(
          db.mwebUtxos,
        )..where((e) => e.used.equals(false))).get();

        availableOutputs = mwebUtxos.map((e) => MwebInput(e)).toList();
      } else {
        availableOutputs = utxos;
      }
    } else {
      availableOutputs =
          utxos ??
          (await automaticInputCandidates(
            checkUnverified: checkUnverified,
            onUnverified: unverified.add,
            onInscribed: inscribed.add,
          )).map((e) => StandardInput(e)).toList();
    }

    final currentChainHeight = await chainHeight;

    final canCPFP = this is CpfpInterface && coinControl;

    final spendableOutputs = availableOutputs.where((e) {
      if (e is StandardInput) {
        return !e.utxo.isBlocked &&
            (e.utxo.used != true) &&
            (canCPFP ||
                e.utxo.isConfirmed(
                  currentChainHeight,
                  cryptoCurrency.minConfirms,
                  cryptoCurrency.minCoinbaseConfirms,
                ));
      } else if (e is MwebInput) {
        return !e.utxo.blocked && !e.utxo.used;
      } else {
        return false;
      }
    }).toList();
    final spendableSatoshiValue = spendableOutputs.fold(
      BigInt.zero,
      (p, e) => p + e.value,
    );

    Future<TxData> selectionFailed(
      String message, {
      BigInt? fee,
      bool tooLarge = false,
    }) async {
      BigInt confirmedValue(List<UTXO> outputs) => outputs
          .where(
            (u) => u.isConfirmed(
              currentChainHeight,
              cryptoCurrency.minConfirms,
              cryptoCurrency.minCoinbaseConfirms,
            ),
          )
          .fold(BigInt.zero, (sum, u) => sum + BigInt.from(u.value));
      final needed = satoshiAmountToSend + (fee ?? BigInt.zero);
      final pending = confirmedValue(unverified);
      // Try the already verified inputs with the real fee first. Additional
      // inputs can change both the selection and its fee.
      if (!checkUnverified &&
          pending > BigInt.zero &&
          spendableSatoshiValue + pending >= satoshiAmountToSend) {
        return coinSelection(
          txData: txData,
          coinControl: coinControl,
          isSendAll: isSendAll,
          isSendAllCoinControlUtxos: isSendAllCoinControlUtxos,
          utxos: utxos,
          minimumFeeAmount: minimumFeeAmount,
          checkUnverified: true,
        );
      }
      if (tooLarge) throw Exception(message);
      if (pending > BigInt.zero && spendableSatoshiValue + pending >= needed) {
        throw Exception(
          "Some funds are waiting for an inscription check. "
          "Try again later, or use coin control to select outputs you know "
          "are free of inscriptions.",
        );
      }
      final protected = confirmedValue(inscribed);
      if (protected > BigInt.zero &&
          spendableSatoshiValue + pending + protected >= needed) {
        throw Exception(
          "Automatic sends skip outputs marked as containing inscriptions, "
          "even after you unfreeze them. To spend one, select it with "
          "coin control.",
        );
      }
      throw Exception(message);
    }

    if (spendableSatoshiValue < satoshiAmountToSend) {
      return selectionFailed("Insufficient balance");
    } else if (spendableSatoshiValue == satoshiAmountToSend &&
        !isSendAll &&
        !isSendAllCoinControlUtxos &&
        !txData.subtractFeeFromAmount) {
      return selectionFailed("Insufficient balance to pay transaction fee");
    }

    if (coinControl) {
      if (spendableOutputs.length < availableOutputs.length) {
        throw ArgumentError("Attempted to use an unavailable utxo");
      }
      // don't care about sorting if using all utxos
    } else {
      // sort spendable by age (oldest first)
      spendableOutputs.sort(
        (a, b) => (b.blockTime ?? currentChainHeight).compareTo(
          (a.blockTime ?? currentChainHeight),
        ),
      );
    }

    Logging.instance.d("spendableOutputs.length: ${spendableOutputs.length}");
    Logging.instance.d("availableOutputs.length: ${availableOutputs.length}");
    Logging.instance.d("spendableOutputs: $spendableOutputs");
    Logging.instance.d("spendableSatoshiValue: $spendableSatoshiValue");
    Logging.instance.d("satoshiAmountToSend: $satoshiAmountToSend");

    // Use coinlib CoinSelection algorithms except for
    // "coinControl", "SendAll", "MWEB", "minimumFeeAmount",
    // and "subtractFeeFromAmount"
    // because they do not need a selection or
    // do not meet the requirements for the algorithms
    final bool useOptimalSelection =
        !coinControl &&
        !isSendAll &&
        !isSendAllCoinControlUtxos &&
        !txData.subtractFeeFromAmount &&
        minimumFeeAmount == null &&
        txData.type != TxType.mweb &&
        txData.type != TxType.mwebPegOut &&
        txData.type != TxType.mwebPegIn;

    if (useOptimalSelection) {
      try {
        return await _optimalCoinSelection(
          txData: txData,
          spendableOutputs: spendableOutputs
              .whereType<StandardInput>()
              .toList(),
          recipientAddress: recipientAddress,
          satoshiAmountToSend: satoshiAmountToSend,
          satsPerVByte: satsPerVByte,
          feeRatePerKB: selectedTxFeeRate,
          changeAddress: await changeAddress(),
          selectionFailed: selectionFailed,
        );
      } on ElectrumFeeInsufficientFunds catch (e) {
        Logging.instance.w(
          "Optimal coin selection could not cover the measured transaction "
          "fee (${e.requiredFee} sats). Falling back to previous/old input "
          "selection.",
        );
      }
    }

    BigInt satoshisBeingUsed = BigInt.zero;
    int inputsBeingConsumed = 0;
    final List<BaseInput> utxoObjectsToUse = [];
    final List<BaseInput> inputsWithKeys = [];

    /// Consume spendable outputs until [target] is covered (all of them when
    /// using coin control), gathering signing data for newly added inputs.
    Future<void> consumeInputsFor(BigInt target) async {
      final start = inputsBeingConsumed;
      if (coinControl) {
        satoshisBeingUsed = spendableSatoshiValue;
        utxoObjectsToUse.addAll(spendableOutputs);
        inputsBeingConsumed = spendableOutputs.length;
      } else {
        while (satoshisBeingUsed < target &&
            inputsBeingConsumed < spendableOutputs.length) {
          utxoObjectsToUse.add(spendableOutputs[inputsBeingConsumed]);
          satoshisBeingUsed += spendableOutputs[inputsBeingConsumed].value;
          inputsBeingConsumed += 1;
        }
      }
      inputsWithKeys.addAll(
        await addSigningKeys(utxoObjectsToUse.sublist(start)),
      );

      Logging.instance.d("satoshisBeingUsed: $satoshisBeingUsed");
      Logging.instance.d("inputsBeingConsumed: $inputsBeingConsumed");
      Logging.instance.d('utxoObjectsToUse: $utxoObjectsToUse');
    }

    await consumeInputsFor(satoshiAmountToSend);

    if (isSendAll || isSendAllCoinControlUtxos) {
      if ((minimumFeeAmount ?? BigInt.zero) + satoshiAmountToSend !=
          satoshisBeingUsed) {
        Logging.instance.d("txData.type: ${txData.type}");
        Logging.instance.d("isSendAll: $isSendAll");
        Logging.instance.d(
          "isSendAllCoinControlUtxos: $isSendAllCoinControlUtxos",
        );
        Logging.instance.d("minimumFeeAmount: $minimumFeeAmount");
        Logging.instance.d("satoshiAmountToSend: $satoshiAmountToSend");
        Logging.instance.d("satoshisBeingUsed: $satoshisBeingUsed");

        // hack check
        if (!(txData.type == TxType.mwebPegIn ||
            (txData.type.isMweb() && minimumFeeAmount != null))) {
          throw Exception(
            "Something happened that should never actually happen. "
            "Please report this error to the developers.",
          );
        }
      }
      return await _buildTransactionPayingFee(
        txData: txData,
        inputsWithKeys: inputsWithKeys,
        recipientAddress: recipientAddress,
        recipientAmount: satoshiAmountToSend,
        inputTotal: satoshisBeingUsed,
        satsPerVByte: satsPerVByte,
        feeRatePerKB: selectedTxFeeRate,
        minimumFeeAmount: minimumFeeAmount,
        isSweep: true,
        nextChangeAddress: () async => (await changeAddress()).value,
      );
    }

    while (true) {
      try {
        return await _buildTransactionPayingFee(
          txData: txData,
          inputsWithKeys: inputsWithKeys,
          recipientAddress: recipientAddress,
          recipientAmount: satoshiAmountToSend,
          inputTotal: satoshisBeingUsed,
          satsPerVByte: satsPerVByte,
          feeRatePerKB: selectedTxFeeRate,
          minimumFeeAmount: minimumFeeAmount,
          isSweep: false,
          nextChangeAddress: () async {
            if (!(txData.type == TxType.mweb ||
                txData.type == TxType.mwebPegOut)) {
              await checkChangeAddressForTransactions();
            }
            return (await changeAddress()).value;
          },
        );
      } on ElectrumFeeInsufficientFunds catch (e) {
        if (coinControl || inputsBeingConsumed >= spendableOutputs.length) {
          return selectionFailed(
            "Insufficient balance to pay transaction fee",
            fee: e.requiredFee,
          );
        }
        Logging.instance.w(
          "Cannot pay tx fee (${e.requiredFee} sats) -"
          " selecting more inputs and trying again",
        );
        // Select enough to also cover the fee the last attempt needed. The
        // added inputs grow the transaction, so the next attempt may still
        // fall short and raise the target again until it converges.
        await consumeInputsFor(satoshiAmountToSend + e.requiredFee);
      }
    }
  }

  Future<TxData> _buildTransactionPayingFee({
    required TxData txData,
    required List<BaseInput> inputsWithKeys,
    required String recipientAddress,
    required BigInt recipientAmount,
    required BigInt inputTotal,
    required int? satsPerVByte,
    required BigInt feeRatePerKB,
    required BigInt? minimumFeeAmount,
    required bool isSweep,
    required Future<String> Function() nextChangeAddress,
  }) async {
    final BigInt dustLimit = cryptoCurrency.dustLimit.raw;
    String? changeAddress;
    final result = await planElectrumFee<TxData>(
      mode: isSweep
          ? ElectrumFeeMode.sweep
          : txData.subtractFeeFromAmount
          ? ElectrumFeeMode.subtractFeeFromAmount
          : ElectrumFeeMode.fixedAmount,
      inputTotal: inputTotal,
      recipientAmount: recipientAmount,
      dustLimit: dustLimit,
      satsPerVByte: satsPerVByte,
      feeRatePerKB: feeRatePerKB,
      minimumFeeAmount: minimumFeeAmount,
      build: ({required recipientAmount, changeAmount}) async {
        final addresses = [recipientAddress];
        final amounts = [recipientAmount];
        if (changeAmount != null) {
          final address = changeAddress ??= await nextChangeAddress();
          addresses.add(address);
          amounts.add(changeAmount);
        }
        final transaction = await buildTransaction(
          inputsWithKeys: inputsWithKeys,
          txData: txData.copyWith(
            recipients: await helperRecipientsConvert(addresses, amounts),
            usedUTXOs: inputsWithKeys,
          ),
        );
        return (transaction: transaction, vSize: transaction.vSize!);
      },
    );

    return result.transaction.copyWith(
      fee: Amount(
        rawValue: result.fee,
        fractionDigits: cryptoCurrency.fractionDigits,
      ),
      usedUTXOs: inputsWithKeys,
    );
  }

  coinlib.Input standardInputToCoinlibInput(
    StandardInput input, {
    int sequence = 0xffffffff,
  }) {
    final hash = Uint8List.fromList(
      input.utxo.txid.toUint8ListFromHex.reversed.toList(),
    );
    final prevOut = coinlib.OutPoint(hash, input.utxo.vout);

    switch (input.derivePathType) {
      case DerivePathType.bip44:
      case DerivePathType.bch44:
        return coinlib.P2PKHInput(
          prevOut: prevOut,
          publicKey: input.key!.publicKey,
          sequence: sequence,
        );

      // TODO: fix this as it is (probably) wrong!
      case DerivePathType.bip49:
        throw Exception("TODO p2sh");
      // return coinlib.P2SHMultisigInput(
      //   prevOut: prevOut,
      //   program: coinlib.MultisigProgram.decompile(
      //     input.redeemScript!,
      //   ),
      //   sequence: sequence,
      // );

      case DerivePathType.bip84:
        return coinlib.P2WPKHInput(
          prevOut: prevOut,
          publicKey: input.key!.publicKey,
          sequence: sequence,
        );

      case DerivePathType.bip86:
        return coinlib.TaprootKeyInput(prevOut: prevOut, sequence: sequence);

      default:
        throw UnsupportedError(
          "Unknown derivation path type found: ${input.derivePathType}",
        );
    }
  }

  /// Helper that will convert BaseInput into InputCandidates
  /// and use [coinlib.CoinSelection.optimal] to select the good candidates.
  Future<TxData> _optimalCoinSelection({
    required TxData txData,
    required List<StandardInput> spendableOutputs,
    required String recipientAddress,
    required BigInt satoshiAmountToSend,
    required int? satsPerVByte,
    required BigInt feeRatePerKB,
    required Address changeAddress,
    required Future<TxData> Function(
      String message, {
      BigInt? fee,
      bool tooLarge,
    })
    selectionFailed,
  }) async {
    final List<BaseInput> candidateInputs = await addSigningKeys(
      spendableOutputs,
    );

    final BigInt feePerKb = satsPerVByte != null
        ? BigInt.from(satsPerVByte * 1000)
        : feeRatePerKB;

    // minFee should be equal or above the Vsize of the tx, which should happen
    // since coin selection algorithms will respect feeRatePerKB. So there is no
    // need to define a minFee
    final BigInt minFee = BigInt.zero;

    final List<coinlib.InputCandidate> candidates = [];
    final Map<int, BaseInput> candidateBaseInputs = {};

    for (int i = 0; i < candidateInputs.length; i++) {
      final baseInput = candidateInputs[i];

      if (baseInput is! StandardInput) {
        // This shouldn't be happening since only non MWEB inputs
        // will be given to this helper
        throw Exception('''
          Unexpected input type ${baseInput.runtimeType}
          only StandardInput are supported
          ''');
      }

      final input = standardInputToCoinlibInput(baseInput);

      candidates.add(
        coinlib.InputCandidate(input: input, value: baseInput.value),
      );
      candidateBaseInputs[i] = baseInput;
    }

    final coinlib.Address clRecipientAddress = coinlib.Address.fromString(
      normalizeAddress(recipientAddress),
      cryptoCurrency.networkParams,
    );
    final coinlib.Output recipientOutput = coinlib.Output.fromAddress(
      satoshiAmountToSend,
      clRecipientAddress,
    );

    final coinlib.Address clChangeAddress = coinlib.Address.fromString(
      normalizeAddress(changeAddress.value),
      cryptoCurrency.networkParams,
    );

    final coinlib.Program changeProgram = clChangeAddress.program;

    final coinlib.CoinSelection selection = coinlib.CoinSelection.optimal(
      candidates: candidates,
      recipients: [recipientOutput],
      changeProgram: changeProgram,
      feePerKb: feePerKb,
      minFee: minFee,
      minChange: cryptoCurrency.dustLimit.raw,
    );

    if (selection.tooLarge) {
      return selectionFailed(
        "Selected transaction would be too large",
        tooLarge: true,
      );
    }
    if (!selection.ready) {
      return selectionFailed(
        "Selection of coins was not successful",
        fee: selection.fee,
      );
    }

    // Going back from InputCandidates to BaseInput
    // This could be avoided since buildTransaction will do the exact opposite ?
    final List<BaseInput> selectedBaseInputs = [];
    for (final picked in selection.selected) {
      final pickedTxid = Uint8List.fromList(
        picked.input.prevOut.hash.reversed.toList(),
      ).toHex;
      final pickedVout = picked.input.prevOut.n;
      bool matched = false;
      for (final entry in candidateBaseInputs.entries) {
        final base = entry.value;
        if (base is StandardInput &&
            base.utxo.txid == pickedTxid &&
            base.utxo.vout == pickedVout) {
          selectedBaseInputs.add(base);
          matched = true;
          break;
        }
      }
      if (!matched) {
        throw Exception(
          "Selected input not found among candidates (txid=$pickedTxid"
          " vout=$pickedVout)",
        );
      }
    }

    Logging.instance.d(
      "Optimal selection: picked ${selectedBaseInputs.length} input(s),"
      " inputValue=${selection.inputValue}, fee=${selection.fee},"
      " changeValue=${selection.changeValue},"
      " signedSize=${selection.signedSize}",
    );

    final BigInt inputTotal = selectedBaseInputs.fold(
      BigInt.zero,
      (sum, input) => sum + input.value,
    );

    return _buildTransactionPayingFee(
      txData: txData,
      inputsWithKeys: selectedBaseInputs,
      recipientAddress: recipientAddress,
      recipientAmount: satoshiAmountToSend,
      inputTotal: inputTotal,
      satsPerVByte: satsPerVByte,
      feeRatePerKB: feeRatePerKB,
      minimumFeeAmount: null,
      isSweep: false,
      nextChangeAddress: () async {
        await checkChangeAddressForTransactions();
        return (await getCurrentChangeAddress())!.value;
      },
    );
  }

  Future<List<BaseInput>> addSigningKeys(List<BaseInput> utxosToUse) async {
    // return data
    final List<BaseInput> inputsWithKeys = [];

    try {
      // Populating the addresses to check
      for (var i = 0; i < utxosToUse.length; i++) {
        final input = utxosToUse[i];
        if (input is MwebInput) {
          inputsWithKeys.add(input);
        } else if (input is StandardInput) {
          final derivePathType = cryptoCurrency.addressType(
            address: input.address!,
          );

          inputsWithKeys.add(
            StandardInput(input.utxo, derivePathType: derivePathType),
          );
        } else {
          throw Exception("Unknown input type ${input.runtimeType}");
        }
      }

      if (info.isHardwareWallet) {
        final xpub = info.otherData[WalletInfoKeys.hardwareXpubKey] as String?;
        if (xpub == null || xpub.isEmpty) {
          throw Exception('Hardware wallet missing xpub in otherData');
        }
        final xpubNode = coinlib.HDPublicKey.decode(xpub);

        for (final sd in inputsWithKeys.whereType<StandardInput>()) {
          final address = await mainDB.getAddress(walletId, sd.utxo.address!);
          if (address?.derivationPath != null) {
            final derivPath = address!.derivationPath!.value;
            final idx = derivPath.lastIndexOf("'/");
            if (idx >= 0) {
              sd.key = xpubNode.derivePath(derivPath.substring(idx + 2));
            }
          }
          if (sd.key == null) {
            throw Exception(
              'Failed to derive public key for hardware wallet input',
            );
          }
        }
        return inputsWithKeys;
      }

      final root = await getRootHDNode();

      for (final sd in inputsWithKeys.whereType<StandardInput>()) {
        coinlib.HDPrivateKey? keys;
        final address = await mainDB.getAddress(walletId, sd.utxo.address!);
        if (address?.derivationPath != null) {
          if (address!.subType == AddressSubType.paynymReceive) {
            if (this is PaynymInterface) {
              final code = await (this as PaynymInterface)
                  .paymentCodeStringByKey(address.otherData!);

              final bip47base = await (this as PaynymInterface)
                  .getBip47BaseNode();

              final privateKey = await (this as PaynymInterface)
                  .getPrivateKeyForPaynymReceivingAddress(
                    paymentCodeString: code!,
                    index: address.derivationIndex,
                  );

              keys = coinlib.HDPrivateKey.fromKeyAndChainCode(
                coinlib.ECPrivateKey.fromHex(privateKey.toHex),
                bip47base.chainCode,
              );
            } else {
              throw Exception(
                "$runtimeType tried to fetchBuildTxData for a paynym address"
                " in a non PaynymInterface wallet",
              );
            }
          } else {
            keys = root.derivePath(address.derivationPath!.value);
          }
        }

        if (keys == null) {
          throw Exception(
            "Failed to fetch signing data. Local db corrupt. Rescan wallet.",
          );
        }

        sd.key = keys;
      }

      return inputsWithKeys;
    } catch (e, s) {
      Logging.instance.e("fetchBuildTxData() threw", error: e, stackTrace: s);
      rethrow;
    }
  }

  /// Builds and signs a transaction
  Future<TxData> buildTransaction({
    required TxData txData,
    required List<BaseInput> inputsWithKeys,
  }) async {
    Logging.instance.d("Starting buildTransaction ----------");

    // temp tx data to show in gui while waiting for real data from server
    final List<InputV2> tempInputs = [];
    final List<OutputV2> tempOutputs = [];

    final List<coinlib.Output> prevOuts = [];

    coinlib.Transaction clTx = coinlib.Transaction(
      vExtraData: txData.vExtraData,
      version:
          txData.overrideVersion ??
          (txData.type.isMweb() ? 2 : cryptoCurrency.transactionVersion),
      inputs: [],
      outputs: [],
    );

    // TODO: [prio=high]: check this opt in rbf
    final sequence = this is RbfInterface && (this as RbfInterface).flagOptInRBF
        ? 0xffffffff - 10
        : 0xffffffff - 1;

    bool isMweb = false;
    bool hasNonWitnessInput = false;

    // Add transaction inputs
    for (var i = 0; i < inputsWithKeys.length; i++) {
      final data = inputsWithKeys[i];
      if (data is MwebInput) {
        isMweb = true;
        final address = data.address;

        final addr = await mainDB.getAddress(walletId, address);
        final index = addr!.derivationIndex;

        final input = coinlib.RawInput(
          prevOut: coinlib.OutPoint(
            Uint8List.fromList(
              data.utxo.outputId.toUint8ListFromHex.reversed.toList(),
            ),
            index,
          ),
          scriptSig: Uint8List(0),
        );

        clTx = clTx.addInput(input);

        tempInputs.add(
          InputV2.isarCantDoRequiredInDefaultConstructor(
            scriptSigHex: input.scriptSig.toHex,
            scriptSigAsm: null,
            sequence: sequence,
            outpoint: OutpointV2.isarCantDoRequiredInDefaultConstructor(
              txid: data.utxo.outputId,
              vout: index,
            ),
            addresses: [address],
            valueStringSats: inputsWithKeys[i].value.toString(),
            witness: null,
            innerRedeemScriptAsm: null,
            coinbase: null,
            walletOwns: true,
          ),
        );
      } else if (data is StandardInput) {
        final prevOutput = coinlib.Output.fromAddress(
          BigInt.from(data.utxo.value),
          coinlib.Address.fromString(
            data.utxo.address!,
            cryptoCurrency.networkParams,
          ),
        );

        prevOuts.add(prevOutput);

        final input = standardInputToCoinlibInput(data, sequence: sequence);

        if (input is! coinlib.WitnessInput) {
          hasNonWitnessInput = true;
        }

        clTx = clTx.addInput(input);

        tempInputs.add(
          InputV2.isarCantDoRequiredInDefaultConstructor(
            scriptSigHex: input.scriptSig.toHex,
            scriptSigAsm: null,
            sequence: sequence,
            outpoint: OutpointV2.isarCantDoRequiredInDefaultConstructor(
              txid: data.utxo.txid,
              vout: data.utxo.vout,
            ),
            addresses: data.utxo.address == null ? [] : [data.utxo.address!],
            valueStringSats: data.utxo.value.toString(),
            witness: null,
            innerRedeemScriptAsm: null,
            coinbase: null,
            walletOwns: true,
          ),
        );
      } else {
        throw Exception("Unknown input type: ${inputsWithKeys[i].runtimeType}");
      }
    }

    // Add transaction output
    for (var i = 0; i < txData.recipients!.length; i++) {
      late final coinlib.Address address;

      try {
        address = coinlib.Address.fromString(
          normalizeAddress(txData.recipients![i].address),
          cryptoCurrency.networkParams,
        );
      } catch (_) {
        if (this is FiroWallet) {
          address = EXP2PKHAddress.fromString(
            normalizeAddress(txData.recipients![i].address),
            (cryptoCurrency as Firo).exAddressVersion,
          );
        } else {
          rethrow;
        }
      }
      final coinlib.Output output;
      if (address is coinlib.MwebAddress) {
        isMweb = true;
        output = coinlib.Output.fromProgram(
          txData.recipients![i].amount.raw,
          address.program,
        );
      } else {
        output = coinlib.Output.fromAddress(
          txData.recipients![i].amount.raw,
          address,
        );
      }

      clTx = clTx.addOutput(output);

      tempOutputs.add(
        OutputV2.isarCantDoRequiredInDefaultConstructor(
          scriptPubKeyHex: "000000",
          valueStringSats: txData.recipients![i].amount.raw.toString(),
          addresses: [txData.recipients![i].address.toString()],
          walletOwns:
              (await mainDB.isar.addresses
                  .where()
                  .walletIdEqualTo(walletId)
                  .filter()
                  .valueEqualTo(txData.recipients![i].address)
                  .valueProperty()
                  .findFirst()) !=
              null,
        ),
      );
    }

    // Add OP_RETURN output if provided (for Rosen Bridge and other protocols)
    // Currently only supported for Firo
    if (cryptoCurrency is Firo &&
        txData.opReturnData != null &&
        txData.opReturnData!.isNotEmpty) {
      try {
        final opReturnBytes = txData.opReturnData!.toUint8ListFromHex;

        // Validate OP_RETURN size (Bitcoin/Firo limit is 80 bytes)
        if (opReturnBytes.length > 80) {
          throw Exception(
            "OP_RETURN data exceeds 80 byte limit: ${opReturnBytes.length} bytes",
          );
        }

        // Encode push data: OP_PUSHDATA1 (0x4c) for 76-80 bytes, direct length otherwise
        final pushData = opReturnBytes.length <= 75
            ? Uint8List.fromList([opReturnBytes.length, ...opReturnBytes])
            : Uint8List.fromList([
                0x4c,
                opReturnBytes.length,
                ...opReturnBytes,
              ]);

        final opReturnScript = Uint8List.fromList([
          0x6a, // OP_RETURN opcode
          ...pushData,
        ]);

        final opReturnOutput = coinlib.Output.fromScriptBytes(
          BigInt.zero, // OP_RETURN outputs have 0 value
          opReturnScript,
        );

        clTx = clTx.addOutput(opReturnOutput);

        Logging.instance.i(
          "Added OP_RETURN output with ${opReturnBytes.length} bytes of data",
        );

        tempOutputs.add(
          OutputV2.isarCantDoRequiredInDefaultConstructor(
            scriptPubKeyHex: opReturnScript.toHex,
            valueStringSats: "0",
            addresses: [],
            walletOwns: false,
          ),
        );
      } catch (e, s) {
        Logging.instance.e(
          "Failed to add OP_RETURN output",
          error: e,
          stackTrace: s,
        );
        throw Exception("Invalid OP_RETURN data: $e");
      }
    }
    if (isMweb) {
      if (hasNonWitnessInput) {
        throw Exception("Found non witness input in mweb tx");
      }
    }

    // Hardware wallet branch: construct PSBT instead of signing locally.
    if (info.isHardwareWallet) {
      final masterFpHex =
          info.otherData[WalletInfoKeys.hardwareMasterFingerprintKey]
              as String?;
      if (masterFpHex == null || masterFpHex.isEmpty) {
        throw Exception('Hardware wallet missing master fingerprint');
      }
      final masterFingerprint = Uint8List.fromList(
        List.generate(
          masterFpHex.length ~/ 2,
          (i) => int.parse(masterFpHex.substring(i * 2, i * 2 + 2), radix: 16),
        ),
      );

      final psbtInputs = <PsbtInput>[];
      for (var i = 0; i < inputsWithKeys.length; i++) {
        if (inputsWithKeys[i] is! StandardInput) {
          throw Exception('Hardware wallet PSBT only supports standard inputs');
        }
        final data = inputsWithKeys[i] as StandardInput;
        final txid = Uint8List.fromList(
          data.utxo.txid.toUint8ListFromHex.reversed.toList(),
        );
        final pubKey = Uint8List.fromList(data.key!.publicKey.data.toList());
        final pubKeyHash = coinlib.hash160(pubKey);
        final scriptPubKey = Uint8List.fromList([0x00, 0x14, ...pubKeyHash]);

        // A SegWit witness UTXO alone does not authenticate the claimed fee.
        // Fetch and verify the full parent before presenting it to Ledger.
        final parent = await fetchAuthenticatedTransaction(data.utxo.txid);
        if (data.utxo.vout < 0 || data.utxo.vout >= parent.outputs.length) {
          throw const FormatException(
            "Hardware wallet input output index is invalid",
          );
        }
        final fundingOutput = parent.outputs[data.utxo.vout];
        if (fundingOutput.value != BigInt.from(data.utxo.value) ||
            !listEquals(fundingOutput.scriptPubKey, scriptPubKey)) {
          throw const FormatException(
            "Hardware wallet input does not match its parent transaction",
          );
        }

        final address = await mainDB.getAddress(walletId, data.utxo.address!);
        final derivPath = _parseBip32Path(address!.derivationPath!.value);

        psbtInputs.add(
          PsbtInput(
            txid: txid,
            vout: data.utxo.vout,
            previousTransaction: parent.toBytes(),
            sequence: sequence,
            value: data.utxo.value,
            scriptPubKey: scriptPubKey,
            derivationPath: derivPath,
            publicKey: pubKey,
          ),
        );
      }

      final xpub = info.otherData[WalletInfoKeys.hardwareXpubKey] as String;
      final xpubNode = coinlib.HDPublicKey.decode(xpub);

      final psbtOutputs = <PsbtOutput>[];
      for (var i = 0; i < txData.recipients!.length; i++) {
        final addr = coinlib.Address.fromString(
          normalizeAddress(txData.recipients![i].address),
          cryptoCurrency.networkParams,
        );
        final outputScript = Uint8List.fromList(addr.program.script.compiled);
        final isChange = tempOutputs[i].walletOwns;

        List<int>? outputDerivPath;
        Uint8List? outputPubKey;
        if (isChange) {
          final changeAddr = await mainDB.getAddress(
            walletId,
            txData.recipients![i].address,
          );
          if (changeAddr?.derivationPath != null) {
            outputDerivPath = _parseBip32Path(
              changeAddr!.derivationPath!.value,
            );
            final idx = changeAddr.derivationPath!.value.lastIndexOf("'/");
            if (idx >= 0) {
              outputPubKey = Uint8List.fromList(
                xpubNode
                    .derivePath(
                      changeAddr.derivationPath!.value.substring(idx + 2),
                    )
                    .publicKey
                    .data
                    .toList(),
              );
            }
          }
        }

        psbtOutputs.add(
          PsbtOutput(
            value: txData.recipients![i].amount.raw.toInt(),
            scriptPubKey: outputScript,
            isChange: isChange,
            derivationPath: outputDerivPath,
            publicKey: outputPubKey,
          ),
        );
      }

      final builder = PsbtBuilder(
        masterFingerprint: masterFingerprint,
        inputs: psbtInputs,
        outputs: psbtOutputs,
        txVersion: txData.overrideVersion ?? cryptoCurrency.transactionVersion,
      );
      final psbtBase64 = builder.buildLedger();

      Logging.instance.d(
        'Hardware wallet PSBT constructed '
        '(${psbtInputs.length} inputs, '
        '${psbtOutputs.length} outputs)',
      );

      return txData.copyWith(
        otherData: jsonEncode({'psbt': psbtBase64}),
        vSize: clTx.vSize(),
        tempTx: TransactionV2(
          walletId: walletId,
          blockHash: null,
          hash: '',
          txid: '',
          height: null,
          timestamp: DateTime.timestamp().millisecondsSinceEpoch ~/ 1000,
          inputs: List.unmodifiable(tempInputs),
          outputs: List.unmodifiable(tempOutputs),
          version: clTx.version,
          type:
              tempOutputs
                      .map((e) => e.walletOwns)
                      .fold(true, (p, e) => p &= e) &&
                  txData.paynymAccountLite == null
              ? TransactionType.sentToSelf
              : TransactionType.outgoing,
          subType: TransactionSubType.none,
          otherData: null,
        ),
      );
    }

    try {
      // Sign the transaction accordingly
      for (var i = 0; i < inputsWithKeys.length; i++) {
        final data = inputsWithKeys[i];

        if (data is MwebInput) {
          // do nothing
        } else if (data is StandardInput) {
          final value = BigInt.from(data.utxo.value);
          final key = data.key!.privateKey!;
          if (clTx.inputs[i] is coinlib.TaprootKeyInput) {
            final taproot = coinlib.Taproot(internalKey: data.key!.publicKey);

            clTx = clTx.signTaproot(
              inputN: i,
              key: taproot.tweakPrivateKey(key),
              prevOuts: prevOuts,
            );
          } else if (clTx.inputs[i] is coinlib.LegacyWitnessInput) {
            clTx = clTx.signLegacyWitness(inputN: i, key: key, value: value);
          } else if (clTx.inputs[i] is coinlib.LegacyInput) {
            clTx = clTx.signLegacy(inputN: i, key: key);
          } else if (clTx.inputs[i] is coinlib.TaprootSingleScriptSigInput) {
            clTx = clTx.signTaprootSingleScriptSig(
              inputN: i,
              key: key,
              prevOuts: prevOuts,
            );
          } else {
            throw Exception(
              "Unable to sign input of type ${clTx.inputs[i].runtimeType}",
            );
          }
        } else {
          throw Exception(
            "Unknown input type: ${inputsWithKeys[i].runtimeType}",
          );
        }
      }
    } catch (e, s) {
      Logging.instance.e(
        "Caught exception while signing transaction: ",
        error: e,
        stackTrace: s,
      );
      rethrow;
    }

    return txData.copyWith(
      raw: clTx.toHex(),
      // dirty shortcut for peercoin's weirdness
      vSize: this is PeercoinWallet ? clTx.size : clTx.vSize(),
      tempTx: txData.type == TxType.mwebPegIn
          ? null
          : txData.type.isMweb()
          ? TransactionV2(
              walletId: walletId,
              blockHash: null,
              hash: clTx.hashHex,
              txid: clTx.txid,
              height: null,
              timestamp: DateTime.timestamp().millisecondsSinceEpoch ~/ 1000,
              inputs: List.unmodifiable(tempInputs),
              outputs: List.unmodifiable(tempOutputs),
              version: clTx.version,
              type: TransactionType.outgoing,
              subType: TransactionSubType.mweb,
              otherData: null,
            )
          : TransactionV2(
              walletId: walletId,
              blockHash: null,
              hash: clTx.hashHex,
              txid: clTx.txid,
              height: null,
              timestamp: DateTime.timestamp().millisecondsSinceEpoch ~/ 1000,
              inputs: List.unmodifiable(tempInputs),
              outputs: List.unmodifiable(tempOutputs),
              version: clTx.version,
              type:
                  tempOutputs
                          .map((e) => e.walletOwns)
                          .fold(true, (p, e) => p &= e) &&
                      txData.paynymAccountLite == null
                  ? TransactionType.sentToSelf
                  : TransactionType.outgoing,
              subType: TransactionSubType.none,
              otherData: null,
            ),
    );
  }

  Future<int> fetchChainHeight({int retries = 1}) async {
    try {
      // Ensure server version is initialized and genesis hash is checked.
      if (_serverVersion == null) {
        await _initializeServerVersionAndCheckGenesisHash();
      }

      // The network restriction the shared header subscription enforced.
      if (prefs.useTor) {
        if (electrumXClient.netType == TorPlainNetworkOption.clear) {
          throw Exception(
            "Non-TOR only client for ${cryptoCurrency.identifier} found.",
          );
        }
      } else if (electrumXClient.netType == TorPlainNetworkOption.tor) {
        throw Exception(
          "TOR only client for ${cryptoCurrency.identifier} found.",
        );
      }

      final tip = await electrumXClient.getBlockHeadTip();
      return tip["height"] as int;
    } catch (e, s) {
      if (retries > 0) {
        retries--;
        await electrumXClient.checkElectrumAdapter();
        return await fetchChainHeight(retries: retries);
      }
      Logging.instance.e(
        "Exception rethrown in fetchChainHeight\nError: $e\nStack trace: $s",
        error: e,
        stackTrace: s,
      );
      // completer.completeError(e, s);
      // return Future.error(e, s);
      rethrow;
    }
  }

  Future<int> fetchTxCount({required String addressScriptHash}) async {
    final transactions = await electrumXClient.getHistory(
      scripthash: addressScriptHash,
    );
    return transactions.length;
  }

  /// Should return a list of tx counts matching the list of addresses given
  Future<List<int>> fetchTxCountBatched({
    required List<String> addresses,
  }) async {
    try {
      final response = await electrumXClient.getBatchHistory(
        args: addresses
            .map((e) => [cryptoCurrency.addressToScriptHash(address: e)])
            .toList(growable: false),
      );

      final List<int> result = [];
      for (final entry in response) {
        result.add(entry.length);
      }
      return result;
    } catch (e, s) {
      Logging.instance.e(
        "Exception rethrown in _getBatchTxCount(address: $addresses: ",
        error: e,
        stackTrace: s,
      );
      rethrow;
    }
  }

  Future<ElectrumXNode> _getCurrentElectrumXNode() async {
    final node = getCurrentNode();

    return ElectrumXNode(
      address: node.host,
      port: node.port,
      name: node.name,
      useSSL: node.useSSL,
      trustedCertificatePem: node.trustedCertificatePem,
      id: node.id,
      torEnabled: node.torEnabled,
      clearnetEnabled: node.clearnetEnabled,
    );
  }

  Future<void> updateElectrumX() async {
    final failovers = nodeService
        .failoverNodesFor(currency: cryptoCurrency)
        .map(
          (e) => ElectrumXNode(
            address: e.host,
            port: e.port,
            name: e.name,
            id: e.id,
            useSSL: e.useSSL,
            trustedCertificatePem: e.trustedCertificatePem,
            torEnabled: e.torEnabled,
            clearnetEnabled: e.clearnetEnabled,
          ),
        )
        .toList();

    final newNode = await _getCurrentElectrumXNode();
    ElectrumXClient? previous;
    try {
      previous = electrumXClient;
    } catch (e) {
      // Not initialized: this happens every first time the wallet is opened.
      if (!e.toString().contains("initialized")) rethrow;
    }
    // Replace before closing, so an overlapping update closes this client
    // instead of overwriting it while it is still open.
    electrumXClient = ElectrumXClient.from(
      node: newNode,
      prefs: prefs,
      failovers: failovers,
      cryptoCurrency: cryptoCurrency,
    );
    electrumXCachedClient = CachedElectrumXClient.from(
      electrumXClient: electrumXClient,
    );
    try {
      await previous?.closeAdapter();
    } catch (e, s) {
      Logging.instance.e(
        "Error closing electrumXClient",
        error: e,
        stackTrace: s,
      );
    }
  }

  @override
  Future<void> exit() async {
    await super.exit();
    // This wallet no longer syncs. Its connection closes once a refresh in
    // progress ends; the client reconnects if the wallet is opened again.
    unawaited(releaseConnectionWhenIdle());
  }

  @visibleForTesting
  Future<void> releaseConnectionWhenIdle() async {
    try {
      await refreshMutex.protect(() async {});
      if (!shouldAutoSync) await electrumXClient.disconnect();
    } catch (e, s) {
      Logging.instance.w(
        "Releasing the Electrum connection of $walletId",
        error: e,
        stackTrace: s,
      );
    }
  }

  //============================================================================

  Future<({List<Address> addresses, int index})> checkGapsBatched(
    int txCountBatchSize,
    coinlib.HDKey node,
    DerivePathType type,
    int chain,
  ) async {
    final List<Address> addressArray = [];
    int gapCounter = 0;
    int highestIndexWithHistory = -1;

    for (
      int index = 0;
      gapCounter < cryptoCurrency.maxUnusedAddressGap;
      index += txCountBatchSize
    ) {
      Logging.instance.d(
        "index: $index, \t GapCounter $chain ${type.name}: $gapCounter",
      );

      final List<String> txCountCallArgs = [];

      for (int j = 0; j < txCountBatchSize; j++) {
        final derivePath = cryptoCurrency.constructDerivePath(
          derivePathType: type,
          chain: chain,
          index: index + j,
        );

        final coinlib.HDKey keys;
        if (isViewOnly) {
          final idx = derivePath.lastIndexOf("'/");
          final path = derivePath.substring(idx + 2);
          keys = node.derivePath(path);
        } else {
          keys = node.derivePath(derivePath);
        }

        final addressData = cryptoCurrency.getAddressForPublicKey(
          publicKey: keys.publicKey,
          derivePathType: type,
        );

        final addressString = convertAddressString(
          addressData.address.toString(),
        );

        final address = Address(
          walletId: walletId,
          value: addressString,
          publicKey: keys.publicKey.data,
          type: addressData.addressType,
          derivationIndex: index + j,
          derivationPath: isViewOnly
              ? null
              : (DerivationPath()..value = derivePath),
          subType: chain == 0
              ? AddressSubType.receiving
              : AddressSubType.change,
        );

        addressArray.add(address);

        txCountCallArgs.add(addressString);
      }

      // get address tx counts
      final counts = await fetchTxCountBatched(addresses: txCountCallArgs);

      // check and add appropriate addresses
      for (int k = 0; k < txCountBatchSize; k++) {
        final count = counts[k];

        if (count > 0) {
          // update highest
          highestIndexWithHistory = index + k;

          // reset counter
          gapCounter = 0;
        }

        // increase counter when no tx history found
        if (count == 0) {
          gapCounter++;
        }
      }
      // // cache all the transactions while waiting for the current function to finish.
      // unawaited(getTransactionCacheEarly(addressArray));
    }
    return (index: highestIndexWithHistory, addresses: addressArray);
  }

  Future<({List<Address> addresses, int index})> checkGapsLinearly(
    coinlib.HDKey node,
    DerivePathType type,
    int chain,
  ) async {
    final List<Address> addressArray = [];
    int gapCounter = 0;
    int index = 0;
    int highestIndexWithHistory = -1;

    for (; gapCounter < cryptoCurrency.maxUnusedAddressGap; index++) {
      Logging.instance.d(
        "index: $index, \t GapCounter chain=$chain ${type.name}: $gapCounter",
      );

      final derivePath = cryptoCurrency.constructDerivePath(
        derivePathType: type,
        chain: chain,
        index: index,
      );

      final coinlib.HDKey keys;
      if (isViewOnly) {
        final idx = derivePath.lastIndexOf("'/");
        final path = derivePath.substring(idx + 2);
        keys = node.derivePath(path);
      } else {
        keys = node.derivePath(derivePath);
      }

      final addressData = cryptoCurrency.getAddressForPublicKey(
        publicKey: keys.publicKey,
        derivePathType: type,
      );

      final addressString = convertAddressString(
        addressData.address.toString(),
      );

      final address = Address(
        walletId: walletId,
        value: addressString,
        publicKey: keys.publicKey.data,
        type: addressData.addressType,
        derivationIndex: index,
        derivationPath: isViewOnly
            ? null
            : (DerivationPath()..value = derivePath),
        subType: chain == 0 ? AddressSubType.receiving : AddressSubType.change,
      );

      // get address tx count
      final count = await fetchTxCount(
        addressScriptHash: cryptoCurrency.addressToScriptHash(
          address: address.value,
        ),
      );

      addressArray.add(address);

      // check and add appropriate addresses
      if (count > 0) {
        highestIndexWithHistory = index;
        // reset counter
        gapCounter = 0;
        // add info to derivations
      } else {
        // increase counter when no tx history found
        gapCounter++;
      }
    }

    return (addresses: addressArray, index: highestIndexWithHistory);
  }

  Future<List<Map<String, dynamic>>> fetchHistory(
    Iterable<String> allAddresses,
  ) async {
    try {
      final List<Map<String, dynamic>> allTxHashes = [];

      if (await serverCanBatch) {
        final Map<int, List<List<dynamic>>> batches = {};
        final Map<int, List<String>> batchIndexToAddressListMap = {};
        const batchSizeMax = 100;
        int batchNumber = 0;
        for (int i = 0; i < allAddresses.length; i++) {
          batches[batchNumber] ??= [];
          batchIndexToAddressListMap[batchNumber] ??= [];

          final address = allAddresses.elementAt(i);
          final scriptHash = cryptoCurrency.addressToScriptHash(
            address: address,
          );
          batches[batchNumber]!.add([scriptHash]);
          batchIndexToAddressListMap[batchNumber]!.add(address);
          if (i % batchSizeMax == batchSizeMax - 1) {
            batchNumber++;
          }
        }

        for (int i = 0; i < batches.length; i++) {
          final response = await electrumXClient.getBatchHistory(
            args: batches[i]!,
          );
          for (int j = 0; j < response.length; j++) {
            final entry = response[j];
            for (int k = 0; k < entry.length; k++) {
              entry[k]["address"] = batchIndexToAddressListMap[i]![j];
              // if (!allTxHashes.contains(entry[j])) {
              allTxHashes.add(entry[k]);
              // }
            }
          }
        }
      } else {
        for (int i = 0; i < allAddresses.length; i++) {
          final addressString = allAddresses.elementAt(i);
          final scriptHash = cryptoCurrency.addressToScriptHash(
            address: addressString,
          );

          final response = await electrumXClient.getHistory(
            scripthash: scriptHash,
          );

          for (int j = 0; j < response.length; j++) {
            response[j]["address"] = addressString;
            if (!allTxHashes.contains(response[j])) {
              allTxHashes.add(response[j]);
            }
          }
        }
      }

      return allTxHashes;
    } catch (e, s) {
      Logging.instance.e(
        "$runtimeType._fetchHistory: ",
        error: e,
        stackTrace: s,
      );
      rethrow;
    }
  }

  /// The size of pending spend [txid], from the raw bytes the server returns
  /// for it, once those bytes are proven to be a transaction this wallet
  /// signed with the stored [inputs] and [outputs], and for p2pkh inputs
  /// the amounts match the parent transactions. Null if not. Network
  /// errors propagate. Transaction records are not touched. The spend is
  /// always fetched from the server, never from the cache.
  Future<RawTransactionSize?> verifyPendingSpend({
    required String txid,
    required List<InputV2> inputs,
    required List<OutputV2> outputs,
  }) async {
    try {
      return await fetchAndVerifyOwnedInputSignatures(
        txid: txid,
        rawTxHex: await _fetchRawTransactionHexFromServer(txid),
        inputs: inputs,
        outputs: outputs,
        network: cryptoCurrency.networkParams,
        allowMweb: this is MwebInterface,
        legacyTimestamp: cryptoCurrency.legacyTransactionTimestamp,
        fetchRawTransaction: _fetchRawTransactionHex,
      );
    } on UnauthenticatedTransaction catch (e) {
      Logging.instance.w("Could not authenticate pending spend $txid: $e");
      return null;
    }
  }

  /// Drops any stored copy of [txid]. A pending spend the server cannot prove
  /// this wallet signed may be one it made up, so it is not kept. It is picked
  /// up again on a later refresh if the bytes then verify.
  Future<void> deleteUnverifiedTransaction(String txid) => mainDB.isar.writeTxn(
    () => mainDB.isar.transactionV2s
        .where()
        .txidWalletIdEqualTo(txid, walletId)
        .deleteAll(),
  );

  /// The raw hex of [txid] from the server, never from the cache.
  Future<String> _fetchRawTransactionHexFromServer(String txid) async {
    final response = await electrumXClient.getTransaction(
      txHash: txid,
      verbose: false,
    );
    final rawTx = response["rawtx"];
    return rawTx is String ? rawTx : "";
  }

  /// The raw hex of [txid], from the authenticated cache when present.
  Future<String> _fetchRawTransactionHex(String txid) async {
    final cached = await electrumXCachedClient.getAuthenticatedRawTransaction(
      txHash: txid,
      cryptoCurrency: cryptoCurrency,
    );
    return cached ?? await _fetchRawTransactionHexFromServer(txid);
  }

  /// Fetches [txid] and checks that the bytes hash to it. They are cached
  /// only once [confirmations] is past the threshold the decoded transaction
  /// cache uses: a reorg cannot change bytes the txid commits to, but an
  /// unconfirmed transaction can be replaced, so it is not kept.
  Future<coinlib.Transaction> fetchAuthenticatedTransaction(
    String txid, {
    int? confirmations,
  }) async {
    final cached = await electrumXCachedClient.getAuthenticatedRawTransaction(
      txHash: txid,
      cryptoCurrency: cryptoCurrency,
    );
    final rawTxHex = cached ?? await _fetchRawTransactionHexFromServer(txid);
    final tx = parseAuthenticatedTransaction(
      txid: txid,
      rawTxHex: rawTxHex,
      legacyTimestamp: cryptoCurrency.legacyTransactionTimestamp,
    );
    if (cached == null &&
        confirmations != null &&
        confirmations > CachedElectrumXClient.minCacheConfirms) {
      await electrumXCachedClient.putAuthenticatedRawTransaction(
        txHash: txid,
        rawTxHex: rawTxHex,
        cryptoCurrency: cryptoCurrency,
      );
    }
    return tx;
  }

  /// The output funding p2pkh coin [txid]:[vout], read from the authenticated
  /// parent transaction. The legacy signature hash does not commit to the
  /// amount, so a server could otherwise lie about a coin's value and have
  /// the wallet overpay the fee. Null when [address] is not p2pkh or the
  /// parser cannot read this coin's transactions. [address] is as the server
  /// reports it, so it is normalised first (cashaddr for Bitcoin Cash and
  /// eCash). [confirmations] decides whether the parent is cached.
  ///
  /// Throws [UnauthenticatedTransaction] when the parent cannot be verified
  /// or its output does not pay [address]. Network errors propagate.
  Future<coinlib.Output?> authenticatedP2pkhOutput({
    required String txid,
    required int vout,
    required String? address,
    required int? confirmations,
  }) async {
    if (!cryptoCurrency.hasBitcoinTransactionLayout || address == null) {
      return null;
    }
    final normalized = normalizeAddress(address);
    if (!isP2pkhAddress(normalized, cryptoCurrency.networkParams)) {
      return null;
    }
    final parent = await fetchAuthenticatedTransaction(
      txid,
      confirmations: confirmations,
    );
    if (vout >= parent.outputs.length) {
      throw UnauthenticatedTransaction("Output $vout of $txid missing");
    }
    final output = parent.outputs[vout];
    if (!scriptPaysTo(
      normalized,
      output.scriptPubKey,
      cryptoCurrency.networkParams,
    )) {
      throw UnauthenticatedTransaction(
        "Output $vout of $txid does not pay $address",
      );
    }
    return output;
  }

  /// The reason to block a coin whose parent could not be verified. The coin
  /// is kept with the server's values, visible but never spent, so one bad
  /// parent does not stop the rest of the coins from refreshing.
  static const unverifiedCoinReason = "Could not verify this coin's value";

  Future<UTXO> parseUTXO({required Map<String, dynamic> jsonUTXO}) async {
    final txn = await electrumXCachedClient.getTransaction(
      txHash: jsonUTXO["tx_hash"] as String,
      verbose: true,
      cryptoCurrency: cryptoCurrency,
    );

    final inputs = txn["vin"] as List? ?? [];
    final isCoinbase = inputs.any((e) => (e as Map?)?["coinbase"] != null);

    final vout = jsonUTXO["tx_pos"] as int;

    final outputs = txn["vout"] as List;
    final mwebPegoutMaturity = cryptoCurrency.mwebPegoutMaturity;
    final isMwebPegout =
        mwebPegoutMaturity != null && isMwebPegoutOutput(outputs, vout);

    String? scriptPubKey;
    String? utxoOwnerAddress;
    // get UTXO owner address
    for (final output in outputs) {
      if (output["n"] == vout) {
        scriptPubKey = output["scriptPubKey"]?["hex"] as String?;
        utxoOwnerAddress =
            output["scriptPubKey"]?["addresses"]?[0] as String? ??
            output["scriptPubKey"]?["address"] as String?;
      }
    }

    int value = jsonUTXO["value"] as int;
    final utxoTxid = txn["txid"] as String;
    String? unverifiedReason;
    try {
      final authenticated = await authenticatedP2pkhOutput(
        txid: utxoTxid,
        vout: vout,
        address: utxoOwnerAddress,
        confirmations: txn["confirmations"] as int?,
      );
      if (authenticated != null) {
        final authenticatedValue = authenticated.value.toInt();
        final authenticatedScript = coinlib.bytesToHex(
          authenticated.scriptPubKey,
        );
        if (authenticatedValue != value ||
            authenticatedScript != scriptPubKey?.toLowerCase()) {
          Logging.instance.w(
            "Server misreported coin $utxoTxid:$vout as $value with script "
            "$scriptPubKey; using $authenticatedValue and $authenticatedScript",
          );
        }
        value = authenticatedValue;
        scriptPubKey = authenticatedScript;
      }
    } on UnauthenticatedTransaction catch (e) {
      Logging.instance.w("Could not verify coin $utxoTxid:$vout: $e");
      unverifiedReason = ElectrumXInterface.unverifiedCoinReason;
    }

    final checkBlockResult = await checkBlockUTXO(
      jsonUTXO,
      scriptPubKey,
      txn,
      utxoOwnerAddress,
    );

    final utxo = UTXO(
      walletId: walletId,
      txid: txn["txid"] as String,
      vout: vout,
      value: value,
      name: checkBlockResult.utxoLabel ?? "",
      isBlocked: unverifiedReason != null || checkBlockResult.blocked,
      blockedReason: unverifiedReason ?? checkBlockResult.blockedReason,
      isCoinbase:
          txn["is_coinbase"] as bool? ??
          txn["is-coinbase"] as bool? ??
          txn["iscoinbase"] as bool? ??
          isCoinbase,
      blockHash: txn["blockhash"] as String?,
      blockHeight: jsonUTXO["height"] as int?,
      blockTime: txn["blocktime"] as int?,
      address: utxoOwnerAddress,
      otherData: isMwebPegout
          ? jsonEncode({
              UTXOOtherDataKeys.mwebPegoutMaturity: mwebPegoutMaturity,
            })
          : null,
    );

    return utxo;
  }

  //============================================================================

  @override
  Future<void> updateChainHeight() async {
    final height = await fetchChainHeight();
    await info.updateCachedChainHeight(newHeight: height, isar: mainDB.isar);
  }

  @override
  Future<bool> pingCheck() async {
    try {
      final result = await electrumXClient.ping();
      return result;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> updateNode() async {
    await updateElectrumX();
  }

  FeeObject? _cachedFees;

  @override
  Future<FeeObject> get fees async {
    try {
      const int f = 1, m = 5, s = 20;

      final fast = await electrumXClient.estimateFee(blocks: f);
      final medium = await electrumXClient.estimateFee(blocks: m);
      final slow = await electrumXClient.estimateFee(blocks: s);

      final feeObject = FeeObject(
        numberOfBlocksFast: f,
        numberOfBlocksAverage: m,
        numberOfBlocksSlow: s,
        fast: Amount.fromDecimal(
          fast,
          fractionDigits: info.coin.fractionDigits,
        ).raw,
        medium: Amount.fromDecimal(
          medium,
          fractionDigits: info.coin.fractionDigits,
        ).raw,
        slow: Amount.fromDecimal(
          slow,
          fractionDigits: info.coin.fractionDigits,
        ).raw,
      );

      Logging.instance.d("fetched fees: $feeObject");
      _cachedFees = feeObject;
      return _cachedFees!;
    } catch (e, s) {
      Logging.instance.e(
        "Exception rethrown from _getFees(): $e\nStack trace: $s",
        error: e,
        stackTrace: s,
      );
      if (_cachedFees == null) {
        rethrow;
      } else {
        return _cachedFees!;
      }
    }
  }

  @override
  Future<Amount> estimateFeeFor(Amount amount, BigInt feeRate) async {
    final available = info.cachedBalance.spendable;
    final utxos = _spendableUTXOs(await mainDB.getUTXOs(walletId).findAll());

    if (available == amount) {
      return amount - (await _sweepAllEstimate(feeRate, utxos));
    } else if (amount <= Amount.zero || amount > available) {
      return roughFeeEstimate(1, 2, feeRate);
    }

    Amount runningBalance = Amount(
      rawValue: BigInt.zero,
      fractionDigits: info.coin.fractionDigits,
    );
    int inputCount = 0;
    for (final output in utxos) {
      if (!output.isBlocked) {
        runningBalance += Amount(
          rawValue: BigInt.from(output.value),
          fractionDigits: info.coin.fractionDigits,
        );
        inputCount++;
        if (runningBalance > amount) {
          break;
        }
      }
    }

    final oneOutPutFee = roughFeeEstimate(inputCount, 1, feeRate);
    final twoOutPutFee = roughFeeEstimate(inputCount, 2, feeRate);

    if (runningBalance - amount > oneOutPutFee) {
      if (runningBalance - amount > oneOutPutFee + cryptoCurrency.dustLimit) {
        final change = runningBalance - amount - twoOutPutFee;
        if (change > cryptoCurrency.dustLimit &&
            runningBalance - amount - change == twoOutPutFee) {
          return runningBalance - amount - change;
        } else {
          return runningBalance - amount;
        }
      } else {
        return runningBalance - amount;
      }
    } else if (runningBalance - amount == oneOutPutFee) {
      return oneOutPutFee;
    } else {
      return twoOutPutFee;
    }
  }

  @override
  Future<void> checkReceivingAddressForTransactions() async {
    if (isViewOnly &&
        (viewOnlyType == ViewOnlyWalletType.addressOnly ||
            viewOnlyType == ViewOnlyWalletType.spark)) {
      return;
    }

    if (info.otherData[WalletInfoKeys.reuseAddress] == true) {
      try {
        throw Exception();
      } catch (_, s) {
        Logging.instance.e(
          "checkReceivingAddressForTransactions called but reuse address flag set: $s",
          error: e,
          stackTrace: s,
        );
      }
    }

    try {
      final currentReceiving = await getCurrentReceivingAddress();

      final bool needsGenerate;
      if (currentReceiving == null) {
        // no addresses in db yet for some reason.
        // Should not happen at this point...

        needsGenerate = true;
      } else {
        final txCount = await fetchTxCount(
          addressScriptHash: cryptoCurrency.addressToScriptHash(
            address: currentReceiving.value,
          ),
        );
        needsGenerate = txCount > 0 || currentReceiving.derivationIndex < 0;
      }

      if (needsGenerate) {
        await generateNewReceivingAddress();

        // TODO: [prio=low] Make sure we scan all addresses but only show one.
        if (info.otherData[WalletInfoKeys.reuseAddress] != true) {
          // TODO: get rid of this? Could cause problems (long loading/infinite loop or something)
          // keep checking until address with no tx history is set as current
          await checkReceivingAddressForTransactions();
        }
      } else if (!isViewOnly &&
          info.otherData[WalletInfoKeys.reuseAddress] != true) {
        await _checkOtherReceivingAddressesForTransactions();
      }
    } catch (e, s) {
      Logging.instance.e(
        "Exception rethrown from _checkReceivingAddressForTransactions"
        "($cryptoCurrency): $e\n$s",
      );
      rethrow;
    }
  }

  /// Does for the other supported derivation paths what
  /// [checkReceivingAddressForTransactions] does for the main one: while the
  /// latest saved receiving address has history, the next one is generated
  /// and saved. A path without a saved receiving address is left alone.
  Future<void> _checkOtherReceivingAddressesForTransactions() async {
    for (final type in cryptoCurrency.supportedDerivationPathTypes) {
      final addressType = type.getAddressType();

      // Saved addresses are looked up by address type, so a path that shares
      // the main address type (bch44, eCash44) cannot be told apart here.
      if (addressType == info.mainAddressType) continue;

      while (true) {
        final current = await mainDB.isar.addresses
            .where()
            .walletIdEqualTo(walletId)
            .filter()
            .typeEqualTo(addressType)
            .subTypeEqualTo(AddressSubType.receiving)
            .sortByDerivationIndexDesc()
            .findFirst();
        if (current == null) break;

        final txCount = await fetchTxCount(
          addressScriptHash: cryptoCurrency.addressToScriptHash(
            address: current.value,
          ),
        );
        if (txCount == 0) break;

        await mainDB.updateOrPutAddresses([
          await generateNextReceivingAddress(derivePathType: type),
        ]);
      }
    }
  }

  @override
  Future<void> checkChangeAddressForTransactions() async {
    if (isViewOnly &&
        (viewOnlyType == ViewOnlyWalletType.addressOnly ||
            viewOnlyType == ViewOnlyWalletType.spark)) {
      return;
    }

    if (info.otherData[WalletInfoKeys.reuseAddress] == true) {
      try {
        throw Exception();
      } catch (_, s) {
        Logging.instance.e(
          "checkChangeAddressForTransactions called but reuse address flag set: $s",
          error: e,
          stackTrace: s,
        );
      }
    }

    try {
      final currentChange = await getCurrentChangeAddress();

      final bool needsGenerate;
      if (currentChange == null) {
        // no addresses in db yet for some reason.
        // Should not happen at this point...

        needsGenerate = true;
      } else {
        final txCount = await fetchTxCount(
          addressScriptHash: cryptoCurrency.addressToScriptHash(
            address: currentChange.value,
          ),
        );
        needsGenerate = txCount > 0 || currentChange.derivationIndex < 0;
      }

      if (needsGenerate) {
        await generateNewChangeAddress();

        // TODO: get rid of this? Could cause problems (long loading/infinite loop or something)
        // keep checking until address with no tx history is set as current
        await checkChangeAddressForTransactions();
      }
    } catch (e, s) {
      Logging.instance.e(
        "Exception rethrown from _checkChangeAddressForTransactions"
        "($cryptoCurrency): $e\n$s",
      );
      rethrow;
    }
  }

  @override
  Future<void> recover({required bool isRescan}) async {
    if (isViewOnly) {
      await recoverViewOnly(isRescan: isRescan);
      return;
    }

    final root = await getRootHDNode();

    final List<Future<({int index, List<Address> addresses})>> receiveFutures =
        [];
    final List<Future<({int index, List<Address> addresses})>> changeFutures =
        [];

    const receiveChain = 0;
    const changeChain = 1;

    const txCountBatchSize = 12;

    try {
      await refreshMutex.protect(() async {
        if (isRescan) {
          // clear cache
          await electrumXCachedClient.clearSharedTransactionCache(
            cryptoCurrency: info.coin,
          );
          // clear blockchain info
          await mainDB.deleteWalletBlockchainData(walletId);
        }

        // receiving addresses
        Logging.instance.i("checking receiving addresses...");

        final canBatch = await serverCanBatch;

        for (final type in cryptoCurrency.supportedDerivationPathTypes) {
          receiveFutures.add(
            canBatch
                ? checkGapsBatched(txCountBatchSize, root, type, receiveChain)
                : checkGapsLinearly(root, type, receiveChain),
          );
        }

        // change addresses
        Logging.instance.d("checking change addresses...");
        for (final type in cryptoCurrency.supportedDerivationPathTypes) {
          changeFutures.add(
            canBatch
                ? checkGapsBatched(txCountBatchSize, root, type, changeChain)
                : checkGapsLinearly(root, type, changeChain),
          );
        }

        // io limitations may require running these linearly instead
        final futuresResult = await Future.wait([
          Future.wait(receiveFutures),
          Future.wait(changeFutures),
        ]);

        final List<Address> addressesToStore = processGapCheckResults([
          ...futuresResult[0],
          ...futuresResult[1],
        ]);

        await mainDB.updateOrPutAddresses(addressesToStore);

        if (this is PaynymInterface) {
          final notificationAddress = await (this as PaynymInterface)
              .getMyNotificationAddress();

          await (this as BitcoinWallet).updateTransactions(
            overrideAddresses: [notificationAddress],
          );

          // get own payment code
          // isSegwit does not matter here at all
          final myCode = await (this as PaynymInterface).getPaymentCode(
            isSegwit: false,
          );

          try {
            final Set<String> codesToCheck = {};
            final nym = await PaynymIsApi().nym(myCode.toString());
            if (nym.value != null) {
              for (final follower in nym.value!.followers) {
                codesToCheck.add(follower.code);
              }
              for (final following in nym.value!.following) {
                codesToCheck.add(following.code);
              }
            }

            // restore paynym transactions
            await (this as PaynymInterface).restoreAllHistory(
              maxUnusedAddressGap: 20,
              maxNumberOfIndexesToCheck: 10000,
              paymentCodeStrings: codesToCheck,
            );
          } catch (e, s) {
            Logging.instance.e(
              "Failed to check ${PaynymIsApi.baseURL} followers/following for history during "
              "bitcoin wallet ($walletId ${info.name}) "
              "_recoverWalletFromBIP32SeedPhrase",
              error: e,
              stackTrace: s,
            );
          }
        }
      });

      unawaited(refresh());
    } catch (e, s) {
      Logging.instance.e(
        "Exception rethrown from electrumx_mixin recover(): ",
        error: e,
        stackTrace: s,
      );

      rethrow;
    }
  }

  @override
  Future<bool> updateUTXOs() async {
    final allAddresses = await fetchAddressesForElectrumXScan();

    try {
      final fetchedUtxoList = <List<Map<String, dynamic>>>[];

      if (await serverCanBatch) {
        final Map<int, List<List<dynamic>>> batchArgs = {};
        const batchSizeMax = 10;
        int batchNumber = 0;
        for (int i = 0; i < allAddresses.length; i++) {
          batchArgs[batchNumber] ??= [];
          final scriptHash = cryptoCurrency.addressToScriptHash(
            address: allAddresses[i].value,
          );

          batchArgs[batchNumber]!.add([scriptHash]);
          if (i % batchSizeMax == batchSizeMax - 1) {
            batchNumber++;
          }
        }

        for (int i = 0; i < batchArgs.length; i++) {
          final response = await electrumXClient.getBatchUTXOs(
            args: batchArgs[i]!,
          );
          for (final entry in response) {
            if (entry.isNotEmpty) {
              fetchedUtxoList.add(entry);
            }
          }
        }
      } else {
        for (int i = 0; i < allAddresses.length; i++) {
          final scriptHash = cryptoCurrency.addressToScriptHash(
            address: allAddresses[i].value,
          );

          final utxos = await electrumXClient.getUTXOs(scripthash: scriptHash);
          if (utxos.isNotEmpty) {
            fetchedUtxoList.add(utxos);
          }
        }
      }

      final List<UTXO> outputArray = [];

      for (int i = 0; i < fetchedUtxoList.length; i++) {
        for (int j = 0; j < fetchedUtxoList[i].length; j++) {
          final utxo = await parseUTXO(jsonUTXO: fetchedUtxoList[i][j]);

          outputArray.add(utxo);
        }
      }

      return await mainDB.updateUTXOs(walletId, outputArray);
    } catch (e, s) {
      Logging.instance.e(
        "Output fetch unsuccessful: ",
        error: e,
        stackTrace: s,
      );
      return false;
    }
  }

  static List<int> _parseBip32Path(String path) {
    return path.replaceAll('m/', '').split('/').map((c) {
      if (c.endsWith("'")) {
        return int.parse(c.substring(0, c.length - 1)) + 0x80000000;
      }
      return int.parse(c);
    }).toList();
  }

  @override
  Future<TxData> confirmSend({required TxData txData}) async {
    try {
      Logging.instance.d("confirmSend txData: $txData");

      final txHash = await electrumXClient.broadcastTransaction(
        rawTx: txData.raw!,
      );
      Logging.instance.d("Sent txHash: $txHash");

      txData = txData.copyWith(
        usedUTXOs: txData.usedUTXOs!.map((e) {
          if (e is StandardInput) {
            return StandardInput(
              e.utxo.copyWith(used: true),
              derivePathType: e.derivePathType,
            );
          } else if (e is MwebInput) {
            return MwebInput(e.utxo.copyWith(used: true));
          } else {
            return e;
          }
        }).toList(),

        // TODO revisit setting these both
        txHash: txHash,
        txid: txHash,
      );
      // mark utxos as used
      await mainDB.putUTXOs(
        txData.usedUTXOs!
            .whereType<StandardInput>()
            .map((e) => e.utxo)
            .toList(),
      );

      return await updateSentCachedTxData(txData: txData);
    } catch (e, s) {
      Logging.instance.e(
        "Exception rethrown from confirmSend(): ",
        error: e,
        stackTrace: s,
      );
      rethrow;
    }
  }

  @override
  Future<TxData> prepareSend({required TxData txData}) async {
    try {
      if (txData.amount == null) {
        throw Exception("No recipients in attempted transaction!");
      }

      final balance =
          txData.type == TxType.mweb || txData.type == TxType.mwebPegOut
          ? info.cachedBalanceSecondary
          : info.cachedBalance;
      final feeRateType = txData.feeRateType;
      final customSatsPerVByte = txData.satsPerVByte;
      final feeRateAmount = txData.feeRateAmount;
      final utxos = txData.utxos;

      bool isSendAll = false;

      final bool coinControl = utxos != null;

      final isSendAllCoinControlUtxos =
          coinControl &&
          txData.amount!.raw ==
              utxos.map((e) => e.value).fold(BigInt.zero, (p, e) => p + e);

      final TxData result;

      if (customSatsPerVByte != null) {
        // check for send all
        isSendAll = false;
        if (txData.ignoreCachedBalanceChecks ||
            txData.amount == balance.spendable) {
          isSendAll = true;
        }

        if (coinControl &&
            this is CpfpInterface &&
            txData.amount == (balance.spendable + balance.pendingSpendable)) {
          isSendAll = true;
        }

        result = await coinSelection(
          txData: txData.copyWith(feeRateAmount: BigInt.from(-1)),
          isSendAll: isSendAll,
          utxos: utxos?.toList(),
          coinControl: coinControl,
          isSendAllCoinControlUtxos: isSendAllCoinControlUtxos,
        );
      } else if (feeRateType is FeeRateType || feeRateAmount is BigInt) {
        late final BigInt rate;
        if (feeRateType is FeeRateType) {
          BigInt fee = BigInt.zero;
          final feeObject = await fees;
          switch (feeRateType) {
            case FeeRateType.fast:
              fee = feeObject.fast;
              break;
            case FeeRateType.average:
              fee = feeObject.medium;
              break;
            case FeeRateType.slow:
              fee = feeObject.slow;
              break;
            default:
              throw ArgumentError("Invalid use of custom fee");
          }
          rate = fee;
        } else {
          rate = feeRateAmount!;
        }

        // check for send all
        isSendAll = false;
        if (txData.amount == balance.spendable) {
          isSendAll = true;
        }

        result = await coinSelection(
          txData: txData.copyWith(feeRateAmount: rate),
          isSendAll: isSendAll,
          utxos: utxos?.toList(),
          coinControl: coinControl,
          isSendAllCoinControlUtxos: isSendAllCoinControlUtxos,
        );
      } else {
        throw ArgumentError("Invalid fee rate argument provided!");
      }

      if (result.fee!.raw.toInt() < result.vSize!) {
        throw Exception(
          "Error in fee calculation: Transaction fee (${result.fee!.raw.toInt()}) cannot "
          "be less than vSize (${result.vSize})",
        );
      }

      // mweb
      if (result.type.isMweb()) {
        final effectiveFeeRatePerKB = effectiveMwebFeeRatePerKB(
          feeRatePerKB: result.feeRateAmount!,
          satsPerVByte: result.satsPerVByte,
        );
        // Awaited so failures surface in this function's catch below.
        return await processWithReconciledMwebFee<TxData, TxData>(
          initial: result,
          feeRatePerKB: effectiveFeeRatePerKB,
          paidFee: (candidate) => candidate.fee!.raw,
          requiredFee: (candidate, feeRatePerKB) async =>
              (await (this as MwebInterface).mwebFee(
                txData: candidate,
                feeRatePerKB: feeRatePerKB,
              )).raw,
          rebuild: (initial, minimumFee) {
            // Use the original recipients so send-all selects every input.
            return coinSelection(
              txData: initial.copyWith(recipients: txData.recipients),
              utxos: utxos?.toList(),
              coinControl: coinControl,
              isSendAll: isSendAll,
              isSendAllCoinControlUtxos: isSendAllCoinControlUtxos,
              minimumFeeAmount: minimumFee,
            );
          },
          process: (candidate, feeRatePerKB) async {
            if (candidate.type == TxType.mwebPegIn) {
              candidate = await buildTransaction(
                txData: candidate,
                inputsWithKeys: candidate.usedUTXOs!,
              );
            }
            final data = await (this as MwebInterface).processMwebTransaction(
              txData: candidate,
              feeRatePerKB: feeRatePerKB,
            );
            Logging.instance.d("prepare MWEB send: $data");
            return data;
          },
        );
      }

      Logging.instance.d("prepare send: $result");

      return result;
    } catch (e, s) {
      Logging.instance.e(
        "Exception rethrown from prepareSend(): ",
        error: e,
        stackTrace: s,
      );
      rethrow;
    }
  }

  @mustCallSuper
  @override
  Future<void> init() async {
    try {
      // Server features and genesis hash check deferred.
      // See _initializeServerVersionAndCheckGenesisHash.

      await super.init();
    } catch (e, s) {
      // do nothing, still allow user into wallet
      Logging.instance.w(
        "$runtimeType init() did not complete: ",
        error: e,
        stackTrace: s,
      );
    }
  }

  Future<void> _initializeServerVersionAndCheckGenesisHash() async {
    try {
      final features = await electrumXClient.getServerFeatures().timeout(
        const Duration(seconds: 5),
      );

      Logging.instance.d("features: $features");

      _serverVersion = _parseServerVersion(
        features["server_version"] as String,
      );

      if (cryptoCurrency.genesisHash != features['genesis_hash']) {
        throw Exception("Genesis hash does not match!");
      }
    } catch (e, s) {
      Logging.instance.w(
        "$runtimeType _initializeServerVersionAndCheckGenesisHash() did not complete: ",
        error: e,
        stackTrace: s,
      );
    }
  }

  @override
  Future<String> signMessage(String message, {required Address address}) async {
    if (isViewOnly) {
      throw Exception("Cannot sign a message in a view only wallet");
    }

    final root = await getRootHDNode();
    final keyPair = root.derivePath(address.derivationPath!.value);

    final signed = coinlib.MessageSignature.sign(
      key: keyPair.privateKey,
      message: message,
      prefix: _cleanEncodedPrefixLength(
        cryptoCurrency.networkParams.messagePrefix,
      ),
    );

    return base64Encode(signed.signature.compact);
  }

  @override
  Future<bool> verifyMessage(
    String message, {
    required String address,
    required String signature,
  }) async {
    final signed = coinlib.MessageSignature.fromBase64(signature);

    coinlib.Address clAddress;
    try {
      clAddress = coinlib.Address.fromString(
        normalizeAddress(address),
        cryptoCurrency.networkParams,
      );
    } catch (e, s) {
      Logging.instance.i("$e\n$s");
      return false;
    }

    return signed.verifyAddress(
      address: clAddress,
      message: message,
      prefix: _cleanEncodedPrefixLength(
        cryptoCurrency.networkParams.messagePrefix,
      ),
    );
  }

  // ===========================================================================
  // ========== Interface functions ============================================

  int estimateTxFee({required int vSize, required BigInt feeRatePerKB});
  Amount roughFeeEstimate(int inputCount, int outputCount, BigInt feeRatePerKB);

  Future<List<Address>> fetchAddressesForElectrumXScan();

  /// Certain coins need to check if the utxo should be marked
  /// as blocked as well as give a reason.
  Future<({String? blockedReason, bool blocked, String? utxoLabel})>
  checkBlockUTXO(
    Map<String, dynamic> jsonUTXO,
    String? scriptPubKeyHex,
    Map<String, dynamic> jsonTX,
    String? utxoOwnerAddress,
  );

  // ===========================================================================
  // ========== private helpers ================================================

  String _cleanEncodedPrefixLength(String prefix) {
    final messagePrefixBytes =
        cryptoCurrency.networkParams.messagePrefix.toUint8ListFromUtf8;
    // Check if prefix already has length encoded and remove as coinlib
    // recalculates it. Really not ideal....
    // TODO: clean up cryptoCurrency.networkParams.messagePrefix once its
    // determined that every usage of messagePrefix does not expect the length
    // prefixed.
    final ignoreFirstByte =
        messagePrefixBytes.first == messagePrefixBytes.length - 1;
    return (ignoreFirstByte
            ? messagePrefixBytes.sublist(1)
            : messagePrefixBytes)
        .toUtf8String;
  }

  List<UTXO> _spendableUTXOs(List<UTXO> utxos) {
    return utxos
        .where(
          (e) =>
              !e.isBlocked &&
              e.isConfirmed(
                info.cachedChainHeight,
                cryptoCurrency.minConfirms,
                cryptoCurrency.minCoinbaseConfirms,
              ),
        )
        .toList();
  }

  Future<Amount> _sweepAllEstimate(
    BigInt feeRate,
    List<UTXO> usableUTXOs,
  ) async {
    final available = usableUTXOs
        .map((e) => BigInt.from(e.value))
        .fold(BigInt.zero, (p, e) => p + e);
    final inputCount = usableUTXOs.length;

    // transaction will only have 1 output minus the fee
    final estimatedFee = roughFeeEstimate(inputCount, 1, feeRate);

    return Amount(
          rawValue: available,
          fractionDigits: info.coin.fractionDigits,
        ) -
        estimatedFee;
  }

  // stupid + fragile
  List<int>? _parseServerVersion(String version) {
    List<int>? result;
    try {
      final list = version.split(" ");
      if (list.isNotEmpty) {
        final numberStrings = list.last.split(".");

        result = numberStrings.map((e) => int.parse(e)).toList();
      }
    } catch (_) {}

    Logging.instance.d("${info.name} _parseServerVersion($version) => $result");
    return result;
  }

  // lolcashaddrs
  String normalizeAddress(String address) {
    return address;
  }

  List<Address> processGapCheckResults(
    List<({int index, List<Address> addresses})> results,
  ) {
    final List<Address> result = [];
    for (final tuple in results) {
      if (tuple.addresses.isNotEmpty) {
        int highestIndexWithHistory = -1;
        highestIndexWithHistory = max(tuple.index, highestIndexWithHistory);

        result.addAll(
          tuple.addresses.where(
            (e) => e.derivationIndex <= highestIndexWithHistory,
          ),
        );
      }
    }
    return result;
  }
  // ============== View only ==================================================

  @override
  Future<void> recoverViewOnly({bool isRescan = false}) async {
    final data = await getViewOnlyWalletData();

    final coinlib.HDKey? root;
    if (data is AddressViewOnlyWalletData || data is SparkViewOnlyWalletData) {
      root = null;
    } else {
      if ((data as ExtendedKeysViewOnlyWalletData).xPubs.length != 1) {
        throw Exception(
          "Only single xpub view only wallets are currently supported",
        );
      }

      root = coinlib.HDPublicKey.decode(data.xPubs.first.encoded);
    }

    final List<Future<({int index, List<Address> addresses})>> receiveFutures =
        [];
    final List<Future<({int index, List<Address> addresses})>> changeFutures =
        [];

    const receiveChain = 0;
    const changeChain = 1;

    const txCountBatchSize = 12;

    try {
      await refreshMutex.protect(() async {
        if (isRescan) {
          // clear cache
          await electrumXCachedClient.clearSharedTransactionCache(
            cryptoCurrency: info.coin,
          );
          // clear blockchain info
          await mainDB.deleteWalletBlockchainData(walletId);
        }

        final List<Address> addressesToStore = [];

        if (root != null) {
          // receiving addresses
          Logging.instance.i("checking receiving addresses...");

          final canBatch = await serverCanBatch;

          for (final type in cryptoCurrency.supportedDerivationPathTypes) {
            final path = cryptoCurrency.constructDerivePath(
              derivePathType: type,
              chain: 0,
              index: 0,
            );
            if (path.startsWith(
              (data as ExtendedKeysViewOnlyWalletData).xPubs.first.path,
            )) {
              receiveFutures.add(
                canBatch
                    ? checkGapsBatched(
                        txCountBatchSize,
                        root!,
                        type,
                        receiveChain,
                      )
                    : checkGapsLinearly(root!, type, receiveChain),
              );
            }
          }

          // change addresses
          Logging.instance.d("checking change addresses...");
          for (final type in cryptoCurrency.supportedDerivationPathTypes) {
            final path = cryptoCurrency.constructDerivePath(
              derivePathType: type,
              chain: 0,
              index: 0,
            );
            if (path.startsWith(
              (data as ExtendedKeysViewOnlyWalletData).xPubs.first.path,
            )) {
              changeFutures.add(
                canBatch
                    ? checkGapsBatched(
                        txCountBatchSize,
                        root!,
                        type,
                        changeChain,
                      )
                    : checkGapsLinearly(root!, type, changeChain),
              );
            }
          }

          // io limitations may require running these linearly instead
          final futuresResult = await Future.wait([
            Future.wait(receiveFutures),
            Future.wait(changeFutures),
          ]);

          addressesToStore.addAll(
            processGapCheckResults([...futuresResult[0], ...futuresResult[1]]),
          );
        } else {
          final clAddress = coinlib.Address.fromString(
            (data as AddressViewOnlyWalletData).address,
            cryptoCurrency.networkParams,
          );

          final AddressType addressType;
          switch (clAddress.runtimeType) {
            case const (coinlib.P2PKHAddress):
              addressType = AddressType.p2pkh;
              break;

            case const (coinlib.P2SHAddress):
              addressType = AddressType.p2sh;
              break;

            case const (coinlib.P2WPKHAddress):
              addressType = AddressType.p2wpkh;
              break;

            case const (coinlib.P2TRAddress):
              addressType = AddressType.p2tr;
              break;

            default:
              throw Exception(
                "Unsupported address type: ${clAddress.runtimeType}",
              );
          }

          addressesToStore.add(
            Address(
              walletId: walletId,
              value: clAddress.toString(),
              publicKey: [],
              derivationIndex: -1,
              derivationPath: null,
              type: addressType,
              subType: AddressSubType.receiving,
            ),
          );
        }

        await mainDB.updateOrPutAddresses(addressesToStore);
      });

      unawaited(refresh());
    } catch (e, s) {
      Logging.instance.e(
        "Exception rethrown from electrumx_mixin recoverViewOnly(): ",
        error: e,
        stackTrace: s,
      );

      rethrow;
    }
  }

  // ===========================================================================
}
