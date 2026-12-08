import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

import '../../../utilities/flutter_secure_storage_interface.dart';
import '../../../utilities/logger.dart';
import 'zcash_orchard_migration.dart';
import 'zcash_wallet_state.dart';
import 'zcash_wallet_persistence.dart';

/// A move to Ironwood that was handed to the node and that the pending
/// sends, which are for payments from shielded notes, have no record of: a
/// move of transparent coins.
final class ZcashMoveRecord {
  const ZcashMoveRecord({
    required this.feeZatoshis,
    required this.expiryHeight,
    this.movedZatoshis = 0,
    this.pool = 'transparent',
    this.outpoints = const {},
    this.orchardNote,
    this.transactionHex,
  });

  factory ZcashMoveRecord.fromJson(Map<String, Object?> json) =>
      ZcashMoveRecord(
        feeZatoshis: json['fee'] as int,
        expiryHeight: json['expiry'] as int,
        movedZatoshis: json['moved'] as int? ?? 0,
        pool: json['pool'] as String? ?? 'transparent',
        outpoints: {...(json['outpoints'] as List? ?? const []).cast<String>()},
        orchardNote: json['note'] as String?,
        transactionHex: json['tx'] as String?,
      );

  /// The node does not report the fee of the mined transaction.
  final int feeZatoshis;

  /// What arrives in Ironwood. The history lists the move with it while no
  /// block holds the transaction.
  final int movedZatoshis;

  /// The pool the funds leave.
  final String pool;

  /// The height of the last block the move can be mined in.
  final int expiryHeight;

  /// The coins the move spends, as `txid:index`. Empty once they are no
  /// longer held back.
  final Set<String> outpoints;

  /// The nullifier of the note a transfer from Orchard spends: one whose
  /// note is gone was spent by another transaction, and is never mined.
  final String? orchardNote;

  /// The transaction, while no node has answered a submission of it: the
  /// wallet hands it to the node again as it syncs.
  final String? transactionHex;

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
    'tx': ?transactionHex,
  };
}

/// An account-bound store kept separate from the sync checkpoint.
///
/// Sync checkpoints and send reservations have different commit points. A
/// separate authenticated file prevents a later sync save from erasing a
/// reservation that was durably recorded immediately before broadcast.
final class ZcashEncryptedPendingSendStore {
  ZcashEncryptedPendingSendStore({
    required this.path,
    required this.walletId,
    required this.network,
    required this.accountFingerprint,
    required this.secureStorage,
  });

  static const _envelopeVersion = 1;
  static const _payloadVersion = 1;

  /// Optional in the payload: absent until a move is recorded.
  static const _movesField = 'moves';

  /// Optional in the payload: absent while no migration of Orchard funds is
  /// under way.
  static const _orchardField = 'orchard_migration';

  /// Optional in the payload: absent until a memo is read from the chain.
  static const _memosField = 'memos';
  static final _cipher = AesGcm.with256bits();

  final String path;
  final String walletId;
  final String network;
  final String accountFingerprint;
  final SecureStorageInterface secureStorage;

  String get _keyName => zcashPendingSendKey(walletId);

  List<int> get _aad => utf8.encode(
    'stack-wallet-zcash-pending|$_envelopeVersion|$walletId|$network|'
    '$accountFingerprint',
  );

  Future<zcash.IronwoodPendingSendState> load() =>
      withZcashFileLock(path, () async => _pendingOf(await _loadPayload()));

  Future<void> save(zcash.IronwoodPendingSendState state) =>
      withZcashFileLock(path, () async {
        Map<String, Object?>? payload;
        try {
          payload = await _loadPayload();
        } on ZcashStatePersistenceException {
          // A file that cannot be read is replaced, as before it held moves.
        }
        await _save(
          pending: state.toJson(),
          moves: payload?[_movesField],
          orchard: payload?[_orchardField],
          memos: payload?[_memosField],
        );
      });

  /// The recorded moves, by lower-case txid.
  Future<Map<String, ZcashMoveRecord>> loadMoves() =>
      withZcashFileLock(path, () async => _movesOf(await _loadPayload()));

