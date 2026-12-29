import 'dart:async';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart'
    show
        TargetPlatform,
        ValueListenable,
        ValueNotifier,
        defaultTargetPlatform,
        visibleForTesting;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:socks5_proxy/socks_client.dart';
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

import '../utilities/logger.dart';
import '../utilities/prefs.dart';
import '../utilities/stack_file_system.dart';
import 'tor_service.dart';

/// The Sapling proving parameters: two files of about 52 MB together, the
/// same for every wallet, that a Zcash transaction with a Sapling spend or
/// output is proven with.
///
/// They are downloaded once, into the app's data directory (on iOS, its
/// caches), and used only after their lengths and SHA-256 digests match the
/// ones the Zcash project publishes
/// (`zcash.officialSaplingParameterManifestV1`). The download goes through
/// Tor when Tor is enabled.
///
/// A Zcash wallet is created, or restored from its phrase, only once they are
/// on the device (see `ensureZcashSaplingParameters`), which downloads them
/// first, and asks the user before a download that the app's settings would not
/// allow. Opening a wallet neither asks nor waits for them. A send that needs
/// them and does not find them, as after they were deleted, downloads them too,
/// shows the download's [progress] and can be cancelled; nothing is downloaded
/// for it while the app's external calls are turned off, or away from Wi-Fi
/// while the app syncs on Wi-Fi only: see [settingsRefusal]. Files that are on
/// the device are used.
class ZcashSaplingParameters {
  ZcashSaplingParameters({
    Future<Directory> Function()? cacheRoot,
    zcash.SaplingParameterSource? source,
    this.manifest = zcash.officialSaplingParameterManifestV1,
    Future<String?> Function()? downloadRefusal,
  }) : _cacheRoot = cacheRoot ?? _defaultCacheRoot,
       _source = _Gated(
         source ?? const _DownloadSource(),
         downloadRefusal ?? settingsRefusal,
       );

  /// Why the app's settings do not let the parameters be downloaded now, in
  /// words for the user, or null when they do.
  static Future<String?> settingsRefusal() async =>
      switch ((await blockingSettings()).firstOrNull) {
        ZcashSaplingDownloadSetting.externalCalls =>
          'They are a download of 52 MB from download.z.cash, and '
              'external calls are turned off in the privacy settings. Turn '
              'them on to download the parameters.',
        ZcashSaplingDownloadSetting.wifiOnly =>
          'They are a download of 52 MB, and this app is set to sync on '
              'Wi-Fi only. Connect to Wi-Fi to download them.',
        null => null,
      };

  /// The settings that do not let the parameters be downloaded now: none
  /// when the download is allowed.
  static Future<List<ZcashSaplingDownloadSetting>> blockingSettings() async {
    final prefs = Prefs.instance;
    return [
      if (!prefs.externalCalls) ZcashSaplingDownloadSetting.externalCalls,
      if (prefs.wifiOnly &&
          !(await Connectivity().checkConnectivity()).contains(
            ConnectivityResult.wifi,
          ))
        ZcashSaplingDownloadSetting.wifiOnly,
    ];
  }

  static ZcashSaplingParameters get instance => _instance;
  static ZcashSaplingParameters _instance = ZcashSaplingParameters();

  /// Replaces [instance], for a test of a flow that uses it.
  @visibleForTesting
  static set instance(ZcashSaplingParameters parameters) =>
      _instance = parameters;

  /// The source that downloads the files from [base] over HTTP, without
  /// Tor, for a test.
  @visibleForTesting
  static zcash.SaplingParameterSource httpSource({
    required Uri base,
    Duration answerTimeout = const Duration(seconds: 30),
  }) =>
      _DownloadSource(base: base, answerTimeout: answerTimeout, useTor: false);

  /// Where the Zcash project serves the parameters.
  static final downloadBase = Uri.https('download.z.cash', '/downloads/');

  /// The files to fetch, with the lengths and digests they must have.
  final zcash.SaplingParameterManifest manifest;

  final Future<Directory> Function() _cacheRoot;
  final _Gated _source;

  /// How many of the [totalBytes] of a download in progress have come, or
  /// null while none is.
  ValueListenable<int?> get progress => _source.received;

  /// What the files weigh together.
  int get totalBytes =>
      manifest.spend.expectedBytes + manifest.output.expectedBytes;

  zcash.SaplingProvingParameters? _installed;

  /// The download under way. Callers that arrive meanwhile share it.
  Future<zcash.SaplingProvingParameters>? _downloading;

  /// A look for the files on disk that is under way.
  Future<bool>? _checking;

  /// Whether a download is under way. One that a flow stopped waiting for
  /// goes on, for the next time.
  bool get downloading => _downloading != null;

  /// The user stopped waiting for the download. One that goes on only
  /// because the user agreed to it against the settings stops at its next
  /// piece, unless the settings now allow it: the agreement was for a
  /// download the user waits for.
  void withdrawAgreement() {
    if (_source.overrideSettings) _source.withdrawn = true;
  }

