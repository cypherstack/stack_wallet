import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show ValueListenable, ValueNotifier;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:platform/platform.dart' as platform;
import 'package:stackwallet/models/isar/models/blockchain_data/address.dart';
import 'package:stackwallet/models/isar/stack_theme.dart';
import 'package:stackwallet/pages/send_view/confirm_transaction_view.dart';
import 'package:stackwallet/pages/wallet_view/wallet_view.dart';
import 'package:stackwallet/pages/zcash_migration/zcash_migration_view.dart';
import 'package:stackwallet/providers/global/prefs_provider.dart';
import 'package:stackwallet/providers/global/wallets_provider.dart';
import 'package:stackwallet/services/wallets.dart';
import 'package:stackwallet/services/event_bus/events/global/wallet_sync_status_changed_event.dart';
import 'package:stackwallet/services/event_bus/global_event_bus.dart';
import 'package:stackwallet/themes/stack_colors.dart';
import 'package:stackwallet/themes/theme_service.dart';
import 'package:stackwallet/utilities/amount/amount.dart';
import 'package:stackwallet/utilities/amount/amount_formatter.dart';
import 'package:stackwallet/utilities/amount/amount_unit.dart';
import 'package:stackwallet/utilities/prefs.dart';
import 'package:stackwallet/utilities/util.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/providers/wallet_info_provider.dart';
import 'package:stackwallet/wallets/models/tx_data.dart';
import 'package:stackwallet/wallets/wallet/impl/zcash_wallet.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_send.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';
import 'package:stackwallet/widgets/desktop/primary_button.dart';

import '../../sample_data/theme_json.dart';

final _coin = Zcash(CryptoCurrencyNetwork.main);

Amount _zatoshis(int value) =>
    Amount(rawValue: BigInt.from(value), fractionDigits: _coin.fractionDigits);

bool _enabled(WidgetTester tester, ZcashMovablePool pool) => tester
    .widget<PrimaryButton>(find.byKey(Key('zcash_move_${pool.name}')))
    .enabled;

