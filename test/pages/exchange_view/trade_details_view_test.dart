import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mockito/mockito.dart';
import 'package:platform/platform.dart' as platform;
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/exchange/response_objects/trade.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/address.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/transaction.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/v2/input_v2.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/v2/output_v2.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/v2/transaction_v2.dart';
import 'package:stackwallet/models/isar/models/contact_entry.dart';
import 'package:stackwallet/models/isar/models/ethereum/eth_contract.dart';
import 'package:stackwallet/models/isar/models/transaction_note.dart';
import 'package:stackwallet/models/isar/stack_theme.dart';
import 'package:stackwallet/models/trade_wallet_lookup.dart';
import 'package:stackwallet/pages/exchange_view/exchange_view.dart';
import 'package:stackwallet/pages/exchange_view/trade_details_view.dart';
import 'package:stackwallet/pages/home_view/home_view.dart';
import 'package:stackwallet/pages/pinpad_views/lock_screen_view.dart';
import 'package:stackwallet/pages/send_view/confirm_transaction_view.dart';
import 'package:stackwallet/pages/wallet_view/transaction_views/transaction_details_view.dart'
    as tdv;
import 'package:stackwallet/pages/wallet_view/transaction_views/tx_v2/boost_transaction_view.dart';
import 'package:stackwallet/pages/wallet_view/transaction_views/tx_v2/transaction_v2_details_view.dart';
import 'package:stackwallet/pages/wallet_view/transaction_views/tx_v2/transaction_v2_list_item.dart';
import 'package:stackwallet/pages/wallet_view/wallet_view.dart';
import 'package:stackwallet/pages_desktop_specific/desktop_exchange/desktop_all_trades_view.dart';
import 'package:stackwallet/pages_desktop_specific/desktop_exchange/subwidgets/desktop_trade_history.dart';
import 'package:stackwallet/pages_desktop_specific/desktop_home_view.dart';
import 'package:stackwallet/providers/db/main_db_provider.dart';
import 'package:stackwallet/providers/desktop/storage_crypto_handler_provider.dart';
import 'package:stackwallet/providers/exchange/trade_note_service_provider.dart';
import 'package:stackwallet/providers/exchange/trade_sent_from_stack_lookup_provider.dart';
import 'package:stackwallet/providers/global/address_book_service_provider.dart';
import 'package:stackwallet/providers/global/locale_provider.dart';
import 'package:stackwallet/providers/global/prefs_provider.dart';
import 'package:stackwallet/providers/global/trades_service_provider.dart';
import 'package:stackwallet/providers/global/wallets_provider.dart';
import 'package:stackwallet/providers/wallet/transaction_note_provider.dart';
import 'package:stackwallet/route_generator.dart';
import 'package:stackwallet/services/address_book_service.dart';
import 'package:stackwallet/services/exchange/exolix/exolix_exchange.dart';
import 'package:stackwallet/services/locale_service.dart';
import 'package:stackwallet/services/trade_notes_service.dart';
import 'package:stackwallet/services/trade_sent_from_stack_service.dart';
import 'package:stackwallet/services/trade_service.dart';
import 'package:stackwallet/services/wallets.dart';
import 'package:stackwallet/themes/coin_image_provider.dart';
import 'package:stackwallet/themes/stack_colors.dart';
import 'package:stackwallet/themes/theme_service.dart';
import 'package:stackwallet/utilities/amount/amount.dart';
import 'package:stackwallet/utilities/amount/amount_unit.dart';
import 'package:stackwallet/utilities/desktop_password_service.dart';
import 'package:stackwallet/utilities/prefs.dart';
import 'package:stackwallet/utilities/stack_file_system.dart';
import 'package:stackwallet/utilities/util.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/providers/wallet_info_provider.dart';
import 'package:stackwallet/wallets/models/tx_data.dart';
import 'package:stackwallet/wallets/wallet/impl/zcash_wallet.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';
import 'package:stackwallet/widgets/custom_pin_put/pin_keyboard.dart';
import 'package:stackwallet/widgets/desktop/desktop_dialog.dart';
import 'package:stackwallet/widgets/desktop/desktop_dialog_close_button.dart';
import 'package:stackwallet/widgets/trade_card.dart';
import 'package:tuple/tuple.dart';

import '../../sample_data/theme_json.dart';
import '../../widget_tests/support/platform_test_overrides.dart';
import '../send_view/support/fake_wallets.dart';
import '../send_view/support/send_view_harness.dart' show loadButtonFont;

class _ThemeService extends Mock implements ThemeService {}

class _Prefs extends Mock implements Prefs {
  _Prefs(this.unit, {this.externalCalls = false});

  final AmountUnit unit;
  int _lastUnlocked = 0;

  @override
  bool get isInitialized => true;

  @override
  final bool externalCalls;

  @override
  String get currency => 'USD';

  @override
  bool get useTor => false;

  @override
  bool get randomizePIN => false;

  @override
  bool get autoPin => false;

  @override
  bool get useBiometrics => false;

  @override
  bool get biometricsDuress => false;

  @override
  int get lastUnlocked => _lastUnlocked;

  @override
  set lastUnlocked(int value) => _lastUnlocked = value;

  @override
  AmountUnit amountUnit(CryptoCurrency coin) => unit;

