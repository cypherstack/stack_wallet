import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:decimal/decimal.dart';
import 'package:flutter/foundation.dart';
import 'package:isar_community/isar.dart';
import 'package:mutex/mutex.dart';
import 'package:stack_wallet_backup/generate_password.dart';

import '../../../models/balance.dart';
import '../../../models/isar/models/blockchain_data/address.dart';
import '../../../models/isar/models/blockchain_data/transaction.dart';
import '../../../models/isar/models/blockchain_data/v2/input_v2.dart';
import '../../../models/isar/models/blockchain_data/v2/output_v2.dart';
import '../../../models/isar/models/blockchain_data/v2/transaction_v2.dart';
import '../../../models/mwcmqs_config_model.dart';
import '../../../models/node_model.dart';
import '../../../models/paymint/fee_object_model.dart';
import '../../../models/slatepack_models.dart';
import '../../../pages/settings_views/global_settings_view/manage_nodes_views/add_edit_node_view.dart';
import '../../../services/event_bus/events/global/blocks_remaining_event.dart';
import '../../../services/event_bus/events/global/node_connection_status_changed_event.dart';
import '../../../services/event_bus/events/global/refresh_percent_changed_event.dart';
import '../../../services/event_bus/events/global/wallet_sync_status_changed_event.dart';
import '../../../services/event_bus/global_event_bus.dart';
import '../../../utilities/amount/amount.dart';
import '../../../utilities/default_mwcmqs.dart';
import '../../../utilities/enums/slatepack_method.dart';
import '../../../utilities/flutter_secure_storage_interface.dart';
import '../../../utilities/logger.dart';
import '../../../utilities/slatepack_terms.dart';
import '../../../utilities/slatepack_text.dart';
import '../../../utilities/stack_file_system.dart';
import '../../../utilities/test_mwcmqs_connection.dart';
import '../../../wl_gen/interfaces/libmwc_interface.dart';
import '../../crypto_currency/crypto_currency.dart';
import '../../models/tx_data.dart';
import '../intermediate/bip39_wallet.dart';
import '../supporting/mimblewimblecoin_wallet_info_extension.dart';
import '../supporting/restore_progress.dart';
import '../wallet_mixin_interfaces/slatepack_interface.dart';

class _SlatepackWalletUnavailable implements Exception {
  const _SlatepackWalletUnavailable(this.cause);

  final Object cause;

  @override
  String toString() => cause.toString();
}

/// Reads `posted` from `libMwc.txFinalize` when the plugin returns the
/// 3-field record (`({String slateId, String commitId, bool posted})`),
/// returning `null` for the older 2-field record where `post_tx` failures
/// were swallowed in Rust.
@visibleForTesting
bool? mwcFinalizePosted(Object result) => switch (result) {
  (:final bool? posted, slateId: _, commitId: _) => posted,
  _ => null,
};

class MimblewimblecoinWallet extends Bip39Wallet with SlatepackInterface {
  MimblewimblecoinWallet(CryptoCurrencyNetwork network)
    : super(Mimblewimblecoin(network));

  final syncMutex = Mutex();
  final _walletOpenMutex = Mutex();
  NodeModel? _mimblewimblecoinNode;
  Timer? timer;

  static bool _mwcLogsInitialized = false;

  // Process-scoped Rust pointer; do not persist.
  String? _walletHandle;

  double highestPercent = 0;

  @override
  List<SlatepackMethod> get supportedMethods => const [
    SlatepackMethod.slatepack,
    SlatepackMethod.relay,
  ];

  @override
  bool get supportsOnChainNote => true;

  @override
  bool get supportsSlatepackEncryption => true;

  @override
  SlatepackTerms get slatepackTerms => SlatepackTerms.slatepack;

  @override
  Map<dynamic, dynamic> get slatepackTransactionMetadata {
    try {
      if (!mainDB.isar.isOpen) return const {};
      return info.mimblewimblecoinData?.slatesToCommits ?? const {};
    } catch (_) {
      return const {};
    }
  }

  @override
  Future<void> updateSlatepackTransactionMetadata(
    Map<dynamic, dynamic> metadata,
  ) async {
    final data = info.mimblewimblecoinData;
    if (data == null) return;
    await info.updateExtraMimblewimblecoinWalletInfo(
      mimblewimblecoinData: data.copyWith(slatesToCommits: metadata),
      isar: mainDB.isar,
    );
  }

  Future<double> get getSyncPercent async {
    final int lastScannedBlock =
        info.mimblewimblecoinData?.lastScannedBlock ?? 0;
    final _chainHeight = await chainHeight;
    final restorePercent = calculateRestoreProgress(
      scannedHeight: lastScannedBlock,
      chainHeight: _chainHeight,
    );
    GlobalEventBus.instance.fire(
      RefreshPercentChangedEvent(highestPercent, walletId),
    );
    if (restorePercent > highestPercent) {
      highestPercent = restorePercent;
    }

    final int blocksRemaining = _chainHeight - lastScannedBlock;
    GlobalEventBus.instance.fire(
      BlocksRemainingEvent(blocksRemaining, walletId),
    );

    return restorePercent < 0 ? 0.0 : restorePercent;
  }

  Future<void> updateMwcmqsConfig(String host, int port) async {
    final String stringConfig = jsonEncode({
      "mwcmqs_domain": host,
      "mwcmqs_port": port,
    });
    await secureStorageInterface.write(
      key: '${walletId}_mwcmqsConfig',
      value: stringConfig,
    );

    try {
      if (_walletHandle != null) {
        await stopSlatepackListener();
        await startSlatepackListener();
        Logging.instance.i(
          'Restarted MWCMQS listener with new config: $host:$port',
        );
      }
    } catch (e, s) {
      Logging.instance.e(
        'Failed to restart MWCMQS listener after config update: $e\n$s',
      );
    }
  }

  Future<String> _ensureWalletOpen() async {
    return await _walletOpenMutex.protect(() async {
      final cached = _walletHandle;
      if (cached != null && cached.isNotEmpty) return cached;

      final config = await _getRealConfig();
      if (!_mwcLogsInitialized) {
        try {
          await libMwc.initLogs(config: config);
          _mwcLogsInitialized = true;
        } catch (e, s) {
          Logging.instance.w("libMwc.initLogs failed: $e\n$s");
        }
      }
      final password = await secureStorageInterface.read(
        key: '${walletId}_password',
      );
      if (password == null) {
        throw Exception('Wallet password not found');
      }
      final opened = await libMwc
          .openWallet(config: config, password: password)
          .timeout(
            const Duration(seconds: 60),
            onTimeout: () => throw TimeoutException('openWallet timed out'),
          );
      _walletHandle = opened;
      return opened;
    });
  }

