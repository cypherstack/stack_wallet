// Drives ZcashWallet against a private regtest chain: a real zebrad and a
// real lightwalletd, started by this test. Run it with
// scripts/zcash_e2e_test.sh (see docs/building/testing.md).

import 'dart:io';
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
import 'package:stackwallet/models/isar/models/blockchain_data/v2/transaction_v2.dart';
import 'package:stackwallet/models/node_model.dart';
import 'package:stackwallet/services/node_service.dart';
import 'package:stackwallet/utilities/amount/amount.dart';
import 'package:stackwallet/utilities/logger.dart';
import 'package:stackwallet/utilities/prefs.dart';
import 'package:stackwallet/utilities/stack_file_system.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/models/tx_data.dart';
import 'package:stackwallet/wallets/wallet/impl/zcash_wallet.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_account_session.dart';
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

late ZcashRegtestChain chain;
late MemorySecrets secrets;
late Directory root;
final _open = <ZcashWallet>[];
var _sequence = 0;

/// The chain's lightwalletd as the only node there is.
class _Nodes extends Fake implements NodeService {
  @override
  NodeModel? getPrimaryNodeFor({required CryptoCurrency currency}) =>
      chain.node(_coin);
}

/// How many blocks each send of a wallet made here read to make the
/// witnesses of its notes.
final blocksReadForWitnesses = <int>[];

/// The wallet's own material, counted.
class _CountingMaterials implements ZcashIronwoodSpendMaterialProvider {
  const _CountingMaterials();

  @override
  Future<zcash.ZcashSpendMaterial> acquire({
    required ZcashSendPreparationRequest request,
    required List<zcash.ZcashScannedNote> candidates,
    required int anchorHeight,
  }) async {
    final material = await const ZcashNativeIronwoodSpendMaterialProvider()
        .acquire(
          request: request,
          candidates: candidates,
          anchorHeight: anchorHeight,
        );
    blocksReadForWitnesses.add(material.scan.scannedBlocks);
    return material;
  }
}

Amount zec(int zatoshis) =>
    Amount(rawValue: BigInt.from(zatoshis), fractionDigits: 8);

/// A wallet as the app makes it: a new one with a new recovery phrase, or one
/// restored from [mnemonic] that scans from [restoreHeight]. With [proxy],
/// it reaches the node through that SOCKS5 proxy, as it does through Tor's.
Future<ZcashWallet> wallet(
  String name, {
  String? mnemonic,
  int restoreHeight = 0,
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
    nodeService: _Nodes(),
    prefs: Prefs.instance,
    mnemonic: mnemonic ?? bip39.generateMnemonic(strength: 256),
    mnemonicPassphrase: '',
  ) as ZcashWallet;
  _open.add(wallet);
  // Two blocks at a time, so that the witnesses of a move are carried from
  // one scan into the next.
  wallet.configureSendService(
    const ZcashProductionWalletSendService(
      spendMaterialProvider: _CountingMaterials(),
      witnessChunkBlocks: 2,
    ),
  );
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
  if (restore) await wallet.recover(isRescan: false);
  return wallet;
}