  @override
  int maxDecimals(CryptoCurrency coin) => 8;
}

class _FakeMainDB extends Fake implements MainDB {
  @override
  EthContract getEthContractSync(String address) => testEthContract;

  @override
  Future<int> putTransactionNote(TransactionNote transactionNote) async => 1;
}

class _FakeDPS extends Fake implements DPS {
  @override
  Future<bool> verifyPassphrase(String passphrase) async => true;
}

class _FakeAddressBookService extends AddressBookService {
  @override
  List<ContactEntry> get contacts => const [];
}

/// A wallet of the Zcash coin, for the details of the rows of its history.
class _ZcashCoinWallet extends FakeWallet<Zcash> implements Wallet<Zcash> {
  _ZcashCoinWallet() : super(Zcash(CryptoCurrencyNetwork.main));
}

class _FakeRbfBitcoinWallet extends FakeBitcoinWallet {
  int confirmSendCalls = 0;
  int refreshCalls = 0;

  @override
  Future<TransactionV2?> updateVSize(TransactionV2 transactionV2) async =>
      transactionV2;

  @override
  Future<TxData> prepareRbfSend({
    required TransactionV2 oldTransaction,
    required int newRate,
  }) async {
    return TxData(
      recipients: [
        TxRecipient(
          address: btcAddress,
          amount: Amount(rawValue: BigInt.from(100000), fractionDigits: 8),
          isChange: false,
          addressType: AddressType.p2wpkh,
        ),
      ],
      fee: Amount(rawValue: BigInt.from(1500), fractionDigits: 8),
      vSize: 100,
      satsPerVByte: newRate,
      note: '',
      noteOnChain: '',
    );
  }

  @override
  Future<TxData> confirmSend({required TxData txData}) async {
    confirmSendCalls++;
    return txData.copyWith(txids: ['boosted-txid']);
  }

  @override
  Future<void> refresh() async {
    refreshCalls++;
  }
}

class _FakeZcashWallet extends FakeWallet<Zcash>
    with LegacyZcashAccounts
    implements ZcashWallet {
  _FakeZcashWallet(this.memo) : super(Zcash(CryptoCurrencyNetwork.main));

  final String? memo;
  final memosAsked = <(String, int?)>[];

  @override
  Future<String?> memoOf(String txid, {int? minedHeight}) async {
    memosAsked.add((txid, minedHeight));
    return memo;
  }
}

class _Wallets extends Fake implements Wallets {
  _Wallets(this.wallet);
  final Wallet wallet;

  @override
  Wallet getWallet(String walletId) => wallet;
}

class _LocaleService extends LocaleService {
  @override
  String get locale => 'en_US';
}

class _Trades extends TradesService {
  _Trades(this._trades);

  final List<Trade> _trades;

  @override
  List<Trade> get trades => _trades;

  @override
  Trade? get(String tradeId) =>
      trades.where((t) => t.tradeId == tradeId).firstOrNull;
}

class _TradeLookup extends TradeSentFromStackService {
  _TradeLookup(Trade trade)
    : all = [
        TradeWalletLookup(
          uuid: 'lookup',
          tradeId: trade.tradeId,
          txid: 'pay-in',
          walletIds: [],
        ),
      ];

  @override
  final List<TradeWalletLookup> all;
}

class _Notes extends TradeNotesService {
  @override
  String getNote({required String tradeId}) => "";
}

void _setLayoutPlatform({required bool isDesktop}) {
  final previousPlatform = Util.layoutPlatform;
  final previousWidth = Util.screenWidth;
  final previousIpad = Util.isIpad;
  Util.layoutPlatform = platform.FakePlatform(
    operatingSystem: isDesktop ? 'macos' : 'android',
  );
  Util.screenWidth = null;
  Util.isIpad = false;
  addTearDown(() {
    Util.layoutPlatform = previousPlatform;
    Util.screenWidth = previousWidth;
    Util.isIpad = previousIpad;
  });
}

void _useSampleThemesDir() {
  final previousThemes = StackFileSystem.themesDir;
  StackFileSystem.themesDir = Directory('test/sample_data').absolute;
  addTearDown(() => StackFileSystem.themesDir = previousThemes);
}

TransactionV2 _pendingBitcoinTx(String walletId) => TransactionV2(
  walletId: walletId,
  blockHash: null,
  hash: 'btc-hash',
  txid: 'btc-send',
  timestamp: 1700000000,
  height: 0,
  inputs: [
    InputV2.isarCantDoRequiredInDefaultConstructor(
      scriptSigHex: null,
      scriptSigAsm: null,
      sequence: 0xfffffffd,
      outpoint: OutpointV2.isarCantDoRequiredInDefaultConstructor(
        txid: 'prev-txid',
        vout: 0,
      ),
      addresses: const ['bc1qsender0000000000000000000000000000000'],
      valueStringSats: '101000',
      witness: null,
      innerRedeemScriptAsm: null,
      coinbase: null,
      walletOwns: true,
    ),
  ],
  outputs: [
    OutputV2.isarCantDoRequiredInDefaultConstructor(
      scriptPubKeyHex: '0014',
      valueStringSats: '100000',
      addresses: const [btcAddress],
      walletOwns: false,
    ),
  ],
  version: 2,
  type: TransactionType.outgoing,
  subType: TransactionSubType.none,
  otherData: jsonEncode({
    TxV2OdKeys.vSize: 100,
    TxV2OdKeys.overrideFee: Amount(
      rawValue: BigInt.from(1000),
      fractionDigits: 8,
    ).toJsonString(),
  }),
);

