import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/input.dart';
import 'package:stackwallet/pages/settings_views/global_settings_view/stack_backup_views/helpers/restore_create_backup.dart';
import 'package:stackwallet/services/event_bus/events/global/updated_in_background_event.dart';
import 'package:stackwallet/services/event_bus/global_event_bus.dart';
import 'package:stackwallet/utilities/amount/amount.dart';
import 'package:stackwallet/utilities/enums/fee_rate_type_enum.dart';
import 'package:stackwallet/wallets/models/account_activity.dart';
import 'package:stackwallet/wallets/models/account_address_reuse.dart';
import 'package:stackwallet/wallets/models/tx_data.dart';
import 'package:stackwallet/wallets/wallet/wallet_mixin_interfaces/accounts_interface.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/address.dart';
import "package:stackwallet/models/isar/models/blockchain_data/transaction.dart"
    show TransactionSchema;
import 'package:stackwallet/models/isar/models/blockchain_data/utxo.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/v2/transaction_v2.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/wallet/impl/monero_wallet.dart';
import 'package:stackwallet/wl_gen/interfaces/cs_monero_interface.dart';

import '../support/isar_test_utils.dart';
import 'support/monero_swb_harness.dart';

class _StageWallet extends MoneroWallet {
  _StageWallet() : super(CryptoCurrencyNetwork.stage);

  @override
  String get walletId => 'disposable-stage';
}