  /// Returns an empty String on success, error message on failure.
  @override
  Future<String> cancelPendingTransactionAndPost(String txSlateId) async {
    try {
      final String wallet = await _ensureWalletOpen();

      final result = await libMwc.cancelTransaction(
        wallet: wallet,
        transactionId: txSlateId,
      );
      if (result.isEmpty) await rememberPendingSlateCancelled(txSlateId);
      Logging.instance.i("cancel $txSlateId result: $result");
      return result;
    } catch (e, s) {
      Logging.instance.e("$e, $s");
      return e.toString();
    }
  }

  Future<MwcMqsConfigModel> getMwcMqsConfig() async {
    // Check if there's a custom MWCMQS config stored.
    final customConfigJson = await secureStorageInterface.read(
      key: '${walletId}_mwcmqsConfig',
    );

    if (customConfigJson != null) {
      try {
        final customConfig =
            jsonDecode(customConfigJson) as Map<String, dynamic>;
        final host = customConfig['mwcmqs_domain'] as String?;
        final port = customConfig['mwcmqs_port'] as int?;

        if (host != null && port != null) {
          return MwcMqsConfigModel(host: host, port: port);
        }
      } catch (e) {
        Logging.instance.w('Failed to parse custom MWCMQS config: $e');
      }
    }

    // Fall back to default server.
    return MwcMqsConfigModel.fromServer(DefaultMwcMqs.defaultMwcMqsServer);
  }

  // ================= Slatepack Operations ===================================

  /// Create a slatepack for sending MWC.
  @override
  Future<SlatepackResult> createSlatepack({
    required Amount amount,
    String? recipientAddress,
    String? message,
  }) async {
    String? s1Json;
    try {
      final handle = await _ensureWalletOpen();

      // Generate S1 slate JSON.
      s1Json = await libMwc.txInit(
        wallet: handle,
        amount: amount.raw.toInt(),
        minimumConfirmations: cryptoCurrency.minConfirms,
        selectionStrategyIsAll: false,
        message: message ?? '',
      );

      final recipient = recipientAddress?.trim();
      final encrypt = recipient != null && recipient.isNotEmpty;

      // Encode to slatepack.
      final encoded = await libMwc.encodeSlatepack(
        slateJson: s1Json,
        recipientAddress: encrypt ? recipient : null,
        encrypt: encrypt,
        wallet: handle,
      );

      final inspection = inspectSlateJsonString(s1Json);
      final slatepack = SlatepackResult(
        success: true,
        slatepack: encoded.slatepack,
        slateJson: s1Json,
        wasEncrypted: encoded.wasEncrypted,
        recipientAddress: encoded.recipientAddress,
        state: SlateState.s1,
        slateId: inspection?.slateId,
        amount: inspection?.amount,
        fee: inspection?.fee,
      );
      await rememberPendingSlateSend(slatepack);
      return slatepack;
    } catch (e, s) {
      var errorMessage = e.toString();
      String? failedRollbackSlateId;
      if (s1Json != null) {
        final failedInspection = inspectSlateJsonString(s1Json);
        final slateId = failedInspection?.slateId;
        if (slateId != null && slateId.isNotEmpty) {
          final cancelError = await cancelPendingTransactionAndPost(slateId);
          if (cancelError.isNotEmpty) {
            failedRollbackSlateId = slateId;
            if (failedInspection?.amount != null &&
                failedInspection?.fee != null) {
              await rememberPendingSlateSend(
                SlatepackResult(
                  success: false,
                  slateId: slateId,
                  amount: failedInspection!.amount,
                  fee: failedInspection.fee,
                  state: SlateState.s1,
                ),
              );
            }
            Logging.instance.w(
              'Failed to roll back pending slate $slateId after encode '
              'failure: $cancelError',
            );
            errorMessage =
                '$errorMessage (Note: failed to cancel pending transaction: '
                '$cancelError)';
          }
        }
      }
      Logging.instance.e('Failed to create slatepack: $e\n$s');
      return SlatepackResult(
        success: false,
        slateId: failedRollbackSlateId,
        error: errorMessage,
      );
    }
  }

  bool _isValidSlateJson(String json) {
    try {
      return jsonDecode(json) is Map;
    } catch (_) {
      return false;
    }
  }

  /// Decode a slatepack.
  @override
  Future<SlatepackDecodeResult> decodeSlatepack(String armored) async {
    try {
      // Ensure the wallet handle / Rust GLOBAL_CHAIN_TYPE is initialized before
      // calling mwc_rust_decode_slatepack (which panics on BEGINSLATE_BIN. if
      // unset), then try unencrypted decode first to avoid taking wallet.lock.
      final cachedHandle = _walletHandle;
      final String handle;
      if (cachedHandle != null && cachedHandle.isNotEmpty) {
        handle = cachedHandle;
      } else {
        try {
          handle = await _ensureWalletOpen();
        } catch (e) {
          throw _SlatepackWalletUnavailable(e);
        }
      }

      try {
        final plain = await libMwc.decodeSlatepack(slatepack: armored);
        if (_isValidSlateJson(plain.slateJson)) {
          return SlatepackDecodeResult(
            success: true,
            slateJson: plain.slateJson,
            wasEncrypted: plain.wasEncrypted,
            senderAddress: plain.senderAddress,
            recipientAddress: plain.recipientAddress,
          );
        }
      } catch (_) {}

      final result = await libMwc.decodeSlatepackWithWallet(
        wallet: handle,
        slatepack: armored,
      );
      if (!_isValidSlateJson(result.slateJson)) {
        return SlatepackDecodeResult(
          success: false,
          failure: SlatepackDecodeFailure.invalidInput,
        );
      }

      return SlatepackDecodeResult(
        success: true,
        slateJson: result.slateJson,
        wasEncrypted: result.wasEncrypted,
        senderAddress: result.senderAddress,
        recipientAddress: result.recipientAddress,
      );
    } on _SlatepackWalletUnavailable catch (e, s) {
      Logging.instance.e('Failed to open wallet for slatepack: $e\n$s');
      return SlatepackDecodeResult(
        success: false,
        failure: SlatepackDecodeFailure.walletUnavailable,
      );
    } catch (e, s) {
      Logging.instance.e('Failed to decode slatepack: $e\n$s');
      return SlatepackDecodeResult(
        success: false,
        failure: SlatepackDecodeFailure.invalidInput,
      );
    }
  }

  @override
  void checkSlatepackFormat(String armored) {
    final frameCount = SlatepackText.armoredFrameCount(armored);
    if (frameCount > 1) {
      throw Exception(
        "Found $frameCount slatepacks. Enter only one slatepack at a time.",
      );
    }
    if (!isSlatepack(armored)) {
      throw Exception("Invalid slatepack format");
    }
  }

