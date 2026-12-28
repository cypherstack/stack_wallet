part of 'zcash_wallet.dart';

/// The primary UFVK identifies the encrypted file. Secondary UFVKs are
/// checked against its seed. WalletDb owns one block scan for the whole set.
final class _ZcashAccounts {
  _ZcashAccounts(this.wallet);
  final ZcashWallet wallet;
  late final session = AccountSession(wallet.walletId);
  final fingerprints = <int, String>{};
  bool supported = false;
  bool legacy = false;
  // Preserve this guard while closed. Trade details can read a payment
  // memo after exit, when a multi-account wallet has no selection.
  bool multiple = false;
  AccountSource? prepared;
  int preparedIndex = 0;

  static const _namesKey = 'zip32NamesV1';
  static const _limit = 256;

  static bool _valid(String name) =>
      name.trim().isNotEmpty && name.length <= 64 && !name.contains('\x00');

  /// Preserve only labels and the number of derived accounts. The backup
  /// already holds the birthday and recovery material. Never import keys,
  /// balances, database UUIDs or payment authorizations from this field.
  Future<List<String>?> backup() async {
    Future<List<String>?> read(ZcashEncryptedPendingSendStore store) async {
      final info = await store.readOperation('info');
      final count = info?['account_count'] as int? ?? 0;
      final names = (await store.readDocument())?[_namesKey] as Map?;
      if (count <= 1 && names == null) return null;
      if (count < 1 || count > _limit) {
        throw StateError('Unexpected Zcash account count');
      }
      return [
        for (var i = 0; i < count; i++)
          names?['$i'] as String? ?? (i == 0 ? 'Primary' : 'Account ${i + 1}'),
      ];
    }

    if (wallet._newPendingSendStore != null) return wallet._fromFile(read);
    // An inactive wallet can be included in a backup before the first open.
    return wallet._fileReads.protect(() async {
      final network = wallet.cryptoCurrency.nativeNetwork;
      final seed = zcash.nativeMnemonicToSeed(
        await wallet.getMnemonic(),
        passphrase: await wallet.getMnemonicPassphrase(),
      );
      final store = ZcashEncryptedPendingSendStore(
        path: zcashWalletPersistencePath(
          applicationRoot: await StackFileSystem.applicationRootDirectory(),
          walletId: wallet.walletId,
          suffix: zcashWalletDatabaseSuffix,
        ),
        walletId: wallet.walletId,
        network: network.ffiLabel,
        accountFingerprint: zcash
            .deriveNativeAccountMetadata(
              seedHex: seed.seedHex,
              network: network,
            )
            .fingerprint,
        regtestNu63ActivationHeight: wallet._regtestNu63ActivationHeight,
        secureStorage: wallet.secureStorageInterface,
      );
      try {
        return await read(store);
      } finally {
        if (wallet._opened == null) await store.close();
      }
    });
  }

  /// Recreate contiguous ZIP 32 slots using the locally derived seed and the
  /// validated birthday. Retry can resume after an earlier partial import.
  Future<void> restore(Object? value) async {
    if (value == null) return;
    if (value is! List ||
        value.isEmpty ||
        value.length > _limit ||
        value.any((name) => name is! String || !_valid(name)) ||
        value.length < fingerprints.length) {
      throw const FormatException('Invalid Zcash account metadata');
    }
    final names = List<String>.of(value.cast<String>());
    await wallet._synchronizer();
    final store = wallet._stateStore!;
    final info = await store.invoke({'op': 'info'});
    if (info['account_count'] != fingerprints.length ||
        info['birthday'] != wallet.info.restoreHeight) {
      throw StateError('Zcash account restore requires a compatible WalletDb');
    }
    for (var i = fingerprints.length; i < names.length; i++) {
      await create(names[i]);
    }
    await store.updateDocument(
      (data) => {
        ...?data,
        _namesKey: {for (var i = 0; i < names.length; i++) '$i': names[i]},
      },
    );
    await refresh();
  }

  void invalidate() {
    session.invalidate();
    fingerprints.clear();
    supported = false;
  }

  /// Ends what was reviewed with the current source, as the app lock does. The
  /// accounts stay, so that the wallet receives and pays once the app is
  /// unlocked, without a sync.
  void renew() {
    final accounts = session.accounts;
    session
      ..invalidate()
      ..replace(accounts);
  }

