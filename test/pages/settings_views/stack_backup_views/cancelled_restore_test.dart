import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
import 'package:stackwallet/db/hive/db.dart';
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/exchange/response_objects/trade.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/address.dart';
import 'package:stackwallet/models/isar/models/contact_entry.dart';
import 'package:stackwallet/models/node_model.dart';
import 'package:stackwallet/models/stack_restoring_ui_state.dart';
import 'package:stackwallet/models/trade_wallet_lookup.dart';
import 'package:stackwallet/pages/settings_views/global_settings_view/stack_backup_views/helpers/restore_create_backup.dart';
import 'package:stackwallet/services/node_service.dart';
import 'package:stackwallet/services/shopinbit/shopinbit_service.dart';
import 'package:stackwallet/services/wallets.dart';
import 'package:stackwallet/utilities/flutter_secure_storage_interface.dart';
import 'package:stackwallet/utilities/prefs.dart';
import 'package:stackwallet/utilities/stack_file_system.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/wallet/impl/bitcoin_frost_wallet.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';

import '../../../support/app_databases.dart';
import '../../../support/create_wallet.dart';
import '../../../wallets/support/xelis_test_fakes.dart' show MemorySecrets;
import '../../send_view/support/fake_wallets.dart';

class _ShopInBit extends Fake implements ShopInBitService {}

class _Secrets extends Fake implements SecureStorageInterface {
  _Secrets({this.writes, this.failingReads = 0, this.failingDeletes = 0});

  final Future<void>? writes;
  int failingReads;
  int failingDeletes;

  final _firstWrite = Completer<void>();
  Future<void> get firstWrite => _firstWrite.future;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #write) {
      if (!_firstWrite.isCompleted) _firstWrite.complete();
      return Future<void>.value(writes);
    }
    if (invocation.memberName == #read && failingReads-- > 0) {
      return Future<String?>.error(StateError("storage locked"));
    }
    if (invocation.memberName == #delete && failingDeletes-- > 0) {
      return Future<void>.error(StateError("storage locked"));
    }
    return Future<String?>.value();
  }
}

class _Info extends TestWalletInfo {
  _Info(super.walletId, super.coin);

  void Function()? onVerified;

  @override
  Future<void> setMnemonicVerified({required Isar isar}) async =>
      onVerified?.call();

  @override
  Future<bool> isMnemonicVerified(Isar isar) async => true;
}

class _RestoringWallet extends FakeBitcoinWallet {
  _RestoringWallet(this.walletId, this.onCall);

  final Future<void> Function(String call) onCall;

  @override
  final String walletId;

  @override
  _Info get info => _info;
  late final _info = _Info(walletId, cryptoCurrency);

  @override
  Future<void> init() => onCall("init");

  @override
  Future<void> recover({required bool isRescan}) => onCall("recover");

  @override
  Future<Address?> getCurrentReceivingAddress() async => null;

  @override
  Future<void> exit() => onCall("exit");
}

class _FrostWallet extends FakeWallet<BitcoinFrost>
    implements BitcoinFrostWallet<BitcoinFrost> {
  _FrostWallet() : super(BitcoinFrost(CryptoCurrencyNetwork.main));

  Map<String, String?>? recovered;

  @override
  late final info = _Info("frost", cryptoCurrency);

  @override
  Future<void> init() async {}

  @override
  Future<void> recover({
    required bool isRescan,
    String? serializedKeys,
    String? multisigConfig,
  }) async => recovered = {"keys": serializedKeys, "config": multisigConfig};

  @override
  Future<Address?> getCurrentReceivingAddress() async => null;

  @override
  Future<void> exit() async {}
}

/// A multisig with one participant.
const _frostData = {
  "keys":
      "09000000736563703235366b3101000100010093619964ef67bb13f2b2d4c55cdd6b8d"
      "d4590e489793c4edba0e341bf1bd8fc60309773ec6f3297ae8ef7503a08424ac6ab4fb"
      "ac63812f927a0fb7b9eca6351f1c",
  "config":
      "AQAAAAAAAAB3AQABAAAAAAAAAAEAAAAAAAAAYbFo9se6Mun4bQfUNyrscoJ5XQ3ae2IZ"
      "Z8avqjcs4euR",
};

