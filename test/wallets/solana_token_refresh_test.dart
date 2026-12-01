import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/models/isar/models/solana/sol_contract.dart';
import 'package:stackwallet/services/event_bus/events/global/wallet_sync_status_changed_event.dart';
import 'package:stackwallet/services/event_bus/global_event_bus.dart';
import 'package:stackwallet/utilities/prefs.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/wallet/impl/solana_wallet.dart';
import 'package:stackwallet/wallets/wallet/impl/sub_wallets/solana_token_wallet.dart';

class _ParentWallet extends Fake implements SolanaWallet {
  @override
  Solana get cryptoCurrency => Solana(CryptoCurrencyNetwork.main);

  int refreshes = 0;
  Future<void> Function()? onRefresh;

  @override
  Future<void> refresh() async {
    refreshes++;
    if (onRefresh != null) {
      await onRefresh!();
    }
  }
}

class _TokenWallet extends SolanaTokenWallet {
  _TokenWallet(SolanaWallet parentSolanaWallet)
    : super(
        parentSolanaWallet,
        SolContract(
          address: 'EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v',
          name: 'USD Coin',
          symbol: 'USDC',
          decimals: 6,
        ),
      );

  @override
  String get walletId => 'sol-wallet';

  final balanceStarted = <Completer<void>>[];
  final balanceGates = <Completer<void>>[];
  final transactionStarted = <Completer<void>>[];
  final transactionGates = <Completer<void>>[];
  bool throwOnBalance = false;
  bool throwOnTransactions = false;
  int balanceUpdates = 0;
  int transactionUpdates = 0;

  Future<void> waitBalanceStarted(int index) {
    while (balanceStarted.length <= index) {
      balanceStarted.add(Completer<void>());
    }
    return balanceStarted[index].future;
  }

  void completePass(int index) {
    if (index < balanceGates.length && !balanceGates[index].isCompleted) {
      balanceGates[index].complete();
    }
    if (index < transactionGates.length &&
        !transactionGates[index].isCompleted) {
      transactionGates[index].complete();
    }
  }

  @override
  Future<void> updateBalance() async {
    final index = balanceUpdates++;
    while (balanceStarted.length <= index) {
      balanceStarted.add(Completer<void>());
    }
    if (!balanceStarted[index].isCompleted) {
      balanceStarted[index].complete();
    }
    if (throwOnBalance) {
      throw StateError('balance rpc failure');
    }
    while (balanceGates.length <= index) {
      balanceGates.add(Completer<void>());
    }
    await balanceGates[index].future;
  }

  @override
  Future<void> updateTransactions() async {
    final index = transactionUpdates++;
    while (transactionStarted.length <= index) {
      transactionStarted.add(Completer<void>());
    }
    if (!transactionStarted[index].isCompleted) {
      transactionStarted[index].complete();
    }
    if (throwOnTransactions) {
      throw StateError('transaction rpc failure');
    }
    while (transactionGates.length <= index) {
      transactionGates.add(Completer<void>());
    }
    await transactionGates[index].future;
  }
}