  /// Applies [change] to the recorded moves and stores the result, as one
  /// step that no other load or save of this store runs into.
  Future<void> updateMoves(
    void Function(Map<String, ZcashMoveRecord> moves) change,
  ) => withZcashFileLock(path, () async {
    final payload = await _loadPayload();
    final moves = _movesOf(payload);
    change(moves);
    await _save(
      pending: _pendingOf(payload).toJson(),
      moves: {for (final move in moves.entries) move.key: move.value.toJson()},
      orchard: payload?[_orchardField],
      memos: payload?[_memosField],
    );
  });

  /// The memos read from the chain so far, by lower-case txid. An empty one
  /// stands for a transaction that was read and has none.
  Future<Map<String, String>> loadMemos() =>
      withZcashFileLock(path, () async => _memosOf(await _loadPayload()));

  /// Keeps [memo] as what the chain holds for the transaction [txid].
  Future<void> saveMemo(String txid, String memo) =>
      withZcashFileLock(path, () async {
        final payload = await _loadPayload();
        await _save(
          pending: _pendingOf(payload).toJson(),
          moves: payload?[_movesField],
          orchard: payload?[_orchardField],
          memos: {..._memosOf(payload), txid.toLowerCase(): memo},
        );
      });

  static Map<String, String> _memosOf(Map<String, Object?>? payload) {
    final stored = payload?[_memosField];
    if (stored == null) return {};
    try {
      return (stored as Map).cast<String, String>().map(
        (txid, memo) => MapEntry(txid, memo),
      );
    } on Object {
      throw const ZcashStatePersistenceException(
        'pending-send state holds malformed memos',
      );
    }
  }

  /// The migration of Orchard funds under way, or null when there is none.
  Future<ZcashMigrationRecord?> loadOrchardMigration() =>
      withZcashFileLock(path, () async => _orchardOf(await _loadPayload()));

  /// Stores [migration] as the migration of Orchard funds under way, or
  /// none.
  Future<void> saveOrchardMigration(ZcashMigrationRecord? migration) =>
      withZcashFileLock(path, () async {
        final payload = await _loadPayload();
        await _save(
          pending: _pendingOf(payload).toJson(),
          moves: payload?[_movesField],
          orchard: migration?.toJson(),
          memos: payload?[_memosField],
        );
      });

