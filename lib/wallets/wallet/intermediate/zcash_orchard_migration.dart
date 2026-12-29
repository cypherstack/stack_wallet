import 'dart:math';

import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

/// A transaction of a migration of Orchard funds to Ironwood (ZIP 318).
enum ZcashMigrationStepKind {
  /// A note-preparation transaction: a send to the wallet's own internal
  /// Orchard address that splits or joins its notes into the exact notes
  /// the transfers spend. Its values stay hidden.
  preparation,

  /// A transfer: it spends one Orchard note of its amount and fee, and pays
  /// the amount, one of ZIP 318's denominations, to the wallet's internal
  /// Ironwood address. The amount is public.
  transfer,
}

enum ZcashMigrationStepState {
  /// Waits for its block, and a preparation for the notes it spends.
  planned,

  /// Signed and proved, and kept on file until its broadcast.
  built,

  /// Handed to a node. A node that gave no answer gets it again at each
  /// broadcast until it is mined or expires.
  sent,

  mined,

  /// No block took it before its expiry height. The next sync plans it
  /// again for a new time, unless the migration stopped.
  expired,

  /// A node refused it. It is made again only when the user asks.
  refused,

  /// A note it spends was spent by another transaction.
  invalid,
}

final class ZcashMigrationStep {
  const ZcashMigrationStep({
    required this.kind,
    required this.broadcastHeight,
    required this.expiryHeight,
    this.inputs = const [],
    this.denominationZatoshis = 0,
    required this.feeZatoshis,
    this.signedUntil,
    this.state = ZcashMigrationStepState.planned,
    this.txid,
    this.transactionHex,
    this.spends = const [],
    this.answered = false,
    this.handedHeight,
    this.minedHeight,
    this.failure,
  });

  factory ZcashMigrationStep.fromJson(Map<String, Object?> json) =>
      ZcashMigrationStep(
        kind: ZcashMigrationStepKind.values.byName(json['kind']! as String),
        broadcastHeight: json['broadcast']! as int,
        expiryHeight: json['expiry']! as int,
        denominationZatoshis: json['denomination'] as int? ?? 0,
        feeZatoshis: json['fee']! as int,
        signedUntil: json['signedUntil'] as int?,
        state: ZcashMigrationStepState.values.byName(json['state']! as String),
        txid: json['txid'] as String?,
        transactionHex: json['tx'] as String?,
        spends: (json['spends'] as List? ?? const []).cast<String>(),
        answered: json['answered'] as bool? ?? false,
        handedHeight: json['handed'] as int?,
        minedHeight: json['mined'] as int?,
        failure: json['failure'] as String?,
      );

  final ZcashMigrationStepKind kind;

  /// The block it is sent at, not before.
  final int broadcastHeight;

  /// The last block it can be mined in: ZIP 318's canonical expiry for its
  /// broadcast height.
  final int expiryHeight;

  /// Used at confirmation only. The native engine owns dependencies once
  /// it signs the plan. The delivery journal never stores this private data.
  final List<zcash.Zip318PlannedInput> inputs;

  /// What a transfer moves to Ironwood.
  final int denominationZatoshis;

  final ZcashMigrationStepState state;

  /// Set once it is built.
  final String? txid;
  final String? transactionHex;

  /// The nullifiers of the notes it spends, once it is built.
  final List<String> spends;

  /// Whether a node took it when it was sent. One that gave no answer may
  /// have it, or not.
  final bool answered;

  /// The tip when it was last handed to a node.
  final int? handedHeight;

  final int? minedHeight;

  /// Why a node refused it, or the copy of it last handed over, or why it
  /// could not be built.
  final String? failure;

  bool get isPreparation => kind == ZcashMigrationStepKind.preparation;

  /// The last block in which this signature can be mined.
  final int? signedUntil;

  /// A delivery may still be mined through its signed branch or expiry.
  /// Without a verified branch limit, hold until expiry and never replay.
  int get lastMineable => min(signedUntil ?? expiryHeight, expiryHeight);

  final int feeZatoshis;

  bool pricedAt(zcash.NativeZcashFees fees) =>
      feeZatoshis == (isPreparation ? fees.preparation : fees.transfer);

  /// Whether it is on its way and may still be mined.
  bool get isOut =>
      state == ZcashMigrationStepState.built ||
      state == ZcashMigrationStepState.sent;

