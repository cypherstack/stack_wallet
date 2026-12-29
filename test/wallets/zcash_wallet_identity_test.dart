import 'dart:io';

import 'package:bip39/bip39.dart' as bip39;

import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/address.dart';
import 'package:stackwallet/models/node_model.dart';
import 'package:stackwallet/services/node_service.dart';
import 'package:stackwallet/utilities/stack_file_system.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/wallet/impl/zcash_wallet.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_account_session.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

import 'support/xelis_test_fakes.dart';
import 'support/zcash_test_coins.dart';
import '../support/isar_test_utils.dart';

class OfflineNodes extends Fake implements NodeService {
  @override
  NodeModel? getPrimaryNodeFor({required CryptoCurrency currency}) => null;
}

/// A node that never answers. With no primary node the wallet uses its
/// default one, which these tests must not reach.
class UnreachableClient implements ZcashLightwalletdClient {
  @override
  Future<zcash.LightdInfo> getInfo() =>
      Future.error(const SocketException('offline'));

  @override
  Future<int> getTipHeight() => Future.error(const SocketException('offline'));

  @override
  Future<void> close() async {}
}

void _stayOffline(ZcashWallet wallet) => wallet.configureAccountSessionFactory(
  (network) => ZcashAccountSession(
    network: network,
    clientFactory: (_) => UnreachableClient(),
  ),
);

void main() {
  listZcashCoins();
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(initializeTestIsar);
  late Directory root;

  setUpAll(() async {
    if (!(Platform.isWindows || Platform.isLinux || Platform.isMacOS)) {
      throw UnsupportedError('Run this storage scenario on a desktop host.');
    }
    root = await Directory.systemTemp.createTemp('stack_zcash_identity_');
    StackFileSystem.setDesktopOverrideDir(root.path);
  });
  tearDownAll(() => root.delete(recursive: true));

  setUp(() async {
    await MainDB.instance.initMainDB();
    addTearDown(() => MainDB.instance.isar.close());
  });

  test(
    'fixed recovery phrase creates, persists, and reopens one unified address',
    () async {
      const phrase =
          'abandon abandon abandon abandon abandon abandon abandon abandon '
          'abandon abandon abandon about';
      final secrets = MemorySecrets();
      final prefs = SessionPrefs();
      final nodes = OfflineNodes();

      final created = await Wallet.create(
        walletInfo: WalletInfo(
          walletId: 'zcash-identity',
          name: 'Zcash identity fixture',
          mainAddressType: AddressType.zcashUnified,
          coinName: 'zcash',
          restoreHeight: 1,
        ),
        mainDB: MainDB.instance,
        secureStorageInterface: secrets,
        nodeService: nodes,
        prefs: prefs,
        mnemonic: phrase,
        mnemonicPassphrase: '',
      ) as ZcashWallet;
      _stayOffline(created);
      await created.init(isRestore: true);

      final createdAddress = await created.getCurrentReceivingAddress();
      expect(createdAddress, isNotNull);
      expect(createdAddress!.value, startsWith('u1'));
      expect(
        created.cryptoCurrency.validateAddress(createdAddress.value),
        isTrue,
      );
      final persistedReceivers = await MainDB.instance
          .getAddresses(created.walletId)
          .findAll();
      expect(persistedReceivers.map((address) => address.type).toSet(), {
        AddressType.zcashUnified,
        AddressType.zcashSapling,
        AddressType.p2pkh,
      });
      expect(persistedReceivers, hasLength(3));
      expect(created.info.cachedReceivingAddress, createdAddress.value);
      // Opening a wallet that has a birthday needs no node, and an
      // unreachable one is reported without breaking the wallet.
      expect(await created.pingCheck(), isFalse);
      await created.updateNode();
      expect(await created.pingCheck(), isFalse);
      await created.exit();

      final reopened = await Wallet.load(
        walletId: 'zcash-identity',
        mainDB: MainDB.instance,
        secureStorageInterface: secrets,
        nodeService: nodes,
        prefs: prefs,
      ) as ZcashWallet;
      _stayOffline(reopened);
      await reopened.init();

      final reopenedAddress = await reopened.getCurrentReceivingAddress();
      expect(reopenedAddress, isNotNull);
      expect(reopenedAddress!.value, createdAddress.value);
      expect(reopened.info.cachedReceivingAddress, createdAddress.value);
      expect(await reopened.getMnemonic(), phrase);
      await reopened.exit();
    },
  );

  test(
    'missing account metadata cannot relabel a portfolio as primary',
    () async {
      final secrets = MemorySecrets();
      final prefs = SessionPrefs();
      final nodes = OfflineNodes();
      final created = await Wallet.create(
        walletInfo: WalletInfo(
          walletId: 'zcash-secondary',
          name: 'Zcash secondary fixture',
          mainAddressType: AddressType.zcashUnified,
          coinName: 'zcash',
          restoreHeight: 1,
        ),
        mainDB: MainDB.instance,
        secureStorageInterface: secrets,
        nodeService: nodes,
        prefs: prefs,
        mnemonic: bip39.generateMnemonic(strength: 256),
        mnemonicPassphrase: '',
      ) as ZcashWallet;
      await created.init(isRestore: true);
      // Until a database exists this is the original single account.
      expect(created.accountOperations, isEmpty);
      await created.exit();
      await MainDB.instance.updateOrPutAddresses([
        Address(
          walletId: created.walletId,
          value: 'previously-issued-secondary',
          publicKey: const [],
          derivationIndex: 1,
          derivationPath: null,
          type: AddressType.zcashUnified,
          subType: AddressSubType.receiving,
        ),
      ]);
      final loaded = await Wallet.load(
        walletId: created.walletId,
        mainDB: MainDB.instance,
        secureStorageInterface: secrets,
        nodeService: nodes,
        prefs: prefs,
      ) as ZcashWallet;
      await expectLater(loaded.init(), throwsStateError);
      expect(loaded.accountOperations, isNotEmpty);
      expect(loaded.accountSession.source, isNull);
      expect(await loaded.getCurrentReceivingAddress(), isNull);
      await loaded.exit();
    },
  );

  test('reopening refuses a cached unified-address mismatch', () async {
    const phrase =
        'abandon abandon abandon abandon abandon abandon abandon abandon '
        'abandon abandon abandon about';
    final secrets = MemorySecrets();
    final prefs = SessionPrefs();
    final nodes = OfflineNodes();
    final created = await Wallet.create(
      walletInfo: WalletInfo(
        walletId: 'zcash-mismatch',
        name: 'Zcash mismatch fixture',
        mainAddressType: AddressType.zcashUnified,
        coinName: 'zcash',
        restoreHeight: 1,
      ),
      mainDB: MainDB.instance,
      secureStorageInterface: secrets,
      nodeService: nodes,
      prefs: prefs,
      mnemonic: phrase,
      mnemonicPassphrase: '',
    ) as ZcashWallet;
    await created.init(isRestore: true);
    final derivedAddress = created.info.cachedReceivingAddress;
    await created.info.updateReceivingAddress(
      newAddress: '${derivedAddress}corrupt',
      isar: MainDB.instance.isar,
    );
    await created.exit();

    final reopened = await Wallet.load(
      walletId: 'zcash-mismatch',
      mainDB: MainDB.instance,
      secureStorageInterface: secrets,
      nodeService: nodes,
      prefs: prefs,
    ) as ZcashWallet;
    await expectLater(
      reopened.init(),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          contains('does not match the saved wallet'),
        ),
      ),
    );
    await reopened.exit();
  });
}
