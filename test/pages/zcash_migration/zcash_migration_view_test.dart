import 'dart:async';
import 'dart:io';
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
import 'package:stackwallet/services/tor_service.dart';
import 'package:stackwallet/services/wallets.dart';
import 'package:stackwallet/services/event_bus/events/global/wallet_sync_status_changed_event.dart';
import 'package:stackwallet/services/event_bus/global_event_bus.dart';
import 'package:stackwallet/themes/stack_colors.dart';
import 'package:stackwallet/themes/theme_service.dart';
import 'package:stackwallet/utilities/amount/amount.dart';
import 'package:stackwallet/utilities/amount/amount_formatter.dart';
import 'package:stackwallet/utilities/amount/amount_unit.dart';
import 'package:stackwallet/utilities/prefs.dart';
import 'package:stackwallet/utilities/stack_file_system.dart';
import 'package:stackwallet/utilities/util.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/providers/wallet_info_provider.dart';
import 'package:stackwallet/wallets/models/tx_data.dart';
import 'package:stackwallet/wallets/wallet/impl/zcash_wallet.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_orchard_migration.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_send.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';
import 'package:stackwallet/widgets/desktop/desktop_dialog.dart';
import 'package:stackwallet/widgets/desktop/primary_button.dart';
import 'package:stackwallet/widgets/desktop/secondary_button.dart';

import '../../sample_data/theme_json.dart';
import '../send_view/support/fake_wallets.dart' show LegacyZcashAccounts;

final _coin = Zcash(CryptoCurrencyNetwork.main);

Amount _zatoshis(int value) =>
    Amount(rawValue: BigInt.from(value), fractionDigits: _coin.fractionDigits);

bool _enabled(WidgetTester tester, ZcashMovablePool pool) => tester
    .widget<PrimaryButton>(find.byKey(Key('zcash_move_${pool.name}')))
    .enabled;

const _noOrchard = ZcashOrchardMigration(orchardZatoshis: 0, chainHeight: 1000);

const _tooLittle =
    'Too little to move: a transfer moves 1000000 zatoshis at least and pays '
    'a fee of 15000 zatoshis, and the transaction that makes a note of that '
    'value pays 80000 zatoshis.';

ZcashMigrationStep _preparation(
  int height, {
  ZcashMigrationStepState state = ZcashMigrationStepState.planned,
  bool answered = false,
}) => ZcashMigrationStep(
  kind: ZcashMigrationStepKind.preparation,
  feeZatoshis: 80000,
  broadcastHeight: height,
  expiryHeight: height + 80,
  signedUntil: height + 80,
  state: state,
  txid: state == ZcashMigrationStepState.planned ? null : 'aa$height',
  answered: answered,
);

ZcashMigrationStep _transfer(
  int height,
  int denomination, {
  ZcashMigrationStepState state = ZcashMigrationStepState.planned,
  bool answered = false,
  String? failure,
  int? handedHeight,
}) => ZcashMigrationStep(
  kind: ZcashMigrationStepKind.transfer,
  broadcastHeight: height,
  expiryHeight: height + 80,
  signedUntil: height + 80,
  denominationZatoshis: denomination,
  feeZatoshis: 15000,
  state: state,
  txid: state == ZcashMigrationStepState.planned ? null : 'bb$height',
  answered: answered,
  failure: failure,
  handedHeight: handedHeight,
);

ZcashOrchardMigration _orchard(
  List<ZcashMigrationStep> steps, {
  int orchardZatoshis = 300000000,
  int? shiftedBlocks,
  bool outsideSpend = false,
  bool replan = false,
  bool observeOnly = false,
  bool stopped = false,
}) => ZcashOrchardMigration(
  orchardZatoshis: orchardZatoshis,
  chainHeight: 1000,
  record: ZcashMigrationRecord(
    steps: steps,
    plannedAtHeight: 900,
    residualZatoshis: 0,
    shiftedBlocks: shiftedBlocks,
    outsideSpend: outsideSpend,
    observeOnly: observeOnly,
    stopped: stopped,
    engine: {
      'tip': 1000,
      'order': [for (final (id, _) in steps.indexed) id],
      'action': replan ? 'replan' : 'broadcast',
      'id': steps.indexWhere((s) => s.state == ZcashMigrationStepState.built),
      'upcoming': {
        'id': steps.indexWhere(
          (s) => s.state == ZcashMigrationStepState.planned,
        ),
        'waits': false,
      },
    },
  ),
);

/// A migration two preparations and two transfers long, planned at block
/// 1000, of 1.6 ZEC in Orchard.
ZcashOrchardMigrationProposal _proposal() => ZcashOrchardMigrationProposal(
  record: ZcashMigrationRecord(
    steps: [
      _preparation(1010),
      _preparation(1020),
      _transfer(1100, 100000000),
      _transfer(1200, 50000000),
    ],
    plannedAtHeight: 1000,
    residualZatoshis: 9810000,
  ),
  orchardZatoshis: 160000000,
  migratedZatoshis: 150000000,
  feeZatoshis: 190000,
  chainHeight: 1000,
);

