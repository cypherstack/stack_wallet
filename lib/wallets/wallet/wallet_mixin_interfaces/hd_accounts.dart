import 'dart:convert';

import 'package:coinlib_flutter/coinlib_flutter.dart' as coinlib;
import 'package:flutter/foundation.dart' show protected;
import 'package:isar_community/isar.dart';
import 'package:mutex/mutex.dart';

import '../../../models/balance.dart';
import '../../../models/input.dart';
import '../../../models/keys/view_only_wallet_data.dart';
import '../../../models/isar/models/blockchain_data/address.dart';
import '../../../models/isar/models/blockchain_data/utxo.dart';
import '../../../models/isar/models/blockchain_data/v2/transaction_v2.dart';
import '../../../utilities/enums/derive_path_type_enum.dart';
import '../../crypto_currency/interfaces/electrumx_currency_interface.dart';
import '../../isar/models/wallet_info.dart';
import '../../models/account_activity.dart';
import '../../models/account_address_reuse.dart';
import '../../models/tx_data.dart';
import 'accounts_interface.dart';
import 'electrumx_interface.dart';
import 'extended_keys_interface.dart';
import 'hd_accounts_interface.dart';
import 'rbf_interface.dart';

/// Each number groups the existing script families at the same hardened
/// account depth. Derivation paths on stored addresses remain authoritative.
mixin HDAccounts<T extends ElectrumXCurrencyInterface>
    on ElectrumXInterface<T>, ExtendedKeysInterface<T>
    implements HDAccountsInterface, AccountRecovery {
  static const _key = 'hdAccountsV1';
  final _mutex = Mutex();
  AccountSession? _session;
  @override
  AccountSession get accountSession => _session ??= AccountSession(walletId);

  @override
  Set<AccountOperation> get accountOperations => isViewOnly
      ? const {AccountOperation.receive, AccountOperation.history}
      : AccountOperation.values.toSet();

  List<Map<String, dynamic>> get _records {
    final raw = info.otherData[_key];
    if (raw == null) return [<String, dynamic>{}];
    if (raw is! List || raw.isEmpty) {
      throw const FormatException('Invalid HD accounts');
    }
    return raw.cast<Map<String, dynamic>>().toList();
  }

  WalletAccountRef _ref(int n) => WalletAccountRef(walletId, n.toString());

  int _number(WalletAccountRef ref) {
    accountSession.lookup(ref);
    return int.parse(ref.accountId);
  }

  int? get _selection {
    final source = accountSession.source;
    if (source != null) return _number(source.ref);
    // Initial address creation predates the first account snapshot.
    if (accountSession.accounts.isEmpty && _records.length == 1) return 0;
    return null;
  }

  @override
  bool get isPrimarySource => accountSession.source?.ref == _ref(0);

  DerivePathType _type(AddressType type) => cryptoCurrency
      .supportedDerivationPathTypes
      .singleWhere((p) => p.getAddressType() == type);

  int? _owner(Address a) {
    if (a.walletId != walletId) return null;
    if (a.isPaynymAddress() || a.type == AddressType.mweb) return 0;
    final path = a.derivationPath;
    if (path == null) return null;
    final components = path.getComponents();
    if (components.length != 6 || !components[3].endsWith("'")) return null;
    final n = int.tryParse(
      components[3].substring(0, components[3].length - 1),
    );
    if (n == null || n < 0 || n >= 0x80000000) return null;
    if (a.subType != AddressSubType.receiving &&
        a.subType != AddressSubType.change) {
      return null;
    }
    for (final type in cryptoCurrency.supportedDerivationPathTypes) {
      if (type.getAddressType() == a.type &&
          cryptoCurrency.constructDerivePath(
                derivePathType: type,
                account: n,
                chain: a.derivationChain(),
                index: a.derivationIndex,
              ) ==
              path.value) {
        return n;
      }
    }
    return null;
  }

  // Ordinal candidate selection runs inside a read transaction. Keep every
  // query here asynchronous so it can reuse that transaction.
  Future<Map<String, int>> _ownership({int? watchOnly}) async {
    return {
      for (final address in await mainDB.getAddresses(walletId).findAll())
        if ((watchOnly ?? _owner(address)) case final int n) address.value: n,
    };
  }

  int _issued(Map<String, dynamic> record, String key) {
    final saved = (record[key] as int?) ?? -1;
    if (saved < -1 || saved >= 0x80000000) {
      throw const FormatException('Invalid account address cursor');
    }
    return saved;
  }

  @override
  int recoveryCursor(DerivePathType type, int chain, int account) {
    if (isViewOnly) return -1;
    final records = _records;
    if (account >= records.length) return -1;
    return _issued(records[account], '${type.name}/$chain');
  }

  // A Stack backup contains WalletInfo and no address table. Keep a cursor for
  // each issued branch, including unused addresses beyond the scanner's gap.
  Future<void> _syncCursors(List<Map<String, dynamic>> records) async {
    var changed = false;
    for (final (n, record) in records.indexed) {
      for (final type in cryptoCurrency.supportedDerivationPathTypes) {
        for (final chain in [0, 1]) {
          final key = '${type.name}/$chain';
          final saved = _issued(record, key);
          final current = await _current(n, type, chain);
          final index = current?.derivationIndex ?? -1;
          if (index > saved) {
            record[key] = index;
            changed = true;
          } else if (index < saved) {
            for (var i = index + 1; i <= saved; i++) {
              await _issue(n, type, chain, i);
            }
          }
        }
      }
    }
    if (changed) await _save(records);
  }

  @override
  Future<List<Address>> accountAddresses(WalletAccountRef account) async {
    final n = _number(account);
    final all = await mainDB.getAddresses(walletId).findAll();
    return all.where((a) => isViewOnly || _owner(a) == n).toList();
  }

  Future<Address?> _current(int n, DerivePathType type, int chain) async {
    final path = cryptoCurrency.constructDerivePath(
      derivePathType: type,
      account: n,
      chain: chain,
      index: 0,
    );
    return mainDB
        .getAddresses(walletId)
        .filter()
        .group((query) {
          final branch = query.derivationPath(
            (q) => q.valueStartsWith(path.substring(0, path.length - 1)),
          );
          // A legacy single-account wallet may have a cursor with no path.
          // It is never proof of signing authority on a multi-account wallet.
          return !_checkedLegacy && n == 0 && _records.length == 1
              ? branch.or().derivationPathIsNull()
              : branch;
        })
        .typeEqualTo(type.getAddressType())
        .subTypeEqualTo(
          chain == 0 ? AddressSubType.receiving : AddressSubType.change,
        )
        .sortByDerivationIndexDesc()
        .findFirst();
  }

  Future<Address> _issue(
    int n,
    DerivePathType type,
    int chain,
    int index,
  ) async {
    final address = await deriveWalletAddress(
      account: n,
      derivePathType: type,
      chain: chain,
      index: index,
    );
    await mainDB.updateOrPutAddresses([address]);
    if (n == 0 && chain == 0 && address.type == info.mainAddressType) {
      await info.updateReceivingAddress(
        newAddress: address.value,
        isar: mainDB.isar,
      );
    }
    return address;
  }

  Future<Address> _ensure(int n, DerivePathType type, int chain) async =>
      await _current(n, type, chain) ?? await _issue(n, type, chain, 0);

  @override
  Future<Address?> getCurrentReceivingAddress() async {
    if (isViewOnly) return super.getCurrentReceivingAddress();
    final n = _selection;
    return n == null ? null : _current(n, _type(info.mainAddressType), 0);
  }

  @override
  Future<Address?> getCurrentChangeAddress() async {
    if (isViewOnly) return super.getCurrentChangeAddress();
    final n = _selection;
    return n == null ? null : _current(n, _type(info.mainAddressType), 1);
  }

  @override
  Future<void> checkSaveInitialReceivingAddress() async {
    if (isViewOnly) return super.checkSaveInitialReceivingAddress();
    await _ensure(0, _type(info.mainAddressType), 0);
  }

  @override
  Future<Address> typedReceivingAddress(
    WalletAccountRef account,
    AddressType type,
  ) async {
    if (accountSession.source?.ref != account) {
      throw StateError('Select the receiving account');
    }
    return getOrCreateCurrentReceivingAddress(derivePathType: _type(type));
  }

  @override
  Future<Address> getOrCreateCurrentReceivingAddress({
    required DerivePathType derivePathType,
  }) async {
    if (isViewOnly) {
      final current = await super.getCurrentReceivingAddress();
      if (current == null || current.type != derivePathType.getAddressType()) {
        throw StateError('Address type unavailable in this watch-only wallet');
      }
      return current;
    }
    final source = accountSession.source;
    final n = _selection;
    if (n == null) throw StateError('Select a receiving account');
    final address = await _mutex.protect(() => _ensure(n, derivePathType, 0));
    if (source != accountSession.source) throw StateError('Account changed');
    return address;
  }

  @override
  Future<Address> generateNextReceivingAddress({
    required DerivePathType derivePathType,
  }) async {
    if (isViewOnly) {
      if (viewOnlyType != ViewOnlyWalletType.xPub) {
        throw UnsupportedError('This watch-only wallet has one fixed address');
      }
      return super.generateNextReceivingAddress(derivePathType: derivePathType);
    }
    final source = accountSession.source;
    final n = _selection;
    if (n == null) throw StateError('Select a receiving account');
    final old = await _current(n, derivePathType, 0);
    final next = await deriveWalletAddress(
      account: n,
      derivePathType: derivePathType,
      chain: 0,
      index: (old?.derivationIndex ?? -1) + 1,
    );
    if (source != accountSession.source) throw StateError('Account changed');
    return next;
  }

  Future<void> _advance(int chain) async {
    final n = _selection;
    if (n == null) throw StateError('Select an account');
    await _mutex.protect(() async {
      final type = _type(info.mainAddressType);
      final old = await _current(n, type, chain);
      await _issue(n, type, chain, (old?.derivationIndex ?? -1) + 1);
      if (accountSession.accounts.isNotEmpty) await _snapshot();
    });
  }

  @override
  Future<void> generateNewReceivingAddress() =>
      isViewOnly ? super.generateNewReceivingAddress() : _advance(0);
  @override
  Future<void> generateNewChangeAddress() =>
      isViewOnly ? super.generateNewChangeAddress() : _advance(1);

  Future<void> _rotate(int chain) => _mutex.protect(() async {
    final preferences = info.otherData;
    final count = _records.length;
    for (var n = 0; n < count; n++) {
      if (preferences[accountReuseKey(_ref(n).accountId)] == true) continue;
      for (final type in cryptoCurrency.supportedDerivationPathTypes) {
        var current = await _current(n, type, chain);
        if (current == null && type.getAddressType() == info.mainAddressType) {
          current = await _issue(n, type, chain, 0);
        }
        while (current != null) {
          final hash = cryptoCurrency.addressToScriptHash(
            address: current.value,
          );
          if (await fetchTxCount(addressScriptHash: hash) == 0) break;
          current = await _issue(n, type, chain, current.derivationIndex + 1);
        }
      }
    }
  });

  Future<void> _rotateWatchOnly(int chain) async {
    if (viewOnlyType != ViewOnlyWalletType.xPub) return;
    final id = (await _watchedAccount()).toString();
    if (info.otherData[accountReuseKey(id)] == true) return;
    return chain == 0
        ? super.checkReceivingAddressForTransactions()
        : super.checkChangeAddressForTransactions();
  }

  @override
  Future<void> checkReceivingAddressForTransactions() =>
      isViewOnly ? _rotateWatchOnly(0) : _rotate(0);
  @override
  Future<void> checkChangeAddressForTransactions() =>
      isViewOnly ? _rotateWatchOnly(1) : _rotate(1);

  @override
  Future<void> init() async {
    await super.init();
    await refreshAccounts();
  }

  @override
  Future<void> exit() async {
    _prepared = Expando();
    _session?.invalidate();
    await super.exit();
  }

  @override
  Future<void> refreshAccounts() => _mutex.protect(_snapshot);

  Future<int> _watchedAccount() async {
    if (viewOnlyType != ViewOnlyWalletType.xPub) return 0;
    final data =
        await getViewOnlyWalletData() as ExtendedKeysViewOnlyWalletData;
    final node = coinlib.HDPublicKey.decode(data.xPubs.single.encoded);
    // Older backups describe the branch as account 0 regardless of the
    // actual child number in the extended key. Preserve nonstandard roots.
    return node.depth == 3 && node.index >= coinlib.HDKey.hardenBit
        ? node.index - coinlib.HDKey.hardenBit
        : 0;
  }

  bool _checkedLegacy = false;

  // Earlier single-account databases can contain a branch index without
  // a path. Only assign it to account zero after reproducing the address.
  Future<void> _checkLegacy() async {
    if (_checkedLegacy) return;
    final db = mainDB.isar;
    final missing = await mainDB
        .getAddresses(walletId)
        .filter()
        .derivationPathIsNull()
        .group(
          (q) => q
              .subTypeEqualTo(AddressSubType.receiving)
              .or()
              .subTypeEqualTo(AddressSubType.change),
        )
        .findAll();
    for (final row in missing) {
      final i = row.derivationIndex;
      if (i < 0 || i >= 0x80000000) continue;
      final type = cryptoCurrency.supportedDerivationPathTypes
          .where((t) => t.getAddressType() == row.type)
          .firstOrNull;
      if (type == null) continue;
      final address = await deriveWalletAddress(
        chain: row.derivationChain(),
        index: i,
        derivePathType: type,
      );
      if (address.value != row.value) continue;
      await db.writeTxn(() async {
        final current = await db.addresses.get(row.id);
        if (current == null ||
            current.derivationPath != null ||
            current.walletId != walletId ||
            current.value != row.value ||
            current.derivationIndex != i ||
            current.type != row.type ||
            current.subType != row.subType) {
          return;
        }
        await db.addresses.put(
          current.copyWith(
            derivationPath: address.derivationPath,
            publicKey: address.publicKey,
          )..id = current.id,
        );
      });
    }
    _checkedLegacy = true;
  }

  Future<void> _snapshot() async {
    final records = _records;
    if (!isViewOnly) {
      await _checkLegacy();
      await _syncCursors(records);
    }
    final watched = isViewOnly ? await _watchedAccount() : null;
    final ownership = await _ownership(watchOnly: watched);
    final coins = await mainDB.getUTXOs(walletId).findAll();
    final accounts = <WalletAccount>[];
    if (watched != null) {
      final address = await super.getCurrentReceivingAddress();
      // The import form and older backups default to the currency's script
      // type. Use the actual watched type for the receive QR and generation.
      final current = info;
      if (address != null &&
          (current.mainAddressType != address.type ||
              current.cachedReceivingAddress != address.value)) {
        final db = mainDB.isar;
        await db.writeTxn(() async {
          final latest = await db.walletInfo.get(current.id);
          if (latest == null) throw StateError('Wallet no longer available');
          await db.walletInfo.put(
            latest.copyWith(
              mainAddressType: address.type,
              cachedReceivingAddress: address.value,
            ),
          );
        });
      }
      accounts.add(
        WalletAccount(
          ref: _ref(watched),
          label: '',
          balance: info.cachedBalance,
          receivingAddress: address?.value ?? '',
        ),
      );
    } else {
      for (var n = 0; n < records.length; n++) {
        final primary = await _ensure(n, _type(info.mainAddressType), 0);
        accounts.add(
          WalletAccount(
            ref: _ref(n),
            label: records[n]['label'] as String? ?? '',
            hidden: records[n]['hidden'] == true,
            balance: balanceOf(
              coins.where((u) => ownership[u.address] == n && u.used != true),
              info.cachedChainHeight,
            ),
            receivingAddress: primary.value,
          ),
        );
      }
    }
    await _indexActivity(ownership);
    accountSession.replace(accounts);
  }

  // Annotate the canonical rows in a write transaction, so a refresh cannot
  // overwrite newer UTXO, confirmation, or inscription state.
  Future<void> _indexActivity(Map<String, int> owners) async {
    final db = mainDB.isar;
    await db.writeTxn(() async {
      for (final coin in await mainDB.getUTXOs(walletId).findAll()) {
        final owner = owners[coin.address];
        if (owner == null || coin.accountRef == _ref(owner)) continue;
        final data = jsonDecode(coin.otherData ?? '{}') as Map<String, dynamic>;
        data['accountId'] = owner.toString();
        await db.utxos.put(
          coin.copyWith(otherData: jsonEncode(data))..id = coin.id,
        );
      }
      final txs = await db.transactionV2s
          .where()
          .walletIdEqualTo(walletId)
          .findAll();
      for (final tx in txs) {
        final activity = hdActivity(tx, owners);
        if (activity.isEmpty) continue;
        final data = jsonDecode(tx.otherData ?? '{}') as Map<String, dynamic>;
        final entries = {
          for (final e in activity.entries)
            e.key.toString(): {
              ...e.value.toJson(),
              'inputIndices': [
                for (final (i, input) in tx.inputs.indexed)
                  if (input.walletOwns &&
                      input.addresses.length == 1 &&
                      owners[input.addresses.single] == e.key)
                    i,
              ],
              'outputIndices': [
                for (final (i, output) in tx.outputs.indexed)
                  if (output.walletOwns &&
                      output.addresses.length == 1 &&
                      owners[output.addresses.single] == e.key)
                    i,
              ],
            },
        };
        if (jsonEncode(data[AccountActivity.key]) == jsonEncode(entries)) {
          continue;
        }
        data[AccountActivity.key] = entries;
        await db.transactionV2s.put(
          tx.copyWith(otherData: jsonEncode(data))..id = tx.id,
        );
      }
    });
  }

  @override
  Future<void> updateBalance() async {
    await super.updateBalance();
    await refreshAccounts();
  }

  Future<void> _save(List<Map<String, dynamic>> records) async {
    final db = mainDB.isar;
    await db.writeTxn(() async {
      final current = await db.walletInfo
          .where()
          .walletIdEqualTo(walletId)
          .findFirst();
      if (current == null) throw StateError('Wallet no longer available');
      final data = jsonEncode({...current.otherData, _key: records});
      if (data != current.otherDataJsonString) {
        await db.walletInfo.put(
          current.copyWith(otherDataJsonString: data)..id = current.id,
        );
      }
    });
  }

  @override
  Future<WalletAccountRef> createAccount(String label) => _mutex.protect(
    () async {
      if (isViewOnly) {
        throw UnsupportedError('An account public key cannot derive siblings');
      }
      final records = _records;
      final n = records.length;
      final type = _type(info.mainAddressType);
      await _ensure(n, type, 0);
      await _ensure(n, type, 1);
      await _save(records..add({'label': label}));
      await _snapshot();
      return _ref(n);
    },
  );

  Future<void> _edit(WalletAccountRef ref, Map<String, dynamic> data) =>
      _mutex.protect(() async {
        if (isViewOnly) throw UnsupportedError('Read-only account');
        final records = _records;
        records[_number(ref)].addAll(data);
        await _save(records);
        await _snapshot();
      });

  @override
  Future<void> renameAccount(WalletAccountRef account, String label) =>
      _edit(account, {'label': label});
  @override
  Future<void> hideAccount(WalletAccountRef account, bool hidden) =>
      _edit(account, {'hidden': hidden});

  void _invalidatePayments() {
    _prepared = Expando();
    _session?.invalidateDrafts();
  }

  @override
  Future<void> updateNode() async {
    _invalidatePayments();
    await super.updateNode();
  }

  @override
  Future<void> recover({required bool isRescan}) async {
    _invalidatePayments();
    await super.recover(isRescan: isRescan);
  }

  Future<List<({List<Address> addresses, int index})>> _scan(
    coinlib.HDKey root,
    int account,
    bool canBatch, {
    int issuedThrough = -1,
  }) => Future.wait([
    for (final type in cryptoCurrency.supportedDerivationPathTypes)
      for (final chain in [0, 1])
        canBatch
            ? checkGapsBatched(
                12,
                root,
                type,
                chain,
                account: account,
                issuedThrough: issuedThrough,
              )
            : checkGapsLinearly(
                root,
                type,
                chain,
                account: account,
                issuedThrough: issuedThrough,
              ),
  ]);

  Future<void> _storeScanned(List<Address> addresses) async {
    final db = mainDB.isar;
    await db.writeTxn(() async {
      for (final a in addresses) {
        final current = await db.addresses.getByValueWalletId(
          a.value,
          walletId,
        );
        if (current == null) {
          await db.addresses.put(a);
        } else if (current.derivationPath == null) {
          await db.addresses.put(
            a.copyWith(
              otherData: current.otherData,
              zSafeFrost: current.zSafeFrost,
            )..id = current.id,
          );
        }
      }
    });
  }

  // Explicit recovery crosses a gap in the used account sequence. Keep all
  // other accounts intact and scan both branches of the requested account.
  @override
  Future<void> recoverAccount({
    required int account,
    required int address,
  }) async {
    if (isViewOnly) throw UnsupportedError('Cannot derive sibling accounts');
    RangeError.checkValueInInterval(account, 0, _records.length + 63);
    RangeError.checkValueInInterval(address, 0, 499);
    _invalidatePayments();
    await refreshMutex.protect(
      () => _mutex.protect(() async {
        final found = await _scan(
          await getRootHDNode(),
          account,
          await serverCanBatch,
          issuedThrough: address,
        );
        final records = _records;
        while (records.length <= account) {
          records.add({});
        }
        await _storeScanned(processGapCheckResults(found));
        await _save(records);
        await _snapshot();
      }),
    );
    await refresh();
  }

  @override
  Future<void> discoverHdAccounts(
    coinlib.HDKey root, {
    required bool canBatch,
  }) => _mutex.protect(() async {
    final records = _records;
    // Revisit every known account, even empty ones. Probe the next
    // account across all script families before stopping at an unused one.
    for (var n = 1; n <= records.length; n++) {
      final found = await _scan(root, n, canBatch);
      if (n == records.length) {
        if (found.every((scan) => scan.index == -1)) break;
        records.add({});
      }
      await _storeScanned(processGapCheckResults(found));
      final type = _type(info.mainAddressType);
      await _ensure(n, type, 0);
      await _ensure(n, type, 1);
    }
    if (records.length > 1) await _save(records);
    await _syncCursors(records);
  });

  @override
  Future<({List<XPub> xpubs, String fingerprint})> getXPubs() async {
    final source = accountSession.source;
    accountSession.requireSource(source);
    final result = await super.getXPubs();
    accountSession.requireSource(source);
    return (
      fingerprint: result.fingerprint,
      xpubs: [
        for (final key in result.xpubs)
          XPub(path: key.path, encoded: key.encoded, source: source),
      ],
    );
  }

  @override
  List<String> get publicExportPaths {
    final n = _selection;
    if (n == null) throw StateError('Select the account to export');
    return [
      for (final path in super.publicExportPaths)
        "${path.substring(0, path.lastIndexOf('/') + 1)}$n'",
    ];
  }

  @override
  Balance get sourceBalance =>
      accountSession.selected?.balance ??
      (throw StateError('Select a spending account'));

  AccountSource captureHdSource(AccountSource? supplied) {
    if (isViewOnly) throw StateError('Cannot sign with a view-only account');
    final source =
        supplied ??
        (accountSession.accounts.length == 1 ? accountSession.source : null);
    accountSession.requireSource(source);
    return source!;
  }

  @override
  bool ignoreUtxoInBalance(UTXO utxo) =>
      utxo.used == true || super.ignoreUtxoInBalance(utxo);

  Future<List<UTXO>> _scoped(Future<List<UTXO>> Function() fetch) async {
    final source = accountSession.source;
    final ref = accountSession.requireSource(source);
    final n = _number(ref);
    final ownership = await _ownership();
    final result = (await fetch())
        .where(
          (u) =>
              u.walletId == walletId &&
              u.used != true &&
              ownership[u.address] == n,
        )
        .toList();
    accountSession.requireSource(source);
    return result;
  }

  @override
  Future<List<UTXO>> feeCandidates() => _scoped(super.feeCandidates);

  @override
  Future<List<UTXO>> availableUnspentOutputs() {
    // Some clients query the legacy candidate list during initialization.
    // Signing and preparation always require a live session.
    return accountSession.accounts.isEmpty
        ? super.availableUnspentOutputs()
        : _scoped(super.availableUnspentOutputs);
  }

  @override
  Future<List<UTXO>> automaticInputCandidates({
    bool checkUnverified = true,
    void Function(UTXO)? onUnverified,
    void Function(UTXO)? onInscribed,
  }) async {
    final source = accountSession.source;
    final result = await super.automaticInputCandidates(
      checkUnverified: checkUnverified,
      onUnverified: onUnverified,
      onInscribed: onInscribed,
    );
    if (source != accountSession.source) throw StateError('Account changed');
    return result;
  }

  // TxData.copyWith keeps the original recipient and input lists when the UI
  // adds a local note. Freeze those lists and use the recipient list as a
  // per-payment identity. An abandoned review can be garbage collected.
  Expando<TxData> _prepared = Expando();

  @protected
  TxData bindHdDraft(TxData draft, AccountSource source) {
    accountSession.requireSource(source);
    if (draft.raw?.isNotEmpty != true || draft.recipients?.isNotEmpty != true) {
      throw StateError('Missing signed payment');
    }
    final bound = draft.copyWith(
      accountSource: source,
      recipients: List.unmodifiable(draft.recipients!),
      usedUTXOs: draft.usedUTXOs == null
          ? null
          : List.unmodifiable(draft.usedUTXOs!),
      utxos: draft.utxos == null ? null : Set.unmodifiable(draft.utxos!),
    );
    _prepared[bound.recipients!] = bound;
    return bound;
  }

  void requireHdDraft(TxData draft) {
    accountSession.requireSource(draft.accountSource);
    final recipients = draft.recipients;
    final original = recipients == null ? null : _prepared[recipients];
    if (original == null ||
        original.accountSource != draft.accountSource ||
        original.raw != draft.raw ||
        original.type != draft.type ||
        original.fee != draft.fee ||
        original.vSize != draft.vSize ||
        original.feeRateType != draft.feeRateType ||
        original.feeRateAmount != draft.feeRateAmount ||
        original.satsPerVByte != draft.satsPerVByte ||
        original.amountWithoutChange != draft.amountWithoutChange ||
        original.changeAddress != draft.changeAddress ||
        original.openAlias != draft.openAlias ||
        original.paynymAccountLite != draft.paynymAccountLite ||
        original.opReturnData != draft.opReturnData ||
        (original.noteOnChain ?? '') != (draft.noteOnChain ?? '') ||
        !identical(original.usedUTXOs, draft.usedUTXOs) ||
        !identical(original.utxos, draft.utxos) ||
        !identical(original.tempTx, draft.tempTx)) {
      throw StateError('Review this account payment again');
    }
    _prepared[recipients!] = null;
  }

  @override
  Future<void> cancelSend({required TxData txData}) async {
    final recipients = txData.recipients;
    if (recipients != null) _prepared[recipients] = null;
    await super.cancelSend(txData: txData);
  }

  @protected
  bool allowsBlockedHdInput(UTXO candidate, UTXO live) => false;

  Future<void> checkHdInputs(
    Iterable<BaseInput> inputs,
    AccountSource? source,
  ) async {
    final ref = accountSession.requireSource(source);
    final n = _number(ref);
    final ownership = await _ownership();
    for (final input in inputs) {
      if (input is! StandardInput ||
          input.utxo.walletId != walletId ||
          ownership[input.address] != n) {
        throw StateError('Input belongs to a different or unknown account');
      }
      final u = input.utxo;
      final live = await mainDB.isar.utxos.getByTxidWalletIdVout(
        u.txid,
        walletId,
        u.vout,
      );
      if (live != null && live.isBlocked && !allowsBlockedHdInput(u, live)) {
        throw StateError('This output is frozen');
      }
      // A replacement uses the original inputs authenticated independently by
      // verifyPendingSpend, which can be absent from the unspent output table.
      if (this is RbfInterface<T> &&
          (this as RbfInterface<T>).isReplacementInput(u)) {
        continue;
      }
      if (live == null ||
          live.address != u.address ||
          live.value != u.value ||
          live.used == true) {
        throw StateError('Output no longer belongs to the selected account');
      }
    }
    accountSession.requireSource(source);
  }

  Future<Address> _signingAddress(
    Address requested,
    AccountSource source,
  ) async {
    final n = _number(source.ref);
    final registered = await mainDB.getAddress(walletId, requested.value);
    if (registered == null ||
        requested.walletId != walletId ||
        registered.isPaynymAddress() ||
        _owner(registered) != n ||
        requested.derivationPath?.value != registered.derivationPath?.value) {
      throw StateError('Select an address of the current account');
    }
    accountSession.requireSource(source);
    return registered;
  }

  @override
  Future<coinlib.ECPrivateKey> getPrivateKey(Address address) async {
    final source = captureHdSource(accountSession.source);
    final registered = await _signingAddress(address, source);
    final key = await super.getPrivateKey(registered);
    accountSession.requireSource(source);
    return key;
  }

  @override
  Future<String> signMessage(String message, {required Address address}) async {
    final source = captureHdSource(accountSession.source);
    final registered = await _signingAddress(address, source);
    final signature = await super.signMessage(message, address: registered);
    accountSession.requireSource(source);
    return signature;
  }

  @override
  Future<List<BaseInput>> addSigningKeys(List<BaseInput> utxosToUse) async {
    final source = accountSession.source;
    await checkHdInputs(utxosToUse, source);
    final result = await super.addSigningKeys(utxosToUse);
    accountSession.requireSource(source);
    return result;
  }

  @override
  Future<TxData> buildTransaction({
    required TxData txData,
    required List<BaseInput> inputsWithKeys,
  }) async {
    final source = captureHdSource(txData.accountSource);
    await checkHdInputs(inputsWithKeys, source);
    final n = _number(source.ref);
    for (final output in txData.recipients!.where((r) => r.isChange)) {
      final address = await mainDB.getAddress(walletId, output.address);
      if (address == null || _owner(address) != n) {
        throw StateError('Change belongs to another account');
      }
    }
    accountSession.requireSource(source);
    final result = await super.buildTransaction(
      txData: txData,
      inputsWithKeys: inputsWithKeys,
    );
    accountSession.requireSource(source);
    return result;
  }

  @override
  Future<TxData> prepareSend({required TxData txData}) async {
    final source = captureHdSource(txData.accountSource);
    if (txData.utxos case final inputs?) await checkHdInputs(inputs, source);
    final result = await super.prepareSend(
      txData: txData.copyWith(accountSource: source),
    );
    return bindHdDraft(result, source);
  }

  @override
  Future<TxData> confirmSend({required TxData txData}) async {
    accountSession.requireSource(txData.accountSource);
    await checkHdInputs(txData.usedUTXOs!, txData.accountSource);
    requireHdDraft(txData);
    return super.confirmSend(txData: txData);
  }
}