  /// Whether it is left to do.
  bool get isUnsent =>
      state == ZcashMigrationStepState.planned ||
      state == ZcashMigrationStepState.built;

  /// Whether it waits for the user to say it is made again.
  bool get needsRetry =>
      state == ZcashMigrationStepState.expired ||
      state == ZcashMigrationStepState.refused;

  ZcashMigrationStep copyWith({
    int? broadcastHeight,
    int? expiryHeight,
    ZcashMigrationStepState? state,
    String? txid,
    String? transactionHex,
    List<String>? spends,
    bool? answered,
    int? handedHeight,
    int? minedHeight,
    String? Function()? failure,
  }) => ZcashMigrationStep(
    kind: kind,
    broadcastHeight: broadcastHeight ?? this.broadcastHeight,
    expiryHeight: expiryHeight ?? this.expiryHeight,
    denominationZatoshis: denominationZatoshis,
    feeZatoshis: feeZatoshis,
    signedUntil: signedUntil,
    state: state ?? this.state,
    txid: txid ?? this.txid,
    transactionHex: transactionHex ?? this.transactionHex,
    spends: spends ?? this.spends,
    answered: answered ?? this.answered,
    handedHeight: handedHeight ?? this.handedHeight,
    minedHeight: minedHeight ?? this.minedHeight,
    failure: failure == null ? this.failure : failure(),
  );

  /// Mined at [height]. Its transaction is kept while a reorganisation can
  /// still take that block out of the chain, to be handed to a node again
  /// then, and dropped once the block is final.
  ZcashMigrationStep minedAt(int height, {required bool keepTransaction}) =>
      ZcashMigrationStep(
        kind: kind,
        broadcastHeight: broadcastHeight,
        expiryHeight: expiryHeight,
        denominationZatoshis: denominationZatoshis,
        feeZatoshis: feeZatoshis,
        signedUntil: signedUntil,
        state: ZcashMigrationStepState.mined,
        txid: txid,
        transactionHex: keepTransaction ? transactionHex : null,
        spends: spends,
        answered: answered,
        handedHeight: handedHeight,
        minedHeight: height,
      );

  /// Sent again, and taken by a node: the block that held it left the
  /// chain, and a node that sees that puts it back among the transactions
  /// it waits to mine.
  ZcashMigrationStep outAgain() => ZcashMigrationStep(
    kind: kind,
    broadcastHeight: broadcastHeight,
    expiryHeight: expiryHeight,
    denominationZatoshis: denominationZatoshis,
    feeZatoshis: feeZatoshis,
    signedUntil: signedUntil,
    state: ZcashMigrationStepState.sent,
    txid: txid,
    transactionHex: transactionHex,
    spends: spends,
    answered: true,
    handedHeight: handedHeight,
  );

  Map<String, Object?> toJson() => {
    'kind': kind.name,
    'broadcast': broadcastHeight,
    'expiry': expiryHeight,
    if (!isPreparation) 'denomination': denominationZatoshis,
    'fee': feeZatoshis,
    'signedUntil': ?signedUntil,
    'state': state.name,
    'txid': ?txid,
    'tx': ?transactionHex,
    if (spends.isNotEmpty) 'spends': spends,
    if (answered) 'answered': true,
    'handed': ?handedHeight,
    'mined': ?minedHeight,
    'failure': ?failure,
  };
}

/// A migration of the wallet's Orchard funds to Ironwood, as the user
/// confirmed it: its preparations, in layer order, then its transfers, in
/// the order of their schedule.
final class ZcashMigrationRecord {
  const ZcashMigrationRecord({
    required this.steps,
    required this.plannedAtHeight,
    required this.residualZatoshis,
    this.shiftedBlocks,
    this.shiftedAt,
    this.outsideSpend = false,
    this.stopped = false,
    this.observeOnly = false,
    this.engine,
  });

