import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/drift.dart'
    show QueryExecutorUser, QueryExecutor, OpeningDetails;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

// Android can map the library straight from the APK. In that case /proc
// names the APK, and the symbol's file offset identifies the loaded member.
@Native<Pointer<Char> Function()>(
  assetId: 'package:zcash_flutter/src/ffi/zcash_native_assets.dart',
  symbol: 'zcash_ffi_version',
)
external Pointer<Char> _version();

void _checkNativeAsset() {
  final address = Native.addressOf<NativeFunction<Pointer<Char> Function()>>(
    _version,
  ).address;
  for (final line in File('/proc/self/maps').readAsLinesSync()) {
    final fields = line.split(RegExp(r'\s+'));
    final range = fields.first.split('-');
    final start = int.parse(range.first, radix: 16);
    if (address < start || address >= int.parse(range.last, radix: 16)) {
      continue;
    }
    expect(fields[1], contains('x'));
    final file = fields.last;
    expect(file, anyOf(endsWith('/libzcash_ffi.so'), endsWith('/base.apk')));
    final offset = int.parse(fields[2], radix: 16) + address - start;
    // ignore: avoid_print
    print('Zcash native asset $file, version offset $offset');
    return;
  }
  fail('Missing native asset mapping');
}

class _Schema implements QueryExecutorUser {
  @override
  int get schemaVersion => 1;

  @override
  Future<void> beforeOpen(
    QueryExecutor executor,
    OpeningDetails details,
  ) async {}
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const plainFirst = bool.fromEnvironment('PLAIN_FIRST');
  testWidgets(
    'Drift and the encrypted wallet coexist, plain first $plainFirst',
    (tester) async {
      await tester.runAsync(() async {
        final dir = await Directory.systemTemp.createTemp('zcash-sql-');
        addTearDown(() => dir.delete(recursive: true));
        final plain = File('${dir.path}/drift.db');
        final wallet = File('${dir.path}/wallet.db');
        final key = Uint8List.fromList(List.filled(32, 7));
        Future<NativeDatabase> openDrift() async {
          final db = NativeDatabase(plain);
          await db.ensureOpen(_Schema());
          await db.runCustom(
            'CREATE TABLE IF NOT EXISTS test_data(value INTEGER)',
          );
          expect(await db.runSelect('PRAGMA cipher_version', []), isEmpty);
          return db;
        }

        NativeDatabase? drift;
        if (plainFirst) drift = await openDrift();
        final account = zcash.deriveNativeAccountMetadata(
          seedHex: '01' * 32,
          network: zcash.ZcashNetwork.mainnet,
        );
        final request = <String, Object?>{
          'op': 'create',
          'wallet': 'synthetic-test-wallet',
          'network': 'main',
          'fingerprint': account.fingerprint,
          'path': wallet.path,
        };
        final opened = await zcash.accessWalletDatabase(request, key);
        final handle = opened['handle']! as String;
        await zcash.accessWalletDatabase({
          'op': 'initialize',
          'handle': handle,
          'ufvk': account.ufvk,
          'birthday': {'height': 419199, 'hash': '00' * 32},
        });
        await zcash.accessWalletDatabase({
          'op': 'write',
          'handle': handle,
          'kind': 'pending',
          'revision': 0,
          'value': {'marker': 'private-wallet-contents'},
        });
        await zcash.accessWalletDatabase({'op': 'close', 'handle': handle});
        await expectLater(
          zcash.accessWalletDatabase({
            'op': 'read',
            'kind': 'pending',
            'handle': handle,
          }),
          throwsStateError,
        );
        drift ??= await openDrift();
        await drift.runInsert('INSERT INTO test_data(value) VALUES (?)', [123]);
        request['op'] = 'open';
        await expectLater(
          zcash.accessWalletDatabase(request, Uint8List(32)),
          throwsStateError,
        );
        final reopened = await zcash.accessWalletDatabase(request, key);
        expect(reopened['birthday'], 419200);
        final pending = await zcash.accessWalletDatabase({
          'op': 'read',
          'kind': 'pending',
          'handle': reopened['handle'],
        });
        expect(pending['value'], {'marker': 'private-wallet-contents'});
        await zcash.accessWalletDatabase({
          'op': 'close',
          'handle': reopened['handle'],
        });
        expect(
          String.fromCharCodes(await wallet.readAsBytes()),
          isNot(contains('private-wallet-contents')),
        );
        final plainView = sqlite3.open(wallet.path, mode: OpenMode.readOnly);
        try {
          expect(
            () => plainView.select('SELECT * FROM sqlite_master'),
            throwsA(isA<SqliteException>()),
          );
        } finally {
          plainView.close();
        }
        await drift.close();
        final again = await openDrift();
        expect(
          (await again.runSelect(
            'SELECT value FROM test_data',
            [],
          )).single['value'],
          123,
        );
        await again.close();
        if (Platform.isAndroid || Platform.isLinux) _checkNativeAsset();
      });
    },
  );
}
