import 'dart:async';

import 'package:flutter/foundation.dart' show protected;
import 'package:isar_community/isar.dart';

import '../../../dto/ordinals/inscription_data.dart';
import '../../../models/input.dart';
import '../../../models/isar/models/blockchain_data/address.dart';
import '../../../models/isar/models/blockchain_data/utxo.dart';
import '../../../models/isar/ordinal.dart';
import '../../../services/ord_api.dart';
import '../../../utilities/amount/amount.dart';
import '../../../utilities/enums/fee_rate_type_enum.dart';
import '../../../utilities/logger.dart';
import '../../crypto_currency/crypto_currency.dart';
import '../../crypto_currency/interfaces/electrumx_currency_interface.dart';
import '../../models/tx_data.dart';
import 'accounts_interface.dart';
import 'electrumx_interface.dart';

mixin OrdinalsInterface<T extends ElectrumXCurrencyInterface>
    on ElectrumXInterface<T> {
  /// Subclasses must provide the base URL for their ord server.
  /// e.g. 'https://ord-litecoin.stackwallet.com'
  String get ordServerBaseUrl;

  late final OrdAPI _ordAPI = OrdAPI(baseUrl: ordServerBaseUrl);

  // The configured ord server indexes Litecoin mainnet.
  bool get _usesOrdIndexer =>
      cryptoCurrency.network == CryptoCurrencyNetwork.main;

  // Pass the check from checkBlockUTXO to the row built by parseUTXO.
  final _parsedChecks = Expando<List<String>>();

  Future<List<String>> _inscriptionIds(
    String txid,
    int vout,
    int? height,
    String? hash, {
    UTXO? utxo,
  }) async {
    if (hash == null || hash.isEmpty || height == null || height <= 0) {
      return _ordAPI.getInscriptionIdsForOutput(txid, vout, height, hash);
    }

    final db = mainDB.isar;
    final stored =
        utxo ?? await db.utxos.getByTxidWalletIdVout(txid, walletId, vout);
    final saved = stored?.blockHash == hash && stored?.blockHeight == height
        ? stored?.checkedInscriptionIds
        : null;
    if (saved != null) return saved;
    var ids = await _ordAPI.getInscriptionIdsForOutput(
      txid,
      vout,
      height,
      hash,
    );
    if (ids.isEmpty) {
      // An empty reply must never turn a recorded inscription into a cached
      // spendable output, including one whose metadata is unavailable.
      ids = await db.ordinals
          .where()
          .walletIdEqualTo(walletId)
          .filter()
          .utxoTXIDEqualTo(txid)
          .utxoVOUTEqualTo(vout)
          .inscriptionIdProperty()
          .findAll();
      if (ids.isEmpty && stored?.blockedReason == "Ordinal") {
        throw const FormatException(
          'Ord disagrees with a recorded inscription',
        );
      }
    }
    if (utxo == null) return ids;
    return db.writeTxn(() async {
      final current = await db.utxos.getByTxidWalletIdVout(
        txid,
        walletId,
        vout,
      );
      if (current == null ||
          current.blockHash != hash ||
          current.blockHeight != height) {
        throw StateError('Output changed while checking inscriptions');
      }
      final prior = current.checkedInscriptionIds;
      if (prior != null && (prior.isNotEmpty || ids.isEmpty)) return prior;
      await db.utxos.put(current.withInscriptionCheck(ids));
      return ids;
    });
  }

  @override
  Future<UTXO> parseUTXO({required Map<String, dynamic> jsonUTXO}) async {
    final utxo = await super.parseUTXO(jsonUTXO: jsonUTXO);
    final ids = _parsedChecks[jsonUTXO];
    _parsedChecks[jsonUTXO] = null;
    return ids == null ? utxo : utxo.withInscriptionCheck(ids);
  }

  Future<List<String>?> _lookupInscriptions(
    String txid,
    int vout,
    int? height,
    String? hash, {
    UTXO? utxo,
  }) async {
    try {
      return await _inscriptionIds(txid, vout, height, hash, utxo: utxo);
    } catch (e, s) {
      Logging.instance.e(
        "Ord API output check failure!",
        error: e,
        stackTrace: s,
      );
      return null;
    }
  }

  @override
  Future<List<UTXO>> automaticInputCandidates({
    bool checkUnverified = true,
    void Function(UTXO)? onUnverified,
    void Function(UTXO)? onInscribed,
  }) async {
    if (checkUnverified && _usesOrdIndexer) {
      for (final utxo in await super.automaticInputCandidates()) {
        if (utxo.blockedReason != "Ordinal" &&
            utxo.checkedInscriptionIds == null) {
          await _lookupInscriptions(
            utxo.txid,
            utxo.vout,
            utxo.blockHeight,
            utxo.blockHash,
            utxo: utxo,
          );
        }
      }
    }

    // A refresh or a user freeze can change a row during the HTTP requests.
    // Select from the current rows and inscription records in one snapshot.
    return mainDB.isar.txn(() async {
      final known =
          (await mainDB.isar.ordinals
                  .where()
                  .walletIdEqualTo(walletId)
                  .findAll())
              .map((o) => (o.utxoTXID, o.utxoVOUT))
              .toSet();
      final verified = <UTXO>[];
      for (final utxo in await super.automaticInputCandidates()) {
        final ids = utxo.checkedInscriptionIds;
        if (utxo.blockedReason == "Ordinal" ||
            known.contains((utxo.txid, utxo.vout)) ||
            (_usesOrdIndexer && ids != null && ids.isNotEmpty)) {
          onInscribed?.call(utxo);
        } else if (_usesOrdIndexer && ids == null) {
          onUnverified?.call(utxo);
        } else {
          verified.add(utxo);
        }
      }
      return verified;
    });
  }

  Future<void> refreshInscriptions() async {
    if (!_usesOrdIndexer) return;
    try {
      final utxos = await mainDB.getUTXOs(walletId).findAll();

      final refreshed = <(String, int, String), Ordinal>{};

      for (final utxo in utxos) {
        try {
          final ids = await _inscriptionIds(
            utxo.txid,
            utxo.vout,
            utxo.blockHeight,
            utxo.blockHash,
            utxo: utxo,
          );

          for (final inscriptionId in ids) {
            try {
              final json = await _ordAPI.getInscriptionData(inscriptionId);
              final data = InscriptionData.fromOrdJson(
                json,
                _ordAPI.contentUrl(inscriptionId),
              );
              if (data.inscriptionId == inscriptionId &&
                  data.output == "${utxo.txid}:${utxo.vout}") {
                refreshed[(utxo.txid, utxo.vout, inscriptionId)] =
                    Ordinal.fromInscriptionData(data, walletId);
              }
            } catch (e) {
              Logging.instance.w(
                "Failed to fetch inscription $inscriptionId: $e",
              );
            }
          }
        } catch (e) {
          Logging.instance.w(
            "Failed to check output ${utxo.txid}:${utxo.vout}: $e",
          );
        }
      }

      await mainDB.isar.writeTxn(() async {
        // An inscription cannot leave an unspent outpoint. Prune only spent
        // outputs and keep known metadata across incomplete indexer responses.
        final unspent = (await mainDB.getUTXOs(walletId).findAll())
            .map((u) => (u.txid, u.vout))
            .toSet();
        final existing = await mainDB.isar.ordinals
            .where()
            .walletIdEqualTo(walletId)
            .findAll();
        bool stillOwned(Ordinal o) =>
            unspent.contains((o.utxoTXID, o.utxoVOUT));
        await mainDB.isar.ordinals.deleteAll([
          for (final o in existing)
            if (!stillOwned(o)) o.id,
        ]);
        for (final o in existing) {
          refreshed[(o.utxoTXID, o.utxoVOUT, o.inscriptionId)]?.id = o.id;
        }
        await mainDB.isar.ordinals.putAll(
          refreshed.values.where(stillOwned).toList(),
        );
      });
    } catch (e, s) {
      Logging.instance.w(
        "$runtimeType failed refreshInscriptions(): ",
        error: e,
        stackTrace: s,
      );
    }
  }

  // A user's explicit send of a known inscription can spend its automatic
  // lock. Scope that exception to this prepare and the matching confirmation.
  // A stale input copied into a separate payment carries no such authority.
  final _ordinalApprovals = Expando<UTXO>();

  @protected
  bool approvesOrdinal(UTXO candidate) =>
      identical(Zone.current[_ordinalApprovals], candidate);

  @protected
  Future<TxData> confirmWithOrdinal(
    TxData draft,
    Future<TxData> Function() confirm,
  ) {
    final recipients = draft.recipients;
    final approved = recipients == null ? null : _ordinalApprovals[recipients];
    if (approved == null) return confirm();
    return runZoned(confirm, zoneValues: {_ordinalApprovals: approved});
  }

  /// Build a transaction that sends the ordinal UTXO to [recipientAddress].
  ///
  /// Uses coin-control send-all from the single ordinal UTXO so the ordinal
  /// (at input offset 0) lands on the only output (the recipient) via FIFO.
  /// If the UTXO value can't cover the fee, an exception is thrown.
  Future<TxData> prepareOrdinalSend({
    required UTXO ordinalUtxo,
    required String recipientAddress,
    FeeRateType feeRateType = FeeRateType.average,
  }) async {
    final source = this is AccountsInterface
        ? (this as AccountsInterface).accountSession.source
        : null;
    final ordinal = await mainDB.isar.ordinals
        .where()
        .filter()
        .walletIdEqualTo(walletId)
        .utxoTXIDEqualTo(ordinalUtxo.txid)
        .utxoVOUTEqualTo(ordinalUtxo.vout)
        .findFirst();
    if (ordinalUtxo.isBlocked &&
        (ordinal == null || ordinalUtxo.blockedReason != 'Ordinal')) {
      throw StateError('This output is frozen');
    }
    // Unblock only the copy explicitly selected for this send.
    final utxoForTx = ordinalUtxo.copyWith(isBlocked: false);
    final utxoValue = Amount(
      rawValue: BigInt.from(ordinalUtxo.value),
      fractionDigits: cryptoCurrency.fractionDigits,
    );

    final txData = TxData(
      accountSource: source,
      feeRateType: feeRateType,
      recipients: [
        TxRecipient(
          address: recipientAddress,
          amount: utxoValue,
          isChange: false,
          addressType:
              cryptoCurrency.getAddressType(recipientAddress) ??
              AddressType.unknown,
        ),
      ],
      utxos: {StandardInput(utxoForTx)},
      ignoreCachedBalanceChecks: true,
      note: 'Send ordinal #${ordinal?.inscriptionNumber ?? "unknown"}',
    );

    if (!ordinalUtxo.isBlocked) return prepareSend(txData: txData);
    final draft = await runZoned(
      () => prepareSend(txData: txData),
      zoneValues: {_ordinalApprovals: utxoForTx},
    );
    _ordinalApprovals[draft.recipients!] = utxoForTx;
    return draft;
  }

  // =================== Overrides =============================================

  @override
  Future<({bool blocked, String? blockedReason, String? utxoLabel})>
  checkBlockUTXO(
    Map<String, dynamic> jsonUTXO,
    String? scriptPubKeyHex,
    Map<String, dynamic> jsonTX,
    String? utxoOwnerAddress,
  ) async {
    bool shouldBlock = false;
    String? blockReason;
    String? label;

    final txid = jsonTX["txid"] as String;
    final vout = jsonUTXO["tx_pos"] as int;
    final utxoAmount = jsonUTXO["value"] as int;

    final ids = _usesOrdIndexer
        ? await _lookupInscriptions(
            txid,
            vout,
            jsonUTXO["height"] as int?,
            jsonTX["blockhash"] as String?,
          )
        : null;
    _parsedChecks[jsonUTXO] = ids;
    if (ids?.isNotEmpty == true) {
      shouldBlock = true;
      blockReason = "Ordinal";
      label = "Ordinal detected at output";
    } else if (utxoAmount <= 10000) {
      shouldBlock = true;
      blockReason = "May contain ordinal";
      label = "Possible ordinal";
    }

    return (blockedReason: blockReason, blocked: shouldBlock, utxoLabel: label);
  }
}