  /// The reviewed schedule and fees of the native preview.
  factory ZcashMigrationRecord.fromPlan({
    required zcash.Zip318MigrationPlan plan,
    required int plannedAtHeight,
  }) {
    final steps = <ZcashMigrationStep>[];
    for (final preparation in plan.preparations) {
      steps.add(
        ZcashMigrationStep(
          kind: ZcashMigrationStepKind.preparation,
          feeZatoshis: plan.preparationFeeZatoshis ~/ plan.preparations.length,
          broadcastHeight: preparation.broadcastHeight,
          expiryHeight: preparation.expiryHeight,
          inputs: preparation.inputs,
        ),
      );
    }
    // The preview puts the transfers in order of their schedule.
    final ordered = plan.transfers.indexed.toList()
      ..sort((a, b) {
        final byHeight = a.$2.broadcastHeight.compareTo(b.$2.broadcastHeight);
        return byHeight == 0 ? a.$1.compareTo(b.$1) : byHeight;
      });
    steps.addAll([
      for (final (_, transfer) in ordered)
        ZcashMigrationStep(
          kind: ZcashMigrationStepKind.transfer,
          broadcastHeight: transfer.broadcastHeight,
          expiryHeight: transfer.expiryHeight,
          denominationZatoshis: transfer.denominationZatoshis,
          feeZatoshis: transfer.feeZatoshis,
        ),
    ]);
    return ZcashMigrationRecord(
      steps: steps,
      plannedAtHeight: plannedAtHeight,
      residualZatoshis: plan.residualZatoshis,
    );
  }

  /// Reconstruct the presentation after the native signing commit survived
  /// a crash before the wallet could save the review screen.
  factory ZcashMigrationRecord.recovered(zcash.Zip318Update update) {
    final snapshot = update.snapshot;
    final rows = (snapshot['rows']! as List).cast<Map<String, Object?>>();
    final order = _displayOrder(rows);
    final byId = {for (final row in rows) row['id']: row};
    return ZcashMigrationRecord(
      plannedAtHeight: snapshot['tip']! as int,
      residualZatoshis: snapshot['residual']! as int,
      steps: [
        for (final row in order.map((id) => byId[id]!))
          ZcashMigrationStep(
            kind: ZcashMigrationStepKind.values.byName(row['kind']! as String),
            broadcastHeight: row['height']! as int,
            expiryHeight: row['expiry']! as int,
            denominationZatoshis: row['amount']! as int,
            feeZatoshis: row['fee']! as int,
          ),
      ],
    ).advanced(update);
  }

  static List<int> _displayOrder(List<Map<String, Object?>> rows) {
    final sorted = rows.toList()
      ..sort((a, b) {
        final byId = (a['id']! as int).compareTo(b['id']! as int);
        if (a['kind'] == 'preparation' || b['kind'] == 'preparation') {
          return byId;
        }
        final cmp = (a['height']! as int).compareTo(b['height']! as int);
        return cmp == 0 ? byId : cmp;
      });
    return [for (final row in sorted) row['id']! as int];
  }

  factory ZcashMigrationRecord.fromJson(Map<String, Object?> json) =>
      ZcashMigrationRecord(
        engine: json['engine'] as Map<String, Object?>?,
        steps: [
          for (final step in json['journal']! as List)
            ZcashMigrationStep.fromJson((step as Map).cast()),
        ],
        plannedAtHeight: json['planned']! as int,
        residualZatoshis: json['residual']! as int,
        shiftedBlocks: json['shifted'] as int?,
        shiftedAt: json['shiftedAt'] as int?,
        outsideSpend: json['outside'] as bool? ?? false,
        stopped: json['stopped'] as bool? ?? false,
        observeOnly: switch (json['engine']) {
          {'state': {'version': 1}} => false,
          _ => true,
        },
      );

  /// Authenticated native state. Rows keep the display order of the preview
  /// even when the engine reschedules or replaces a transaction.
  final Map<String, Object?>? engine;

  /// A newer engine's bytes cannot be verified by this wallet. Follow any
  /// handoffs in the journal until they mine or expire without replaying them.
  final bool observeOnly;

  ZcashMigrationRecord? afterStop({bool verified = true}) {
    if (!steps.any((s) => s.state == ZcashMigrationStepState.sent)) {
      return null;
    }
    final keep = [
      for (final step in steps)
        if (step.state == ZcashMigrationStepState.sent ||
            step.state == ZcashMigrationStepState.mined)
          step,
    ];
    if (verified && !observeOnly && engine != null) {
      final order = engine!['order']! as List;
      return copyWith(
        steps: keep,
        stopped: true,
        engine: {
          ...engine!,
          'order': [
            for (final (i, step) in steps.indexed)
              if (keep.contains(step)) order[i],
          ],
        },
      );
    }
    return ZcashMigrationRecord(
      steps: keep,
      plannedAtHeight: plannedAtHeight,
      residualZatoshis: residualZatoshis,
      outsideSpend: outsideSpend,
      stopped: true,
      observeOnly: true,
    );
  }