  /// Applies [change] to the recorded moves and stores the result with
  /// [migration] as the migration of Orchard funds under way, in one write:
  /// a step of the migration and the move that lists it change together.
  Future<void> updateMovesWithOrchardMigration(
    void Function(Map<String, ZcashMoveRecord> moves) change,
    ZcashMigrationRecord? migration,
  ) => withZcashFileLock(path, () async {
    final payload = await _loadPayload();
    final moves = _movesOf(payload);
    change(moves);
    await _save(
      pending: _pendingOf(payload).toJson(),
      moves: {for (final move in moves.entries) move.key: move.value.toJson()},
      orchard: migration?.toJson(),
      memos: payload?[_memosField],
    );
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

  static zcash.IronwoodPendingSendState _pendingOf(
    Map<String, Object?>? payload,
  ) => payload == null
      ? zcash.IronwoodPendingSendState()
      : zcash.IronwoodPendingSendState.fromJson(
          (payload['pending'] as Map).cast<String, Object?>(),
        );

  /// The recorded moves of [payload]. A record that does not read is left
  /// out, and the next update of the moves drops it: every send and refresh
  /// reads the moves, and one bad record would otherwise stop them all.
  static Map<String, ZcashMoveRecord> _movesOf(Map<String, Object?>? payload) {
    final stored = payload?[_movesField];
    final moves = <String, ZcashMoveRecord>{};
    if (stored is! Map) return moves;
    var malformed = 0;
    for (final move in stored.entries) {
      try {
        moves[move.key as String] = ZcashMoveRecord.fromJson(
          (move.value as Map).cast<String, Object?>(),
        );
      } on Object {
        malformed++;
      }
    }
    if (malformed > 0) {
      // Without the records: they name the wallet's coins.
      Logging.instance.w(
        'The Zcash pending-send state holds $malformed malformed move '
        'records, which are left out',
      );
    }
    return moves;
  }

  /// The decrypted payload, or null when nothing was saved yet.
  Future<Map<String, Object?>?> _loadPayload() async {
    await _refuseSymlink(path);
    await _removeInterruptedWrite();
    final file = File(path);
    if (!await file.exists()) return null;
    final encodedKey = await secureStorage.read(key: _keyName);
    if (encodedKey == null) {
      throw const ZcashStatePersistenceException(
        'encrypted pending-send state exists but its key is missing',
      );
    }
    try {
      final envelope = (jsonDecode(await file.readAsString()) as Map)
          .cast<String, Object?>();
      if (envelope['version'] != _envelopeVersion) {
        throw const ZcashStatePersistenceException(
          'unsupported encrypted pending-send envelope version',
        );
      }
      final clear = await _cipher.decrypt(
        SecretBox(
          base64Decode(envelope['ciphertext'] as String),
          nonce: base64Decode(envelope['nonce'] as String),
          mac: Mac(base64Decode(envelope['mac'] as String)),
        ),
        secretKey: SecretKey(base64Decode(encodedKey)),
        aad: _aad,
      );
      final payload = (jsonDecode(utf8.decode(clear)) as Map)
          .cast<String, Object?>();
      if (payload['version'] != _payloadVersion ||
          payload['network'] != network ||
          payload['account_fingerprint'] != accountFingerprint ||
          payload['pending'] is! Map) {
        throw const ZcashStatePersistenceException(
          'pending-send payload belongs to another wallet or is malformed',
        );
      }
      // Read here, so that a malformed state is reported as a corrupt file.
      _pendingOf(payload);
      return payload;
    } on ZcashStatePersistenceException {
      rethrow;
    } on Object {
      // The cause is left out: a decoding error quotes what it decoded.
      throw const ZcashStatePersistenceException(
        'pending-send state failed authentication or is corrupt',
      );
    }
  }

  Future<void> _save({
    required Map<String, Object?> pending,
    required Object? moves,
    required Object? orchard,
    required Object? memos,
  }) async {
    await _refuseSymlink(path);
    await _refuseSymlink('$path.tmp');
    var encodedKey = await secureStorage.read(key: _keyName);
    if (encodedKey == null) {
      encodedKey = base64Encode(
        await (await _cipher.newSecretKey()).extractBytes(),
      );
      await secureStorage.write(key: _keyName, value: encodedKey);
    }
    final clear = utf8.encode(
      jsonEncode({
        'version': _payloadVersion,
        'network': network,
        'account_fingerprint': accountFingerprint,
        'pending': pending,
        _movesField: ?moves,
        _orchardField: ?orchard,
        _memosField: ?memos,
      }),
    );
    final box = await _cipher.encrypt(
      clear,
      secretKey: SecretKey(base64Decode(encodedKey)),
      nonce: _cipher.newNonce(),
      aad: _aad,
    );
    final envelope = jsonEncode({
      'version': _envelopeVersion,
      'nonce': base64Encode(box.nonce),
      'ciphertext': base64Encode(box.cipherText),
      'mac': base64Encode(box.mac.bytes),
    });
    final temporary = File('$path.tmp');
    await temporary.parent.create(recursive: true);
    try {
      await temporary.writeAsString(envelope, flush: true);
      await temporary.rename(path);
    } finally {
      if (await temporary.exists()) await temporary.delete();
    }
  }

  Future<void> _removeInterruptedWrite() async {
    await _refuseSymlink('$path.tmp');
    final temporary = File('$path.tmp');
    if (await temporary.exists()) await temporary.delete();
  }

  Future<void> _refuseSymlink(String candidate) async {
    if (await FileSystemEntity.type(candidate, followLinks: false) ==
        FileSystemEntityType.link) {
      throw const ZcashStatePersistenceException(
        'refusing to access pending-send state through a symbolic link',
      );
    }
  }

  /// Moves a file that does not load to [unreadablePath], so that the next
  /// save starts an empty one. Every load fails on such a file, and every
  /// change loads first. Reports whether it moved one. Call while nothing
  /// else writes the file.
  Future<bool> setAsideUnreadable() async {
    try {
      await load();
      return false;
    } on ZcashStatePersistenceException {
      return withZcashFileLock(path, () async {
        await _refuseSymlink(path);
        await File(path).rename(unreadablePath);
        return true;
      });
    }
  }

  /// Where [setAsideUnreadable] keeps the file it moved.
  String get unreadablePath => '$path.unreadable';
}
