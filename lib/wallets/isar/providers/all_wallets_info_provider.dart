import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:isar_community/isar.dart';

import '../../../app_config.dart';
import '../../../db/hive/db.dart';
import '../../../providers/db/main_db_provider.dart';
import '../../../providers/global/duress_provider.dart';
import '../../../services/wallets.dart';
import '../../crypto_currency/crypto_currency.dart';
import '../models/wallet_info.dart';

// Wallets unloaded by a failed deletion in this session.
final pUnavailableWalletIds = StateProvider<Set<String>>((_) => const {});

// Startup can queue a wallet without changing its Isar record.
final _pDeletionQueueChanges = StreamProvider<Object>((ref) {
  const name = DB.boxNameWalletsToDeleteOnStart;
  final hive = DB.instance.hive;
  if (!hive.isBoxOpen(name)) return const Stream.empty();
  return hive.box<String>(name).watch();
});

List<WalletInfo> visibleWallets(Ref ref, List<WalletInfo> wallets) {
  final duress = ref.watch(pDuress);
  ref.watch(_pDeletionQueueChanges);
  // Mobile reads the list before unlock clears the queue. A later backup
  // restore can reuse a cleared ID, so check the queue on each list update.
  final unavailable = ref
      .watch(pUnavailableWalletIds)
      .union(Wallets.pendingDeletionIds);
  if (!duress && unavailable.isEmpty) return wallets;

  return wallets
      .where(
        (wallet) =>
            (!duress || wallet.isDuressVisible) &&
            !unavailable.contains(wallet.walletId),
      )
      .toList();
}

final pAllWalletsInfo = Provider((ref) {
  final results = ref.watch(_pAllWalletsInfo.select((value) => value.value));
  return visibleWallets(ref, results);
});

final pAllWalletsInfoByCoin = Provider((ref) {
  final infos = ref.watch(pAllWalletsInfo);

  final Map<CryptoCurrency, ({CryptoCurrency coin, List<WalletInfo> wallets})>
  map = {};

  for (final info in infos) {
    if (map[info.coin] == null) {
      map[info.coin] = (coin: info.coin, wallets: []);
    }

    map[info.coin]!.wallets.add(info);
  }

  final List<({CryptoCurrency coin, List<WalletInfo> wallets})> results = [];
  for (final coin in AppConfig.coins) {
    if (map[coin] != null) {
      results.add(map[coin]!);
    }
  }

  return results;
});

final _pAllWalletsInfo = ChangeNotifierProvider((ref) {
  final isar = ref.watch(mainDBProvider).isar;

  return _WalletInfoWatcher(
    isar.walletInfo
        .where()
        .filter()
        .anyOf<String, CryptoCurrency>(
          AppConfig.coins.map((e) => e.identifier),
          (q, element) => q.coinNameMatches(element),
        )
        .findAllSync(),
    isar,
  );
});

class _WalletInfoWatcher extends ChangeNotifier {
  late final StreamSubscription<List<WalletInfo>> _streamSubscription;

  List<WalletInfo> _value;

  List<WalletInfo> get value => _value;

  _WalletInfoWatcher(this._value, Isar isar) {
    _streamSubscription = isar.walletInfo
        .where()
        .filter()
        .anyOf<String, CryptoCurrency>(
          AppConfig.coins.map((e) => e.identifier),
          (q, element) => q.coinNameMatches(element),
        )
        .watch(fireImmediately: true)
        .listen((value) {
          _value = value;
          notifyListeners();
        });
  }

  @override
  void dispose() {
    _streamSubscription.cancel();
    super.dispose();
  }
}
