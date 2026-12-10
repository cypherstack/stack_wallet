import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

import 'zcash_database_delivery.dart';
import 'zcash_orchard_migration.dart';
import 'zcash_wallet_persistence.dart';

/// A move to Ironwood that was handed to the node and that is not among the
/// sends of the database, which spend shielded notes: a move of transparent
/// coins.
final class ZcashMoveRecord {
  const ZcashMoveRecord({
    required this.feeZatoshis,
    required this.expiryHeight,
    this.movedZatoshis = 0,
    this.pool = 'transparent',
    this.outpoints = const {},
    this.orchardNote,
    this.awaitingReply = false,
  });

  static final _outpoint = RegExp(r'^[0-9a-f]{64}:(0|[1-9][0-9]{0,9})$');

  factory ZcashMoveRecord.fromJson(Map<String, Object?> json) {
    final pool = json['pool'];
    final coins = json['outpoints'];
    if ((pool != 'transparent' && pool != 'orchard') ||
        coins is! List ||
        json['awaiting'] is! bool ||
        (pool == 'transparent' && json['awaiting'] == true && coins.isEmpty)) {
      throw const FormatException('invalid pending move');
    }
    for (final coin in coins) {
      final match = coin is String ? _outpoint.firstMatch(coin) : null;
      if (match == null || int.parse(match[1]!) > 0xffffffff) {
        throw const FormatException('invalid pending outpoint');
      }
    }
    return ZcashMoveRecord(
      feeZatoshis: json['fee'] as int,
      expiryHeight: json['expiry'] as int,
      movedZatoshis: json['moved'] as int,
      pool: pool as String,
      outpoints: coins.cast<String>().toSet(),
      orchardNote: json['note'] as String?,
      awaitingReply: json['awaiting'] as bool,
    );
  }

  /// The node does not report the fee of the mined transaction.
  final int feeZatoshis;

  /// What arrives in Ironwood. The history lists the move with it while no
  /// block holds the transaction.
  final int movedZatoshis;

  /// The pool the funds leave.
  final String pool;

  /// The height of the last block the move can be mined in.
  final int expiryHeight;

  /// The coins the move spends, as `txid:index`.
  final Set<String> outpoints;

  /// The nullifier of the note a transfer from Orchard spends: one whose
  /// note is gone was spent by another transaction, and is never mined.
  final String? orchardNote;

  /// An unanswered handoff may retry the original authorization in WalletDb.
  final bool awaitingReply;

  /// This record once a node has answered, or once the move is in a block
  /// or can no longer be mined.
  ZcashMoveRecord get answered => ZcashMoveRecord(
    feeZatoshis: feeZatoshis,
    expiryHeight: expiryHeight,
    movedZatoshis: movedZatoshis,
    pool: pool,
    outpoints: outpoints,
    orchardNote: orchardNote,
  );

  Map<String, Object?> toJson() => {
    'fee': feeZatoshis,
    'expiry': expiryHeight,
    'moved': movedZatoshis,
    'pool': pool,
    'outpoints': outpoints.toList(),
    'note': ?orchardNote,
    'awaiting': awaitingReply,
  };
}

/// What the wallet keeps in its database of its own: the moves and the plan
/// of a migration of Orchard funds. The payments are the database's.
final class ZcashEncryptedPendingSendStore extends ZcashWalletDatabase {
  ZcashEncryptedPendingSendStore({
    required super.path,
    required super.walletId,
    required super.network,
    required super.accountFingerprint,
    required super.secureStorage,
    super.regtestNu63ActivationHeight,
  });

  @override
  String get kind => 'pending';

  static const _movesField = 'moves';
  static const _orchardField = 'orchard_migration';

  static DatabaseDocument? _checked(DatabaseDocument? payload) {
    try {
      _movesOf(payload);
      return payload;
    } on ZcashStatePersistenceException {
      rethrow;
    } catch (_) {
      throw const ZcashStatePersistenceException('pending sends are malformed');
    }
  }

  Future<DatabaseDocument?> _read() async => _checked(await readDocument());

  Future<void> _update(void Function(DatabaseDocument) change) =>
      updateDocument((data) {
        final payload = _checked(data) ?? {};
        change(payload);
        return payload;
      });

  /// The sends the wallet submitted, mined ones included, as its database
  /// recorded them. [database] stands in for it.
  Future<List<zcash.ZcashWalletSend>> loadSends([
    ZcashDatabaseCall? database,
  ]) async {
    // Moves that do not read may hold coins: nothing is told without them.
    await _read();
    final reply = database == null
        ? await readOperation('sends')
        : await database({'op': 'sends'});
    return reply == null ? const [] : zcash.ZcashWalletSend.listFromJson(reply);
  }

  Future<Map<String, ZcashMoveRecord>> loadMoves() async =>
      _movesOf(await _read());

  void _changeMoves(
    DatabaseDocument payload,
    void Function(Map<String, ZcashMoveRecord>) change,
  ) {
    final moves = _movesOf(payload);
    change(moves);
    payload[_movesField] = {
      for (final move in moves.entries) move.key: move.value.toJson(),
    };
  }

  Future<void> updateMoves(
    void Function(Map<String, ZcashMoveRecord> moves) change,
  ) => _update((payload) => _changeMoves(payload, change));

  Future<ZcashMigrationRecord?> loadOrchardMigration() async =>
      _orchardOf(await _read());

  void _setMigration(
    DatabaseDocument payload,
    ZcashMigrationRecord? migration,
  ) {
    // An unreadable plan may still hold an unanswered transfer.
    _orchardOf(payload);
    if (migration == null) {
      payload.remove(_orchardField);
    } else {
      payload[_orchardField] = migration.toJson();
    }
  }

  Future<void> saveOrchardMigration(ZcashMigrationRecord? migration) =>
      _update((payload) => _setMigration(payload, migration));

  /// Store the approved step and its matching move atomically.
  Future<void> updateMovesWithOrchardMigration(
    void Function(Map<String, ZcashMoveRecord> moves) change,
    ZcashMigrationRecord? migration,
  ) => _update((payload) {
    _changeMoves(payload, change);
    _setMigration(payload, migration);
  });

  static ZcashMigrationRecord? _orchardOf(Map<String, Object?>? payload) {
    final stored = payload?[_orchardField];
    if (stored == null) return null;
    try {
      return ZcashMigrationRecord.fromJson(
        (stored as Map).cast<String, Object?>(),
      );
    } on Object {
      throw const ZcashStatePersistenceException(
        'pending-send state holds a malformed Orchard migration',
      );
    }
  }

  // An unreadable reservation may cover a submitted transaction. Do not
  // make its inputs available or drop the record on the next write.
  static Map<String, ZcashMoveRecord> _movesOf(Map<String, Object?>? payload) {
    if (payload == null || !payload.containsKey(_movesField)) return {};
    try {
      return {
        for (final entry in (payload[_movesField] as Map).entries)
          entry.key as String: ZcashMoveRecord.fromJson(
            (entry.value as Map).cast<String, Object?>(),
          ),
      };
    } on Object {
      throw const ZcashStatePersistenceException(
        'pending-send state holds malformed moves',
      );
    }
  }
}