  int index(WalletAccountRef ref) {
    final index = int.tryParse(ref.accountId);
    if (ref.walletId != wallet.walletId ||
        index == null ||
        index.toString() != ref.accountId ||
        !fingerprints.containsKey(index)) {
      throw StateError('Unknown Zcash account');
    }
    return index;
  }

  AccountSource capture([AccountSource? source]) {
    final token =
        source ?? (session.accounts.length == 1 ? session.source : null);
    session.requireSource(token);
    return token!;
  }

  int require(AccountSource? source) => index(session.requireSource(source));

  ZcashDatabaseCall call(ZcashEncryptedPendingSendStore store, int index) =>
      (request) => (wallet.deliveryOverride ?? store.invoke)({
        ...request,
        'account_index': index,
      });

  Future<ZcashPersistedWalletState?> state(int index) async {
    final store = wallet._stateStore;
    if (store == null) return null;
    return index == 0
        ? store.load()
        : store.loadAccount(index, fingerprints[index]!);
  }

  Future<List<Address>> addresses(int index) => wallet.mainDB
      .getAddresses(wallet.walletId)
      .filter()
      .derivationIndexEqualTo(index)
      .subTypeEqualTo(AddressSubType.receiving)
      .findAll();

  BigInt spendable(AccountSource? source) {
    final ref = session.requireSource(source);
    // The legacy send form reads WalletInfo, which may have refreshed since
    // the primary snapshot was opened. Never use a portfolio for Send all.
    if (legacy && !multiple && session.accounts.length == 1) {
      return wallet.info.cachedBalance.spendable.raw;
    }
    return session.lookup(ref).balance.spendable.raw;
  }

  Future<void> open(
    Object? opened,
    String seed,
    String primary,
    String ua,
  ) async {
    // Exit can complete while the initial receiver rows wait on a writer.
    // Do not invalidate a newer session or touch the closed store.
    if (opened == null || !identical(opened, wallet._opened)) {
      throw StateError('Zcash wallet closed');
    }
    // Do not carry a previous legacy opt-out or reviewed payment across
    // an open which can fail authentication on an upgraded database.
    legacy = false;
    invalidate();
    final store = wallet._stateStore!;
    final info = await store.readOperation('info');
    final count = info?['account_count'] as int?;
    // A missing or older database must not turn a portfolio balance into
    // the primary account. Secondary receive rows survive a file loss.
    if ((count ?? 0) <= 1 &&
        (multiple ||
            await wallet.mainDB
                .getAddresses(wallet.walletId)
                .filter()
                .derivationIndexGreaterThan(0)
                .subTypeEqualTo(AddressSubType.receiving)
                .isNotEmpty())) {
      session.invalidate();
      throw StateError('Zcash account metadata is incomplete');
    }
    supported = count != null && count > 0;
    final found = <int, String>{0: primary};
    final rows = <Address>[];
    if (count != null && count > 1) {
      final slots =
          (await store.invoke({'op': 'accounts'}))['accounts'] as List;
      if (slots.length != count || count > _limit) {
        throw StateError('Invalid Zcash account count');
      }
      for (var i = 0; i < count; i++) {
        final descriptor = slots[i] as DatabaseDocument;
        final fingerprint = i == 0
            ? primary
            : zcash
                  .deriveNativeAccountMetadata(
                    seedHex: seed,
                    network: wallet.cryptoCurrency.nativeNetwork,
                    accountIndex: i,
                  )
                  .fingerprint;
        if (descriptor['index'] != i ||
            descriptor['fingerprint'] != fingerprint ||
            descriptor['birthday'] != info!['birthday']) {
          throw StateError('Invalid Zcash account binding');
        }
        found[i] = fingerprint;
        if (i > 0) {
          final address = await zcash.deriveAddress(
            seedHex: seed,
            network: wallet.cryptoCurrency.nativeNetwork,
            accountIndex: i,
          );
          rows.addAll(wallet._receiverRows(address, index: i));
        }
      }
    }
    await wallet._storeRows(opened, () async {
      if (rows.isNotEmpty) await wallet.mainDB.updateOrPutAddresses(rows);
      if (!identical(opened, wallet._opened)) {
        throw StateError('Zcash wallet closed');
      }
      multiple = found.length > 1;
      legacy = count == null;
      fingerprints
        ..clear()
        ..addAll(found);
    });
    if (found.length == 1) {
      final name = (await store.readDocument())?[_namesKey] as Map?;
      if (!identical(opened, wallet._opened)) {
        throw StateError('Zcash wallet closed');
      }
      session.replace([
        WalletAccount(
          ref: WalletAccountRef(wallet.walletId, '0'),
          label: name?['0'] as String? ?? 'Primary',
          balance: wallet.info.cachedBalance,
          receivingAddress: ua,
        ),
      ]);
    } else {
      await refresh();
    }
  }

