import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_orchard_migration.dart';
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

void main() {
  final parameters = zcash.Zip318Parameters.forNetwork(
    zcash.ZcashConsensusNetwork.regtest,
    regtestNu63ActivationHeight: 40,
  );
  int expiry(int height) =>
      zcash.Zip318Schedule.canonicalExpiryHeight(height, parameters);

  String nf(int i) => i.toRadixString(16).padLeft(2, '0') * 32;

  ZcashMigrationStep preparation(
    int broadcast, {
    List<ZcashMigrationInput> inputs = const [],
    List<int> outputs = const [200015000],
    ZcashMigrationStepState state = ZcashMigrationStepState.planned,
    String? txid,
    List<String> spends = const [],
    bool answered = false,
  }) => ZcashMigrationStep(
    kind: ZcashMigrationStepKind.preparation,
    broadcastHeight: broadcast,
    expiryHeight: expiry(broadcast),
    inputs: inputs,
    outputs: outputs,
    state: state,
    txid: txid,
    transactionHex: txid == null ? null : '0a0b',
    spends: spends,
    answered: answered,
  );

  ZcashMigrationStep transfer(
    int broadcast, {
    int denomination = 200000000,
    ZcashMigrationStepState state = ZcashMigrationStepState.planned,
    String? txid,
    List<String> spends = const [],
    bool answered = false,
    int? expiryHeight,
  }) => ZcashMigrationStep(
    kind: ZcashMigrationStepKind.transfer,
    broadcastHeight: broadcast,
    expiryHeight: expiryHeight ?? expiry(broadcast),
    denominationZatoshis: denomination,
    fundingZatoshis: denomination + 15000,
    state: state,
    txid: txid,
    transactionHex: txid == null ? null : '0c0d',
    spends: spends,
    answered: answered,
  );

  ZcashMigrationRecord record(
    List<ZcashMigrationStep> steps, {
    bool outside = false,
    bool stopped = false,
  }) => ZcashMigrationRecord(
    steps: steps,
    plannedAtHeight: 1000,
    residualZatoshis: 0,
    outsideSpend: outside,
    stopped: stopped,
  );

  ZcashMigrationNote note(int i, int value, {String tx = 'ff', int h = 990}) =>
      (nullifier: nf(i), value: value, tx: tx * 32, height: h);

  zcash.ZcashScannedNote scanned(int i, int value) => zcash.ZcashScannedNote(
    height: 990,
    tx: 'ee' * 32,
    output: i,
    value: value,
    pool: 'orchard',
    nullifier: nf(i),
  );

  group('a plan', () {
    // Layer 0 splits the note at index 0; layer 1 spends what layer 0 left
    // with the note at index 2. The note at index 1 funds a transfer as it
    // is.
    final plan = zcash.Zip318MigrationPlan.fromJson({
      'transfers': [
        {
          'denomination_zatoshis': 200000000,
          'funding_zatoshis': 200015000,
          'broadcast_height': 1100,
          'expiry_height': 69120,
        },
        {
          'denomination_zatoshis': 50000000,
          'funding_zatoshis': 50015000,
          'broadcast_height': 1300,
          'expiry_height': 69120,
        },
        {
          'denomination_zatoshis': 100000000,
          'funding_zatoshis': 100015000,
          'broadcast_height': 1050,
          'expiry_height': 69120,
        },
      ],
      'preparation': [
        [
          {
            'broadcast_height': 1010,
            'expiry_height': 69120,
            'inputs': [
              {'wallet': 0, 'value_zatoshis': 300000000},
            ],
            'outputs': [
              {'kind': 'funding', 'value_zatoshis': 200015000},
              {'kind': 'intermediate', 'value_zatoshis': 99905000},
            ],
          },
        ],
        [
          {
            'broadcast_height': 1040,
            'expiry_height': 69120,
            'inputs': [
              {
                'layer': 0,
                'transaction': 0,
                'output': 1,
                'value_zatoshis': 99905000,
              },
              {'wallet': 2, 'value_zatoshis': 10000000},
            ],
            'outputs': [
              {'kind': 'funding', 'value_zatoshis': 50015000},
              {'kind': 'change', 'value_zatoshis': 59810000},
            ],
          },
        ],
      ],
      'direct_funding': [
        {'wallet': 1},
      ],
      'residual_zatoshis': 59810000,
      'transfer_fee_zatoshis': 15000,
      'preparation_fee_zatoshis': 160000,
      'migrated_zatoshis': 350000000,
    });
    final notes = [
      scanned(0, 300000000),
      scanned(1, 100015000),
      scanned(2, 10000000),
    ];

    test('becomes the preparations in layer order, then the transfers in '
        'the order of their blocks', () {
      final migration = ZcashMigrationRecord.fromPlan(
        plan: plan,
        notes: notes,
        plannedAtHeight: 1000,
      );
      expect(migration.plannedAtHeight, 1000);
      expect(migration.residualZatoshis, 59810000);
      expect(migration.steps.map((step) => step.kind), [
        ZcashMigrationStepKind.preparation,
        ZcashMigrationStepKind.preparation,
        ZcashMigrationStepKind.transfer,
        ZcashMigrationStepKind.transfer,
        ZcashMigrationStepKind.transfer,
      ]);
      expect(migration.steps.map((step) => step.broadcastHeight), [
        1010,
        1040,
        1050,
        1100,
        1300,
      ]);
      expect(
        migration.steps.map((step) => step.state),
        everyElement(ZcashMigrationStepState.planned),
      );

      final first = migration.steps[0];
      expect(first.inputs.single.nullifier, nf(0));
      expect(first.inputs.single.step, isNull);
      expect(first.inputs.single.valueZatoshis, 300000000);
      expect(first.outputs, [200015000, 99905000]);
      expect(first.feeZatoshis, zcash.zip318PreparationFeeZatoshis);

      // A prior output is named by the place of the step that makes it.
      final second = migration.steps[1];
      expect(second.inputs.first.step, 0);
      expect(second.inputs.first.nullifier, isNull);
      expect(second.inputs.first.valueZatoshis, 99905000);
      expect(second.inputs.last.nullifier, nf(2));
      expect(second.outputs, [50015000, 59810000]);

      final transfers = migration.transfers.toList();
      expect(transfers.map((step) => step.denominationZatoshis), [
        100000000,
        200000000,
        50000000,
      ]);
      expect(transfers.map((step) => step.fundingZatoshis), [
        100015000,
        200015000,
        50015000,
      ]);
      expect(transfers.map((step) => step.feeZatoshis), everyElement(15000));
      expect(transfers.map((step) => step.inputs), everyElement(isEmpty));
      expect(migration.preparations, hasLength(2));
      expect(migration.isDone, isFalse);
    });
  });

  group('JSON', () {
    test('keeps every state of a step and every field of a record', () {
      for (final state in ZcashMigrationStepState.values) {
        final step = ZcashMigrationStep(
          kind: ZcashMigrationStepKind.preparation,
          broadcastHeight: 1010,
          expiryHeight: 69120,
          inputs: [
            ZcashMigrationInput.note(nullifier: nf(1), valueZatoshis: 7),
            const ZcashMigrationInput.prior(step: 0, valueZatoshis: 8),
          ],
          outputs: const [3, 4],
          state: state,
          txid: 'ab' * 32,
          transactionHex: '0a0b',
          spends: [nf(1)],
          answered: true,
          minedHeight: 1012,
          failure: 'refused',
        );
        expect(ZcashMigrationStep.fromJson(step.toJson()).toJson(), {
          'kind': 'preparation',
          'broadcast': 1010,
          'expiry': 69120,
          'inputs': [
            {'note': nf(1), 'value': 7},
            {'step': 0, 'value': 8},
          ],
          'outputs': [3, 4],
          'state': state.name,
          'txid': 'ab' * 32,
          'tx': '0a0b',
          'spends': [nf(1)],
          'answered': true,
          'mined': 1012,
          'failure': 'refused',
        });
      }
      final planned = transfer(1100, denomination: 50000000);
      final read = ZcashMigrationStep.fromJson(planned.toJson());
      expect(read.toJson(), planned.toJson());
      expect(read.kind, ZcashMigrationStepKind.transfer);
      expect(read.denominationZatoshis, 50000000);
      expect(read.fundingZatoshis, 50015000);
      expect(read.answered, isFalse);
      expect(read.txid, isNull);
      expect(read.spends, isEmpty);

      final full = ZcashMigrationRecord(
        steps: [preparation(1010), planned],
        plannedAtHeight: 1000,
        residualZatoshis: 1234,
        shiftedBlocks: 300,
        shiftedAt: 1400,
        outsideSpend: true,
        stopped: true,
      );
      final again = ZcashMigrationRecord.fromJson(full.toJson());
      expect(again.toJson(), full.toJson());
      expect(again.shiftedBlocks, 300);
      expect(again.shiftedAt, 1400);
      expect(again.outsideSpend, isTrue);
      expect(again.stopped, isTrue);
      expect(again.residualZatoshis, 1234);

      final bare = ZcashMigrationRecord.fromJson(record([planned]).toJson());
      expect(bare.shiftedBlocks, isNull);
      expect(bare.shiftedAt, isNull);
      expect(bare.outsideSpend, isFalse);
      expect(bare.stopped, isFalse);
      expect(record([planned]).toJson().keys, ['steps', 'planned', 'residual']);
    });
  });

  group('reconcile', () {
    ZcashMigrationRecord reconcile(
      ZcashMigrationRecord migration, {
      List<ZcashMigrationNote> unspent = const [],
      Map<String, int> mined = const {},
      int chainHeight = 1100,
      bool atOpen = false,
    }) => ZcashOrchardMigrationSchedule.reconcile(
      record: migration,
      unspent: unspent,
      minedHeights: mined,
      chainHeight: chainHeight,
      parameters: parameters,
      atOpen: atOpen,
    );

    test('a step a block holds is mined, whatever the case of its txid, '
        'and its transaction is kept until that block is final', () {
      final out = reconcile(
        record([
          preparation(
            1010,
            state: ZcashMigrationStepState.sent,
            txid: 'AB' * 32,
            spends: [nf(1)],
          ),
          transfer(1100),
        ]),
        unspent: [note(2, 200015000)],
        mined: {'ab' * 32: 1020},
      );
      expect(out.steps.first.state, ZcashMigrationStepState.mined);
      expect(out.steps.first.minedHeight, 1020);
      expect(out.steps.first.txid, 'AB' * 32);
      expect(out.steps.first.spends, [nf(1)]);
      expect(out.steps.first.transactionHex, '0a0b');
      expect(out.outsideSpend, isFalse);
      final settled = reconcile(
        out,
        unspent: [note(2, 200015000)],
        mined: {'ab' * 32: 1020},
        chainHeight: 1020 + ZcashOrchardMigrationSchedule.finalDepth,
      );
      expect(settled.steps.first.state, ZcashMigrationStepState.mined);
      expect(settled.steps.first.transactionHex, isNull);
    });

    test('a step whose block left the chain before it was final is out '
        'again, with what spends its notes, and the migration goes on', () {
      // The preparation spent note 1 and made note 2, which a second
      // preparation spends and a transfer is funded by. A reorganisation
      // took its block out: note 1 is unspent again, and note 2 is gone.
      final migration = record([
        preparation(
          1010,
          state: ZcashMigrationStepState.sent,
          txid: 'ab' * 32,
          spends: [nf(1)],
        ),
        preparation(
          1030,
          inputs: [
            const ZcashMigrationInput.prior(step: 0, valueZatoshis: 400030000),
          ],
          outputs: [200015000, 200015000],
          state: ZcashMigrationStepState.built,
          txid: 'ac' * 32,
          spends: [nf(2)],
        ),
        transfer(1200),
      ]);
      final mined = reconcile(
        migration,
        unspent: [note(2, 400030000)],
        mined: {'ab' * 32: 1020},
      );
      expect(mined.steps.first.state, ZcashMigrationStepState.mined);
      final reorganised = reconcile(
        mined,
        unspent: [note(1, 500000000)],
        chainHeight: 1101,
      );
      expect(reorganised.outsideSpend, isFalse);
      expect(reorganised.steps[0].state, ZcashMigrationStepState.sent);
      expect(reorganised.steps[0].answered, isTrue);
      expect(reorganised.steps[0].transactionHex, '0a0b');
      expect(reorganised.steps[0].minedHeight, isNull);
      // The step that spends what it made is built again once it is mined.
      expect(reorganised.steps[1].state, ZcashMigrationStepState.planned);
      expect(reorganised.steps[1].txid, isNull);
      expect(
        ZcashOrchardMigrationSchedule.nextToSend(reorganised, 1101),
        0,
        reason: 'it is handed to a node again',
      );
      // A block that is final stays: what it spent is not the wallet's again.
      final settled = reconcile(
        mined,
        unspent: [note(2, 400030000)],
        mined: {'ab' * 32: 1020},
        chainHeight: 1020 + ZcashOrchardMigrationSchedule.finalDepth,
      );
      expect(
        reconcile(
          settled,
          unspent: [note(1, 500000000)],
          chainHeight: 1021 + ZcashOrchardMigrationSchedule.finalDepth,
        ).steps.first.state,
        ZcashMigrationStepState.mined,
      );
    });

    test('a step whose block left the chain while the wallet was closed is '
        'out again when it opens a hundred blocks later', () {
      // The last sync saw it mined 20 blocks deep, so it kept its
      // transaction. The block left the chain while the wallet was closed.
      final mined = reconcile(
        record([
          preparation(
            1010,
            state: ZcashMigrationStepState.sent,
            txid: 'ab' * 32,
            spends: [nf(1)],
          ),
          transfer(1300),
        ]),
        unspent: [note(2, 200015000)],
        mined: {'ab' * 32: 1020},
        chainHeight: 1040,
      );
      expect(mined.steps.first.transactionHex, '0a0b');
      final opened = reconcile(
        mined,
        unspent: [note(1, 200015000)],
        chainHeight: 1020 + ZcashOrchardMigrationSchedule.finalDepth + 30,
        atOpen: true,
      );
      expect(opened.outsideSpend, isFalse);
      expect(opened.steps.first.state, ZcashMigrationStepState.sent);
      expect(opened.steps.first.transactionHex, '0a0b');
    });

    test('a step out at its expiry height expired', () {
      final sent = transfer(
        1050,
        state: ZcashMigrationStepState.sent,
        txid: 'cd' * 32,
        spends: [nf(1)],
        expiryHeight: 1090,
      );
      final unspent = [note(1, 200015000)];
      expect(
        reconcile(
          record([sent]),
          unspent: unspent,
          chainHeight: 1089,
        ).steps.single.state,
        ZcashMigrationStepState.sent,
      );
      expect(
        reconcile(
          record([sent]),
          unspent: unspent,
          chainHeight: 1090,
        ).steps.single.state,
        ZcashMigrationStepState.expired,
      );
      final built = transfer(
        1050,
        state: ZcashMigrationStepState.built,
        txid: 'cd' * 32,
        spends: [nf(1)],
        expiryHeight: 1090,
      );
      expect(
        reconcile(
          record([built]),
          unspent: unspent,
          chainHeight: 1095,
        ).steps.single.state,
        ZcashMigrationStepState.expired,
      );
    });

    test('a step whose note another transaction spent is invalid, and the '
        'migration was spent outside', () {
      final out = reconcile(
        record([
          transfer(
            1050,
            state: ZcashMigrationStepState.sent,
            txid: 'cd' * 32,
            spends: [nf(1)],
          ),
        ]),
      );
      expect(out.steps.single.state, ZcashMigrationStepState.invalid);
      expect(out.outsideSpend, isTrue);

      final planned = reconcile(
        record([
          preparation(
            1200,
            inputs: [
              ZcashMigrationInput.note(
                nullifier: nf(3),
                valueZatoshis: 300000000,
              ),
            ],
          ),
        ]),
        unspent: [note(4, 300000000)],
      );
      expect(planned.steps.single.state, ZcashMigrationStepState.invalid);
      expect(planned.outsideSpend, isTrue);
    });

    test('once the preparations are mined, a transfer without a free note of '
        'its funding value means the migration was spent outside', () {
      ZcashMigrationRecord reconcile(
        ZcashMigrationRecord migration, {
        List<ZcashMigrationNote> unspent = const [],
      }) => ZcashOrchardMigrationSchedule.reconcile(
        record: migration,
        unspent: unspent,
        minedHeights: {'ab' * 32: 1010},
        chainHeight: 1100,
        parameters: parameters,
      );
      final migration = record([
        preparation(
          1010,
          state: ZcashMigrationStepState.mined,
          txid: 'ab' * 32,
          spends: [nf(1)],
        ),
        transfer(1200),
        transfer(1300, denomination: 50000000),
        transfer(
          1050,
          state: ZcashMigrationStepState.sent,
          txid: 'cd' * 32,
          spends: [nf(5)],
        ),
      ]);
      // The note the sent transfer spends is not free for the others.
      final both = [note(5, 200015000), note(6, 200015000), note(7, 50015000)];
      expect(reconcile(migration, unspent: both).outsideSpend, isFalse);
      expect(
        reconcile(migration, unspent: both.sublist(0, 2)).outsideSpend,
        isTrue,
      );
      expect(
        reconcile(
          migration,
          unspent: [note(5, 200015000), note(7, 50015000)],
        ).outsideSpend,
        isTrue,
      );
      // An expired transfer waits for its note as a planned one does.
      final expired = record([
        transfer(
          1050,
          state: ZcashMigrationStepState.expired,
          txid: 'cd' * 32,
          spends: [nf(5)],
        ),
      ]);
      expect(
        reconcile(expired, unspent: [note(5, 200015000)]).outsideSpend,
        isFalse,
      );
      expect(reconcile(expired).outsideSpend, isTrue);

      // While a preparation is not mined, its notes may not exist yet.
      final preparing = record([
        preparation(
          1010,
          state: ZcashMigrationStepState.sent,
          txid: 'ae' * 32,
          spends: [nf(1)],
        ),
        transfer(1200),
      ]);
      expect(
        reconcile(preparing, unspent: [note(1, 300000000)]).outsideSpend,
        isFalse,
      );
    });

    test('at open, the steps left to send move later when one is overdue, '
        'and at another sync when one is later than the slip', () {
      final migration = record([transfer(1000), transfer(1200)]);
      final unspent = [note(1, 200015000), note(2, 200015000)];
      final later = reconcile(
        migration,
        unspent: unspent,
        chainHeight: 1500,
        atOpen: true,
      );
      expect(later.steps.map((step) => step.broadcastHeight), [1500, 1700]);
      expect(later.shiftedBlocks, 500);
      // At another sync, a step as late as the slip keeps its block, and
      // one later than it moves with the rest.
      final slip =
          ZcashOrchardMigrationSchedule.slipReferenceBlocks *
          parameters.blockSpacing.blocksPerReferenceBlock(1000);
      final unmoved = reconcile(
        migration,
        unspent: unspent,
        chainHeight: 1000 + slip,
      );
      expect(unmoved.steps.map((step) => step.broadcastHeight), [1000, 1200]);
      expect(unmoved.shiftedBlocks, isNull);
      final moved = reconcile(
        migration,
        unspent: unspent,
        chainHeight: 1000 + slip + 1,
      );
      expect(moved.steps.map((step) => step.broadcastHeight), [
        1000 + slip + 1,
        1200 + slip + 1,
      ]);
      expect(moved.shiftedBlocks, slip + 1);
      // Not once it was spent outside: it is planned again instead.
      final outside = reconcile(
        record([transfer(1000), transfer(1200)]),
        unspent: [note(1, 200015000)],
        chainHeight: 1500,
        atOpen: true,
      );
      expect(outside.outsideSpend, isTrue);
      expect(outside.steps.map((step) => step.broadcastHeight), [1000, 1200]);
    });

    test('at open, a step sent with no answer, which is sent again now, '
        'counts as the earliest: the next keeps its distance after it', () {
      final opened = reconcile(
        record([
          transfer(
            1000,
            state: ZcashMigrationStepState.sent,
            txid: 'cd' * 32,
            spends: [nf(1)],
          ),
          transfer(1200),
        ]),
        unspent: [note(1, 200015000), note(2, 200015000)],
        chainHeight: 1500,
        atOpen: true,
      );
      expect(opened.steps.map((step) => step.broadcastHeight), [1000, 1700]);
      expect(opened.shiftedBlocks, 500);
      // Opened again a block later, before a node answered it: the steps
      // keep the times the first open gave them.
      final reopened = reconcile(
        opened,
        unspent: [note(1, 200015000), note(2, 200015000)],
        chainHeight: 1501,
        atOpen: true,
      );
      expect(reopened.steps.map((step) => step.broadcastHeight), [1000, 1700]);
      // Opened again once the next step is late, still before a node
      // answered: the step with no answer is sent again now, as at the
      // first open, and the next keeps its distance after it, which counts
      // from the time that open gave it to be sent again.
      final late = reconcile(
        opened,
        unspent: [note(1, 200015000), note(2, 200015000)],
        chainHeight: 1800,
        atOpen: true,
      );
      expect(late.steps.map((step) => step.broadcastHeight), [1000, 2000]);
      expect(late.shiftedAt, 1800);
      // Or from when a broadcast last handed it over, when that came later.
      final handed = reconcile(
        opened.copyWith(
          steps: [
            opened.steps.first.copyWith(handedHeight: 1750),
            opened.steps.last,
          ],
        ),
        unspent: [note(1, 200015000), note(2, 200015000)],
        chainHeight: 1800,
        atOpen: true,
      );
      expect(handed.steps.map((step) => step.broadcastHeight), [1000, 1800]);
    });

    test('a step that waits for a preparation is not late: a preparation '
        'planned again is built at its block, and the transfers after it', () {
      // The preparation was refused, and planned again at 1180 for 1208,
      // after the transfer's block had passed.
      var migration = record([
        preparation(
          1208,
          inputs: [
            ZcashMigrationInput.note(
              nullifier: nf(1),
              valueZatoshis: 500000000,
            ),
          ],
        ),
        transfer(1050),
        transfer(1100),
      ]);
      final unspent = [note(1, 500000000)];
      int? built;
      for (var height = 1181; height <= 1400 && built == null; height++) {
        migration = reconcile(migration, unspent: unspent, chainHeight: height);
        built = ZcashOrchardMigrationSchedule.nextToBuild(migration, height);
        if (built != null) expect(height, 1208);
      }
      expect(built, 0);
      expect(migration.steps.first.broadcastHeight, 1208);
      // Once it is mined, the transfer that waited for it is late, and the
      // schedule moves after it.
      final mined = migration.copyWith(
        steps: [
          migration.steps.first.minedAt(1210, keepTransaction: false),
          ...migration.steps.skip(1),
        ],
      );
      final moved = reconcile(
        mined,
        unspent: [note(2, 200015000), note(3, 200015000)],
        chainHeight: 1211,
      );
      expect(moved.steps.skip(1).map((step) => step.broadcastHeight), [
        1211,
        1261,
      ]);
    });

    test('a step signed before a network upgrade that was not mined by then '
        'expired, and none is built just before it', () {
      const upgrading = zcash.Zip318Parameters(
        nu63ActivationHeight: 40,
        nu7ActivationHeight: 1200,
      );
      final sent = transfer(
        1150,
        state: ZcashMigrationStepState.sent,
        txid: 'cd' * 32,
        spends: [nf(1)],
        answered: true,
      );
      ZcashMigrationStepState stateAt(int height) =>
          ZcashOrchardMigrationSchedule.reconcile(
            record: record([sent]),
            unspent: [note(1, 200015000)],
            minedHeights: const {},
            chainHeight: height,
            parameters: upgrading,
          ).steps.single.state;
      expect(stateAt(1198), ZcashMigrationStepState.sent);
      expect(stateAt(1199), ZcashMigrationStepState.expired);
      final due = record([transfer(1185)]);
      expect(
        ZcashOrchardMigrationSchedule.nextToBuild(
          due,
          1188,
          parameters: upgrading,
        ),
        0,
      );
      for (final height in [1189, 1198]) {
        expect(
          ZcashOrchardMigrationSchedule.nextToBuild(
            due,
            height,
            parameters: upgrading,
          ),
          isNull,
          reason: 'at $height',
        );
      }
      // Built at 1199, it is signed for the upgrade's branch.
      expect(
        ZcashOrchardMigrationSchedule.nextToBuild(
          due,
          1199,
          parameters: upgrading,
        ),
        0,
      );
    });
  });

  group('shiftOverdue', () {
    test('moves the steps left to send by as much as the earliest is late, '
        'with the expiry of their new blocks', () {
      final migration = record([
        preparation(900, state: ZcashMigrationStepState.mined, txid: 'ab' * 32),
        transfer(1000),
        transfer(
          1050,
          state: ZcashMigrationStepState.built,
          txid: 'cd' * 32,
          spends: [nf(1)],
        ),
        transfer(1200),
        transfer(
          1060,
          state: ZcashMigrationStepState.sent,
          txid: 'ef' * 32,
          spends: [nf(2)],
        ),
      ]);
      final shifted = ZcashOrchardMigrationSchedule.shiftOverdue(
        migration,
        34600,
        parameters,
      );
      const offset = 34600 - 1000;
      expect(shifted.steps.map((step) => step.broadcastHeight), [
        900,
        1000 + offset,
        1050 + offset,
        1200 + offset,
        1060,
      ]);
      expect(shifted.steps[1].expiryHeight, expiry(1000 + offset));
      expect(shifted.steps[3].expiryHeight, expiry(1200 + offset));
      // Past the expiry window of the old blocks.
      expect(shifted.steps[3].expiryHeight, isNot(expiry(1200)));
      // The one that was built is built anew for its new block.
      expect(shifted.steps[2].state, ZcashMigrationStepState.planned);
      expect(shifted.steps[2].txid, isNull);
      expect(shifted.steps[2].spends, isEmpty);
      // What is out or mined stays.
      expect(shifted.steps[0].state, ZcashMigrationStepState.mined);
      expect(shifted.steps[4].state, ZcashMigrationStepState.sent);
      expect(shifted.steps[4].txid, 'ef' * 32);
      expect(shifted.shiftedBlocks, offset);
    });

    test('a built step moved within the expiry window of its block keeps '
        'its transaction', () {
      final built = transfer(
        1050,
        state: ZcashMigrationStepState.built,
        txid: 'cd' * 32,
        spends: [nf(1)],
      );
      final shifted = ZcashOrchardMigrationSchedule.shiftOverdue(
        record([transfer(1000), built]),
        1100,
        parameters,
      );
      expect(shifted.steps.map((step) => step.broadcastHeight), [1100, 1150]);
      // Its block and the one it moves to share their canonical expiry.
      expect(expiry(1150), expiry(1050));
      expect(shifted.steps.last.state, ZcashMigrationStepState.built);
      expect(shifted.steps.last.txid, 'cd' * 32);
      expect(shifted.steps.last.transactionHex, '0c0d');
      expect(shifted.steps.last.spends, [nf(1)]);
      expect(shifted.steps.last.expiryHeight, expiry(1050));
    });

    test('says nothing of a slip ZIP 318 calls normal, and leaves a record '
        'with nothing overdue as it is', () {
      final migration = record([transfer(1000), transfer(1200)]);
      const slip = ZcashOrchardMigrationSchedule.slipReferenceBlocks;
      final within = ZcashOrchardMigrationSchedule.shiftOverdue(
        migration,
        1000 + slip,
        parameters,
      );
      expect(within.steps.map((step) => step.broadcastHeight), [
        1000 + slip,
        1200 + slip,
      ]);
      expect(within.shiftedBlocks, isNull);
      final beyond = ZcashOrchardMigrationSchedule.shiftOverdue(
        migration,
        1001 + slip,
        parameters,
      );
      expect(beyond.shiftedBlocks, slip + 1);
      // A step due at the tip is not late.
      expect(
        ZcashOrchardMigrationSchedule.shiftOverdue(migration, 1000, parameters),
        same(migration),
      );
    });
  });

  group('nextToBuild', () {
    int? next(ZcashMigrationRecord migration, int chainHeight) =>
        ZcashOrchardMigrationSchedule.nextToBuild(migration, chainHeight);

    test('is the earliest due step whose preparations are mined', () {
      final steps = [
        preparation(
          1010,
          state: ZcashMigrationStepState.mined,
          txid: 'ab' * 32,
        ),
        preparation(
          1040,
          inputs: const [ZcashMigrationInput.prior(step: 0, valueZatoshis: 9)],
        ),
        transfer(1100),
        transfer(1050),
      ];
      expect(next(record(steps), 1030), isNull);
      expect(next(record(steps), 1040), 1);
      expect(next(record(steps), 1200), 1);

      // A preparation waits for the one it spends from.
      final waiting = [
        preparation(
          1010,
          state: ZcashMigrationStepState.sent,
          txid: 'ab' * 32,
          spends: [nf(1)],
        ),
        steps[1],
      ];
      expect(next(record(waiting), 1200), isNull);
    });

    test('a transfer waits until every preparation is mined', () {
      // A preparation planned again after a refusal comes after the
      // transfers it funds.
      final steps = [
        preparation(1300, state: ZcashMigrationStepState.planned),
        transfer(1100),
        transfer(1200),
      ];
      expect(next(record(steps), 1250), isNull);
      expect(next(record(steps), 1300), 0);
      final prepared = [
        preparation(
          1300,
          state: ZcashMigrationStepState.mined,
          txid: 'ab' * 32,
        ),
        transfer(1100),
        transfer(1200),
      ];
      expect(next(record(prepared), 1300), 1);
    });

    test('is none while a step is built, or once the migration was spent '
        'outside', () {
      final built = record([
        transfer(
          1050,
          state: ZcashMigrationStepState.built,
          txid: 'cd' * 32,
          spends: [nf(1)],
        ),
        transfer(1000),
      ]);
      expect(next(built, 1200), isNull);
      expect(next(record([transfer(1000)], outside: true), 1200), isNull);
      expect(next(record([transfer(1000)]), 1200), 0);
    });
  });

  group('nextToSend', () {
    int? next(ZcashMigrationRecord migration, int chainHeight) =>
        ZcashOrchardMigrationSchedule.nextToSend(migration, chainHeight);

    test('is a step sent without an answer, or one a node took ten blocks '
        'before, before its expiry, then a built step that is due', () {
      final unanswered = transfer(
        1000,
        state: ZcashMigrationStepState.sent,
        txid: 'ab' * 32,
        spends: [nf(1)],
        expiryHeight: 1300,
      );
      final built = transfer(
        1050,
        state: ZcashMigrationStepState.built,
        txid: 'cd' * 32,
        spends: [nf(2)],
        expiryHeight: 1300,
      );
      expect(next(record([built, unanswered]), 1100), 1);
      // Past its expiry it is not handed over.
      expect(next(record([built, unanswered]), 1300), isNull);
      // One a node took is handed over again ten blocks after it last was,
      // while no block holds it: a node can lose it.
      final answered = unanswered.copyWith(answered: true, handedHeight: 1095);
      expect(next(record([built, answered]), 1104), 0);
      expect(next(record([built, answered]), 1105), 1);
      // Without a height it was handed over at, from its block.
      expect(next(record([unanswered.copyWith(answered: true)]), 1009), isNull);
      expect(next(record([unanswered.copyWith(answered: true)]), 1010), 0);
      // Nor a built one before its block.
      expect(next(record([built]), 1049), isNull);
      expect(next(record([built]), 1050), 0);
      // A migration that stopped, or whose notes were spent outside it,
      // sends nothing new, and keeps handing over what it sent.
      expect(next(record([built], outside: true), 1100), isNull);
      expect(next(record([built], stopped: true), 1100), isNull);
      expect(next(record([built, unanswered], outside: true), 1100), 1);
      expect(next(record([built, answered], stopped: true), 1105), 1);
      expect(next(record([transfer(1000)]), 1100), isNull);
    });

    test('a step with no answer that was the last handed over lets a built '
        'step go first, and is handed over after it', () {
      final unanswered = transfer(
        1000,
        state: ZcashMigrationStepState.sent,
        txid: 'ab' * 32,
        spends: [nf(1)],
        expiryHeight: 1300,
      ).copyWith(handedHeight: 1090);
      final built = transfer(
        1050,
        state: ZcashMigrationStepState.built,
        txid: 'cd' * 32,
        spends: [nf(2)],
        expiryHeight: 1300,
      );
      expect(next(record([built, unanswered]), 1100), 0);
      final handed = built.copyWith(
        state: ZcashMigrationStepState.sent,
        handedHeight: 1100,
      );
      expect(next(record([handed, unanswered]), 1101), 1);
      // Alone, it is handed over at each broadcast.
      expect(next(record([unanswered]), 1100), 0);
      // Of two with no answer, the one handed over earlier goes first.
      expect(next(record([unanswered, handed]), 1101), 0);
      expect(
        next(record([unanswered, handed.copyWith(handedHeight: 1080)]), 1101),
        1,
      );
    });

    test('two steps with no answer that a node keeps refusing take turns '
        'with a built step, and do not hold it back', () {
      final first = transfer(
        1000,
        state: ZcashMigrationStepState.sent,
        txid: 'ab' * 32,
        spends: [nf(1)],
        expiryHeight: 1300,
      ).copyWith(handedHeight: 1080);
      final second = transfer(
        1010,
        state: ZcashMigrationStepState.sent,
        txid: 'ef' * 32,
        spends: [nf(3)],
        expiryHeight: 1300,
      ).copyWith(handedHeight: 1090);
      final built = transfer(
        1050,
        state: ZcashMigrationStepState.built,
        txid: 'cd' * 32,
        spends: [nf(2)],
        expiryHeight: 1300,
      );
      // The second was the last handed over: the built step goes next.
      expect(next(record([first, second, built]), 1100), 2);
      // Once it was, the one with no answer handed over earlier.
      final sent = built.copyWith(
        state: ZcashMigrationStepState.sent,
        handedHeight: 1100,
      );
      expect(next(record([first, second, sent]), 1101), 0);
    });
  });

  group('retry', () {
    test('plans each step that expired or was refused a fresh delay after '
        'the tip, a preparation from its shorter distribution', () {
      final migration = record([
        preparation(
          1010,
          state: ZcashMigrationStepState.refused,
          txid: 'ab' * 32,
          spends: [nf(1)],
        ),
        transfer(
          1050,
          state: ZcashMigrationStepState.expired,
          txid: 'cd' * 32,
          spends: [nf(2)],
        ),
        transfer(1100, state: ZcashMigrationStepState.mined, txid: 'ef' * 32),
        transfer(1500),
      ]);
      final retried = ZcashOrchardMigrationSchedule.retry(
        migration,
        2000,
        parameters,
        Random(7),
      );
      final draws = Random(7);
      final prep = ZcashOrchardMigrationSchedule.drawDelay(
        draws,
        meanBlocks: parameters.prepMeanDelayBlocks,
        maxBlocks: parameters.prepMaxDelayBlocks,
      );
      final transferDelay = ZcashOrchardMigrationSchedule.drawDelay(
        draws,
        meanBlocks: parameters.meanDelayBlocks,
        maxBlocks: parameters.maxDelayBlocks,
      );
      expect(retried.steps[0].broadcastHeight, 2000 + prep);
      expect(retried.steps[1].broadcastHeight, 2000 + transferDelay);
      expect(retried.steps[0].expiryHeight, expiry(2000 + prep));
      for (final step in retried.steps.take(2)) {
        expect(step.state, ZcashMigrationStepState.planned);
        expect(step.txid, isNull);
        expect(step.transactionHex, isNull);
        expect(step.spends, isEmpty);
      }
      expect(retried.steps[0].kind, ZcashMigrationStepKind.preparation);
      expect(retried.steps[1].denominationZatoshis, 200000000);
      expect(retried.steps[2].toJson(), migration.steps[2].toJson());
      expect(retried.steps[3].toJson(), migration.steps[3].toJson());
    });

    test('with expiredOnly, plans the steps that expired and leaves the ones '
        'a node refused', () {
      final migration = record([
        preparation(
          1010,
          state: ZcashMigrationStepState.refused,
          txid: 'ab' * 32,
          spends: [nf(1)],
        ),
        transfer(
          1050,
          state: ZcashMigrationStepState.expired,
          txid: 'cd' * 32,
          spends: [nf(2)],
        ),
      ]);
      final retried = ZcashOrchardMigrationSchedule.retry(
        migration,
        2000,
        parameters,
        Random(7),
        expiredOnly: true,
      );
      expect(retried.steps[0].toJson(), migration.steps[0].toJson());
      expect(retried.steps[1].state, ZcashMigrationStepState.planned);
      expect(retried.steps[1].broadcastHeight, greaterThanOrEqualTo(2000));
    });

    test('a delay is never above its maximum', () {
      final random = Random(3);
      final delays = [
        for (var i = 0; i < 2000; i++)
          ZcashOrchardMigrationSchedule.drawDelay(
            random,
            meanBlocks: 66,
            maxBlocks: 576,
          ),
      ];
      expect(delays.every((delay) => delay >= 0 && delay <= 576), isTrue);
      final mean = delays.reduce((a, b) => a + b) / delays.length;
      expect(mean, closeTo(66, 10));
      expect(
        List.generate(
          200,
          (_) => ZcashOrchardMigrationSchedule.drawDelay(
            random,
            meanBlocks: 1000,
            maxBlocks: 10,
          ),
        ).every((delay) => delay <= 10),
        isTrue,
      );
    });
  });

  test('a note is reserved by the step that spends it, or will', () {
    final reserved = ZcashOrchardMigrationSchedule.reservedNullifiers([
      preparation(
        1010,
        inputs: [
          ZcashMigrationInput.note(nullifier: nf(1), valueZatoshis: 1),
          const ZcashMigrationInput.prior(step: 0, valueZatoshis: 2),
        ],
      ),
      transfer(
        1050,
        state: ZcashMigrationStepState.built,
        txid: 'ab' * 32,
        spends: [nf(2)],
      ),
      transfer(
        1060,
        state: ZcashMigrationStepState.sent,
        txid: 'cd' * 32,
        spends: [nf(3)],
      ),
      transfer(
        1070,
        state: ZcashMigrationStepState.expired,
        txid: 'ef' * 32,
        spends: [nf(4)],
      ),
      transfer(
        1080,
        state: ZcashMigrationStepState.mined,
        txid: 'fe' * 32,
        spends: [nf(5)],
      ),
    ]);
    expect(reserved, {nf(1), nf(2), nf(3)});
  });

  group('the state of a migration', () {
    test('counts what is mined, waiting and to retry, and names the next '
        'step', () {
      final migration = record([
        preparation(
          1010,
          state: ZcashMigrationStepState.mined,
          txid: 'aa' * 32,
        ),
        preparation(
          1020,
          state: ZcashMigrationStepState.sent,
          txid: 'ab' * 32,
          spends: [nf(1)],
          answered: true,
        ),
        preparation(
          1030,
          state: ZcashMigrationStepState.built,
          txid: 'ac' * 32,
          spends: [nf(2)],
        ),
        transfer(1100, state: ZcashMigrationStepState.mined, txid: 'ba' * 32),
        transfer(
          1110,
          denomination: 50000000,
          state: ZcashMigrationStepState.mined,
          txid: 'bb' * 32,
        ),
        transfer(1120, state: ZcashMigrationStepState.expired, txid: 'bc' * 32),
        transfer(1300),
        transfer(1250, denomination: 10000000),
      ]);
      final state = ZcashOrchardMigration(
        orchardZatoshis: 500000000,
        chainHeight: 1200,
        record: migration,
      );
      expect(state.transferCount, 5);
      expect(state.transfersMined, 2);
      expect(state.movedZatoshis, 250000000);
      // Sent and not mined; the built one is not sent yet.
      expect(state.preparationsWaiting, 1);
      expect(state.stepsToRetry, 1);
      expect(state.unanswered, isNull);
      expect(state.ready?.txid, 'ac' * 32);
      // A transfer is not next while a preparation is not mined.
      expect(state.next, isNull);
      final prepared = ZcashOrchardMigration(
        orchardZatoshis: 500000000,
        chainHeight: 1200,
        record: migration.copyWith(
          steps: [
            for (final step in migration.steps)
              step.isPreparation
                  ? step.copyWith(state: ZcashMigrationStepState.mined)
                  : step,
          ],
        ),
      );
      expect(prepared.next?.broadcastHeight, 1250);
      expect(prepared.next?.denominationZatoshis, 10000000);
      expect(state.until(1250), const Duration(seconds: 50 * 75));
      expect(state.until(1100), Duration.zero);

      final unanswered = ZcashOrchardMigration(
        orchardZatoshis: 1,
        chainHeight: 1100,
        secondsPerBlock: 25,
        record: record([
          transfer(
            1050,
            state: ZcashMigrationStepState.sent,
            txid: 'cd' * 32,
            spends: [nf(1)],
            expiryHeight: 1200,
          ),
          transfer(
            1060,
            state: ZcashMigrationStepState.built,
            txid: 'ce' * 32,
            spends: [nf(2)],
          ),
        ]),
      );
      expect(unanswered.unanswered?.txid, 'cd' * 32);
      expect(unanswered.ready?.txid, 'ce' * 32);
      expect(unanswered.next, isNull);
      expect(unanswered.until(1110), const Duration(seconds: 250));
      // Not once it can no longer be mined.
      expect(
        ZcashOrchardMigration(
          orchardZatoshis: 1,
          chainHeight: 1200,
          record: unanswered.record,
        ).unanswered,
        isNull,
      );

      const none = ZcashOrchardMigration(orchardZatoshis: 0, chainHeight: 10);
      expect(none.transferCount, 0);
      expect(none.transfersMined, 0);
      expect(none.movedZatoshis, 0);
      expect(none.preparationsWaiting, 0);
      expect(none.stepsToRetry, 0);
      expect(none.unanswered, isNull);
      expect(none.ready, isNull);
      expect(none.next, isNull);
      expect(none.nextWaits, isFalse);
      expect(none.finishing, isFalse);
    });

    test('a preparation that spends what an earlier one makes waits for it to '
        'be mined, and is not due till then', () {
      ZcashOrchardMigration state(ZcashMigrationStepState first) =>
          ZcashOrchardMigration(
            orchardZatoshis: 500000000,
            chainHeight: 1200,
            record: record([
              preparation(
                1010,
                state: first,
                txid: 'ab' * 32,
                spends: [nf(1)],
                outputs: [400030000],
              ),
              preparation(
                1100,
                inputs: [
                  const ZcashMigrationInput.prior(
                    step: 0,
                    valueZatoshis: 400030000,
                  ),
                ],
                outputs: [200015000, 200015000],
              ),
              transfer(1300),
              transfer(1350),
            ]),
          );
      final waiting = state(ZcashMigrationStepState.sent);
      expect(waiting.next?.broadcastHeight, 1100);
      expect(waiting.nextWaits, isTrue);
      final refused = state(ZcashMigrationStepState.refused);
      expect(refused.nextWaits, isTrue);
      final mined = state(ZcashMigrationStepState.mined);
      expect(mined.next?.broadcastHeight, 1100);
      expect(mined.nextWaits, isFalse);
    });

    test('is not done while a mined step keeps its transaction, and says when '
        'the last block is final', () {
      final kept = record([
        preparation(
          1010,
          state: ZcashMigrationStepState.mined,
          txid: 'ab' * 32,
        ).minedAt(1020, keepTransaction: false),
        transfer(
          1100,
          state: ZcashMigrationStepState.mined,
          txid: 'cd' * 32,
        ).minedAt(1150, keepTransaction: true),
      ]);
      expect(kept.isMined, isTrue);
      expect(kept.isDone, isFalse);
      final state = ZcashOrchardMigration(
        orchardZatoshis: 0,
        chainHeight: 1200,
        record: kept,
      );
      expect(state.finishing, isTrue);
      expect(state.finalAt, 1150 + ZcashOrchardMigrationSchedule.finalDepth);
      final settled = kept.copyWith(
        steps: [
          for (final step in kept.steps)
            step.minedAt(step.minedHeight!, keepTransaction: false),
        ],
      );
      expect(settled.isDone, isTrue);
    });

    test(
      'moves Orchard funds that pay the smallest transfer, its fee and the '
      'preparation that makes its note, or a note of exactly the first two',
      () {
        final smallest = ZcashOrchardMigration.smallestTransferZatoshis;
        expect(smallest, 1015000);
        expect(ZcashOrchardMigration.minimumZatoshis, 1095000);
        bool canMove(int zatoshis, {bool holds = false}) =>
            ZcashOrchardMigration(
              orchardZatoshis: zatoshis,
              chainHeight: 1000,
              holdsSmallestTransfer: holds,
            ).canMove;
        expect(canMove(1050000), isFalse);
        expect(canMove(1094999), isFalse);
        expect(canMove(1095000), isTrue);
        expect(canMove(1015000, holds: true), isTrue);
      },
    );

    test('a proposal leaves in Orchard what it neither moves nor pays', () {
      final proposal = ZcashOrchardMigrationProposal(
        record: record([transfer(1100)]),
        orchardZatoshis: 310000000,
        migratedZatoshis: 300000000,
        feeZatoshis: 80000 + 2 * 15000,
        chainHeight: 1000,
        secondsPerBlock: 75,
      );
      expect(proposal.remainingZatoshis, 9890000);
      expect(proposal.until(1100), const Duration(seconds: 7500));
      expect(proposal.until(900), Duration.zero);
    });
  });
}