  /// The verified parameters, downloaded first if they are not on disk.
  /// Callers that arrive during a download share it, and its [progress].
  ///
  /// A download that makes no progress for 30 seconds fails, and so does one
  /// that is not done in an hour: a slow connection, such as Tor, needs more
  /// than the cache's default of ten minutes. A failed download starts over.
  ///
  /// When they are not on disk and the settings do not let them be
  /// downloaded, it fails with [ZcashSaplingParameterDownloadRefused],
  /// unless [overrideSettings] is set: the user agreed to the download.
  Future<zcash.SaplingProvingParameters> resolve({
    bool overrideSettings = false,
  }) async {
    while (true) {
      final installed = _installed;
      if (installed != null) {
        if (await _onDisk(installed)) return installed;
        _forget(installed);
        continue;
      }
      // The cache would let a download share a look at the disk, which
      // installs nothing.
      final checking = _checking;
      if (checking != null) {
        await checking;
        continue;
      }
      final running = _downloading;
      if (running == null) break;
      // A caller that agreed to the download lets it go on against the
      // settings.
      if (overrideSettings) _source.overrideSettings = true;
      try {
        return await running;
      } on ZcashSaplingParameterDownloadRefused {
        // Refused before this caller's agreement was asked for: its own
        // download goes ahead.
        if (!overrideSettings) rethrow;
      }
    }
    _source.received.value = null;
    // The reason an earlier download was refused is not this one's.
    _source.refusal = null;
    _source.overrideSettings = overrideSettings;
    final download = _download();
    _downloading = download;
    download.whenComplete(() => _downloading = null).ignore();
    return download;
  }

  Future<zcash.SaplingProvingParameters> _download() async {
    try {
      return _installed = await zcash.SaplingProvingParameterCache(
        cacheRoot: await _cacheRoot(),
        manifest: manifest,
        totalTimeout: const Duration(hours: 1),
      ).resolve(source: _source);
    } catch (_) {
      // The cache reports only that its source failed.
      final refusal = _source.refusal;
      if (refusal != null) throw ZcashSaplingParameterDownloadRefused(refusal);
      rethrow;
    } finally {
      _source.received.value = null;
      _source.overrideSettings = false;
      _source.withdrawn = false;
    }
  }

  /// Whether the verified parameters are on the device. Nothing is
  /// downloaded, and a download under way is not waited for.
  Future<bool> isInstalled() async {
    final installed = _installed;
    if (installed != null) {
      if (await _onDisk(installed)) return true;
      _forget(installed);
    }
    if (_downloading != null) return false;
    final checking = _checking ??= _check();
    checking.whenComplete(() {
      if (identical(_checking, checking)) _checking = null;
    }).ignore();
    return checking;
  }