  bool get needsNewPlan => engine?['action'] == 'replan';
  bool get hasRefusal =>
      steps.any((step) => step.state == ZcashMigrationStepState.refused);

  bool readyAt(int place, int tip) {
    if (observeOnly) return false;
    final native = engine;
    return native != null &&
        native['tip'] == tip &&
        !hasRefusal &&
        native['action'] == 'broadcast' &&
        (native['order']! as List)[place] == native['id'];
  }

  /// Only Retry lifts a node refusal. A fresh scan must approve the next
  /// handoff, even if the native snapshot already offered those bytes again.
  ZcashMigrationRecord retryRefusals() => copyWith(
    engine: {...engine!, 'action': 'wait', 'id': null},
    steps: [
      for (final step in steps)
        if (step.state == ZcashMigrationStepState.refused)
          step.copyWith(
            state:
                step.transactionHex == null &&
                    (engine?['state'] as Map?)?['instance'] == null
                ? ZcashMigrationStepState.planned
                : ZcashMigrationStepState.built,
            failure: () => null,
          )
        else
          step,
    ],
  );

  /// The engine owns signing, dependency readiness, expiry and mining.
  /// The database retains the original encoding across every handoff.
  ZcashMigrationRecord advanced(
    zcash.Zip318Update update, {
    String? tipHash,
    List<Object>? proof,
  }) {
    final snapshot = update.snapshot;
    final db = (snapshot['state'] as Map?)?['instance'] is String;
    final height = snapshot['tip']! as int;
    final rows = (snapshot['rows']! as List).cast<Map<String, Object?>>();
    final byId = {for (final row in rows) row['id']! as int: row};
    final order = engine == null
        ? _displayOrder(rows)
        : (engine!['order']! as List).cast<int>();
    if ((!stopped && rows.length != steps.length) ||
        byId.length != rows.length ||
        order.length != steps.length ||
        order.toSet().length != steps.length) {
      throw StateError('Migration transaction count changed');
    }
    final next = <ZcashMigrationStep>[];
    var shifted = 0;
    for (final (index, id) in order.indexed) {
      final old = steps[index];
      final row = byId[id]!;
      final txid = row['txid']! as String;
      final due = row['height']! as int;
      final fee = row['fee']! as int;
      final until = row['until']! as int;
      final mined = row['mined'] as int?;
      final same = old.txid == txid;
      if (old.kind.name != row['kind'] ||
          old.denominationZatoshis != row['amount'] ||
          (engine == null &&
              (old.broadcastHeight != due || fee > old.feeZatoshis))) {
        throw StateError('Signed migration differs from the reviewed plan');
      }
      if (old.isUnsent && due > old.broadcastHeight && same) {
        shifted = max(shifted, due - old.broadcastHeight);
      }
      final state = switch (row['state']) {
        'mined' => ZcashMigrationStepState.mined,
        _ when row['dead'] == true => ZcashMigrationStepState.invalid,
        'proved' when row['delivery'] == 'refused' =>
          ZcashMigrationStepState.refused,
        'signed' || 'proved'
            when old.state == ZcashMigrationStepState.refused =>
          ZcashMigrationStepState.refused,
        _ when until <= height => ZcashMigrationStepState.expired,
        'signed' => ZcashMigrationStepState.planned,
        'proved'
            when row['delivery'] == 'unknown' ||
                row['delivery'] == 'accepted' =>
          ZcashMigrationStepState.sent,
        'proved' => ZcashMigrationStepState.built,
        'broadcast' => ZcashMigrationStepState.sent,
        _ => throw StateError('Unknown native migration state'),
      };
      final finalised =
          mined != null &&
          height - mined >= ZcashOrchardMigrationSchedule.finalDepth;
      final raw = update.built?['id'] == id
          ? update.built!['hex'] as String?
          : same
          ? old.transactionHex
          : null;
      if (!db &&
          raw == null &&
          (state == ZcashMigrationStepState.sent ||
              state == ZcashMigrationStepState.built)) {
        throw StateError('Missing extracted migration transaction');
      }
      next.add(
        ZcashMigrationStep(
          kind: old.kind,
          denominationZatoshis: old.denominationZatoshis,
          feeZatoshis: fee,
          broadcastHeight: due,
          expiryHeight: row['expiry']! as int,
          signedUntil: until,
          state: state,
          txid: txid,
          transactionHex: finalised ? null : raw,
          spends: (row['spends']! as List).cast<String>(),
          minedHeight: mined,
          answered:
              row['delivery'] == 'accepted' ||
              (same && (old.answered || mined != null)),
          handedHeight: same ? old.handedHeight : null,
          failure:
              state == ZcashMigrationStepState.refused ||
                  (same && state == ZcashMigrationStepState.sent)
              ? old.failure
              : null,
        ),
      );
    }
    return copyWith(
      steps: next,
      stopped: stopped || snapshot['status'] == 'cancelled',
      engine: {
        ...snapshot,
        if (engine?['anchorChanged'] == true) ...{
          'action': 'replan',
          'anchorChanged': true,
        },
        'proofs': {
          for (final row in rows)
            if (row['proof'] case final List<Object?> durable)
              row['txid']! as String: durable
            else if (proof != null && row['id'] == update.built?['id'])
              row['txid']! as String: proof
            else if ((engine?['proofs'] as Map?)?[row['txid']]
                case final List<Object?> checkpoint)
              row['txid']! as String: checkpoint,
        },
        'order': order,
        'tipHash': ?(tipHash ?? engine?['tipHash']),
      },
      shiftedBlocks: shifted > 0 ? () => shifted : null,
      shiftedAt: shifted > 0 ? height : null,
      outsideSpend:
          engine?['anchorChanged'] == true ||
          snapshot['action'] == 'replan' ||
          next.any((s) => s.state == ZcashMigrationStepState.invalid),
    );
  }

