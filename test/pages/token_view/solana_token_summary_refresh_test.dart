import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
import 'package:mutex/mutex.dart';
import 'package:platform/platform.dart' as platform;
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/balance.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/v2/transaction_v2.dart';
import 'package:stackwallet/models/isar/models/ethereum/eth_contract.dart';
import 'package:stackwallet/models/isar/models/solana/sol_contract.dart';
import 'package:stackwallet/models/isar/stack_theme.dart';
import 'package:stackwallet/pages/token_view/sol_token_view.dart';
import 'package:stackwallet/pages/token_view/sub_widgets/token_summary_sol.dart';
import 'package:stackwallet/pages/wallet_view/sub_widgets/wallet_refresh_button.dart';
import 'package:stackwallet/pages_desktop_specific/my_stack_view/wallet_view/sub_widgets/desktop_wallet_summary.dart';
import 'package:stackwallet/providers/db/main_db_provider.dart';
import 'package:stackwallet/providers/global/prefs_provider.dart';
import 'package:stackwallet/providers/global/price_provider.dart';
import 'package:stackwallet/providers/global/wallets_provider.dart';
import 'package:stackwallet/services/event_bus/events/global/wallet_sync_status_changed_event.dart';
import 'package:stackwallet/services/event_bus/global_event_bus.dart';
import 'package:stackwallet/services/price_service.dart';
import 'package:stackwallet/services/wallets.dart';
import 'package:stackwallet/themes/coin_icon_provider.dart';
import 'package:stackwallet/themes/stack_colors.dart';
import 'package:stackwallet/themes/theme_providers.dart';
import 'package:stackwallet/utilities/amount/amount_formatter.dart';
import 'package:stackwallet/utilities/amount/amount_unit.dart';
import 'package:stackwallet/utilities/default_eth_tokens.dart';
import 'package:stackwallet/utilities/prefs.dart';
import 'package:stackwallet/utilities/stack_file_system.dart';
import 'package:stackwallet/utilities/util.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/isar/providers/eth/current_token_wallet_provider.dart';
import 'package:stackwallet/wallets/isar/providers/eth/token_balance_provider.dart';
import 'package:stackwallet/wallets/isar/providers/solana/current_sol_token_wallet_provider.dart';
import 'package:stackwallet/wallets/isar/providers/solana/sol_token_balance_provider.dart';
import 'package:stackwallet/wallets/isar/providers/wallet_info_provider.dart';
import 'package:stackwallet/wallets/wallet/impl/ethereum_wallet.dart';
import 'package:stackwallet/wallets/wallet/impl/solana_wallet.dart';
import 'package:stackwallet/wallets/wallet/impl/sub_wallets/eth_token_wallet.dart';
import 'package:stackwallet/wallets/wallet/impl/sub_wallets/solana_token_wallet.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';
import 'package:stackwallet/widgets/animated_widgets/rotating_arrows.dart';

import '../../sample_data/theme_json.dart';
import '../../wallets/support/xelis_test_fakes.dart';

class _UsdcWallet extends Fake implements SolanaTokenWallet {
  @override
  String get walletId => 'sol-wallet';
  @override
  final solContract = SolContract(
    address: 'EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v',
    name: 'USD Coin',
    symbol: 'USDC',
    decimals: 6,
  );
  @override
  String get tokenMint => solContract.address;
  @override
  String get tokenSymbol => solContract.symbol;
  @override
  int get tokenDecimals => solContract.decimals;
  @override
  final refreshMutex = Mutex();

  final List<Completer<void>> pendingCalls = [];
  int refreshes = 0;

  @override
  Future<void> refresh() {
    return refreshMutex.protect(() {
      refreshes++;
      final completer = Completer<void>();
      pendingCalls.add(completer);
      return completer.future;
    });
  }
}

class _TestSolParentWallet extends Fake implements SolanaWallet {
  @override
  String get walletId => 'sol-wallet';

  @override
  Solana get cryptoCurrency => Solana(CryptoCurrencyNetwork.main);

  @override
  final refreshMutex = Mutex();

  int refreshes = 0;
  bool emitSyncEvents = true;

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
      GlobalEventBus.instance.fire(
        WalletSyncStatusChangedEvent(
          WalletSyncStatus.synced,
          walletId,
          cryptoCurrency,
        ),
      );
    }
  }
}

