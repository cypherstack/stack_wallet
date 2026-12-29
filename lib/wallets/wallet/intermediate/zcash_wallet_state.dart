import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

import 'zcash_wallet_persistence.dart';

export 'zcash_wallet_persistence.dart' show ZcashStatePersistenceException;

/// What the wallet's database holds of the chain, as of one block.
class ZcashPersistedWalletState {
  const ZcashPersistedWalletState({
    required this.syncState,
    this.spendableIronwood,
  });

  final zcash.ZcashWalletSyncState syncState;
  final int? spendableIronwood;

  /// The last scanned block, or the one before the wallet's birthday.
  int get observedChainHeight => syncState.nextHeight - 1;
}

base class ZcashEncryptedWalletStateStore extends ZcashWalletDatabase {
  ZcashEncryptedWalletStateStore({
    required super.path,
    required super.walletId,
    required super.network,
    required super.accountFingerprint,
    required super.secureStorage,
    super.regtestNu63ActivationHeight,
  });

  /// Null while the database does not know the account yet.
  Future<ZcashPersistedWalletState?> load() async {
    for (var attempt = 1; ; attempt++) {
      final view = await readOperation('view');
      if (view == null || view['birthday'] == null) return null;
      try {
        return await _read(view);
      } on ZcashStatePersistenceException {
        // A scan can store its next blocks between two pages of the history,
        // which are of one chain.
        if (attempt == 5 ||
            (await readOperation('view'))?['hash'] == view['hash']) {
          rethrow;
        }
      }
    }
  }

  Future<ZcashPersistedWalletState> loadAccount(
    int index,
    String fingerprint,
  ) async {
    final view = await invoke({'op': 'view', 'account_index': index});
    return _read(view, index: index, fingerprint: fingerprint);
  }

  Future<ZcashPersistedWalletState> _read(
    DatabaseDocument view, {
    int index = 0,
    String? fingerprint,
  }) async {
    try {
      final through = view['scanned'] as int?;
      final birthday = view['birthday'] as int;
      final hash = view['hash'] as String;
      final inputs = view['inputs'] as DatabaseDocument;
      DatabaseDocument pool(String name) => {
        'note_store_version': 2,
        'pool': name,
        'account_fingerprint': fingerprint ?? accountFingerprint,
        if (through != null) ...{
          'covered_from': birthday,
          'covered_through': through,
        },
        ...inputs[name] as DatabaseDocument,
      };
      final rows = <DatabaseDocument>[];
      while (true) {
        final page = await invoke({
          'op': 'history',
          'account_index': index,
          'hash': hash,
          'offset': rows.length,
        });
        rows.addAll((page['entries'] as List).cast<DatabaseDocument>());
        if (!(page['more'] as bool)) break;
      }
      return ZcashPersistedWalletState(
        syncState: zcash.ZcashWalletSyncState(
          nextHeight: through == null ? birthday : through + 1,
          priorBlockHash: hash,
          network: zcash.ZcashAddressNetwork.fromJson(network),
          accountFingerprint: fingerprint ?? accountFingerprint,
          sapling: zcash.SaplingNoteStore.fromJson(pool('sapling')),
          orchard: zcash.OrchardNoteStore.fromJson(pool('orchard')),
          ironwood: zcash.IronwoodNoteStore.fromJson(pool('ironwood')),
          minedHistory: zcash.ZcashTransactionHistory.fromWallet(rows),
          transparent: [
            for (final coin in view['outputs'] as List)
              zcash.ZcashTransparentCoin.fromWallet(coin as DatabaseDocument),
          ],
        ),
        spendableIronwood: view['spendable_ironwood'] as int,
      );
    } catch (_) {
      throw const ZcashStatePersistenceException(
        'Zcash wallet checkpoint is malformed',
      );
    }
  }

  /// Makes the account of [ufvk], whose first block follows [birthday].
  Future<void> initialize({
    required String ufvk,
    required DatabaseDocument birthday,
  }) => invoke({
    'op': 'initialize',
    'ufvk': ufvk,
    'birthday': birthday,
  }, create: true);

  /// The hash of a block that the wallet has scanned, or of the one before its
  /// birthday, in the byte order of the protocol. Null for any other.
  Future<String?> blockHash(int height) async =>
      (await invoke({'op': 'block', 'height': height}))['hash'] as String?;

  /// Forgets what was scanned, and keeps the account and its birthday.
  Future<void> reset() =>
      invoke(const {'op': 'rewind', 'height': null}, create: true);
}
