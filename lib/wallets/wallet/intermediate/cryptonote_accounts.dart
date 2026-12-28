import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:isar_community/isar.dart';
import 'package:mutex/mutex.dart';

import '../../../models/balance.dart';
import '../../../models/input.dart';
import '../../../models/isar/models/blockchain_data/address.dart';
import '../../../models/isar/models/blockchain_data/utxo.dart';
import '../../../models/isar/models/blockchain_data/v2/transaction_v2.dart';
import '../../../services/event_bus/events/global/updated_in_background_event.dart';
import '../../../services/event_bus/global_event_bus.dart';
import '../../../utilities/amount/amount.dart';
import '../../../utilities/enums/fee_rate_type_enum.dart';
import '../../../utilities/logger.dart';
import '../../../wl_gen/interfaces/cs_monero_interface.dart';
import '../../../wl_gen/interfaces/cs_salvium_interface.dart'
    show WrappedWallet;
import '../../crypto_currency/intermediate/cryptonote_currency.dart';
import '../../isar/models/wallet_info.dart';
import '../../models/account_activity.dart';
import '../../models/account_address_reuse.dart';
import '../../models/tx_data.dart';
import '../../models/cryptonote_history.dart';
import '../wallet_mixin_interfaces/accounts_interface.dart';
import 'cryptonote_wallet.dart';

/// Serialized inside WalletInfo, which already travels in encrypted backups.
/// Indices are positions, so there are no wallet IDs to remap. Never import
/// balances, addresses or a spending authority from a backup.
final class AccountMetadata {
  const AccountMetadata(this.label, this.last, this.hidden, this.labels);
  static const key = 'wallet2AccountsV1';
  static const maxAccounts = 256;
  static const maxAddresses = 10000;
  static void checkSize(int accounts, int addresses) {
    if (accounts > maxAccounts || addresses > maxAddresses) {
      throw const FormatException('Account backup limit exceeded');
    }
  }

  final String label;
  final int last;
  final bool hidden;
  final Map<int, String> labels;

  static String checkLabel(String label) {
    if (label.length > 256 || label.contains('\x00')) {
      throw const FormatException('Invalid account label');
    }
    return label;
  }

  Map<String, dynamic> toJson() => {
    'label': label,
    'last': last,
    'hidden': hidden,
    'labels': {for (final e in labels.entries) e.key.toString(): e.value},
  };

  static List<AccountMetadata> read(Object? data) {
    if (data == null) return const [];
    if (data is! List || data.length > maxAccounts) {
      throw const FormatException('Invalid account count');
    }
    final accounts = <AccountMetadata>[];
    var count = 0;
    for (final row in data) {
      if (row
          case {
            'label': final String label,
            'last': final int last,
            'hidden': final bool hidden,
            'labels': final Map<String, dynamic> labels,
          }
          when last >= 0 && last < maxAddresses && labels.length <= last) {
        count += last + 1;
        checkSize(data.length, count);
        final parsed = <int, String>{};
        for (final entry in labels.entries) {
          final i = int.tryParse(entry.key);
          if (i == null ||
              i.toString() != entry.key ||
              i < 1 ||
              i > last ||
              entry.value is! String) {
            throw const FormatException('Invalid address label');
          }
          parsed[i] = checkLabel(entry.value as String);
        }
        accounts.add(AccountMetadata(checkLabel(label), last, hidden, parsed));
      } else {
        throw const FormatException('Invalid account metadata');
      }
    }
    return accounts;
  }
}

