import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/services/zcash_sapling_parameters.dart';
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

    // In the background nothing happens, and nothing is reported.
    parameters.ensureInBackground();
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
    parameters.ensureInBackground();
    gate.complete();

    expect((await first).spendParamsPath, (await second).spendParamsPath);
    expect(source.opened, hasLength(2));
  });

  test('a background download that fails is not an unhandled error', () async {
    final parameters = service(_Source(spend: const [1]));

    parameters.ensureInBackground();

    await expectLater(parameters.resolve(), throwsA(anything));
  });
}
