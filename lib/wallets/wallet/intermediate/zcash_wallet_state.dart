import 'dart:math';

import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

import 'zcash_wallet_persistence.dart';

export 'zcash_wallet_persistence.dart' show ZcashStatePersistenceException;

/// A view of a single committed scan. The controller writes the progress of
/// the transparent discovery only. The database knows what is scanned.
class ZcashPersistedWalletState {
  ZcashPersistedWalletState({
    required this.syncState,
    required this.observedChainHeight,
    Map<String, int> transparentHistoryFrontiers = const {},
    this.blockTimes = const {},
    this.spendableIronwood,
  }) : transparentHistoryFrontiers = Map.unmodifiable(
         transparentHistoryFrontiers,
       );

  final zcash.ZcashWalletSyncState syncState;
  final int observedChainHeight;
  final Map<String, int> transparentHistoryFrontiers;
  final Map<int, int> blockTimes;
  final int? spendableIronwood;
  int? _revision;

  ZcashPersistedWalletState copyWith({
    int? observedChainHeight,
    Map<String, int>? transparentHistoryFrontiers,
  }) => ZcashPersistedWalletState(
    syncState: syncState,
    observedChainHeight: observedChainHeight ?? this.observedChainHeight,
    transparentHistoryFrontiers:
        transparentHistoryFrontiers ?? this.transparentHistoryFrontiers,
    blockTimes: blockTimes,
    spendableIronwood: spendableIronwood,
  ).._revision = _revision;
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

  @override
  String get kind => 'projection';

  Future<ZcashPersistedWalletState?> load() async {
    for (var attempt = 1; ; attempt++) {
      final view = await readWalletView();
      if (view == null || view['value'] == null) return null;
      try {
        return await _read(view);
      } on ZcashStatePersistenceException {
        // A scan can store its next blocks between two pages of the history,
        // which belong to one revision.
        if (attempt == 5 ||
            (await readWalletView())?['revision'] == view['revision']) {
          rethrow;
        }
      }
    }
  }

  Future<ZcashPersistedWalletState> _read(DatabaseDocument view) async {
    try {
      final data = view['value'] as DatabaseDocument;
      if (data['version'] != 3) throw const FormatException();
      final revision = view['revision'] as int;
      final through = view['scanned'] as int?;
      final birthday = view['birthday'] as int?;
      final observed = data['observed_chain_height'] as int;
      // Without an account the first block of the wallet is still to come.
      final position = through ?? (birthday == null ? observed : birthday - 1);
      final hash = view['hash'] as String?;
      final frontiers = (data['transparent_history_frontiers'] as Map)
          .cast<String, int>();
      if (frontiers.entries.any((e) => e.key.isEmpty || e.value < 0)) {
        throw const FormatException();
      }
      // What was read above the position went with the blocks of a rewind, and
      // is read again.
      var transparentHeight = data['transparent_height'] as int?;
      var transparentHash = data['transparent_hash'] as String?;
      if (transparentHeight != null && transparentHeight > position) {
        transparentHeight = hash == null ? null : position;
        transparentHash = hash;
      }
      final watched = {
        for (final receiver in data['receivers'] as List)
          (receiver as Map)['address'],
      };
      final outputs = (view['outputs'] as List? ?? const [])
          .cast<DatabaseDocument>();
      final inputs = view['inputs'] as DatabaseDocument?;
      DatabaseDocument pool(String name) => {
        'note_store_version': 2,
        'pool': name,
        'account_fingerprint': accountFingerprint,
        if (through != null) ...{
          'covered_from': birthday!,
          'covered_through': through,
        },
        if (inputs == null) ...{
          'notes': const [],
          'spends': const [],
        } else
          ...inputs[name] as DatabaseDocument,
      };
      final rows = <DatabaseDocument>[];
      if (through != null) {
        while (true) {
          final page = await invoke({
            'op': 'history',
            'revision': revision,
            'offset': rows.length,
          });
          rows.addAll((page['entries'] as List).cast<DatabaseDocument>());
          if (!(page['more'] as bool)) break;
        }
      }
      final history = zcash.ZcashTransactionHistory.fromWallet(rows);
      return ZcashPersistedWalletState(
        syncState: zcash.ZcashWalletSyncState(
          nextHeight: position + 1,
          priorBlockHash: hash,
          network: zcash.ZcashAddressNetwork.fromJson(network),
          accountFingerprint: accountFingerprint,
          sapling: zcash.SaplingNoteStore.fromJson(pool('sapling')),
          orchard: zcash.OrchardNoteStore.fromJson(pool('orchard')),
          ironwood: zcash.IronwoodNoteStore.fromJson(pool('ironwood')),
          minedHistory: history,
          transparent: zcash.ZcashTransparentState.fromJson({
            'transparent_state_version': zcash.ZcashTransparentState.version,
            'network': network,
            'account_fingerprint': accountFingerprint,
            'receivers': data['receivers'],
            // A compact batch can mine a self-payment before discovery
            // catches up. Only project coins covered by the last refresh, of
            // the receivers it asked for: the database can watch more.
            'outputs': [
              if (transparentHeight != null)
                for (final output in outputs)
                  if ((output['mined_height'] as int) <= transparentHeight &&
                      watched.contains(output['address']))
                    output,
            ],
            'refreshed_through_height': transparentHeight,
            'refreshed_through_block_hash': transparentHash,
          }),
        ),
        observedChainHeight: observed,
        spendableIronwood: through == null
            ? 0
            : view['spendable_ironwood'] as int,
        transparentHistoryFrontiers: {
          for (final e in frontiers.entries) e.key: min(e.value, position),
        },
        blockTimes: {
          for (final entry in history.entries) entry.height: entry.timestamp!,
        },
      ).._revision = revision;
    } catch (_) {
      throw const ZcashStatePersistenceException(
        'Zcash wallet checkpoint is malformed',
      );
    }
  }

  /// Writes [state] with [command]. A scan of blocks that do not continue the
  /// chain of the wallet stores nothing, and the height they part at is
  /// returned.
  Future<int?> save(
    ZcashPersistedWalletState state, {
    DatabaseDocument command = const {'op': 'write'},
  }) async {
    final sync = state.syncState;
    if (sync.network != zcash.ZcashAddressNetwork.fromJson(network) ||
        sync.accountFingerprint != accountFingerprint) {
      throw const ZcashStatePersistenceException(
        'wallet state belongs to a different account or consensus network',
      );
    }
    final result = await writeCheckpoint(
      {
        'version': 3,
        'observed_chain_height': state.observedChainHeight,
        'transparent_history_frontiers': state.transparentHistoryFrontiers,
        'receivers': [
          for (final receiver in sync.transparent.receivers) receiver.toJson(),
        ],
        'transparent_height': sync.transparent.refreshedThroughHeight,
        'transparent_hash': sync.transparent.refreshedThroughBlockHash,
      },
      command,
      state._revision,
    );
    if (result['reorg'] case final int height) return height;
    state._revision = result['revision'] as int;
    return null;
  }

  /// The first block of the wallet. A rescan keeps it. Null when the database
  /// has no account yet.
  Future<int?> birthday() async =>
      (await readWalletView())?['birthday'] as int?;

  /// The hash of a block that the wallet has scanned, or of the one before its
  /// birthday, in the byte order of the protocol. Null for any other.
  Future<String?> blockHash(int height) async =>
      (await invoke({'op': 'block', 'height': height}))['hash'] as String?;

  Future<void> reset() => updateDocument(
    (_) => null,
    command: const {'op': 'rewind', 'height': null},
  );
}