Future<void> _enterPinAndSubmit(WidgetTester tester, String pin) async {
  for (final digit in pin.split('')) {
    await tester.tap(
      find.byWidgetPredicate(
        (widget) => widget is NumberKey && widget.number == digit,
      ),
    );
    await tester.pump(const Duration(milliseconds: 250));
  }
  await tester.tap(find.byType(SubmitKey));
  await tester.pump();
}

Trade _trade({required String payInCurrency}) => Trade(
  uuid: "uuid",
  tradeId: "trade-1",
  rateType: "estimated",
  direction: "direct",
  timestamp: DateTime.utc(2026, 11, 15),
  updatedAt: DateTime.utc(2026, 11, 15),
  payInCurrency: payInCurrency,
  payInAmount: "0.02",
  payInAddress: "deposit-address",
  payInNetwork: "",
  payInExtraId: "",
  payInTxid: "",
  payOutCurrency: "ETH",
  payOutAmount: "0.7",
  payOutAddress: "payout-address",
  payOutNetwork: "",
  payOutExtraId: "",
  payOutTxid: "",
  refundAddress: "refund-address",
  refundExtraId: "",
  status: "Waiting",
  exchangeName: ExolixExchange.exchangeName,
);

Future<void> _pump(
  WidgetTester tester,
  Trade trade, {
  AmountUnit unit = AmountUnit.normal,
  Widget? home,
  String? initialRoute,
  RouteFactory? onGenerateRoute,
  Size surfaceSize = const Size(1400, 3000),
  Wallets? wallets,
  bool externalCalls = false,
  List<Override> overrides = const [],
}) async {
  tester.view.physicalSize = surfaceSize;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);

  final theme = StackTheme.fromJson(json: lightThemeJsonMap);
  final themeService = _ThemeService();
  when(themeService.getTheme(themeId: 'light')).thenReturn(theme);

  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        pThemeService.overrideWithValue(themeService),
        prefsChangeNotifierProvider.overrideWithValue(
          _Prefs(unit, externalCalls: externalCalls),
        ),
        localeServiceChangeNotifierProvider.overrideWithValue(_LocaleService()),
        tradesServiceProvider.overrideWithValue(_Trades([trade])),
        tradeNoteServiceProvider.overrideWithValue(_Notes()),
        addressBookServiceProvider.overrideWithValue(_FakeAddressBookService()),
        pWallets.overrideWithValue(wallets ?? Wallets.sharedInstance),
        ...overrides,
      ],
      child: MaterialApp(
        theme: ThemeData(extensions: [StackColors.fromStackColorTheme(theme)]),
        initialRoute: initialRoute,
        onGenerateRoute: onGenerateRoute ?? RouteGenerator.generateRoute,
        home: initialRoute == null
            ? (home ??
                  TradeDetailsView(
                    tradeId: trade.tradeId,
                    transactionIfSentFromStack: null,
                    walletId: null,
                    walletName: null,
                  ))
            : null,
      ),
    ),
  );
  await tester.pump();
}