  final List<ZcashMigrationStep> steps;
  final int plannedAtHeight;

  /// What the plan leaves in Orchard.
  final int residualZatoshis;

  /// How many blocks the steps left to send were last moved later, because
  /// they could not be sent at their time. Null when they were not, when the
  /// move was within the slip ZIP 318 calls normal, or once a step was sent
  /// after it.
  final int? shiftedBlocks;

  /// The tip when the steps left to send were last moved later. A step sent
  /// with no answer before then is sent again first once they are due, and
  /// they keep their distance from that tip, which the move made the time
  /// of its sending.
  final int? shiftedAt;

  /// Whether a note of the migration was spent by a transaction outside it.
  /// Nothing more is built or sent until the user plans the rest again.
  final bool outsideSpend;

  /// Whether the user stopped the migration. Its transactions that were
  /// sent are followed until they are mined or expire; nothing more is
  /// built or sent.
  final bool stopped;

  int? get sentUntil => steps
      .where((step) => step.state == ZcashMigrationStepState.sent)
      .map((step) => step.lastMineable)
      .fold<int?>(null, (last, height) => max(last ?? height, height));

  /// Whether every step is mined.
  bool get isMined =>
      steps.every((step) => step.state == ZcashMigrationStepState.mined);

  /// Whether every step is mined in a block too deep to leave the chain:
  /// until then a step keeps its transaction, to hand it to a node again
  /// if a reorganisation takes its block out.
  bool get isDone =>
      isMined &&
      steps.every((step) {
        if ((engine?['state'] as Map?)?['instance'] == null) {
          return step.transactionHex == null;
        }
        final mined = step.minedHeight;
        return mined != null &&
            (engine!['tip']! as int) - mined >=
                ZcashOrchardMigrationSchedule.finalDepth;
      });

  Iterable<ZcashMigrationStep> get transfers =>
      steps.where((step) => !step.isPreparation);

  Iterable<ZcashMigrationStep> get preparations =>
      steps.where((step) => step.isPreparation);

  ZcashMigrationRecord copyWith({
    List<ZcashMigrationStep>? steps,
    int? Function()? shiftedBlocks,
    int? shiftedAt,
    bool? outsideSpend,
    bool? stopped,
    Map<String, Object?>? engine,
  }) => ZcashMigrationRecord(
    steps: steps ?? this.steps,
    plannedAtHeight: plannedAtHeight,
    residualZatoshis: residualZatoshis,
    shiftedBlocks: shiftedBlocks == null ? this.shiftedBlocks : shiftedBlocks(),
    shiftedAt: shiftedAt ?? this.shiftedAt,
    outsideSpend: outsideSpend ?? this.outsideSpend,
    stopped: stopped ?? this.stopped,
    observeOnly: observeOnly,
    engine: engine ?? this.engine,
  );

