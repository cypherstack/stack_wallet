// Drives ZcashWallet against a private regtest chain: a real zebrad and a
// real lightwalletd, started by this test. Run it with
// scripts/zcash_e2e_test.sh (see docs/building/testing.md).

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:bip39/bip39.dart' as bip39;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:isar_community/isar.dart';
import 'package:logger/logger.dart';
import 'package:path/path.dart' as p;
import 'package:stackwallet/app_config.dart';
import 'package:stackwallet/db/hive/db.dart';
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/address.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/transaction.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/utxo.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/v2/transaction_v2.dart';
import 'package:stackwallet/models/node_model.dart';
import 'package:stackwallet/services/event_bus/events/global/wallet_sync_status_changed_event.dart';
import 'package:stackwallet/services/event_bus/global_event_bus.dart';
import 'package:stackwallet/services/node_service.dart';
import 'package:stackwallet/utilities/amount/amount.dart';
import 'package:stackwallet/utilities/logger.dart';
import 'package:stackwallet/utilities/prefs.dart';
import 'package:stackwallet/utilities/stack_file_system.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/models/account_activity.dart';
import 'package:stackwallet/wallets/models/tx_data.dart';
import 'package:stackwallet/wallets/wallet/impl/zcash_wallet.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_account_session.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_orchard_migration.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_send.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_wallet_state_controller.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

import '../../test/wallets/support/xelis_test_fakes.dart' show MemorySecrets;
import 'zcash_regtest_chain.dart';

const _zebrad = String.fromEnvironment('ZEBRAD_BIN');
const _lightwalletd = String.fromEnvironment('LIGHTWALLETD_BIN');

/// A directory that holds sapling-spend.params and sapling-output.params.
/// Without it the wallets download the parameters, as the app does.
const _saplingParameters = String.fromEnvironment('SAPLING_PARAMS_DIR');

final _coin = Zcash.regtest();

ZcashRegtestChain? _chain;

/// The chain the tests run on, which the first of them starts. Null before,
/// so that tearDownAll can tell a chain that never started.
ZcashRegtestChain get chain => _chain!;

/// Each test may be the one that starts the chain, which takes long on a slow
/// machine.
const _timeout = Timeout(Duration(minutes: 40));

late MemorySecrets secrets;
late Directory root;
final _open = <ZcashWallet>[];
var _sequence = 0;

/// The name the wallet that syncs through the proxy knows the node by. Only
/// the proxy maps it to the node: no resolver answers for `.invalid` (RFC
/// 6761), so a connection that goes around the proxy finds no node.
const _proxiedNodeHost = 'lightwalletd.e2e.invalid';

/// The chain's lightwalletd as the only node there is, at its address or by
/// the name [host].
class _Nodes extends Fake implements NodeService {
  _Nodes({this.host});

  final String? host;

  @override
  NodeModel? getPrimaryNodeFor({required CryptoCurrency currency}) =>
      chain.node(_coin, host: host);
}

// Count the actual range and tree RPCs made through the production client.
// Refresh may check the tip hash, but a caught-up wallet already has witnesses.
int historicalReads = 0;

final class _ObservedSession extends ZcashAccountSession {
  _ObservedSession(zcash.ZcashNetwork network) : super(network: network);

  @override
  ZcashLightwalletdSyncClient? get syncClient {
    final client = super.syncClient;
    return client == null ? null : _ObservedClient(client);
  }
}

final class _ObservedClient implements ZcashLightwalletdSyncClient {
  _ObservedClient(this.client);
  final ZcashLightwalletdSyncClient client;

  @override
  Future<zcash.ZcashLightwalletdScanSource> getBlockRange(int start, int end) {
    historicalReads++;
    return client.getBlockRange(start, end);
  }

  @override
  Future<zcash.TreeState> getTreeState(int height) {
    historicalReads++;
    return client.getTreeState(height);
  }

  @override
  Future<int> getTipHeight() => client.getTipHeight();
  @override
  Future<({int height, String hash})> getTip() => client.getTip();
  @override
  Future<String?> getBlockHash(int height) => client.getBlockHash(height);
  @override
  Future<zcash.LightdInfo> getInfo() => client.getInfo();
  @override
  Future<void> close() => client.close();
}

Amount zec(int zatoshis) =>
    Amount(rawValue: BigInt.from(zatoshis), fractionDigits: 8);

/// A wallet as the app makes it: a new one with a new recovery phrase, or one
/// restored from [mnemonic] that scans from [restoreHeight]. With [proxy],
/// it reaches the node through that SOCKS5 proxy, as it does through Tor's,
/// by the name [_proxiedNodeHost].
Future<ZcashWallet> wallet(
  String name, {
  String? mnemonic,
  int restoreHeight = 0,
  List<String>? accountBackup,
  ZcashProxy? proxy,
}) async {
  final restore = mnemonic != null;
  final wallet = await Wallet.create(
    walletInfo: WalletInfo(
      walletId: 'e2e-$name-${_sequence++}',
      name: name,
      mainAddressType: AddressType.zcashUnified,
      coinName: _coin.identifier,
      restoreHeight: restoreHeight,
    ),
    mainDB: MainDB.instance,
    secureStorageInterface: secrets,
    nodeService: _Nodes(host: proxy == null ? null : _proxiedNodeHost),
    prefs: Prefs.instance,
    mnemonic: mnemonic ?? bip39.generateMnemonic(strength: 256),
    mnemonicPassphrase: '',
  ) as ZcashWallet;
  _open.add(wallet);
  wallet.configureAccountSessionFactory(_ObservedSession.new);
  wallet.configureRegtestConsensus(
    nu63ActivationHeight: chain.nu63ActivationHeight,
  );
  if (_saplingParameters.isNotEmpty) {
    wallet.configureSaplingParameterResolver(
      () =>
          zcash.SaplingProvingParameterCache(
            cacheRoot: Directory(p.join(root.path, 'sapling_parameters')),
          ).resolve(
            source: zcash.FileSaplingParameterSource(
              manifest: zcash.officialSaplingParameterManifestV1,
              spendFile: File(
                p.join(_saplingParameters, 'sapling-spend.params'),
              ),
              outputFile: File(
                p.join(_saplingParameters, 'sapling-output.params'),
              ),
            ),
          ),
    );
  }
  if (proxy != null) wallet.configureRoute((_) => proxy);
  await wallet.init(isRestore: restore);
  if (restore) {
    await wallet.restoreZcashAccounts(accountBackup);
    await wallet.recover(isRescan: false);
  }
  return wallet;
}