void main() {
  final phase = Platform.environment['STACK_STAGE_ACTION'] ?? 'check';
  if (phase == 'backup') TestWidgetsFlutterBinding.ensureInitialized();
  test(
    phase == 'backup'
        ? 'restore a funded stagenet SWB under a new wallet ID'
        : 'discover a funded secondary account on stagenet',
    () async {
      final fixture = jsonDecode(
        await File(Platform.environment['STACK_STAGE_FIXTURE']!).readAsString(),
      ) as Map<String, dynamic>;
      if (phase == 'backup') {
        await _fundedBackup(fixture);
        return;
      }
      final dir = await Directory.systemTemp.createTemp('stack-stagenet-');
      addTearDown(() => dir.delete(recursive: true));
      await initializeTestIsar();
      final isar = await Isar.open([
        WalletInfoSchema,
        AddressSchema,
        TransactionSchema,
        UTXOSchema,
        TransactionV2Schema,
      ], directory: dir.path);
      addTearDown(() => isar.close());
      await MainDB.instance.initMainDB(mock: isar);
      final w = _StageWallet()..mainDB = MainDB.instance;
      final height = fixture['height'] as int;
      final isView = phase == 'view';
      await isar.writeTxn(() async {
        await isar.walletInfo.put(
          WalletInfo.createNew(
            coin: w.cryptoCurrency,
            name: 'disposable',
            walletIdOverride: w.walletId,
            restoreHeight: height,
            otherDataJsonString: isView
                ? jsonEncode({WalletInfoKeys.isViewOnlyKey: true})
                : null,
          ),
        );
      });
      final addresses = (fixture['addresses'] as List<dynamic>)
          .cast<List<dynamic>>();
      final path = p.join(dir.path, 'restored');
      const password = 'ephemeral';

      var native = phase == 'view'
          ? await w.getRestoredFromViewKeyWallet(
              path: path,
              password: password,
              address: addresses[0][0] as String,
              privateViewKey: fixture['viewKey'] as String,
              height: height,
            )
          : await w.getRestoredWallet(
              path: p.join(dir.path, 'restored'),
              password: 'ephemeral',
              mnemonic: fixture['mnemonic'] as String,
              seedOffset: '',
              height: height,
            );
      w.wallet = native;
      addTearDown(() async {
        if (w.wallet != null) {
          w.wallet = null;
          await csMonero.close(native);
        }
      });

      expect((await csMonero.getAddress(native)) == addresses[0][0], isTrue);
      await csMonero.connect(
        native,
        daemonAddress: '127.0.0.1:39881',
        trusted: false,
      );
      await csMonero.startSyncing(native);
      Future<void> waitForScan() async {
        for (var attempt = 0; attempt < 240; attempt++) {
          final heights = await csMonero.getSyncHeights(native);
          if (await csMonero.isSynced(native) && heights.syncHeight > height)
            return;
          await Future<void>.delayed(const Duration(seconds: 2));
        }
        fail('Timed out waiting for a synchronized disposable wallet');
      }

      await waitForScan();
      if (phase == 'rescan') {
        await w.refreshAccounts();
        await w.recoverAccount(account: 2, address: 4);
        await Future<void>.delayed(const Duration(seconds: 2));
        await waitForScan();
      }
      final events = <UpdatedInBackgroundEvent>[];
      final subscription = GlobalEventBus.instance
          .on<UpdatedInBackgroundEvent>()
          .listen(events.add);
      addTearDown(subscription.cancel);
      await Future.wait([w.updateTransactions(), w.updateBalance()]);
      if (phase == 'check') {
        // A primary-account opt-in cannot suppress rotation on a sibling.
        // Likewise a secondary opt-in cannot rotate while the owner opts out.
        final before = (await csMonero.getAccounts(native))[1].addressCount;
        await w.info.updateOtherData(
          newEntries: {accountReuseKey('0'): true, accountReuseKey('1'): true},
          isar: isar,
        );
        await w.checkReceivingAddressForTransactions();
        expect((await csMonero.getAccounts(native))[1].addressCount, before);
        await w.info.updateOtherData(
          newEntries: {accountReuseKey('1'): false},
          isar: isar,
        );
      }
      await w.checkReceivingAddressForTransactions();
      await Future<void>.delayed(Duration.zero);
      expect(
        events.any(
          (e) => e.walletId == w.walletId && e.accountIds.contains('1'),
        ),
        isTrue,
      );
      final history = await isar.transactionV2s.where().findAll();
      final session = w.accountSession;
      final first = WalletAccountRef(w.walletId, '0');
      final second = WalletAccountRef(w.walletId, '1');
      final third = WalletAccountRef(w.walletId, '2');
      final balances = (fixture['balances'] as List<dynamic>)
          .cast<String>()
          .map(BigInt.parse)
          .toList();
      expect(history, isNotEmpty);
      expect(history.map((t) => t.txid).toSet().length, history.length);
      expect(session.lookup(first).balance.total.raw, BigInt.zero);
      expect(session.selected, isNull);
      expect(await w.getCurrentReceivingAddress(), isNull);
      expect(history.any((tx) => tx.forAccount(second) != null), isTrue);
      if (isView) {
        expect(w.accountOperations.contains(AccountOperation.spend), isFalse);
        expect(session.lookup(second).balance.spendable.raw, BigInt.zero);
        expect(
          session.lookup(second).balance.total.raw,
          greaterThan(BigInt.zero),
        );
        return;
      }
      // This fixture starts empty. Every atomic unit, including the real
      // network fee, must reconcile from the canonical transaction rows.
      for (var i = 0; i < balances.length; i++) {
        final ref = WalletAccountRef(w.walletId, '$i');
        final net = history.fold(
          BigInt.zero,
          (sum, t) => sum + (t.activityFor(ref)?.net ?? BigInt.zero),
        );
        expect(net, balances[i], reason: 'account $i history');
      }
      for (final tx in history) {
        final from = tx.activityFor(second);
        final to = tx.activityFor(third);
        if (from != null && to != null && from.debit > BigInt.zero) {
          expect(to.fee, BigInt.zero);
          expect(from.fee, greaterThan(BigInt.zero));
          expect(from.fee, tx.getFee(fractionDigits: 12).raw);
          // ignore: avoid_print
          print(
            'STAGE debit=${from.debit} credit=${to.credit} fee=${from.fee} net=${from.net + to.net}',
          );
        }
      }
      final total = w.info.cachedBalance.total.raw;
      final sum = balances.fold(BigInt.zero, (a, b) => a + b);
      // ignore: avoid_print
      print('STAGE rows=${history.length} total=$total expected=$sum');
      expect(total, sum);
      for (var i = 0; i < balances.length; i++) {
        if (i >= session.accounts.length) {
          expect(balances[i], BigInt.zero);
        } else {
          expect(session.accounts[i].balance.total.raw, balances[i]);
          expect(
            session.accounts[i].balance.spendable.raw,
            BigInt.parse((fixture['available'] as List<dynamic>)[i] as String),
          );
        }
      }
      if (session.accounts.length < 3) {
        expect(await w.createAccount('Reserve'), third);
      }
      session.select(second);
      final previous = await w.getCurrentReceivingAddress();
      final primary = session.lookup(first).receivingAddress;
      expect(previous!.value == primary, isFalse);
      final received = (await csMonero.getAllTxs(native))
          .where((tx) => !tx.isSpend && !tx.isFailed && tx.accountIndex == 1)
          .expand((tx) => tx.addressIndexes);
      expect(received, isNotEmpty);
      expect(received.every((i) => i < previous.derivationIndex), isTrue);
      await w.generateNewReceivingAddress();
      expect(
        (await w.getCurrentReceivingAddress())!.derivationIndex,
        previous.derivationIndex + 1,
      );
      expect(session.lookup(first).receivingAddress == primary, isTrue);
      final destination = addresses[2][0] as String;
      expect(
        (await w.addressFor(index: 0, account: 2)).value == destination,
        isTrue,
      );
      TxRecipient recipient(String address, BigInt raw) => TxRecipient(
        address: address,
        amount: Amount(rawValue: raw, fractionDigits: 12),
        isChange: false,
        addressType: AddressType.cryptonote,
      );
      TxData payment(List<TxRecipient> to, {Set<BaseInput>? inputs}) => TxData(
        accountSource: session.source,
        recipients: to,
        feeRateType: FeeRateType.average,
        utxos: inputs,
      );
      final transfer = [recipient(destination, BigInt.from(30000000000))];
      final records = await isar.utxos.where().findAll();
      final own = records.where((u) => u.accountRef == second).toList();
      final other = records.where((u) => u.accountRef == third).toList();
      session.select(null);
      await expectLater(
        w.prepareSend(txData: payment(transfer)),
        throwsStateError,
      );
      session.select(first);
      await expectLater(
        w.prepareSend(txData: payment(transfer)),
        throwsStateError,
      );
      session.select(second);
      if (own.isNotEmpty && other.isNotEmpty) {
        await expectLater(
          w.prepareSend(
            txData: payment(
              transfer,
              inputs: {StandardInput(own.first), StandardInput(other.first)},
            ),
          ),
          throwsStateError,
        );
      }
      if (phase == 'check' || phase == 'rescan') {
        final before = history.length;
        await Future.wait([w.updateTransactions(), w.updateTransactions()]);
        expect(await isar.transactionV2s.count(), before);
        await expectLater(w.extendAccountScan(260, 0), throwsRangeError);
        await expectLater(w.extendAccountScan(1, 9000), throwsRangeError);
        final saved = session.lookup(second).receivingAddress;
        final coin = own.where((u) => !u.isBlocked).firstOrNull;
        if (coin != null) {
          await w.setOutputsFrozen([coin], frozen: true);
          final balance = session.lookup(second).balance;
          expect(balance.blockedTotal.raw, BigInt.from(coin.value));
          expect(balance.total.raw, balances[1]);
          expect(session.lookup(third).balance.total.raw, balances[2]);
          expect(session.lookup(third).balance.blockedTotal.raw, BigInt.zero);
          expect(w.info.cachedBalance.total.raw, sum);
        }
        await w.renameAccount(second, 'Operations');
        final unused = await w.createAccount('Never funded');
        await w.hideAccount(unused, true);
        w.wallet = null;
        await csMonero.close(native, save: true);
        native = await w.loadWallet(path: path, password: password);
        w.wallet = native;
        await w.refreshAccounts();
        expect(session.lookup(second).label, 'Operations');
        expect(session.lookup(second).receivingAddress == saved, isTrue);
        expect(session.lookup(unused).label, 'Never funded');
        expect(session.lookup(unused).hidden, isTrue);
        if (coin != null) {
          final frozen = (await isar.utxos.where().findAll()).singleWhere(
            (u) => u.keyImage == coin.keyImage,
          );
          expect(frozen.isBlocked, isTrue);
          final outputs = await csMonero.getOutputs(native, refresh: true);
          expect(
            outputs.any((o) => o.keyImage == coin.keyImage && o.isFrozen),
            isTrue,
          );
          expect(
            session.lookup(second).balance.blockedTotal.raw,
            BigInt.from(coin.value),
          );
          session.select(third);
          await expectLater(
            w.setOutputsFrozen([frozen], frozen: false),
            throwsStateError,
          );
          session.select(second);
          await w.setOutputsFrozen([frozen], frozen: false);
          expect(session.lookup(second).balance.blockedTotal.raw, BigInt.zero);
        }
        expect(w.info.cachedBalance.total.raw, sum);
        return;
      }
      // Only opt in to a single, named transfer from this disposable seed.
      // Check the expected wallet and amounts again before committing.
      if (Platform.environment['STACK_STAGE_BROADCAST'] !=
          'disposable-stagenet') {
        fail('Explicit disposable stagenet broadcast opt-in required');
      }
      final back = fixture['returnAddress'] as String;
      expect(w.cryptoCurrency.validateAddress(back), isTrue);
      // Freeze a different output for this disposable restore. Check that
      // coin control neither thaws it nor silently includes another account.
      String? frozen;
      Future<void> expectFrozen() async {
        final key = frozen;
        if (key == null) return;
        final outputs = await csMonero.getOutputs(native, refresh: true);
        expect(outputs.any((o) => o.keyImage == key && o.isFrozen), isTrue);
      }

      final TxData draft;
      if (phase == 'transfer') {
        expect(balances[2], BigInt.zero);
        final unlocked = await csMonero.getOutputs(native, refresh: true);
        final input = unlocked.firstWhere(
          (o) => o.accountIndex == 1 && o.isUnlocked && !o.isFrozen,
        );
        frozen = unlocked
            .where(
              (o) =>
                  o.accountIndex == 1 &&
                  o.keyImage != input.keyImage &&
                  !o.isFrozen,
            )
            .firstOrNull
            ?.keyImage;
        if (frozen != null) await csMonero.freezeOutput(native, frozen);
        final selected = own.singleWhere((u) => u.keyImage == input.keyImage);
        final preview = await w.prepareSend(
          txData: payment(transfer, inputs: {StandardInput(selected)}),
        );
        session.select(first);
        session.select(second);
        await expectLater(w.confirmSend(txData: preview), throwsStateError);
        await expectFrozen();
        draft = payment(transfer, inputs: {StandardInput(selected)});
      } else if (phase == 'mixed') {
        expect(balances[2], greaterThan(BigInt.zero));
        frozen = other.first.keyImage!;
        await csMonero.freezeOutput(native, frozen);
        draft = payment([
          recipient(addresses[2][1] as String, BigInt.from(5000000000)),
          recipient(addresses[2][2] as String, BigInt.from(6000000000)),
          recipient(fixture['external'] as String, BigInt.from(10000000000)),
        ]);
      } else if (phase == 'return1' || phase == 'return2') {
        final index = phase == 'return1' ? 1 : 2;
        session.select(index == 1 ? second : third);
        final available = await w.availableBalance;
        expect(available.raw, balances[index]);
        expect(available.raw, greaterThan(BigInt.zero));
        draft = payment([recipient(back, available.raw)]);
      } else {
        throw StateError('Unknown stage test action');
      }
      final preview = await w.prepareSend(txData: draft);
      final fee = preview.fee!.raw;
      expect(fee, greaterThan(BigInt.zero));
      expect(fee, lessThan(BigInt.from(1000000000)));
      await expectFrozen();
      await w.confirmSend(txData: preview);
      await expectLater(w.confirmSend(txData: preview), throwsStateError);
      await expectFrozen();
      if (frozen != null) await csMonero.thawOutput(native, frozen);
      // ignore: avoid_print
      print('STAGE sent=$phase amount=${preview.amount!.raw} fee=$fee');
    },
    skip: !const bool.fromEnvironment('TEST_MONERO_ACCOUNTS_LIVE'),
    timeout: const Timeout(Duration(minutes: 10)),
  );
}