void main() {
  test('concurrent Solana token refreshes queue one follow-up pass', () async {
    final parent = _ParentWallet();
    final wallet = _TokenWallet(parent);
    wallet.balanceGates.addAll([Completer<void>(), Completer<void>()]);
    wallet.transactionGates.addAll([Completer<void>(), Completer<void>()]);

    final first = wallet.refresh();
    await wallet.waitBalanceStarted(0);
    final second = wallet.refresh();
    final third = wallet.refresh();

    expect(identical(first, second), isFalse);
    expect(second, same(third));
    expect(wallet.refreshMutex.isLocked, isTrue);
    expect(parent.refreshes, 1);
    expect(wallet.balanceUpdates, 1);

    var secondFinished = false;
    unawaited(second.then((_) => secondFinished = true));

    wallet.completePass(0);
    await first;
    await wallet.waitBalanceStarted(1);

    expect(wallet.transactionUpdates, 1);
    expect(wallet.refreshMutex.isLocked, isTrue);
    expect(secondFinished, isFalse);
    expect(parent.refreshes, 2);
    expect(wallet.balanceUpdates, 2);

    wallet.completePass(1);
    await Future.wait([second, third]);

    expect(wallet.transactionUpdates, 2);
    expect(wallet.refreshMutex.isLocked, isFalse);
  });

  test(
    'Solana token refresh emits token-scoped sync events after token work',
    () async {
      final parent = _ParentWallet();
      final wallet = _TokenWallet(parent);
      wallet.balanceGates.addAll([Completer<void>(), Completer<void>()]);
      wallet.transactionGates.addAll([Completer<void>(), Completer<void>()]);

      parent.onRefresh = () async {
        GlobalEventBus.instance.fire(
          WalletSyncStatusChangedEvent(
            WalletSyncStatus.syncing,
            wallet.walletId,
            parent.cryptoCurrency,
          ),
        );
        GlobalEventBus.instance.fire(
          WalletSyncStatusChangedEvent(
            WalletSyncStatus.synced,
            wallet.walletId,
            parent.cryptoCurrency,
          ),
        );
      };

      final tokenEvents = <TokenWalletSyncStatusChangedEvent>[];
      final parentEvents = <WalletSyncStatusChangedEvent>[];
      final tokenSub = GlobalEventBus.instance
          .on<TokenWalletSyncStatusChangedEvent>()
          .listen(tokenEvents.add);
      final parentSub = GlobalEventBus.instance
          .on<WalletSyncStatusChangedEvent>()
          .listen(parentEvents.add);
      addTearDown(() async {
        await tokenSub.cancel();
        await parentSub.cancel();
      });

      final first = wallet.refresh();
      await wallet.waitBalanceStarted(0);
      await Future<void>.delayed(Duration.zero);

      List<WalletSyncStatus> tokenStatuses() => tokenEvents
          .where(
            (e) =>
                e.walletId == wallet.walletId &&
                e.tokenContractAddress == wallet.tokenMint,
          )
          .map((e) => e.newStatus)
          .toList();

      List<WalletSyncStatus> parentStatuses() => parentEvents
          .where((e) => e.walletId == wallet.walletId)
          .map((e) => e.newStatus)
          .toList();

      expect(parentStatuses(), [
        WalletSyncStatus.syncing,
        WalletSyncStatus.synced,
      ]);
      expect(tokenStatuses(), [WalletSyncStatus.syncing]);

      final second = wallet.refresh();
      wallet.completePass(0);
      await first;
      await wallet.waitBalanceStarted(1);
      await Future<void>.delayed(Duration.zero);

      expect(tokenStatuses(), [WalletSyncStatus.syncing]);

      wallet.completePass(1);
      await second;
      await Future<void>.delayed(Duration.zero);

      expect(tokenStatuses(), [
        WalletSyncStatus.syncing,
        WalletSyncStatus.synced,
      ]);
      expect(parentStatuses(), [
        WalletSyncStatus.syncing,
        WalletSyncStatus.synced,
        WalletSyncStatus.syncing,
        WalletSyncStatus.synced,
      ]);
      expect(wallet.refreshMutex.isLocked, isFalse);
    },
  );

  for (final failOnTransactions in [false, true]) {
    test('Solana token refresh emits unableToSync on '
        '${failOnTransactions ? 'transaction' : 'balance'} error', () async {
      final parent = _ParentWallet();
      final wallet = _TokenWallet(parent);
      if (failOnTransactions) {
        wallet.balanceGates.add(Completer<void>()..complete());
        wallet.throwOnTransactions = true;
      } else {
        wallet.throwOnBalance = true;
      }

      final statuses = <WalletSyncStatus>[];
      final parentEvents = <WalletSyncStatusChangedEvent>[];
      final sub = GlobalEventBus.instance
          .on<TokenWalletSyncStatusChangedEvent>()
          .where(
            (e) =>
                e.walletId == wallet.walletId &&
                e.tokenContractAddress == wallet.tokenMint,
          )
          .listen((e) => statuses.add(e.newStatus));
      final parentSub = GlobalEventBus.instance
          .on<WalletSyncStatusChangedEvent>()
          .where((e) => e.walletId == wallet.walletId)
          .listen(parentEvents.add);
      addTearDown(() async {
        await sub.cancel();
        await parentSub.cancel();
      });

      await wallet.refresh();
      await Future<void>.delayed(Duration.zero);

      expect(wallet.refreshMutex.isLocked, isFalse);
      expect(statuses, [
        WalletSyncStatus.syncing,
        WalletSyncStatus.unableToSync,
      ]);
      expect(parentEvents, isEmpty);
    });
  }

  test('external mutex lock skips refresh without emitting events', () async {
    final parent = _ParentWallet();
    final wallet = _TokenWallet(parent);

    final tokenEvents = <TokenWalletSyncStatusChangedEvent>[];
    final parentEvents = <WalletSyncStatusChangedEvent>[];
    final tokenSub = GlobalEventBus.instance
        .on<TokenWalletSyncStatusChangedEvent>()
        .listen(tokenEvents.add);
    final parentSub = GlobalEventBus.instance
        .on<WalletSyncStatusChangedEvent>()
        .listen(parentEvents.add);
    addTearDown(() async {
      await tokenSub.cancel();
      await parentSub.cancel();
    });

    await wallet.refreshMutex.acquire();
    addTearDown(() {
      if (wallet.refreshMutex.isLocked) {
        wallet.refreshMutex.release();
      }
    });

    await wallet.refresh();
    await Future<void>.delayed(Duration.zero);

    expect(parent.refreshes, 0);
    expect(wallet.balanceUpdates, 0);
    expect(tokenEvents, isEmpty);
    expect(parentEvents, isEmpty);
  });

  test('exit suppresses late synced events from in-flight refresh', () async {
    final parent = _ParentWallet();
    final wallet = _TokenWallet(parent)..prefs = Prefs.instance;
    wallet.balanceGates.add(Completer<void>());
    wallet.transactionGates.add(Completer<void>());

    final tokenEventsAfterExit = <TokenWalletSyncStatusChangedEvent>[];
    final parentEventsAfterExit = <WalletSyncStatusChangedEvent>[];
    final active = wallet.refresh();
    await wallet.waitBalanceStarted(0);
    await Future<void>.delayed(Duration.zero);

    await wallet.exit();

    final tokenSub = GlobalEventBus.instance
        .on<TokenWalletSyncStatusChangedEvent>()
        .where((e) => e.walletId == wallet.walletId)
        .listen(tokenEventsAfterExit.add);
    final parentSub = GlobalEventBus.instance
        .on<WalletSyncStatusChangedEvent>()
        .where((e) => e.walletId == wallet.walletId)
        .listen(parentEventsAfterExit.add);
    addTearDown(() async {
      await tokenSub.cancel();
      await parentSub.cancel();
    });

    wallet.completePass(0);
    await active;
    await Future<void>.delayed(Duration.zero);

    expect(wallet.refreshMutex.isLocked, isFalse);
    expect(tokenEventsAfterExit, isEmpty);
    expect(parentEventsAfterExit, isEmpty);
  });
}
