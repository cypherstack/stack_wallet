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
  _Source({this.spend, this.gate, this.gatedFile});

  /// What is served for the spend file, when not the right bytes.
  final List<int>? spend;

  /// What a file waits for before it is served: every file, or only the
  /// one named [gatedFile] when it is set.
  final Future<void>? gate;
  final String? gatedFile;
  final opened = <String>[];

  @override
  Stream<List<int>> open(zcash.SaplingParameterArtifact artifact) async* {
    opened.add(artifact.fileName);
    if (gatedFile == null || gatedFile == artifact.fileName) await gate;
    yield artifact.fileName == _manifest.spend.fileName
        ? spend ?? _spend
        : _output;
  }
}

/// Serves [bytes] for every file.
class _Server implements zcash.SaplingParameterSource {
  _Server(this.bytes);

  final Stream<List<int>> bytes;

  @override
  Stream<List<int>> open(zcash.SaplingParameterArtifact artifact) => bytes;
}

/// Serves both files, and calls [onSpendServed] once the whole spend file
/// was taken.
class _WithdrawAfterSpend implements zcash.SaplingParameterSource {
  _WithdrawAfterSpend(this.onSpendServed);

  final void Function() onSpendServed;
  final opened = <String>[];

  @override
  Stream<List<int>> open(zcash.SaplingParameterArtifact artifact) async* {
    opened.add(artifact.fileName);
    if (artifact.fileName == _manifest.spend.fileName) {
      yield _spend;
      await Future<void>.delayed(Duration.zero);
      onSpendServed();
    } else {
      yield _output;
    }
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

  test('says whether the parameters are on the device, without a '
      'download', () async {
    final source = _Source();
    expect(await service(source).isInstalled(), isFalse);
    expect(source.opened, isEmpty);

    await service(source).resolve();
    expect(await service(_Source()).isInstalled(), isTrue);
  });

  test('files that are deleted after they were verified are downloaded '
      'again', () async {
    final source = _Source();
    final parameters = service(source);
    final installed = await parameters.resolve();
    expect(await parameters.isInstalled(), isTrue);

    File(installed.outputParamsPath).deleteSync();
    expect(await parameters.isInstalled(), isFalse);
    await parameters.resolve();
    expect(source.opened, hasLength(4));
    expect(await parameters.isInstalled(), isTrue);

    // A send that needs them finds out too, with no look before it.
    File(installed.spendParamsPath).deleteSync();
    final again = await parameters.resolve();
    expect(source.opened, hasLength(6));
    expect(File(again.spendParamsPath).readAsBytesSync(), _spend);
  });

  test('downloads against the settings once the user agrees', () async {
    final source = _Source();
    final parameters = service(
      source,
      refusal: () async => 'External calls are turned off.',
    );

    await expectLater(
      parameters.resolve(),
      throwsA(isA<ZcashSaplingParameterDownloadRefused>()),
    );
    expect(source.opened, isEmpty);

    await parameters.resolve(overrideSettings: true);
    expect(source.opened, hasLength(2));
    expect(await parameters.isInstalled(), isTrue);
  });

  test('a look at the disk creates nothing, and does not wait for a '
      'download', () async {
    final gate = Completer<void>();
    final parameters = service(_Source(gate: gate.future));
    expect(await parameters.isInstalled(), isFalse);
    expect(root.listSync(), isEmpty);

    final download = parameters.resolve();
    expect(parameters.downloading, isTrue);
    // At once, while the download waits.
    expect(await parameters.isInstalled(), isFalse);
    gate.complete();
    await download;
    expect(parameters.downloading, isFalse);
    expect(await parameters.isInstalled(), isTrue);
  });

  test('a download that starts during a look at the disk waits for the '
      'look, and does not share it', () async {
    final source = _Source();
    final parameters = service(source);

    final look = parameters.isInstalled();
    final download = parameters.resolve();
    expect(await look, isFalse);
    await download;
    expect(source.opened, hasLength(2));
  });

  test(
    'a download the user agreed to against the settings stops when the '
    'user stops waiting for it, and one the settings allow goes on',
    () async {
      for (final allowedNow in [false, true]) {
        final gate = Completer<void>();
        String? refused = 'External calls are turned off.';
        final source = _Source(
          gate: gate.future,
          gatedFile: _manifest.output.fileName,
        );
        final parameters = service(source, refusal: () async => refused);

        final download = parameters.resolve(overrideSettings: true);
        // The output file waits.
        while (source.opened.length < 2) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        parameters.withdrawAgreement();
        if (allowedNow) refused = null;
        gate.complete();
        if (allowedNow) {
          await download;
          expect(await parameters.isInstalled(), isTrue);
        } else {
          await expectLater(
            download,
            throwsA(isA<ZcashSaplingParameterDownloadRefused>()),
          );
          expect(await parameters.isInstalled(), isFalse);
        }
      }
    },
  );

  test('a download the user stops waiting for between the files opens no '
      'other file against the settings', () async {
    late ZcashSaplingParameters parameters;
    final source = _WithdrawAfterSpend(() => parameters.withdrawAgreement());
    parameters = service(
      source,
      refusal: () async => 'External calls are turned off.',
    );

    await expectLater(
      parameters.resolve(overrideSettings: true),
      throwsA(isA<ZcashSaplingParameterDownloadRefused>()),
    );
    expect(source.opened, ['sapling-spend.params']);
  });

  test('a caller that arrives during a download does not reset how far it '
      'is', () async {
    final gate = Completer<void>();
    final parameters = service(
      _Source(gate: gate.future, gatedFile: _manifest.output.fileName),
    );

    // The spend file comes, and the output file waits.
    final first = parameters.resolve();
    while (parameters.progress.value != _spend.length) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    final second = parameters.resolve();
    expect(parameters.progress.value, _spend.length);
    await pumpEventQueue();
    expect(parameters.progress.value, _spend.length);
    gate.complete();
    await Future.wait([first, second]);
  });

  test('a caller that agreed to the download gets one, when the download '
      'it arrived during was refused before it agreed', () async {
    final refusal = Completer<String?>();
    final asked = Completer<void>();
    final source = _Source();
    final parameters = service(
      source,
      refusal: () {
        if (!asked.isCompleted) asked.complete();
        return refusal.future;
      },
    );

    final first = parameters.resolve();
    // The first caller waits for the answer to whether a download is
    // refused when the second one arrives.
    await asked.future;
    final second = parameters.resolve(overrideSettings: true);
    refusal.complete('External calls are turned off.');

    await expectLater(
      first,
      throwsA(isA<ZcashSaplingParameterDownloadRefused>()),
    );
    await second;
    expect(source.opened, hasLength(2));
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

  test('a download that stalls is let go', () async {
    // It sends the first bytes, and then nothing.
    final server = StreamController<List<int>>()..add(_spend.sublist(1));
    await expectLater(
      runZoned(
        service(_Server(server.stream)).resolve,
        // The cache waits half a minute for the next bytes: here, a hundredth.
        zoneSpecification: ZoneSpecification(
          createTimer: (_, parent, zone, duration, run) =>
              parent.createTimer(zone, duration ~/ 100, run),
        ),
      ),
      throwsA(
        isA<zcash.SaplingParameterException>().having(
          (error) => error.failure,
          'failure',
          zcash.SaplingParameterFailure.requestTimedOut,
        ),
      ),
    );
    expect(server.hasListener, isFalse);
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