class _RestoredWallets extends StackRestoringUIState {
  _RestoredWallets(this.wallets);

  @override
  final List<Wallet> wallets;
}

/// Restores a wallet with [notes], and cancels the restore during
/// [cancelledCall]. The recovery fails with [error] if given. Returns the init,
/// recover and exit calls made until the restore ends. A call made while
/// another one runs is inside its parentheses.
Future<String> _restoreCalls({
  String? cancelledCall,
  Object? error,
  Object? notes,
}) async {
  final calls = StringBuffer();
  Future<bool>? cancellation;
  late final StackRestore restore;
  void cancelDuring(String call) {
    if (call == cancelledCall) cancellation = _cancel(restore);
  }

  restore = StackRestore(
    createWallet: createWalletWith(
      (walletInfo) => _RestoringWallet(walletInfo.walletId, (call) async {
        calls.write("$call(");
        cancelDuring(call);
        await pumpEventQueue();
        calls.write(")");
        if (call == "recover" && error != null) throw error;
      })..info.onVerified = () => cancelDuring("setMnemonicVerified"),
    ),
  );
  final wallet = {..._pair.first, "notes": notes};
  final isComplete = await _start(restore, await _backup(wallets: [wallet]));
  final callsAtEnd = "$calls";

  expect(isComplete, cancelledCall == null);
  expect(await cancellation, cancelledCall == null ? isNull : isTrue);
  return callsAtEnd;
}

/// Restoring it fails once the preferences and nodes are restored.
final _nameless = {
  "id": "nameless",
  "coinName": Bitcoin(CryptoCurrencyNetwork.main).identifier,
};

const _nodeId = "restored node";

final _node = Bitcoin(CryptoCurrencyNetwork.main)
    .defaultNode(isPrimary: false)
    .toMap();

final _defaultId = _node["id"] as String;

final _nodes = DB.instance.hive.box<NodeModel>(DB.boxNameNodeModels);

/// A backup whose currency is EUR, while the app is set to USD. [nodes] tells
/// for each id if it is a primary node.
Future<String> _backup({
  List<Object> wallets = const [],
  Map<String, bool> nodes = const {_nodeId: false},
}) async {
  final prefs = Prefs.instance;
  await prefs.init();
  prefs.currency = "EUR";
  final json = await SWB.createStackWalletJSON(secureStorage: _Secrets());
  prefs.currency = "USD";
  return jsonEncode({
    ...json,
    "nodes": [
      for (final MapEntry(:key, :value) in nodes.entries)
        {..._node, "id": key, "isPrimary": value, "password": "restored"},
    ],
    "wallets": wallets,
  });
}

bool get _isRestored {
  final hasNode = DB.instance.containsKey<NodeModel>(
    boxName: DB.boxNameNodeModels,
    key: _nodeId,
  );
  expect(Prefs.instance.currency, hasNode ? "EUR" : "USD");
  return hasNode;
}

/// Adds a contact, a node, a trade and a trade lookup, each with its own id.
Future<void> _addData(String name) async {
  final isar = MainDB.instance.isar;
  final contact = ContactEntry(
    name: name,
    addresses: [
      ContactAddressEntry()
        ..coinName = _node["coinName"] as String
        ..address = name
        ..label = name
        ..other = null,
    ],
    isFavorite: false,
    customId: "$name contact",
  );
  await isar.writeTxn(() => isar.contactEntrys.put(contact));
  final hive = DB.instance.hive;
  final node = NodeModel.fromStackBackup({..._node, "id": "$name node"});
  await _nodes.put(node.id, node);
  final trade = Trade.fromMap({
    for (final key
        in "uuid tradeId rateType direction payInCurrency payInAmount "
                "payInAddress payInNetwork payInExtraId payInTxid "
                "payOutCurrency payOutAmount payOutAddress payOutNetwork "
                "payOutExtraId payOutTxid refundAddress refundExtraId status "
                "exchangeName"
            .split(" "))
      key: "$name trade",
    "timestamp": "2026-12-28",
    "updatedAt": "2026-12-28",
  });
  await hive.box<Trade>(DB.boxNameTradesV2).put(trade.uuid, trade);
  final lookup = TradeWalletLookup(
    uuid: "$name lookup",
    txid: name,
    tradeId: name,
    walletIds: [],
  );
  await hive
      .box<TradeWalletLookup>(DB.boxNameTradeLookup)
      .put(lookup.uuid, lookup);
}