void main() {
  late platform.Platform originalPlatform;

  setUp(() => originalPlatform = Util.layoutPlatform);
  tearDown(() => Util.layoutPlatform = originalPlatform);

  Future<void> pump(WidgetTester tester, Widget home) async {
    final theme = StackTheme.fromJson(json: lightThemeJsonMap);
    tester.view.physicalSize = const Size(1200, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          pThemeService.overrideWithValue(_TestThemeService(theme)),
          pWallets.overrideWithValue(_Wallets()),
          pWalletCoin('zcash').overrideWithValue(_coin),
          prefsChangeNotifierProvider.overrideWithValue(_Prefs()),
          pAmountFormatter(_coin).overrideWithValue(
            AmountFormatter(
              unit: AmountUnit.normal,
              locale: 'en_US',
              coin: _coin,
              maxDecimals: _coin.fractionDigits,
            ),
          ),
        ],
        child: MaterialApp(
          theme: ThemeData(
            extensions: [StackColors.fromStackColorTheme(theme)],
          ),
          home: home,
        ),
      ),
    );
  }

  testWidgets('the panel shows what each pool holds and moves only a pool '
      'that holds funds', (tester) async {
    final moved = <ZcashMovablePool>[];
    await pump(
      tester,
      Scaffold(
        body: ZcashMigrationPanel(
          funds: {
            ZcashMovablePool.sapling: _zatoshis(250000),
            ZcashMovablePool.transparent: _zatoshis(0),
          },
          format: (amount) => '${amount.raw} zatoshis',
          onMove: moved.add,
        ),
      ),
    );

    expect(
      tester.widget<Text>(find.byKey(const Key('zcash_movable_sapling'))).data,
      '250000 zatoshis',
    );
    expect(
      tester
          .widget<Text>(find.byKey(const Key('zcash_movable_transparent')))
          .data,
      '0 zatoshis',
    );
    expect(_enabled(tester, ZcashMovablePool.sapling), isTrue);
    expect(_enabled(tester, ZcashMovablePool.transparent), isFalse);
    expect(
      find.textContaining(
        'Their move spends every Sapling note at once, and is public: '
        'everyone sees how much leaves Sapling.',
      ),
      findsOneWidget,
    );
    expect(
      find.textContaining(
        'Coins on different addresses move in one transaction, which shows '
        'that those addresses belong together: to keep them apart, move the '
        'coins of one address at a time in coin control.',
      ),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const Key('zcash_move_transparent')));
    await tester.tap(find.byKey(const Key('zcash_move_sapling')));
    expect(moved, [ZcashMovablePool.sapling]);
  });

  for (final os in ['android', 'linux']) {
    testWidgets('$os: the view shows the wallet\'s funds and says why a move '
        'was refused', (tester) async {
      Util.layoutPlatform = platform.FakePlatform(operatingSystem: os);
      final wallet = _Wallets.wallet
        ..prepared.clear()
        ..refusal = const ZcashMoveException(
          'These Sapling funds were received more than 20000 blocks ago.',
        );
      await pump(tester, const ZcashMigrationView(walletId: 'zcash'));
      await tester.pump();

      expect(find.textContaining('0.0025'), findsOneWidget);
      expect(_enabled(tester, ZcashMovablePool.sapling), isTrue);
      expect(_enabled(tester, ZcashMovablePool.transparent), isFalse);

      await tester.tap(find.byKey(const Key('zcash_move_sapling')));
      await tester.pump();
      // The loading dialog is up until the wallet answers. Its sync found
      // that the funds are gone.
      wallet.sapling = 0;
      addTearDown(() => wallet.sapling = 250000);
      wallet.answer.complete();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      expect(wallet.prepared, [ZcashMovablePool.sapling]);
      expect(find.text('The funds were not moved'), findsOneWidget);
      expect(
        find.text(
          'These Sapling funds were received more than 20000 blocks ago.',
        ),
        findsOneWidget,
      );
      await tester.tap(find.text('OK'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(_enabled(tester, ZcashMovablePool.sapling), isFalse);
    });

    testWidgets('$os: a prepared move opens the confirmation, and leaving it '
        'drops the move', (tester) async {
      Util.layoutPlatform = platform.FakePlatform(operatingSystem: os);
      final wallet = _Wallets.wallet
        ..prepared.clear()
        ..cancelled.clear()
        ..refusal = null;
      await pump(tester, const ZcashMigrationView(walletId: 'zcash'));
      await tester.pump();

      await tester.tap(find.byKey(const Key('zcash_move_sapling')));
      await tester.pump();
      wallet.answer.complete();
      await tester.pumpAndSettle();

      expect(wallet.prepared, [ZcashMovablePool.sapling]);
      final confirmation = tester.widget<ConfirmTransactionView>(
        find.byType(ConfirmTransactionView),
      );
      expect(confirmation.txData.txid, wallet.txData.txid);
      expect(confirmation.txData.vExtraData, wallet.txData.vExtraData);
      expect(confirmation.walletId, 'zcash');
      expect(wallet.cancelled, isEmpty);

      Navigator.of(
        tester.element(find.byType(ConfirmTransactionView)),
        rootNavigator: true,
      ).pop();
      await tester.pumpAndSettle();

      expect(find.byType(ConfirmTransactionView), findsNothing);
      expect(find.byType(ZcashMigrationView), findsOneWidget);
      expect(wallet.cancelled.single.vExtraData, wallet.txData.vExtraData);
    });

    testWidgets('$os: the dialog of a move says how many blocks are read, '
        'and a move the user cancels is stopped and dropped', (tester) async {
      Util.layoutPlatform = platform.FakePlatform(operatingSystem: os);
      final wallet = _Wallets.wallet
        ..prepared.clear()
        ..cancelled.clear()
        ..refusal = null;
      await pump(tester, const ZcashMigrationView(walletId: 'zcash'));
      await tester.pump();

      await tester.tap(find.byKey(const Key('zcash_move_sapling')));
      await tester.pump();
      expect(find.text('Preparing transaction'), findsOneWidget);
      expect(find.textContaining('blocks'), findsNothing);
      // A move that waits for the Sapling parameters shows their download.
      wallet.download.value = 'Downloading the Sapling parameters: 9 of 52 MB';
      await tester.pump();
      expect(
        find.text('Downloading the Sapling parameters: 9 of 52 MB'),
        findsOneWidget,
      );
      wallet.download.value = null;
      wallet.reportRead!(1000, 4000);
      await tester.pump();
      expect(find.text('Read 1000 of 4000 blocks'), findsOneWidget);
      wallet.reportRead!(2000, 4000);
      await tester.pump();
      expect(find.text('Read 2000 of 4000 blocks'), findsOneWidget);

      // The user gives up: the wallet is told, and the dialog closes at
      // once, before the wallet has stopped.
      expect(wallet.cancellation!.isCancelled, isFalse);
      await tester.tap(find.byKey(const Key('zcash_move_cancel')));
      await tester.pumpAndSettle();
      expect(wallet.cancellation!.isCancelled, isTrue);
      expect(find.text('Preparing transaction'), findsNothing);

      // The wallet stops: nothing is shown for it.
      wallet.refusal = const ZcashPreparationCancelledException();
      wallet.answer.complete();
      await tester.pumpAndSettle();
      expect(find.text('The funds were not moved'), findsNothing);
      expect(find.byType(ConfirmTransactionView), findsNothing);
      expect(wallet.cancelled, isEmpty);

      // A move the wallet had prepared before it saw the cancellation is
      // dropped, and no confirmation opens for it.
      wallet.refusal = null;
      await tester.tap(find.byKey(const Key('zcash_move_sapling')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('zcash_move_cancel')));
      await tester.pumpAndSettle();
      wallet.answer.complete();
      await tester.pumpAndSettle();
      expect(wallet.prepared, [
        ZcashMovablePool.sapling,
        ZcashMovablePool.sapling,
      ]);
      expect(find.byType(ConfirmTransactionView), findsNothing);
      expect(wallet.cancelled.single.vExtraData, wallet.txData.vExtraData);

      // So is one whose dialog and view something else closes.
      wallet.cancelled.clear();
      await tester.tap(find.byKey(const Key('zcash_move_sapling')));
      await tester.pump();
      unawaited(
        tester
            .state<NavigatorState>(find.byType(Navigator))
            .pushAndRemoveUntil(
              MaterialPageRoute<void>(builder: (_) => const SizedBox()),
              (_) => false,
            ),
      );
      await tester.pumpAndSettle();
      expect(wallet.cancellation!.isCancelled, isTrue);
      wallet.answer.complete();
      await tester.pumpAndSettle();
      expect(wallet.cancelled, hasLength(1));
    });

    testWidgets('$os: a move prepared while the app is locked keeps the lock, '
        'and is shown once the app is unlocked', (tester) async {
      Util.layoutPlatform = platform.FakePlatform(operatingSystem: os);
      final wallet = _Wallets.wallet
        ..prepared.clear()
        ..cancelled.clear()
        ..refusal = null;
      // On the desktop the view is in the navigator of the home view, and
      // the lock screen is a dialog over all of it.
      await pump(
        tester,
        os == 'android'
            ? const ZcashMigrationView(walletId: 'zcash')
            : Navigator(
                onGenerateRoute: (_) => MaterialPageRoute<void>(
                  builder: (_) => const ZcashMigrationView(walletId: 'zcash'),
                ),
              ),
      );
      await tester.pump();

      await tester.tap(find.byKey(const Key('zcash_move_sapling')));
      await tester.pump();
      expect(find.text('Preparing transaction'), findsOneWidget);

      final root = tester.state<NavigatorState>(find.byType(Navigator).first);
      unawaited(
        os == 'android'
            ? root.push(
                MaterialPageRoute<void>(builder: (_) => const Text('Locked')),
              )
            : showDialog<void>(
                context: root.context,
                barrierDismissible: false,
                builder: (_) => const Text('Locked'),
              ),
      );
      // The dialog shows a running animation: no pumpAndSettle while it is
      // on the screen.
      await tester.pump(const Duration(seconds: 1));
      wallet.answer.complete();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      expect(
        ModalRoute.of(tester.element(find.text('Locked')))!.isCurrent,
        isTrue,
      );
      expect(
        find.text('Preparing transaction', skipOffstage: false),
        findsOneWidget,
      );
      expect(find.byType(ConfirmTransactionView), findsNothing);

      // The user unlocks the app.
      Navigator.of(tester.element(find.text('Locked'))).pop();
      for (var frame = 0; frame < 4; frame++) {
        await tester.pump(const Duration(milliseconds: 500));
      }

      expect(find.text('Preparing transaction'), findsNothing);
      expect(
        tester
            .widget<ConfirmTransactionView>(find.byType(ConfirmTransactionView))
            .txData
            .txid,
        wallet.txData.txid,
      );
      expect(wallet.cancelled, isEmpty);
      Navigator.of(
        tester.element(find.byType(ConfirmTransactionView)),
        rootNavigator: true,
      ).pop();
      await tester.pumpAndSettle();
    });

    testWidgets('$os: the view follows the wallet as it syncs', (tester) async {
      Util.layoutPlatform = platform.FakePlatform(operatingSystem: os);
      final wallet = _Wallets.wallet..sapling = 0;
      addTearDown(() => wallet.sapling = 250000);
      await pump(tester, const ZcashMigrationView(walletId: 'zcash'));
      await tester.pump();
      expect(_enabled(tester, ZcashMovablePool.sapling), isFalse);

      // A sync of another wallet changes nothing here.
      wallet.sapling = 250000;
      GlobalEventBus.instance.fire(
        WalletSyncStatusChangedEvent(WalletSyncStatus.synced, 'other', _coin),
      );
      await tester.pumpAndSettle();
      expect(_enabled(tester, ZcashMovablePool.sapling), isFalse);

      GlobalEventBus.instance.fire(
        WalletSyncStatusChangedEvent(WalletSyncStatus.synced, 'zcash', _coin),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('0.0025'), findsOneWidget);
      expect(_enabled(tester, ZcashMovablePool.sapling), isTrue);
    });

    testWidgets('$os: a move that was sent reloads what is left', (
      tester,
    ) async {
      Util.layoutPlatform = platform.FakePlatform(operatingSystem: os);
      final wallet = _Wallets.wallet
        ..prepared.clear()
        ..refusal = null
        ..sapling = 250000;
      addTearDown(() => wallet.sapling = 250000);
      // Opened from the wallet, by its name, as the wallet's menu opens it.
      await pump(tester, const SizedBox());
      final navigator = tester.state<NavigatorState>(find.byType(Navigator));
      unawaited(
        navigator.push(
          MaterialPageRoute<void>(
            settings: const RouteSettings(name: WalletView.routeName),
            builder: (_) => const SizedBox(),
          ),
        ),
      );
      unawaited(
        navigator.push(
          MaterialPageRoute<void>(
            settings: const RouteSettings(name: ZcashMigrationView.routeName),
            builder: (_) => const ZcashMigrationView(walletId: 'zcash'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(_enabled(tester, ZcashMovablePool.sapling), isTrue);

      await tester.tap(find.byKey(const Key('zcash_move_sapling')));
      await tester.pump();
      wallet.answer.complete();
      await tester.pumpAndSettle();

      // The confirmation reports the send, and is left as it leaves after
      // one: back to the route it names, or on desktop to the home view,
      // which the dialog is shown over.
      wallet.sapling = 0;
      final confirmation = tester.widget<ConfirmTransactionView>(
        find.byType(ConfirmTransactionView),
      );
      confirmation.onSuccess();
      final confirming = Navigator.of(
        tester.element(find.byType(ConfirmTransactionView)),
      );
      if (os == 'android') {
        confirming.popUntil(
          ModalRoute.withName(
            confirmation.routeOnSuccessName ?? WalletView.routeName,
          ),
        );
      } else {
        confirming.pop();
      }
      await tester.pumpAndSettle();

      expect(find.byType(ZcashMigrationView), findsOneWidget);
      expect(find.textContaining('0.0025'), findsNothing);
      expect(_enabled(tester, ZcashMovablePool.sapling), isFalse);
    });

    testWidgets('$os: a move that was not sent reloads what is left once the '
        'confirmation is left', (tester) async {
      Util.layoutPlatform = platform.FakePlatform(operatingSystem: os);
      final wallet = _Wallets.wallet
        ..prepared.clear()
        ..refusal = null
        ..sapling = 250000;
      addTearDown(() => wallet.sapling = 250000);
      await pump(tester, const ZcashMigrationView(walletId: 'zcash'));
      await tester.pump();

      await tester.tap(find.byKey(const Key('zcash_move_sapling')));
      await tester.pump();
      wallet.answer.complete();
      await tester.pumpAndSettle();

      // The submission had no answer: the move holds the funds, and the
      // user leaves the confirmation.
      wallet.sapling = 0;
      Navigator.of(
        tester.element(find.byType(ConfirmTransactionView)),
        rootNavigator: true,
      ).pop();
      await tester.pumpAndSettle();

      expect(find.textContaining('0.0025'), findsNothing);
      expect(_enabled(tester, ZcashMovablePool.sapling), isFalse);
    });
  }
}

class _TestThemeService extends Fake implements ThemeService {
  _TestThemeService(this.theme);

  final StackTheme theme;

  @override
  StackTheme? getTheme({required String themeId}) => theme;
}

class _Wallets extends Fake implements Wallets {
  static final wallet = _Wallet();

  @override
  Wallet getWallet(String walletId) => wallet;
}

class _Prefs extends ChangeNotifier implements Prefs {
  @override
  bool get externalCalls => false;

  @override
  String get currency => 'USD';

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Wallet extends Fake implements ZcashWallet {
  final prepared = <ZcashMovablePool>[];
  final cancelled = <TxData>[];
  Exception? refusal;

  /// The Sapling funds the wallet reports as movable.
  int sapling = 250000;

  final txData = TxData(
    raw: '00',
    txid: '77' * 32,
    vExtraData: Uint8List.fromList([1, 2, 3]),
    fee: _zatoshis(15000),
    recipients: [
      TxRecipient(
        address: 'u1own',
        amount: _zatoshis(234999),
        isChange: false,
        addressType: AddressType.zcashUnified,
      ),
    ],
  );

  @override
  Future<void> cancelSend({required TxData txData}) async =>
      cancelled.add(txData);
  var answer = Completer<void>();

  @override
  Zcash get cryptoCurrency => _coin;

  /// What the wallet says of a download of the Sapling parameters.
  final download = ValueNotifier<String?>(null);

  @override
  ValueListenable<String?> get preparationProgress => download;

  @override
  Future<Map<ZcashMovablePool, Amount>> movableFunds() async => {
    ZcashMovablePool.sapling: _zatoshis(sapling),
    ZcashMovablePool.transparent: _zatoshis(0),
  };

  /// What the view gave the move that is being prepared.
  void Function(int scannedBlocks, int totalBlocks)? reportRead;
  ZcashPreparationCancellation? cancellation;

  @override
  Future<TxData> prepareMoveToIronwood(
    ZcashMovablePool pool, {
    void Function(int scannedBlocks, int totalBlocks)? onSyncProgress,
    ZcashPreparationCancellation? cancellation,
  }) async {
    prepared.add(pool);
    reportRead = onSyncProgress;
    this.cancellation = cancellation;
    answer = Completer<void>();
    await answer.future;
    if (refusal != null) throw refusal!;
    return txData;
  }
}