/// Refreshes as the app does, then updates height, history and balance with
/// errors surfaced. The base refresh only logs them.
Future<void> sync(ZcashWallet wallet) async {
  await wallet.refresh();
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

/// A SOCKS5 proxy on a local port that connects to whatever host it is
/// asked for, and adds each `host:port` it was asked for to [asked].
Future<ServerSocket> socks5Proxy(List<String> asked) async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((client) {
    final buffer = BytesBuilder();
    Socket? upstream;
    var stage = 0;
    client.listen(
      (data) async {
        if (upstream case final upstream?) {
          upstream.add(data);
          return;
        }
        buffer.add(data);
        if (stage == 0) {
          // The greeting: version 5, one method, no authentication.
          if (buffer.length < 3) return;
          final greeting = buffer.takeBytes();
          buffer.add(greeting.sublist(3));
          stage = 1;
          client.add([5, 0]);
        }
        // CONNECT to a host name.
        final request = buffer.toBytes();
        if (stage != 1 || request.length < 5) return;
        final end = 5 + request[4];
        if (request.length < end + 2) return;
        stage = 2;
        final host = String.fromCharCodes(request.sublist(5, end));
        final port = request[end] << 8 | request[end + 1];
        asked.add('$host:$port');
        final connected = await Socket.connect(host, port);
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

void main() {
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
    chain = await ZcashRegtestChain.start(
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
    await chain.close();
    AppConfig.coinsOverride = null;
    try {
      await root.delete(recursive: true);
    } catch (_) {}
  });

  testWidgets('sync through a SOCKS5 proxy on a regtest chain', (tester) async {
    await tester.runAsync(() async {
      final asked = <String>[];
      final proxy = await socks5Proxy(asked);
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
      // proxy, which was given the node's name to resolve.
      final node = chain.node(_coin);
      expect(asked, isNotEmpty);
      expect(asked.toSet(), {'${node.host}:${node.port}'});
    });
  }, timeout: const Timeout(Duration(minutes: 5)));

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

      // A wallet restored from the phrase makes the witnesses of both notes
      // in one reading of the blocks since the older one. A send of it then
      // reads no block: the node's tree bears its witnesses out.
      final restored = await wallet(
        'carol-restored',
        mnemonic: await carol.getMnemonic(),
        restoreHeight: birthday,
      );
      await sync(restored);
      expect(restored.info.cachedBalance.spendable, everything);
      final sends = blocksReadForWitnesses.length;
      await restored.prepareSend(
        txData: payment(await address(dave), everything),
      );
      expect(blocksReadForWitnesses, hasLength(sends + 1));
      expect(blocksReadForWitnesses.last, 0);

      // A payment of the whole spendable balance spends every note, and its
      // fee comes out of the amount: the two actions every send has.
      final all = await carol.prepareSend(
        txData: payment(await address(dave), everything),
      );
      expect(all.fee, zec(10000));
      expect(all.recipients!.single.amount, everything - all.fee!);
      // Carol's syncs kept the witnesses of her notes, the first over the
      // blocks that followed it: her send read no block either, and the
      // node accepts its proof.
      expect(blocksReadForWitnesses, hasLength(sends + 2));
      expect(blocksReadForWitnesses.last, 0);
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

      // To a transparent address nothing is left to shield either, and the
      // fee counts the transparent output.
      final transparent = (await zcash.deriveAddress(
        seedHex: zcash.nativeMnemonicToSeed(await carol.getMnemonic()).seedHex,
        network: zcash.ZcashNetwork.regtest,
      )).transparentAddress!;
      final out = await dave.prepareSend(
        txData: payment(transparent, received),
      );
      expect(out.fee, zec(15000));
      expect(out.recipients!.single.amount, received - out.fee!);
      final outTxid = (await dave.confirmSend(txData: out)).txid!;
      await chain.waitForMempool(outTxid);
      await chain.mine(1);
      await sync(carol);
      await sync(dave);
      expect(dave.info.cachedBalance.total, zec(0));
      expect(sent(await row(dave, outTxid)), received - out.fee!);
      // Carol's transparent receiver holds it: counted, and not spendable.
      expect(carol.info.cachedBalance.total, received - out.fee!);
      expect(carol.info.cachedBalance.spendable, zec(0));
    });
  }, timeout: const Timeout(Duration(minutes: 15)));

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
      await expectLater(
        alice.prepareSend(txData: payment(await address(bob), zec(1000))),
        throwsA(anything),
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
      final prepared = await alice.prepareSend(
        txData: payment(await address(bob), zec(amount), memo: 'for bob'),
      );
      expect(
        await alice.estimateFeeFor(zec(amount), BigInt.zero),
        prepared.fee,
      );
      // The witness of the note was kept by the syncs since it was mined,
      // each over the blocks since the one before.
      expect(blocksReadForWitnesses.last, 0);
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
      // so a restored wallet shows it as part of the amount.
      final restoredSend = await row(restored, sendTxid);
      expect(restoredSend.type, TransactionType.outgoing);
      expect(sent(restoredSend), zec(amount + paidFee));
      expect(fee(restoredSend), zec(0));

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
        txData: payment(bobSapling, zec(amount ~/ 4)),
      );
      final saplingTxid = (await alice.confirmSend(txData: toSapling)).txid!;
      await chain.waitForMempool(saplingTxid);
      await chain.mine(1);
      await sync(bob);
      // Sapling funds count towards the total. A send spends Ironwood notes.
      expect(bob.info.cachedBalance.total, bobBefore.total + zec(amount ~/ 4));
      expect(bob.info.cachedBalance.spendable, bobBefore.spendable);
      expect(received(await row(bob, saplingTxid)), zec(amount ~/ 4));

      // Bob moves the Sapling funds to Ironwood, where a send can spend
      // them, once they are below the anchor of a move.
      expect((await bob.movableFunds())[ZcashMovablePool.sapling], zec(0));
      // Deep enough for the witness scan of the move to take three pieces.
      await chain.mine(zcashAnchorDepth + 4);
      await sync(bob);
      expect(
        (await bob.movableFunds())[ZcashMovablePool.sapling],
        zec(amount ~/ 4),
      );
      final fromSapling = await bob.prepareMoveToIronwood(
        ZcashMovablePool.sapling,
      );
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
    });
  }, timeout: const Timeout(Duration(minutes: 15)));

  testWidgets('Orchard funds move to Ironwood in scheduled transfers', (
    tester,
  ) async {
    await tester.runAsync(() async {
      // Orchard takes new funds below NU6.3 only: a chain of its own, where
      // NU6.3 comes after the first coinbase can be spent.
      for (final wallet in _open.reversed) {
        await wallet.exit();
      }
      _open.clear();
      await chain.close();
      chain = await ZcashRegtestChain.start(
        zebradPath: _zebrad,
        lightwalletdPath: _lightwalletd,
        nu63ActivationHeight: ZcashRegtestChain.coinbaseMaturity + 10,
      );
      const orchard = ZcashMovablePool.orchard;
      const transferFee =
          ZcashProductionWalletSendService.orchardTransferFeeZatoshis;

      final carol = await wallet('carol');
      final funding = await chain.fundOrchard(await address(carol));
      await chain.mine(1);
      expect(await chain.height(), lessThan(chain.nu63ActivationHeight));
      await sync(carol);
      // Orchard funds count towards the total. A send spends Ironwood notes.
      expect(carol.info.cachedBalance.total, zec(funding.zatoshis));
      expect(carol.info.cachedBalance.spendable, zec(0));

      // They move in the denominations of ZIP 318, one transaction each.
      final parts = ZcashProductionWalletSendService.orchardTransferParts(
        funding.zatoshis,
      );
      final total = zec(parts.fold(0, (sum, part) => sum + part));
      final before = await carol.orchardMigration();
      expect(before.transfersLeft, parts.length);
      expect(before.movable, total);
      expect((await carol.movableFunds())[orchard], total);
      expect(before.nextAmount, isNull);

      // The first is scheduled a random time after the second boundary of
      // 144 blocks above the note, and is refused until then.
      final scheduled = await carol.orchardMigration(schedule: true);
      final amount = scheduled.nextAmount!;
      final due = scheduled.nextHeight!;
      expect(parts, contains(amount.raw.toInt()));
      expect(due, inInclusiveRange(288, 288 + 576));
      expect(scheduled.nextIsDue, isFalse);
      await expectLater(
        carol.prepareMoveToIronwood(orchard),
        throwsA(isA<ZcashMoveException>()),
      );

      await chain.mine(due - await chain.height());
      await sync(carol);
      expect((await carol.orchardMigration()).nextIsDue, isTrue);
      final transfer = await carol.prepareMoveToIronwood(orchard);
      expect(transfer.recipients!.single.address, await address(carol));
      expect(transfer.recipients!.single.amount, amount);
      expect(transfer.fee, zec(transferFee));
      final txid = (await carol.confirmSend(txData: transfer)).txid!;
      await chain.waitForMempool(txid);

      // Until it is mined it can be handed to the node again, as the same
      // transaction. The node has it, which is not a failure.
      expect((await carol.orchardMigration()).nextWasSent, isTrue);
      final again = await carol.prepareMoveToIronwood(orchard);
      expect(again.txid, txid);
      await carol.confirmSend(txData: again);
      // It is listed as not confirmed.
      await sync(carol);
      final unmined = await row(carol, txid);
      expect(unmined.height, isNull);
      expect(unmined.type, TransactionType.sentToSelf);
      expect(received(unmined), amount);
      expect(fee(unmined), zec(transferFee));

      await chain.mine(1);
      await sync(carol);
      final mined = await row(carol, txid);
      expect(mined.height, isNotNull);
      expect(mined.type, TransactionType.sentToSelf);
      // What moved, without the change that went back to Orchard.
      expect(received(mined), amount);
      expect(fee(mined), zec(transferFee));
      expect(
        carol.info.cachedBalance.total,
        zec(funding.zatoshis - transferFee),
      );
      // The rest stays in Orchard, as the change of the transfer.
      final after = await carol.orchardMigration();
      expect(after.nextAmount, isNull);
      expect(after.transfersLeft, parts.length - 1);
      expect(after.movable, total - amount);

      // What moved can be spent once it is below the anchor of a send.
      await chain.mine(zcashAnchorDepth);
      await sync(carol);
      expect(carol.info.cachedBalance.spendable, amount);
      final dave = await wallet('dave');
      final paid = zec(amount.raw.toInt() ~/ 2);
      final sendTxid = (await carol.confirmSend(
        txData: await carol.prepareSend(
          txData: payment(await address(dave), paid),
        ),
      )).txid!;
      await chain.waitForMempool(sendTxid);
      await chain.mine(1);
      await sync(dave);
      expect(dave.info.cachedBalance.total, paid);

      // The next transfer is drawn from the change, and waits in turn.
      await sync(carol);
      final next = await carol.orchardMigration(schedule: true);
      expect(next.nextWasSent, isFalse);
      expect(next.nextIsDue, isFalse);
      expect(next.nextHeight, greaterThan(due + 144));
      expect(
        ZcashProductionWalletSendService.orchardTransferParts(
          funding.zatoshis - amount.raw.toInt() - transferFee,
        ),
        contains(next.nextAmount!.raw.toInt()),
      );
    });
  }, timeout: const Timeout(Duration(minutes: 25)));
}
