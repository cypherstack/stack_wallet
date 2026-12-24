import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:mutex/mutex.dart';
import 'package:path/path.dart' as path;
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

import '../../../utilities/flutter_secure_storage_interface.dart';

const zcashWalletDatabaseSuffix = 'db';
const zcashWalletPersistenceSuffixes = [zcashWalletDatabaseSuffix];
const zcashPersistenceDirectory = 'zcash';

String zcashWalletPersistencePath({
  required Directory applicationRoot,
  required String walletId,
  String suffix = zcashWalletDatabaseSuffix,
}) {
  if (walletId.isEmpty ||
      walletId == '.' ||
      walletId == '..' ||
      walletId.contains(RegExp(r'[/:\\\x00]')) ||
      suffix != zcashWalletDatabaseSuffix) {
    throw ArgumentError('Invalid Zcash database path');
  }
  return path.join(
    applicationRoot.path,
    zcashPersistenceDirectory,
    '$walletId.$suffix',
  );
}

String zcashWalletDatabaseKey(String walletId) =>
    'zcash_wallet_db_key_$walletId';

/// The username and password the wallet gives Tor's proxy for its own
/// connection to the node.
String zcashTorIsolationKey(String walletId) =>
    'zcash_tor_isolation_v1_$walletId';

List<String> zcashWalletPersistenceKeys(String walletId) => [
  zcashWalletDatabaseKey(walletId),
  zcashTorIsolationKey(walletId),
];

class ZcashStatePersistenceException implements Exception {
  const ZcashStatePersistenceException(this.message);

  final String message;

  @override
  String toString() => 'ZcashStatePersistenceException: $message';
}

const _unavailable = ZcashStatePersistenceException(
  'Zcash wallet database is unavailable',
);

typedef _Identity = (String, String, String, int?);

/// One entry per path on the owner isolate. Rust holds the connection,
/// authenticates it and excludes writers from other isolates and processes.
final class _Session {
  final lifecycle = Mutex();
  final pending = Mutex();
  final projection = Mutex();
  ({String handle, _Identity identity, Digest keyDigest})? active;
  bool deleted = false;

  Future<void> revoke() async {
    final current = active;
    if (current == null) return;
    active = null;
    await zcash.accessWalletDatabase({'op': 'close', 'handle': current.handle});
  }
}

final _sessions = <String, _Session>{};

_Session _sessionFor(String file) => _sessions[file] ??= _Session();

typedef DatabaseDocument = Map<String, Object?>;