  /// Receive a slatepack and return response slatepack.
  @override
  Future<SlatepackResult> receiveSlatepack(SlateInspection inspection) async {
    try {
      final handle = await _ensureWalletOpen();

      // Receive and get updated slate JSON.
      final received = await libMwc.txReceiveDetailed(
        wallet: handle,
        slateJson: inspection.slateJson,
      );

      final recipient = inspection.senderAddress?.trim();
      final encrypt = recipient != null && recipient.isNotEmpty;

      // Encode response back to sender if address available.
      final encoded = await libMwc.encodeSlatepack(
        slateJson: received.slateJson,
        recipientAddress: encrypt ? recipient : null,
        encrypt: encrypt,
        wallet: handle,
      );

      final responseInspection = inspectSlateJsonString(received.slateJson);
      final response = SlatepackResult(
        success: true,
        slatepack: encoded.slatepack,
        slateJson: received.slateJson,
        slateId: received.slateId,
        wasEncrypted: encoded.wasEncrypted,
        recipientAddress: encrypt ? recipient : null,
        state: SlateState.s2,
        amount: responseInspection?.amount ?? inspection.amount,
        fee: responseInspection?.fee ?? inspection.fee,
      );
      rememberPendingSlateReceive(response);
      return response;
    } catch (e, s) {
      Logging.instance.e('Failed to receive slatepack: $e\n$s');
      return SlatepackResult(success: false, error: e.toString());
    }
  }

  /// Finalize a slatepack (sender step 3).
  @override
  Future<FinalizeResult> finalizeSlatepack(SlateInspection inspection) async {
    try {
      final handle = await _ensureWalletOpen();

      // Finalize transaction.
      final finalized = await libMwc.txFinalize(
        wallet: handle,
        slateJson: inspection.slateJson,
      );

      return FinalizeResult(
        success: true,
        slateId: finalized.slateId,
        commitId: finalized.commitId,
        posted: mwcFinalizePosted(finalized),
      );
    } catch (e, s) {
      Logging.instance.e('Failed to finalize slatepack: $e\n$s');
      return FinalizeResult(success: false, error: e.toString());
    }
  }

  /// Start MWCMQS listener for automatic transaction processing.
  Future<void> startSlatepackListener() async {
    try {
      final wallet = await _ensureWalletOpen();
      final mwcmqsConfig = await getMwcMqsConfig();
      libMwc.startMwcMqsListener(
        wallet: wallet,
        mwcmqsConfig: mwcmqsConfig.toString(),
      );
    } catch (e, s) {
      Logging.instance.e('Failed to start slatepack listener: $e\n$s');
      rethrow;
    }
  }

  /// Stop MWCMQS listener.
  Future<void> stopSlatepackListener() async {
    try {
      libMwc.stopMwcMqsListener();
    } catch (e, s) {
      Logging.instance.e('Failed to stop slatepack listener: $e\n$s');
    }
  }

  /// Validate MWC address.
  bool validateMwcAddress(String address) {
    return libMwc.validateSendAddress(address: address);
  }

  /// Detect if an address is a slatepack.
  bool isSlatepack(String data) => SlatepackText.isArmored(data);

  /// Detect if an address is MWCMQS format.
  bool isMwcmqsAddress(String address) {
    return address.startsWith('mwcmqs://');
  }

  /// Detect if an address is HTTP format.
  bool isHttpAddress(String address) {
    return address.startsWith('http://') || address.startsWith('https://');
  }

  /// Analyze a slatepack and determine transaction type and metadata.
  /// Returns a record with transaction type and slate information.
  Future<
    ({
      String type,
      String status,
      String? amount,
      bool wasEncrypted,
      String? senderAddress,
      String? recipientAddress,
      String slateId,
    })
  >
  analyzeSlatepack(String slatepack) async {
    try {
      final wallet = _walletHandle;

      // Decode the slatepack
      final decoded = wallet != null
          ? await libMwc.decodeSlatepackWithWallet(
              wallet: wallet,
              slatepack: slatepack,
            )
          : await libMwc.decodeSlatepack(slatepack: slatepack);

      // Parse the slate JSON to extract metadata
      final slateData = jsonDecode(decoded.slateJson);
      final String slateId = "${slateData['id'] ?? ''}";
      final String? amountStr = slateData['amount']?.toString();

      Logging.instance.d('Analyzed slatepack with ID: $slateId');

      // Determine slate status from the slate structure
      String status = 'Unknown';
      String type = 'Unknown';

      // Check participant data to determine slate status
      final List<dynamic>? participants =
          slateData['participant_data'] as List<dynamic>?;
      if (participants != null && participants.isNotEmpty) {
        // Count how many participants have signatures
        int signedParticipants = 0;
        for (final participant in participants) {
          if (participant['part_sig'] != null) {
            signedParticipants++;
          }
        }

        // Determine status based on signatures and participant count
        if (signedParticipants == 0) {
          status = 'S1';
          type = 'Outgoing'; // Initial send slate - this is outgoing
        } else if (signedParticipants == 1) {
          status = 'S2';
          type = 'Incoming'; // Response slate - this means we're receiving
        } else if (signedParticipants >= participants.length) {
          status = 'S3';
          type = 'Outgoing'; // Finalized slate - completed outgoing transaction
        }
      }

      // Fallback: check for explicit 'sta' field (some slates may have this)
      if (status == 'Unknown' && slateData['sta'] != null) {
        status = "${slateData['sta']}";
        if (status == 'S1') {
          type = 'Outgoing';
        } else if (status == 'S2') {
          type = 'Incoming';
        } else if (status == 'S3') {
          type = 'Outgoing';
        }
      }

      return (
        type: type,
        status: status,
        amount: amountStr,
        wasEncrypted: decoded.wasEncrypted,
        senderAddress: decoded.senderAddress,
        recipientAddress: decoded.recipientAddress,
        slateId: slateId,
      );
    } catch (e) {
      // If we can't decode it, return unknown
      return (
        type: 'Unknown',
        status: 'Unknown',
        amount: null,
        wasEncrypted: false,
        senderAddress: null,
        recipientAddress: null,
        slateId: '',
      );
    }
  }

