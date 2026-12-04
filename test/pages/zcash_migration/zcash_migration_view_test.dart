import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:platform/platform.dart' as platform;
import 'package:stackwallet/models/isar/models/blockchain_data/address.dart';
import 'package:stackwallet/models/isar/stack_theme.dart';
import 'package:stackwallet/pages/send_view/confirm_transaction_view.dart';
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

ZcashOrchardMigration _orchard({
  int movable = 0,
  int transfersLeft = 0,
  int chainHeight = 1000,
  int? nextAmount,
  int? nextHeight,
  bool nextWasSent = false,
  int secondsPerBlock = 75,
}) => ZcashOrchardMigration(
  movable: _zatoshis(movable),
  transfersLeft: transfersLeft,
  chainHeight: chainHeight,
  nextAmount: nextAmount == null ? null : _zatoshis(nextAmount),
  nextHeight: nextHeight,
  nextWasSent: nextWasSent,
  secondsPerBlock: secondsPerBlock,
);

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
            ZcashMovablePool.orchard: _zatoshis(0),
          },
          orchard: _orchard(),
          format: (amount) => '${amount.raw} zatoshis',
          onMove: moved.add,
          onScheduleOrchard: () {},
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

    await tester.tap(find.byKey(const Key('zcash_move_transparent')));
    await tester.tap(find.byKey(const Key('zcash_move_sapling')));
    expect(moved, [ZcashMovablePool.sapling]);

    // A wallet without Orchard funds has nothing to schedule.
    expect(find.text('Nothing to move.'), findsOneWidget);
    expect(
      tester
          .widget<PrimaryButton>(
            find.byKey(const Key('zcash_schedule_orchard')),
          )
          .enabled,
      isFalse,
    );
  });

  testWidgets('the Orchard funds move one scheduled transaction at a time', (
    tester,
  ) async {
    final moved = <ZcashMovablePool>[];
    var scheduled = 0;
    Future<void> show(ZcashOrchardMigration orchard) => pump(
      tester,
      Scaffold(
        body: ZcashMigrationPanel(
          funds: {
            ZcashMovablePool.sapling: _zatoshis(0),
            ZcashMovablePool.transparent: _zatoshis(0),
            ZcashMovablePool.orchard: orchard.movable,
          },
          orchard: orchard,
          format: (amount) => '${amount.raw} zatoshis',
          onMove: moved.add,
          onScheduleOrchard: () => scheduled++,
        ),
      ),
    );
    String status() => tester
        .widget<Text>(find.byKey(const Key('zcash_orchard_status')))
        .data!;

    // Nothing is scheduled: the one button draws the next transaction.
    await show(_orchard(movable: 370000000, transfersLeft: 4));
    expect(
      tester.widget<Text>(find.byKey(const Key('zcash_movable_orchard'))).data,
      '370000000 zatoshis in 4 transactions',
    );
    expect(status(), 'No transaction is scheduled.');
    expect(find.byKey(const Key('zcash_move_orchard')), findsNothing);
    await tester.tap(find.byKey(const Key('zcash_schedule_orchard')));
    expect(scheduled, 1);

    // Scheduled for a later block: it cannot be moved yet.
    await show(
      _orchard(
        movable: 370000000,
        transfersLeft: 4,
        chainHeight: 1000,
        nextAmount: 200000000,
        nextHeight: 1144,
      ),
    );
    expect(
      status(),
      'The next transaction, of 200000000 zatoshis, is scheduled for block '
      '1144, in about 3 hours.',
    );
    expect(find.byKey(const Key('zcash_schedule_orchard')), findsNothing);
    expect(_enabled(tester, ZcashMovablePool.orchard), isFalse);
    await tester.tap(find.byKey(const Key('zcash_move_orchard')));
    expect(moved, isEmpty);

    // The chain reached its block.
    await show(
      _orchard(
        movable: 370000000,
        transfersLeft: 4,
        chainHeight: 1144,
        nextAmount: 200000000,
        nextHeight: 1144,
      ),
    );
    expect(status(), 'The next transaction, of 200000000 zatoshis, is ready.');
    expect(_enabled(tester, ZcashMovablePool.orchard), isTrue);
    await tester.tap(find.byKey(const Key('zcash_move_orchard')));
    expect(moved, [ZcashMovablePool.orchard]);

    // Sent and not mined: the same transaction can be sent again.
    await show(
      _orchard(
        movable: 370000000,
        transfersLeft: 4,
        chainHeight: 1150,
        nextAmount: 200000000,
        nextHeight: 1144,
        nextWasSent: true,
      ),
    );
    expect(status(), contains('was sent and is not mined yet'));
    expect(find.text('Send again'), findsOneWidget);
    expect(_enabled(tester, ZcashMovablePool.orchard), isTrue);

    // One transaction left, due in under an hour and a half.
    await show(
      _orchard(
        movable: 1000000,
        transfersLeft: 1,
        chainHeight: 1000,
        nextAmount: 1000000,
        nextHeight: 1040,
        secondsPerBlock: 25,
      ),
    );
    expect(
      tester.widget<Text>(find.byKey(const Key('zcash_movable_orchard'))).data,
      '1000000 zatoshis in 1 transaction',
    );
    expect(status(), contains('in about 16 minutes.'));
  });

  for (final os in ['android', 'linux']) {
    testWidgets('$os: the view shows the wallet\'s funds and says why a move '
        'was refused', (tester) async {
      Util.layoutPlatform = platform.FakePlatform(operatingSystem: os);
      final wallet = _Wallets.wallet
        ..prepared.clear()
        ..scheduled.clear()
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
      // The loading dialog is up until the wallet answers.
      wallet.answer.complete();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      expect(wallet.prepared, [ZcashMovablePool.sapling]);
      expect(find.text('The funds were not moved'), findsOneWidget);
      // The Orchard funds were read without scheduling anything.
      expect(wallet.scheduled, [false]);
      expect(
        find.text(
          'These Sapling funds were received more than 20000 blocks ago.',
        ),
        findsOneWidget,
      );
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

    testWidgets('$os: scheduling the next Orchard transaction shows when it '
        'is due', (tester) async {
      Util.layoutPlatform = platform.FakePlatform(operatingSystem: os);
      final wallet = _Wallets.wallet
        ..prepared.clear()
        ..scheduled.clear()
        ..refusal = null;
      await pump(tester, const ZcashMigrationView(walletId: 'zcash'));
      await tester.pump();
      expect(find.text('No transaction is scheduled.'), findsOneWidget);

      await tester.tap(find.byKey(const Key('zcash_schedule_orchard')));
      await tester.pumpAndSettle();

      expect(wallet.scheduled, [false, true]);
      expect(
        tester.widget<Text>(find.byKey(const Key('zcash_orchard_status'))).data,
        contains('is scheduled for block 1144'),
      );
      expect(_enabled(tester, ZcashMovablePool.orchard), isFalse);
      expect(wallet.prepared, isEmpty);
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
      wallet.refusal = const ZcashMoveCancelledException();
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
      await pump(tester, const ZcashMigrationView(walletId: 'zcash'));
      await tester.pump();
      expect(_enabled(tester, ZcashMovablePool.sapling), isTrue);

      await tester.tap(find.byKey(const Key('zcash_move_sapling')));
      await tester.pump();
      wallet.answer.complete();
      await tester.pumpAndSettle();

      // The confirmation reports the send, and is left.
      wallet.sapling = 0;
      tester
          .widget<ConfirmTransactionView>(find.byType(ConfirmTransactionView))
          .onSuccess();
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

  /// Whether each read of the Orchard funds asked to schedule a transaction.
  final scheduled = <bool>[];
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

  @override
  Future<Map<ZcashMovablePool, Amount>> movableFunds() async => {
    ZcashMovablePool.sapling: _zatoshis(sapling),
    ZcashMovablePool.transparent: _zatoshis(0),
    ZcashMovablePool.orchard: _zatoshis(370000000),
  };

  /// What the view gave the move that is being prepared.
  void Function(int scannedBlocks, int totalBlocks)? reportRead;
  ZcashMoveCancellation? cancellation;

  @override
  Future<ZcashOrchardMigration> orchardMigration({
    bool schedule = false,
  }) async {
    scheduled.add(schedule);
    return scheduled.contains(true)
        ? _orchard(
            movable: 370000000,
            transfersLeft: 4,
            nextAmount: 200000000,
            nextHeight: 1144,
          )
        : _orchard(movable: 370000000, transfersLeft: 4);
  }

  @override
  Future<TxData> prepareMoveToIronwood(
    ZcashMovablePool pool, {
    void Function(int scannedBlocks, int totalBlocks)? onWitnessProgress,
    ZcashMoveCancellation? cancellation,
  }) async {
    prepared.add(pool);
    reportRead = onWitnessProgress;
    this.cancellation = cancellation;
    answer = Completer<void>();
    await answer.future;
    if (refusal != null) throw refusal!;
    return txData;
  }
}