  Future<Balance> refresh([Balance? primary]) async {
    final opened = wallet._opened;
    final store = wallet._stateStore!;
    final zero = Balance.zeroFor(currency: wallet.cryptoCurrency);
    if (!supported) {
      final count =
          (await store.readOperation('info'))?['account_count'] as int?;
      supported = count != null && count > 0;
      if (supported) legacy = false;
    }
    final slots = Map.of(fingerprints);
    if (slots.isEmpty) throw StateError('Zcash wallet is closed');
    final names = (await store.readDocument())?[_namesKey] as Map?;
    final accounts = <WalletAccount>[];
    var total = zero;
    for (final i in slots.keys) {
      final addresses = await this.addresses(i);
      final ua = addresses.singleWhere(
        (a) => a.type == AddressType.zcashUnified,
      );
      final Balance balance;
      if (i == 0 && primary != null) {
        balance = primary;
      } else {
        final saved = await state(i);
        balance = saved == null
            ? zero
            : await wallet._balanceOf(ZcashWalletSnapshot.of(saved), i);
      }
      accounts.add(
        WalletAccount(
          ref: WalletAccountRef(wallet.walletId, '$i'),
          label: names?['$i'] as String? ?? (i == 0 ? 'Primary' : ''),
          balance: balance,
          receivingAddress: ua.value,
        ),
      );
      total = Balance(
        total: total.total + balance.total,
        spendable: total.spendable + balance.spendable,
        pendingSpendable: total.pendingSpendable + balance.pendingSpendable,
        blockedTotal: total.blockedTotal + balance.blockedTotal,
      );
    }
    if (!identical(opened, wallet._opened) ||
        ZcashWallet._applicationLocked ||
        slots.length != fingerprints.length) {
      throw StateError('Zcash account changed');
    }
    session.replace(accounts);
    return total;
  }

  Future<void> rename(int index, String label) async {
    if (!_valid(label)) {
      throw ArgumentError('Invalid account name');
    }
    await wallet._stateStore!.updateDocument(
      (data) => {
        ...?data,
        _namesKey: {...?(data?[_namesKey] as Map?), '$index': label.trim()},
      },
    );
    await refresh();
  }

  Future<WalletAccountRef> create(String label) => wallet._sendMutex.protect(
    () => wallet.refreshMutex.protect(() async {
      if (!_valid(label) || fingerprints.length >= _limit) {
        throw ArgumentError('Invalid account');
      }
      if (wallet._preparedSend != null ||
          ZcashWallet._building.containsKey(wallet) ||
          wallet._exited) {
        throw StateError('Finish the pending operation first');
      }
      final opened = wallet._opened;
      await wallet._synchronizer();
      final store = wallet._stateStore!;
      final info = await store.invoke({'op': 'info'});
      final i = fingerprints.length;
      if (info['account_count'] != i || info['birthday'] == null) {
        throw StateError('The database does not support another Zcash account');
      }
      final seed = zcash
          .nativeMnemonicToSeed(
            await wallet.getMnemonic(),
            passphrase: await wallet.getMnemonicPassphrase(),
          )
          .seedHex;
      final next = zcash.deriveNativeAccountMetadata(
        seedHex: seed,
        network: wallet.cryptoCurrency.nativeNetwork,
        accountIndex: i,
      );
      if (!identical(opened, wallet._opened)) {
        throw StateError('Zcash wallet closed');
      }
      await store.invoke({
        'op': 'add_account',
        'account_index': i,
        'fingerprint': next.fingerprint,
        'seed': seed,
      });
      // Import rewinds the shared scan. No earlier spendable snapshot survives.
      wallet._dropStateController();
      wallet._refreshSnapshot = null;
      session.select(null);
      final first = session.accounts.first;
      await open(opened, seed, fingerprints[0]!, first.receivingAddress);
      await rename(i, label);
      await wallet._initializeStateController(wallet._requireAccountSession());
      return WalletAccountRef(wallet.walletId, '$i');
    }),
  );
}