  /// Improved transaction type detection for slatepacks.
  /// This replaces "Unknown" types with better determined types based on slate analysis.
  Future<String> getSlatepackTransactionType(String address) async {
    try {
      // Check if the address is actually a slatepack
      if (!isSlatepack(address)) {
        return 'Unknown';
      }

      // Analyze the slatepack to determine the actual transaction type
      final analysis = await analyzeSlatepack(address);

      // Map slate status to meaningful transaction types
      switch (analysis.status) {
        case 'S1':
          return 'Outgoing'; // Initial send slate - this is outgoing
        case 'S2':
          return 'Incoming'; // Response slate - this means we're receiving
        case 'S3':
          return 'Outgoing'; // Finalized slate - completed outgoing transaction
        default:
          return analysis.type; // Fall back to our basic analysis
      }
    } catch (e) {
      // If analysis fails, return Unknown
      return 'Unknown';
    }
  }

  /// Enhanced transaction type detection that can analyze slatepack transactions.
  /// Use this method to improve "Unknown" transaction types after they're loaded.
  Future<TransactionType> getEnhancedTransactionType(
    TransactionV2 transaction,
  ) async {
    try {
      // If transaction is already properly typed, return as-is
      if (transaction.type != TransactionType.unknown) {
        return transaction.type;
      }

      // Check if this is a MWC transaction with slatepack data
      if (transaction.isMimblewimblecoinTransaction) {
        // Try to analyze any slatepack addresses in the transaction
        for (final output in transaction.outputs) {
          for (final address in output.addresses) {
            if (isSlatepack(address)) {
              final slatepackType = await getSlatepackTransactionType(address);
              switch (slatepackType) {
                case 'Outgoing':
                  return TransactionType.outgoing;
                case 'Incoming':
                  return TransactionType.incoming;
                default:
                  continue;
              }
            }
          }
        }
      }

      // If we can't determine a better type, return unknown
      return TransactionType.unknown;
    } catch (e) {
      Logging.instance.w("Failed to enhance transaction type: $e");
      return transaction.type;
    }
  }

  // ================= Private =================================================

  Future<void> _ensureApiSecret(String walletDir) async {
    final file = File('$walletDir/.api_secret');
    final secret = _mimblewimblecoinNode?.nodeApiSecret;
    if (secret != null) {
      await Directory(walletDir).create(recursive: true);
      await file.writeAsString(secret);
    } else if (await file.exists()) {
      await file.delete();
    }
  }

  Future<String> _getConfig() async {
    if (_mimblewimblecoinNode == null) {
      await updateNode();
    }
    final NodeModel node = _mimblewimblecoinNode!;
    final String nodeAddress = node.host;
    final int port = node.port;

    final uri = Uri.parse(nodeAddress).replace(port: port);

    final String nodeApiAddress = uri.toString();
    final walletDir = await _currentWalletDirPath();

    final Map<String, dynamic> config = {};
    config["wallet_dir"] = walletDir;
    config["check_node_api_http_addr"] = nodeApiAddress;
    config["chain"] = "mainnet";
    config["account"] = "default";
    final String stringConfig = jsonEncode(config);
    return stringConfig;
  }

  Future<String> _currentWalletDirPath() async {
    final Directory appDir = await StackFileSystem.applicationRootDirectory();

    final path = "${appDir.path}/mimblewimblecoin";
    final String name = walletId.trim();
    return '$path/$name';
  }

  Future<int> _nativeFee(
    int satoshiAmount, {
    bool ifErrorEstimateFee = false,
  }) async {
    final wallet = await _ensureWalletOpen();
    try {
      final available = info.cachedBalance.spendable.raw.toInt();
      final transactionFees = await libMwc.getTransactionFees(
        wallet: wallet,
        amount: satoshiAmount,
        minimumConfirmations: cryptoCurrency.minConfirms,
        available: available,
      );

      int realFee = 0;
      try {
        realFee = (Decimal.parse(transactionFees.fee.toString()))
            .toBigInt()
            .toInt();
      } catch (e, s) {
        //todo: come back to this
        debugPrint("$e $s");
      }
      return realFee;
    } catch (e, s) {
      Logging.instance.e("Error getting fees $e - $s");
      rethrow;
    }
  }

  Future<void> _startSync() async {
    Logging.instance.i("request start sync");
    final wallet = await _ensureWalletOpen();
    const int refreshFromNode = 1;
    if (!syncMutex.isLocked) {
      await syncMutex.protect(() async {
        // How does getWalletBalances start syncing????
        await libMwc.getWalletBalances(
          wallet: wallet,
          refreshFromNode: refreshFromNode,
          minimumConfirmations: 10,
        );
      });
    } else {
      Logging.instance.i("request start sync denied");
    }
  }

  Future<
    ({
      double awaitingFinalization,
      double pending,
      double spendable,
      double total,
    })
  >
  _allWalletBalances() async {
    final wallet = await _ensureWalletOpen();
    const refreshFromNode = 0;
    return await libMwc.getWalletBalances(
      wallet: wallet,
      refreshFromNode: refreshFromNode,
      minimumConfirmations: cryptoCurrency.minConfirms,
    );
  }

  Future<bool> _putSendToAddresses(
    ({String slateId, String commitId}) slateData,
    Map<String, String> txAddressInfo,
  ) async {
    try {
      final slatesToCommits = info.mimblewimblecoinData?.slatesToCommits ?? {};
      final from = txAddressInfo['from'];
      final to = txAddressInfo['to'];
      slatesToCommits[slateData.slateId] = {
        "commitId": slateData.commitId,
        "from": from,
        "to": to,
      };
      await info.updateExtraMimblewimblecoinWalletInfo(
        mimblewimblecoinData: info.mimblewimblecoinData!.copyWith(
          slatesToCommits: slatesToCommits,
        ),
        isar: mainDB.isar,
      );
      return true;
    } catch (e, s) {
      Logging.instance.e("ERROR STORING ADDRESS $e $s");
      return false;
    }
  }

  Future<int> _getCurrentIndex() async {
    try {
      final int receivingIndex = info.mimblewimblecoinData!.receivingIndex;
      // TODO: go through pendingarray and processed array and choose the index
      //  of the last one that has not been processed, or the index after the one most recently processed;
      return receivingIndex;
    } catch (e, s) {
      Logging.instance.e("$e $s");
      return 0;
    }
  }

  Future<Address> _generateAndStoreReceivingAddressForIndex(int index) async {
    Address? address = await getCurrentReceivingAddress();

    if (address == null) {
      final mwcmqsConfig = await getMwcMqsConfig();
      address = await thisWalletAddress(index, mwcmqsConfig);
    }

    if (info.cachedReceivingAddress != address.value) {
      await info.updateReceivingAddress(
        newAddress: address.value,
        isar: mainDB.isar,
      );
    }
    return address;
  }

