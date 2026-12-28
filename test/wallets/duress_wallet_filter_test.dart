import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
import 'package:stackwallet/db/hive/db.dart';
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/address.dart';
import 'package:stackwallet/providers/global/duress_provider.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/isar/providers/all_wallets_info_provider.dart';
import 'package:stackwallet/wallets/isar/providers/favourite_wallets_provider.dart';

import '../support/isar_test_utils.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('duress toggles preserve all cached wallet lists', () async {
    await initializeTestIsar();
    final directory = await Directory.systemTemp.createTemp('duress-wallets-');
    final isar = await Isar.open(
      [WalletInfoSchema],
      directory: directory.path,
      name: 'duress-wallets',
      inspector: false,
    );
    addTearDown(() async {
      await isar.close();
      await directory.delete(recursive: true);
    });
    await MainDB.instance.initMainDB(mock: isar);
    WalletInfo wallet(String id, {bool visible = false, int favourite = -1}) =>
        WalletInfo(
          walletId: id,
          name: id,
          coinName: 'bitcoin',
          mainAddressType: AddressType.p2wpkh,
          favouriteOrderIndex: favourite,
          otherDataJsonString: jsonEncode({
            WalletInfoKeys.duressMarkedVisibleWalletKey: visible,
          }),
        );
    await isar.writeTxn(
      () => isar.walletInfo.putAll([
        wallet('visible', visible: true, favourite: 0),
        wallet('hidden', favourite: 1),
        wallet('not-favourite'),
      ]),
    );
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final subscriptions = [
      container.listen(pAllWalletsInfo, (_, __) {}),
      container.listen(pFavouriteWalletInfos(true), (_, __) {}),
      container.listen(pFavouriteWalletInfos(false), (_, __) {}),
    ];
    addTearDown(() {
      for (final subscription in subscriptions) {
        subscription.close();
      }
    });
    await Future<void>.delayed(Duration.zero);
    final all = container.read(pAllWalletsInfo);
    final favourites = container.read(pFavouriteWalletInfos(true));
    final others = container.read(pFavouriteWalletInfos(false));
    for (var cycle = 0; cycle < 2; cycle++) {
      container.read(pDuress.notifier).state = true;
      expect(container.read(pAllWalletsInfo).map((w) => w.walletId), [
        'visible',
      ]);
      expect(
        container.read(pFavouriteWalletInfos(true)).map((w) => w.walletId),
        ['visible'],
      );
      expect(container.read(pFavouriteWalletInfos(false)), isEmpty);
      expect(all, hasLength(3));
      expect(favourites, hasLength(2));
      expect(others, hasLength(1));
      container.read(pDuress.notifier).state = false;
      expect(container.read(pAllWalletsInfo), hasLength(3));
      expect(
        container.read(pFavouriteWalletInfos(true)).map((w) => w.walletId),
        ['visible', 'hidden'],
      );
      expect(
        container.read(pFavouriteWalletInfos(false)).single.walletId,
        'not-favourite',
      );
    }

    // An unloaded wallet is unavailable even if its record is marked
    // visible in duress mode. The underlying lists must stay intact.
    container.read(pUnavailableWalletIds.notifier).state = {'visible'};
    expect(container.read(pAllWalletsInfo), hasLength(2));
    expect(
      container.read(pFavouriteWalletInfos(true)).single.walletId,
      'hidden',
    );
    container.read(pDuress.notifier).state = true;
    expect(container.read(pAllWalletsInfo), isEmpty);
    expect(container.read(pFavouriteWalletInfos(true)), isEmpty);
    expect(all, hasLength(3));
    expect(favourites, hasLength(2));
  });

  test('wallet lists track queue changes without an Isar write', () async {
    await initializeTestIsar();
    final directory = await Directory.systemTemp.createTemp('queued-wallets-');
    final hive = DB.instance.hive..init(directory.path);
    final queue = await hive.openBox<String>(DB.boxNameWalletsToDeleteOnStart);
    final isar = await Isar.open(
      [WalletInfoSchema],
      directory: directory.path,
      name: 'queued-wallets',
      inspector: false,
    );
    addTearDown(() async {
      await isar.close();
      await hive.close();
      await directory.delete(recursive: true);
    });
    await MainDB.instance.initMainDB(mock: isar);
    await isar.writeTxn(
      () => isar.walletInfo.putAll([
        for (final id in ['pending', 'keep'])
          WalletInfo(
            walletId: id,
            name: id,
            coinName: 'bitcoin',
            mainAddressType: AddressType.p2wpkh,
            favouriteOrderIndex: 0,
          ),
      ]),
    );
    await queue.add('pending');
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final all = container.listen(pAllWalletsInfo, (_, __) {});
    final favourites = container.listen(
      pFavouriteWalletInfos(true),
      (_, __) {},
    );
    expect(all.read().single.walletId, 'keep');
    expect(favourites.read().single.walletId, 'keep');
    await container.pump();

    final key = await queue.add('keep');
    await container.pump();
    expect(all.read(), isEmpty);
    expect(favourites.read(), isEmpty);

    await queue.delete(key);
    await container.pump();
    expect(all.read().single.walletId, 'keep');
    expect(favourites.read().single.walletId, 'keep');
  });
}
