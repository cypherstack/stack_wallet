import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:stackwallet/services/zcash_sapling_parameters.dart';
import 'package:stackwallet/utilities/stack_file_system.dart';
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

final _spend = utf8.encode('spend parameters');
final _output = utf8.encode('output parameters');

/// A pair small enough to serve from memory, checked as the real one is.
final _manifest = zcash.SaplingParameterManifest(
  version: 'test-v1',
  spend: zcash.SaplingParameterArtifact(
    fileName: 'sapling-spend.params',
    expectedBytes: _spend.length,
    sha256Hex: sha256.convert(_spend).toString(),
  ),
  output: zcash.SaplingParameterArtifact(
    fileName: 'sapling-output.params',
    expectedBytes: _output.length,
    sha256Hex: sha256.convert(_output).toString(),
  ),
);

/// The directories of an iOS app, in [library].
class _IosPaths extends PathProviderPlatform {
  _IosPaths(this.library);

  final String library;

  @override
  Future<String?> getLibraryPath() async => library;

  @override
  Future<String?> getApplicationCachePath() async {
    final caches = Directory(p.join(library, 'Caches'));
    await caches.create(recursive: true);
    return caches.path;
  }
}

class _Source implements zcash.SaplingParameterSource {
  _Source({this.spend, this.gate});

  /// What is served for the spend file, when not the right bytes.
  final List<int>? spend;
  final Future<void>? gate;
  final opened = <String>[];

  @override
  Stream<List<int>> open(zcash.SaplingParameterArtifact artifact) async* {
    opened.add(artifact.fileName);
    await gate;
    yield artifact.fileName == _manifest.spend.fileName
        ? spend ?? _spend
        : _output;
  }
}