  Future<Address> thisWalletAddress(
    int index,
    MwcMqsConfigModel mwcmqsConfig,
  ) async {
    final wallet = await _ensureWalletOpen();

    final walletAddress = await libMwc.getAddressInfo(
      wallet: wallet,
      index: index,
    );

    Logging.instance.i("WALLET_ADDRESS_IS $walletAddress");

    final address = Address(
      walletId: walletId,
      value: walletAddress,
      derivationIndex: index,
      derivationPath: null,
      type: AddressType.mimbleWimble,
      subType: AddressSubType.receiving,
      publicKey: [], // ??
    );
    await mainDB.updateOrPutAddresses([address]);
    return address;
  }

  Future<void> _startScans() async {
    try {
      //First stop the current listener
      libMwc.stopMwcMqsListener();
      final wallet = await _ensureWalletOpen();

      // max number of blocks to scan per loop iteration
      const scanChunkSize = 10000;

      // force firing of scan progress event
      await getSyncPercent;

      // fetch current chain height and last scanned block (should be the
      // restore height if full rescan or a wallet restore)
      int chainHeight = await this.chainHeight;
      int lastScannedBlock = info.mimblewimblecoinData!.lastScannedBlock;

      // loop while scanning in chain in chunks (of blocks?)
      while (lastScannedBlock < chainHeight) {
        Logging.instance.i(
          "chainHeight: $chainHeight, lastScannedBlock: $lastScannedBlock",
        );

        final int nextScannedBlock = await libMwc.scanOutputs(
          wallet: wallet,
          startHeight: lastScannedBlock,
          numberOfBlocks: scanChunkSize,
        );

        // update local cache
        await info.updateExtraMimblewimblecoinWalletInfo(
          mimblewimblecoinData: info.mimblewimblecoinData!.copyWith(
            lastScannedBlock: nextScannedBlock,
          ),
          isar: mainDB.isar,
        );

        // force firing of scan progress event
        await getSyncPercent;

        // update while loop condition variables
        chainHeight = await this.chainHeight;
        lastScannedBlock = nextScannedBlock;
      }

      Logging.instance.i("_startScans successfully at the tip");
      //Once scanner completes restart listener
      await _listenToMwcmqs();
    } catch (e, s) {
      Logging.instance.e("_startScans failed: $e\n$s");
      rethrow;
    }
  }

  Future<void> _listenToMwcmqs() async {
    Logging.instance.i("STARTING WALLET LISTENER ....");
    final wallet = await _ensureWalletOpen();
    final MwcMqsConfigModel mwcmqsConfig = await getMwcMqsConfig();
    libMwc.startMwcMqsListener(
      wallet: wallet,
      mwcmqsConfig: mwcmqsConfig.toString(),
    );
  }

  // As opposed to fake config?
  Future<String> _getRealConfig() async {
    String? config = await secureStorageInterface.read(
      key: '${walletId}_config',
    );
    if (Platform.isIOS) {
      final walletDir = await _currentWalletDirPath();
      final editConfig = jsonDecode(config as String);

      editConfig["wallet_dir"] = walletDir;
      config = jsonEncode(editConfig);
    }
    return config!;
  }

  /// Sets the height a rescan starts from: recover(isRescan: true) resets
  /// lastScannedBlock to this value. Mirrors EpiccashWallet.
  Future<void> updateRestoreHeight(int height) async {
    final data = info.mimblewimblecoinData;
    if (data == null) {
      throw Exception("Cannot update restore height before the wallet exists");
    }

    await info.updateExtraMimblewimblecoinWalletInfo(
      mimblewimblecoinData: data.copyWith(restoreHeight: height),
      isar: mainDB.isar,
    );
  }

  int _calculateRestoreHeightFrom({required DateTime date}) {
    final int secondsSinceEpoch = date.millisecondsSinceEpoch ~/ 1000;
    const double overestimateSecondsPerBlock = 61;
    final int chosenSeconds =
        secondsSinceEpoch - Mimblewimblecoin.genesisBlockTime;
    final int approximateHeight = chosenSeconds ~/ overestimateSecondsPerBlock;
    int height = approximateHeight;
    if (height < 0) {
      height = 0;
    }
    return height;
  }

  // ============== Overrides ==================================================

  @override
  int get isarTransactionVersion => 2;

  @override
  FilterOperation? get changeAddressFilterOperation =>
      FilterGroup.and(standardChangeAddressFilters);

  @override
  FilterOperation? get receivingAddressFilterOperation =>
      FilterGroup.and(standardReceivingAddressFilters);

  @override
  Future<void> checkSaveInitialReceivingAddress() async {
    // epiccash seems ok with nothing here?
  }

  @override
  Future<void> init({bool? isRestore}) async {
    if (isRestore != true) {
      // Password presence is the durable "wallet provisioned" marker; the
      // old wallet-handle marker was process-scoped.
      final existingPassword = await secureStorageInterface.read(
        key: '${walletId}_password',
      );

      if (existingPassword == null) {
        await updateNode();
        final mnemonicString = await getMnemonic();

        final String password = generatePassword();
        final String stringConfig = await _getConfig();
        final MwcMqsConfigModel mwcmqsConfig = await getMwcMqsConfig();
        await secureStorageInterface.write(
          key: '${walletId}_config',
          value: stringConfig,
        );
        await secureStorageInterface.write(
          key: '${walletId}_password',
          value: password,
        );
        await secureStorageInterface.write(
          key: '${walletId}_mwcmqsConfig',
          value: mwcmqsConfig.toString(),
        );

        final String name = walletId;

        await libMwc.initializeNewWallet(
          config: stringConfig,
          mnemonic: mnemonicString,
          password: password,
          name: name,
        );

        //Open wallet
        await _ensureWalletOpen();
        //Store MwcMqs address info
        await _generateAndStoreReceivingAddressForIndex(0);

        // subtract a couple days to ensure we have a buffer for SWB
        final bufferedCreateHeight = _calculateRestoreHeightFrom(
          date: DateTime.now().subtract(const Duration(days: 2)),
        );

        final mimblewimblecoinData = ExtraMimblewimblecoinWalletInfo(
          receivingIndex: 0,
          changeIndex: 0,
          slatesToAddresses: {},
          slatesToCommits: {},
          lastScannedBlock: bufferedCreateHeight,
          restoreHeight: bufferedCreateHeight,
          creationHeight: bufferedCreateHeight,
        );

        await info.updateExtraMimblewimblecoinWalletInfo(
          mimblewimblecoinData: mimblewimblecoinData,
          isar: mainDB.isar,
        );
      } else {
        try {
          await _ensureWalletOpen();

          await updateNode();
        } catch (e, s) {
          // do nothing, still allow user into wallet
          Logging.instance.e("$runtimeType init() failed: $e\n$s");
        }
      }
    }

    return await super.init();
  }