class _RealTestTokenWallet extends SolanaTokenWallet {
  _RealTestTokenWallet(SolanaWallet parentSolanaWallet)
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
  final transactionGates = <Completer<void>>[];
  int balanceUpdates = 0;
  int transactionUpdates = 0;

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
    while (balanceGates.length <= index) {
      balanceGates.add(Completer<void>());
    }
    await balanceGates[index].future;
  }

  @override
  Future<void> updateTransactions() async {
    final index = transactionUpdates++;
    while (transactionGates.length <= index) {
      transactionGates.add(Completer<void>());
    }
    await transactionGates[index].future;
  }
}

class _RoutingWallet extends Fake implements Wallet {
  _RoutingWallet(this.walletId);

  @override
  final String walletId;
  @override
  final refreshMutex = Mutex();
  int refreshes = 0;

  @override
  Future<void> refresh() async {
    refreshes++;
  }
}

class _RoutingSolWallet extends Fake implements SolanaTokenWallet {
  _RoutingSolWallet({required this.walletId, required String mint})
    : solContract = SolContract(
        address: mint,
        name: 'USD Coin',
        symbol: 'USDC',
        decimals: 6,
      );

  @override
  final String walletId;
  @override
  final SolContract solContract;
  @override
  String get tokenMint => solContract.address;
  @override
  final refreshMutex = Mutex();
  int refreshes = 0;

  @override
  Future<void> refresh() async {
    refreshes++;
  }
}

class _RoutingEthWallet extends Fake implements EthTokenWallet {
  _RoutingEthWallet({required this.walletId, required String address})
    : tokenContract = EthContract(
        address: address,
        name: 'USD Coin',
        symbol: 'USDC',
        decimals: 6,
        type: EthContractType.erc20,
      );

  @override
  final String walletId;
  @override
  final EthContract tokenContract;
  @override
  final refreshMutex = Mutex();
  int refreshes = 0;

  @override
  Future<void> refresh() async {
    refreshes++;
  }
}

class _RoutingWallets extends Fake implements Wallets {
  _RoutingWallets(this.byId);

  final Map<String, Wallet> byId;

  @override
  Wallet getWallet(String walletId) => byId[walletId]!;
}

class _FakeTxV2Query extends Fake implements Query<TransactionV2> {
  @override
  Stream<List<TransactionV2>> watch({bool fireImmediately = false}) =>
      const Stream<List<TransactionV2>>.empty();

  @override
  Future<List<TransactionV2>> findAll() async => const <TransactionV2>[];
}

class _FakeTxV2Collection extends Fake
    implements IsarCollection<TransactionV2> {
  @override
  Query<R> buildQuery<R>({
    List<WhereClause> whereClauses = const [],
    bool whereDistinct = false,
    Sort whereSort = Sort.asc,
    FilterOperation? filter,
    List<SortProperty> sortBy = const [],
    List<DistinctProperty> distinctBy = const [],
    int? offset,
    int? limit,
    String? property,
  }) {
    return _FakeTxV2Query() as Query<R>;
  }
}

class _FakeIsar extends Fake implements Isar {
  @override
  IsarCollection<T> collection<T>() =>
      _FakeTxV2Collection() as IsarCollection<T>;
}

class _FakeMainDB extends Fake implements MainDB {
  @override
  final Isar isar = _FakeIsar();
}

Future<void> _pumpRefreshButton(
  WidgetTester tester, {
  required String walletId,
  required _RoutingWallet baseWallet,
  String? tokenAddress,
  SolanaTokenWallet? solWallet,
  EthTokenWallet? ethWallet,
  WalletSyncStatus initialSyncStatus = WalletSyncStatus.synced,
}) async {
  final theme = StackTheme.fromJson(json: lightThemeJsonMap);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        pWallets.overrideWithValue(
          _RoutingWallets({baseWallet.walletId: baseWallet}),
        ),
        pCurrentSolanaTokenWallet.overrideWithValue(solWallet),
        pCurrentTokenWallet.overrideWithValue(ethWallet),
      ],
      child: MaterialApp(
        theme: ThemeData(extensions: [StackColors.fromStackColorTheme(theme)]),
        home: Scaffold(
          body: WalletRefreshButton(
            walletId: walletId,
            initialSyncStatus: initialSyncStatus,
            tokenContractAddress: tokenAddress,
          ),
        ),
      ),
    ),
  );
}

