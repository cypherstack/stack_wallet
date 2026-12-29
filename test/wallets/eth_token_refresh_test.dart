import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:mutex/mutex.dart';
import 'package:stackwallet/models/isar/models/ethereum/eth_contract.dart';
import 'package:stackwallet/services/event_bus/events/global/wallet_sync_status_changed_event.dart';
import 'package:stackwallet/services/event_bus/global_event_bus.dart';
import 'package:stackwallet/utilities/default_eth_tokens.dart';
import 'package:stackwallet/utilities/prefs.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/wallet/impl/ethereum_wallet.dart';
import 'package:stackwallet/wallets/wallet/impl/sub_wallets/eth_token_wallet.dart';

class _TestEthParentWallet extends Fake implements EthereumWallet {
  @override
  String get walletId => 'eth-wallet';

  @override
  Ethereum get cryptoCurrency => Ethereum(CryptoCurrencyNetwork.main);

  @override
  final refreshMutex = Mutex();

  final List<Completer<void>> pendingRefreshes = [];
  int refreshes = 0;
  bool emitSyncEvents = true;
  Object? nextError;

  @override
  Future<void> refresh() async {
    refreshes++;
    if (emitSyncEvents) {
      GlobalEventBus.instance.fire(
        WalletSyncStatusChangedEvent(
          WalletSyncStatus.syncing,
          walletId,
          cryptoCurrency,
        ),
      );
    }

    final gate = Completer<void>();
    pendingRefreshes.add(gate);
    try {
      await gate.future;
      final error = nextError;
      if (error != null) {
        nextError = null;
        throw error;
      }
      if (emitSyncEvents) {
        GlobalEventBus.instance.fire(
          WalletSyncStatusChangedEvent(
            WalletSyncStatus.synced,
            walletId,
            cryptoCurrency,
          ),
        );
      }
    } catch (_) {
      if (emitSyncEvents) {
        GlobalEventBus.instance.fire(
          WalletSyncStatusChangedEvent(
            WalletSyncStatus.unableToSync,
            walletId,
            cryptoCurrency,
          ),
        );
      }
      rethrow;
    }
  }
}

class _TestEthTokenWallet extends EthTokenWallet {
  _TestEthTokenWallet(EthereumWallet ethWallet, {EthContract? contract})
    : super(ethWallet, contract ?? DefaultTokens.rsFiro) {
    prefs = Prefs.instance;
  }

  @override
  String get walletId => 'eth-wallet';

  @override
  late final WalletInfo info = WalletInfo.createNew(
    coin: cryptoCurrency,
    name: 'Test wallet',
    walletIdOverride: walletId,
  );

  final transactionStarted = <Completer<void>>[];
  final balanceStarted = <Completer<void>>[];
  final transactionGates = <Completer<void>>[];
  final balanceGates = <Completer<void>>[];
  int transactionUpdates = 0;
  int balanceUpdates = 0;

  Future<void> waitForTransactionStart(int index) {
    while (transactionStarted.length <= index) {
      transactionStarted.add(Completer<void>());
    }
    return transactionStarted[index].future;
  }

  Future<void> waitForBalanceStart(int index) {
    while (balanceStarted.length <= index) {
      balanceStarted.add(Completer<void>());
    }
    return balanceStarted[index].future;
  }

  void completePass(int index) {
    if (index < transactionGates.length &&
        !transactionGates[index].isCompleted) {
      transactionGates[index].complete();
    }
    if (index < balanceGates.length && !balanceGates[index].isCompleted) {
      balanceGates[index].complete();
    }
  }

  @override
  Future<void> checkSaveInitialReceivingAddress() async {}

  @override
  Future<void> updateChainHeight() async {}

  @override
  Future<bool> updateUTXOs() async => false;