  @override
  Future<TxData> confirmSend({required TxData txData}) async {
    try {
      final wallet = await _ensureWalletOpen();
      final MwcMqsConfigModel mwcmqsConfig = await getMwcMqsConfig();

      // TODO determine whether it is worth sending change to a change address.

      final String receiverAddress = txData.recipients!.first.address;

      //if (!receiverAddress.startsWith("http://") ||
      //    !receiverAddress.startsWith("https://")) {
      //  final bool isMwcmqsConnected = await _testMwcmqsServer(
      //    mwcmqsConfig,
      //  );
      //  if (!isMwcmqsConnected) {
      //    throw Exception(
      //        "Failed to send TX : Unable to reach mimblewimblecoin server");
      //  }
      //}

      ({String commitId, String slateId}) transaction;

      if (receiverAddress.startsWith("http://") ||
          receiverAddress.startsWith("https://")) {
        transaction = await libMwc.txHttpSend(
          wallet: wallet,
          selectionStrategyIsAll: 0,
          minimumConfirmations: cryptoCurrency.minConfirms,
          message: txData.noteOnChain ?? "",
          amount: txData.recipients!.first.amount.raw.toInt(),
          address: txData.recipients!.first.address,
        );
      } else if (receiverAddress.startsWith("mwcmqs://")) {
        transaction = await libMwc.createTransaction(
          wallet: wallet,
          amount: txData.recipients!.first.amount.raw.toInt(),
          address: txData.recipients!.first.address,
          secretKeyIndex: 0,
          mwcmqsConfig: mwcmqsConfig.toString(),
          minimumConfirmations: cryptoCurrency.minConfirms,
          note: txData.noteOnChain!,
        );
      } else {
        throw Exception(
          "Unsupported address format: $receiverAddress. Please use a valid address.",
        );
      }

      final Map<String, String> txAddressInfo = {};
      txAddressInfo['from'] = (await getCurrentReceivingAddress())!.value;
      txAddressInfo['to'] = txData.recipients!.first.address;
      await _putSendToAddresses(transaction, txAddressInfo);

      return txData.copyWith(txid: transaction.slateId);
    } catch (e, s) {
      Logging.instance.e("Mimblewimblecoin confirmSend: $e\n$s");
      rethrow;
    }
  }

  @override
  Future<TxData> prepareSend({required TxData txData}) async {
    try {
      if (txData.recipients?.length != 1) {
        throw Exception(
          "Mimblewimblecoin prepare send requires a single recipient!",
        );
      }

      TxRecipient recipient = txData.recipients!.first;
      final String receiverAddress = recipient.address;

      // Check if this is a slatepack being provided instead of an address.
      if (isSlatepack(receiverAddress)) {
        // For slatepack input, we need different handling
        // This would be used for receiving/finalizing slatepacks.
        return txData.copyWith(
          fee: Amount.zeroWith(fractionDigits: cryptoCurrency.fractionDigits),
          otherData: jsonEncode({'isSlatepackInput': true}),
        );
      }

      // For regular address-based sends, calculate fee
      final int realFee = await _nativeFee(recipient.amount.raw.toInt());
      final feeAmount = Amount(
        rawValue: BigInt.from(realFee),
        fractionDigits: cryptoCurrency.fractionDigits,
      );

      if (feeAmount > info.cachedBalance.spendable) {
        throw Exception(
          "Mimblewimblecoin prepare send fee is greater than available balance!",
        );
      }

      if (info.cachedBalance.spendable == recipient.amount) {
        recipient = TxRecipient(
          address: recipient.address,
          amount: recipient.amount - feeAmount,
          isChange: recipient.isChange,
          addressType: AddressType.mimbleWimble,
        );
      }

      // Determine transaction method based on address format.
      String txMethod = 'unknown';
      if (isMwcmqsAddress(receiverAddress)) {
        txMethod = 'mwcmqs';
      } else if (isHttpAddress(receiverAddress)) {
        txMethod = 'http';
      } else if (validateMwcAddress(receiverAddress)) {
        txMethod = 'slatepack'; // Manual slatepack exchange.
      }

      return txData.copyWith(
        recipients: [recipient],
        fee: feeAmount,
        otherData: jsonEncode({'transactionMethod': txMethod}),
      );
    } catch (e, s) {
      Logging.instance.e("Mimblewimblecoin prepareSend: $e\n$s");
      rethrow;
    }
  }

  @override
  Future<void> recover({required bool isRescan}) async {
    try {
      await refreshMutex.protect(() async {
        if (isRescan) {
          // clear blockchain info
          await mainDB.deleteWalletBlockchainData(walletId);

          await info.updateExtraMimblewimblecoinWalletInfo(
            mimblewimblecoinData: info.mimblewimblecoinData!.copyWith(
              lastScannedBlock: info.mimblewimblecoinData!.restoreHeight,
            ),
            isar: mainDB.isar,
          );

          unawaited(_startScans());
        } else {
          await updateNode();
          final String password = generatePassword();

          final String stringConfig = await _getConfig();
          final MwcMqsConfigModel mwcmqsConfig = await getMwcMqsConfig();

          await secureStorageInterface.write(
            key: '${walletId}_config',
            value: stringConfig,
          );
          await secureStorageInterface.write(
            key: '${walletId}_password',
            value: password,
          );

          await secureStorageInterface.write(
            key: '${walletId}_mwcmqsConfig',
            value: mwcmqsConfig.toString(),
          );

          await libMwc.recoverWallet(
            config: stringConfig,
            password: password,
            mnemonic: await getMnemonic(),
            name: info.walletId,
          );

          final mimblewimblecoinData = ExtraMimblewimblecoinWalletInfo(
            receivingIndex: 0,
            changeIndex: 0,
            slatesToAddresses: {},
            slatesToCommits: {},
            lastScannedBlock: info.restoreHeight,
            restoreHeight: info.restoreHeight,
            creationHeight:
                info.mimblewimblecoinData?.creationHeight ?? info.restoreHeight,
          );

          await info.updateExtraMimblewimblecoinWalletInfo(
            mimblewimblecoinData: mimblewimblecoinData,
            isar: mainDB.isar,
          );

          //Open Wallet
          await _ensureWalletOpen();

          await _generateAndStoreReceivingAddressForIndex(
            mimblewimblecoinData.receivingIndex,
          );
        }
      });

      unawaited(refresh());
    } catch (e, s) {
      Logging.instance.i(
        "Exception rethrown from electrumx_mixin recover(): $e\n$s",
      );

      rethrow;
    }
  }