void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('zcash_sapling_parameters_');
    addTearDown(() => root.delete(recursive: true));
  });

  ZcashSaplingParameters service(
    zcash.SaplingParameterSource source, {
    Future<String?> Function()? refusal,
  }) => ZcashSaplingParameters(
    cacheRoot: () async => root,
    source: source,
    manifest: _manifest,
    downloadRefusal: refusal ?? () async => null,
  );

  test('downloads the parameters once and then uses the files', () async {
    final source = _Source();
    final first = service(source);

    final parameters = await first.resolve();

    expect(source.opened, ['sapling-spend.params', 'sapling-output.params']);
    expect(File(parameters.spendParamsPath).readAsBytesSync(), _spend);
    expect(File(parameters.outputParamsPath).readAsBytesSync(), _output);
    await first.resolve();
    expect(source.opened, hasLength(2));

    // After a restart the files on disk are used, with no download.
    final offline = _Source(spend: const []);
    final again = await service(offline).resolve();
    expect(again.spendParamsPath, parameters.spendParamsPath);
    expect(offline.opened, isEmpty);
  });

  test('refuses a download that is not the published file', () async {
    final tampered = _Source(spend: utf8.encode('spend parameterz'));

    await expectLater(
      service(tampered).resolve(),
      throwsA(
        isA<zcash.SaplingParameterException>().having(
          (error) => error.failure,
          'failure',
          zcash.SaplingParameterFailure.wrongHash,
        ),
      ),
    );

    // Nothing was installed, and a later download of the right file works.
    final source = _Source();
    await service(source).resolve();
    expect(source.opened, hasLength(2));
  });

  test('tells the user what kind of failure a download had', () async {
    Object? error;
    try {
      await service(_Source(spend: utf8.encode('spend parameterz'))).resolve();
    } catch (e) {
      error = e;
    }

    expect(
      ZcashSaplingParameters.describe(error!),
      'The download was not the published files. Try again later.',
    );
    expect(
      ZcashSaplingParameters.describe(
        const zcash.SaplingParameterException(
          zcash.SaplingParameterFailure.storageFailure,
          'storage',
        ),
      ),
      'They could not be saved on this device.',
    );
    expect(
      ZcashSaplingParameters.describe(
        const zcash.SaplingParameterException(
          zcash.SaplingParameterFailure.sourceInterrupted,
          'source',
        ),
      ),
      'They could not be downloaded. Check the connection and try again.',
    );
  });

  test('nothing is downloaded while the settings refuse it, and files that '
      'are on the device are used all the same', () async {
    String? refusal = 'External calls are turned off.';
    final source = _Source();
    final parameters = service(source, refusal: () async => refusal);

    // A send that needs them is told why it cannot have them.
    Object? error;
    try {
      await parameters.resolve();
    } catch (e) {
      error = e;
    }
    expect(error, isA<ZcashSaplingParameterDownloadRefused>());
    expect(
      ZcashSaplingParameters.describe(error!),
      'External calls are turned off.',
    );
    expect(source.opened, isEmpty);

    // Once the settings allow it they are downloaded.
    refusal = null;
    await parameters.resolve();
    expect(source.opened, hasLength(2));

    // Then they are on the device, and a refusal no longer matters.
    refusal = 'External calls are turned off.';
    final later = _Source();
    await service(later, refusal: () async => refusal).resolve();
    expect(later.opened, isEmpty);
  });

  test('callers that arrive during a download share it', () async {
    final gate = Completer<void>();
    final source = _Source(gate: gate.future);
    final parameters = service(source);

    final first = parameters.resolve();
    final second = parameters.resolve();
    gate.complete();

    expect((await first).spendParamsPath, (await second).spendParamsPath);
    expect(source.opened, hasLength(2));
  });

  test('on iOS they are kept in the caches, and downloaded again once the '
      'system cleared those', () async {
    final library = p.join(root.path, 'Library');
    final caches = p.join(library, 'Caches');
    final data = Directory(p.join(library, 'zcash', 'sapling_parameters'));
    StackFileSystem.setDesktopOverrideDir(library);
    final paths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _IosPaths(library);
    addTearDown(() => PathProviderPlatform.instance = paths);
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    ZcashSaplingParameters inAppDirectories(
      zcash.SaplingParameterSource source,
    ) => ZcashSaplingParameters(
      source: source,
      manifest: _manifest,
      downloadRefusal: () async => null,
    );

    // Files kept in the data directory before are moved, with no download.
    await ZcashSaplingParameters(
      cacheRoot: () async => data,
      source: _Source(),
      manifest: _manifest,
      downloadRefusal: () async => null,
    ).resolve();
    final offline = _Source(spend: const []);
    final moved = await inAppDirectories(offline).resolve();
    expect(offline.opened, isEmpty);
    expect(p.isWithin(caches, moved.spendParamsPath), isTrue);
    expect(data.existsSync(), isFalse);

    // The system clears the caches while the app is not running.
    Directory(caches).deleteSync(recursive: true);
    final source = _Source();
    final again = await inAppDirectories(source).resolve();
    expect(source.opened, hasLength(2));
    expect(p.isWithin(caches, again.spendParamsPath), isTrue);
    expect(File(again.spendParamsPath).readAsBytesSync(), _spend);

    // Elsewhere they stay in the data directory.
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final android = await inAppDirectories(_Source()).resolve();
    expect(p.isWithin(data.path, android.spendParamsPath), isTrue);
  });

  test('a download tells how many of its bytes have come', () async {
    final parameters = service(_Source());
    final seen = <int?>[];
    parameters.progress.addListener(() => seen.add(parameters.progress.value));

    expect(parameters.totalBytes, _spend.length + _output.length);
    await parameters.resolve();

    expect(seen.first, 0);
    expect(seen, contains(_spend.length));
    expect(seen, contains(_spend.length + _output.length));
    // None goes on once it is done.
    expect(seen.last, isNull);
  });

  test('a failure after a refusal is not told as that refusal', () async {
    String? refusal = 'External calls are turned off.';
    var rootFails = false;
    final parameters = ZcashSaplingParameters(
      cacheRoot: () async {
        if (rootFails) throw const FileSystemException('no room');
        return root;
      },
      source: _Source(),
      manifest: _manifest,
      downloadRefusal: () async => refusal,
    );
    await expectLater(
      parameters.resolve(),
      throwsA(isA<ZcashSaplingParameterDownloadRefused>()),
    );

    refusal = null;
    rootFails = true;
    Object? error;
    try {
      await parameters.resolve();
    } catch (e) {
      error = e;
    }
    expect(error, isA<FileSystemException>());
  });

  test(
    'a server that takes the request and never answers it is let go',
    () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final accepted = <Socket>[];
      final closed = Completer<void>();
      server.listen((socket) {
        accepted.add(socket);
        // Reads the request and says nothing.
        socket.listen((_) {}, onDone: closed.complete);
      });
      addTearDown(() async {
        for (final socket in accepted) {
          socket.destroy();
        }
        await server.close();
      });
      final source = ZcashSaplingParameters.httpSource(
        base: Uri.http('127.0.0.1:${server.port}', '/'),
        answerTimeout: const Duration(milliseconds: 200),
      );

      await expectLater(
        source.open(_manifest.spend).drain<void>(),
        throwsA(isA<TimeoutException>()),
      );
      // The connection is closed, not left to the server.
      await closed.future.timeout(const Duration(seconds: 5));
    },
  );
}
