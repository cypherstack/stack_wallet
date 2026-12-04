import 'dart:io';

import 'package:mutex/mutex.dart';
import 'package:path/path.dart' as path;

import '../../../utilities/flutter_secure_storage_interface.dart';

const zcashWalletStateSuffix = 'state';
const zcashPendingSendSuffix = 'pending';
const zcashWalletPersistenceSuffixes = <String>[
  zcashWalletStateSuffix,
  zcashPendingSendSuffix,
];

/// The directory under the application root that holds Zcash wallet files.
const zcashPersistenceDirectory = 'zcash';

/// The file that holds one wallet's Zcash data of the kind [suffix] names.
String zcashWalletPersistencePath({
  required Directory applicationRoot,
  required String walletId,
  required String suffix,
}) {
  if (walletId.isEmpty ||
      walletId == '.' ||
      walletId == '..' ||
      walletId.contains('/') ||
      walletId.contains(r'\')) {
    throw ArgumentError.value(
      walletId,
      'walletId',
      'must be one path-safe segment',
    );
  }
  return path.join(
    applicationRoot.path,
    zcashPersistenceDirectory,
    '$walletId.$suffix',
  );
}

final _fileLocks = <String, Mutex>{};

/// Runs [operation] alone among the operations on the file at [filePath].
///
/// A save writes a temporary file and renames it, and a load removes a
/// temporary file an interrupted save left. Without this a load during a save
/// would remove the file the save is about to rename. Refreshes and sends use
/// separate store objects for the same file, so the lock is per path.
Future<T> withZcashFileLock<T>(
  String filePath,
  Future<T> Function() operation,
) => (_fileLocks[filePath] ??= Mutex()).protect(operation);

String zcashWalletStateKey(String walletId) =>
    'zcash_wallet_state_key_v1_$walletId';

String zcashPendingSendKey(String walletId) =>
    'zcash_pending_send_key_v1_$walletId';

/// The username and password the wallet gives Tor's proxy for its own
/// connection to the node.
String zcashTorIsolationKey(String walletId) =>
    'zcash_tor_isolation_v1_$walletId';

List<String> zcashWalletPersistenceKeys(String walletId) => [
  zcashWalletStateKey(walletId),
  zcashPendingSendKey(walletId),
  zcashTorIsolationKey(walletId),
];

/// Removes exactly one wallet's Zcash checkpoints and their encryption keys.
/// Other wallets' files are never traversed.
Future<void> deleteZcashWalletPersistence({
  required Directory applicationRoot,
  required String walletId,
  required SecureStorageInterface secureStorage,
}) async {
  Object? firstError;
  StackTrace? firstStackTrace;

  Future<void> attempt(Future<void> Function() operation) async {
    try {
      await operation();
    } catch (error, stackTrace) {
      firstError ??= error;
      firstStackTrace ??= stackTrace;
    }
  }

  for (final suffix in zcashWalletPersistenceSuffixes) {
    final persistedPath = zcashWalletPersistencePath(
      applicationRoot: applicationRoot,
      walletId: walletId,
      suffix: suffix,
    );
    await attempt(
      () => withZcashFileLock(persistedPath, () async {
        await _deleteExactFile(persistedPath);
        await _deleteExactFile('$persistedPath.tmp');
        // A file that did not load, which a rescan set aside.
        await _deleteExactFile('$persistedPath.unreadable');
      }),
    );
  }
  if (firstError != null) {
    Error.throwWithStackTrace(firstError!, firstStackTrace!);
  }
  for (final key in zcashWalletPersistenceKeys(walletId)) {
    await attempt(() => secureStorage.delete(key: key));
  }

  if (firstError != null) {
    Error.throwWithStackTrace(firstError!, firstStackTrace!);
  }
}

Future<void> _deleteExactFile(String candidate) async {
  switch (await FileSystemEntity.type(candidate, followLinks: false)) {
    case FileSystemEntityType.notFound:
      return;
    case FileSystemEntityType.file:
      await File(candidate).delete();
    case FileSystemEntityType.link:
      await Link(candidate).delete();
    default:
      throw FileSystemException(
        'refusing to delete a non-file Zcash persistence path',
        candidate,
      );
  }
}