  @override
  Future<void> refresh() async {
    // Awaiting this lock could be dangerous.
    // Since refresh is periodic (generally)
    if (refreshMutex.isLocked) {
      return;
    }

    try {
      // this acquire should be almost instant due to above check.
      // Slight possibility of race but should be irrelevant
      await refreshMutex.acquire();

      GlobalEventBus.instance.fire(
        WalletSyncStatusChangedEvent(
          WalletSyncStatus.syncing,
          walletId,
          cryptoCurrency,
        ),
      );

      // if (info.epicData?.creationHeight == null) {
      //   await info.updateExtraEpiccashWalletInfo(epicData: inf, isar: isar)
      //   await epicUpdateCreationHeight(await chainHeight);
      // }

      // this will always be zero????
      final int curAdd = await _getCurrentIndex();
      await _generateAndStoreReceivingAddressForIndex(curAdd);

      await _startScans();

      unawaited(_startSync());

      GlobalEventBus.instance.fire(RefreshPercentChangedEvent(0.0, walletId));
      await updateChainHeight();

      GlobalEventBus.instance.fire(RefreshPercentChangedEvent(0.1, walletId));

      //  if (this is MultiAddressInterface) {
      //   await (this as MultiAddressInterface)
      //       .checkReceivingAddressForTransactions();
      // }

      GlobalEventBus.instance.fire(RefreshPercentChangedEvent(0.2, walletId));

      // // TODO: [prio=low] handle this differently. Extra modification of this file for coin specific functionality should be avoided.
      // if (this is MultiAddressInterface) {
      //   await (this as MultiAddressInterface)
      //       .checkChangeAddressForTransactions();
      // }
      GlobalEventBus.instance.fire(RefreshPercentChangedEvent(0.3, walletId));

      GlobalEventBus.instance.fire(RefreshPercentChangedEvent(0.50, walletId));
      final fetchFuture = updateTransactions();
      // if (currentHeight != storedHeight) {
      GlobalEventBus.instance.fire(RefreshPercentChangedEvent(0.60, walletId));

      GlobalEventBus.instance.fire(RefreshPercentChangedEvent(0.70, walletId));

      await fetchFuture;
      GlobalEventBus.instance.fire(RefreshPercentChangedEvent(0.80, walletId));

      // await getAllTxsToWatch();

      GlobalEventBus.instance.fire(RefreshPercentChangedEvent(0.90, walletId));

      await updateBalance();

      GlobalEventBus.instance.fire(RefreshPercentChangedEvent(1.0, walletId));
      GlobalEventBus.instance.fire(
        WalletSyncStatusChangedEvent(
          WalletSyncStatus.synced,
          walletId,
          cryptoCurrency,
        ),
      );

      if (shouldAutoSync) {
        timer ??= Timer.periodic(const Duration(seconds: 150), (timer) async {
          // chain height check currently broken
          // if ((await chainHeight) != (await storedChainHeight)) {

          // TODO: [prio=med] some kind of quick check if wallet needs to refresh to replace the old refreshIfThereIsNewData call
          // if (await refreshIfThereIsNewData()) {
          unawaited(refresh());

          // }
          // }
        });
      }
    } catch (error, strace) {
      GlobalEventBus.instance.fire(
        NodeConnectionStatusChangedEvent(
          NodeConnectionStatus.disconnected,
          walletId,
          cryptoCurrency,
        ),
      );
      GlobalEventBus.instance.fire(
        WalletSyncStatusChangedEvent(
          WalletSyncStatus.unableToSync,
          walletId,
          cryptoCurrency,
        ),
      );
      Logging.instance.e(
        "Caught exception in refreshWalletData(): $error\n$strace",
      );
    } finally {
      refreshMutex.release();
    }
  }

  @override
  Future<void> updateBalance() async {
    try {
      final balances = await _allWalletBalances();
      final balance = Balance(
        total: Amount.fromDecimal(
          Decimal.parse(balances.total.toString()) +
              Decimal.parse(balances.awaitingFinalization.toString()),
          fractionDigits: cryptoCurrency.fractionDigits,
        ),
        spendable: Amount.fromDecimal(
          Decimal.parse(balances.spendable.toString()),
          fractionDigits: cryptoCurrency.fractionDigits,
        ),
        blockedTotal: Amount.zeroWith(
          fractionDigits: cryptoCurrency.fractionDigits,
        ),
        pendingSpendable: Amount.fromDecimal(
          Decimal.parse(balances.pending.toString()),
          fractionDigits: cryptoCurrency.fractionDigits,
        ),
      );

      await info.updateBalance(newBalance: balance, isar: mainDB.isar);
    } catch (e, s) {
      Logging.instance.e(
        "Mimblewimblecoin wallet failed to update balance: $e\n$s",
      );
    }
  }