/// Whether the app holds each entry that [_addData] adds.
List<bool> _hasData(String name) {
  final hive = DB.instance.hive;
  return [
    MainDB.instance.getContactEntry(id: "$name contact") != null,
    _nodes.containsKey("$name node"),
    hive.box<Trade>(DB.boxNameTradesV2).containsKey("$name trade"),
    hive
        .box<TradeWalletLookup>(DB.boxNameTradeLookup)
        .containsKey("$name lookup"),
  ];
}

Future<void> _clearData() async {
  final isar = MainDB.instance.isar;
  await isar.writeTxn(isar.contactEntrys.clear);
  final hive = DB.instance.hive;
  await _nodes.clear();
  await hive.box<Trade>(DB.boxNameTradesV2).clear();
  await hive.box<TradeWalletLookup>(DB.boxNameTradeLookup).clear();
  await NodeService(secureStorageInterface: _Secrets()).updateDefaults();
}

Future<bool?> _start(
  StackRestore restore,
  String backup, {
  SecureStorageInterface? secrets,
  StackRestoringUIState? state,
}) => SWB.restoreStackWalletJSON(
  backup,
  state,
  secrets ?? _Secrets(),
  _ShopInBit(),
  restore: restore,
);

Future<bool> _cancel(StackRestore restore) =>
    SWB.cancelRestore(restore).timeout(const Duration(seconds: 5));

/// Starts a restore that waits at its first write to the secure storage for the
/// returned completer.
Future<(StackRestore, Future<bool?>, Completer<void>)> _heldRestore(
  String backup,
) async {
  final writes = Completer<void>();
  final secrets = _Secrets(writes: writes.future);
  final restore = StackRestore();
  final end = _start(restore, backup, secrets: secrets);
  await secrets.firstWrite;
  return (restore, end, writes);
}

Future<StackRestore> _failedRestore(
  String backup, {
  SecureStorageInterface? secrets,
}) async {
  final restore = StackRestore();
  await expectLater(
    _start(restore, backup, secrets: secrets),
    throwsA(isA<Error>()),
  );
  return restore;
}

const _firstId = "00000000-0000-1000-8000-000000000001";

final _pair = [
  for (final id in [_firstId, "00000000-0000-1000-8000-000000000002"])
    {
      "id": id,
      "name": id,
      "coinName": Ethereum(CryptoCurrencyNetwork.main).identifier,
      "mnemonic": "${"abandon " * 11}about",
    },
];