Future<void> _pumpTokenSummary(
  WidgetTester tester, {
  required bool desktop,
  required SolanaTokenWallet wallet,
  WalletSyncStatus initialSyncStatus = WalletSyncStatus.synced,
}) async {
  final oldThemeDir = StackFileSystem.themesDir;
  StackFileSystem.themesDir = Directory('test/sample_data').absolute;
  final oldPlatform = Util.layoutPlatform;
  Util.layoutPlatform = platform.FakePlatform(
    operatingSystem: desktop ? 'linux' : 'android',
  );
  addTearDown(() {
    StackFileSystem.themesDir = oldThemeDir;
    Util.layoutPlatform = oldPlatform;
  });

  final coin = Solana(CryptoCurrencyNetwork.main);
  final theme = StackTheme.fromJson(json: lightThemeJsonMap);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        pWalletCoin(wallet.walletId).overrideWithValue(coin),
        pAmountUnit(coin).overrideWithValue(AmountUnit.normal),
        pMaxDecimals(coin).overrideWithValue(coin.fractionDigits),
        priceAnd24hChangeNotifierProvider.overrideWithValue(
          PriceService('USD'),
        ),
        pCurrentSolanaTokenWallet.overrideWithValue(wallet),
        pWalletName(wallet.walletId).overrideWithValue('Solana'),
        pSolanaTokenBalance((
          walletId: wallet.walletId,
          tokenMint: wallet.tokenMint,
        )).overrideWithValue(
          Balance.zeroWith(fractionDigits: wallet.tokenDecimals),
        ),
        prefsChangeNotifierProvider.overrideWithValue(ConfirmationPrefs()),
      ],
      child: MaterialApp(
        theme: ThemeData(extensions: [StackColors.fromStackColorTheme(theme)]),
        home: Scaffold(
          body: desktop
              ? DesktopWalletSummary(
                  walletId: wallet.walletId,
                  isToken: true,
                  initialSyncStatus: initialSyncStatus,
                )
              : SolanaTokenSummary(
                  walletId: wallet.walletId,
                  tokenMint: wallet.tokenMint,
                  initialSyncStatus: initialSyncStatus,
                ),
        ),
      ),
    ),
  );
}

bool _isSpinning(WidgetTester tester) {
  return tester
      .widget<RotatingArrows>(find.byType(RotatingArrows))
      .spinByDefault;
}

class _TestEthParentWallet extends Fake implements EthereumWallet {
  @override
  String get walletId => 'eth-wallet';

  @override
  Ethereum get cryptoCurrency => Ethereum(CryptoCurrencyNetwork.main);

  @override
  final refreshMutex = Mutex();

  final List<Completer<void>> pendingRefreshes = [];
  int refreshes = 0;

  @override
  Future<void> refresh() async {
    refreshes++;
    GlobalEventBus.instance.fire(
      WalletSyncStatusChangedEvent(
        WalletSyncStatus.syncing,
        walletId,
        cryptoCurrency,
      ),
    );
    final gate = Completer<void>();
    pendingRefreshes.add(gate);
    await gate.future;
    GlobalEventBus.instance.fire(
      WalletSyncStatusChangedEvent(
        WalletSyncStatus.synced,
        walletId,
        cryptoCurrency,
      ),
    );
  }
}