  Future<bool> _check() async {
    try {
      // With no source, the cache looks at the disk and creates nothing.
      _installed = await zcash.SaplingProvingParameterCache(
        cacheRoot: await _cacheRoot(),
        manifest: manifest,
      ).resolve();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Whether the files of [installed] are still on the device, with the
  /// lengths they were verified with. A look, without hashing them again.
  Future<bool> _onDisk(zcash.SaplingProvingParameters installed) async {
    for (final (path, artifact) in [
      (installed.spendParamsPath, manifest.spend),
      (installed.outputParamsPath, manifest.output),
    ]) {
      final stat = await File(path).stat();
      if (stat.type != FileSystemEntityType.file ||
          stat.size != artifact.expectedBytes) {
        return false;
      }
    }
    return true;
  }

  /// Forgets [installed], unless other parameters took its place meanwhile.
  void _forget(zcash.SaplingProvingParameters installed) {
    if (identical(_installed, installed)) _installed = null;
  }

  /// What to tell the user about an [error] of [resolve].
  static String describe(Object error) => switch (error) {
    ZcashSaplingParameterDownloadRefused(:final reason) => reason,
    zcash.SaplingParameterException(
      failure: zcash.SaplingParameterFailure.wrongSize ||
          zcash.SaplingParameterFailure.wrongHash,
    ) =>
      'The download was not the published files. Try again later.',
    zcash.SaplingParameterException(
      failure: zcash.SaplingParameterFailure.storageFailure ||
          zcash.SaplingParameterFailure.publishFailed ||
          zcash.SaplingParameterFailure.untrustedCacheEntry,
    ) =>
      'They could not be saved on this device.',
    _ when Prefs.instance.useTor =>
      'They could not be downloaded through Tor. Check that Tor is '
          'connected and try again.',
    _ => 'They could not be downloaded. Check the connection and try again.',
  };

  /// On iOS the app's data directory is backed up to iCloud, and the
  /// parameters are public files that can be downloaded again: they are kept
  /// in the caches. The system may clear those while the app is not running,
  /// and they are then downloaded again when they are needed. Files kept in
  /// the data directory before are moved there.
  static Future<Directory> _defaultCacheRoot() async {
    final data = Directory(
      p.join(
        (await StackFileSystem.applicationRootDirectory()).path,
        'zcash',
        'sapling_parameters',
      ),
    );
    if (defaultTargetPlatform != TargetPlatform.iOS) return data;
    final caches = Directory(
      p.join(
        (await getApplicationCacheDirectory()).path,
        'zcash',
        'sapling_parameters',
      ),
    );
    try {
      if (await data.exists()) {
        if (await caches.exists()) {
          await data.delete(recursive: true);
        } else {
          await caches.parent.create(recursive: true);
          await data.rename(caches.path);
        }
      }
    } catch (e, s) {
      // The caches get the files by a download instead.
      Logging.instance.w(
        'Moving the Sapling parameters to the caches failed',
        error: e,
        stackTrace: s,
      );
    }
    return caches;
  }
}

/// A setting of the app that keeps the parameters from being downloaded.
enum ZcashSaplingDownloadSetting {
  /// External calls are turned off in the privacy settings.
  externalCalls,

  /// The app syncs on Wi-Fi only, and the device is not on Wi-Fi.
  wifiOnly,
}

/// The app's settings do not let the parameters be downloaded now.
class ZcashSaplingParameterDownloadRefused implements Exception {
  const ZcashSaplingParameterDownloadRefused(this.reason);

  /// Why, and what to change, in words for the user.
  final String reason;

  @override
  String toString() => reason;
}

/// A source that is opened only when the settings allow a download.
class _Gated implements zcash.SaplingParameterSource {
  _Gated(this._source, this._refusal);

  final zcash.SaplingParameterSource _source;
  final Future<String?> Function() _refusal;

  /// Why the last file was not opened, when the settings refused it.
  String? refusal;

  /// Whether files are downloaded whatever the settings say.
  bool overrideSettings = false;

  /// Whether the agreement that [overrideSettings] stands for was withdrawn:
  /// the settings are asked again before the next piece.
  bool withdrawn = false;

  /// The bytes downloaded so far, of every file, while a download goes on.
  final received = ValueNotifier<int?>(null);

  @override
  Stream<List<int>> open(zcash.SaplingParameterArtifact artifact) async* {
    // Withdrawn between two files: the next one is not opened against the
    // settings.
    if (withdrawn) {
      withdrawn = false;
      overrideSettings = false;
    }
    final refused = refusal = overrideSettings ? null : await _refusal();
    if (refused != null) throw ZcashSaplingParameterDownloadRefused(refused);
    final before = received.value ?? 0;
    var count = 0;
    received.value = before;
    // Not relayed in a loop here, which would hear only with the next piece
    // that nobody listens anymore: never, when the server stalls.
    yield* _source.open(artifact).asyncMap((chunk) async {
      if (withdrawn) {
        withdrawn = false;
        overrideSettings = false;
        final refused = refusal = await _refusal();
        if (refused != null) {
          throw ZcashSaplingParameterDownloadRefused(refused);
        }
      }
      count += chunk.length;
      received.value = before + count;
      return chunk;
    });
  }
}

class _DownloadSource implements zcash.SaplingParameterSource {
  const _DownloadSource({
    this.base,
    this.answerTimeout = const Duration(seconds: 30),
    this.useTor,
  });

  /// Where the files are served, when not
  /// [ZcashSaplingParameters.downloadBase].
  final Uri? base;

  /// How long the server has to answer the request. The cache stops a
  /// download whose body makes no progress, but not one whose server took
  /// the request and never answers it, which would keep the connection open.
  final Duration answerTimeout;

  /// Whether to go through Tor, when not as the settings say.
  final bool? useTor;

  @override
  Stream<List<int>> open(zcash.SaplingParameterArtifact artifact) async* {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 30);
    try {
      if (useTor ?? Prefs.instance.useTor) {
        final proxy = TorService.sharedInstance.getProxyInfo();
        SocksTCPClient.assignToHttpClient(client, [
          ProxySettings(proxy.host, proxy.port),
        ]);
      }
      final request = await client
          .getUrl(
            (base ?? ZcashSaplingParameters.downloadBase).resolve(
              artifact.fileName,
            ),
          )
          .timeout(answerTimeout);
      final response = await request.close().timeout(answerTimeout);
      if (response.statusCode != HttpStatus.ok) {
        throw HttpException(
          'The Sapling parameter server answered ${response.statusCode}',
        );
      }
      yield* response;
    } catch (e, s) {
      // The cache reports only that the source failed.
      Logging.instance.w(
        'Downloading ${artifact.fileName} failed',
        error: e,
        stackTrace: s,
      );
      rethrow;
    } finally {
      client.close(force: true);
    }
  }
}