void main() {
  setUpAll(loadButtonFont);

  for (final (name, desktop, home) in [
    ('mobile history', false, const ExchangeView()),
    ('desktop history', true, const DesktopTradeHistory()),
    ('desktop all trades', true, const DesktopTradeRowCard(tradeId: 'trade-1')),
  ]) {
    testWidgets('$name opens a trade after its last wallet is deleted', (
      tester,
    ) async {
      _setLayoutPlatform(isDesktop: desktop);
      _useSampleThemesDir();
      final trade = _trade(payInCurrency: 'BTC').copyWith(status: 'Finished');
      await _pump(
        tester,
        trade,
        home: Scaffold(body: home),
        externalCalls: true,
        overrides: [
          tradeSentFromStackLookupProvider.overrideWithValue(
            _TradeLookup(trade),
          ),
        ],
      );
      final card = home is DesktopTradeRowCard
          ? find.byType(RawMaterialButton)
          : find.byType(TradeCard);
      await tester.ensureVisible(card);
      await tester.tap(card);
      await tester.pumpAndSettle();
      final details = tester.widget<TradeDetailsView>(
        find.byType(TradeDetailsView),
      );
      expect(details.tradeId, trade.tradeId);
      expect(details.walletId, isNull);
      expect(details.transactionIfSentFromStack, isNull);
      expect(find.text('View transaction'), findsNothing);
    });
  }

  testWidgets('mobile token trade card opens its linked V2 transaction', (
    tester,
  ) async {
    _setLayoutPlatform(isDesktop: false);
    _useSampleThemesDir();
    expect(Util.isDesktop, isFalse);

    final wallet = FakeEthereumWallet();
    final tx = TransactionV2(
      walletId: wallet.walletId,
      blockHash: null,
      hash: 'hash',
      txid: 'token-send',
      timestamp: 1,
      height: 1,
      inputs: [],
      outputs: [],
      version: -1,
      type: TransactionType.outgoing,
      subType: TransactionSubType.ethToken,
      otherData: jsonEncode({
        TxV2OdKeys.contractAddress: testEthContract.address,
        TxV2OdKeys.nonce: 1,
        TxV2OdKeys.overrideFee: Amount(
          rawValue: BigInt.one,
          fractionDigits: 18,
        ).toJsonString(),
      }),
    );
    final trade = _trade(payInCurrency: testEthContract.symbol)
        .copyWith(payInTxid: tx.txid, status: 'Finished');

    await _pump(
      tester,
      trade,
      surfaceSize: const Size(390, 844),
      home: Scaffold(
        body: TxListItem(tx: tx, coin: wallet.cryptoCurrency),
      ),
      wallets: _Wallets(wallet),
      overrides: [
        mainDBProvider.overrideWithValue(_FakeMainDB()),
        pWalletName(tx.walletId).overrideWithValue('Sending wallet'),
        pWalletCoin(tx.walletId).overrideWithValue(wallet.cryptoCurrency),
        pWalletChainHeight(tx.walletId).overrideWithValue(100),
        pTransactionNote((walletId: tx.walletId, txid: tx.txid))
            .overrideWithValue(null),
      ],
    );
    await tester.tap(find.byType(TradeCard));
    await tester.pumpAndSettle();
    expect(find.byType(DesktopDialog), findsNothing);
    expect(find.text('Sending wallet'), findsOneWidget);
    final link = find.text('View transaction', findRichText: true);
    await tester.ensureVisible(link);
    await tester.tap(link);
    await tester.pumpAndSettle();
    expect(find.byType(DesktopDialog), findsNothing);
    final details = tester.widget<TransactionV2DetailsView>(
      find.byType(TransactionV2DetailsView),
    );
    expect(details.transaction, same(tx));
    expect(details.walletId, tx.walletId);
    expect(details.coin, same(wallet.cryptoCurrency));
  });

  testWidgets(
    'desktop V2 trade card opens scrollable trade details without overflow at '
    '1280x900',
    (tester) async {
      _setLayoutPlatform(isDesktop: true);
      _useSampleThemesDir();
      expect(Util.isDesktop, isTrue);

      final wallet = FakeEthereumWallet();
      final tx = TransactionV2(
        walletId: wallet.walletId,
        blockHash: null,
        hash: 'hash',
        txid: 'token-send',
        timestamp: 1,
        height: 1,
        inputs: [],
        outputs: [],
        version: -1,
        type: TransactionType.outgoing,
        subType: TransactionSubType.ethToken,
        otherData: jsonEncode({
          TxV2OdKeys.contractAddress: testEthContract.address,
          TxV2OdKeys.nonce: 1,
          TxV2OdKeys.overrideFee: Amount(
            rawValue: BigInt.one,
            fractionDigits: 18,
          ).toJsonString(),
        }),
      );
      final trade = _trade(payInCurrency: testEthContract.symbol)
          .copyWith(payInTxid: tx.txid, status: 'Finished');

      await _pump(
        tester,
        trade,
        surfaceSize: const Size(1280, 900),
        home: Scaffold(
          body: TxListItem(tx: tx, coin: wallet.cryptoCurrency),
        ),
        wallets: _Wallets(wallet),
        overrides: [
          mainDBProvider.overrideWithValue(_FakeMainDB()),
          pWalletName(tx.walletId).overrideWithValue('Sending wallet'),
          pWalletCoin(tx.walletId).overrideWithValue(wallet.cryptoCurrency),
          pWalletChainHeight(tx.walletId).overrideWithValue(100),
          pTransactionNote((walletId: tx.walletId, txid: tx.txid))
              .overrideWithValue(null),
        ],
      );

      await tester.tap(find.byType(TradeCard));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(DesktopDialog), findsOneWidget);
      expect(find.text('Sending wallet'), findsOneWidget);

      // Dragging on content inside the desktop card must scroll the outer
      // SingleChildScrollView rather than being captured by the inner ListView.
      final statusTopBefore = tester.getTopLeft(find.text('Status')).dy;
      await tester.drag(find.text('Status'), const Offset(0, -300));
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(find.text('Status')).dy,
        lessThan(statusTopBefore),
      );
      expect(find.text('Tracking'), findsOneWidget);

      final link = find.text('View transaction', findRichText: true);
      await tester.ensureVisible(link);
      await tester.tap(link);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final details = tester.widget<TransactionV2DetailsView>(
        find.byType(TransactionV2DetailsView),
      );
      expect(details.transaction, same(tx));
      expect(details.walletId, tx.walletId);
      expect(details.coin, same(wallet.cryptoCurrency));

      final txDialog = tester.widget<DesktopDialog>(
        find.ancestor(
          of: find.byType(TransactionV2DetailsView),
          matching: find.byType(DesktopDialog),
        ),
      );
      expect(txDialog.maxWidth, 640);

      await tester.tap(
        find.descendant(
          of: find.byType(TransactionV2DetailsView),
          matching: find.byType(DesktopDialogCloseButton),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(TransactionV2DetailsView), findsNothing);
      expect(find.byType(TradeDetailsView), findsOneWidget);
    },
  );

  testWidgets(
    'mobile fee bump from Exchange returns to Home without popping it',
    (tester) async {
      _setLayoutPlatform(isDesktop: false);
      _useSampleThemesDir();
      final platformOverrides = await createPlatformTestOverrides(
        secureStorageEntries: {kPinKey: '1234'},
      );

      final wallet = _FakeRbfBitcoinWallet();
      final tx = _pendingBitcoinTx(wallet.walletId);
      final trade = _trade(payInCurrency: 'BTC')
          .copyWith(payInTxid: tx.txid, status: 'Confirming');

      await _pump(
        tester,
        trade,
        surfaceSize: const Size(390, 844),
        initialRoute: '/',
        onGenerateRoute: (settings) {
          if (settings.name == '/') {
            return MaterialPageRoute<void>(
              settings: settings,
              builder: (rootContext) => Scaffold(
                body: Column(
                  children: [
                    const Text('root-below-home'),
                    ElevatedButton(
                      onPressed: () {
                        Navigator.of(rootContext).pushNamed(HomeView.routeName);
                      },
                      child: const Text('Go home'),
                    ),
                  ],
                ),
              ),
            );
          }
          if (settings.name == HomeView.routeName) {
            return MaterialPageRoute<void>(
              settings: settings,
              builder: (homeContext) => Scaffold(
                body: Column(
                  children: [
                    const Text('exchange-home'),
                    ElevatedButton(
                      onPressed: () {
                        Navigator.of(homeContext).pushNamed(
                          TradeDetailsView.routeName,
                          arguments: Tuple4(
                            trade.tradeId,
                            tx,
                            wallet.walletId,
                            'BTC wallet',
                          ),
                        );
                      },
                      child: const Text('Open trade'),
                    ),
                  ],
                ),
              ),
            );
          }
          return RouteGenerator.generateRoute(settings);
        },
        wallets: _Wallets(wallet),
        overrides: [
          ...platformOverrides.overrides,
          mainDBProvider.overrideWithValue(_FakeMainDB()),
          pWalletName(wallet.walletId).overrideWithValue('BTC wallet'),
          pWalletCoin(wallet.walletId).overrideWithValue(wallet.cryptoCurrency),
          pWalletChainHeight(wallet.walletId).overrideWithValue(0),
          pTransactionNote((walletId: wallet.walletId, txid: tx.txid))
              .overrideWithValue(null),
          coinImageSecondaryProvider(wallet.cryptoCurrency)
              .overrideWithValue('dummy.svg'),
        ],
      );

      await tester.tap(find.text('Go home'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Open trade'));
      await tester.pumpAndSettle();

      final viewTx = find.text('View transaction', findRichText: true);
      await tester.ensureVisible(viewTx);
      await tester.tap(viewTx);
      await tester.pumpAndSettle();
      expect(find.byType(TransactionV2DetailsView), findsOneWidget);

      final boost = find.text('Boost transaction', findRichText: true);
      await tester.ensureVisible(boost);
      await tester.tap(boost);
      await tester.pumpAndSettle();
      expect(find.byType(BoostTransactionView), findsOneWidget);

      await tester.tap(find.text('Preview send'));
      await tester.pumpAndSettle();
      expect(find.byType(ConfirmTransactionView), findsOneWidget);

      final sendButton = find.text('Send');
      await tester.ensureVisible(sendButton);
      await tester.tap(sendButton);
      await tester.pumpAndSettle();
      expect(find.byType(LockscreenView), findsOneWidget);

      await _enterPinAndSubmit(tester, '1234');
      await tester.pump(const Duration(seconds: 3));
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(wallet.confirmSendCalls, 1);
      expect(find.text('exchange-home'), findsOneWidget);
      expect(find.text('root-below-home'), findsNothing);
      expect(find.byType(TradeDetailsView), findsNothing);
      expect(find.byType(TransactionV2DetailsView), findsNothing);
      expect(find.byType(BoostTransactionView), findsNothing);
      expect(find.byType(ConfirmTransactionView), findsNothing);
    },
  );

  testWidgets('mobile fee bump from Wallet returns to Wallet', (tester) async {
    _setLayoutPlatform(isDesktop: false);
    _useSampleThemesDir();
    final platformOverrides = await createPlatformTestOverrides(
      secureStorageEntries: {kPinKey: '1234'},
    );

    final wallet = _FakeRbfBitcoinWallet();
    final tx = _pendingBitcoinTx(wallet.walletId);
    final trade = _trade(payInCurrency: 'BTC')
        .copyWith(payInTxid: tx.txid, status: 'Confirming');

    await _pump(
      tester,
      trade,
      surfaceSize: const Size(390, 844),
      initialRoute: HomeView.routeName,
      onGenerateRoute: (settings) {
        if (settings.name == HomeView.routeName) {
          return MaterialPageRoute<void>(
            settings: settings,
            builder: (homeContext) => Scaffold(
              body: Column(
                children: [
                  const Text('exchange-home'),
                  ElevatedButton(
                    onPressed: () {
                      Navigator.of(homeContext).pushNamed(WalletView.routeName);
                    },
                    child: const Text('Go wallet'),
                  ),
                ],
              ),
            ),
          );
        }
        if (settings.name == WalletView.routeName) {
          return MaterialPageRoute<void>(
            settings: settings,
            builder: (walletContext) => Scaffold(
              body: Column(
                children: [
                  const Text('wallet-screen'),
                  ElevatedButton(
                    onPressed: () {
                      Navigator.of(walletContext).pushNamed(
                        TradeDetailsView.routeName,
                        arguments: Tuple4(
                          trade.tradeId,
                          tx,
                          wallet.walletId,
                          'BTC wallet',
                        ),
                      );
                    },
                    child: const Text('Open trade'),
                  ),
                ],
              ),
            ),
          );
        }
        return RouteGenerator.generateRoute(settings);
      },
      wallets: _Wallets(wallet),
      overrides: [
        ...platformOverrides.overrides,
        mainDBProvider.overrideWithValue(_FakeMainDB()),
        pWalletName(wallet.walletId).overrideWithValue('BTC wallet'),
        pWalletCoin(wallet.walletId).overrideWithValue(wallet.cryptoCurrency),
        pWalletChainHeight(wallet.walletId).overrideWithValue(0),
        pTransactionNote((walletId: wallet.walletId, txid: tx.txid))
            .overrideWithValue(null),
        coinImageSecondaryProvider(wallet.cryptoCurrency)
            .overrideWithValue('dummy.svg'),
      ],
    );

    await tester.tap(find.text('Go wallet'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open trade'));
    await tester.pumpAndSettle();

    final viewTx = find.text('View transaction', findRichText: true);
    await tester.ensureVisible(viewTx);
    await tester.tap(viewTx);
    await tester.pumpAndSettle();

    final boost = find.text('Boost transaction', findRichText: true);
    await tester.ensureVisible(boost);
    await tester.tap(boost);
    await tester.pumpAndSettle();

    await tester.tap(find.text('Preview send'));
    await tester.pumpAndSettle();

    final sendButton = find.text('Send');
    await tester.ensureVisible(sendButton);
    await tester.tap(sendButton);
    await tester.pumpAndSettle();

    await _enterPinAndSubmit(tester, '1234');
    await tester.pump(const Duration(seconds: 3));
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(wallet.confirmSendCalls, 1);
    expect(find.text('wallet-screen'), findsOneWidget);
    expect(find.text('exchange-home'), findsNothing);
    expect(find.byType(TradeDetailsView), findsNothing);
    expect(find.byType(TransactionV2DetailsView), findsNothing);
    expect(find.byType(BoostTransactionView), findsNothing);
    expect(find.byType(ConfirmTransactionView), findsNothing);
  });

  testWidgets(
    'desktop nested trade details fee bump completes without hanging loading '
    'overlay',
    (tester) async {
      _setLayoutPlatform(isDesktop: true);
      _useSampleThemesDir();

      final wallet = _FakeRbfBitcoinWallet();
      final tx = _pendingBitcoinTx(wallet.walletId);
      final trade = _trade(payInCurrency: 'BTC')
          .copyWith(payInTxid: tx.txid, status: 'Confirming');

      await _pump(
        tester,
        trade,
        surfaceSize: const Size(1280, 900),
        initialRoute: '/',
        onGenerateRoute: (settings) {
          if (settings.name == '/') {
            return MaterialPageRoute<void>(
              settings: settings,
              builder: (rootContext) => Scaffold(
                body: Column(
                  children: [
                    const Text('root-below-home'),
                    ElevatedButton(
                      onPressed: () {
                        Navigator.of(rootContext)
                            .pushNamed(DesktopHomeView.routeName);
                      },
                      child: const Text('Go desktop home'),
                    ),
                  ],
                ),
              ),
            );
          }
          if (settings.name == DesktopHomeView.routeName) {
            return MaterialPageRoute<void>(
              settings: settings,
              builder: (_) => Scaffold(
                body: Column(
                  children: [
                    const Text('desktop-home'),
                    TxListItem(tx: tx, coin: wallet.cryptoCurrency),
                  ],
                ),
              ),
            );
          }
          return RouteGenerator.generateRoute(settings);
        },
        wallets: _Wallets(wallet),
        overrides: [
          mainDBProvider.overrideWithValue(_FakeMainDB()),
          storageCryptoHandlerProvider.overrideWithValue(_FakeDPS()),
          pWalletName(wallet.walletId).overrideWithValue('BTC wallet'),
          pWalletCoin(wallet.walletId).overrideWithValue(wallet.cryptoCurrency),
          pWalletChainHeight(wallet.walletId).overrideWithValue(0),
          pTransactionNote((walletId: wallet.walletId, txid: tx.txid))
              .overrideWithValue(null),
          coinImageSecondaryProvider(wallet.cryptoCurrency)
              .overrideWithValue('dummy.svg'),
        ],
      );

      await tester.tap(find.text('Go desktop home'));
      await tester.pumpAndSettle();

      await tester.tap(find.byType(TradeCard));
      await tester.pumpAndSettle();

      final viewTx = find.text('View transaction', findRichText: true);
      await tester.ensureVisible(viewTx);
      await tester.tap(viewTx);
      await tester.pumpAndSettle();
      expect(find.byType(TransactionV2DetailsView), findsOneWidget);

      final boost = find.text('Boost transaction', findRichText: true);
      await tester.ensureVisible(boost);
      await tester.tap(boost);
      await tester.pumpAndSettle();

      expect(find.text('Verifying transaction...'), findsNothing);
      expect(find.byType(BoostTransactionView), findsOneWidget);

      await tester.tap(find.text('Preview send'));
      await tester.pumpAndSettle();
      expect(find.byType(ConfirmTransactionView), findsOneWidget);

      final sendButton = find.text('Send');
      await tester.ensureVisible(sendButton);
      await tester.tap(sendButton);
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('desktopLoginPasswordFieldKey')),
        'password',
      );
      await tester.pump();
      await tester.tap(find.text('Confirm'));
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();

      await tester.pump(const Duration(seconds: 3));
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(wallet.confirmSendCalls, 1);
      expect(find.text('desktop-home'), findsOneWidget);
      expect(find.text('root-below-home'), findsNothing);
      expect(find.byType(TradeDetailsView), findsNothing);
      expect(find.byType(TransactionV2DetailsView), findsNothing);
      expect(find.byType(BoostTransactionView), findsNothing);
      expect(find.byType(ConfirmTransactionView), findsNothing);
    },
  );

  for (final isDesktop in [false, true]) {
    testWidgets(
      'trade details opens legacy TransactionDetailsView for V1 Transaction '
      '(desktop=$isDesktop)',
      (tester) async {
        _setLayoutPlatform(isDesktop: isDesktop);
        _useSampleThemesDir();

        final wallet = _FakeRbfBitcoinWallet();
        final amount = Amount(rawValue: BigInt.from(100000), fractionDigits: 8);
        final tx =
            Transaction(
                walletId: wallet.walletId,
                txid: 'legacy-v1-send',
                timestamp: 1700000000,
                type: TransactionType.outgoing,
                subType: TransactionSubType.none,
                amount: 100000,
                amountString: amount.toJsonString(),
                fee: 1000,
                height: 0,
                isCancelled: false,
                isLelantus: false,
                slateId: null,
                otherData: null,
                inputs: const [],
                outputs: const [],
                nonce: null,
                numberOfMessages: 0,
              )
              ..address.value = Address(
                walletId: wallet.walletId,
                value: btcAddress,
                publicKey: const [],
                derivationIndex: 0,
                derivationPath: null,
                type: AddressType.p2wpkh,
                subType: AddressSubType.nonWallet,
              );
        final trade = _trade(payInCurrency: 'BTC')
            .copyWith(payInTxid: tx.txid, status: 'Finished');

        await _pump(
          tester,
          trade,
          surfaceSize: isDesktop ? const Size(1280, 900) : const Size(390, 844),
          home: isDesktop
              ? Scaffold(
                  body: Center(
                    child: DesktopDialog(
                      maxHeight: null,
                      maxWidth: 580,
                      child: SingleChildScrollView(
                        primary: false,
                        child: TradeDetailsView(
                          tradeId: trade.tradeId,
                          transactionIfSentFromStack: tx,
                          walletId: wallet.walletId,
                          walletName: 'BTC wallet',
                        ),
                      ),
                    ),
                  ),
                )
              : TradeDetailsView(
                  tradeId: trade.tradeId,
                  transactionIfSentFromStack: tx,
                  walletId: wallet.walletId,
                  walletName: 'BTC wallet',
                ),
          wallets: _Wallets(wallet),
          overrides: [
            mainDBProvider.overrideWithValue(_FakeMainDB()),
            pWalletName(wallet.walletId).overrideWithValue('BTC wallet'),
            pWalletCoin(wallet.walletId)
                .overrideWithValue(wallet.cryptoCurrency),
            pWalletChainHeight(wallet.walletId).overrideWithValue(0),
            pTransactionNote((walletId: wallet.walletId, txid: tx.txid))
                .overrideWithValue(null),
          ],
        );

        final viewTx = find.text('View transaction', findRichText: true);
        await tester.ensureVisible(viewTx);
        await tester.tap(viewTx);
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.byType(TransactionV2DetailsView), findsNothing);
        final details = tester.widget<tdv.TransactionDetailsView>(
          find.byType(tdv.TransactionDetailsView),
        );
        expect(details.transaction, same(tx));
        expect(details.walletId, tx.walletId);
        expect(details.coin, same(wallet.cryptoCurrency));

        if (isDesktop) {
          final txDialog = tester.widget<DesktopDialog>(
            find.ancestor(
              of: find.byType(tdv.TransactionDetailsView),
              matching: find.byType(DesktopDialog),
            ),
          );
          expect(txDialog.maxWidth, 580);
        }
      },
    );
  }

  for (final desktop in [false, true]) {
    for (final (type, fee) in [
      (TransactionType.incoming, null),
      (TransactionType.outgoing, 1000),
      (TransactionType.outgoing, null),
    ]) {
      testWidgets('the details of a Zcash transaction show no addresses, and '
          'a fee only when it is known (desktop=$desktop, ${type.name}, '
          'fee=$fee)', (tester) async {
        _setLayoutPlatform(isDesktop: desktop);
        _useSampleThemesDir();

        final wallet = _ZcashCoinWallet();
        final outgoing = type == TransactionType.outgoing;
        // As the wallet stores its history: no addresses, and a fee of 0
        // that is marked unknown, under ZcashStackStateMapper.feeUnknownKey,
        // when the wallet does not know it.
        final tx = TransactionV2(
          walletId: wallet.walletId,
          blockHash: null,
          hash: 'hash',
          txid: 'txid',
          timestamp: 1,
          height: 5,
          inputs: [
            if (outgoing)
              InputV2.isarCantDoRequiredInDefaultConstructor(
                scriptSigHex: null,
                scriptSigAsm: null,
                sequence: null,
                outpoint: null,
                addresses: const [],
                valueStringSats: '21000',
                witness: null,
                innerRedeemScriptAsm: null,
                coinbase: null,
                walletOwns: true,
              ),
          ],
          outputs: [
            OutputV2.isarCantDoRequiredInDefaultConstructor(
              scriptPubKeyHex: '',
              valueStringSats: outgoing ? '${21000 - (fee ?? 0)}' : '1000',
              addresses: const [],
              walletOwns: !outgoing,
            ),
          ],
          version: -1,
          type: type,
          subType: TransactionSubType.none,
          otherData: jsonEncode({
            TxV2OdKeys.overrideFee: Amount(
              rawValue: BigInt.from(fee ?? 0),
              fractionDigits: 8,
            ).toJsonString(),
            if (fee == null) 'zcashFeeUnknown': true,
          }),
        );

        await _pump(
          tester,
          _trade(payInCurrency: 'ZEC'),
          home: Scaffold(
            body: TransactionV2DetailsView(
              transaction: tx,
              walletId: wallet.walletId,
              coin: wallet.cryptoCurrency,
            ),
          ),
          wallets: _Wallets(wallet),
          overrides: [
            mainDBProvider.overrideWithValue(_FakeMainDB()),
            pWalletName(tx.walletId).overrideWithValue('Zcash wallet'),
            pWalletCoin(tx.walletId).overrideWithValue(wallet.cryptoCurrency),
            pWalletChainHeight(tx.walletId).overrideWithValue(100),
            pTransactionNote((walletId: tx.walletId, txid: tx.txid))
                .overrideWithValue(null),
          ],
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        for (final label in [
          'Sent to',
          'Receiving address',
          'Receiving addresses',
          'Outputs',
        ]) {
          expect(find.text(label), findsNothing, reason: label);
        }
        expect(
          find.text('Transaction fee'),
          fee == null ? findsNothing : findsOneWidget,
        );
      });
    }
  }

  testWidgets("shows the pay-in ticker once for a known coin", (tester) async {
    await _pump(tester, _trade(payInCurrency: "BTC"));

    expect(find.text("-0.02000000 BTC"), findsOneWidget);
    expect(find.textContaining("BTC BTC"), findsNothing);
  });

  testWidgets("shows the user's display unit instead of the ticker", (
    tester,
  ) async {
    await _pump(tester, _trade(payInCurrency: "BTC"), unit: AmountUnit.nano);

    // 0.02 BTC in sats; the ticker must not be appended to a shifted amount.
    expect(find.textContaining(RegExp(r"^-[\d,]+ sats$")), findsOneWidget);
    expect(find.textContaining(RegExp(r"^-.*BTC")), findsNothing);
  });

  testWidgets("shows the pay-in ticker for an unknown coin", (tester) async {
    await _pump(tester, _trade(payInCurrency: "FOO"));

    expect(find.text("-0.02000000 FOO"), findsOneWidget);
  });

  for (final desktop in [false, true]) {
    for (final memo in ['thanks for lunch', null]) {
      testWidgets('transaction details show the memo of a Zcash transaction '
          '(desktop=$desktop, memo=$memo)', (tester) async {
        _setLayoutPlatform(isDesktop: desktop);
        _useSampleThemesDir();

        final wallet = _FakeZcashWallet(memo);
        final tx = TransactionV2(
          walletId: wallet.walletId,
          blockHash: null,
          hash: 'hash',
          txid: 'received',
          timestamp: 1,
          height: 5,
          inputs: [],
          outputs: [
            OutputV2.isarCantDoRequiredInDefaultConstructor(
              scriptPubKeyHex: '',
              valueStringSats: '1000',
              addresses: ['u1address'],
              walletOwns: true,
            ),
          ],
          version: -1,
          type: TransactionType.incoming,
          subType: TransactionSubType.none,
          otherData: jsonEncode({
            TxV2OdKeys.overrideFee: Amount(
              rawValue: BigInt.from(10000),
              fractionDigits: 8,
            ).toJsonString(),
          }),
        );

        await _pump(
          tester,
          _trade(payInCurrency: 'ZEC'),
          home: Scaffold(
            body: TransactionV2DetailsView(
              transaction: tx,
              walletId: wallet.walletId,
              coin: wallet.cryptoCurrency,
            ),
          ),
          wallets: _Wallets(wallet),
          overrides: [
            mainDBProvider.overrideWithValue(_FakeMainDB()),
            pWalletName(tx.walletId).overrideWithValue('Receiving wallet'),
            pWalletCoin(tx.walletId).overrideWithValue(wallet.cryptoCurrency),
            pWalletChainHeight(tx.walletId).overrideWithValue(100),
            pTransactionNote((walletId: tx.walletId, txid: tx.txid))
                .overrideWithValue(null),
          ],
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        // Asked once, when the details are opened, with the height the
        // transaction was mined at.
        expect(wallet.memosAsked, [('received', 5)]);
        expect(find.text('Memo'), memo == null ? findsNothing : findsOneWidget);
        if (memo != null) expect(find.text(memo), findsOneWidget);
      });
    }
  }
}
