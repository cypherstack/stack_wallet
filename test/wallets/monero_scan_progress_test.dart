import 'dart:async';

import 'package:compat/compat.dart'
    show
        ConnectedSyncStatus,
        FailedSyncStatus,
        StartingSyncStatus,
        SyncedSyncStatus,
        SyncingSyncStatus;
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/address.dart';
import 'package:stackwallet/models/node_model.dart';
import 'package:stackwallet/services/event_bus/events/global/blocks_remaining_event.dart';
import 'package:stackwallet/services/event_bus/events/global/wallet_sync_status_changed_event.dart';
import 'package:stackwallet/services/event_bus/global_event_bus.dart';
import 'package:stackwallet/utilities/enums/sync_type_enum.dart';
import 'package:stackwallet/utilities/flutter_secure_storage_interface.dart';
import 'package:stackwallet/utilities/prefs.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/wallet/impl/monero_wallet.dart';
import 'package:stackwallet/wl_gen/interfaces/cs_salvium_interface.dart'
    show WrappedWallet;

class _Prefs extends Fake implements Prefs {
  @override
  bool get useTor => false;

  @override
  SyncingType get syncType => SyncingType.allWalletsOnStartup;
}

class _Wallet extends MoneroWallet {
  _Wallet() : super(CryptoCurrencyNetwork.main) {
    prefs = _Prefs();
    secureStorageInterface = FakeSecureStorage();
  }

  @override
  String get walletId => 'sync-test';

  @override
  late final info = WalletInfo(
    walletId: walletId,
    name: 'XMR',
    mainAddressType: AddressType.cryptonote,
    coinName: cryptoCurrency.identifier,
  );

  @override
  NodeModel getCurrentNode() => NodeModel(
    host: 'https://node.example.com',
    port: 18081,
    name: 'Test Node',
    id: 'test-node',
    useSSL: true,
    enabled: true,
    coinName: cryptoCurrency.identifier,
    isFailover: false,
    isDown: false,
    torEnabled: false,
    clearnetEnabled: true,
    isPrimary: true,
  );

  @override
  Future<void> updateChainHeight() async {}

  // Keep the asynchronous history refresh pending while delivering scan events.
  @override
  Future<void> updateTransactions() =>
      Future<void>.delayed(const Duration(seconds: 1));

  Future<void> applyPolledHeights(
    Future<({int syncHeight, int nodeHeight})> Function() readHeights, {
    Future<bool> Function()? isSynced,
    int? expectedGeneration,
  }) => updateSyncStatusFromPolledHeights(
    currentWallet: wallet!,
    expectedGeneration: expectedGeneration,
    readHeights: readHeights,
    isSynced: isSynced ?? () async => true,
  );

  Future<void> runTestRefresh({
    Future<void> Function()? prepareRefresh,
    required Future<void> Function() refreshData,
    required Future<({int syncHeight, int nodeHeight})> Function(
      WrappedWallet wallet,
    )
    readHeights,
    Future<bool> Function(WrappedWallet wallet)? isSynced,
    bool queueIfBusy = false,
  }) => runRefreshWithSyncStatusPoll(
    prepareRefresh: prepareRefresh ?? () async {},
    refreshData: refreshData,
    readHeights: readHeights,
    isSynced: isSynced ?? (_) async => true,
    queueIfBusy: queueIfBusy,
  );

  void notifyNodeConnected() => onNodeConnected();
}

