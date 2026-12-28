import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';

import '../support/isar_test_utils.dart';

void main() {
  test(
    'concurrent cache updates preserve account data and respect deletion',
    () async {
      await initializeTestIsar();
      final dir = await Directory.systemTemp.createTemp('wallet-metadata-');
      addTearDown(() => dir.delete(recursive: true));
      final isar = await Isar.open([WalletInfoSchema], directory: dir.path);
      addTearDown(() => isar.close());
      final info = WalletInfo.createNew(
        coin: Monero(CryptoCurrencyNetwork.stage),
        name: 'Disposable',
      );
      info.id = await isar.writeTxn(() => isar.walletInfo.put(info));
      await Future.wait([
        info.updateOtherData(
          newEntries: const {
            'accounts': ['Primary', 'Savings'],
          },
          isar: isar,
        ),
        info.updateCachedChainHeight(newHeight: 42, isar: isar),
        info.updateName(newName: 'Changed', isar: isar),
        info.updateOtherData(
          newEntries: const {'preference': true},
          isar: isar,
        ),
      ]);
      final saved = (await isar.walletInfo.get(info.id))!;
      expect(saved.otherData['accounts'], ['Primary', 'Savings']);
      expect(saved.otherData['preference'], isTrue);
      expect(saved.name, 'Changed');
      expect(saved.cachedChainHeight, 42);
      await isar.writeTxn(() => isar.walletInfo.delete(info.id));
      await info.updateCachedChainHeight(newHeight: 43, isar: isar);
      expect(await isar.walletInfo.count(), 0);
    },
  );
}
