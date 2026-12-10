import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_orchard_migration.dart';
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

void main() {
  final parameters = zcash.Zip318Parameters.forNetwork(
    zcash.ZcashConsensusNetwork.regtest,
    regtestNu63ActivationHeight: 40,
  );
  // Every scheduled height in this fixture is in the first regtest window.
  const signedExpiry = 69120;

  String nf(int i) => i.toRadixString(16).padLeft(2, '0') * 32;

  ZcashMigrationStep preparation(
    int broadcast, {
    ZcashMigrationStepState state = ZcashMigrationStepState.planned,
    String? txid,
    List<String> spends = const [],
    bool answered = false,
  }) => ZcashMigrationStep(
    kind: ZcashMigrationStepKind.preparation,
    broadcastHeight: broadcast,
    expiryHeight: signedExpiry,
    signedUntil: signedExpiry,
    feeZatoshis: zcash.zip318PreparationFeeZatoshis,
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
    expiryHeight: expiryHeight ?? signedExpiry,
    signedUntil: expiryHeight ?? signedExpiry,
    denominationZatoshis: denomination,
    feeZatoshis: 15000,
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
    test(
      'the journal omits the private preparation plan and requires fees',
      () {
        final step = ZcashMigrationRecord.fromPlan(
          plan: plan,
          plannedAtHeight: 1000,
        ).steps.first;
        final data = step.toJson();
        expect(data, isNot(contains('inputs')));
        expect(data, isNot(contains('outputs')));
        expect(data.remove('fee'), zcash.zip318PreparationFeeZatoshis);
        expect(() => ZcashMigrationStep.fromJson(data), throwsA(anything));
      },
    );

    test('becomes the preparations in layer order, then the transfers in '
        'the order of their blocks', () {
      final migration = ZcashMigrationRecord.fromPlan(
        plan: plan,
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
      expect(first.inputs.single.walletIndex, 0);
      expect(first.inputs.single.transaction, isNull);
      expect(first.inputs.single.valueZatoshis, 300000000);
      expect(first.feeZatoshis, zcash.zip318PreparationFeeZatoshis);

      // Preserve the native plan indices until the wallet checks consent.
      final second = migration.steps[1];
      expect(second.inputs.first.transaction, 0);
      expect(second.inputs.first.walletIndex, isNull);
      expect(second.inputs.first.valueZatoshis, 99905000);
      expect(second.inputs.last.walletIndex, 2);

      final transfers = migration.transfers.toList();
      expect(transfers.map((step) => step.denominationZatoshis), [
        100000000,
        200000000,
        50000000,
      ]);
      expect(transfers.map((step) => step.feeZatoshis), everyElement(15000));
      expect(transfers.map((step) => step.inputs), everyElement(isEmpty));
      expect(migration.preparations, hasLength(2));
      expect(migration.isDone, isFalse);
    });
  });

  group('JSON', () {
    test(
      'Stop tracks only submitted native transactions through a restart',
      () {
        final first = transfer(1100);
        final later = transfer(1300);
        zcash.Zip318Update update(
          String state, {
          String? raw,
          bool cancel = false,
        }) => zcash.Zip318Update(
          snapshot: {
            'tip': 1100,
            'action': cancel ? 'complete' : 'wait',
            'state': {'version': 1, if (cancel) 'status': 'cancelled'},
            'rows': [
              for (final (id, step) in [first, later].indexed)
                {
                  'id': id,
                  'kind': 'transfer',
                  'height': step.broadcastHeight,
                  'until': step.expiryHeight,
                  'expiry': step.expiryHeight,
                  'amount': step.denominationZatoshis,
                  'fee': step.feeZatoshis,
                  'txid': nf(id + 1),
                  'state': id == 0 ? state : 'signed',
                  'spends': [nf(id + 5)],
                  if (id == 0 && state == 'mined') 'mined': 1100,
                },
            ],
          },
          built: raw != null ? {'id': 0, 'hex': raw} : null,
        );
        final signed = record([first, later])
            .advanced(update('signed'), tipHash: nf(8));
        final proof = signed.advanced(
          update('proved', raw: '1234'),
          proof: [1000, nf(9)],
        );
        final sent = proof.advanced(update('broadcast'));
        final stopped = sent
            .advanced(update('broadcast', cancel: true))
            .afterStop()!;
        final restored = ZcashMigrationRecord.fromJson(stopped.toJson());
        expect(restored.stopped, isTrue);
        expect(restored.steps.single.transactionHex, '1234');
        expect(restored.engine!['proofs'], {
          nf(1): [1000, nf(9)],
        });
        expect(restored.engine!['tipHash'], nf(8));
        expect(
          ZcashOrchardMigrationSchedule.nextToSend(
            restored,
            1100,
            parameters: parameters,
          ),
          isNull,
        );
        expect(
          ZcashOrchardMigrationSchedule.nextToSend(
            restored,
            1101,
            parameters: parameters,
          ),
          isNull,
        );
        final mined = restored.advanced(update('mined', cancel: true));
        expect(mined.steps.single.state, ZcashMigrationStepState.mined);
        expect(mined.sentUntil, isNull);
      },
    );

    test('Stop keeps unsupported native sends under observation only', () {
      final sent = transfer(
        1100,
        txid: nf(1),
        state: ZcashMigrationStepState.sent,
      );
      final mined = transfer(
        1101,
        txid: nf(2),
      ).minedAt(1102, keepTransaction: true);
      final future = record([sent, mined, transfer(1200)]).copyWith(
        engine: {
          'tip': 1103,
          'state': {'version': 99},
        },
      );
      final read = ZcashMigrationRecord.fromJson(future.toJson());
      expect(ZcashOrchardMigrationSchedule.nextToSend(read, 1103), isNull);
      final stopped = ZcashMigrationRecord.fromJson(read.afterStop()!.toJson());
      expect(stopped.stopped, isTrue);
      expect(stopped.engine, isNull);
      expect(stopped.steps.map((s) => s.toJson()), [
        sent.toJson(),
        mined.toJson(),
      ]);
      expect(stopped.sentUntil, sent.expiryHeight);
      expect(ZcashOrchardMigrationSchedule.nextToSend(stopped, 1115), isNull);
    });

    test('keeps every state of a step and every field of a record', () {
      for (final state in ZcashMigrationStepState.values) {
        final step = ZcashMigrationStep(
          kind: ZcashMigrationStepKind.preparation,
          broadcastHeight: 1010,
          expiryHeight: 69120,
          feeZatoshis: 80000,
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
          'fee': 80000,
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
      expect(read.feeZatoshis, 15000);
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
      expect(bare.observeOnly, isTrue);
    });
  });

  test('Stop observes a reorg and waits for an unverified send to expire', () {
    final sent = transfer(
      1100,
      txid: nf(1),
      state: ZcashMigrationStepState.sent,
      expiryHeight: 1250,
    );
    final mined = transfer(
      1101,
      txid: nf(2),
      expiryHeight: 1240,
    ).minedAt(1102, keepTransaction: true);
    final stopped = record([sent, mined]).afterStop(verified: false)!;
    ZcashMigrationRecord? observe(ZcashMigrationRecord previous, int tip) =>
        ZcashOrchardMigrationSchedule.observeStopped(
          ZcashMigrationRecord.fromJson(previous.toJson()),
          minedHeights: {nf(1): 1110},
          tip: tip,
        );
    final reorg = observe(stopped, 1112)!;
    expect(reorg.steps.first.minedHeight, 1110);
    expect(reorg.steps.last.state, ZcashMigrationStepState.sent);
    expect(reorg.sentUntil, 1240);
    expect(ZcashOrchardMigrationSchedule.nextToSend(reorg, 1112), isNull);
    expect(observe(reorg, 1240), isNull);
  });

  group('nextToSend', () {
    test('a journal without a native decision never authorizes a handoff', () {
      for (final state in [
        ZcashMigrationStepState.built,
        ZcashMigrationStepState.sent,
      ]) {
        final entry = record([transfer(1100, txid: nf(1), state: state)]);
        expect(
          ZcashOrchardMigrationSchedule.nextToSend(
            entry,
            1100,
            parameters: parameters,
          ),
          isNull,
        );
      }
    });

    int? next(ZcashMigrationRecord migration, int chainHeight) =>
        ZcashOrchardMigrationSchedule.nextToSend(
          migration.copyWith(
            engine: {
              'state': {'version': 1},
              'tip': chainHeight,
              'action': 'broadcast',
              'id': migration.steps.indexWhere(
                (s) => s.state == ZcashMigrationStepState.built,
              ),
              'order': [for (final (id, _) in migration.steps.indexed) id],
            },
          ),
          chainHeight,
        );

    test('sending needs the signed branch limit, even for a retry', () {
      ZcashMigrationStep sent(int? until) => ZcashMigrationStep(
        kind: ZcashMigrationStepKind.transfer,
        state: ZcashMigrationStepState.sent,
        txid: nf(1),
        transactionHex: '00',
        broadcastHeight: 1000,
        expiryHeight: 1200,
        signedUntil: until,
        feeZatoshis: 15000,
      );
      expect(next(record([sent(null)]), 1000), isNull);
      expect(next(record([sent(1100)]), 1099), 0);
      expect(next(record([sent(1100)]), 1100), isNull);
      expect(next(record([sent(1300)]), 1200), isNull);
    });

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
      // Only an active plan can retry a prior handoff.
      expect(next(record([built], outside: true), 1100), isNull);
      expect(next(record([built], stopped: true), 1100), isNull);
      expect(next(record([built, unanswered], outside: true), 1100), 1);
      expect(next(record([built, answered], stopped: true), 1105), isNull);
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
    test(
      'a refused native transfer stays refused after expiry and restart',
      () {
        final step = transfer(
          1100,
          state: ZcashMigrationStepState.refused,
          txid: nf(1),
        ).copyWith(failure: () => 'rejected');
        final refused = record([step]).copyWith(
          engine: {
            'order': [0],
            'state': {'version': 1},
          },
        );
        final row = {
          'id': 0,
          'txid': step.txid,
          'kind': 'transfer',
          'height': step.broadcastHeight,
          'expiry': step.expiryHeight,
          'until': step.expiryHeight,
          'amount': step.denominationZatoshis,
          'fee': step.feeZatoshis,
          'spends': [nf(2)],
          'state': 'proved',
        };
        final expired = refused.advanced(
          zcash.Zip318Update(
            snapshot: {
              'tip': step.expiryHeight,
              'action': 'rebuild',
              'id': 0,
              'state': {'version': 1},
              'rows': [row],
            },
          ),
        );
        final restored = ZcashMigrationRecord.fromJson(expired.toJson());
        expect(restored.steps.single.state, ZcashMigrationStepState.refused);
        expect(restored.steps.single.failure, 'rejected');
        expect(restored.hasRefusal, isTrue);
        final retried = restored.retryRefusals();
        expect(retried.hasRefusal, isFalse);
        expect(retried.steps.single.failure, isNull);
        expect(retried.engine!['action'], 'wait');

        final renewed = restored.advanced(
          zcash.Zip318Update(
            snapshot: {
              ...restored.engine!,
              'action': 'wait',
              'rows': [
                {
                  ...row,
                  'txid': nf(3),
                  'height': step.expiryHeight + 10,
                  'expiry': step.expiryHeight + 100,
                  'until': step.expiryHeight + 100,
                  'state': 'signed',
                },
              ],
            },
          ),
        );
        expect(renewed.hasRefusal, isTrue);
        expect(renewed.steps.single.failure, 'rejected');
        expect(renewed.steps.single.transactionHex, isNull);
        expect(
          renewed.retryRefusals().steps.single.state,
          ZcashMigrationStepState.planned,
        );
      },
    );
  });

  group('the state of a migration', () {
    test('counts what is mined, waiting and to retry, and names the next '
        'step', () {
      final migration =
          record([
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
            transfer(
              1100,
              state: ZcashMigrationStepState.mined,
              txid: 'ba' * 32,
            ),
            transfer(
              1110,
              denomination: 50000000,
              state: ZcashMigrationStepState.mined,
              txid: 'bb' * 32,
            ),
            transfer(
              1120,
              state: ZcashMigrationStepState.expired,
              txid: 'bc' * 32,
            ),
            transfer(1300),
            transfer(1250, denomination: 10000000),
          ]).copyWith(
            engine: {
              'tip': 1200,
              'order': [0, 1, 2, 3, 4, 5, 6, 7],
              'action': 'broadcast',
              'id': 2,
            },
          );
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
      expect(state.next, isNull);
      final prepared = ZcashOrchardMigration(
        orchardZatoshis: 500000000,
        chainHeight: 1200,
        record: migration.copyWith(
          engine: {
            ...migration.engine!,
            'upcoming': {'id': 7, 'waits': false},
          },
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
        parameters: const zcash.Zip318Parameters(nu7ActivationHeight: 1050),
        record:
            record([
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
            ]).copyWith(
              engine: {
                'tip': 1100,
                'order': [0, 1],
                'action': 'broadcast',
                'id': 1,
              },
            ),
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

    test('an unanswered preparation leaves room for its retry when an '
        'independently funded transfer is overdue', () {
      final migration =
          record([
            preparation(
              1100,
              state: ZcashMigrationStepState.sent,
              txid: 'ab${'00' * 31}',
            ).copyWith(handedHeight: 1120),
            transfer(1200),
          ]).copyWith(
            engine: {
              'order': [0, 1],
            },
          );
      expect(ZcashOrchardMigrationSchedule.respaceFrom(migration, 1250), 1120);
      // A block found during startup may already contain the handoff.
      expect(
        ZcashOrchardMigrationSchedule.respaceFrom(
          migration,
          1250,
          minedProtocolTxids: ['${'00' * 31}AB'],
        ),
        1250,
      );
    });

    test('a transfer can be next while an unrelated preparation waits', () {
      final funded = transfer(1200, denomination: 50000000);
      final migration = record([
        preparation(1100, state: ZcashMigrationStepState.sent, answered: true),
        transfer(1200),
        funded,
      ]);
      ZcashOrchardMigration view(int id, bool waits, {bool stopped = false}) {
        final saved = migration.copyWith(
          stopped: stopped,
          engine: {
            'state': {'version': 1},
            'tip': 1200,
            'order': [0, 2, 1],
            'upcoming': {'id': id, 'waits': waits},
          },
        );
        return ZcashOrchardMigration(
          orchardZatoshis: 500000000,
          chainHeight: 1200,
          record: ZcashMigrationRecord.fromJson(saved.toJson()),
        );
      }

      expect(view(1, false).next?.denominationZatoshis, 50000000);
      expect(view(1, false).nextWaits, isFalse);
      expect(view(2, true).nextWaits, isTrue);
      expect(view(1, false, stopped: true).next, isNull);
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
        const legacy = ZcashOrchardMigration(
          orchardZatoshis: 0,
          chainHeight: 1000,
        );
        final smallest = legacy.smallestTransferZatoshis;
        expect(smallest, 1015000);
        expect(legacy.minimumZatoshis, 1095000);
        final fees = zcash.NativeZcashFees(
          network: 'main',
          targetHeight: 3590000,
        );
        final reduced = ZcashOrchardMigration(
          orchardZatoshis: 1019000,
          chainHeight: 3589999,
          transferFee: fees.transfer,
          preparationFee: fees.preparation,
        );
        expect(reduced.smallestTransferZatoshis, 1003000);
        expect(reduced.canMove, isTrue);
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

    test('preview and live estimates span the NU7 spacing change', () {
      const tip = 3543403;
      const parameters = zcash.Zip318Parameters.mainnet;
      final proposal = ZcashOrchardMigrationProposal(
        record: record([transfer(tip + 3)]),
        orchardZatoshis: 310000000,
        migratedZatoshis: 300000000,
        feeZatoshis: 15000,
        chainHeight: tip,
        parameters: parameters,
      );
      const live = ZcashOrchardMigration(
        orchardZatoshis: 310000000,
        chainHeight: tip,
        parameters: parameters,
      );
      expect(live.until(tip + 3), const Duration(seconds: 125));
      expect(proposal.until(tip + 3), live.until(tip + 3));
      expect(proposal.until(tip), Duration.zero);
      // A target between the tip and the first scheduled step is also valid.
      expect(proposal.until(tip + 1), const Duration(seconds: 75));
    });

    test('a proposal leaves in Orchard what it neither moves nor pays', () {
      final proposal = ZcashOrchardMigrationProposal(
        record: record([transfer(1100)]),
        orchardZatoshis: 310000000,
        migratedZatoshis: 300000000,
        feeZatoshis: 80000 + 2 * 15000,
        chainHeight: 1000,
      );
      expect(proposal.remainingZatoshis, 9890000);
      expect(proposal.until(1100), const Duration(seconds: 7500));
      expect(proposal.until(900), Duration.zero);
    });
  });
}