void main() {
  test('XMR publishes syncing until the scan reaches the current tip', () {
    fakeAsync((clock) {
      final wallet = _Wallet();
      final statuses = <WalletSyncStatus>[];
      final blocks = <int>[];
      final statusSubscription = GlobalEventBus.instance
          .on<WalletSyncStatusChangedEvent>()
          .listen((event) => statuses.add(event.newStatus));
      final blocksSubscription = GlobalEventBus.instance
          .on<BlocksRemainingEvent>()
          .listen((event) => blocks.add(event.blocksRemaining));

      try {
        wallet.onSyncingUpdate(syncHeight: 0, nodeHeight: 0);
        wallet.onSyncingUpdate(syncHeight: 101, nodeHeight: 100);
        expect(wallet.syncStatus, isNull);
        expect(wallet.currentKnownChainHeight, 0);

        wallet.onSyncingUpdate(syncHeight: 1, nodeHeight: 100);
        wallet.onSyncingUpdate(syncHeight: 99, nodeHeight: 100);
        expect(wallet.currentKnownChainHeight, 100);
        expect(wallet.syncStatus!.progress(), .99);
        wallet.onSyncingUpdate(syncHeight: 100, nodeHeight: 100);
        expect(wallet.syncStatus, isA<SyncedSyncStatus>());
        wallet.onSyncingUpdate(syncHeight: 100, nodeHeight: 101);
        expect(wallet.syncStatus, isA<SyncingSyncStatus>());
        clock.flushMicrotasks();

        expect(statuses, [
          WalletSyncStatus.syncing,
          WalletSyncStatus.syncing,
          WalletSyncStatus.synced,
          WalletSyncStatus.syncing,
        ]);
        expect(blocks, [99, 1, 0, 1]);
      } finally {
        statusSubscription.cancel();
        blocksSubscription.cancel();
      }
    });
  });

  test('polled heights require native sync before reporting caught up', () {
    fakeAsync((clock) {
      final wallet = _Wallet()..wallet = const WrappedWallet('test-wallet');

      // Reopened wallet whose saved height is ahead of a catching-up daemon.
      unawaited(
        wallet.applyPolledHeights(
          () async => (syncHeight: 200, nodeHeight: 100),
          isSynced: () async => false,
        ),
      );
      clock.flushMicrotasks();
      expect(wallet.syncStatus, isNull);
      expect(wallet.canEstimateFee, isFalse);
      expect(wallet.currentKnownChainHeight, 0);
      expect(wallet.highestPercentCached, 0);

      // Reopened wallet equal to a catching-up daemon is also not ready.
      unawaited(
        wallet.applyPolledHeights(
          () async => (syncHeight: 100, nodeHeight: 100),
          isSynced: () async => false,
        ),
      );
      clock.flushMicrotasks();
      expect(wallet.syncStatus, isNull);
      expect(wallet.canEstimateFee, isFalse);

      // Invalid daemon height does not query isSynced or change status.
      var isSyncedCalls = 0;
      unawaited(
        wallet.applyPolledHeights(
          () async => (syncHeight: 0, nodeHeight: 0),
          isSynced: () async {
            isSyncedCalls++;
            return true;
          },
        ),
      );
      clock.flushMicrotasks();
      expect(isSyncedCalls, 0);
      expect(wallet.syncStatus, isNull);

      // Behind daemon reports syncing directly without needing isSynced.
      unawaited(
        wallet.applyPolledHeights(
          () async => (syncHeight: 99, nodeHeight: 100),
          isSynced: () async {
            isSyncedCalls++;
            return false;
          },
        ),
      );
      clock.flushMicrotasks();
      expect(isSyncedCalls, 0);
      expect(wallet.syncStatus, isA<SyncingSyncStatus>());
      expect((wallet.syncStatus as SyncingSyncStatus).blocksLeft, 1);
      expect(wallet.canEstimateFee, isFalse);

      // Equal to a catching-up daemon preserves the syncing status.
      unawaited(
        wallet.applyPolledHeights(
          () async => (syncHeight: 100, nodeHeight: 100),
          isSynced: () async => false,
        ),
      );
      clock.flushMicrotasks();
      expect(wallet.syncStatus, isA<SyncingSyncStatus>());
      expect(wallet.canEstimateFee, isFalse);

      // Once the daemon is synced, ahead-of-tip reports caught up.
      unawaited(
        wallet.applyPolledHeights(
          () async => (syncHeight: 200, nodeHeight: 100),
          isSynced: () async => true,
        ),
      );
      clock.flushMicrotasks();
      expect(wallet.syncStatus, isA<SyncedSyncStatus>());
      expect(wallet.syncStatus!.progress(), 1);
      expect(wallet.currentKnownChainHeight, 100);
      expect(wallet.canEstimateFee, isTrue);

      // Reset to syncing, then reach tip with native sync confirmed.
      wallet.onSyncingUpdate(syncHeight: 100, nodeHeight: 101);
      expect(wallet.syncStatus, isA<SyncingSyncStatus>());
      expect(wallet.canEstimateFee, isFalse);

      unawaited(
        wallet.applyPolledHeights(
          () async => (syncHeight: 101, nodeHeight: 101),
          isSynced: () async => true,
        ),
      );
      clock.flushMicrotasks();
      expect(wallet.syncStatus, isA<SyncedSyncStatus>());
      expect(wallet.canEstimateFee, isTrue);
    });
  });

  test('a delayed height read cannot overwrite a newer listener update', () {
    fakeAsync((clock) {
      final wallet = _Wallet()..wallet = const WrappedWallet('test-wallet');

      // Ignored listener readings do not invalidate an in-flight poll.
      final validPoll = Completer<({int syncHeight, int nodeHeight})>();
      unawaited(wallet.applyPolledHeights(() => validPoll.future));
      clock.flushMicrotasks();
      wallet.onSyncingUpdate(syncHeight: 0, nodeHeight: 0);
      wallet.onSyncingUpdate(syncHeight: 101, nodeHeight: 100);
      validPoll.complete((syncHeight: 99, nodeHeight: 100));
      clock.flushMicrotasks();
      expect(wallet.syncStatus, isA<SyncingSyncStatus>());

      // Saturate the repeated-synced suppression so the next listener update
      // does not replace the status object used by the old identity guard.
      for (var i = 0; i < 4; i++) {
        wallet.onSyncingUpdate(syncHeight: 100, nodeHeight: 100);
      }

      final heights = Completer<({int syncHeight, int nodeHeight})>();
      var completed = false;
      unawaited(
        wallet
            .applyPolledHeights(() => heights.future)
            .then((_) => completed = true),
      );
      clock.flushMicrotasks();

      wallet.onSyncingUpdate(syncHeight: 101, nodeHeight: 101);
      heights.complete((syncHeight: 99, nodeHeight: 100));
      clock.flushMicrotasks();

      expect(completed, isTrue);
      expect(wallet.syncStatus, isA<SyncedSyncStatus>());
    });
  });

  test('a failed node switch invalidates pending height reads', () {
    fakeAsync((clock) {
      final wallet = _Wallet()..wallet = const WrappedWallet('test-wallet');
      final statuses = <WalletSyncStatus>[];
      final statusSubscription = GlobalEventBus.instance
          .on<WalletSyncStatusChangedEvent>()
          .listen((event) => statuses.add(event.newStatus));

      try {
        // Case 1: readHeights is pending when updateNode fails.
        final heights = Completer<({int syncHeight, int nodeHeight})>();
        unawaited(wallet.applyPolledHeights(() => heights.future));
        clock.flushMicrotasks();

        unawaited(wallet.updateNode());
        clock.flushMicrotasks();
        expect(wallet.syncStatus, isA<FailedSyncStatus>());
        expect(wallet.canEstimateFee, isFalse);

        heights.complete((syncHeight: 99, nodeHeight: 100));
        clock.flushMicrotasks();
        expect(wallet.syncStatus, isA<FailedSyncStatus>());
        expect(wallet.canEstimateFee, isFalse);
        expect(statuses.last, WalletSyncStatus.unableToSync);

        // Case 2: isSynced is pending when updateNode fails.
        final isSynced = Completer<bool>();
        unawaited(
          wallet.applyPolledHeights(
            () async => (syncHeight: 100, nodeHeight: 100),
            isSynced: () => isSynced.future,
          ),
        );
        clock.flushMicrotasks();

        unawaited(wallet.updateNode());
        clock.flushMicrotasks();
        expect(wallet.syncStatus, isA<FailedSyncStatus>());

        isSynced.complete(true);
        clock.flushMicrotasks();
        expect(wallet.syncStatus, isA<FailedSyncStatus>());
        expect(wallet.canEstimateFee, isFalse);
        expect(statuses.last, WalletSyncStatus.unableToSync);

        // Case 3: stale expectedGeneration skips readHeights altogether.
        var readCalled = false;
        unawaited(
          wallet.applyPolledHeights(() async {
            readCalled = true;
            return (syncHeight: 99, nodeHeight: 100);
          }, expectedGeneration: 0),
        );
        clock.flushMicrotasks();
        expect(readCalled, isFalse);
        expect(wallet.syncStatus, isA<FailedSyncStatus>());
        expect(wallet.canEstimateFee, isFalse);
      } finally {
        statusSubscription.cancel();
      }
    });
  });

  test('exit invalidates pending height reads', () {
    fakeAsync((clock) {
      final wallet = _Wallet()..wallet = const WrappedWallet('test-wallet');
      final heights = Completer<({int syncHeight, int nodeHeight})>();
      unawaited(wallet.applyPolledHeights(() => heights.future));
      clock.flushMicrotasks();

      Object? exitError;
      unawaited(
        wallet.exit().catchError((Object error) {
          exitError = error;
        }),
      );
      clock.flushMicrotasks();
      expect(exitError, isA<TypeError>());

      heights.complete((syncHeight: 99, nodeHeight: 100));
      clock.flushMicrotasks();
      expect(wallet.syncStatus, isNull);
    });
  });

  test(
    'a successful node switch during refreshData polls the new node once',
    () {
      fakeAsync((clock) {
        final wallet = _Wallet()..wallet = const WrappedWallet('test-wallet');
        final statuses = <WalletSyncStatus>[];
        final statusSubscription = GlobalEventBus.instance
            .on<WalletSyncStatusChangedEvent>()
            .listen((event) => statuses.add(event.newStatus));

        try {
          final refreshData = Completer<void>();
          var refreshDataCalls = 0;
          var readHeightsCalls = 0;
          var isSyncedCalls = 0;

          unawaited(
            wallet.runTestRefresh(
              refreshData: () {
                refreshDataCalls++;
                return refreshData.future;
              },
              readHeights: (_) async {
                readHeightsCalls++;
                return (syncHeight: 100, nodeHeight: 100);
              },
              isSynced: (_) async {
                isSyncedCalls++;
                return true;
              },
            ),
          );
          clock.flushMicrotasks();
          expect(wallet.refreshMutex.isLocked, isTrue);
          expect(wallet.syncStatus, isA<StartingSyncStatus>());

          // Simulate a successful node switch while refreshData is in flight.
          wallet.notifyNodeConnected();
          expect(wallet.syncStatus, isA<ConnectedSyncStatus>());
          expect(wallet.canEstimateFee, isFalse);

          // Simulate nodeChangeNotifier's follow-up refreshes while locked.
          unawaited(
            wallet.runTestRefresh(
              refreshData: () async {
                refreshDataCalls++;
              },
              readHeights: (_) async {
                readHeightsCalls++;
                return (syncHeight: 100, nodeHeight: 100);
              },
            ),
          );
          unawaited(
            wallet.runTestRefresh(
              refreshData: () async {
                refreshDataCalls++;
              },
              readHeights: (_) async {
                readHeightsCalls++;
                return (syncHeight: 100, nodeHeight: 100);
              },
            ),
          );
          clock.flushMicrotasks();
          expect(refreshDataCalls, 1);
          expect(readHeightsCalls, 0);

          refreshData.complete();
          clock.flushMicrotasks();

          expect(readHeightsCalls, 1);
          expect(isSyncedCalls, 1);
          expect(wallet.syncStatus, isA<SyncedSyncStatus>());
          expect(wallet.canEstimateFee, isTrue);
          expect(wallet.refreshMutex.isLocked, isFalse);
          expect(statuses.last, WalletSyncStatus.synced);
        } finally {
          statusSubscription.cancel();
        }
      });
    },
  );

  test('a successful node switch during an active height check polls the new '
      'node', () {
    fakeAsync((clock) {
      final wallet = _Wallet()..wallet = const WrappedWallet('test-wallet');
      final oldPoll = Completer<({int syncHeight, int nodeHeight})>();
      var readHeightsCalls = 0;
      var isSyncedCalls = 0;

      unawaited(
        wallet.runTestRefresh(
          refreshData: () async {},
          readHeights: (_) {
            readHeightsCalls++;
            if (readHeightsCalls == 1) {
              return oldPoll.future;
            }
            return Future.value((syncHeight: 100, nodeHeight: 100));
          },
          isSynced: (_) async {
            isSyncedCalls++;
            return true;
          },
        ),
      );
      clock.flushMicrotasks();
      expect(readHeightsCalls, 1);

      wallet.notifyNodeConnected();
      expect(wallet.syncStatus, isA<ConnectedSyncStatus>());

      oldPoll.complete((syncHeight: 99, nodeHeight: 100));
      clock.flushMicrotasks();

      expect(readHeightsCalls, 2);
      expect(isSyncedCalls, 1);
      expect(wallet.syncStatus, isA<SyncedSyncStatus>());
      expect(wallet.canEstimateFee, isTrue);
      expect(wallet.refreshMutex.isLocked, isFalse);
    });
  });

  test('chained node switches during the queued height check', () {
    fakeAsync((clock) {
      final wallet = _Wallet()..wallet = const WrappedWallet('test-wallet');

      // Case 1: second node switch fails while the queued poll is pending.
      final refreshData1 = Completer<void>();
      final queuedRead1 = Completer<({int syncHeight, int nodeHeight})>();
      var readCalls1 = 0;
      unawaited(
        wallet.runTestRefresh(
          refreshData: () => refreshData1.future,
          readHeights: (_) {
            readCalls1++;
            return queuedRead1.future;
          },
        ),
      );
      clock.flushMicrotasks();

      wallet.notifyNodeConnected();
      refreshData1.complete();
      clock.flushMicrotasks();
      expect(readCalls1, 1);

      unawaited(wallet.updateNode());
      clock.flushMicrotasks();
      expect(wallet.syncStatus, isA<FailedSyncStatus>());

      queuedRead1.complete((syncHeight: 100, nodeHeight: 100));
      clock.flushMicrotasks();
      expect(readCalls1, 1);
      expect(wallet.syncStatus, isA<FailedSyncStatus>());
      expect(wallet.canEstimateFee, isFalse);
      expect(wallet.refreshMutex.isLocked, isFalse);

      // Case 2: second node switch succeeds while the queued poll is pending.
      final refreshData2 = Completer<void>();
      final queuedRead2 = Completer<({int syncHeight, int nodeHeight})>();
      var readCalls2 = 0;
      var isSyncedCalls2 = 0;
      unawaited(
        wallet.runTestRefresh(
          refreshData: () => refreshData2.future,
          readHeights: (_) {
            readCalls2++;
            if (readCalls2 == 1) {
              return queuedRead2.future;
            }
            return Future.value((syncHeight: 100, nodeHeight: 100));
          },
          isSynced: (_) async {
            isSyncedCalls2++;
            return true;
          },
        ),
      );
      clock.flushMicrotasks();

      wallet.notifyNodeConnected();
      refreshData2.complete();
      clock.flushMicrotasks();
      expect(readCalls2, 1);

      // Switch succeeds again before the first queued poll completes.
      wallet.notifyNodeConnected();
      queuedRead2.complete((syncHeight: 99, nodeHeight: 100));
      clock.flushMicrotasks();

      expect(readCalls2, 2);
      expect(isSyncedCalls2, 1);
      expect(wallet.syncStatus, isA<SyncedSyncStatus>());
      expect(wallet.canEstimateFee, isTrue);
      expect(wallet.refreshMutex.isLocked, isFalse);
    });
  });

  test('live updates, refresh errors, and idle connects handle queued '
      'polls', () {
    fakeAsync((clock) {
      final wallet = _Wallet()..wallet = const WrappedWallet('test-wallet');

      // Case 1: live listener update from the new node supersedes queued poll.
      final refreshData1 = Completer<void>();
      var readCalls1 = 0;
      unawaited(
        wallet.runTestRefresh(
          refreshData: () => refreshData1.future,
          readHeights: (_) async {
            readCalls1++;
            return (syncHeight: 99, nodeHeight: 100);
          },
        ),
      );
      clock.flushMicrotasks();

      wallet.notifyNodeConnected();
      wallet.onSyncingUpdate(syncHeight: 100, nodeHeight: 100);
      refreshData1.complete();
      clock.flushMicrotasks();

      expect(readCalls1, 0);
      expect(wallet.syncStatus, isA<SyncedSyncStatus>());
      expect(wallet.canEstimateFee, isTrue);

      // Case 2: refreshData error does not skip queued poll and preserves
      // error.
      final refreshData2 = Completer<void>();
      var readCalls2 = 0;
      Object? caughtError2;
      unawaited(
        wallet
            .runTestRefresh(
              refreshData: () => refreshData2.future,
              readHeights: (_) async {
                readCalls2++;
                return (syncHeight: 100, nodeHeight: 100);
              },
            )
            .catchError((Object error) {
              caughtError2 = error;
            }),
      );
      clock.flushMicrotasks();

      wallet.notifyNodeConnected();
      refreshData2.completeError(StateError('refresh failed'));
      clock.flushMicrotasks();

      expect(caughtError2, isA<StateError>());
      expect(readCalls2, 1);
      expect(wallet.syncStatus, isA<SyncedSyncStatus>());
      expect(wallet.refreshMutex.isLocked, isFalse);

      // Case 3: failing queued poll does not mask the original refresh error.
      final refreshData3 = Completer<void>();
      var readCalls3 = 0;
      Object? caughtError3;
      unawaited(
        wallet
            .runTestRefresh(
              refreshData: () => refreshData3.future,
              readHeights: (_) {
                readCalls3++;
                return Future.error(StateError('poll failed'));
              },
            )
            .catchError((Object error) {
              caughtError3 = error;
            }),
      );
      clock.flushMicrotasks();

      wallet.notifyNodeConnected();
      refreshData3.completeError(ArgumentError('original refresh failure'));
      clock.flushMicrotasks();

      expect(caughtError3, isA<ArgumentError>());
      expect(readCalls3, 1);
      expect(wallet.refreshMutex.isLocked, isFalse);

      // Case 4: idle onNodeConnected does not queue a poll on a later refresh.
      wallet.notifyNodeConnected();
      final refreshData4 = Completer<void>();
      var readCalls4 = 0;
      unawaited(
        wallet.runTestRefresh(
          refreshData: () => refreshData4.future,
          readHeights: (_) async {
            readCalls4++;
            return (syncHeight: 100, nodeHeight: 100);
          },
        ),
      );
      clock.flushMicrotasks();

      wallet.onSyncingUpdate(syncHeight: 99, nodeHeight: 100);
      refreshData4.complete();
      clock.flushMicrotasks();

      expect(readCalls4, 0);
      expect(wallet.syncStatus, isA<SyncingSyncStatus>());
    });
  });

  test(
    'reopening after exit during an active refresh restarts sync and polls',
    () {
      fakeAsync((clock) {
        final wallet = _Wallet()..wallet = const WrappedWallet('test-wallet');
        final firstRefresh = Completer<void>();
        var prepareCalls = 0;
        var refreshDataCalls = 0;
        var readHeightsCalls = 0;
        var isSyncedCalls = 0;

        Future<void> prepare() async {
          prepareCalls++;
        }

        Future<void> refreshData() {
          refreshDataCalls++;
          if (refreshDataCalls == 1) {
            return firstRefresh.future;
          }
          return Future.value();
        }

        Future<({int syncHeight, int nodeHeight})> readHeights(
          WrappedWallet _,
        ) async {
          readHeightsCalls++;
          return (syncHeight: 100, nodeHeight: 100);
        }

        Future<bool> isSynced(WrappedWallet _) async {
          isSyncedCalls++;
          return true;
        }

        unawaited(
          wallet.runTestRefresh(
            prepareRefresh: prepare,
            refreshData: refreshData,
            readHeights: readHeights,
            isSynced: isSynced,
          ),
        );
        clock.flushMicrotasks();
        expect(prepareCalls, 1);
        expect(wallet.syncStatus, isA<StartingSyncStatus>());
        expect(wallet.refreshMutex.isLocked, isTrue);

        // User leaves the wallet while the refresh still holds refreshMutex.
        Object? exitError;
        unawaited(
          wallet.exit().catchError((Object error) {
            exitError = error;
          }),
        );
        clock.flushMicrotasks();
        expect(exitError, isA<TypeError>());

        // User reopens the wallet twice while the old refresh is still locked;
        // queued reopen refreshes coalesce into one follow-up refresh.
        unawaited(
          wallet.runTestRefresh(
            prepareRefresh: prepare,
            refreshData: refreshData,
            readHeights: readHeights,
            isSynced: isSynced,
            queueIfBusy: true,
          ),
        );
        unawaited(
          wallet.runTestRefresh(
            prepareRefresh: prepare,
            refreshData: refreshData,
            readHeights: readHeights,
            isSynced: isSynced,
            queueIfBusy: true,
          ),
        );
        clock.flushMicrotasks();
        expect(prepareCalls, 1);

        firstRefresh.complete();
        clock.flushMicrotasks();

        expect(prepareCalls, 2);
        expect(refreshDataCalls, 2);
        expect(readHeightsCalls, 1);
        expect(isSyncedCalls, 1);
        expect(wallet.syncStatus, isA<SyncedSyncStatus>());
        expect(wallet.canEstimateFee, isTrue);
        expect(wallet.refreshMutex.isLocked, isFalse);
      });
    },
  );

  test('queued reopen refresh handles second exit, failed node switch, error, '
      'and default queueIfBusy', () {
    fakeAsync((clock) {
      var wallet = _Wallet()..wallet = const WrappedWallet('test-wallet');

      // Case 1: a second exit() cancels a queued reopen refresh.
      final refresh1 = Completer<void>();
      var prepareCalls1 = 0;
      var refreshDataCalls1 = 0;
      var readHeightsCalls1 = 0;

      Future<void> prepare1() async {
        prepareCalls1++;
      }

      Future<void> refreshData1() {
        refreshDataCalls1++;
        if (refreshDataCalls1 == 1) return refresh1.future;
        return Future.value();
      }

      Future<({int syncHeight, int nodeHeight})> readHeights1(
        WrappedWallet _,
      ) async {
        readHeightsCalls1++;
        return (syncHeight: 100, nodeHeight: 100);
      }

      unawaited(
        wallet.runTestRefresh(
          prepareRefresh: prepare1,
          refreshData: refreshData1,
          readHeights: readHeights1,
        ),
      );
      clock.flushMicrotasks();

      unawaited(wallet.exit().catchError((Object _) {}));
      clock.flushMicrotasks();
      unawaited(
        wallet.runTestRefresh(
          prepareRefresh: prepare1,
          refreshData: refreshData1,
          readHeights: readHeights1,
          queueIfBusy: true,
        ),
      );
      unawaited(wallet.exit().catchError((Object _) {}));
      clock.flushMicrotasks();

      refresh1.complete();
      clock.flushMicrotasks();
      expect(prepareCalls1, 1);
      expect(readHeightsCalls1, 0);
      expect(wallet.refreshMutex.isLocked, isFalse);

      // Case 2: a failed updateNode() cancels a queued reopen refresh and
      // preserves FailedSyncStatus.
      // A closed lifecycle rejects node updates until open(). Start with
      // an active wallet and queue the follow-up poll while refresh is busy.
      wallet = _Wallet()..wallet = const WrappedWallet('test-wallet');
      final refresh2 = Completer<void>();
      var prepareCalls2 = 0;
      var refreshDataCalls2 = 0;
      var readHeightsCalls2 = 0;

      Future<void> prepare2() async {
        prepareCalls2++;
      }

      Future<void> refreshData2() {
        refreshDataCalls2++;
        if (refreshDataCalls2 == 1) return refresh2.future;
        return Future.value();
      }

      Future<({int syncHeight, int nodeHeight})> readHeights2(
        WrappedWallet _,
      ) async {
        readHeightsCalls2++;
        return (syncHeight: 100, nodeHeight: 100);
      }

      unawaited(
        wallet.runTestRefresh(
          prepareRefresh: prepare2,
          refreshData: refreshData2,
          readHeights: readHeights2,
        ),
      );
      clock.flushMicrotasks();

      unawaited(
        wallet.runTestRefresh(
          prepareRefresh: prepare2,
          refreshData: refreshData2,
          readHeights: readHeights2,
          queueIfBusy: true,
        ),
      );
      unawaited(wallet.updateNode());
      clock.flushMicrotasks();
      expect(wallet.syncStatus, isA<FailedSyncStatus>());

      refresh2.complete();
      clock.flushMicrotasks();
      expect(prepareCalls2, 1);
      expect(readHeightsCalls2, 0);
      expect(wallet.syncStatus, isA<FailedSyncStatus>());
      expect(wallet.canEstimateFee, isFalse);

      // Case 3: an error in the active refresh still runs the queued reopen
      // refresh and propagates the original error.
      final refresh3 = Completer<void>();
      var prepareCalls3 = 0;
      var refreshDataCalls3 = 0;
      var readHeightsCalls3 = 0;
      Object? caughtError3;

      Future<void> prepare3() async {
        prepareCalls3++;
      }

      Future<void> refreshData3() {
        refreshDataCalls3++;
        if (refreshDataCalls3 == 1) return refresh3.future;
        return Future.value();
      }

      Future<({int syncHeight, int nodeHeight})> readHeights3(
        WrappedWallet _,
      ) async {
        readHeightsCalls3++;
        return (syncHeight: 100, nodeHeight: 100);
      }

      unawaited(
        wallet
            .runTestRefresh(
              prepareRefresh: prepare3,
              refreshData: refreshData3,
              readHeights: readHeights3,
            )
            .catchError((Object error) {
              caughtError3 = error;
            }),
      );
      clock.flushMicrotasks();

      unawaited(wallet.exit().catchError((Object _) {}));
      clock.flushMicrotasks();
      unawaited(
        wallet.runTestRefresh(
          prepareRefresh: prepare3,
          refreshData: refreshData3,
          readHeights: readHeights3,
          queueIfBusy: true,
        ),
      );
      clock.flushMicrotasks();

      refresh3.completeError(StateError('active refresh failed'));
      clock.flushMicrotasks();

      expect(caughtError3, isA<StateError>());
      expect(prepareCalls3, 2);
      expect(readHeightsCalls3, 1);
      expect(wallet.syncStatus, isA<SyncedSyncStatus>());
      expect(wallet.canEstimateFee, isTrue);

      // Case 4: default queueIfBusy: false does not queue a follow-up refresh.
      final refresh4 = Completer<void>();
      var prepareCalls4 = 0;
      var refreshDataCalls4 = 0;
      var readHeightsCalls4 = 0;

      Future<void> prepare4() async {
        prepareCalls4++;
      }

      Future<void> refreshData4() {
        refreshDataCalls4++;
        if (refreshDataCalls4 == 1) return refresh4.future;
        return Future.value();
      }

      Future<({int syncHeight, int nodeHeight})> readHeights4(
        WrappedWallet _,
      ) async {
        readHeightsCalls4++;
        return (syncHeight: 100, nodeHeight: 100);
      }

      unawaited(
        wallet.runTestRefresh(
          prepareRefresh: prepare4,
          refreshData: refreshData4,
          readHeights: readHeights4,
        ),
      );
      clock.flushMicrotasks();

      unawaited(
        wallet.runTestRefresh(
          prepareRefresh: prepare4,
          refreshData: refreshData4,
          readHeights: readHeights4,
        ),
      );
      clock.flushMicrotasks();

      refresh4.complete();
      clock.flushMicrotasks();

      expect(prepareCalls4, 1);
      expect(readHeightsCalls4, 1);
      expect(wallet.syncStatus, isA<SyncedSyncStatus>());
    });
  });
}
