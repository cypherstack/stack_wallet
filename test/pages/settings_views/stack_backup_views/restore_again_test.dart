import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
import 'package:mockito/mockito.dart';
import 'package:stackwallet/app_config.dart';
import 'package:stackwallet/db/hive/db.dart';
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/isar/models/isar_models.dart';
import 'package:stackwallet/models/stack_restoring_ui_state.dart';
import 'package:stackwallet/models/wallet_restore_state.dart';
import 'package:stackwallet/pages/settings_views/global_settings_view/stack_backup_views/helpers/restore_create_backup.dart';
import 'package:stackwallet/services/node_service.dart';
import 'package:stackwallet/services/zcash_sapling_parameters.dart';
import 'package:stackwallet/utilities/enums/stack_restoring_status.dart';
import 'package:stackwallet/utilities/flutter_secure_storage_interface.dart';
import 'package:stackwallet/utilities/prefs.dart';
import 'package:stackwallet/utilities/stack_file_system.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:tuple/tuple.dart';

import '../../../support/isar_test_utils.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;

  // The directory can be set once.
  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('stack_swb_again_');
    StackFileSystem.setDesktopOverrideDir(root.path);
    DB.instance.hive.init(root.path);
  });
  tearDownAll(() async {
    await DB.instance.hive.close();
    await root.delete(recursive: true);
  });

  group('a Zcash wallet', () {
    final zcash = Zcash(CryptoCurrencyNetwork.main);
    late Map<String, Object> backup;
    WalletInfo backedUp({required int restoreHeight}) => WalletInfo(
      walletId: 'restored',
      name: 'restored',
      coinName: zcash.identifier,
      mainAddressType: zcash.defaultAddressType,
      restoreHeight: restoreHeight,
    );
    late WalletInfo info;
    late StackRestoringUIState state;
    late _FailingStorage secrets;

    Future<bool> restore() => SWB.restoreWalletForTesting(
      Tuple2(backup, info),
      Prefs.instance,
      _Nodes(),
      secrets,
      state,
    );
    WalletRestoreState card() => state.getWalletRestoreState('restored');
    Future<List<(String, String)>> notes() async => [
      for (final note
          in await MainDB.instance.isar.transactionNotes
              .where()
              .walletIdEqualTo('restored')
              .findAll())
        (note.txid, note.value),
    ];

    setUp(() async {
      await initializeTestIsar();
      AppConfig.coinsOverride = [zcash];
      await MainDB.instance.initMainDB();
      final parameters = ZcashSaplingParameters.instance;
      addTearDown(() async {
        ZcashSaplingParameters.instance = parameters;
        AppConfig.coinsOverride = null;
        // The next test uses the same directory.
        final isar = MainDB.instance.isar;
        await isar.writeTxn(isar.clear);
        await isar.close();
      });
      secrets = _FailingStorage();
      backup = {
        'mnemonic': '${'abandon ' * 23}art',
        'mnemonicPassphrase': '',
        'restoreHeight': 1,
        'notes': {'ab' * 32: 'rent'},
      };
      info = backedUp(restoreHeight: 1);
      state = StackRestoringUIState()
        ..walletStates = {
          'restored': WalletRestoreState(
            walletId: 'restored',
            walletName: 'restored',
            coin: zcash,
            restoringStatus: StackRestoringStatus.waiting,
          ),
        };
    });

    test('that could not be made is restored from the start, with its '
        'notes', () async {
      ZcashSaplingParameters.instance = _Parameters(installed: false);
      secrets.failures = 1;
      expect(await restore(), isFalse);
      expect(card().restoringState, StackRestoringStatus.failed);
      // The card has no wallet to try again with.
      expect(card().wallet, isNull);
      expect(await notes(), isEmpty);

      expect(await restore(), isFalse);
      expect(card().wallet, isNotNull);
      expect(await notes(), [('ab' * 32, 'rent')]);

      // Once more keeps one copy of each note.
      expect(await restore(), isFalse);
      expect(await notes(), [('ab' * 32, 'rent')]);
    });

    test('that could not be opened keeps its notes, and is not deleted when '
        'the restore ends', () async {
      ZcashSaplingParameters.instance = _Parameters(installed: true);
      // Making the wallet only writes, and opening it reads the mnemonic.
      secrets.readable = false;
      expect(await restore(), isFalse);
      expect(secrets.refused, greaterThan(0));
      expect(card().restoringState, StackRestoringStatus.failed);
      expect(card().wallet, isNotNull);
      expect(await notes(), [('ab' * 32, 'rent')]);
      // An unverified wallet is deleted once the restore ends.
      expect(await info.isMnemonicVerified(MainDB.instance.isar), isTrue);
    });

    for (final (what, height, phrase) in [
      ('without a restore height', 0, '${'abandon ' * 23}art'),
      ('with a phrase that is not valid', 1, '${'abandon ' * 23}zoo'),
    ]) {
      test('$what is not made, as no retry can restore it', () async {
        ZcashSaplingParameters.instance = _Parameters(installed: true);
        info = backedUp(restoreHeight: height);
        backup['mnemonic'] = phrase;
        expect(await restore(), isFalse);
        expect(card().restoringState, StackRestoringStatus.failed);
        expect(card().wallet, isNull);
        // The app lists every wallet that has a row.
        expect(await MainDB.instance.isar.walletInfo.count(), 0);
        expect(await secrets.keys, isEmpty);
        // Its card shows the phrase.
        expect(card().mnemonic, phrase);
      });
    }
  });
}

class _Nodes extends Fake implements NodeService {}

class _Parameters extends Fake implements ZcashSaplingParameters {
  _Parameters({required this.installed});
  final bool installed;

  @override
  final progress = ValueNotifier<int?>(null);

  @override
  int get totalBytes => 0;

  @override
  Future<bool> isInstalled() async => installed;
}

/// Secure storage whose writes fail [failures] times, and that is read only
/// while it is [readable].
class _FailingStorage extends FakeSecureStorage {
  int failures = 0;
  bool readable = true;
  int refused = 0;

  @override
  Future<String?> read({
    required String key,
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (!readable) {
      refused++;
      throw StateError('Secure storage is locked');
    }
    return super.read(key: key);
  }

  @override
  Future<void> write({
    required String key,
    required String? value,
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (failures > 0) {
      failures--;
      throw StateError('Secure storage is locked');
    }
    return super.write(key: key, value: value);
  }
}