  @override
  Future<void> updateTransactions() async {
    try {
      final wallet = await _ensureWalletOpen();
      const refreshFromNode = 1;

      final myAddresses = await mainDB
          .getAddresses(walletId)
          .filter()
          .typeEqualTo(AddressType.mimbleWimble)
          .and()
          .subTypeEqualTo(AddressSubType.receiving)
          .and()
          .valueIsNotEmpty()
          .valueProperty()
          .findAll();
      final myAddressesSet = myAddresses.toSet();

      final transactions = await libMwc.getTransactions(
        wallet: wallet,
        refreshFromNode: refreshFromNode,
      );

      final List<TransactionV2> txns = [];

      final slatesToCommits = info.mimblewimblecoinData?.slatesToCommits ?? {};

      for (final tx in transactions) {
        Logging.instance.i("tx: $tx");

        final isIncoming =
            libMwc.txTypeIsReceived(tx.txType) ||
            libMwc.txTypeIsReceiveCancelled(tx.txType);
        final slateId = tx.txSlateId;
        final commitId = slatesToCommits[slateId]?['commitId'] as String?;
        final numberOfMessages = tx.messages?.length;
        final onChainNote = tx.messages?.first.message;
        final addressFrom = slatesToCommits[slateId]?["from"] as String?;
        final addressTo = slatesToCommits[slateId]?["to"] as String?;

        final credit = int.parse(tx.amountCredited);
        final debit = int.parse(tx.amountDebited);
        final fee = int.tryParse(tx.fee ?? "0") ?? 0;

        // hack Mimblewimblecoin tx data into inputs and outputs
        final List<OutputV2> outputs = [];
        final List<InputV2> inputs = [];
        final addressFromIsMine = myAddressesSet.contains(addressFrom);
        final addressToIsMine = myAddressesSet.contains(addressTo);

        OutputV2 output = OutputV2.isarCantDoRequiredInDefaultConstructor(
          scriptPubKeyHex: "00",
          valueStringSats: credit.toString(),
          addresses: [if (addressFrom != null) addressFrom],
          walletOwns: true,
        );
        final InputV2 input = InputV2.isarCantDoRequiredInDefaultConstructor(
          scriptSigHex: null,
          scriptSigAsm: null,
          sequence: null,
          outpoint: null,
          addresses: [if (addressTo != null) addressTo],
          valueStringSats: debit.toString(),
          witness: null,
          innerRedeemScriptAsm: null,
          coinbase: null,
          walletOwns: true,
        );

        final TransactionType txType;
        if (isIncoming) {
          if (addressToIsMine && addressFromIsMine) {
            txType = TransactionType.sentToSelf;
          } else {
            txType = TransactionType.incoming;
          }
          output = output.copyWith(
            addresses: [
              myAddressesSet.first, // Must be changed if we ever do more than a single wallet address!!!
            ],
            walletOwns: true,
          );
        } else {
          // For outgoing transactions, check if we have a slatepack address to analyze
          TransactionType determinedType = TransactionType.outgoing;

          // Try to get better type determination for slatepack transactions
          if (addressTo != null) {
            try {
              final slatepackType = await getSlatepackTransactionType(
                addressTo,
              );
              if (slatepackType == 'Incoming') {
                determinedType = TransactionType.incoming;
              } else if (slatepackType == 'Outgoing') {
                determinedType = TransactionType.outgoing;
              }
              // If slatepackType is 'Unknown', we keep the original outgoing type
            } catch (e) {
              // If analysis fails, keep original type determination
              Logging.instance.w(
                "Failed to analyze slatepack for better type detection: $e",
              );
            }
          }

          txType = determinedType;
        }

        outputs.add(output);
        inputs.add(input);

        final otherData = {
          "isMimblewimblecoinTransaction": true,
          "numberOfMessages": numberOfMessages,
          "slateId": slateId,
          "onChainNote": onChainNote,
          "isCancelled":
              libMwc.txTypeIsSentCancelled(tx.txType) ||
              libMwc.txTypeIsReceiveCancelled(tx.txType),
          "overrideFee": Amount(
            rawValue: BigInt.from(fee),
            fractionDigits: cryptoCurrency.fractionDigits,
          ).toJsonString(),
        };

        final txn = TransactionV2(
          walletId: walletId,
          blockHash: null,
          hash: commitId ?? tx.id.toString(),
          txid: commitId ?? tx.id.toString(),
          timestamp:
              DateTime.parse(tx.creationTs).millisecondsSinceEpoch ~/ 1000,
          height: tx.confirmed ? tx.kernelLookupMinHeight ?? 1 : null,
          inputs: List.unmodifiable(inputs),
          outputs: List.unmodifiable(outputs),
          version: 0,
          type: txType,
          subType: TransactionSubType.none,
          otherData: jsonEncode(otherData),
        );

        txns.add(txn);
      }

      await mainDB.isar.writeTxn(() async {
        await mainDB.isar.transactionV2s
            .where()
            .walletIdEqualTo(walletId)
            .deleteAll();
        await mainDB.isar.transactionV2s.putAll(txns);
      });
    } catch (e, s) {
      Logging.instance.w(
        "${cryptoCurrency.runtimeType} ${cryptoCurrency.network} net wallet"
        " \"${info.name}\"_${info.walletId} updateTransactions() failed: $e\n$s",
      );
    }
  }

  @override
  Future<bool> updateUTXOs() async {
    // not used for mimblewimblecoin
    return false;
  }

  @override
  Future<void> updateNode() async {
    _mimblewimblecoinNode = getCurrentNode();

    final walletDir = await _currentWalletDirPath();
    await _ensureApiSecret(walletDir);

    // TODO: [prio=low] move this out of secure storage if secure storage not needed
    final String stringConfig = await _getConfig();
    await secureStorageInterface.write(
      key: '${walletId}_config',
      value: stringConfig,
    );

    // unawaited(refresh());
  }

  @override
  Future<bool> pingCheck() async {
    try {
      final node = nodeService.getPrimaryNodeFor(currency: cryptoCurrency);
      return await testMwcNodeConnection(
            NodeFormData()
              ..host = node!.host
              ..useSSL = node.useSSL
              ..port = node.port
              ..apiSecret = node.nodeApiSecret,
          ) !=
          null;
    } catch (e, s) {
      Logging.instance.i("$e\n$s");
      return false;
    }
  }

  @override
  Future<void> updateChainHeight() async {
    final config = await _getRealConfig();
    final latestHeight = await libMwc.getChainHeight(config: config);
    await info.updateCachedChainHeight(
      newHeight: latestHeight,
      isar: mainDB.isar,
    );
  }

  @override
  Future<Amount> estimateFeeFor(Amount amount, BigInt feeRate) async {
    // setting ifErrorEstimateFee doesn't do anything as its not used in the nativeFee function?????
    final int currentFee = await _nativeFee(
      amount.raw.toInt(),
      ifErrorEstimateFee: true,
    );
    return Amount(
      rawValue: BigInt.from(currentFee),
      fractionDigits: cryptoCurrency.fractionDigits,
    );
  }

  @override
  Future<FeeObject> get fees async {
    // this wasn't done before the refactor either so...
    // TODO: implement _getFees
    return FeeObject(
      numberOfBlocksFast: 10,
      numberOfBlocksAverage: 10,
      numberOfBlocksSlow: 10,
      fast: BigInt.one,
      medium: BigInt.one,
      slow: BigInt.one,
    );
  }

  @override
  Future<TxData> updateSentCachedTxData({required TxData txData}) async {
    // TODO: [prio=low] Was not used before refactor so maybe not required(?)
    return txData;
  }

  @override
  Future<void> exit() async {
    timer?.cancel();
    timer = null;
    await super.exit();
    Logging.instance.i("Mimblewimblecoin_wallet exit finished");
  }
}

Future<String> deleteMimblewimblecoinWallet({
  required String walletId,
  required String walletDir,
  required SecureStorageInterface secureStore,
}) async {
  final config = await secureStore.read(key: '${walletId}_config');
  if (config == null) {
    throw StateError("Missing MWC configuration");
  }
  try {
    // The saved directory can be stale after a move or a restore.
    final current = jsonDecode(config) as Map<String, dynamic>;
    current["wallet_dir"] = walletDir;
    // Rust deleteWallet ignores the handle param.
    return await libMwc.deleteWallet(wallet: "", config: jsonEncode(current));
  } catch (e, s) {
    Logging.instance.w("MWC deletion failed (${e.runtimeType})", stackTrace: s);
    return "deleteMimblewimblecoinWallet($walletId) failed...";
  }
}