  Map<String, Object?> toJson() => {
    'engine': ?engine,
    'journal': [for (final step in steps) step.toJson()],
    'planned': plannedAtHeight,
    'residual': residualZatoshis,
    'shifted': ?shiftedBlocks,
    'shiftedAt': ?shiftedAt,
    if (outsideSpend) 'outside': true,
    if (stopped) 'stopped': true,
  };
}

/// Handoff and retry policy for transactions selected by the native engine.
abstract final class ZcashOrchardMigrationSchedule {
  /// How deep a block lies when no reorganisation can take it out of the
  /// chain: zebrad and zcashd finalise a block 100 blocks below the tip.
  static const finalDepth = 100;

  /// A cancelled native plan is terminal. Follow its possible handoffs
  /// from the local scan without advancing the engine or authorizing retries.
  static ZcashMigrationRecord? observeStopped(
    ZcashMigrationRecord record, {
    required Map<String, int> minedHeights,
    required int tip,
  }) {
    if (!record.stopped) {
      throw StateError(
        'Only a stopped journal can be observed without the engine',
      );
    }
    final steps = <ZcashMigrationStep>[];
    for (final step in record.steps) {
      if (step.state != ZcashMigrationStepState.sent &&
          step.state != ZcashMigrationStepState.mined) {
        continue;
      }
      final mined = minedHeights[step.txid!.toLowerCase()];
      if (mined != null) {
        steps.add(
          step.minedAt(mined, keepTransaction: tip - mined < finalDepth),
        );
      } else if (step.state == ZcashMigrationStepState.mined &&
          step.minedHeight != null &&
          tip - step.minedHeight! >= finalDepth) {
        steps.add(step);
      } else if (tip < step.lastMineable) {
        steps.add(
          step.state == ZcashMigrationStepState.mined ? step.outAgain() : step,
        );
      }
    }
    return steps.any((s) => s.state == ZcashMigrationStepState.sent)
        ? record.copyWith(steps: steps)
        : null;
  }

  /// A retry may occupy this tip. The engine decides which unsent steps
  /// are overdue from their own dependencies, independently of this hold.
  static int respaceFrom(
    ZcashMigrationRecord record,
    int tip, {
    Iterable<String> minedProtocolTxids = const [],
  }) {
    // The scan may have found the handoff mined while the wallet slept.
    late final mined = {for (final id in minedProtocolTxids) id.toLowerCase()};
    var first = tip;
    for (final step in record.steps) {
      if (step.state == ZcashMigrationStepState.sent &&
          !step.answered &&
          tip < step.expiryHeight &&
          (mined.isEmpty ||
              !mined.contains(
                zcash.reverseTxidByteOrder(step.txid!.toLowerCase()),
              ))) {
        final last = max(step.handedHeight ?? 0, record.shiftedAt ?? 0);
        first = min(first, max(step.broadcastHeight, last));
      }
    }
    return first;
  }

  /// How many blocks after a node took a step that no block holds yet it is
  /// handed to a node again, as a send is: a node that restarts loses what
  /// it held before it reached other nodes.
  static const handAgainAfterBlocks = 10;

  static bool _pricedNow(
    ZcashMigrationStep step,
    int tip,
    zcash.Zip318Parameters parameters,
  ) => step.pricedAt(
    zcash.NativeZcashFees(
      network: parameters.network.name,
      targetHeight: tip + 1,
    ),
  );

  // The sync tip and migration are persisted separately. The last
  // reconciliation may not have made it to disk before a broadcast.
  static bool _due(
    ZcashMigrationStep step,
    int tip,
    zcash.Zip318Parameters parameters,
  ) =>
      step.signedUntil != null &&
      step.broadcastHeight <= tip &&
      tip < step.lastMineable &&
      (step.state != ZcashMigrationStepState.built ||
          _pricedNow(step, tip, parameters));