/// Preserve the existing replacement capability only where the backend
/// already authenticates pending spends.
mixin HDAccountsRbf<T extends ElectrumXCurrencyInterface>
    on HDAccounts<T>, RbfInterface<T> {
  @override
  Future<TxData> prepareRbfSend({
    required TransactionV2 oldTransaction,
    required int newRate,
  }) async {
    final source = accountSession.source;
    final ref = accountSession.requireSource(source);
    final n = _number(ref);
    final ownership = await _ownership();
    if (oldTransaction.walletId != walletId ||
        oldTransaction.inputs.any(
          (i) => i.addresses.length != 1 || ownership[i.addresses.single] != n,
        )) {
      throw StateError('Cannot replace another account’s transaction');
    }
    accountSession.requireSource(source);
    final result = await super.prepareRbfSend(
      oldTransaction: oldTransaction,
      newRate: newRate,
    );
    return bindHdDraft(result, source!);
  }
}

/// Reconcile credits and debits independently of address role. Change is an
/// owned output of the paying account. A fee can only be attributed when
/// this wallet owns all the inputs under a single account.
Map<int, AccountActivity> hdActivity(
  TransactionV2 tx,
  Map<String, int> owners,
) {
  final incoming = <int, BigInt>{};
  final outgoing = <int, BigInt>{};
  int? owner(List<String> addresses) =>
      addresses.length == 1 ? owners[addresses.single] : null;
  var allOwned = true;
  for (final input in tx.inputs) {
    final n = owner(input.addresses);
    if (n == null || !input.walletOwns) {
      allOwned = false;
      continue;
    }
    outgoing[n] = (outgoing[n] ?? BigInt.zero) + input.value;
  }
  for (final output in tx.outputs) {
    final n = owner(output.addresses);
    if (n == null || !output.walletOwns) continue;
    incoming[n] = (incoming[n] ?? BigInt.zero) + output.value;
  }
  final result = <int, AccountActivity>{};
  for (final n in {...incoming.keys, ...outgoing.keys}) {
    final net = (incoming[n] ?? BigInt.zero) - (outgoing[n] ?? BigInt.zero);
    final fee = allOwned && outgoing.length == 1 && outgoing.containsKey(n)
        ? tx.getFee(fractionDigits: 8).raw
        : BigInt.zero;
    final amount = net + fee;
    result[n] = AccountActivity(
      credit: amount.isNegative ? BigInt.zero : amount,
      debit: amount.isNegative ? -amount : BigInt.zero,
      fee: fee,
    );
  }
  return result;
}