/// Refreshes as the app does, then updates height, history and balance with
/// errors surfaced. The base refresh only logs them.
Future<void> sync(ZcashWallet wallet) async {
  // The app's refresh does not throw: it reports a failure as the wallet's
  // sync status.
  var failed = false;
  final status = GlobalEventBus.instance
      .on<WalletSyncStatusChangedEvent>()
      .listen((event) {
        if (event.walletId == wallet.walletId &&
            event.newStatus == WalletSyncStatus.unableToSync) {
          failed = true;
        }
      });
  try {
    await wallet.refresh();
    await Future<void>.delayed(Duration.zero);
  } finally {
    await status.cancel();
  }
  expect(failed, isFalse, reason: 'the refresh of ${wallet.walletId} failed');
  // Its steps again, which throw what went wrong.
  await wallet.refreshMutex.protect(() async {
    await wallet.updateChainHeight();
    await wallet.updateTransactions();
    await wallet.updateBalance();
  });
}

Future<String> address(ZcashWallet wallet) async =>
    (await wallet.getCurrentReceivingAddress())!.value;

Future<List<TransactionV2>> rows(ZcashWallet wallet) => MainDB
    .instance
    .isar
    .transactionV2s
    .where()
    .walletIdEqualTo(wallet.walletId)
    .findAll();

Future<TransactionV2> row(ZcashWallet wallet, String txid) async {
  final matches = (await rows(wallet)).where((tx) => tx.txid == txid);
  expect(matches, hasLength(1), reason: 'rows for $txid in ${wallet.walletId}');
  return matches.single;
}

Amount received(TransactionV2 tx) =>
    tx.getAmountReceivedInThisWallet(fractionDigits: 8);

Amount sent(TransactionV2 tx) =>
    tx.getAmountSentFromThisWallet(fractionDigits: 8, subtractFee: true);

Amount fee(TransactionV2 tx) => tx.getFee(fractionDigits: 8);

/// A SOCKS5 proxy on a local port that connects [_proxiedNodeHost] to the
/// node, and adds what each request asked for to [asked]: its `host:port`,
/// or its command and address type when it named no host. It refuses any
/// other host, and an address that is not a host name, which is what a
/// wallet that looked the name up itself would send. Like Tor's proxy, it
/// takes a username and password when one is offered, and adds the one each
/// request came with to [logins] as `username:password`, or an empty string
/// for a request without one.
Future<ServerSocket> socks5Proxy(
  List<String> asked,
  List<String> logins,
) async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((client) {
    final buffer = BytesBuilder();
    Socket? upstream;
    // 0 the greeting, 3 the username and password, 1 the request, 2 done.
    var stage = 0;
    var login = '';
    void refuse(int reply) {
      stage = 2;
      client.add([5, reply, 0, 1, 0, 0, 0, 0, 0, 0]);
      unawaited(client.close());
    }

    client.listen(
      (data) async {
        if (upstream case final upstream?) {
          upstream.add(data);
          return;
        }
        buffer.add(data);
        if (stage == 0) {
          // The greeting: version 5, the number of methods, and the methods.
          if (buffer.length < 2) return;
          final greeting = buffer.toBytes();
          final methodsEnd = 2 + greeting[1];
          if (greeting.length < methodsEnd) return;
          buffer
            ..clear()
            ..add(greeting.sublist(methodsEnd));
          if (greeting.sublist(2, methodsEnd).contains(2)) {
            // A username and password.
            stage = 3;
            client.add([5, 2]);
          } else {
            // No authentication.
            stage = 1;
            client.add([5, 0]);
          }
        }
        if (stage == 3) {
          // Version 1, then the username and the password, each after its
          // length.
          final auth = buffer.toBytes();
          if (auth.length < 2) return;
          final passwordAt = 2 + auth[1];
          if (auth.length <= passwordAt) return;
          final authEnd = passwordAt + 1 + auth[passwordAt];
          if (auth.length < authEnd) return;
          login =
              '${String.fromCharCodes(auth.sublist(2, passwordAt))}:'
              '${String.fromCharCodes(auth.sublist(passwordAt + 1, authEnd))}';
          buffer
            ..clear()
            ..add(auth.sublist(authEnd));
          stage = 1;
          // Accepted.
          client.add([1, 0]);
        }
        // CONNECT to a host name: version 5, command 1, a reserved byte,
        // address type 3, and the name's length.
        final request = buffer.toBytes();
        if (stage != 1 || request.length < 5) return;
        if (request[1] != 1 || request[3] != 3) {
          asked.add('command ${request[1]}, address type ${request[3]}');
          logins.add(login);
          // Command not supported, or address type not supported.
          refuse(request[1] != 1 ? 7 : 8);
          return;
        }
        final end = 5 + request[4];
        if (request.length < end + 2) return;
        stage = 2;
        final host = String.fromCharCodes(request.sublist(5, end));
        final port = request[end] << 8 | request[end + 1];
        asked.add('$host:$port');
        logins.add(login);
        if (host != _proxiedNodeHost) {
          // Host unreachable.
          refuse(4);
          return;
        }
        final connected = await Socket.connect(
          InternetAddress.loopbackIPv4,
          port,
        );
        client.add([5, 0, 0, 1, 0, 0, 0, 0, 0, 0]);
        connected.add(buffer.takeBytes().sublist(end + 2));
        connected.listen(
          client.add,
          onDone: client.destroy,
          onError: (_) => client.destroy(),
        );
        upstream = connected;
      },
      onDone: () => upstream?.destroy(),
      onError: (_) => upstream?.destroy(),
    );
  });
  return server;
}

TxData payment(String address, Amount amount, {String? memo}) => TxData(
  recipients: [
    TxRecipient(
      address: address,
      amount: amount,
      isChange: false,
      addressType: AddressType.zcashUnified,
    ),
  ],
  memo: memo,
);