  /// The place of the step to hand to a node as of [chainHeight]: one that
  /// was sent with no answer, or that a node took [handAgainAfterBlocks] or
  /// more before and no block holds, while the plan remains active, or
  /// else the one built for its block. A step with no answer that was the
  /// last handed over goes after the others, and the built one goes first
  /// then, so that the steps a node keeps refusing take turns with the rest
  /// and hold none of them back until they expire. Null when there is none.
  static int? nextToSend(
    ZcashMigrationRecord record,
    int chainHeight, {
    zcash.Zip318Parameters parameters = const zcash.Zip318Parameters(),
  }) {
    if (record.stopped ||
        record.observeOnly ||
        record.engine?['tip'] != chainHeight) {
      return null;
    }
    final steps = record.steps;
    final again = [
      for (var place = 0; place < steps.length; place++)
        if (steps[place] case final step
            when step.state == ZcashMigrationStepState.sent &&
                _due(step, chainHeight, parameters) &&
                (!step.answered ||
                    chainHeight - (step.handedHeight ?? step.broadcastHeight) >=
                        handAgainAfterBlocks))
          place,
    ];
    final lastHanded = steps.fold<int?>(
      null,
      (last, step) => switch (step.handedHeight) {
        final height? => max(last ?? height, height),
        null => last,
      },
    );
    bool waits(int place) =>
        !steps[place].answered &&
        lastHanded != null &&
        steps[place].handedHeight == lastHanded;
    int? built;
    if (!record.outsideSpend && !record.stopped) {
      for (var place = 0; place < steps.length; place++) {
        final step = steps[place];
        if (step.state == ZcashMigrationStepState.built &&
            record.readyAt(place, chainHeight) &&
            _due(step, chainHeight, parameters)) {
          built = place;
          break;
        }
      }
    }
    if (built != null && again.any(waits)) return built;
    for (final place in again) {
      if (!waits(place)) return place;
    }
    return built ?? again.firstOrNull;
  }
}

Duration _estimate(zcash.Zip318Parameters parameters, int tip, int height) =>
    zcash.nativeZcashBlockTimes(
      parameters: parameters,
      tipHeight: tip,
      heights: [height],
    )[height]!;

final class ZcashOrchardMigration {
  const ZcashOrchardMigration({
    required this.orchardZatoshis,
    required this.chainHeight,
    this.record,
    this.unreadable = false,
    this.building = false,
    this.holdsSmallestTransfer = false,
    this.parameters = const zcash.Zip318Parameters(),
    this.transferFee = zcash.zip318TransferFeeZatoshis,
    this.preparationFee = zcash.zip318PreparationFeeZatoshis,
  });

  final zcash.Zip318Parameters parameters;
  final int transferFee;
  final int preparationFee;

  int get smallestTransferZatoshis =>
      zcash.Zip318Parameters.provisional.maxResidualValueZatoshis + transferFee;

  int get minimumZatoshis => smallestTransferZatoshis + preparationFee;

  /// Whether a note holds exactly [smallestTransferZatoshis], which a
  /// transfer spends without a preparation.
  final bool holdsSmallestTransfer;

  /// Whether the Orchard funds are enough for a migration to move any of
  /// them.
  bool get canMove =>
      orchardZatoshis >= minimumZatoshis || holdsSmallestTransfer;

  /// What the wallet holds in Orchard: the balance at risk, which only a
  /// migration moves to Ironwood.
  final int orchardZatoshis;

  /// The tip of the last sync.
  final int chainHeight;

  /// The migration under way. Null when there is none, or it is
  /// [unreadable].
  final ZcashMigrationRecord? record;

  /// Whether the record of a migration on file does not read, as one a
  /// later version of the app wrote. Its transactions may still be mined.
  final bool unreadable;

  /// Whether a step is being built, which can take minutes: an action on
  /// the migration waits for it.
  final bool building;

  /// The last block a transaction of the migration that was sent can be
  /// mined in. Null when none was sent that may still be.
  int? get sentUntil => record?.sentUntil;

  /// The status panel shows only the next action or the finality height.
  Duration until(int height) => height <= chainHeight
      ? Duration.zero
      : _estimate(parameters, chainHeight, height);

  Iterable<ZcashMigrationStep> get _steps => record?.steps ?? const [];

  int get transferCount => _steps.where((step) => !step.isPreparation).length;

  int get transfersMined => _steps
      .where(
        (step) =>
            !step.isPreparation && step.state == ZcashMigrationStepState.mined,
      )
      .length;

  /// What the transfers that are mined moved to Ironwood.
  int get movedZatoshis => _steps
      .where(
        (step) =>
            !step.isPreparation && step.state == ZcashMigrationStepState.mined,
      )
      .fold(0, (sum, step) => sum + step.denominationZatoshis);

  /// The preparations that were sent and are not mined yet.
  int get preparationsWaiting => _steps
      .where(
        (step) =>
            step.isPreparation && step.state == ZcashMigrationStepState.sent,
      )
      .length;

  /// The steps that expired or that a node refused, which [record] plans
  /// again on a retry.
  int get stepsToRetry => _steps.where((step) => step.needsRetry).length;

