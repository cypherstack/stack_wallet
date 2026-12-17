import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/address.dart';
import 'package:stackwallet/models/isar/models/ethereum/eth_contract.dart';
import 'package:stackwallet/models/isar/models/solana/sol_contract.dart';
import 'package:stackwallet/models/node_model.dart';
import 'package:stackwallet/pages/wallets_view/sub_widgets/wallet_list_item.dart';
import 'package:stackwallet/pages_desktop_specific/my_stack_view/wallet_summary_table.dart';
import 'package:stackwallet/providers/db/main_db_provider.dart';
import 'package:stackwallet/providers/global/node_service_provider.dart';
import 'package:stackwallet/providers/global/wallets_provider.dart';
import 'package:stackwallet/services/node_service.dart';
import 'package:stackwallet/services/wallets.dart';
import 'package:stackwallet/utilities/flutter_secure_storage_interface.dart';
import 'package:stackwallet/utilities/prefs.dart';
import 'package:stackwallet/utilities/stack_file_system.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/providers/all_wallets_info_provider.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';

import '../pages/send_view/support/fake_wallets.dart';
import '../pages/send_view/support/send_view_harness.dart';

class OpeningPrefs extends HarnessPrefs {
  @override
  bool get useTor => false;
}

class TorPrefs extends OpeningPrefs {
  @override
  bool get useTor => true;
}

class TorlessWallet extends FakeXelisWallet {
  var inits = 0;

  @override
  Future<void> init() async => inits++;
}

/// Its primary node is reachable over clearnet only when [isClearnetEnabled].
class FakeNodeService extends ChangeNotifier implements NodeService {
  FakeNodeService({this.isClearnetEnabled = true});

  final bool isClearnetEnabled;

  @override
  NodeModel? getPrimaryNodeFor({required CryptoCurrency currency}) => NodeModel(
    host: "node.invalid",
    port: 443,
    name: "Test node",
    id: "node",
    useSSL: true,
    enabled: true,
    coinName: currency.identifier,
    isFailover: false,
    isDown: false,
    torEnabled: true,
    clearnetEnabled: isClearnetEnabled,
    isPrimary: true,
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeMainDB implements MainDB {
  @override
  SolContract? getSolContractSync(String tokenMint) =>
      tokenMint == testSolContract.address ? testSolContract : null;

  @override
  EthContract? getEthContractSync(String contractAddress) =>
      contractAddress == testEthContract.address ? testEthContract : null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A wallet that opens, but whose token wallets fail to initialize.
mixin FailingTokens<T extends CryptoCurrency> on FakeWallet<T> {
  Prefs get prefs => OpeningPrefs();

  NodeService get nodeService => FakeNodeService();

  SecureStorageInterface get secureStorageInterface => FakeSecureStorage();

  MainDB get mainDB => FakeMainDB();

  Future<void> init() async {}

  Future<void> checkSaveInitialReceivingAddress() async =>
      throw Exception("node unreachable");
}

class SolanaWalletOfFailingTokens = FakeSolanaWallet with FailingTokens;

/// A wallet whose token wallets initialize.
class SolanaWalletOfLoadingTokens extends SolanaWalletOfFailingTokens {
  @override
  MainDB get mainDB => _AddresslessDB();

  @override
  FilterOperation? get receivingAddressFilterOperation => null;

  @override
  Future<void> checkSaveInitialReceivingAddress() async {}

  @override
  void checkClient() {}
}

class _AddresslessDB extends FakeMainDB {
  @override
  Isar get isar => _AddresslessIsar();
}

class _AddresslessIsar implements Isar {
  @override
  IsarCollection<T> collection<T>() => _AddresslessCollection<T>();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _AddresslessCollection<T> implements IsarCollection<T> {
  @override
  dynamic noSuchMethod(Invocation invocation) => _AddresslessQuery();
}

class _AddresslessQuery implements Query<Address> {
  @override
  Future<Address?> findFirst() async => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class EthereumWalletOfFailingTokens = FakeEthereumWallet with FailingTokens;

class UnopenableWallet extends FakeBitcoinWallet {
  @override
  Future<void> init() async => throw Exception("node unreachable");
}

/// Opens the main database in the folder [setUpSendViews] made.
Future<void> openTestMainDB(List<CollectionSchema<dynamic>> schemas) async {
  final isar = await Isar.open(
    schemas,
    directory: (await StackFileSystem.applicationRootDirectory()).path,
    inspector: false,
  );
  addTearDown(isar.close);
  await MainDB.instance.initMainDB(mock: isar);
}

Future<void> pumpWalletOpener(
  WidgetTester tester, {
  required Wallet wallet,
  required bool desktop,
  required Widget view,
  List<Override> overrides = const [],
  RouteFactory? onGenerateRoute,
}) => pumpSendView(
  tester,
  wallet: wallet,
  desktop: desktop,
  view: view,
  onGenerateRoute: onGenerateRoute,
  prefs: OpeningPrefs(),
  overrides: [
    nodeServiceChangeNotifierProvider.overrideWithValue(FakeNodeService()),
    mainDBProvider.overrideWithValue(FakeMainDB()),
    ...overrides,
  ],
);

Widget coinRow(CryptoCurrency coin, {required bool desktop}) => desktop
    ? DesktopWalletSummaryRow(coin: coin, walletCount: 1)
    : WalletListItem(coin: coin, walletCount: 1);

double overlayAlpha(WidgetTester tester, Finder loading) => tester
    .widget<Container>(
      find.ancestor(of: loading, matching: find.byType(Container)),
    )
    .color!
    .a;

/// Lets a wallet open, then its token load under the overlay.
Future<void> pumpTokenLoad(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

/// Taps [opener], then closes the failure dialog. [screen] stays shown; it is
/// [opener] when left out.
Future<void> failTokenLoad(
  WidgetTester tester,
  Finder opener, {
  Finder? screen,
}) async {
  await tester.tap(opener);
  await pumpTokenLoad(tester);
  expect(find.text("Failed to load token data"), findsOneWidget);

  await tester.tap(find.text("OK"));
  await tester.pumpAndSettle();

  expect(find.text("Failed to load token data"), findsNothing);
  expect(screen ?? opener, findsOneWidget);
}

/// Every wallet of the app, those of [ids], failed to load.
class FailedWallets extends Fake implements Wallets {
  FailedWallets(this.ids);

  final Set<String> ids;

  @override
  Set<String> get failedWalletIds => ids;

  @override
  List<Wallet> get wallets => [];
}

/// Shows [view] in an app whose only wallet, [wallet], failed to load.
Future<void> pumpWithFailedWallet(
  WidgetTester tester, {
  required Wallet wallet,
  required bool desktop,
  required Widget view,
  RouteFactory? onGenerateRoute,
}) => pumpSendView(
  tester,
  wallet: wallet,
  desktop: desktop,
  view: view,
  onGenerateRoute: onGenerateRoute,
  overrides: [
    pWallets.overrideWithValue(FailedWallets({wallet.walletId})),
    pAllWalletsInfo.overrideWithValue([wallet.info]),
  ],
);