/// The two views share a key and handle. Each view serializes its own
/// mutations. The native writer verifies each revision at commit.
abstract base class ZcashWalletDatabase {
  ZcashWalletDatabase({
    required this.path,
    required this.walletId,
    required this.network,
    required this.accountFingerprint,
    required this.secureStorage,
    this.regtestNu63ActivationHeight,
  }) : _session = _sessionFor(path);

  final String path;
  final String walletId;
  final String network;
  final String accountFingerprint;
  final SecureStorageInterface secureStorage;
  final int? regtestNu63ActivationHeight;
  final _Session _session;
  Future<void>? _closing;

  String get kind;

  static bool _locked = false;
  static int _generation = 0;

  /// Refuse new work immediately, even on a view created during the lock.
  /// A create already inside the lifecycle lock must finish installing its
  /// encryption key before we can safely discard the handle.
  static Future<void> lockApplication() async {
    _locked = true;
    _generation++;
    await Future.wait([
      for (final session in _sessions.values)
        session.lifecycle.protect(session.revoke),
    ]);
  }

  static void unlockApplication() => _locked = false;

  /// A closed store cannot reacquire a handle, even if the user later
  /// unlocks the same wallet.
  Future<void> close() =>
      _closing ??= _session.lifecycle.protect(_session.revoke);

  _Identity get _identity =>
      (walletId, network, accountFingerprint, regtestNu63ActivationHeight);

  void _requireOpen() {
    final active = _session.active;
    if (_locked ||
        _closing != null ||
        _session.deleted ||
        (active != null && active.identity != _identity)) {
      throw _unavailable;
    }
  }

  Future<String?> _handle({required bool create}) async {
    final active = _session.active;
    final type = await FileSystemEntity.type(path, followLinks: false);
    var absent = type == FileSystemEntityType.notFound;
    if (!absent && type != FileSystemEntityType.file) throw _unavailable;
    _requireOpen();
    var encoded = await secureStorage.read(
      key: zcashWalletDatabaseKey(walletId),
    );
    _requireOpen();
    if (!absent && active == null && encoded == _unfinished) {
      // The app stopped while it made this database. Nothing was written to
      // it yet, and nothing opens it.
      await zcash.accessWalletDatabase({
        'op': 'delete',
        'path': path,
        'wallet': walletId,
      });
      absent = true;
    }
    if ((!absent && encoded == null) || (absent && active != null)) {
      throw _unavailable;
    }
    // A key without its database opens nothing: iOS keeps the key of an app
    // that was removed. The database is made again, with a new key.
    if (absent) encoded = null;
    if (absent && !create) return null;

    final key = encoded == null ? _newKey() : base64Decode(encoded);
    try {
      if (key.length != 32) throw _unavailable;
      final digest = sha256.convert(key);
      if (active != null) {
        if (digest != active.keyDigest ||
            _session.active?.handle != active.handle) {
          throw _unavailable;
        }
        return active.handle;
      }
      if (absent) {
        await File(path).parent.create(recursive: true);
        await _storeKey(_unfinished);
      }
      _requireOpen();
      final result = await zcash.accessWalletDatabase({
        'op': absent ? 'create' : 'open',
        'path': path,
        'wallet': walletId,
        'network': network,
        'fingerprint': accountFingerprint,
        'regtest_nu63_activation_height': ?regtestNu63ActivationHeight,
      }, key);
      final handle = result['handle'] as String;
      try {
        // Before the handle is shared.
        if (absent) await _storeKey(base64Encode(key));
        _requireOpen();
        _session.active = (
          handle: handle,
          identity: _identity,
          keyDigest: digest,
        );
        return handle;
      } catch (_) {
        await zcash.accessWalletDatabase({'op': 'close', 'handle': handle});
        rethrow;
      }
    } finally {
      key.fillRange(0, key.length, 0);
    }
  }

  /// In place of the key of a database until it is made, which takes more than
  /// one step. A database whose key is missing is left alone: a keychain can
  /// fail to answer.
  static const _unfinished = 'unfinished';

  Future<void> _storeKey(String value) async {
    final key = zcashWalletDatabaseKey(walletId);
    await secureStorage.write(key: key, value: value);
    if (await secureStorage.read(key: key) != value) throw _unavailable;
  }

  static Uint8List _newKey() {
    final random = Random.secure();
    final key = Uint8List(32);
    for (var i = 0; i < key.length; i++) {
      key[i] = random.nextInt(256);
    }
    return key;
  }

  Future<String?> _access({required bool create}) async {
    _requireOpen();
    // Secure storage can pause for permission while a node change opens
    // the sync view. Only opening or revoking a handle needs the lifecycle
    // lock. Rust serializes operations on a live handle.
    final active = _session.active;
    if (active == null) {
      return _session.lifecycle.protect(() async {
        _requireOpen();
        try {
          return await _handle(create: create);
        } catch (_) {
          await _session.revoke();
          throw _unavailable;
        }
      });
    }
    try {
      return await _handle(create: create);
    } catch (_) {
      await _session.lifecycle.protect(() async {
        if (_session.active?.handle == active.handle) await _session.revoke();
      });
      throw _unavailable;
    }
  }

  Future<DatabaseDocument> _call(
    String handle,
    DatabaseDocument request,
  ) async {
    _requireOpen();
    try {
      final result = await zcash.accessWalletDatabase({
        ...request,
        'handle': handle,
      });
      _requireOpen();
      if (handle != _session.active?.handle) throw _unavailable;
      return result;
    } catch (_) {
      // Decoding errors can include the wallet data they could not parse.
      throw _unavailable;
    }
  }

  Future<DatabaseDocument> invoke(DatabaseDocument request) async {
    final handle = await _access(create: false);
    if (handle == null) throw _unavailable;
    return _call(handle, request);
  }

  Future<DatabaseDocument?> readWalletView() => readOperation('view');

  /// What the database answers to [op], or null while there is none.
  Future<DatabaseDocument?> readOperation(String op) async {
    final handle = await _access(create: false);
    if (handle == null) return null;
    return _call(handle, {'op': op});
  }

  /// A batch carries the revision it started from. A much later callback
  /// cannot acquire a new revision and overwrite newer discovery progress.
  Future<DatabaseDocument> writeCheckpoint(
    DatabaseDocument data,
    DatabaseDocument operation,
    int? revision,
  ) async {
    _requireOpen();
    final generation = _generation;
    return _session.projection.protect(() async {
      if (generation != _generation) throw _unavailable;
      final handle = await _access(create: revision == null);
      if (handle == null) throw _unavailable;
      if (revision == null) {
        final current = await _call(handle, {'op': 'read', 'kind': kind});
        if (current['value'] != null ||
            await _access(create: false) != handle) {
          throw _unavailable;
        }
        revision = current['revision'] as int;
      }
      return _call(handle, {
        ...operation,
        'kind': kind,
        'revision': revision,
        'value': data,
      });
    });
  }

  Future<DatabaseDocument?> readDocument() async {
    final handle = await _access(create: false);
    if (handle == null) return null;
    final result = await _call(handle, {'op': 'read', 'kind': kind});
    return result['value'] as DatabaseDocument?;
  }

  Future<void> updateDocument(
    DatabaseDocument? Function(DatabaseDocument?) change, {
    DatabaseDocument command = const {'op': 'write'},
  }) async {
    _requireOpen();
    final generation = _generation;
    final mutex = kind == 'pending' ? _session.pending : _session.projection;
    await mutex.protect(() async {
      // A mutation queued before the lock must not run after authentication.
      if (generation != _generation) throw _unavailable;
      final handle = (await _access(create: true))!;
      final current = await _call(handle, {'op': 'read', 'kind': kind});
      final value = change(current['value'] as DatabaseDocument?);
      // A device lock or key replacement while reading the prior revision
      // must stop the write, including one authorizing a submission.
      if (await _access(create: false) != handle) throw _unavailable;
      await _call(handle, {
        ...command,
        'kind': kind,
        'revision': current['revision'] as int,
        'value': value,
      });
    });
  }
}

/// Native deletion takes the writer lease and removes exactly this wallet
/// and its SQLite sidecars. A failure keeps the key available for retry.
Future<void> deleteZcashWalletPersistence({
  required Directory applicationRoot,
  required String walletId,
  required SecureStorageInterface secureStorage,
}) async {
  final file = zcashWalletPersistencePath(
    applicationRoot: applicationRoot,
    walletId: walletId,
  );
  final session = _sessionFor(file);
  await session.lifecycle.protect(() async {
    await session.revoke();
    session.deleted = true;
    final parent = await FileSystemEntity.type(
      File(file).parent.path,
      followLinks: false,
    );
    if (parent != FileSystemEntityType.notFound) {
      if (parent != FileSystemEntityType.directory) throw _unavailable;
      try {
        await zcash.accessWalletDatabase({
          'op': 'delete',
          'path': file,
          'wallet': walletId,
        });
      } catch (_) {
        throw _unavailable;
      }
    }
    for (final key in zcashWalletPersistenceKeys(walletId)) {
      await secureStorage.delete(key: key);
    }
    _sessions.remove(file);
  });
}