  /// The step that was sent and that no node answered, which can be sent
  /// again now. Null when there is none.
  ZcashMigrationStep? get unanswered => _steps
      .where(
        (step) =>
            record?.observeOnly != true &&
            record?.engine?['tip'] == chainHeight &&
            step.state == ZcashMigrationStepState.sent &&
            !step.answered &&
            ZcashOrchardMigrationSchedule._due(step, chainHeight, parameters),
      )
      .firstOrNull;

  /// The step a broadcast hands to a node next, as Send now does. Null when
  /// there is none.
  ZcashMigrationStep? get toSend => switch (record) {
    final record? => switch (ZcashOrchardMigrationSchedule.nextToSend(
      record,
      chainHeight,
      parameters: parameters,
    )) {
      final place? => record.steps[place],
      null => null,
    },
    null => null,
  };

  /// The step that is built and due, which a broadcast sends shortly.
  ZcashMigrationStep? get ready => _steps
      .where(
        (step) =>
            step.state == ZcashMigrationStepState.built &&
            (record?.readyAt(record!.steps.indexOf(step), chainHeight) ??
                false) &&
            ZcashOrchardMigrationSchedule._due(step, chainHeight, parameters),
      )
      .firstOrNull;

  /// The engine may select a step with its own funding while other
  /// preparations are pending. The UI never infers it from the journal.
  ZcashMigrationStep? get next {
    final migration = record;
    final engine = migration?.engine;
    if (migration == null ||
        engine == null ||
        migration.hasRefusal ||
        migration.needsNewPlan ||
        migration.stopped ||
        migration.observeOnly ||
        migration.outsideSpend ||
        engine['tip'] != chainHeight) {
      return null;
    }
    if (engine['upcoming'] case {'id': final int id}) {
      final place = (engine['order']! as List).indexOf(id);
      if (place >= 0 && place < migration.steps.length) {
        final step = migration.steps[place];
        if (step.state == ZcashMigrationStepState.planned) return step;
      }
    }
    return null;
  }

  bool get nextWaits =>
      next != null && (record?.engine?['upcoming'] as Map?)?['waits'] == true;

  /// Whether every step is mined, and the record is kept until the last
  /// block is too deep to leave the chain.
  bool get finishing => record?.isMined ?? false;

  /// The tip at which the last block of a mined step that keeps its
  /// transaction is too deep to leave the chain. Null when no step does.
  int? get finalAt => _steps
      .where(
        (step) =>
            step.state == ZcashMigrationStepState.mined &&
            step.transactionHex != null,
      )
      .map(
        (step) =>
            (step.minedHeight ?? chainHeight) +
            ZcashOrchardMigrationSchedule.finalDepth,
      )
      .fold<int?>(null, (last, height) => max(last ?? height, height));
}

/// A migration the wallet planned and the user has not confirmed: see
/// [ZcashMigrationRecord.fromPlan].
final class ZcashOrchardMigrationProposal {
  ZcashOrchardMigrationProposal({
    required this.record,
    required this.orchardZatoshis,
    this.directFunding = const {},
    this.ticket,
    this.noteOrder = const [],
    required this.migratedZatoshis,
    required this.feeZatoshis,
    required this.chainHeight,
    this.parameters = const zcash.Zip318Parameters(),
  });

  final ZcashMigrationRecord record;

  /// Direct transfers spend a wallet note without a preparation.
  final Map<String, int> directFunding;
  final String? ticket;
  final List<String> noteOrder;

  /// What the wallet holds in Orchard.
  final int orchardZatoshis;

  /// What the transfers move to Ironwood together.
  final int migratedZatoshis;

  /// The fees of every transaction of the migration.
  final int feeZatoshis;

  /// The tip of the last sync, which the schedule starts from.
  final int chainHeight;
  final zcash.Zip318Parameters parameters;
  late final _estimates = zcash.nativeZcashBlockTimes(
    parameters: parameters,
    tipHeight: chainHeight,
    heights: record.steps.map((step) => step.broadcastHeight),
  );

  /// What stays in Orchard.
  int get remainingZatoshis => orchardZatoshis - migratedZatoshis - feeZatoshis;

  /// About how long until [height].
  Duration until(int height) => height <= chainHeight
      ? Duration.zero
      : _estimates[height] ?? _estimate(parameters, chainHeight, height);
}