class _RealTestEthTokenWallet extends EthTokenWallet {
  _RealTestEthTokenWallet(EthereumWallet ethWallet)
    : super(ethWallet, DefaultTokens.rsFiro) {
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

  final balanceGates = <Completer<void>>[];
  final transactionGates = <Completer<void>>[];
  int balanceUpdates = 0;
  int transactionUpdates = 0;

  @override
  Future<void> checkSaveInitialReceivingAddress() async {}

  @override
  Future<void> updateChainHeight() async {}

  @override
  Future<bool> updateUTXOs() async => false;

  @override
  Future<void> updateBalance() async {
    final index = balanceUpdates++;
    while (balanceGates.length <= index) {
      balanceGates.add(Completer<void>());
    }
    await balanceGates[index].future;
  }

  @override
  Future<void> updateTransactions() async {
    final index = transactionUpdates++;
    while (transactionGates.length <= index) {
      transactionGates.add(Completer<void>());
    }
    await transactionGates[index].future;
  }
}

void main() {
  for (final desktop in [false, true]) {
    final layout = desktop ? 'desktop' : 'mobile';

    testWidgets('$layout Solana USDC summary refreshes its token wallet', (
      tester,
    ) async {
      final wallet = _UsdcWallet();
      await _pumpTokenSummary(tester, desktop: desktop, wallet: wallet);

      final button = find.byType(WalletRefreshButton);
      expect(_isSpinning(tester), isFalse);

      await tester.tap(button);
      await tester.pump();
      expect(_isSpinning(tester), isTrue);

      await tester.tap(button);
      expect(wallet.refreshes, 1);

      wallet.pendingCalls.first.complete();
      await tester.pump();
      expect(_isSpinning(tester), isFalse);

      await tester.tap(button);
      await tester.pump();
      expect(wallet.refreshes, 2);
      expect(_isSpinning(tester), isTrue);

      wallet.pendingCalls.last.complete();
      await tester.pump();
      expect(_isSpinning(tester), isFalse);
    });

    testWidgets(
      '$layout tapping while token lock is held spins, queues, and stops',
      (tester) async {
        final parent = _TestSolParentWallet();
        final wallet = _RealTestTokenWallet(parent);
        wallet.balanceGates.addAll([Completer<void>(), Completer<void>()]);
        wallet.transactionGates.addAll([Completer<void>(), Completer<void>()]);

        final initialRefresh = wallet.refresh();
        await _pumpTokenSummary(
          tester,
          desktop: desktop,
          wallet: wallet,
          initialSyncStatus: WalletSyncStatus.synced,
        );
        await tester.pump();

        expect(wallet.refreshMutex.isLocked, isTrue);
        expect(wallet.balanceUpdates, 1);
        expect(_isSpinning(tester), isTrue);

        final button = find.byType(WalletRefreshButton);
        await tester.tap(button);
        await tester.pump();
        expect(_isSpinning(tester), isTrue);
        expect(wallet.balanceUpdates, 1);

        // Second tap while the button is already awaiting is ignored.
        await tester.tap(button);
        await tester.pump();

        wallet.completePass(0);
        await initialRefresh;
        await tester.pump();
        await tester.pump();

        expect(_isSpinning(tester), isTrue);
        expect(wallet.balanceUpdates, 2);
        expect(wallet.transactionUpdates, 1);

        wallet.completePass(1);
        await tester.pump();
        await tester.pump();

        expect(_isSpinning(tester), isFalse);
        expect(wallet.transactionUpdates, 2);
        expect(wallet.refreshMutex.isLocked, isFalse);
      },
    );

    testWidgets(
      '$layout Solana token arrows keep spinning after parent SOL synced',
      (tester) async {
        final parent = _TestSolParentWallet();
        final wallet = _RealTestTokenWallet(parent);
        wallet.balanceGates.add(Completer<void>());
        wallet.transactionGates.add(Completer<void>());

        await _pumpTokenSummary(
          tester,
          desktop: desktop,
          wallet: wallet,
          initialSyncStatus: WalletSyncStatus.synced,
        );

        await tester.tap(find.byType(WalletRefreshButton));
        await tester.pump();
        await tester.pump();

        // Parent already emitted synced before updateBalance finished.
        expect(parent.refreshes, 1);
        expect(wallet.balanceUpdates, 1);
        expect(_isSpinning(tester), isTrue);

        wallet.completePass(0);
        await tester.pump();
        await tester.pump();

        expect(_isSpinning(tester), isFalse);
      },
    );

    testWidgets(
      '$layout queued post-send refresh keeps arrows spinning until pass 2',
      (tester) async {
        final parent = _TestSolParentWallet();
        final wallet = _RealTestTokenWallet(parent);
        wallet.balanceGates.addAll([Completer<void>(), Completer<void>()]);
        wallet.transactionGates.addAll([Completer<void>(), Completer<void>()]);

        await _pumpTokenSummary(
          tester,
          desktop: desktop,
          wallet: wallet,
          initialSyncStatus: WalletSyncStatus.synced,
        );

        await tester.tap(find.byType(WalletRefreshButton));
        await tester.pump();
        await tester.pump();
        expect(wallet.balanceUpdates, 1);
        expect(_isSpinning(tester), isTrue);

        final postSendRefresh = wallet.refresh();
        wallet.completePass(0);
        await tester.pump();
        await tester.pump();

        expect(_isSpinning(tester), isTrue);
        expect(wallet.balanceUpdates, 2);

        wallet.completePass(1);
        await postSendRefresh;
        await tester.pump();
        await tester.pump();

        expect(_isSpinning(tester), isFalse);
        expect(wallet.transactionUpdates, 2);
      },
    );
  }

  testWidgets(
    'SolTokenView refreshes on open and spins independently of parent SOL lock',
    (tester) async {
      final oldThemeDir = StackFileSystem.themesDir;
      StackFileSystem.themesDir = Directory('test/sample_data').absolute;
      final oldPlatform = Util.layoutPlatform;
      Util.layoutPlatform = platform.FakePlatform(operatingSystem: 'android');
      addTearDown(() {
        StackFileSystem.themesDir = oldThemeDir;
        Util.layoutPlatform = oldPlatform;
      });

      final parent = _TestSolParentWallet();
      final wallet = _RealTestTokenWallet(parent);
      wallet.balanceGates.add(Completer<void>());
      wallet.transactionGates.add(Completer<void>());
      expect(parent.refreshMutex.isLocked, isFalse);

      final theme = StackTheme.fromJson(json: lightThemeJsonMap);
      final coin = Solana(CryptoCurrencyNetwork.main);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            pWallets.overrideWithValue(
              _RoutingWallets({parent.walletId: parent}),
            ),
            mainDBProvider.overrideWithValue(_FakeMainDB()),
            themeProvider.overrideWithProvider(StateProvider((ref) => theme)),
            coinIconProvider(coin).overrideWithValue(
              File('test/sample_data/light/assets/dummy.svg').absolute.path,
            ),
            pWalletCoin(wallet.walletId).overrideWithValue(coin),
            pAmountUnit(coin).overrideWithValue(AmountUnit.normal),
            pMaxDecimals(coin).overrideWithValue(coin.fractionDigits),
            priceAnd24hChangeNotifierProvider.overrideWithValue(
              PriceService('USD'),
            ),
            pCurrentSolanaTokenWallet.overrideWithValue(wallet),
            pWalletName(wallet.walletId).overrideWithValue('Solana'),
            pSolanaTokenBalance((
              walletId: wallet.walletId,
              tokenMint: wallet.tokenMint,
            )).overrideWithValue(
              Balance.zeroWith(fractionDigits: wallet.tokenDecimals),
            ),
            prefsChangeNotifierProvider.overrideWithValue(ConfirmationPrefs()),
          ],
          child: MaterialApp(
            theme: ThemeData(
              extensions: [StackColors.fromStackColorTheme(theme)],
            ),
            home: SolTokenView(walletId: wallet.walletId),
          ),
        ),
      );