void main({bool accountsOnly = false}) {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    if (!(Platform.isLinux || Platform.isMacOS)) {
      fail('Run the Zcash regtest suite on a Linux or macOS host.');
    }
    if (_zebrad.isEmpty || _lightwalletd.isEmpty) {
      fail('Run this suite through scripts/zcash_e2e_test.sh.');
    }
    // Zcash joins the app's coin list with its UI. Until then the suite lists
    // the regtest coin itself.
    AppConfig.coinsOverride = [_coin];
    root = await Directory.systemTemp.createTemp('stack_zcash_e2e_app_');
    StackFileSystem.setDesktopOverrideDir(root.path);
    // A device run has no FLUTTER_TEST, so the logger needs its isolate.
    final logs = Directory(p.join(root.path, 'logs'))..createSync();
    await Logging.instance.initialize(logs.path, level: Level.warning);
    await MainDB.instance.initMainDB();
    final hive = DB.instance.hive..init(p.join(root.path, 'hive'));
    hive.registerAdapter(NodeModelAdapter());
    await hive.openBox<dynamic>(DB.boxNamePrefs);
    await hive.openBox<NodeModel>(DB.boxNameNodeModels);
    await Prefs.instance.init();
    secrets = MemorySecrets();
  });

  // Not in setUpAll, which the test framework stops after 12 minutes.
  setUp(() async {
    _chain ??= await ZcashRegtestChain.start(
      // The account case uses only transparent and Ironwood transfers.
      // Unlike the Sapling suite it needs no ZIP 212 grace-period blocks.
      nu63ActivationHeight: accountsOnly
          ? 3
          : ZcashRegtestChain.earliestNu63ActivationHeight,
      zebradPath: _zebrad,
      lightwalletdPath: _lightwalletd,
    );
  });

  tearDownAll(() async {
    for (final wallet in _open.reversed) {
      try {
        await wallet.exit();
      } catch (_) {}
    }
    await _chain?.close();
    AppConfig.coinsOverride = null;
    try {
      await root.delete(recursive: true);
    } catch (_) {}
  });

  testWidgets(
    'two ZIP 32 accounts share a scan, shield and reopen',
    (tester) async {
      await tester.runAsync(() async {
        final w = await wallet('two-accounts');
        await sync(w);
        final session = w.accountSession;
        final root = session.selected!.ref;
        final sibling = await w.createAccount('Savings');
        expect(session.source, isNull);
        expect(await w.getCurrentReceivingAddress(), isNull);
        session.select(sibling);
        final ua = await address(w);
        final before = await w.accountAddresses(root);
        expect(before.any((a) => a.value == ua), isFalse);
        final deposit = await chain.fund(ua);
        await chain.mine(zcashAnchorDepth + 2);
        await sync(w);
        expect(session.lookup(root).balance.total, zec(0));
        expect(
          session.lookup(sibling).balance.spendable,
          zec(deposit.zatoshis),
        );
        expect(w.info.cachedBalance.total, zec(deposit.zatoshis));
        final funded = await row(w, deposit.txid);
        expect(funded.activityFor(root), isNull);
        expect(
          funded.activityFor(sibling)?.credit,
          BigInt.from(deposit.zatoshis),
        );

        final transparent = (await w.accountAddresses(sibling))
            .singleWhere((a) => a.type == AddressType.p2pkh)
            .value;
        final amount = zec(10000000);
        TxData draft() => payment(
          transparent,
          amount,
        ).copyWith(accountSource: session.source);
        await expectLater(
          Future.sync(
            () => w.prepareSend(txData: payment(transparent, amount)),
          ),
          throwsStateError,
        );
        await expectLater(w.orchardMigration(), throwsStateError);
        final stale = draft();
        session.select(root);
        await expectLater(
          Future.sync(() => w.prepareSend(txData: stale)),
          throwsStateError,
        );
        await expectLater(
          w.prepareSend(txData: draft()),
          throwsA(isA<zcash.IronwoodSelectionException>()),
        );
        session.select(sibling);
        final old = await w.prepareSend(txData: draft());
        session.select(root);
        session.select(sibling);
        await expectLater(w.confirmSend(txData: old), throwsStateError);
        await w.cancelSend(txData: old);
        final toTransparent = await w.prepareSend(txData: draft());
        final sending = await w.confirmSend(txData: toTransparent);
        await chain.waitForMempool(sending.txid!);
        await chain.mine(zcashAnchorDepth + 1);
        await sync(w);
        expect((await w.movableFunds())[ZcashMovablePool.transparent], amount);
        await w.updateUTXOs();
        final coins = await MainDB.instance.getUTXOs(w.walletId).findAll();
        expect(coins.single.accountRef, sibling);
        final afterPayment = zec(deposit.zatoshis) - sending.fee!;
        expect(
          session.lookup(sibling).balance.spendable,
          afterPayment - amount,
        );
        final shield = await w.prepareMoveToIronwood(
          ZcashMovablePool.transparent,
        );
        expect(shield.accountSource, same(session.source));
        expect(shield.recipients!.single.amount + shield.fee!, amount);
        await w.confirmSend(txData: shield);
        await chain.waitForMempool(shield.txid!);
        await chain.mine(zcashAnchorDepth + 1);
        await sync(w);
        final finalAmount = afterPayment - shield.fee!;
        expect(session.lookup(sibling).balance.spendable, finalAmount);
        expect(session.lookup(root).balance.total, zec(0));
        await w.exit();
        expect(session.accounts, isEmpty);
        await w.init();
        await sync(w);
        expect(session.source, isNull);
        expect(session.lookup(sibling).label, 'Savings');
        session.select(sibling);
        expect(await address(w), ua);
        expect(session.lookup(sibling).balance.spendable, finalAmount);
        expect(session.lookup(root).balance.total, zec(0));
        expect(w.info.cachedBalance.total, finalAmount);

        final toPrimary = before.singleWhere(
          (a) => a.type == AddressType.zcashUnified,
        );
        final transfer = await w.prepareSend(
          txData: payment(
            toPrimary.value,
            amount,
          ).copyWith(accountSource: session.source),
        );
        await w.confirmSend(txData: transfer);
        await chain.waitForMempool(transfer.txid!);
        await chain.mine(zcashAnchorDepth + 1);
        await sync(w);
        final own = await row(w, transfer.txid!);
        expect(own.type, TransactionType.sentToSelf);
        expect(own.activityFor(root)?.net, amount.raw);
        expect(own.activityFor(sibling)?.net, -amount.raw - transfer.fee!.raw);
        final receivedRow = own.forAccount(root)!;
        final paidRow = own.forAccount(sibling)!;
        expect(received(receivedRow), amount);
        expect(fee(receivedRow), zec(0));
        expect(sent(paidRow), amount);
        expect(fee(paidRow), transfer.fee);
        expect(w.info.cachedBalance.total, finalAmount - transfer.fee!);
        expect(session.lookup(root).balance.spendable, amount);
        expect(
          session.lookup(sibling).balance.spendable,
          finalAmount - transfer.fee! - amount,
        );

        // With both accounts funded, Send all may deduct the fee only from
        // the selected account. Cancelling the proposal leaves both intact.
        final spendable = session.lookup(sibling).balance.spendable;
        expect(w.info.cachedBalance.spendable, spendable + amount);
        final sweep = await w.prepareSend(
          txData: payment(
            toPrimary.value,
            spendable,
          ).copyWith(accountSource: session.source, zcashSendAll: true),
        );
        expect(sweep.accountSource, same(session.source));
        expect(sweep.recipients!.single.amount + sweep.fee!, spendable);
        await w.cancelSend(txData: sweep);
        expect(session.lookup(root).balance.spendable, amount);

        await w.renameAccount(sibling, 'Reserve');
        final backup = await w.backupZcashAccounts();
        expect(backup, ['Primary', 'Reserve']);
        await expectLater(
          w.restoreZcashAccounts(['Primary', 1]),
          throwsFormatException,
        );
        final recovered = await wallet(
          'restored-accounts',
          mnemonic: await w.getMnemonic(),
          restoreHeight: w.info.restoreHeight,
          accountBackup: backup,
        );
        await sync(recovered);
        final restored = recovered.accountSession;
        expect(restored.source, isNull);
        expect(restored.accounts.length, 2);
        expect(restored.accounts[1].ref.walletId, isNot(sibling.walletId));
        expect(restored.accounts[1].label, 'Reserve');
        expect(restored.accounts[1].receivingAddress, ua);
        expect(
          restored.accounts[1].balance.spendable,
          session.lookup(sibling).balance.spendable,
        );
        expect(restored.accounts.first.balance.spendable, amount);
      });
    },
    timeout: _timeout,
    skip: !accountsOnly,
  );

  if (accountsOnly) return;

  testWidgets('sync through a SOCKS5 proxy on a regtest chain', (tester) async {
    await tester.runAsync(() async {
      final asked = <String>[];
      final logins = <String>[];
      final proxy = await socks5Proxy(asked, logins);
      addTearDown(proxy.close);
      final erin = await wallet(
        'erin',
        proxy: (host: InternetAddress.loopbackIPv4, port: proxy.port),
      );
      final funding = await chain.fund(await address(erin));
      await chain.mine(1);
      await sync(erin);
      expect(erin.info.cachedChainHeight, await chain.height());
      expect(erin.info.cachedBalance.total, zec(funding.zatoshis));
      // Every connection of the wallet went to the node by way of the
      // proxy, which was given the node's name to resolve. No one else
      // knows that name, so a connection that went around the proxy would
      // have found no node.
      expect(asked, isNotEmpty);
      expect(asked.toSet(), {'$_proxiedNodeHost:${chain.lightwalletdPort}'});
      // Each of them gave the proxy the same username and password, the
      // wallet's own, which Tor uses to keep the wallet's circuits apart from
      // those of other wallets.
      expect(logins.toSet(), hasLength(1));
      expect(logins.first, isNotEmpty);
    });
  }, timeout: _timeout);

  testWidgets('send everything on a regtest chain', (tester) async {
    await tester.runAsync(() async {
      final carol = await wallet('carol');
      final dave = await wallet('dave');
      final birthday = carol.info.restoreHeight;
      // Two payments in two blocks: two notes.
      final funding = await chain.fund(await address(carol));
      await chain.mine(1);
      await sync(carol);
      final more = await chain.fund(await address(carol));
      await chain.mine(1 + zcashAnchorDepth);
      await sync(carol);
      final everything = carol.info.cachedBalance.spendable;
      expect(everything, zec(funding.zatoshis + more.zatoshis));

      // A wallet restored from the phrase reads the blocks since the older
      // note once, and its database keeps the witnesses of both notes as it
      // scans. A send of it then reads no block.
      final restored = await wallet(
        'carol-restored',
        mnemonic: await carol.getMnemonic(),
        restoreHeight: birthday,
      );
      await sync(restored);
      expect(restored.info.cachedBalance.spendable, everything);
      final before = historicalReads;
      final recipient = await address(dave);
      for (final destination in [
        'zcash:$recipient?amount=${everything.decimal}',
        recipient,
      ]) {
        await expectLater(
          restored.prepareSend(txData: payment(destination, everything)),
          throwsA(
            isA<ZcashFeeShortException>().having(
              (error) => error.shortfallZatoshis,
              'fee shortfall',
              10000,
            ),
          ),
        );
      }
      await restored.prepareSend(
        txData: payment(recipient, everything).copyWith(zcashSendAll: true),
      );
      expect(historicalReads, before);

      // An explicit Send all spends every note and takes its
      // fee out of the amount: the two actions every send has.
      final all = await carol.prepareSend(
        txData: payment(recipient, everything).copyWith(zcashSendAll: true),
      );
      expect(all.fee, zec(10000));
      expect(all.recipients!.single.amount, everything - all.fee!);
      expect(historicalReads, before);
      final allTxid = (await carol.confirmSend(txData: all)).txid!;
      await chain.waitForMempool(allTxid);
      await chain.mine(1 + zcashAnchorDepth);
      await sync(carol);
      await sync(dave);
      expect(carol.info.cachedBalance.total, zec(0));
      expect(sent(await row(carol, allTxid)), everything - all.fee!);
      expect(fee(await row(carol, allTxid)), all.fee);
      final received = dave.info.cachedBalance.spendable;
      expect(received, everything - all.fee!);

      // Split off a note below the marginal fee. WalletDb omits it from
      // Max, but a second Ironwood input adds no fee to this payment.
      final tiny = await dave.prepareSend(
        txData: payment(await address(dave), zec(300)),
      );
      final split = (await dave.confirmSend(txData: tiny)).txid!;
      await chain.waitForMempool(split);
      await chain.mine(1 + zcashAnchorDepth);
      await sync(dave);
      final held = received - tiny.fee!;
      final spendable = dave.info.cachedBalance.spendable;
      expect(dave.info.cachedBalance.total, held);
      expect(spendable, held - zec(300));

      // To a transparent address nothing is left to shield either, and the
      // fee counts the transparent output.
      final transparent = (await zcash.deriveAddress(
        seedHex: zcash.nativeMnemonicToSeed(await carol.getMnemonic()).seedHex,
        network: zcash.ZcashNetwork.regtest,
      )).transparentAddress!;
      final out = await dave.prepareSend(
        txData: payment(transparent, spendable).copyWith(zcashSendAll: true),
      );
      expect(out.fee, zec(15000));
      expect(out.recipients!.single.amount, held - out.fee!);
      final outTxid = (await dave.confirmSend(txData: out)).txid!;
      await chain.waitForMempool(outTxid);
      await chain.mine(1);
      await sync(carol);
      await sync(dave);
      expect(dave.info.cachedBalance.total, zec(0));
      expect(sent(await row(dave, outTxid)), held - out.fee!);
      // Carol's transparent receiver holds it: counted, and not spendable.
      expect(carol.info.cachedBalance.total, held - out.fee!);
      expect(carol.info.cachedBalance.spendable, zec(0));
    });
  }, timeout: _timeout);

  testWidgets('receive, send and restore on a regtest chain', (tester) async {
    await tester.runAsync(() async {
      final alice = await wallet('alice');
      final bob = await wallet('bob');
      final aliceBirthday = alice.info.restoreHeight;
      expect(aliceBirthday, await chain.height() + 1);
      expect(await address(alice), startsWith('uregtest1'));
      expect(await address(alice), isNot(await address(bob)));

      // Receive: a payment is not seen in the mempool, is counted with its
      // first confirmation, and is spendable once it is below the anchor of
      // a send.
      final funding = await chain.fund(await address(alice));
      await sync(alice);
      expect(alice.info.cachedBalance.total, zec(0));
      expect(await rows(alice), isEmpty);

      await chain.mine(1);
      final fundedAt = await chain.height();
      await sync(alice);
      expect(alice.info.cachedChainHeight, fundedAt);
      expect(alice.info.cachedBalance.total, zec(funding.zatoshis));
      expect(alice.info.cachedBalance.spendable, zec(0));
      expect(alice.info.cachedBalance.pendingSpendable, zec(funding.zatoshis));
      // Not yet below the anchor of a send.
      await expectLater(
        alice.prepareSend(txData: payment(await address(bob), zec(1000))),
        throwsA(
          isA<zcash.IronwoodSelectionException>().having(
            (error) => error.refusal,
            'refusal',
            zcash.IronwoodSelectionRefusal.insufficientFunds,
          ),
        ),
      );
      await chain.mine(zcashAnchorDepth + 3);
      await sync(alice);
      expect(alice.info.cachedBalance.spendable, zec(funding.zatoshis));
      final incoming = await row(alice, funding.txid);
      expect(incoming.type, TransactionType.incoming);
      expect(incoming.height, fundedAt);
      expect(incoming.timestamp, await chain.blockTime(fundedAt));
      expect(received(incoming), zec(funding.zatoshis));

      // Send: listed as unconfirmed once broadcast, then mined.
      const amount = 100000000;
      final reads = historicalReads;
      final prepared = await alice.prepareSend(
        txData: payment(await address(bob), zec(amount), memo: 'for bob'),
      );
      expect(
        await alice.estimateFeeFor(zec(amount), BigInt.zero),
        prepared.fee,
      );
      expect(historicalReads, reads);
      final paidFee = prepared.fee!.raw.toInt();
      final change = funding.zatoshis - amount - paidFee;
      final confirmed = await alice.confirmSend(txData: prepared);
      final sendTxid = confirmed.txid!;
      await chain.waitForMempool(sendTxid);

      await sync(alice);
      // The payment and its fee have left the balance. The change cannot be
      // spent until a block holds it.
      expect(alice.info.cachedBalance.total, zec(change));
      expect(alice.info.cachedBalance.spendable, zec(0));
      expect(alice.info.cachedBalance.pendingSpendable, zec(change));
      final unmined = await row(alice, sendTxid);
      expect(unmined.height, isNull);
      expect(unmined.type, TransactionType.outgoing);
      expect(sent(unmined), zec(amount));
      expect(fee(unmined), zec(paidFee));
      expect(await rows(alice), hasLength(2));

      await chain.mine(1);
      final sentAt = await chain.height();
      await sync(alice);
      await sync(bob);
      expect(alice.info.cachedBalance.total, zec(change));
      expect(alice.info.cachedBalance.spendable, zec(0));
      expect(alice.info.cachedBalance.pendingSpendable, zec(change));
      final mined = await row(alice, sendTxid);
      expect(mined.id, unmined.id);
      expect(mined.height, sentAt);
      expect(mined.timestamp, await chain.blockTime(sentAt));
      expect(mined.type, TransactionType.outgoing);
      expect(sent(mined), zec(amount));
      expect(fee(mined), zec(paidFee));
      expect(await rows(alice), hasLength(2));

      expect(bob.info.cachedBalance.total, zec(amount));
      expect(bob.info.cachedBalance.spendable, zec(0));
      final bobIncoming = await row(bob, sendTxid);
      expect(bobIncoming.type, TransactionType.incoming);
      expect(bobIncoming.height, sentAt);
      expect(received(bobIncoming), zec(amount));

      // The memo: Alice has it on file with her send. Bob reads it from the
      // transaction, which the node hands him. Neither row in the database
      // holds it, and the payment to Alice had none.
      expect(await alice.memoOf(sendTxid, minedHeight: sentAt), 'for bob');
      expect(await bob.memoOf(sendTxid, minedHeight: sentAt), 'for bob');
      expect(await alice.memoOf(funding.txid, minedHeight: fundedAt), isNull);
      // The rows as the database holds them once the memos were read.
      for (final tx in [await row(alice, sendTxid), await row(bob, sendTxid)]) {
        expect('$tx', isNot(contains('for bob')));
      }

      // Bob can spend what he received, once it is below the anchor.
      await chain.mine(zcashAnchorDepth);
      await sync(alice);
      await sync(bob);
      expect(alice.info.cachedBalance.spendable, zec(change));
      expect(bob.info.cachedBalance.spendable, zec(amount));
      final back = await bob.prepareSend(
        txData: payment(await address(alice), zec(amount ~/ 2)),
      );
      final backTxid = (await bob.confirmSend(txData: back)).txid!;
      await chain.waitForMempool(backTxid);
      await chain.mine(1 + zcashAnchorDepth);
      await sync(alice);
      await sync(bob);
      expect(alice.info.cachedBalance.spendable, zec(change + amount ~/ 2));
      expect(
        bob.info.cachedBalance.spendable,
        zec(amount - amount ~/ 2 - back.fee!.raw.toInt()),
      );

      // Restore: the recovery phrase and birthday find the same funds and
      // history.
      final restored = await wallet(
        'alice-restored',
        mnemonic: await alice.getMnemonic(),
        restoreHeight: aliceBirthday,
      );
      await sync(restored);
      expect(await address(restored), await address(alice));
      expect(restored.info.cachedBalance.total, alice.info.cachedBalance.total);
      expect(
        restored.info.cachedBalance.spendable,
        alice.info.cachedBalance.spendable,
      );
      expect(
        {for (final tx in await rows(restored)) tx.txid: tx.height},
        {for (final tx in await rows(alice)) tx.txid: tx.height},
      );
      // The fee of a shielded send is known only to the wallet that made it,
      // so a restored wallet shows it as part of the amount, and no fee.
      final restoredSend = await row(restored, sendTxid);
      expect(restoredSend.type, TransactionType.outgoing);
      expect(sent(restoredSend), zec(amount + paidFee));
      expect(ZcashStackStateMapper.isFeeUnknown(restoredSend), isTrue);
      expect(fee(restoredSend), zec(0));
      // The memo of the send, which was on file with it, it reads from the
      // chain: the output paid to Bob is encrypted to the outgoing viewing
      // key of the wallet that paid it.
      expect(await restored.memoOf(sendTxid, minedHeight: sentAt), 'for bob');

      // Pay a Sapling address, which is proven with the Sapling parameters.
      final bobSapling =
          (await MainDB.instance
                  .getAddresses(bob.walletId)
                  .filter()
                  .typeEqualTo(AddressType.zcashSapling)
                  .findFirst())!
              .value;
      expect(bobSapling, startsWith('zregtestsapling1'));
      final bobBefore = bob.info.cachedBalance;
      final toSapling = await alice.prepareSend(
        txData: payment(bobSapling, zec(amount ~/ 4), memo: 'sapling for bob'),
      );
      final saplingTxid = (await alice.confirmSend(txData: toSapling)).txid!;
      await chain.waitForMempool(saplingTxid);
      await chain.mine(1);
      final saplingAt = await chain.height();
      await sync(bob);
      // Sapling funds count towards the total. A send spends Ironwood notes.
      expect(bob.info.cachedBalance.total, bobBefore.total + zec(amount ~/ 4));
      expect(bob.info.cachedBalance.spendable, bobBefore.spendable);
      expect(received(await row(bob, saplingTxid)), zec(amount ~/ 4));
      // Bob reads the memo with his Sapling key, and the restored wallet
      // reads the memo of what it paid, which is encrypted to its Sapling
      // outgoing viewing key.
      expect(
        await bob.memoOf(saplingTxid, minedHeight: saplingAt),
        'sapling for bob',
      );
      await sync(restored);
      expect((await row(restored, saplingTxid)).height, saplingAt);
      expect(
        await restored.memoOf(saplingTxid, minedHeight: saplingAt),
        'sapling for bob',
      );

      // Bob moves the Sapling funds to Ironwood, where a send can spend
      // them, once they are below the anchor of a move.
      expect((await bob.movableFunds())[ZcashMovablePool.sapling], zec(0));
      await chain.mine(zcashAnchorDepth + 4);
      await sync(bob);
      expect(
        (await bob.movableFunds())[ZcashMovablePool.sapling],
        zec(amount ~/ 4),
      );
      final saplingReads = historicalReads;
      final fromSapling = await bob.prepareMoveToIronwood(
        ZcashMovablePool.sapling,
      );
      expect(historicalReads, saplingReads);
      final saplingMoved = fromSapling.recipients!.single.amount;
      expect(fromSapling.recipients!.single.address, await address(bob));
      // The move takes all of it.
      expect(saplingMoved + fromSapling.fee!, zec(amount ~/ 4));
      final saplingMoveTxid = (await bob.confirmSend(txData: fromSapling))
          .txid!;
      await chain.waitForMempool(saplingMoveTxid);
      // The notes are held by the move until it is mined.
      expect((await bob.movableFunds())[ZcashMovablePool.sapling], zec(0));
      await chain.mine(1);
      await sync(bob);
      expect(
        bob.info.cachedBalance.total,
        bobBefore.total + zec(amount ~/ 4) - fromSapling.fee!,
      );
      // What was moved is pending until it is below the anchor of a send.
      expect(bob.info.cachedBalance.spendable, bobBefore.spendable);
      expect(bob.info.cachedBalance.pendingSpendable, saplingMoved);
      await chain.mine(zcashAnchorDepth);
      await sync(bob);
      expect(
        bob.info.cachedBalance.spendable,
        bobBefore.spendable + saplingMoved,
      );
      final saplingMove = await row(bob, saplingMoveTxid);
      expect(saplingMove.type, TransactionType.sentToSelf);
      expect(received(saplingMove), saplingMoved);
      expect(fee(saplingMove), fromSapling.fee);

      // A payment to the transparent receiver of Bob's address, which he
      // moves to Ironwood as well.
      final bobTransparent = zcash
          .inventoryUnifiedAddressReceivers(
            address: await address(bob),
            network: zcash.ZcashNetwork.regtest,
          )
          .receivers
          .firstWhere(
            (receiver) => receiver.kind == zcash.ZcashAddressReceiverType.p2pkh,
          )
          .address!;
      await sync(alice);
      final toTransparent = await alice.prepareSend(
        txData: payment(bobTransparent, zec(amount ~/ 8)),
      );
      final transparentTxid = (await alice.confirmSend(txData: toTransparent))
          .txid!;
      await chain.waitForMempool(transparentTxid);
      await chain.mine(1);
      await sync(bob);
      final bobShielded = bob.info.cachedBalance.spendable;
      expect(
        (await bob.movableFunds())[ZcashMovablePool.transparent],
        zec(amount ~/ 8),
      );
      final fromTransparent = await bob.prepareMoveToIronwood(
        ZcashMovablePool.transparent,
      );
      final transparentMoved = fromTransparent.recipients!.single.amount;
      expect(transparentMoved + fromTransparent.fee!, zec(amount ~/ 8));
      final transparentMoveTxid = (await bob.confirmSend(
        txData: fromTransparent,
      )).txid!;
      await chain.waitForMempool(transparentMoveTxid);
      // The coins are held by the move until it is mined, and the move is
      // listed as not confirmed.
      expect((await bob.movableFunds())[ZcashMovablePool.transparent], zec(0));
      await sync(bob);
      final unminedMove = await row(bob, transparentMoveTxid);
      expect(unminedMove.height, isNull);
      expect(unminedMove.type, TransactionType.sentToSelf);
      expect(received(unminedMove), transparentMoved);
      expect(fee(unminedMove), fromTransparent.fee);
      await chain.mine(1 + zcashAnchorDepth);
      await sync(bob);
      expect(bob.info.cachedBalance.spendable, bobShielded + transparentMoved);
      expect((await bob.movableFunds())[ZcashMovablePool.transparent], zec(0));
      final transparentMove = await row(bob, transparentMoveTxid);
      expect(transparentMove.type, TransactionType.sentToSelf);
      expect(received(transparentMove), transparentMoved);
      expect(fee(transparentMove), fromTransparent.fee);

      // Two more payments to Bob's transparent address, which coin control
      // lists as two coins. He freezes the larger one and moves the other
      // by choosing it.
      for (final value in [amount ~/ 16, amount ~/ 32]) {
        // The change of Alice's last payment is below the anchor of a send.
        await chain.mine(zcashAnchorDepth);
        await sync(alice);
        final toCoin = await alice.prepareSend(
          txData: payment(bobTransparent, zec(value)),
        );
        final coinTxid = (await alice.confirmSend(txData: toCoin)).txid!;
        await chain.waitForMempool(coinTxid);
        await chain.mine(1);
      }
      await sync(bob);
      Future<List<UTXO>> coins([ZcashWallet? wallet]) => MainDB.instance
          .getUTXOs((wallet ?? bob).walletId)
          .filter()
          .not()
          .usedEqualTo(true)
          .sortByValueDesc()
          .findAll();
      Future<Amount> movableCoins() async =>
          (await bob.movableFunds())[ZcashMovablePool.transparent]!;
      String outpoint(UTXO coin) => '${coin.txid}:${coin.vout}';
      var listed = await coins();
      expect(listed.map((coin) => coin.value), [amount ~/ 16, amount ~/ 32]);
      expect(listed.map((coin) => coin.address).toSet(), {bobTransparent});
      expect(await movableCoins(), zec(amount ~/ 16 + amount ~/ 32));
      await MainDB.instance.putUTXOs([listed.first.copyWith(isBlocked: true)]);
      // The frozen coin is not counted with what can be moved,
      expect(await movableCoins(), zec(amount ~/ 32));
      // and a move that names it is refused.
      await expectLater(
        bob.prepareCoinMoveToIronwood({
          outpoint(listed.first),
          outpoint(listed.last),
        }),
        throwsA(isA<ZcashMoveException>()),
      );
      final bobBeforeCoin = bob.info.cachedBalance.spendable;
      final fromCoin = await bob.prepareCoinMoveToIronwood({
        outpoint(listed.last),
      });
      final coinMoved = fromCoin.recipients!.single.amount;
      expect(fromCoin.recipients!.single.address, await address(bob));
      // It moves the chosen coin and no other.
      expect(coinMoved + fromCoin.fee!, zec(amount ~/ 32));
      final coinMoveTxid = (await bob.confirmSend(txData: fromCoin)).txid!;
      await chain.waitForMempool(coinMoveTxid);
      // On its way out, the coin is no longer listed.
      await sync(bob);
      expect((await coins()).map((coin) => coin.value), [amount ~/ 16]);
      await chain.mine(1 + zcashAnchorDepth);
      await sync(bob);
      expect(bob.info.cachedBalance.spendable, bobBeforeCoin + coinMoved);
      expect((await row(bob, coinMoveTxid)).type, TransactionType.sentToSelf);
      // The frozen coin is where it was, still frozen, and can be moved
      // once it is not.
      listed = await coins();
      expect(listed.map((coin) => coin.value), [amount ~/ 16]);
      expect(listed.single.isBlocked, isTrue);
      expect(await movableCoins(), zec(0));
      await MainDB.instance.putUTXOs([
        listed.single.copyWith(isBlocked: false),
      ]);
      expect(await movableCoins(), zec(amount ~/ 16));

      // A wallet restored from Bob's recovery phrase finds the same funds,
      // coins and history in the blocks alone.
      final restoredBob = await wallet(
        'bob-restored',
        mnemonic: await bob.getMnemonic(),
        restoreHeight: bob.info.restoreHeight,
      );
      await sync(restoredBob);
      expect(
        restoredBob.info.cachedBalance.total,
        bob.info.cachedBalance.total,
      );
      expect(
        restoredBob.info.cachedBalance.spendable,
        bob.info.cachedBalance.spendable,
      );
      expect((await coins(restoredBob)).map(outpoint), [
        outpoint(listed.single),
      ]);
      expect(
        {for (final tx in await rows(restoredBob)) tx.txid: tx.height},
        {for (final tx in await rows(bob)) tx.txid: tx.height},
      );
    });
  }, timeout: _timeout);

  testWidgets('Orchard funds move to Ironwood in a ZIP 318 migration: '
      'preparations inside Orchard, then transfers', (tester) async {
    await tester.runAsync(() async {
      // Orchard takes new funds below NU6.3 only: a chain of its own, where
      // NU6.3 comes after the first coinbase can be spent.
      for (final wallet in _open.reversed) {
        await wallet.exit();
      }
      _open.clear();
      await chain.close();
      _chain = await ZcashRegtestChain.start(
        zebradPath: _zebrad,
        lightwalletdPath: _lightwalletd,
        nu63ActivationHeight: ZcashRegtestChain.coinbaseMaturity + 22,
      );

      final carol = await wallet('carol');
      // Each broadcast starts as soon as the sync before it ends.
      carol.configureOrchardMigration(
        timing: (fromSync: 0, toSync: 0, coolDown: 0),
      );
      // Thirteen notes of a coinbase each, which the planner merges in one
      // preparation and splits in a second, from the note the first made.
      await chain.mine(12);
      var funded = 0;
      for (var note = 0; note < 13; note++) {
        funded += (await chain.fundOrchard(await address(carol))).zatoshis;
      }
      await chain.mine(1);
      expect(await chain.height(), lessThan(chain.nu63ActivationHeight));
      await chain.mine(zcashAnchorDepth);
      await sync(carol);
      // Orchard funds count towards the total. A send spends Ironwood notes.
      expect(carol.info.cachedBalance.total, zec(funded));
      expect(carol.info.cachedBalance.spendable, zec(0));
      expect((await carol.orchardMigration()).orchardZatoshis, funded);

      // Funding must precede NU6.3. The engine prices the signed plan at
      // the next block, which must support Ironwood.
      await expectLater(
        carol.proposeOrchardMigration(),
        throwsA(isA<ZcashMoveException>()),
      );
      await chain.mine(chain.nu63ActivationHeight - await chain.height());
      await sync(carol);

      // The whole schedule is planned, and shown, before anything is sent.
      final proposal = await carol.proposeOrchardMigration();
      final preparations = proposal.record.preparations.toList();
      final transfers = proposal.record.transfers.toList();
      expect(transfers, isNotEmpty);
      // A preparation after the first spends an output of one before it.
      expect(
        preparations.skip(1).expand((step) => step.inputs),
        contains(
          predicate<zcash.Zip318PlannedInput>(
            (input) => input.transaction != null,
          ),
        ),
      );
      expect(
        transfers.fold(0, (sum, step) => sum + step.denominationZatoshis),
        proposal.migratedZatoshis,
      );
      expect(
        proposal.feeZatoshis,
        preparations.length * zcash.zip318PreparationFeeZatoshis +
            transfers.length * zcash.zip318TransferFeeZatoshis,
      );
      expect(proposal.ticket != null, isTrue);
      await carol.startOrchardMigration(proposal);
      // The encrypted record already contains signed dependent spends.
      // No transaction has been proved or submitted at consent.
      final committed = (await carol.orchardMigration()).record!;
      expect(committed.engine != null, isTrue);
      expect(committed.steps.length, proposal.record.steps.length);
      expect(
        committed.steps.every(
          (s) =>
              s.txid != null &&
              s.transactionHex == null &&
              s.state == ZcashMigrationStepState.planned,
        ),
        isTrue,
      );

      // A fresh account session must resume from encrypted PCZTs without
      // the preview or another consent prompt.
      await carol.exit();
      await carol.init();
      final resumed = (await carol.orchardMigration()).record!;
      expect(
        resumed.steps.map((s) => s.txid),
        committed.steps.map((s) => s.txid),
      );

      /// The step of the migration at [place], once [done] says it got
      /// where it should, a sync after another until a block holds it,
      /// mining a block before each.
      Future<ZcashMigrationStep> step(
        int place,
        bool Function(ZcashMigrationStep step) done, {
        int maxBlocks = 1200,
      }) async {
        for (var mined = 0; mined <= maxBlocks; mined++) {
          for (var wait = 0; wait < 600; wait++) {
            final record = (await carol.orchardMigration()).record!;
            final current = record.steps[place];
            if (done(current)) return current;
            if (current.failure != null || record.needsNewPlan) {
              fail('Native migration stopped while processing step $place');
            }
            // Built and due: the broadcast after the sync sends it.
            if (current.state != ZcashMigrationStepState.built) break;
            await Future<void>.delayed(const Duration(milliseconds: 100));
          }
          final record = (await carol.orchardMigration()).record!;
          final current = record.steps[place];
          final tip = await chain.height();
          // Straight to the block it is due at, then one at a time.
          await chain.mine(max(1, current.broadcastHeight - tip));
          await sync(carol);
          final updated = (await carol.orchardMigration()).record!;
          expect(updated.engine?['tip'], await chain.height());
        }
        fail('step $place of the migration did not get there');
      }

      // The preparation is built at a sync, and sent by the broadcast after
      // it.
      final first = proposal.record.steps.indexOf(preparations.first);
      final prepared = await step(first, (step) => step.answered);
      expect(prepared.state, ZcashMigrationStepState.sent);
      expect(prepared.txid, committed.steps[first].txid);
      await chain.waitForMempool(prepared.txid!);
      final minedPreparation = await step(
        first,
        (step) => step.state == ZcashMigrationStepState.mined,
      );
      expect(minedPreparation.minedHeight, isNotNull);
      expect(fee(await row(carol, prepared.txid!)), zec(80000));

      // Then the first transfer, once every preparation is mined, at its
      // block or after it, from a note of exactly its amount and fee. Each
      // later preparation finds the note it spends of an earlier one by the
      // transaction that made it.
      for (final preparation in preparations.skip(1)) {
        await step(
          proposal.record.steps.indexOf(preparation),
          (step) => step.state == ZcashMigrationStepState.mined,
        );
      }
      final record = (await carol.orchardMigration()).record!;
      final place = record.steps.indexWhere((step) => !step.isPreparation);
      final transferred = await step(place, (step) => step.answered);
      final txid = transferred.txid!;
      expect(txid, committed.steps[place].txid);
      final amount = zec(transferred.denominationZatoshis);
      expect(
        transferred.broadcastHeight,
        greaterThanOrEqualTo(record.steps[place].broadcastHeight),
      );
      await chain.waitForMempool(txid);
      // It is listed as not confirmed.
      await sync(carol);
      final unmined = await row(carol, txid);
      expect(unmined.height, isNull);
      expect(unmined.type, TransactionType.sentToSelf);
      expect(received(unmined), amount);
      expect(fee(unmined), zec(zcash.zip318TransferFeeZatoshis));

      await step(place, (step) => step.state == ZcashMigrationStepState.mined);
      final mined = await row(carol, txid);
      expect(mined.height, isNotNull);
      expect(mined.type, TransactionType.sentToSelf);
      expect(received(mined), amount);
      expect(fee(mined), zec(zcash.zip318TransferFeeZatoshis));
      // The planner draws each block on its own, and the next transfer's
      // can be the first's or the one after it: that transfer then goes
      // out before the first is mined, or as soon as it is. What is
      // counted is what the record has out or mined. A broadcast holds the
      // refresh lock, and the total is counted again under it, once any
      // broadcast is done.
      await Future<void>.delayed(const Duration(seconds: 1));
      await carol.refreshMutex.protect(carol.updateBalance);
      final status = await carol.orchardMigration();
      final out = [
        for (final step in status.record!.transfers)
          if (step.state == ZcashMigrationStepState.sent ||
              step.state == ZcashMigrationStepState.mined)
            step,
      ];
      expect(
        carol.info.cachedBalance.total,
        zec(
          funded -
              preparations.length * zcash.zip318PreparationFeeZatoshis -
              out.length * zcash.zip318TransferFeeZatoshis,
        ),
      );
      final minedOut = [
        for (final step in out)
          if (step.state == ZcashMigrationStepState.mined) step,
      ];
      expect(minedOut.map((step) => step.txid), contains(txid));
      expect(status.transfersMined, minedOut.length);
      expect(
        status.movedZatoshis,
        minedOut.fold(0, (sum, step) => sum + step.denominationZatoshis),
      );

      // What moved can be spent once it is below the anchor of a send.
      await chain.mine(zcashAnchorDepth);
      await sync(carol);
      final below = await chain.height() - zcashAnchorDepth;
      final spendable = (await carol.orchardMigration()).record!.transfers
          .where(
            (step) =>
                step.state == ZcashMigrationStepState.mined &&
                step.minedHeight! <= below,
          )
          .fold(0, (sum, step) => sum + step.denominationZatoshis);
      expect(spendable, greaterThanOrEqualTo(transferred.denominationZatoshis));
      expect(carol.info.cachedBalance.spendable, zec(spendable));
      // A wallet restored from Carol's phrase has no record of the
      // migration, and lists the transfer and the preparation as she does.
      final restored = await wallet(
        'carol-restored',
        mnemonic: await carol.getMnemonic(),
        restoreHeight: carol.info.restoreHeight,
      );
      await sync(restored);
      final seen = await row(restored, txid);
      expect(seen.type, TransactionType.sentToSelf);
      expect(received(seen), amount);
      expect(fee(seen), zec(zcash.zip318TransferFeeZatoshis));
      final preparedThere = await row(restored, prepared.txid!);
      final preparedHere = await row(carol, prepared.txid!);
      expect(preparedThere.type, TransactionType.sentToSelf);
      expect(preparedHere.type, TransactionType.sentToSelf);
      expect(received(preparedThere), received(preparedHere));
      expect(fee(preparedThere), zec(zcash.zip318PreparationFeeZatoshis));
      final dave = await wallet('dave');
      final paid = zec(transferred.denominationZatoshis ~/ 2);
      final sendTxid = (await carol.confirmSend(
        txData: await carol.prepareSend(
          txData: payment(await address(dave), paid),
        ),
      )).txid!;
      await chain.waitForMempool(sendTxid);
      await chain.mine(1);
      await sync(dave);
      expect(dave.info.cachedBalance.total, paid);

      // The rest waits for its blocks. Stopped, nothing more is built or
      // sent, and the rest stays in Orchard. A transaction that was sent,
      // as one whose block came during the syncs above, may still be
      // mined: the record keeps it until a block holds it.
      await carol.stopOrchardMigration();
      var stopped = (await carol.orchardMigration()).record;
      if (stopped != null) {
        expect(stopped.stopped, isTrue);
        expect(
          stopped.steps.map((step) => step.state),
          everyElement(
            isIn([ZcashMigrationStepState.sent, ZcashMigrationStepState.mined]),
          ),
        );
        await chain.mine(1);
        await sync(carol);
        stopped = (await carol.orchardMigration()).record;
      }
      expect(stopped, isNull);
    });
  }, timeout: _timeout);
}