void main() {
  late platform.Platform originalPlatform;

  setUp(() => originalPlatform = Util.layoutPlatform);
  tearDown(() => Util.layoutPlatform = originalPlatform);

  Future<void> pump(
    WidgetTester tester,
    Widget home, {
    _Prefs? prefs,
    TorService? tor,
  }) async {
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
          prefsChangeNotifierProvider.overrideWithValue(prefs ?? _Prefs()),
          if (tor != null) pTorService.overrideWithValue(tor),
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
          orchard: _noOrchard,
          format: (amount) => '${amount.raw} zatoshis',
          onMove: moved.add,
          onPlanOrchard: () {},
          onRetryOrchard: () {},
          onSendOrchardNow: () {},
          onStopOrchard: () {},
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
    // A wallet without Orchard funds has no Orchard card.
    expect(find.byKey(const Key('zcash_movable_orchard')), findsNothing);
    expect(find.text('Orchard funds'), findsNothing);
  });

  group('the Orchard card', () {
    final actions = <String>[];

    Future<void> pumpPanel(
      WidgetTester tester,
      ZcashOrchardMigration orchard, {
      bool orchardBusy = false,
    }) {
      actions.clear();
      return pump(
        tester,
        Scaffold(
          body: ZcashMigrationPanel(
            funds: {
              ZcashMovablePool.sapling: _zatoshis(0),
              ZcashMovablePool.transparent: _zatoshis(0),
            },
            orchard: orchard,
            format: (amount) => '${amount.raw} zatoshis',
            onMove: (_) => actions.add('move'),
            onPlanOrchard: () => actions.add('plan'),
            onRetryOrchard: () => actions.add('retry'),
            onSendOrchardNow: () => actions.add('send'),
            onStopOrchard: () => actions.add('stop'),
            orchardBusy: orchardBusy,
          ),
        ),
      );
    }

    Finder key(String name) => find.byKey(Key(name));

    testWidgets('shows the balance at risk and plans its move', (tester) async {
      await pumpPanel(
        tester,
        const ZcashOrchardMigration(
          orchardZatoshis: 300000000,
          chainHeight: 1000,
        ),
      );

      expect(
        tester.widget<Text>(key('zcash_movable_orchard')).data,
        '300000000 zatoshis',
      );
      expect(find.textContaining('at risk'), findsOneWidget);
      expect(find.text('No migration is planned.'), findsOneWidget);
      expect(
        tester.widget<PrimaryButton>(key('zcash_plan_orchard')).label,
        'Plan the move',
      );
      expect(key('zcash_stop_orchard'), findsNothing);
      expect(key('zcash_retry_orchard'), findsNothing);
      expect(key('zcash_send_orchard_now'), findsNothing);

      await tester.tap(key('zcash_plan_orchard'));
      expect(actions, ['plan']);
    });

    testWidgets('a migration under way shows its progress, what waits, what '
        'is next, and what moved later', (tester) async {
      await pumpPanel(
        tester,
        _orchard([
          _preparation(950, state: ZcashMigrationStepState.mined),
          _preparation(
            990,
            state: ZcashMigrationStepState.sent,
            answered: true,
          ),
          _transfer(970, 100000000, state: ZcashMigrationStepState.mined),
          _transfer(1048, 50000000),
          _transfer(980, 10000000, state: ZcashMigrationStepState.refused),
        ], shiftedBlocks: 192),
      );

      expect(
        find.text('1 of 3 transfers mined, 100000000 zatoshis moved.'),
        findsOneWidget,
      );
      expect(
        find.text('A preparation transaction was sent and waits to be mined.'),
        findsOneWidget,
      );
      // 192 blocks of 75 seconds.
      expect(
        find.text(
          'Transactions could not be sent at their time: the wallet was '
          'closed or could not reach the node, or they waited for a '
          'preparation. The first is sent now, and the rest of the schedule '
          'moved about 4 hours later.',
        ),
        findsOneWidget,
      );
      // One that expired is planned again by the next sync: what waits for
      // the user is one a node refused.
      expect(
        find.text(
          'A node refused a transaction. The migration is paused '
          'until you choose Retry or Stop.',
        ),
        findsOneWidget,
      );
      // The transfer waits for the preparation: it is not named next yet.
      expect(find.textContaining('Next, a transfer'), findsNothing);
      expect(key('zcash_plan_orchard'), findsNothing);
      expect(key('zcash_send_orchard_now'), findsNothing);

      await tester.tap(key('zcash_retry_orchard'));
      await tester.tap(key('zcash_stop_orchard'));
      expect(actions, ['retry', 'stop']);

      // Once the preparations are mined, the transfer is next.
      await pumpPanel(
        tester,
        _orchard([
          _preparation(950, state: ZcashMigrationStepState.mined),
          _preparation(990, state: ZcashMigrationStepState.mined),
          _transfer(970, 100000000, state: ZcashMigrationStepState.mined),
          _transfer(1048, 50000000),
        ]),
      );
      // 48 blocks of 75 seconds.
      expect(
        find.text(
          'Next, a transfer of 50000000 zatoshis, at block 1048, in about 60 '
          'minutes.',
        ),
        findsOneWidget,
      );
    });

    testWidgets('a step that is due says so, and a preparation is named as '
        'one', (tester) async {
      await pumpPanel(
        tester,
        _orchard([_preparation(990), _transfer(1100, 100000000)]),
      );

      expect(
        find.text(
          'Next, a preparation transaction. The wallet checks the inputs '
          'and anchor before building it.',
        ),
        findsOneWidget,
      );
      expect(
        find.text('0 of 1 transfers mined, 0 zatoshis moved.'),
        findsOneWidget,
      );
      expect(key('zcash_retry_orchard'), findsNothing);
      expect(key('zcash_send_orchard_now'), findsNothing);
      expect(key('zcash_stop_orchard'), findsOneWidget);
    });

    testWidgets('a due transfer can still be waiting for an anchor', (
      tester,
    ) async {
      await pumpPanel(
        tester,
        ZcashOrchardMigration(
          orchardZatoshis: 300000000,
          chainHeight: 1000,
          record: ZcashMigrationRecord(
            steps: [_transfer(990, 100000000)],
            plannedAtHeight: 900,
            residualZatoshis: 0,
            engine: {
              'tip': 1000,
              'action': 'wait',
              'order': [0],
              'upcoming': {'id': 0, 'waits': false},
            },
          ),
        ),
      );
      expect(
        find.textContaining('checks the inputs and anchor'),
        findsOneWidget,
      );
      expect(find.textContaining('built at the next sync'), findsNothing);
    });

    testWidgets('a preparation that spends what an earlier one makes waits '
        'for it, and is not said to be due', (tester) async {
      await pumpPanel(
        tester,
        ZcashOrchardMigration(
          orchardZatoshis: 300000000,
          chainHeight: 1000,
          record: ZcashMigrationRecord(
            steps: [
              _preparation(
                980,
                state: ZcashMigrationStepState.sent,
                answered: true,
              ),
              const ZcashMigrationStep(
                kind: ZcashMigrationStepKind.preparation,
                broadcastHeight: 990,
                expiryHeight: 1070,
                feeZatoshis: 80000,
              ),
              _transfer(1100, 100000000),
            ],
            engine: {
              'tip': 1000,
              'order': [0, 1, 2],
              'upcoming': {'id': 1, 'waits': true},
            },
            plannedAtHeight: 900,
            residualZatoshis: 0,
          ),
        ),
      );
      expect(
        find.text(
          'Next, a preparation transaction, once the required preparations '
          'are mined.',
        ),
        findsOneWidget,
      );
      expect(find.textContaining('due now'), findsNothing);
    });

    testWidgets('a migration whose every transaction is mined is kept until '
        'the last is final, with nothing to press', (tester) async {
      await pumpPanel(
        tester,
        _orchard([
          _preparation(
            950,
            state: ZcashMigrationStepState.mined,
          ).minedAt(955, keepTransaction: false),
          const ZcashMigrationStep(
            kind: ZcashMigrationStepKind.transfer,
            broadcastHeight: 970,
            expiryHeight: 1050,
            denominationZatoshis: 100000000,
            feeZatoshis: 15000,
            state: ZcashMigrationStepState.sent,
            txid: 'bb970',
            transactionHex: '0c0d',
          ).minedAt(980, keepTransaction: true),
        ], orchardZatoshis: 0),
      );
      expect(
        find.text('1 of 1 transfers mined, 100000000 zatoshis moved.'),
        findsOneWidget,
      );
      // 80 blocks of 75 seconds.
      expect(
        find.text(
          'Every transaction of the migration is mined. The migration is kept '
          'until the last of them is too deep to leave the chain, at block '
          '1080, in about 2 hours, so that it is sent again if a '
          'reorganisation takes its block out.',
        ),
        findsOneWidget,
      );
      expect(key('zcash_stop_orchard'), findsNothing);
      expect(key('zcash_plan_orchard'), findsNothing);
      expect(key('zcash_send_orchard_now'), findsNothing);
    });

    testWidgets('a transaction the node did not answer can be sent now', (
      tester,
    ) async {
      await pumpPanel(
        tester,
        _orchard([
          _transfer(990, 100000000, state: ZcashMigrationStepState.sent),
          _transfer(1100, 50000000),
        ]),
      );

      expect(
        find.text(
          'A transaction was sent and the node did not answer. The wallet '
          'sends it again a while after its next sync, or now.',
        ),
        findsOneWidget,
      );
      // What comes after it is not said while it waits.
      expect(find.textContaining('Next,'), findsNothing);
      expect(key('zcash_retry_orchard'), findsNothing);

      await tester.tap(key('zcash_send_orchard_now'));
      expect(actions, ['send']);
    });

    testWidgets('what a node said when it refused transactions is shown, '
        'once for each reason', (tester) async {
      await pumpPanel(
        tester,
        _orchard([
          _transfer(
            980,
            100000000,
            state: ZcashMigrationStepState.refused,
            failure: 'bad-txns-orchard-anchor',
          ),
          _transfer(
            985,
            50000000,
            state: ZcashMigrationStepState.refused,
            failure: 'bad-txns-orchard-anchor',
          ),
          _transfer(
            990,
            10000000,
            state: ZcashMigrationStepState.refused,
            failure: 'tx-expiring-soon',
          ),
          _transfer(1100, 50000000),
        ]),
      );

      expect(
        find.text(
          'A node refused a transaction. The migration is paused '
          'until you choose Retry or Stop.',
        ),
        findsOneWidget,
      );
      expect(
        find.text('The node said: bad-txns-orchard-anchor; tx-expiring-soon.'),
        findsOneWidget,
      );
    });

    testWidgets('a built step goes before one the node did not answer that '
        'was the last handed over, and the card says so', (tester) async {
      await pumpPanel(
        tester,
        _orchard([
          _transfer(
            980,
            100000000,
            state: ZcashMigrationStepState.sent,
            handedHeight: 999,
          ),
          _transfer(995, 50000000, state: ZcashMigrationStepState.built),
        ]),
      );

      expect(
        find.text(
          'The next transaction is built and is sent shortly, or now. A '
          'transaction the node did not answer is sent again after it.',
        ),
        findsOneWidget,
      );
      expect(find.textContaining('A transaction was sent'), findsNothing);
      expect(key('zcash_send_orchard_now'), findsOneWidget);
    });

    testWidgets('a copy the node refused of a transaction it did not answer '
        'says what the node said', (tester) async {
      await pumpPanel(
        tester,
        _orchard([
          _transfer(
            990,
            100000000,
            state: ZcashMigrationStepState.sent,
            failure: 'bad-txns-orchard-anchor',
          ),
          _transfer(1100, 50000000),
        ]),
      );

      expect(
        find.text(
          'The node refused a copy of a transaction that was sent before: '
          'bad-txns-orchard-anchor. A node may have the one sent before. The '
          'wallet sends it again a while after its next sync, or now.',
        ),
        findsOneWidget,
      );
      expect(find.textContaining('did not answer'), findsNothing);
      expect(key('zcash_send_orchard_now'), findsOneWidget);
    });

    testWidgets('a transaction that is built and due can be sent now', (
      tester,
    ) async {
      await pumpPanel(
        tester,
        _orchard([
          _transfer(995, 100000000, state: ZcashMigrationStepState.built),
          _transfer(1100, 50000000),
        ]),
      );

      expect(
        find.text('The next transaction is built and is sent shortly.'),
        findsOneWidget,
      );
      expect(key('zcash_send_orchard_now'), findsOneWidget);

      // One built for a later block is not due, and is not sent now.
      await pumpPanel(
        tester,
        _orchard([
          _transfer(1005, 100000000, state: ZcashMigrationStepState.built),
        ]),
      );
      await tester.pump();
      expect(key('zcash_send_orchard_now'), findsNothing);
    });

    testWidgets(
      'a migration whose notes were spent another way must be stopped '
      'before a new plan',
      (tester) async {
        final steps = [
          _transfer(970, 100000000, state: ZcashMigrationStepState.mined),
          _transfer(990, 50000000, state: ZcashMigrationStepState.built),
          _transfer(1100, 10000000),
        ];
        await pumpPanel(tester, _orchard(steps, outsideSpend: true));

        expect(
          find.text(
            'Orchard funds of this wallet were spent outside the migration, so '
            'its schedule no longer fits what is left.',
          ),
          findsOneWidget,
        );
        // Nothing more is built or sent, and the card does not say otherwise.
        expect(find.textContaining('Next,'), findsNothing);
        expect(find.textContaining('sent shortly'), findsNothing);
        expect(key('zcash_plan_orchard'), findsNothing);
        expect(key('zcash_send_orchard_now'), findsNothing);
        expect(key('zcash_retry_orchard'), findsNothing);

        await tester.tap(key('zcash_stop_orchard'));
        expect(actions, ['stop']);

        // With nothing left in Orchard, or too little to move, there is
        // nothing to plan: the migration is stopped to clear it.
        for (final left in [0, 500000]) {
          actions.clear();
          await pumpPanel(
            tester,
            _orchard(steps, outsideSpend: true, orchardZatoshis: left),
          );
          await tester.pump();
          expect(key('zcash_plan_orchard'), findsNothing);
          expect(
            find.text(_tooLittle),
            left == 0 ? findsNothing : findsOneWidget,
          );
          await tester.tap(key('zcash_stop_orchard'));
          expect(actions, ['stop']);
        }
      },
    );

    testWidgets('a signed schedule that needs a new plan offers only Stop', (
      tester,
    ) async {
      final steps = [
        _transfer(990, 100000000, state: ZcashMigrationStepState.refused),
      ];
      await pumpPanel(
        tester,
        _orchard(steps, outsideSpend: true, replan: true, shiftedBlocks: 30),
      );
      expect(find.textContaining('Stop this migration before'), findsOneWidget);
      expect(find.textContaining('sent now'), findsNothing);
      expect(key('zcash_plan_orchard'), findsNothing);
      expect(key('zcash_retry_orchard'), findsNothing);
      expect(key('zcash_send_orchard_now'), findsNothing);
      await tester.tap(key('zcash_stop_orchard'));
      expect(actions, ['stop']);

      await pumpPanel(
        tester,
        _orchard(steps, outsideSpend: true, replan: true, stopped: true),
      );
      expect(find.textContaining('Stop this migration before'), findsNothing);
      expect(key('zcash_stop_orchard'), findsNothing);
      await tester.tap(key('zcash_plan_orchard'));
      expect(actions, ['plan']);
    });

    testWidgets('what a migration leaves in Orchard that is too little to '
        'move is not offered to plan', (tester) async {
      // 0.01 ZEC and its fee, without the preparation that makes a note of
      // that value, is too little.
      for (final orchard in [900000, 1050000]) {
        await pumpPanel(
          tester,
          ZcashOrchardMigration(orchardZatoshis: orchard, chainHeight: 1000),
        );
        await tester.pump();
        expect(find.text(_tooLittle), findsOneWidget);
        expect(key('zcash_plan_orchard'), findsNothing);
        expect(key('zcash_stop_orchard'), findsNothing);
      }

      // With the preparation's fee it is enough, and so is a note of
      // exactly 0.01 ZEC and its fee, which needs no preparation.
      await pumpPanel(
        tester,
        const ZcashOrchardMigration(
          orchardZatoshis: 1095000,
          chainHeight: 1000,
        ),
      );
      await tester.pump();
      expect(find.text('No migration is planned.'), findsOneWidget);
      expect(key('zcash_plan_orchard'), findsOneWidget);
      await pumpPanel(
        tester,
        const ZcashOrchardMigration(
          orchardZatoshis: 1015000,
          chainHeight: 1000,
          holdsSmallestTransfer: true,
        ),
      );
      await tester.pump();
      expect(find.text('No migration is planned.'), findsOneWidget);
      expect(key('zcash_plan_orchard'), findsOneWidget);
    });

    testWidgets('a migration whose first step is being built, before it is '
        'on file, says so', (tester) async {
      await pumpPanel(
        tester,
        const ZcashOrchardMigration(
          orchardZatoshis: 300000000,
          chainHeight: 1000,
          building: true,
        ),
      );
      await tester.pump();
      expect(
        find.text(
          'The migration is being started. This can take a few minutes.',
        ),
        findsOneWidget,
      );
      expect(find.text('No migration is planned.'), findsNothing);
    });

    testWidgets('a step being built says so, and the buttons wait while an '
        'action on the migration is under way', (tester) async {
      final steps = [_transfer(990, 100000000), _transfer(1100, 50000000)];
      await pumpPanel(
        tester,
        ZcashOrchardMigration(
          orchardZatoshis: 300000000,
          chainHeight: 1000,
          building: true,
          record: _orchard(steps).record,
        ),
      );
      expect(
        find.text(
          'The next transaction is being built. This can take a few minutes.',
        ),
        findsOneWidget,
      );
      expect(
        tester.widget<SecondaryButton>(key('zcash_stop_orchard')).enabled,
        isTrue,
      );
      await pumpPanel(tester, _orchard(steps), orchardBusy: true);
      await tester.pump();
      expect(
        tester.widget<SecondaryButton>(key('zcash_stop_orchard')).enabled,
        isFalse,
      );
    });

    testWidgets('a stopped migration says so, and what is left can be '
        'planned again once no transaction of it may still be mined', (
      tester,
    ) async {
      await pumpPanel(
        tester,
        _orchard([
          _transfer(990, 100000000, state: ZcashMigrationStepState.sent),
        ], stopped: true),
      );

      expect(
        find.text(
          'The migration was stopped. A transaction that was sent may still '
          'be mined.',
        ),
        findsOneWidget,
      );
      // A new plan would spend its notes again.
      expect(
        find.text(
          'A new migration can be planned once the transaction that was sent '
          'is mined, or block 1070 is past.',
        ),
        findsOneWidget,
      );
      expect(key('zcash_plan_orchard'), findsNothing);
      // A stopped migration builds nothing more, and offers nothing to send.
      expect(find.textContaining('did not answer'), findsNothing);
      expect(key('zcash_send_orchard_now'), findsNothing);
      expect(key('zcash_stop_orchard'), findsNothing);

      // Once it is mined.
      await pumpPanel(
        tester,
        _orchard([
          _transfer(990, 100000000, state: ZcashMigrationStepState.mined),
        ], stopped: true),
      );
      await tester.pump();
      expect(
        find.textContaining('A new migration can be planned'),
        findsNothing,
      );
      expect(
        tester.widget<PrimaryButton>(key('zcash_plan_orchard')).label,
        'Plan again',
      );

      // With nothing left in Orchard, there is nothing to plan.
      await pumpPanel(
        tester,
        _orchard(
          [_transfer(990, 100000000, state: ZcashMigrationStepState.mined)],
          stopped: true,
          orchardZatoshis: 0,
        ),
      );
      await tester.pump();
      expect(key('zcash_movable_orchard'), findsOneWidget);
      expect(key('zcash_plan_orchard'), findsNothing);
    });

    testWidgets('an unreadable migration from a newer wallet stays intact', (
      tester,
    ) async {
      for (final stopped in [false, true]) {
        await pumpPanel(
          tester,
          _orchard(
            [_transfer(990, 100000000, state: ZcashMigrationStepState.refused)],
            observeOnly: true,
            stopped: stopped,
          ),
        );
        expect(find.textContaining('Update the app'), findsOneWidget);
        expect(find.textContaining('or stop'), findsNothing);
        expect(key('zcash_plan_orchard'), findsNothing);
        expect(key('zcash_retry_orchard'), findsNothing);
        expect(key('zcash_stop_orchard'), findsNothing);
        expect(key('zcash_send_orchard_now'), findsNothing);
      }
    });

    testWidgets('an unreadable migration blocks Stop and replanning', (
      tester,
    ) async {
      for (final balance in [0, 300000000]) {
        await pumpPanel(
          tester,
          ZcashOrchardMigration(
            orchardZatoshis: balance,
            chainHeight: 1000,
            unreadable: true,
          ),
        );
        expect(
          find.textContaining('The migration on file could not be read.'),
          findsOneWidget,
        );
        expect(key('zcash_plan_orchard'), findsNothing);
        expect(key('zcash_stop_orchard'), findsNothing);
        expect(key('zcash_send_orchard_now'), findsNothing);
      }
    });
  });

  group('the review of a migration', () {
    String format(int zatoshis) => '$zatoshis zat';

    testWidgets('shows the whole schedule and its fees', (tester) async {
      Util.layoutPlatform = platform.FakePlatform(operatingSystem: 'android');
      await pump(
        tester,
        ZcashOrchardMigrationReview(proposal: _proposal(), format: format),
      );

      expect(
        tester
            .widget<Text>(find.byKey(const Key('zcash_orchard_summary')))
            .data,
        'This wallet holds 160000000 zat in Orchard. The migration moves '
        '150000000 zat to Ironwood in 2 transfers, for 190000 zat in fees. '
        '9810000 zat stays in Orchard for now: what is too little for a '
        'transfer and its fee, what was received too recently, and what is '
        'more than one migration moves, which a later one can.',
      );
      expect(
        find.text(
          '2 transactions split the funds into notes of the amounts below. '
          'Each pays a fee of 80000 zat.',
        ),
        findsOneWidget,
      );
      // Blocks of 75 seconds from block 1000.
      expect(
        find.text('Preparation at block 1010, in about 12 minutes'),
        findsOneWidget,
      );
      expect(
        find.text('Preparation at block 1020, in about 25 minutes'),
        findsOneWidget,
      );
      expect(
        find.textContaining('Each transfer pays a fee of 15000 zat.'),
        findsOneWidget,
      );
      expect(
        find.text('100000000 zat at block 1100, in about 2 hours'),
        findsOneWidget,
      );
      expect(
        find.text('50000000 zat at block 1200, in about 4 hours'),
        findsOneWidget,
      );
      // It does not promise what it cannot.
      expect(find.textContaining('not guaranteed'), findsOneWidget);
      expect(find.textContaining('automatic'), findsNothing);
    });

    testWidgets('without Tor, says what a node can learn and offers Tor', (
      tester,
    ) async {
      Util.layoutPlatform = platform.FakePlatform(operatingSystem: 'android');
      await pump(
        tester,
        ZcashOrchardMigrationReview(proposal: _proposal(), format: format),
      );

      expect(
        tester
            .widget<Text>(find.byKey(const Key('zcash_orchard_tor_status')))
            .data,
        'Tor is off. Each transaction is sent to the node straight from this '
        'device.',
      );
      expect(find.textContaining('sees the IP address'), findsOneWidget);
      expect(find.textContaining('A VPN you trust'), findsOneWidget);
      expect(find.byKey(const Key('zcash_orchard_use_tor')), findsOneWidget);
    });

    testWidgets('with Tor, says each transaction takes a circuit of its own', (
      tester,
    ) async {
      Util.layoutPlatform = platform.FakePlatform(operatingSystem: 'android');
      await pump(
        tester,
        ZcashOrchardMigrationReview(proposal: _proposal(), format: format),
        prefs: _Prefs()..useTor = true,
      );

      expect(
        tester
            .widget<Text>(find.byKey(const Key('zcash_orchard_tor_status')))
            .data,
        'Tor is on. Each transaction of the migration is sent through Tor on '
        'a circuit of its own, and waits while Tor is not connected. The sync '
        'before it reads what it needs from the chain the way every sync of '
        'the wallet does, about a minute before it is sent.',
      );
      expect(find.textContaining('sees the IP address'), findsOneWidget);
      expect(
        find.textContaining('can tie a transfer to this wallet'),
        findsOneWidget,
      );
      expect(find.byKey(const Key('zcash_orchard_use_tor')), findsNothing);
    });

    testWidgets('Turn on Tor starts it, and turns it on in the settings once '
        'it is connected, even after the review was left', (tester) async {
      Util.layoutPlatform = platform.FakePlatform(operatingSystem: 'android');
      final root = Directory.systemTemp.createTempSync('zcash_review_tor');
      addTearDown(() => root.deleteSync(recursive: true));
      StackFileSystem.setDesktopOverrideDir(root.path);
      final tor = _Tor();
      final prefs = _Prefs();
      await pump(
        tester,
        const Scaffold(body: SizedBox()),
        prefs: prefs,
        tor: tor,
      );
      final navigator = tester.state<NavigatorState>(find.byType(Navigator));
      final answer = navigator.push<bool>(
        MaterialPageRoute(
          builder: (_) => ZcashOrchardMigrationReview(
            proposal: _proposal(),
            format: format,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.ensureVisible(
        find.byKey(const Key('zcash_orchard_use_tor')),
      );
      await tester.tap(find.byKey(const Key('zcash_orchard_use_tor')));
      await tester.pump();
      // On a phone, Tor keeps its files in the app's own directory.
      expect(tor.initialized, root.path);
      expect(
        tester
            .widget<SecondaryButton>(
              find.byKey(const Key('zcash_orchard_use_tor')),
            )
            .label,
        'Connecting to Tor…',
      );
      // A migration is not started while it is not known how it is sent.
      expect(
        tester
            .widget<PrimaryButton>(find.byKey(const Key('zcash_start_orchard')))
            .enabled,
        isFalse,
      );
      expect(prefs.useTor, isFalse);

      await tester.ensureVisible(find.text('Cancel'));
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(await answer, isFalse);
      tor.started.complete();
      await tester.pumpAndSettle();
      expect(prefs.useTor, isTrue);
    });

    for (final os in ['android', 'linux']) {
      testWidgets('$os: starting it says yes, and leaving it says no', (
        tester,
      ) async {
        Util.layoutPlatform = platform.FakePlatform(operatingSystem: os);
        await pump(tester, const Scaffold(body: SizedBox()));
        final navigator = tester.state<NavigatorState>(find.byType(Navigator));
        Future<bool?> open() => os == 'android'
            ? navigator.push<bool>(
                MaterialPageRoute(
                  builder: (_) => ZcashOrchardMigrationReview(
                    proposal: _proposal(),
                    format: format,
                  ),
                ),
              )
            : showDialog<bool>(
                context: navigator.context,
                builder: (_) => DesktopDialog(
                  maxWidth: 720,
                  maxHeight: null,
                  child: ZcashOrchardMigrationReview(
                    proposal: _proposal(),
                    format: format,
                  ),
                ),
              );

        var answer = open();
        await tester.pumpAndSettle();
        await tester.ensureVisible(
          find.byKey(const Key('zcash_start_orchard')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('zcash_start_orchard')));
        await tester.pumpAndSettle();
        expect(await answer, isTrue);
        expect(find.byType(ZcashOrchardMigrationReview), findsNothing);

        answer = open();
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('Cancel'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        expect(await answer, isFalse);
        expect(find.byType(ZcashOrchardMigrationReview), findsNothing);
      });
    }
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

    testWidgets('$os: the Orchard move is planned, shown whole, and started '
        'only once the user agrees', (tester) async {
      Util.layoutPlatform = platform.FakePlatform(operatingSystem: os);
      final wallet = _Wallets.wallet
        ..resetOrchard()
        ..orchard = const ZcashOrchardMigration(
          orchardZatoshis: 160000000,
          chainHeight: 1000,
        );
      addTearDown(wallet.resetOrchard);
      await pump(tester, const ZcashMigrationView(walletId: 'zcash'));
      await tester.pump();
      expect(find.text('No migration is planned.'), findsOneWidget);

      // The user reads the schedule and leaves it: nothing starts.
      await tester.tap(find.byKey(const Key('zcash_plan_orchard')));
      await tester.pumpAndSettle();
      expect(find.byType(ZcashOrchardMigrationReview), findsOneWidget);
      expect(find.textContaining('Preparation at block 1010'), findsOneWidget);
      await tester.ensureVisible(find.text('Cancel'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(find.byType(ZcashOrchardMigrationReview), findsNothing);
      expect(wallet.started, isEmpty);

      // The user agrees: it starts, and the view shows it under way.
      await tester.tap(find.byKey(const Key('zcash_plan_orchard')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('zcash_start_orchard')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('zcash_start_orchard')));
      await tester.pumpAndSettle();
      expect(wallet.started, hasLength(1));
      expect(find.byType(ZcashOrchardMigrationReview), findsNothing);
      expect(find.byKey(const Key('zcash_plan_orchard')), findsNothing);
      expect(find.byKey(const Key('zcash_stop_orchard')), findsOneWidget);
      expect(
        find.textContaining('Next, a preparation transaction, at block 1010'),
        findsOneWidget,
      );
    });

    testWidgets('$os: a move the wallet cannot plan says why', (tester) async {
      Util.layoutPlatform = platform.FakePlatform(operatingSystem: os);
      final wallet = _Wallets.wallet
        ..resetOrchard()
        ..orchard = const ZcashOrchardMigration(
          orchardZatoshis: 5000000,
          chainHeight: 1000,
        )
        ..planRefusal = const ZcashMoveException(
          'This wallet has no confirmed Orchard funds to move.',
        );
      addTearDown(wallet.resetOrchard);
      await pump(tester, const ZcashMigrationView(walletId: 'zcash'));
      await tester.pump();

      await tester.tap(find.byKey(const Key('zcash_plan_orchard')));
      await tester.pumpAndSettle();
      expect(find.text('The migration was not planned'), findsOneWidget);
      expect(
        find.text('This wallet has no confirmed Orchard funds to move.'),
        findsOneWidget,
      );
      expect(find.byType(ZcashOrchardMigrationReview), findsNothing);
      expect(wallet.started, isEmpty);
    });

    testWidgets('$os: the view follows the migration as it is broadcast, '
        'without a sync', (tester) async {
      Util.layoutPlatform = platform.FakePlatform(operatingSystem: os);
      final wallet = _Wallets.wallet
        ..resetOrchard()
        ..orchard = _orchard([
          _transfer(995, 100000000, state: ZcashMigrationStepState.built),
        ]);
      addTearDown(wallet.resetOrchard);
      await pump(tester, const ZcashMigrationView(walletId: 'zcash'));
      await tester.pump();
      expect(
        find.text('The next transaction is built and is sent shortly.'),
        findsOneWidget,
      );

      wallet.orchard = _orchard([
        _transfer(
          995,
          100000000,
          state: ZcashMigrationStepState.sent,
          answered: true,
        ),
        _transfer(1100, 50000000),
      ]);
      wallet.changes.value++;
      await tester.pumpAndSettle();
      expect(find.textContaining('sent shortly'), findsNothing);
      expect(find.textContaining('at block 1100'), findsOneWidget);
    });

    testWidgets('$os: the migration is stopped only once the user confirms', (
      tester,
    ) async {
      Util.layoutPlatform = platform.FakePlatform(operatingSystem: os);
      final wallet = _Wallets.wallet
        ..resetOrchard()
        ..orchard = _orchard([_transfer(1100, 50000000)]);
      addTearDown(wallet.resetOrchard);
      await pump(tester, const ZcashMigrationView(walletId: 'zcash'));
      await tester.pump();

      await tester.tap(find.byKey(const Key('zcash_stop_orchard')));
      await tester.pumpAndSettle();
      expect(find.text('Stop the migration?'), findsOneWidget);
      expect(find.textContaining('will not send or retry'), findsOneWidget);
      expect(find.textContaining('may still be mined'), findsOneWidget);
      expect(find.textContaining('may retry'), findsNothing);
      expect(wallet.stops, 0);
      await tester.tap(find.byKey(const Key('zcash_stop_orchard_confirm')));
      await tester.pumpAndSettle();
      expect(wallet.stops, 1);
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

class _Tor extends Fake implements TorService {
  String? initialized;
  final started = Completer<void>();

  @override
  void init({required String torDataDirPath}) => initialized = torDataDirPath;

  @override
  Future<void> start() => started.future;
}

class _Prefs extends ChangeNotifier implements Prefs {
  @override
  bool useTor = false;

  @override
  bool get externalCalls => false;

  @override
  String get currency => 'USD';

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Wallet extends Fake with LegacyZcashAccounts implements ZcashWallet {
  @override
  String get walletId => 'zcash';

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

  /// Where the migration of the Orchard funds stands.
  ZcashOrchardMigration orchard = _noOrchard;
  final changes = ValueNotifier<int>(0);
  Exception? planRefusal;
  final started = <ZcashOrchardMigrationProposal>[];
  var stops = 0;

  void resetOrchard() {
    orchard = _noOrchard;
    planRefusal = null;
    started.clear();
    stops = 0;
  }

  @override
  ValueListenable<int> get orchardMigrationChanges => changes;

  @override
  Future<ZcashOrchardMigration> orchardMigration() async => orchard;

  @override
  Future<ZcashOrchardMigrationProposal> proposeOrchardMigration() async {
    if (planRefusal != null) throw planRefusal!;
    return _proposal();
  }

  @override
  Future<void> startOrchardMigration(
    ZcashOrchardMigrationProposal proposal,
  ) async {
    started.add(proposal);
    orchard = _orchard(
      proposal.record.steps,
      orchardZatoshis: proposal.orchardZatoshis,
    );
  }

  @override
  Future<void> stopOrchardMigration() async => stops++;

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
