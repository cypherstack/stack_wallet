import 'dart:async';

import 'package:compat/compat.dart'
    show FailedSyncStatus, SyncedSyncStatus, SyncingSyncStatus;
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
}