/// Returns the wallets restored until the cancellation.
Future<List<Wallet>> _cancelAtFirstWallet(
  String backup,
  SecureStorageInterface secrets,
) async {
  final restore = StackRestore();
  final state = StackRestoringUIState();
  Future<bool>? cancellation;
  state.addListener(() {
    if (state.wallets.isNotEmpty) cancellation ??= _cancel(restore);
  });
  final end = _start(restore, backup, secrets: secrets, state: state);
  expect(await end, isFalse);
  expect(await cancellation, isTrue);
  return state.wallets;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // On other platforms the wake lock needs a plugin that tests lack.
  final skip = !Platform.isLinux;

  setUpAll(() async {
    await openAppDatabases();
    Wallets.sharedInstance.mainDB = MainDB.instance;
  });

  setUp(() async {
    await _clearData();
    await DB.instance.hive
        .box<String>(DB.boxNameWalletsToDeleteOnStart)
        .clear();
    final isar = MainDB.instance.isar;
    await isar.writeTxn(isar.walletInfo.clear);
  });

  test("a restore cancelled at its start writes nothing", () async {
    final secrets = FakeSecureStorage();
    final restore = StackRestore();
    final end = _start(restore, await _backup(), secrets: secrets);

    expect(await _cancel(restore), isTrue);

    expect(await end, isFalse);
    expect(secrets.writes, 0);
  }, skip: skip);

  test("a restore cancelled while it runs is reverted", () async {
    final (restore, end, writes) = await _heldRestore(await _backup());

    final cancellation = _cancel(restore);
    writes.complete();

    expect(await end, isFalse);
    expect(await cancellation, isTrue);
    expect(_isRestored, isFalse);
  }, skip: skip);

  for (final (order, wallets) in [
    ("first", _pair),
    ("last", [_pair.first]),
  ]) {
    test("a restore cancelled during its $order wallet leaves no "
        "wallet", () async {
      final restored = await _cancelAtFirstWallet(
        await _backup(wallets: wallets),
        FakeSecureStorage(),
      );

      expect(restored, hasLength(1));
      expect(_isRestored, isFalse);
      expect(await MainDB.instance.isar.walletInfo.count(), 0);
    }, skip: skip);
  }

  for (final call in ["init", "setMnemonicVerified"]) {
    test("a restore cancelled during $call() of a wallet closes it without a "
        "recovery", () async {
      expect(await _restoreCalls(cancelledCall: call), "init()exit()");
    }, skip: skip);
  }

  for (final error in [null, StateError("no node")]) {
    final end = error == null ? "ended" : "failed";
    test("a wallet of a cancelled restore is closed once its recovery "
        "$end", () async {
      final calls = await _restoreCalls(cancelledCall: "recover", error: error);
      expect(calls, "init()recover()exit()");
    }, skip: skip);
  }

  test("a wallet whose notes are unreadable is closed without a "
      "recovery", () async {
    expect(await _restoreCalls(notes: 0), "init()exit()");
  }, skip: skip);

  test("the recovery of a FROST wallet gets its keys and "
      "configuration", () async {
    final wallet = _FrostWallet();
    final entry = {
      ..._pair.first,
      "coinName": wallet.info.coinName,
      "frostWalletData": jsonEncode(_frostData),
    };

    await _start(
      StackRestore(createWallet: createWalletWith((_) => wallet)),
      await _backup(wallets: [entry]),
    );

    expect(wallet.recovered, _frostData);
  }, skip: skip);

  test("a cancelled restore deletes its wallet, and the next restore of the "
      "backup uses another id", () async {
    final backup = await _backup(wallets: _pair);
    final secrets = FakeSecureStorage();

    final [first] = await _cancelAtFirstWallet(backup, secrets);
    final [again] = await _cancelAtFirstWallet(backup, secrets);

    final key = Wallet.mnemonicKey(walletId: first.walletId);
    expect(await secrets.read(key: key), isNull);
    expect(first.walletId, _firstId);
    expect(again.walletId, isNot(_firstId));
  }, skip: skip);

  test("a wallet whose deletion fails is left to the next start", () async {
    await _cancelAtFirstWallet(
      await _backup(wallets: _pair),
      MemorySecrets()
        ..failingDeleteKey = Wallet.mnemonicKey(walletId: _firstId),
    );

    expect(Wallets.pendingDeletionIds, {_firstId});
    expect(_isRestored, isFalse);
  }, skip: skip);

  test("a cancelled restore takes its wallet out of the trade "
      "lookups", () async {
    final lookups = DB.instance.hive.box<TradeWalletLookup>(
      DB.boxNameTradeLookup,
    );
    Future<void> saveLookup(List<String> walletIds) => lookups.put(
      "trade",
      TradeWalletLookup(
        uuid: "trade",
        txid: "",
        tradeId: "",
        walletIds: walletIds,
      ),
    );
    await saveLookup([_firstId]);
    final backup = await _backup(wallets: _pair);
    await saveLookup([]);

    await _cancelAtFirstWallet(backup, FakeSecureStorage());

    expect(lookups.get("trade")!.walletIds, isEmpty);
  }, skip: skip);

  test("a cancellation fails while a wallet can be neither deleted nor left "
      "to the next start, once the other wallets are deleted", () async {
    final unreadable = {..._pair.first, "id": "unreadable", "mnemonic": 0};
    final restore = await _failedRestore(
      await _backup(wallets: [..._pair, unreadable]),
    );
    final isar = MainDB.instance.isar;
    final infos = isar.walletInfo;
    expect(await infos.count(), 2);
    // A Xelis wallet whose folder cannot be deleted stays in the app.
    final info = WalletInfo.createNew(
      coin: Xelis(CryptoCurrencyNetwork.main),
      name: "restored",
      walletIdOverride: _firstId,
    );
    await isar.writeTxn(() => infos.putByWalletId(info));
    final root = await StackFileSystem.applicationRootDirectory();
    final xelis = await File("${root.path}/xelis").create();

    await expectLater(_cancel(restore), throwsA(isA<FileSystemException>()));
    expect(await infos.where().walletIdProperty().findAll(), [_firstId]);
    final ids = SWB.restoredWalletIds([_firstId], currentWalletIds: []);
    expect(ids[_firstId], isNot(_firstId));

    await xelis.delete();
    expect(await _cancel(restore), isTrue);
    expect(await infos.count(), 0);
  }, skip: skip);

  test("a cancelled restore keeps a wallet created meanwhile", () async {
    final (restore, end, writes) = await _heldRestore(await _backup());
    final info = WalletInfo.createNew(
      coin: Ethereum(CryptoCurrencyNetwork.main),
      name: "Created meanwhile",
    );
    await MainDB.instance.putWalletInfo(info);

    final cancellation = _cancel(restore);
    writes.complete();
    await end;
    await cancellation;

    expect(
      await MainDB.instance.isar.walletInfo.getByWalletId(info.walletId),
      isNotNull,
    );
  }, skip: skip);

  test("a restore keeps its wallets when another one, run meanwhile, is "
      "cancelled", () async {
    final backup = await _backup(wallets: _pair);
    final (_, end, writes) = await _heldRestore(backup);
    await _cancelAtFirstWallet(backup, FakeSecureStorage());

    writes.complete();
    expect(await end, isTrue);

    final ids = await MainDB.instance.isar.walletInfo
        .where()
        .walletIdProperty()
        .findAll();
    expect(ids, hasLength(2));
    expect(Wallets.pendingDeletionIds.intersection(ids.toSet()), isEmpty);
  }, skip: skip);

  for (final failingReads in [0, 1]) {
    test(
      "a failed restore is reverted by its cancellation, after $failingReads "
      "unreadable node passwords",
      () async {
        final restore = await _failedRestore(
          await _backup(wallets: [_nameless]),
          secrets: _Secrets(failingReads: failingReads),
        );
        expect(_isRestored, isTrue);

        expect(await _cancel(restore), isTrue);

        expect(_isRestored, isFalse);

        Prefs.instance.currency = "JPY";
        expect(await _cancel(restore), isTrue);
        expect(Prefs.instance.currency, "JPY");
      },
      skip: skip,
    );
  }

  test("a restore with nodes of unknown coin names can be "
      "cancelled", () async {
    final backup =
        jsonDecode(await _backup(wallets: [_nameless])) as Map<String, dynamic>;
    final nodes = backup["nodes"] as List;
    nodes.addAll([
      for (final name in ["other", "BTC"])
        {...nodes.first as Map, "id": name, "coinName": name},
    ]);
    // After an unreadable password the revert uses NodeService.delete(), which
    // rejects unknown coins.
    final restore = await _failedRestore(
      jsonEncode(backup),
      secrets: _Secrets(failingReads: 1),
    );
    expect(_isRestored, isTrue);

    expect(await _cancel(restore), isTrue);

    expect(_isRestored, isFalse);
  }, skip: skip);

  test("two cancellations at once share a failure and can be "
      "repeated", () async {
    final restore = await _failedRestore(
      await _backup(wallets: [_nameless]),
      secrets: _Secrets(failingDeletes: 1),
    );

    await Future.wait([
      for (var i = 0; i < 2; i++)
        expectLater(_cancel(restore), throwsStateError),
    ]);
    expect(await _cancel(restore), isTrue);

    expect(_isRestored, isFalse);
  }, skip: skip);

  test("a complete restore is kept by its cancellation", () async {
    final restore = StackRestore();
    expect(await _start(restore, await _backup(wallets: _pair)), isTrue);

    expect(await _cancel(restore), isFalse);

    expect(_isRestored, isTrue);
    expect(await MainDB.instance.isar.walletInfo.count(), 2);
  }, skip: skip);

  test("the cancellation of a restore that wrote nothing keeps the changes of "
      "a failed one", () async {
    await _failedRestore(await _backup(wallets: [_nameless]));
    final restore = await _failedRestore("{}");

    expect(await _cancel(restore), isTrue);

    expect(_isRestored, isTrue);
  }, skip: skip);

  test("a cancelled restore puts the data of the app back", () async {
    await _addData("restored");
    final backup = await _backup(wallets: [_nameless]);
    await _clearData();
    await _addData("own");
    final restore = await _failedRestore(backup);
    expect(_hasData("restored"), everyElement(isTrue));

    expect(await _cancel(restore), isTrue);

    expect(_hasData("restored"), everyElement(isFalse));
    expect(_hasData("own"), everyElement(isTrue));
  }, skip: skip);

  test("a cancelled restore deletes its node even if the coin has no "
      "other", () async {
    await _nodes.clear();
    final secrets = MemorySecrets();
    final restore = await _failedRestore(
      await _backup(wallets: [_nameless], nodes: {"5": true}),
      secrets: secrets,
    );
    expect(_nodes.keys, contains("5"));

    expect(await _cancel(restore), isTrue);

    expect(_nodes.keys, isNot(contains("5")));
    expect(secrets.values.keys, isNot(contains("5_nodePW")));
  }, skip: skip);

  for (final (ownNodes, restoredNodes, failingKey, failingDeleteKey) in [
    ({"1": true, _defaultId: false}, {"5": true}, null, null),
    ({"5": true, _defaultId: false}, {"1": true, "5": false}, null, null),
    ({"1": true}, {"1": false, _defaultId: true}, null, null),
    ({"1": false}, {"5": false}, null, null),
    ({"1": true}, {"1": false, "5": true}, "5_nodePW", null),
    ({"1": true}, {"1": false, "3": false, "5": true}, null, "5_nodePW"),
  ]) {
    test("a cancelled restore of the nodes $restoredNodes puts $ownNodes back, "
        "with the failing write $failingKey and the failing deletion "
        "$failingDeleteKey", () async {
      final secrets = MemorySecrets();
      await _nodes.delete(_defaultId);
      for (final MapEntry(:key, :value) in ownNodes.entries) {
        final node = {..._node, "id": key, "isPrimary": value};
        await _nodes.put(key, NodeModel.fromStackBackup(node));
        secrets.values["${key}_nodePW"] = "own";
      }
      Map<String, Object?> state() => {
        ...secrets.values,
        for (final node in _nodes.values) node.id: node.toMap(),
      };
      final before = state();
      secrets.failingKey = failingKey;
      final restore = await _failedRestore(
        await _backup(wallets: [_nameless], nodes: restoredNodes),
        secrets: secrets,
      );
      expect(state(), isNot(before));
      secrets.failingKey = null;
      if (failingDeleteKey != null) {
        secrets.failingDeleteKey = failingDeleteKey;
        await expectLater(_cancel(restore), throwsStateError);
        expect(_nodes.keys, containsAll(ownNodes.keys));
        secrets.failingDeleteKey = null;
      }

      expect(await _cancel(restore), isTrue);

      expect(state(), before);
    }, skip: skip);
  }

  test("a restore is complete before its wallets start", () async {
    final started = Completer<void>();
    final start = Completer<void>();
    final wallet = _RestoringWallet("restored", (call) async {
      if (call != "init") return;
      started.complete();
      await start.future;
    });
    addTearDown(
      () => Wallets.sharedInstance.deleteWallet(wallet.info, _Secrets()),
    );
    final restore = StackRestore();
    final end = _start(
      restore,
      await _backup(),
      state: _RestoredWallets([wallet]),
    );
    await started.future;

    final cancellation = _cancel(restore);
    start.completeError(StateError("no library"));

    expect(await end, isTrue);
    expect(await cancellation, isFalse);
    expect(_isRestored, isTrue);
  }, skip: skip);
}