      await tester.pump();
      await tester.pump();

      expect(wallet.refreshMutex.isLocked, isTrue);
      expect(parent.refreshes, 1);
      expect(wallet.balanceUpdates, 1);
      expect(_isSpinning(tester), isTrue);

      wallet.completePass(0);
      await tester.pump();
      await tester.pump();

      expect(wallet.refreshMutex.isLocked, isFalse);
      expect(wallet.transactionUpdates, 1);
      expect(_isSpinning(tester), isFalse);
    },
  );

  testWidgets('base wallet refresh button ignores token sync status events', (
    tester,
  ) async {
    final base = _RoutingWallet('wallet-a');
    await _pumpRefreshButton(
      tester,
      walletId: base.walletId,
      baseWallet: base,
      initialSyncStatus: WalletSyncStatus.synced,
    );

    expect(_isSpinning(tester), isFalse);

    GlobalEventBus.instance.fire(
      TokenWalletSyncStatusChangedEvent(
        WalletSyncStatus.syncing,
        base.walletId,
        'EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v',
        Solana(CryptoCurrencyNetwork.main),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(_isSpinning(tester), isFalse);

    GlobalEventBus.instance.fire(
      WalletSyncStatusChangedEvent(
        WalletSyncStatus.syncing,
        base.walletId,
        Solana(CryptoCurrencyNetwork.main),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(_isSpinning(tester), isTrue);

    GlobalEventBus.instance.fire(
      WalletSyncStatusChangedEvent(
        WalletSyncStatus.synced,
        base.walletId,
        Solana(CryptoCurrencyNetwork.main),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(_isSpinning(tester), isFalse);
  });

  testWidgets('Ethereum token refresh button isolates token sync events', (
    tester,
  ) async {
    const address = '0xA0b86991c6218b36c1d19d4a2e9eb0ce3606eb48';
    const otherAddress = '0xdAC17F958D2ee523a2206206994597C13D831ec7';
    final base = _RoutingWallet('wallet-a');
    final token = _RoutingEthWallet(walletId: base.walletId, address: address);
    await _pumpRefreshButton(
      tester,
      walletId: base.walletId,
      baseWallet: base,
      tokenAddress: address,
      ethWallet: token,
      initialSyncStatus: WalletSyncStatus.synced,
    );

    expect(_isSpinning(tester), isFalse);

    GlobalEventBus.instance.fire(
      WalletSyncStatusChangedEvent(
        WalletSyncStatus.syncing,
        base.walletId,
        Ethereum(CryptoCurrencyNetwork.main),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(_isSpinning(tester), isFalse);

    GlobalEventBus.instance.fire(
      TokenWalletSyncStatusChangedEvent(
        WalletSyncStatus.syncing,
        base.walletId,
        otherAddress,
        Ethereum(CryptoCurrencyNetwork.main),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(_isSpinning(tester), isFalse);

    GlobalEventBus.instance.fire(
      TokenWalletSyncStatusChangedEvent(
        WalletSyncStatus.syncing,
        base.walletId,
        address,
        Ethereum(CryptoCurrencyNetwork.main),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(_isSpinning(tester), isTrue);

    GlobalEventBus.instance.fire(
      TokenWalletSyncStatusChangedEvent(
        WalletSyncStatus.synced,
        base.walletId,
        address,
        Ethereum(CryptoCurrencyNetwork.main),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(_isSpinning(tester), isFalse);
  });

  testWidgets('stale Solana wallet ID does not refresh either wallet', (
    tester,
  ) async {
    const mint = 'EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v';
    final base = _RoutingWallet('wallet-a');
    final staleToken = _RoutingSolWallet(walletId: 'wallet-b', mint: mint);
    await _pumpRefreshButton(
      tester,
      walletId: base.walletId,
      baseWallet: base,
      tokenAddress: mint,
      solWallet: staleToken,
    );

    await tester.tap(find.byType(WalletRefreshButton));

    expect(base.refreshes, 0);
    expect(staleToken.refreshes, 0);
  });

  testWidgets('base refresh ignores a leftover Solana token wallet', (
    tester,
  ) async {
    final base = _RoutingWallet('wallet-a');
    final token = _RoutingSolWallet(
      walletId: base.walletId,
      mint: 'EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v',
    );
    await _pumpRefreshButton(
      tester,
      walletId: base.walletId,
      baseWallet: base,
      solWallet: token,
    );

    await tester.tap(find.byType(WalletRefreshButton));

    expect(base.refreshes, 1);
    expect(token.refreshes, 0);
  });

  testWidgets('mismatched Solana mint does not refresh', (tester) async {
    final base = _RoutingWallet('wallet-a');
    final token = _RoutingSolWallet(
      walletId: base.walletId,
      mint: 'EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v',
    );
    await _pumpRefreshButton(
      tester,
      walletId: base.walletId,
      baseWallet: base,
      tokenAddress: 'Es9vMFrzaCERmJfrF4H2FYD4KCoNkY11McCe8BenwNYB',
      solWallet: token,
    );

    await tester.tap(find.byType(WalletRefreshButton));

    expect(token.refreshes, 0);
    expect(base.refreshes, 0);
  });

  testWidgets('matching Ethereum wallet and contract refreshes', (
    tester,
  ) async {
    const address = '0xA0b86991c6218b36c1d19d4a2e9eb0ce3606eb48';
    final base = _RoutingWallet('wallet-a');
    final token = _RoutingEthWallet(walletId: base.walletId, address: address);
    await _pumpRefreshButton(
      tester,
      walletId: base.walletId,
      baseWallet: base,
      tokenAddress: address,
      ethWallet: token,
    );

    await tester.tap(find.byType(WalletRefreshButton));

    expect(token.refreshes, 1);
    expect(base.refreshes, 0);
  });

  testWidgets('mismatched Ethereum contract does not refresh', (tester) async {
    final base = _RoutingWallet('wallet-a');
    final token = _RoutingEthWallet(
      walletId: base.walletId,
      address: '0xA0b86991c6218b36c1d19d4a2e9eb0ce3606eb48',
    );
    await _pumpRefreshButton(
      tester,
      walletId: base.walletId,
      baseWallet: base,
      tokenAddress: '0xdAC17F958D2ee523a2206206994597C13D831ec7',
      ethWallet: token,
    );

    await tester.tap(find.byType(WalletRefreshButton));

    expect(token.refreshes, 0);
    expect(base.refreshes, 0);
  });

  testWidgets('only the token provider matching both route values refreshes', (
    tester,
  ) async {
    const address = '0xA0b86991c6218b36c1d19d4a2e9eb0ce3606eb48';
    final base = _RoutingWallet('wallet-a');
    final sol = _RoutingSolWallet(
      walletId: 'wallet-b',
      mint: 'EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v',
    );
    final eth = _RoutingEthWallet(walletId: base.walletId, address: address);
    await _pumpRefreshButton(
      tester,
      walletId: base.walletId,
      baseWallet: base,
      tokenAddress: address,
      solWallet: sol,
      ethWallet: eth,
    );

    await tester.tap(find.byType(WalletRefreshButton));

    expect(eth.refreshes, 1);
    expect(sol.refreshes, 0);
    expect(base.refreshes, 0);
  });

  testWidgets(
    'desktop ETH token summary spins through parent refresh and token update',
    (tester) async {
      final oldThemeDir = StackFileSystem.themesDir;
      StackFileSystem.themesDir = Directory('test/sample_data').absolute;
      final oldPlatform = Util.layoutPlatform;
      Util.layoutPlatform = platform.FakePlatform(operatingSystem: 'linux');
      addTearDown(() {
        StackFileSystem.themesDir = oldThemeDir;
        Util.layoutPlatform = oldPlatform;
      });

      final parent = _TestEthParentWallet();
      final wallet = _RealTestEthTokenWallet(parent);
      wallet.balanceGates.add(Completer<void>());
      wallet.transactionGates.add(Completer<void>());

      final refreshFuture = wallet.refresh();
      final initialSyncStatus = wallet.refreshMutex.isLocked
          ? WalletSyncStatus.syncing
          : WalletSyncStatus.synced;
      expect(initialSyncStatus, WalletSyncStatus.syncing);

      final coin = Ethereum(CryptoCurrencyNetwork.main);
      final theme = StackTheme.fromJson(json: lightThemeJsonMap);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            pWallets.overrideWithValue(
              _RoutingWallets({parent.walletId: parent}),
            ),
            pWalletCoin(wallet.walletId).overrideWithValue(coin),
            pAmountUnit(coin).overrideWithValue(AmountUnit.normal),
            pMaxDecimals(coin).overrideWithValue(coin.fractionDigits),
            priceAnd24hChangeNotifierProvider.overrideWithValue(
              PriceService('USD'),
            ),
            pCurrentTokenWallet.overrideWithValue(wallet),
            pWalletName(wallet.walletId).overrideWithValue('Ethereum'),
            pTokenBalance((
              walletId: wallet.walletId,
              contractAddress: wallet.tokenContract.address,
            )).overrideWithValue(
              Balance.zeroWith(fractionDigits: wallet.tokenContract.decimals),
            ),
            prefsChangeNotifierProvider.overrideWithValue(ConfirmationPrefs()),
          ],
          child: MaterialApp(
            theme: ThemeData(
              extensions: [StackColors.fromStackColorTheme(theme)],
            ),
            home: Scaffold(
              body: DesktopWalletSummary(
                walletId: wallet.walletId,
                isToken: true,
                initialSyncStatus: initialSyncStatus,
              ),
            ),
          ),
        ),
      );

      await tester.pump();
      await tester.pump();

      expect(parent.refreshes, 1);
      expect(wallet.transactionUpdates, 0);
      expect(wallet.balanceUpdates, 0);
      expect(_isSpinning(tester), isTrue);

      parent.pendingRefreshes.single.complete();
      await tester.pump();
      await tester.pump();

      expect(_isSpinning(tester), isTrue);

      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
      expect(wallet.transactionUpdates, 1);
      expect(wallet.balanceUpdates, 0);
      expect(_isSpinning(tester), isTrue);

      wallet.transactionGates[0].complete();
      await tester.pump();
      await tester.pump();
      expect(wallet.balanceUpdates, 1);
      expect(_isSpinning(tester), isTrue);

      wallet.balanceGates[0].complete();
      await refreshFuture;
      await tester.pump();
      await tester.pump();

      expect(wallet.refreshMutex.isLocked, isFalse);
      expect(wallet.transactionUpdates, 1);
      expect(wallet.balanceUpdates, 1);
      expect(_isSpinning(tester), isFalse);
    },
  );
}
