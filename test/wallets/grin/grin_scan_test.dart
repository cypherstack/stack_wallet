import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/widgets.dart';
import 'package:grin_native/grin_native.dart';
import 'package:isar_community/isar.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/address.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/transaction.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/v2/transaction_v2.dart';
import 'package:stackwallet/models/slatepack_models.dart';
import 'package:stackwallet/services/event_bus/events/global/blocks_remaining_event.dart';
import 'package:stackwallet/services/event_bus/events/global/refresh_percent_changed_event.dart';
import 'package:stackwallet/services/event_bus/events/global/tor_connection_status_changed_event.dart';
import 'package:stackwallet/services/event_bus/events/global/wallet_sync_status_changed_event.dart';
import 'package:stackwallet/utilities/amount/amount.dart';
import 'package:stackwallet/wallets/models/tx_data.dart';
import 'package:stackwallet/wallets/wallet/impl/grin_wallet.dart';
import 'package:stackwallet/wallets/wallet/supporting/grin/grin_errors.dart';
import 'package:stackwallet/wallets/wallet/supporting/grin_wallet_info_extension.dart';

import '../support/grin_fakes.dart';

void main() {
  useGrinCoinConfig();
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dataRoot;
  late Directory isarRoot;
  late Isar isar;
  late GrinHarness h;

  setUpAll(() async => dataRoot = await setUpGrinTests());
  tearDownAll(() => dataRoot.delete(recursive: true));
  setUp(() async {
    isarRoot = await Directory.systemTemp.createTemp('stack_grin_isar_');
    isar = await openTestIsar(isarRoot);
    h = await GrinHarness.create(restoreHeight: 1000);
    h.backend.scanBlocks = true;
  });
  tearDown(() async {
    await h.dispose();
    await isar.close();
    await isarRoot.delete(recursive: true);
  });

  Future<FakeGrinWalletApi> restore() async {
    await h.wallet.init(isRestore: true);
    await h.wallet.recover(isRescan: false);
    await pumpEventQueue();
    return h.backend.api;
  }

  Amount grin(int nano) =>
      Amount(rawValue: BigInt.from(nano), fractionDigits: 9);

  test('restore creates from the mnemonic, then scans from the restore '
      'height', () async {
    final api = await restore();
    final create = h.backend.creates.single;
    expect(create.mnemonic, testMnemonic);
    expect(create.isNewWallet, isFalse);
    expect(api.calls, contains('scan:1000:false'));
    expect(h.wallet.info.grinData!.pendingScanFrom, 1000);
    expect(
      (await h.wallet.getCurrentReceivingAddress())!.type,
      AddressType.mimbleWimble,
    );

    api.finishScan();
    await eventually(() => h.wallet.info.grinData!.pendingScanFrom == null);
  });

  test(
    'nothing that refreshes from the node runs while a scan is pending',
    () async {
      final api = await restore();
      expect(api.scanRunning, isTrue);
      final before = List.of(api.calls);

      await h.wallet.refresh();
      await h.wallet.updateTransactions();
      await h.wallet.updateBalance();
      await expectLater(
        h.wallet.estimateFeeFor(grin(5), BigInt.one),
        throwsA(isA<GrinWalletException>()),
      );
      final txData = TxData(
        recipients: [
          TxRecipient(
            address: 'grin1recipient',
            amount: grin(5),
            isChange: false,
            addressType: AddressType.mimbleWimble,
          ),
        ],
      );
      await expectLater(
        h.wallet.prepareSend(txData: txData),
        throwsA(isA<GrinWalletException>()),
      );
      await expectLater(
        h.wallet.confirmSend(txData: txData),
        throwsA(isA<GrinWalletException>()),
      );
      expect(
        await h.wallet.cancelPendingTransactionAndPost('slate-1'),
        isNotEmpty,
      );

      final after = api.calls.sublist(before.length);
      expect(api.transactionRefreshes, everyElement(isFalse));
      expect(api.balanceRefreshes, everyElement(isFalse));
      for (final call in [
        'estimateFee',
        'initSend',
        'sendHttp',
        'cancelTransaction',
      ]) {
        expect(after, isNot(contains(call)));
      }
      expect(after.where((c) => c.startsWith('scan')), isEmpty);
    },
  );

  test('a cancelled scan resumes from scanned_height + 1', () async {
    final api = await restore();
    await eventually(() => api.scanRunning);
    api.cancelScannedHeight = 20000;
    api.cancelScan();
    await eventually(() => h.wallet.info.grinData!.pendingScanFrom == 20001);

    await h.wallet.refresh();
    await eventually(() => api.calls.contains('scan:20001:false'));
    expect(api.calls.where((c) => c.startsWith('scan')).toList(), [
      'scan:1000:false',
      'scan:20001:false',
    ]);
  });

  GrinScanProgress running({
    int start = 1000,
    required int saved,
    bool scanning = true,
  }) => GrinScanProgress(
    isScanning: scanning,
    cancelRequested: false,
    startHeight: start,
    scannedHeight: saved + 5000,
    savedHeight: saved,
    tipHeight: 50000,
    progressPct: 30,
  );

  test('a running scan saves its resume height after each saved batch, so '
      'a scan the app never ended resumes there', () async {
    final api = await restore();
    api.progress = running(saved: 11000);
    await eventually(() => h.wallet.info.grinData!.pendingScanFrom == 11001);
    expect(api.scanRunning, isTrue);
    // A refresh does not read the node's height while the scan runs.
    await eventually(() => h.wallet.info.cachedChainHeight == 50000);
    expect(h.wallet.info.grinData!.pendingScanFrom, 11001);
    api.progress = running(saved: 21001);
    await eventually(() => h.wallet.info.grinData!.pendingScanFrom == 21002);

    // The close reports no height, as a kill would leave none.
    await h.wallet.exit();
    expect(h.wallet.info.grinData!.pendingScanFrom, 21002);
    final next = h.newWallet();
    addTearDown(next.exit);
    await next.init();
    await next.refresh();
    await eventually(() => h.backend.api.calls.contains('scan:21002:false'));
  });

  test(
    'heights of an earlier scan are not saved as the resume height',
    () async {
      final api = await restore();
      api.progress = running(start: 500, saved: 30000);
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      expect(h.wallet.info.grinData!.pendingScanFrom, 1000);
      api.progress = running(saved: 30000, scanning: false);
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      expect(h.wallet.info.grinData!.pendingScanFrom, 1000);
      api.finishScan();
    },
  );

  test('a finished scan is not reopened by a late resume height', () async {
    final api = await restore();
    api.progress = running(saved: 11000);
    await eventually(() => h.wallet.info.grinData!.pendingScanFrom == 11001);
    api.finishScan();
    await eventually(() => h.wallet.info.grinData!.pendingScanFrom == null);
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    expect(h.wallet.info.grinData!.pendingScanFrom, isNull);
  });

  test('a paused restore continues when the app resumes', () async {
    final binding = TestWidgetsFlutterBinding.ensureInitialized();
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    h.wallet.mobileScanLifecycle = true;
    final api = await restore();
    await eventually(() => api.scanRunning, reason: 'initial restore starts');
    api.cancelScannedHeight = 1500;

    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await eventually(
      () => h.wallet.info.grinData!.pendingScanFrom == 1501,
      reason: 'pause saves progress',
    );
    await pumpEventQueue();
    await h.wallet.refresh();
    await pumpEventQueue();
    expect(api.calls.where((c) => c.startsWith('scan:')), ['scan:1000:false']);

    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await eventually(
      () => api.calls.contains('scan:1501:false'),
      reason: 'resume starts the next scan',
    );
    expect(api.scanRunning, isTrue);
    api.finishScan();
    await eventually(
      () => h.wallet.info.grinData!.pendingScanFrom == null,
      reason: 'the restore ends with the scan',
    );
  });

  test('a node change continues a pending restore', () async {
    await h.wallet.init(isRestore: true);
    h.wallet.shouldAutoSync = true;
    await eventually(() => h.wallet.isConnected);
    await h.wallet.recover(isRescan: false);
    await eventually(() => h.backend.api.scanRunning);
    final api = h.backend.api;
    api.cancelScannedHeight = 1500;
    h.wallet.node = grinNode(host: 'https://other.node');

    await h.wallet.updateNode();
    await eventually(() => api.calls.contains('scan:1501:false'));

    expect(api.calls.where((c) => c.startsWith('scan:')).toList(), [
      'scan:1000:false',
      'scan:1501:false',
    ]);
    expect(h.wallet.info.grinData!.pendingScanFrom, 1501);
  });

  test(
    'a node error keeps the resume height and reports unableToSync',
    () async {
      h.backend.scanBlocks = false;
      final statuses = <WalletSyncStatus>[];
      h.bus.on<WalletSyncStatusChangedEvent>().listen(
        (e) => statuses.add(e.newStatus),
      );
      await h.wallet.init(isRestore: true);
      await h.wallet.recover(isRescan: false);
      await eventually(
        () => h.wallet.info.grinData!.pendingScanFrom == null,
        reason: 'the default fake scan succeeds',
      );

      // Now a rescan whose node call fails.
      h.backend.api.scanError = grinError(9);
      await h.wallet.recover(isRescan: true);
      await eventually(() => statuses.contains(WalletSyncStatus.unableToSync));
      expect(h.wallet.info.grinData!.pendingScanFrom, 1000);
    },
  );

  test('a scan that fails part way resumes after the last batch it '
      'saved', () async {
    h.backend.scanBlocks = false;
    final statuses = <WalletSyncStatus>[];
    h.bus.on<WalletSyncStatusChangedEvent>().listen(
      (e) => statuses.add(e.newStatus),
    );
    await h.wallet.init(isRestore: true);
    await h.wallet.recover(isRescan: false);
    await eventually(() => h.wallet.info.grinData!.pendingScanFrom == null);
    final api = h.backend.api;

    api.scanError = grinError(
      9,
      details: {'scanned_height': 20000, 'tip_height': 50000},
    );
    await h.wallet.recover(isRescan: true);
    await eventually(() => statuses.contains(WalletSyncStatus.unableToSync));
    expect(h.wallet.info.grinData!.pendingScanFrom, 20001);

    // A failure before anything new was saved leaves the height alone.
    statuses.clear();
    api.scanError = grinError(
      9,
      details: {'scanned_height': 20000, 'tip_height': 50000},
    );
    await h.wallet.refresh();
    await eventually(() => statuses.contains(WalletSyncStatus.unableToSync));
    expect(
      api.calls.where((c) => c.startsWith('scan:')).last,
      'scan:20001:false',
    );
    expect(h.wallet.info.grinData!.pendingScanFrom, 20001);

    api.scanError = null;
    await h.wallet.refresh();
    await eventually(() => h.wallet.info.grinData!.pendingScanFrom == null);
  });

  test('a scan cancelled before it started keeps its resume height, '
      'whatever the wallet scanned last', () async {
    h.backend.scanBlocks = false;
    await h.wallet.init(isRestore: true);
    await h.wallet.recover(isRescan: false);
    await eventually(() => h.wallet.info.grinData!.pendingScanFrom == null);
    final api = h.backend.api;

    // A synced wallet's last scanned height is the tip. A rescan whose
    // scan never ran must still start from the restore height next time.
    api.lastScanned = 50000;
    api.scanError = grinError(14);
    await h.wallet.recover(isRescan: true);
    await eventually(
      () => api.calls.where((c) => c.startsWith('scan:')).length == 2,
    );
    await pumpEventQueue();
    expect(h.wallet.info.grinData!.pendingScanFrom, 1000);
    expect(api.calls, isNot(contains('lastScannedHeight')));
  });

  test('a rescan asked for while the scan waits for Tor returns at once and '
      'does not run the scan it replaces', () async {
    final statuses = <WalletSyncStatus>[];
    h.bus.on<WalletSyncStatusChangedEvent>().listen(
      (e) => statuses.add(e.newStatus),
    );
    h.prefs.tor = true;
    h.tor.current = TorConnectionStatus.connecting;
    await h.wallet.init(isRestore: true);
    await h.wallet.recover(isRescan: false);
    await pumpEventQueue();
    final api = h.backend.api;
    expect(api.calls.where((c) => c.startsWith('scan:')), isEmpty);

    // The replaced job stops waiting for Tor, so the rescan dialog closes.
    await h.wallet.recover(isRescan: true).timeout(const Duration(seconds: 5));
    expect(api.calls.where((c) => c.startsWith('scan:')), isEmpty);
    expect(statuses, isNot(contains(WalletSyncStatus.unableToSync)));

    h.tor.current = TorConnectionStatus.connected;
    h.bus.fire(
      TorConnectionStatusChangedEvent(TorConnectionStatus.connected, ''),
    );
    await eventually(() => api.scanRunning);
    expect(api.calls.where((c) => c.startsWith('scan:')).toList(), [
      'scan:1000:false',
    ]);
    api.finishScan();
    await eventually(() => h.wallet.info.grinData!.pendingScanFrom == null);
  });

  test('closing wakes a pending scan that is waiting for Tor', () async {
    final statuses = <WalletSyncStatus>[];
    h.bus.on<WalletSyncStatusChangedEvent>().listen(
      (e) => statuses.add(e.newStatus),
    );
    h.prefs.tor = true;
    h.tor.current = TorConnectionStatus.connecting;
    await h.wallet.init(isRestore: true);
    await h.wallet.recover(isRescan: false);
    await pumpEventQueue();
    final api = h.backend.api;
    expect(api.calls.where((c) => c.startsWith('scan:')), isEmpty);

    await h.wallet.exit().timeout(const Duration(seconds: 1));

    expect(api.calls, containsAllInOrder(['cancelScan', 'close', 'closed']));
    expect(h.wallet.isOpen, isFalse);
    expect(statuses, isNot(contains(WalletSyncStatus.unableToSync)));
  });

  test('progress is reported as percent and blocks remaining', () async {
    final percents = <double>[];
    final remaining = <int>[];
    h.bus.on<RefreshPercentChangedEvent>().listen(
      (e) => percents.add(e.percent),
    );
    h.bus.on<BlocksRemainingEvent>().listen(
      (e) => remaining.add(e.blocksRemaining),
    );
    final api = await restore();
    api.progress = const GrinScanProgress(
      isScanning: true,
      cancelRequested: false,
      startHeight: 1000,
      scannedHeight: 3000,
      savedHeight: 0,
      tipHeight: 5000,
      progressPct: 50,
    );
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    expect(percents, contains(0.5));
    expect(remaining, contains(2000));
    expect(h.wallet.restoreProgress, 0.5);
    api.finishScan();
  });

  test(
    'progress after a resumed scan counts from the restore height',
    () async {
      final percents = <double>[];
      final remaining = <int>[];
      h.bus.on<RefreshPercentChangedEvent>().listen(
        (e) => percents.add(e.percent),
      );
      h.bus.on<BlocksRemainingEvent>().listen(
        (e) => remaining.add(e.blocksRemaining),
      );
      final api = await restore();
      // A run resumed at 3000: the library's own percent starts again at 0.
      api.progress = const GrinScanProgress(
        isScanning: true,
        cancelRequested: false,
        startHeight: 3000,
        scannedHeight: 3000,
        savedHeight: 0,
        tipHeight: 5000,
        progressPct: 0,
      );
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      expect(h.wallet.restoreProgress, 0.5);
      expect(percents, contains(0.5));
      expect(remaining, contains(2000));

      api.finishScan();
      await eventually(() => percents.last == 1);
      expect(remaining.last, 0);
    },
  );

  Future<void> storeSend({int? height, List<int> logIds = const []}) =>
      isar.writeTxn(
        () => isar.transactionV2s.put(
          TransactionV2(
            walletId: h.walletId,
            blockHash: null,
            hash: '',
            txid: 'slate-1',
            timestamp: 0,
            height: height,
            inputs: const [],
            outputs: const [],
            version: 0,
            type: TransactionType.outgoing,
            subType: TransactionSubType.none,
            otherData: jsonEncode({
              TxV2OdKeys.isGrinTransaction: true,
              TxV2OdKeys.slateId: 'slate-1',
              TxV2OdKeys.grinHasPaymentProof: true,
              TxV2OdKeys.grinHasStoredTx: true,
              TxV2OdKeys.grinLogIds: logIds,
            }),
          ),
        ),
      );

  test('calls that would wait for the whole scan are refused', () async {
    final api = await restore();
    final proof = (await api.exportPaymentProof()).toJsonString();
    await storeSend();
    final before = api.calls.length;
    final scanning = throwsA(
      predicate((e) => e.toString().contains('finish scanning')),
    );

    await expectLater(h.wallet.pendingSlatepackFor('slate-1'), scanning);
    await expectLater(h.wallet.exportPaymentProof('slate-1'), scanning);
    await expectLater(h.wallet.verifyPaymentProof(proof), scanning);
    await expectLater(h.wallet.repost('slate-1'), scanning);
    // Finalizing reports a failed result rather than throwing.
    for (final finalize in [
      h.wallet.finalizeSlatepack(
        const SlateInspection(
          state: SlateState.s2,
          slateId: 'slate-1',
          slateJson: 's2',
        ),
      ),
      h.wallet.finalizeInvoice('i2'),
    ]) {
      final result = await finalize;
      expect(result.success, isFalse);
      expect(result.error, contains('finish scanning'));
    }
    // Encrypted: only the wallet could read it.
    h.backend.decodeError = grinError(11);
    await expectLater(
      h.wallet.inspectSlatepack('encrypted'),
      throwsA(predicate((e) => e.toString().contains('wait for the scan'))),
    );
    expect(api.calls.sublist(before), isEmpty);

    // A plain Slatepack is still read without the wallet.
    h.backend.decodeError = null;
    await h.wallet.inspectSlatepack('plain');
    expect(api.calls.sublist(before), isEmpty);
    api.finishScan();
  });

  Future<void> storeUnconfirmed(
    String txid, {
    String? slateId,
    required List<int> logIds,
  }) => isar.writeTxn(
    () => isar.transactionV2s.put(
      TransactionV2(
        walletId: h.walletId,
        blockHash: null,
        hash: '',
        txid: txid,
        timestamp: 0,
        height: null,
        inputs: const [],
        outputs: const [],
        version: 0,
        type: TransactionType.outgoing,
        subType: TransactionSubType.none,
        otherData: jsonEncode({
          TxV2OdKeys.isGrinTransaction: true,
          TxV2OdKeys.slateId: slateId,
          TxV2OdKeys.grinLogIds: logIds,
        }),
      ),
    ),
  );

  test('cancel names the slate, not a log id that a wallet created again '
      'may have given to a different payment', () async {
    final api = await restore();
    api.finishScan();
    await eventually(() => h.wallet.info.grinData?.pendingScanFrom == null);
    final tag = h.wallet.info.grinData!.logEpoch!;
    await storeUnconfirmed('slate-1', slateId: 'slate-1', logIds: [15]);
    await storeUnconfirmed('grin_log_0badc0de_3', logIds: [3]);
    await storeUnconfirmed('grin_log_${tag}_4', logIds: [4]);

    expect(await h.wallet.cancelPendingTransactionAndPost('slate-1'), '');
    expect(
      await h.wallet.cancelPendingTransactionAndPost('grin_log_0badc0de_3'),
      contains('earlier copy of this wallet'),
    );
    expect(
      await h.wallet.cancelPendingTransactionAndPost('grin_log_${tag}_4'),
      '',
    );
    expect(api.cancelled, [
      (txId: null, slateId: 'slate-1'),
      (txId: 4, slateId: null),
    ]);
  });

  test('repost refuses a transaction that has confirmed', () async {
    final api = await restore();
    api.finishScan();
    await eventually(() => h.wallet.info.grinData?.pendingScanFrom == null);
    await storeSend(height: 4000);
    await expectLater(
      h.wallet.repost('slate-1'),
      throwsA(predicate((e) => e.toString().contains('already confirmed'))),
    );
    expect(api.calls, isNot(contains('repost')));
  });

  test('repost names the slate, and only one the native log still holds '
      'finalized and unconfirmed', () async {
    final api = await restore();
    api.finishScan();
    await eventually(() => h.wallet.info.grinData?.pendingScanFrom == null);
    await storeSend(logIds: [15]);
    // A wallet created again gave log id 15 to another payment.
    api.transactions = GrinTxList(
      refreshedFromNode: false,
      transactions: [
        entryOf(
          id: 15,
          slateId: 'slate-2',
          state: GrinSlateState.s3,
          hasStoredTx: true,
        ),
      ],
    );
    await expectLater(
      h.wallet.repost('slate-1'),
      throwsA(predicate((e) => e.toString().contains('no finalized'))),
    );
    expect(api.reposts, isEmpty);

    api.transactions = GrinTxList(
      refreshedFromNode: false,
      transactions: [
        entryOf(
          id: 15,
          slateId: 'slate-1',
          state: GrinSlateState.s3,
          hasStoredTx: true,
        ),
      ],
    );
    await h.wallet.repost('slate-1');
    expect(api.reposts, [(txId: null, slateId: 'slate-1')]);
  });

  test(
    'a restore closed while its wallet is created does not succeed',
    () async {
      final gate = Completer<void>();
      h.backend.createGate = gate.future;
      await h.wallet.init(isRestore: true);
      final restoring = h.wallet.recover(isRescan: false);
      await eventually(() => h.backend.calls.contains('create'));
      final closing = h.wallet.exit();
      gate.complete();
      await expectLater(restoring, throwsA(isA<GrinWalletException>()));
      await closing;
      expect(h.backend.api.calls.where((c) => c.startsWith('scan')), isEmpty);
    },
  );

  test(
    'rescan keeps history and does not delete unconfirmed outputs',
    () async {
      final api = await restore();
      api.finishScan();
      await eventually(() => h.wallet.info.grinData!.pendingScanFrom == null);
      await h.wallet.recover(isRescan: true);
      await pumpEventQueue();
      expect(
        api.calls.where((c) => c.startsWith('scan')).last,
        'scan:1000:false',
      );
      expect(h.backend.calls.where((c) => c == 'delete'), isEmpty);
    },
  );

  test('a restore that starts while the network is blocked scans once a '
      'usable transport is applied, without automatic sync', () async {
    final statuses = <WalletSyncStatus>[];
    h.bus.on<WalletSyncStatusChangedEvent>().listen(
      (e) => statuses.add(e.newStatus),
    );
    h.prefs.tor = true;
    h.tor.current = TorConnectionStatus.disconnected;
    await h.wallet.init(isRestore: true);
    await h.wallet.recover(isRescan: false);
    await eventually(() => statuses.contains(WalletSyncStatus.unableToSync));
    final api = h.backend.api;
    expect(h.wallet.shouldAutoSync, isFalse);
    expect(api.calls.where((c) => c.startsWith('scan:')), isEmpty);
    expect(h.wallet.info.grinData!.pendingScanFrom, 1000);

    h.tor.current = TorConnectionStatus.connected;
    h.bus.fire(
      TorConnectionStatusChangedEvent(TorConnectionStatus.connected, ''),
    );
    await eventually(() => api.scanRunning);
    expect(api.calls.where((c) => c.startsWith('scan:')).toList(), [
      'scan:1000:false',
    ]);
    api.finishScan();
    await eventually(() => h.wallet.info.grinData!.pendingScanFrom == null);
  });

  test('a blocked restore that is closed is not started by a later '
      'transport', () async {
    h.prefs.tor = true;
    h.tor.current = TorConnectionStatus.disconnected;
    await h.wallet.init(isRestore: true);
    await h.wallet.recover(isRescan: false);
    await pumpEventQueue(times: 50);
    final api = h.backend.api;
    await h.wallet.exit();

    h.tor.current = TorConnectionStatus.connected;
    h.bus.fire(
      TorConnectionStatusChangedEvent(TorConnectionStatus.connected, ''),
    );
    await pumpEventQueue(times: 50);
    expect(api.calls.where((c) => c.startsWith('scan:')), isEmpty);
  });

  test('a rescan of a synced wallet announces no progress and an unknown '
      'block count before the library reads the chain tip', () async {
    final api = await restore();
    api.finishScan();
    await eventually(() => h.wallet.highestPercent == 1);
    // The refresh after the scan.
    await pumpEventQueue();
    await eventually(() => !h.wallet.refreshMutex.isLocked);

    final percents = <double>[];
    final remaining = <int>[];
    h.bus.on<RefreshPercentChangedEvent>().listen(
      (e) => percents.add(e.percent),
    );
    h.bus.on<BlocksRemainingEvent>().listen(
      (e) => remaining.add(e.blocksRemaining),
    );
    await h.wallet.recover(isRescan: true);
    await eventually(() => api.scanRunning);
    // The scan has not reported a chain tip yet.
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    expect(percents, [0]);
    expect(remaining, [-1]);
    api.finishScan();
    await eventually(() => h.wallet.info.grinData!.pendingScanFrom == null);
  });

  test('a finished restore does not hold the progress at 100%', () async {
    final api = await restore();
    api.progress = running(saved: 11000);
    await eventually(() => h.wallet.restoreProgress > 0);
    api.finishScan();
    // The job sets the percent once it has stored the end of the scan.
    await eventually(() => h.wallet.highestPercent == 1);
    expect(h.wallet.info.grinData!.pendingScanFrom, isNull);
    expect(h.wallet.restoreProgress, 0);
  });

  test(
    'a restore caches the receiving address the receive screen reads',
    () async {
      await restore();
      expect(h.wallet.info.cachedReceivingAddress, 'grin1ownaddress');
    },
  );

  test('a failed scan is tried again later, without automatic sync, until '
      'it finishes', () async {
    final original = GrinWallet.scanRetryDelay;
    final delays = <int>[];
    GrinWallet.scanRetryDelay = (failures) {
      delays.add(failures);
      return const Duration(milliseconds: 20);
    };
    addTearDown(() => GrinWallet.scanRetryDelay = original);
    h.backend.scanBlocks = false;
    expect(h.wallet.shouldAutoSync, isFalse);
    await h.wallet.init(isRestore: true);
    h.backend.scanError = grinError(9);
    await h.wallet.recover(isRescan: false);
    final api = h.backend.api;
    await eventually(
      () => api.calls.where((c) => c.startsWith('scan:')).length >= 3,
    );
    expect(delays.take(2), [1, 2]);
    expect(h.wallet.info.grinData!.pendingScanFrom, 1000);

    api.scanError = null;
    await eventually(() => h.wallet.info.grinData!.pendingScanFrom == null);
    final scans = api.calls.where((c) => c.startsWith('scan:')).length;
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(api.calls.where((c) => c.startsWith('scan:')).length, scans);
  });

  test('no failed scan is tried again after the wallet closes', () async {
    final original = GrinWallet.scanRetryDelay;
    GrinWallet.scanRetryDelay = (_) => const Duration(milliseconds: 50);
    addTearDown(() => GrinWallet.scanRetryDelay = original);
    h.backend.scanBlocks = false;
    await h.wallet.init(isRestore: true);
    h.backend.scanError = grinError(9);
    await h.wallet.recover(isRescan: false);
    final api = h.backend.api;
    await eventually(() => api.calls.contains('scan:1000:false'));
    await pumpEventQueue();
    await h.wallet.exit();
    final scans = api.calls.where((c) => c.startsWith('scan:')).length;
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(api.calls.where((c) => c.startsWith('scan:')).length, scans);
  });
}