  @override
  Future<void> updateTransactions() async {
    final index = transactionUpdates++;
    while (transactionStarted.length <= index) {
      transactionStarted.add(Completer<void>());
    }
    if (!transactionStarted[index].isCompleted) {
      transactionStarted[index].complete();
    }
    while (transactionGates.length <= index) {
      transactionGates.add(Completer<void>());
    }
    await transactionGates[index].future;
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
    while (balanceGates.length <= index) {
      balanceGates.add(Completer<void>());
    }
    await balanceGates[index].future;
  }
}

void main() {
  test(
    'locks mutex and emits token syncing event during parent ETH refresh',
    () async {
      final parent = _TestEthParentWallet();
      final token = _TestEthTokenWallet(parent);
      token.transactionGates.add(Completer<void>());
      token.balanceGates.add(Completer<void>());

      final tokenEvents = <TokenWalletSyncStatusChangedEvent>[];
      final walletEvents = <WalletSyncStatusChangedEvent>[];
      final tokenSub = GlobalEventBus.instance
          .on<TokenWalletSyncStatusChangedEvent>()
          .listen(tokenEvents.add);
      final walletSub = GlobalEventBus.instance
          .on<WalletSyncStatusChangedEvent>()
          .listen(walletEvents.add);
      addTearDown(() async {
        await tokenSub.cancel();
        await walletSub.cancel();
      });

      final future = token.refresh();
      expect(token.refreshMutex.isLocked, isTrue);

      await Future<void>.delayed(Duration.zero);
      expect(parent.refreshes, 1);
      expect(parent.pendingRefreshes, hasLength(1));
      expect(tokenEvents.map((e) => e.newStatus), [WalletSyncStatus.syncing]);
      expect(tokenEvents.single.walletId, token.walletId);
      expect(
        tokenEvents.single.tokenContractAddress,
        token.tokenContractAddress,
      );

      parent.pendingRefreshes.single.complete();
      await Future<void>.delayed(Duration.zero);

      // Parent synced has fired, but token mutex and status stay syncing.
      expect(walletEvents.map((e) => e.newStatus), [
        WalletSyncStatus.syncing,
        WalletSyncStatus.synced,
      ]);
      expect(token.refreshMutex.isLocked, isTrue);
      expect(tokenEvents.map((e) => e.newStatus), [WalletSyncStatus.syncing]);

      await token.waitForTransactionStart(0);
      expect(token.refreshMutex.isLocked, isTrue);
      token.transactionGates[0].complete();

      await token.waitForBalanceStart(0);
      expect(token.refreshMutex.isLocked, isTrue);
      expect(tokenEvents.map((e) => e.newStatus), [WalletSyncStatus.syncing]);

      token.balanceGates[0].complete();
      await future;
      await Future<void>.delayed(Duration.zero);

      expect(token.refreshMutex.isLocked, isFalse);
      expect(tokenEvents.map((e) => e.newStatus), [
        WalletSyncStatus.syncing,
        WalletSyncStatus.synced,
      ]);
      expect(walletEvents, hasLength(2));
    },
  );

  test(
    'concurrent refresh while parent ETH refresh is pending shares active run',
    () async {
      final parent = _TestEthParentWallet();
      final token = _TestEthTokenWallet(parent);
      token.transactionGates.add(Completer<void>());
      token.balanceGates.add(Completer<void>());

      final first = token.refresh();
      await Future<void>.delayed(Duration.zero);
      expect(parent.refreshes, 1);

      final second = token.refresh();
      expect(second, same(first));

      parent.pendingRefreshes.single.complete();
      await token.waitForTransactionStart(0);
      token.completePass(0);
      await Future.wait([first, second]);

      expect(parent.refreshes, 1);
      expect(token.balanceUpdates, 1);
      expect(token.transactionUpdates, 1);
    },
  );

  test('subsequent refresh skips ethWallet.refresh', () async {
    final parent = _TestEthParentWallet()..emitSyncEvents = false;
    final token = _TestEthTokenWallet(parent);
    token.transactionGates.addAll([Completer<void>(), Completer<void>()]);
    token.balanceGates.addAll([Completer<void>(), Completer<void>()]);

    final first = token.refresh();
    await Future<void>.delayed(Duration.zero);
    parent.pendingRefreshes.single.complete();
    await token.waitForTransactionStart(0);
    token.completePass(0);
    await first;

    final tokenEvents = <TokenWalletSyncStatusChangedEvent>[];
    final walletEvents = <WalletSyncStatusChangedEvent>[];
    final tokenSub = GlobalEventBus.instance
        .on<TokenWalletSyncStatusChangedEvent>()
        .listen(tokenEvents.add);
    final walletSub = GlobalEventBus.instance
        .on<WalletSyncStatusChangedEvent>()
        .listen(walletEvents.add);
    addTearDown(() async {
      await tokenSub.cancel();
      await walletSub.cancel();
    });

    final second = token.refresh();
    await token.waitForTransactionStart(1);
    token.completePass(1);
    await second;
    await Future<void>.delayed(Duration.zero);

    expect(parent.refreshes, 1);
    expect(token.balanceUpdates, 2);
    expect(token.transactionUpdates, 2);
    expect(tokenEvents.map((e) => e.newStatus), [
      WalletSyncStatus.syncing,
      WalletSyncStatus.synced,
    ]);
    expect(walletEvents, isEmpty);
  });

  test(
    'parent ETH refresh error emits unableToSync, unlocks, and retries',
    () async {
      final parent = _TestEthParentWallet()
        ..emitSyncEvents = false
        ..nextError = Exception('eth rpc failed');
      final token = _TestEthTokenWallet(parent);

      final tokenEvents = <TokenWalletSyncStatusChangedEvent>[];
      final tokenSub = GlobalEventBus.instance
          .on<TokenWalletSyncStatusChangedEvent>()
          .listen(tokenEvents.add);
      addTearDown(tokenSub.cancel);

      final first = token.refresh();
      await Future<void>.delayed(Duration.zero);
      parent.pendingRefreshes.single.complete();
      await first;
      await Future<void>.delayed(Duration.zero);

      expect(token.refreshMutex.isLocked, isFalse);
      expect(token.balanceUpdates, 0);
      expect(tokenEvents.map((e) => e.newStatus), [
        WalletSyncStatus.syncing,
        WalletSyncStatus.unableToSync,
      ]);

      tokenEvents.clear();
      token.transactionGates.add(Completer<void>());
      token.balanceGates.add(Completer<void>());

      final second = token.refresh();
      await Future<void>.delayed(Duration.zero);
      expect(parent.refreshes, 2);
      parent.pendingRefreshes[1].complete();
      await token.waitForTransactionStart(0);
      token.completePass(0);
      await second;
      await Future<void>.delayed(Duration.zero);

      expect(token.refreshMutex.isLocked, isFalse);
      expect(token.balanceUpdates, 1);
      expect(tokenEvents.map((e) => e.newStatus), [
        WalletSyncStatus.syncing,
        WalletSyncStatus.synced,
      ]);
    },
  );

  test('exit suppresses late synced events from in-flight refresh', () async {
    final parent = _TestEthParentWallet()..emitSyncEvents = false;
    final token = _TestEthTokenWallet(parent);
    token.transactionGates.add(Completer<void>());
    token.balanceGates.add(Completer<void>());

    final tokenEvents = <TokenWalletSyncStatusChangedEvent>[];
    final tokenSub = GlobalEventBus.instance
        .on<TokenWalletSyncStatusChangedEvent>()
        .listen(tokenEvents.add);
    addTearDown(tokenSub.cancel);

    final future = token.refresh();
    await Future<void>.delayed(Duration.zero);
    expect(tokenEvents.map((e) => e.newStatus), [WalletSyncStatus.syncing]);

    await token.exit();
    parent.pendingRefreshes.single.complete();
    token.completePass(0);
    await future;
    await Future<void>.delayed(Duration.zero);

    expect(tokenEvents.map((e) => e.newStatus), [WalletSyncStatus.syncing]);
  });
}
