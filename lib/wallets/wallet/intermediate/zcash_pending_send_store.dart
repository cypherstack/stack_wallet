import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

import '../../../utilities/flutter_secure_storage_interface.dart';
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
    this.transactionHex,
  });

  factory ZcashMoveRecord.fromJson(Map<String, Object?> json) =>
      ZcashMoveRecord(
        feeZatoshis: json['fee'] as int,
        expiryHeight: json['expiry'] as int,
        movedZatoshis: json['moved'] as int? ?? 0,
        pool: json['pool'] as String? ?? 'transparent',
        outpoints: {...(json['outpoints'] as List? ?? const []).cast<String>()},
        transactionHex: json['tx'] as String?,
      );

  /// The node does not report the fee of the mined transaction.
  final int feeZatoshis;

  /// What arrives in Ironwood. The history lists the move with it while no
  /// block holds the transaction.
  final int movedZatoshis;

  /// The pool the funds leave.
  final String pool;

  /// The move cannot be mined from this height on.
  final int expiryHeight;

  /// The coins the move spends, as `txid:index`. Empty once they are no
  /// longer held back.
  final Set<String> outpoints;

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
  );

  Map<String, Object?> toJson() => {
    'fee': feeZatoshis,
    'expiry': expiryHeight,
    'moved': movedZatoshis,
    'pool': pool,
    'outpoints': outpoints.toList(),
    'tx': ?transactionHex,
  };
}

/// The next transfer of the wallet's Orchard funds to Ironwood (ZIP 318):
/// what was drawn for it when it was scheduled, and its transaction once
/// that was handed to a node. The pending sends are for Sapling and Ironwood
/// notes, so such a transfer has no record there.
final class ZcashOrchardTransferRecord {
  const ZcashOrchardTransferRecord({
    required this.noteNullifier,
    required this.denominationZatoshis,
    required this.feeZatoshis,
    required this.broadcastHeight,
    required this.expiryHeight,
    this.txid,
    this.transactionHex,
  }) : assert((txid == null) == (transactionHex == null));

  factory ZcashOrchardTransferRecord.fromJson(Map<String, Object?> json) =>
      ZcashOrchardTransferRecord(
        noteNullifier: json['note'] as String,
        denominationZatoshis: json['denomination'] as int,
        feeZatoshis: json['fee'] as int,
        broadcastHeight: json['broadcast'] as int,
        expiryHeight: json['expiry'] as int,
        txid: json['txid'] as String?,
        transactionHex: json['transaction'] as String?,
      );

  /// The nullifier of the Orchard note that funds the transfer.
  final String noteNullifier;

  /// What crosses to Ironwood: one of ZIP 318's denominations.
  final int denominationZatoshis;
  final int feeZatoshis;

  /// The transfer is not sent before this height. Drawn once, so that asking
  /// again does not draw a shorter wait.
  final int broadcastHeight;

  /// The transfer cannot be mined from this height on.
  final int expiryHeight;

  /// Set from the first submission on, with the transaction, which is kept
  /// so that it can be handed to a node again.
  final String? txid;
  final String? transactionHex;

  bool get wasSubmitted => txid != null;

  ZcashOrchardTransferRecord submittedAs({
    required String txid,
    required String transactionHex,
  }) => ZcashOrchardTransferRecord(
    noteNullifier: noteNullifier,
    denominationZatoshis: denominationZatoshis,
    feeZatoshis: feeZatoshis,
    broadcastHeight: broadcastHeight,
    expiryHeight: expiryHeight,
    txid: txid.toLowerCase(),
    transactionHex: transactionHex,
  );

  ZcashOrchardTransferRecord get notSubmitted => ZcashOrchardTransferRecord(
    noteNullifier: noteNullifier,
    denominationZatoshis: denominationZatoshis,
    feeZatoshis: feeZatoshis,
    broadcastHeight: broadcastHeight,
    expiryHeight: expiryHeight,
  );

  Map<String, Object?> toJson() => {
    'note': noteNullifier,
    'denomination': denominationZatoshis,
    'fee': feeZatoshis,
    'broadcast': broadcastHeight,
    'expiry': expiryHeight,
    'txid': ?txid,
    'transaction': ?transactionHex,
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

  /// Optional in the payload: absent while no Orchard transfer is scheduled.
  static const _orchardField = 'orchard_transfer';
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
    );
  });

  /// The next transfer of Orchard funds, or null when none is scheduled.
  Future<ZcashOrchardTransferRecord?> loadOrchardTransfer() =>
      withZcashFileLock(path, () async => _orchardOf(await _loadPayload()));

  /// Stores [transfer] as the next transfer of Orchard funds, or none.
  Future<void> saveOrchardTransfer(ZcashOrchardTransferRecord? transfer) =>
      withZcashFileLock(path, () async {
        final payload = await _loadPayload();
        await _save(
          pending: _pendingOf(payload).toJson(),
          moves: payload?[_movesField],
          orchard: transfer?.toJson(),
        );
      });

  static ZcashOrchardTransferRecord? _orchardOf(Map<String, Object?>? payload) {
    final stored = payload?[_orchardField];
    if (stored == null) return null;
    try {
      return ZcashOrchardTransferRecord.fromJson(
        (stored as Map).cast<String, Object?>(),
      );
    } on Object {
      throw const ZcashStatePersistenceException(
        'pending-send state holds a malformed Orchard transfer',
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

  static Map<String, ZcashMoveRecord> _movesOf(Map<String, Object?>? payload) {
    final stored = payload?[_movesField];
    try {
      return {
        if (stored is Map)
          for (final move in stored.entries)
            move.key as String: ZcashMoveRecord.fromJson(
              (move.value as Map).cast<String, Object?>(),
            ),
      };
    } on Object {
      throw const ZcashStatePersistenceException(
        'pending-send state holds a malformed transparent move',
      );
    }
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
}