/// Shared only by adapters backed by a wallet2 account/subaddress hierarchy.
mixin CryptonoteAccounts<T extends CryptonoteCurrency> on CryptonoteWallet<T>
    implements AccountsInterface {
  CsAccountApi get accountApi;
  FutureOr<Address> addressFor({required int index, int account = 0});

  @override
  late final accountSession = AccountSession(walletId);
  final _accountLock = Mutex();
  WrappedWallet? _loaded;
  final _cursors = <int, int>{};
  final _labels = <int, Map<int, String>>{};
  final _hidden = <int>{};

  @override
  Set<AccountOperation> get accountOperations => {
    AccountOperation.create,
    AccountOperation.rename,
    AccountOperation.hide,
    AccountOperation.receive,
    AccountOperation.history,
    if (!info.isViewOnly) AccountOperation.spend,
  };

  WalletAccountRef accountRef(int index) =>
      WalletAccountRef(walletId, '$index');

  int accountIndex(WalletAccountRef ref) =>
      int.parse(accountSession.lookup(ref).ref.accountId);

  int requireSpendAccount(AccountSource? source) {
    if (wallet == null || !identical(wallet, _loaded) || info.isViewOnly) {
      throw StateError('Wallet unavailable for spending');
    }
    return accountIndex(accountSession.requireSource(source));
  }

  Balance _balance(BigInt total, BigInt unlocked, BigInt frozen) {
    Amount amount(BigInt raw) =>
        Amount(rawValue: raw, fractionDigits: cryptoCurrency.fractionDigits);
    final available = info.isViewOnly ? BigInt.zero : unlocked;
    return Balance(
      total: amount(total + frozen),
      spendable: amount(available),
      pendingSpendable: amount(total - available),
      blockedTotal: amount(frozen),
    );
  }

  Future<BigInt> _unlocked(WrappedWallet native, int major) async {
    final amount = await accountApi.getUnlockedBalance(
      native,
      accountIndex: major,
    );
    if (amount == null) throw StateError('Source balance is unavailable');
    return amount;
  }

  Future<CsPendingTransaction> createAccountStake(
    WrappedWallet native, {
    required CsRecipient output,
    required int priority,
    required int accountIndex,
    required int currentHeight,
    required List<StandardInput>? preferredInputs,
  }) => throw UnsupportedError('This wallet cannot stake');

  final _prepareSendMutex = Mutex();

  // After a rescan, wallet2 can lose its frozen flags. An Isar block is a
  // veto only. It can never authorize spending, freezing or thawing a coin.
  Future<bool Function(CsOutput)?> _cachedBlocks() async {
    final blocked = await mainDB
        .getUTXOs(walletId)
        .filter()
        .isBlockedEqualTo(true)
        .findAll();
    if (blocked.isEmpty) return null;
    final points = {for (final u in blocked) (u.txid, u.vout)};
    final images = {for (final u in blocked) u.keyImage};
    return (CsOutput o) =>
        points.contains((o.hash, o.vout)) || images.contains(o.keyImage);
  }

  Future<void> checkFrozenInputs(AccountSource? source) async {
    final major = requireSpendAccount(source);
    final native = wallet!;
    final blocked = await _cachedBlocks();
    if (blocked != null) {
      final outputs = await accountApi.getOutputs(native, refresh: true);
      for (final o in outputs) {
        if (o.accountIndex == major && !o.spent && !o.isFrozen && blocked(o)) {
          throw StateError('Frozen outputs changed. Review coin control.');
        }
      }
    }
    requireSpendAccount(source);
  }

  /// Coin control is the only writer of wallet2's frozen flags. In particular,
  /// never thaw a native output in response to an initial database snapshot.
  Future<void> setOutputsFrozen(
    Iterable<UTXO> outputs, {
    required bool frozen,
  }) {
    final source = accountSession.source;
    final selected = outputs.toList();
    return _prepareSendMutex.protect(
      () => _accountLock.protect(() async {
        final major = requireSpendAccount(source);
        final native = wallet!;
        final current = {
          for (final u in await mainDB.getUTXOs(walletId).findAll())
            (u.txid, u.vout): u,
        };
        final live = <String, CsOutput>{};
        for (final o in await accountApi.getOutputs(native, refresh: true)) {
          if (live.containsKey(o.keyImage)) {
            throw StateError('Ambiguous native key image');
          }
          live[o.keyImage] = o;
        }
        final changes = <UTXO>[];
        final images = <String>{};
        for (final u in selected) {
          final row = current[(u.txid, u.vout)];
          final image = u.keyImage;
          if (row == null ||
              u.accountRef != source!.ref ||
              row.accountRef != source.ref ||
              image == null ||
              image.isEmpty ||
              image != row.keyImage ||
              !images.add(image) ||
              row.isBlocked == frozen ||
              u.isBlocked == frozen) {
            throw StateError('Stale or invalid output selection');
          }
          final output = live[image];
          if (output == null ||
              output.spent ||
              output.accountIndex != major ||
              output.hash != u.txid ||
              output.vout != u.vout ||
              output.value != BigInt.from(row.value) ||
              row.value != u.value) {
            throw StateError('Output unavailable in this account');
          }
          changes.add(row.copyWith(isBlocked: frozen));
        }
        if (changes.isEmpty) return;
        await discardAccountDraft();
        requireSpendAccount(source);
        accountSession.invalidateDrafts();
        final next = accountSession.source;
        if (next?.ref != source?.ref) throw StateError('Account changed');
        // Keep a veto even if the native operation, save or app is interrupted.
        if (frozen) await mainDB.putUTXOs(changes);
        for (final image in images) {
          requireSpendAccount(next);
          if (live[image]!.isFrozen != frozen) {
            if (frozen) {
              await accountApi.freezeOutput(native, image);
            } else {
              await accountApi.thawOutput(native, image);
            }
          }
        }
        requireSpendAccount(next);
        await accountApi.save(native);
        requireSpendAccount(next);
        if (!frozen) await mainDB.putUTXOs(changes);
        await _refreshAccounts();
      }),
    );
  }

  Future<Amount> get availableBalance async {
    final source = accountSession.source;
    await checkFrozenInputs(source);
    final major = requireSpendAccount(source);
    return Amount(
      rawValue: await _unlocked(wallet!, major),
      fractionDigits: cryptoCurrency.fractionDigits,
    );
  }

  Future<Amount> get totalBalance async {
    await refreshAccounts();
    return info.cachedBalance.total;
  }

  ({
    WrappedWallet owner,
    AccountSource source,
    CsPendingTransaction tx,
    TxData review,
  })?
  _draft;

  void _onSourceChange() {
    if (_draft != null && _draft!.source != accountSession.source) {
      unawaited(
        discardAccountDraft().catchError((Object error) {
          Logging.instance.w('Draft cleanup failed (${error.runtimeType})');
        }),
      );
    }
  }

  Future<void> discardAccountDraft() async {
    final draft = _draft;
    _draft = null;
    accountSession.removeListener(_onSourceChange);
    if (draft == null) return;
    try {
      await accountApi.discardTx(draft.owner, draft.tx);
    } on StateError {
      // A worker-side rescan, freeze or reconnect can expire it first.
      Logging.instance.d('Native payment draft already invalidated');
    }
  }

  @override
  Future<TxData> prepareSend({
    required TxData txData,
  }) => _prepareSendMutex.protect(() async {
    final source = txData.accountSource;
    final major = requireSpendAccount(source);
    final native = wallet!;
    await discardAccountDraft();
    if (!await accountApi.isSynced(native)) {
      throw StateError('Wait for sync before spending');
    }
    final priority = switch (txData.feeRateType) {
      FeeRateType.fast => accountApi.getTxPriorityHigh(),
      FeeRateType.average => accountApi.getTxPriorityMedium(),
      FeeRateType.slow => accountApi.getTxPriorityNormal(),
      _ => throw ArgumentError('Invalid fee priority'),
    };
    final recipients = List<TxRecipient>.unmodifiable(
      txData.recipients ?? const [],
    );
    if (recipients.isEmpty ||
        recipients.any(
          (r) =>
              r.amount.raw <= BigInt.zero ||
              r.amount.fractionDigits != cryptoCurrency.fractionDigits ||
              !cryptoCurrency.validateAddress(r.address),
        )) {
      throw ArgumentError('Invalid payment destination or amount');
    }
    final inputs = txData.utxos?.map((input) {
      if (input is! StandardInput ||
          input.utxo.accountRef != source!.ref ||
          input.utxo.isBlocked ||
          input.utxo.used == true) {
        throw StateError('Input unavailable in this account');
      }
      return input;
    }).toList();
    if (inputs != null && inputs.isEmpty) throw StateError('Select inputs');
    await checkFrozenInputs(source);
    final unlocked = await _unlocked(native, major);
    final selected =
        inputs?.fold(BigInt.zero, (sum, i) => sum + i.value) ?? unlocked;
    final amount = recipients.fold(BigInt.zero, (sum, r) => sum + r.amount.raw);
    if (amount > selected || amount > unlocked) {
      throw StateError('Insufficient unlocked funds in this account');
    }
    final sweep = recipients.length == 1 && selected == amount;
    final outputs = [
      for (final r in recipients) CsRecipient(r.address, r.amount.raw),
    ];
    final height = await chainHeight;
    requireSpendAccount(source);
    if (txData.salviumStakeTx && (sweep || outputs.length != 1)) {
      throw StateError(
        'Staking requires one recipient and cannot sweep an account.',
      );
    }
    final tx = txData.salviumStakeTx
        ? await createAccountStake(
            native,
            accountIndex: major,
            output: outputs.single,
            priority: priority,
            currentHeight: height,
            preferredInputs: inputs,
          )
        : outputs.length == 1
        ? await accountApi.createTx(
            native,
            minConfirms: cryptoCurrency.minConfirms,
            currentHeight: height,
            output: outputs.single,
            sweep: sweep,
            priority: priority,
            preferredInputs: inputs,
            accountIndex: major,
          )
        : await accountApi.createTxMultiDest(
            native,
            minConfirms: cryptoCurrency.minConfirms,
            currentHeight: height,
            outputs: outputs,
            sweep: false,
            priority: priority,
            preferredInputs: inputs,
            accountIndex: major,
          );
    if (!identical(native, wallet) ||
        source != accountSession.source ||
        tx.accountIndex != major ||
        tx.amount + (sweep ? tx.fee : BigInt.zero) != amount) {
      await accountApi.discardTx(native, tx);
      throw StateError('Payment changed. Review the account and amount again.');
    }
    final fee = Amount(
      rawValue: tx.fee,
      fractionDigits: cryptoCurrency.fractionDigits,
    );
    // Keep exactly the input set reviewed by wallet2. Input equality only
    // compares outpoints, so a replacement list cannot authorize the draft.
    final review = txData.copyWith(
      recipients: recipients,
      utxos: inputs == null ? null : Set<BaseInput>.unmodifiable(inputs),
      fee: fee,
      pendingTransaction: tx,
      txids: tx.txids,
    );
    _draft = (owner: native, source: source!, tx: tx, review: review);
    accountSession.addListener(_onSourceChange);
    return review;
  });

  @override
  Future<TxData> confirmSend({required TxData txData}) =>
      _prepareSendMutex.protect(() async {
        final draft = _draft;
        if (draft == null ||
            !identical(draft.tx, txData.pendingTransaction) ||
            !identical(draft.owner, wallet) ||
            draft.source != txData.accountSource ||
            draft.review.salviumStakeTx != txData.salviumStakeTx ||
            draft.review.feeRateType != txData.feeRateType ||
            draft.review.openAlias != txData.openAlias ||
            draft.review.memo != txData.memo ||
            !identical(draft.review.utxos, txData.utxos) ||
            !listEquals(draft.tx.txids, txData.txids) ||
            draft.tx.accountIndex !=
                requireSpendAccount(txData.accountSource) ||
            txData.fee?.raw != draft.tx.fee ||
            txData.fee?.fractionDigits != cryptoCurrency.fractionDigits ||
            !listEquals(draft.review.recipients, txData.recipients)) {
          throw StateError('Draft expired. Review the payment again.');
        }
        try {
          await checkFrozenInputs(draft.source);
        } catch (_) {
          await discardAccountDraft();
          rethrow;
        }
        if (!await accountApi.isSynced(draft.owner) ||
            !identical(draft.tx, _draft?.tx) ||
            !identical(wallet, draft.owner) ||
            draft.source != accountSession.source) {
          await discardAccountDraft();
          throw StateError('Wallet changed. Review the payment again.');
        }
        _draft = null;
        accountSession.removeListener(_onSourceChange);
        await accountApi.commitTx(draft.owner, draft.tx);
        return txData.copyWith(txids: draft.tx.txids);
      });

  final _historyLock = Mutex();

  @override
  Future<void> updateTransactions() => _historyLock.protect(() async {
    final native = wallet;
    if (native == null) return;
    final rows = await accountApi.getAllTxs(native, refresh: true);
    final groups = <String, List<CsTransaction>>{};
    for (final row in rows) {
      if (!row.isFailed) (groups[row.hash] ??= []).add(row);
    }
    final outputs = <String, List<CsOutput>>{};
    final all = await accountApi.getOutputs(
      native,
      includeSpent: true,
      refresh: true,
    );
    for (final output in all) {
      (outputs[output.hash] ??= []).add(output);
    }
    final db = mainDB.isar;
    final saved = await db.transactionV2s
        .where()
        .walletIdEqualTo(walletId)
        .findAll();
    final byId = {for (final tx in saved) tx.txid: tx};
    final updates = <TransactionV2>[];
    final changed = <String>{};
    for (final entry in groups.entries) {
      final old = byId[entry.key];
      final tx = cryptonoteTransaction(
        walletId: walletId,
        fractionDigits: cryptoCurrency.fractionDigits,
        rows: entry.value,
        outputs: outputs[entry.key] ?? const [],
        previous: old,
      );
      if (old == null ||
          old.otherData != tx.otherData ||
          old.height != tx.height ||
          old.timestamp != tx.timestamp ||
          old.type != tx.type ||
          old.outputs.length != tx.outputs.length) {
        if (old != null) tx.id = old.id;
        updates.add(tx);
        for (final row in entry.value) {
          changed.add(accountRef(row.accountIndex).accountId);
        }
      }
    }
    final synced = await accountApi.isSynced(native);
    final from = info.restoreHeight;
    final stale = saved
        .where(
          (tx) =>
              !groups.containsKey(tx.txid) &&
              (tx.otherData?.contains(AccountActivity.key) ?? false) &&
              (tx.height == null || tx.height == 0 || tx.height! >= from),
        )
        .map((tx) => tx.id)
        .toList();
    if (!identical(native, wallet)) return;
    if (updates.isNotEmpty || synced && stale.isNotEmpty) {
      await db.writeTxn(() async {
        if (!identical(native, wallet)) return;
        if (synced) await db.transactionV2s.deleteAll(stale);
        await db.transactionV2s.putAll(updates);
      });
      if (identical(wallet, native) && changed.isNotEmpty) {
        GlobalEventBus.instance.fire(
          UpdatedInBackgroundEvent(
            'Account activity updated',
            walletId,
            accountIds: Set.unmodifiable(changed),
          ),
        );
      }
    }
  });

  @override
  Future<bool> updateUTXOs() => _accountLock.protect(() async {
    final native = wallet;
    if (native == null) return false;
    final List<UTXO> outputArray = [];
    final utxos = await accountApi.getOutputs(native, refresh: true);
    for (final rawUTXO in utxos) {
      if (!rawUTXO.spent) {
        final current = await mainDB.isar.utxos
            .where()
            .walletIdEqualTo(walletId)
            .filter()
            .voutEqualTo(rawUTXO.vout)
            .and()
            .txidEqualTo(rawUTXO.hash)
            .findFirst();
        final tx = await mainDB.isar.transactionV2s
            .where()
            .walletIdEqualTo(walletId)
            .filter()
            .txidEqualTo(rawUTXO.hash)
            .findFirst();

        final otherDataMap = {
          'accountId': accountRef(rawUTXO.accountIndex).accountId,
          'addressIndex': rawUTXO.addressIndex,
          UTXOOtherDataKeys.keyImage: rawUTXO.keyImage,
          UTXOOtherDataKeys.spent: rawUTXO.spent,
        };

        final utxo = UTXO(
          address: rawUTXO.address,
          walletId: walletId,
          txid: rawUTXO.hash,
          vout: rawUTXO.vout,
          value: rawUTXO.value.toInt(),
          name: current?.name ?? "",
          isBlocked: rawUTXO.isFrozen || (current?.isBlocked ?? false),
          blockedReason: current?.blockedReason ?? "",
          isCoinbase: rawUTXO.coinbase,
          blockHash: "",
          blockHeight:
              tx?.height ?? (rawUTXO.height > 0 ? rawUTXO.height : null),
          blockTime: tx?.timestamp,
          otherData: jsonEncode(otherDataMap),
        );

        outputArray.add(utxo);
      }
    }

    if (!identical(native, wallet)) return false;
    // A partial scan must not erase frozen outputs or their labels.
    if (!await accountApi.isSynced(native) || !identical(native, wallet)) {
      return false;
    }
    await mainDB.updateUTXOs(walletId, outputArray);

    return true;
  });

  @override
  Future<void> updateBalance({bool shouldUpdateUtxos = true}) async {
    final generation = accountSession.generation;
    if (shouldUpdateUtxos) {
      await updateUTXOs();
    }

    if (generation == accountSession.generation && !_exited) {
      await refreshAccounts();
    }
  }

  bool get _exited =>
      identical(wallet, _loaded) && accountSession.accounts.isEmpty;

  @override
  Future<void> refreshAccounts() {
    final generation = accountSession.generation;
    return _accountLock.protect(() async {
      if (generation == accountSession.generation) await _refreshAccounts();
    });
  }

  Future<void> _refreshAccounts() async {
    var generation = accountSession.generation;
    final native = wallet;
    if (native == null) return;
    var rows = await accountApi.getAccounts(native);
    if (generation != accountSession.generation || !identical(native, wallet)) {
      return;
    }
    if (rows.isEmpty) throw StateError('No native accounts');
    if (!identical(native, _loaded)) {
      if (_loaded != null) {
        accountSession.invalidate();
        generation = accountSession.generation;
      }
      _hidden.clear();
      _cursors.clear();
      _labels.clear();
      final saved = AccountMetadata.read(info.otherData[AccountMetadata.key]);
      for (var i = 0; i < saved.length; i++) {
        final meta = saved[i];
        if (meta.hidden) _hidden.add(i);
        if (i >= rows.length) {
          if (await accountApi.createAccount(native, meta.label) != i) {
            throw StateError('Accounts changed during recovery. Retry.');
          }
        } else if (rows[i].label != meta.label) {
          await accountApi.renameAccount(native, i, meta.label);
        }
        _labels[i] = {...meta.labels};
        _cursors[i] = meta.last;
      }
      // Pre-feature receiving rows were unregistered. Preserve a high cursor
      // only after verifying the corresponding native address.
      if (saved.isEmpty) {
        final old = await mainDB
            .getAddresses(walletId)
            .sortByDerivationIndexDesc()
            .findAll();
        for (final entry in old) {
          final index = entry.derivationIndex;
          if (index <= 0 || index >= 10000) continue;
          if ((await addressFor(index: index)).value == entry.value) {
            _cursors[0] = index;
            break;
          }
        }
      }
      rows = await accountApi.getAccounts(native);
      for (final row in rows) {
        final last = _cursors[row.index] ?? 0;
        for (var j = row.addressCount; j <= last; j++) {
          if (await accountApi.createSubaddress(
                native,
                row.index,
                _labels[row.index]?[j] ?? '',
              ) !=
              j) {
            throw StateError('Addresses changed during recovery. Retry.');
          }
        }
        for (final label in (_labels[row.index] ?? {}).entries) {
          if (label.key < row.addressCount &&
              await accountApi.addressLabel(native, row.index, label.key) !=
                  label.value) {
            await accountApi.setAddressLabel(
              native,
              row.index,
              label.key,
              label.value,
            );
          }
        }
      }
      rows = await accountApi.getAccounts(native);
    }
    // All three pinned wallet2 implementations omit frozen outputs from
    // balance and unlocked_balance. Add them back exactly once to total only.
    final frozen = <int, BigInt>{}, conflicts = <int, BigInt>{};
    final cached = await _cachedBlocks();
    final seen = <(String, int)>{};
    for (final o in await accountApi.getOutputs(native, refresh: true)) {
      if (o.spent ||
          (!o.isFrozen && cached?.call(o) != true) ||
          !seen.add((o.hash, o.vout))) {
        continue;
      }
      final i = o.accountIndex;
      if (i < 0 || i >= rows.length) {
        throw StateError('Unknown account for a frozen output');
      }
      final values = o.isFrozen ? frozen : conflicts;
      values[i] = (values[i] ?? BigInt.zero) + o.value;
    }
    final accounts = <WalletAccount>[];
    final metadata = <AccountMetadata>[];
    final addresses = <Address>[];
    var total = BigInt.zero, available = BigInt.zero, blocked = BigInt.zero;
    for (final row in rows) {
      final i = row.index;
      if (i != accounts.length || row.addressCount < 1) {
        throw StateError('Inconsistent native account list');
      }
      final labels = _labels.putIfAbsent(i, () => {});
      final last = row.addressCount - 1;
      for (
        var j = identical(_loaded, native) ? (_cursors[i] ?? 0) + 1 : 1;
        j <= last;
        j++
      ) {
        final label = await accountApi.addressLabel(native, i, j);
        if (label.isNotEmpty) labels[j] = label;
      }
      _cursors[i] = last;
      final address = await addressFor(index: last, account: i);
      addresses.add(address);
      // A cached block missing from wallet2 is already in its balance.
      // Move only the verified output value and veto this account's spending.
      final veto = conflicts[i] ?? BigInt.zero;
      final conflict = veto > row.balance ? row.balance : veto;
      final remaining = row.balance - conflict;
      final unlocked = conflict == BigInt.zero
          ? row.unlockedBalance
          : BigInt.zero;
      final frozenValue = (frozen[i] ?? BigInt.zero) + conflict;
      total += remaining;
      available += unlocked;
      blocked += frozenValue;
      if (remaining + frozenValue > BigInt.zero || rows.length == 1) {
        _hidden.remove(i);
      }
      metadata.add(
        AccountMetadata(row.label, last, _hidden.contains(i), labels),
      );
      accounts.add(
        WalletAccount(
          ref: accountRef(i),
          label: row.label,
          balance: _balance(remaining, unlocked, frozenValue),
          receivingAddress: address.value,
          hidden: _hidden.contains(i),
        ),
      );
    }
    if (generation != accountSession.generation || !identical(wallet, native)) {
      return;
    }
    // Never write a snapshot that backup replay would reject. A larger
    // native wallet stays readable, but must not silently lose metadata.
    final size = rows.fold(0, (sum, r) => sum + r.addressCount);
    final overLimit =
        rows.length > AccountMetadata.maxAccounts ||
        size > AccountMetadata.maxAddresses;
    final balance = _balance(total, available, blocked).toJsonIgnoreCoin();
    final db = mainDB.isar;
    await db.writeTxn(() async {
      final current = await db.walletInfo
          .where()
          .walletIdEqualTo(walletId)
          .findFirst();
      if (current == null || !identical(wallet, native)) return;
      for (final address in addresses) {
        if (await db.addresses.getByValueWalletId(address.value, walletId) ==
            null) {
          await db.addresses.put(address);
        }
      }
      final data = jsonEncode({
        ...current.otherData,
        if (!overLimit) AccountMetadata.key: metadata,
        'wallet2DiscoveryIncomplete':
            overLimit || size == AccountMetadata.maxAddresses,
      });
      // A wallet-wide payout address is ambiguous when multiple accounts exist.
      final address = accounts.length == 1
          ? accounts.single.receivingAddress
          : '';
      if (data != current.otherDataJsonString ||
          balance != current.cachedBalanceString ||
          address != current.cachedReceivingAddress) {
        await db.walletInfo.put(
          current.copyWith(
            otherDataJsonString: data,
            cachedBalanceString: balance,
            cachedReceivingAddress: address,
          ),
        );
      }
    });
    if (generation != accountSession.generation || !identical(wallet, native)) {
      return;
    }
    _loaded = native;
    accountSession.replace(accounts);
  }

  /// Register a known gap incrementally. A retry after interruption starts
  /// from the native counts. Preserve local notes, addresses and frozen flags.
  Future<void> extendAccountScan(int account, int address) =>
      _accountLock.protect(() async {
        RangeError.checkValueInInterval(account, 0, 255);
        RangeError.checkValueInInterval(address, 0, 9999);
        final native = wallet!;
        final rows = await accountApi.getAccounts(native);
        final count = rows.fold(0, (a, b) => a + b.addressCount);
        final extra = max(0, account + 1 - rows.length);
        final start = account < rows.length ? rows[account].addressCount : 1;
        final more = max(0, address + 1 - start);
        if (extra > 64 || more > 500 || count + extra + more > 10000) {
          throw RangeError(
            'Recover at most 64 accounts and 500 addresses per scan',
          );
        }
        for (var i = rows.length; i <= account; i++) {
          if (!identical(native, wallet) ||
              await accountApi.createAccount(native, '') != i) {
            throw StateError('Wallet changed. Retry recovery.');
          }
        }
        for (var j = start; j <= address; j++) {
          if (!identical(native, wallet) ||
              await accountApi.createSubaddress(native, account, '') != j) {
            throw StateError('Wallet changed. Retry recovery.');
          }
        }
        await _refreshAccounts();
      });

  void _checkRegistration({bool newAccount = false}) {
    final size = _cursors.values.fold(0, (sum, last) => sum + last + 1);
    AccountMetadata.checkSize(_cursors.length + (newAccount ? 1 : 0), size + 1);
  }

  @override
  Future<WalletAccountRef> createAccount(String label) =>
      _accountLock.protect(() async {
        await _refreshAccounts();
        _checkRegistration(newAccount: true);
        final i = await accountApi.createAccount(
          wallet!,
          AccountMetadata.checkLabel(label.trim()),
        );
        await _refreshAccounts();
        return accountSession.lookup(accountRef(i)).ref;
      });

  @override
  Future<void> renameAccount(WalletAccountRef account, String label) =>
      _accountLock.protect(() async {
        await accountApi.renameAccount(
          wallet!,
          accountIndex(account),
          AccountMetadata.checkLabel(label.trim()),
        );
        await _refreshAccounts();
      });

  @override
  Future<void> hideAccount(WalletAccountRef account, bool hidden) =>
      _accountLock.protect(() async {
        final i = accountIndex(account);
        if (hidden) {
          if (accountSession.accounts.where((a) => !a.hidden).length <= 1 ||
              accountSession.lookup(account).balance.total.raw != BigInt.zero) {
            throw StateError(
              'Only empty accounts can be hidden. Keep one visible.',
            );
          }
          _hidden.add(i);
        } else {
          _hidden.remove(i);
        }
        await _refreshAccounts();
      });

  @override
  Future<List<Address>> accountAddresses(WalletAccountRef account) async {
    final i = accountIndex(account);
    final last = _cursors[i]!;
    final native = wallet;
    final issued = [
      for (var j = last; j >= 0; j--) await addressFor(index: j, account: i),
    ];
    final db = mainDB.isar;
    return db.writeTxn(() async {
      if (native == null ||
          !identical(wallet, native) ||
          await db.walletInfo.where().walletIdEqualTo(walletId).findFirst() ==
              null) {
        throw StateError('Wallet unavailable');
      }
      final stored = <Address>[];
      for (final address in issued) {
        final existing = await db.addresses.getByValueWalletId(
          address.value,
          walletId,
        );
        if (existing == null) address.id = await db.addresses.put(address);
        stored.add(existing ?? address);
      }
      return stored;
    });
  }

  @override
  Future<Address?> getCurrentReceivingAddress() async {
    if (wallet == null) return null;
    if (!identical(wallet, _loaded)) await refreshAccounts();
    final source = accountSession.source;
    if (source == null) return null;
    final i = accountIndex(source.ref);
    final address = await addressFor(index: _cursors[i]!, account: i);
    accountSession.requireSource(source);
    final stored = await mainDB.isar.addresses.getByValueWalletId(
      address.value,
      walletId,
    );
    accountSession.requireSource(source);
    return stored ?? address;
  }

  Future<void> generateNewReceivingAddress() async {
    final source = accountSession.source;
    await _accountLock.protect(() async {
      final i = accountIndex(accountSession.requireSource(source));
      _checkRegistration();
      await accountApi.createSubaddress(wallet!, i, '');
      await _refreshAccounts();
      accountSession.requireSource(source);
    });
  }

  Future<void> checkReceivingAddressForTransactions() async {
    if (wallet == null || _exited) {
      return;
    }
    final generation = accountSession.generation;
    final native = wallet!;
    bool active() =>
        generation == accountSession.generation && identical(native, wallet);
    await _accountLock.protect(() async {
      if (!active()) return;
      final highest = <int, int>{};
      for (final tx in await accountApi.getAllTxs(native, refresh: true)) {
        if (tx.isSpend || tx.isFailed || tx.addressIndexes.isEmpty) continue;
        final i = tx.accountIndex;
        highest[i] = max(highest[i] ?? -1, tx.addressIndexes.reduce(max));
      }
      if (!active()) return;
      final rows = await accountApi.getAccounts(native);
      var size = rows.fold(0, (s, r) => s + r.addressCount);
      final prefs = info.otherData;
      for (final row in rows) {
        if (!active()) return;
        if (prefs[accountReuseKey(row.index.toString())] == true) continue;
        if ((highest[row.index] ?? -1) >= row.addressCount - 1) {
          if (size >= AccountMetadata.maxAddresses) break;
          await accountApi.createSubaddress(native, row.index, '');
          size++;
        }
      }
      if (active()) await _refreshAccounts();
    });
  }
}