/// Opt-in, read-only stagenet check. Both wallets scan the same chain tip.
/// The balance and history are deliberately absent from the backup.
Future<void> _fundedBackup(Map<String, dynamic> fixture) async {
  if (Platform.environment.containsKey('STACK_STAGE_BROADCAST')) {
    fail('Run the backup check without broadcast permission');
  }
  const port = 39881;
  final app = await setUpMoneroBackup(daemonPort: port);
  final height = fixture['height'] as int;
  final addresses = (fixture['addresses'] as List<dynamic>)
      .cast<List<dynamic>>();
  final coin = Monero(CryptoCurrencyNetwork.stage);
  final isar = app.db.isar;

  Future<MoneroWallet> restore(Map<String, dynamic> data) async {
    final state = app.state();
    final ok = await SWB.restoreStackWalletJSON(
      await app.roundTrip(data),
      state,
      app.secure,
      app.shop,
    );
    expect(ok == true && state.succeeded, isTrue, reason: 'SWB import');
    final wallet = state.wallets.single as MoneroWallet;
    expect(wallet.info.coin == coin, isTrue);
    expect(wallet.info.restoreHeight == height, isTrue);
    expect(wallet.accountSession.source, isNull);
    final native = wallet.wallet!;
    expect(
      (await csMonero.getAddress(native)) == addresses.first.first,
      isTrue,
    );
    await csMonero.connect(
      native,
      daemonAddress: '127.0.0.1:$port',
      trusted: false,
    );
    await csMonero.startSyncing(native);
    addTearDown(() => csMonero.stopSyncing(native));
    return wallet;
  }

  Future<int?> tip(MoneroWallet wallet) async {
    final native = wallet.wallet!;
    final h = await csMonero.getSyncHeights(native);
    if (h.nodeHeight <= height ||
        h.syncHeight != h.nodeHeight ||
        !await csMonero.isSynced(native)) {
      return null;
    }
    return h.syncHeight;
  }

  Future<List<TransactionV2>> history(MoneroWallet wallet) =>
      isar.transactionV2s.where().walletIdEqualTo(wallet.walletId).findAll();

  // wallet2 can briefly report synchronized during a rescan. Wait for the
  // fixture's actual incoming transaction and an unchanged tip at both ends
  // of the read. A new block or an unconfirmed payment means retry.
  Future<int> reconcile(List<MoneroWallet> wallets) async {
    for (var i = 0; i < 220; i++) {
      if (i > 0) await Future<void>.delayed(const Duration(seconds: 2));
      final before = await tip(wallets.first);
      if (before == null) continue;
      var stable = true;
      for (final w in wallets) {
        if (await tip(w) != before) {
          stable = false;
          break;
        }
        await w.refreshAccounts();
        await w.updateTransactions();
        await w.updateBalance();
        final rows = await history(w);
        if (rows.isEmpty ||
            rows.any((tx) => (tx.height ?? 0) <= 0) ||
            w.accountSession.accounts.length < 2 ||
            await tip(w) != before) {
          stable = false;
          break;
        }
      }
      if (stable && await tip(wallets.first) == before) return before;
    }
    fail('Funded wallets did not synchronize at a common confirmed tip');
  }

  final seed = await SWB.createStackWalletJSON(secureStorage: app.secure);
  seed['wallets'] = [
    {
      'id': 'funded-stage',
      'name': 'Stagenet',
      'coinName': coin.identifier,
      'mnemonic': fixture['mnemonic'] as String,
      'restoreHeight': height,
    },
  ];
  final source = await restore(seed);
  await reconcile([source]);
  await source.checkReceivingAddressForTransactions();
  final selected = source.accountSession.accounts[1].ref;
  await source.renameAccount(selected, 'Operations');
  source.accountSession.select(selected);
  await source.generateNewReceivingAddress();
  final issued = (await source.getCurrentReceivingAddress())!;
  final unused = await source.createAccount('Unused');
  await source.hideAccount(unused, true);
  final saved = source.accountSession.source!;
  final exported = await SWB.createStackWalletJSON(secureStorage: app.secure);
  final record = (exported['wallets'] as List).single as Map;
  expect(record.containsKey('cachedBalanceString'), isFalse);
  final restored = await restore(exported);
  expect(restored.walletId == source.walletId, isFalse);
  expect(identical(source.wallet, restored.wallet), isFalse);
  expect(() => restored.accountSession.requireSource(saved), throwsStateError);
  final commonHeight = await reconcile([source, restored]);
  expect(restored.accountSession.source, isNull);
  expect(() => restored.requireSpendAccount(saved), throwsStateError);
  expect(() => restored.requireSpendAccount(null), throwsStateError);
  expect(source.accountSession.requireSource(saved) == selected, isTrue);
  final original = await history(source);
  expect(
    original.any(
      (tx) => (tx.activityFor(selected)?.credit ?? BigInt.zero) > BigInt.zero,
    ),
    isTrue,
    reason: 'funded secondary account',
  );
  final copy = await history(restored);
  final byId = {for (final t in copy) t.txid: t};
  expect(copy.length, original.length);
  expect(byId.length, copy.length);
  expect(original.map((tx) => tx.txid).toSet().length, original.length);
  for (final tx in original) {
    final other = byId[tx.txid];
    expect(other != null, isTrue, reason: 'missing confirmed transaction');
    expect(other!.height, tx.height);
    expect(other.type, tx.type);
    expect(
      other.getFee(fractionDigits: 12).raw == tx.getFee(fractionDigits: 12).raw,
      isTrue,
    );
    expect(other.activityFor(selected), isNull);
  }

  final before = await csMonero.getAccounts(source.wallet!);
  final after = await csMonero.getAccounts(restored.wallet!);
  expect(before.length, after.length);
  expect(restored.accountSession.accounts.length, before.length);
  var total = BigInt.zero;
  var unlocked = BigInt.zero;
  for (var i = 0; i < before.length; i++) {
    final a = source.accountSession.accounts[i];
    final b = restored.accountSession.accounts[i];
    expect(
      a.ref.accountId == b.ref.accountId && b.ref.walletId == restored.walletId,
      isTrue,
    );
    expect(a.label == b.label && b.label == after[i].label, isTrue);
    expect(a.hidden, b.hidden);
    expect(a.receivingAddress == b.receivingAddress, isTrue);
    expect(before[i] == after[i], isTrue, reason: 'native account $i');
    expect(b.balance.total.raw == after[i].balance, isTrue);
    expect(b.balance.spendable.raw == after[i].unlockedBalance, isTrue);
    var net = BigInt.zero;
    for (final tx in original) {
      final left = tx.activityFor(a.ref);
      final right = byId[tx.txid]!.activityFor(b.ref);
      expect(
        left?.credit == right?.credit &&
            left?.debit == right?.debit &&
            left?.fee == right?.fee,
        isTrue,
        reason: 'account $i activity',
      );
      net += right?.net ?? BigInt.zero;
    }
    expect(net == after[i].balance, isTrue, reason: 'account $i history');
    total += net;
    unlocked += after[i].unlockedBalance;
  }
  expect(
    total > BigInt.zero,
    isTrue,
    reason: 'requires funded stagenet wallet',
  );
  for (final w in [source, restored]) {
    expect(w.info.cachedBalance.total.raw == total, isTrue);
    expect(w.info.cachedBalance.spendable.raw == unlocked, isTrue);
  }
  final session = restored.accountSession;
  expect(session.accounts.last.hidden, isTrue);
  expect(session.accounts.last.label, 'Unused');
  expect(session.accounts[1].label, 'Operations');
  session.select(session.accounts[1].ref);
  expect(restored.requireSpendAccount(session.source), 1);
  expect(() => restored.requireSpendAccount(saved), throwsStateError);
  final current = (await restored.getCurrentReceivingAddress())!;
  expect(current.value == issued.value, isTrue);
  expect(current.derivationIndex, issued.derivationIndex);
  expect(current.derivationIndex + 1, after[1].addressCount);
  expect(
    (await tip(source)) == commonHeight &&
        (await tip(restored)) == commonHeight,
    isTrue,
  );
  // ignore: avoid_print
  print(
    'STAGE backup height=$commonHeight '
    'accounts=${after.length} rows=${copy.length}',
  );
}
