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

/// A note a preparation spends: a note of the wallet, by its nullifier, or
/// an output of an earlier preparation of the migration, by that
/// preparation's place among the steps and the output's value.
final class ZcashMigrationInput {
  const ZcashMigrationInput.note({
    required String this.nullifier,
    required this.valueZatoshis,
  }) : step = null;

  const ZcashMigrationInput.prior({
    required int this.step,
    required this.valueZatoshis,
  }) : nullifier = null;

  factory ZcashMigrationInput.fromJson(Map<String, Object?> json) =>
      json['step'] == null
      ? ZcashMigrationInput.note(
          nullifier: json['note']! as String,
          valueZatoshis: json['value']! as int,
        )
      : ZcashMigrationInput.prior(
          step: json['step']! as int,
          valueZatoshis: json['value']! as int,
        );

  final String? nullifier;
  final int? step;
  final int valueZatoshis;

  Map<String, Object?> toJson() => {
    'note': ?nullifier,
    'step': ?step,
    'value': valueZatoshis,
  };
}

final class ZcashMigrationStep {
  const ZcashMigrationStep({
    required this.kind,
    required this.broadcastHeight,
    required this.expiryHeight,
    this.inputs = const [],
    this.outputs = const [],
    this.denominationZatoshis = 0,
    this.fundingZatoshis = 0,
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
        inputs: [
          for (final input in (json['inputs'] as List? ?? const []))
            ZcashMigrationInput.fromJson((input as Map).cast()),
        ],
        outputs: (json['outputs'] as List? ?? const []).cast<int>(),
        denominationZatoshis: json['denomination'] as int? ?? 0,
        fundingZatoshis: json['funding'] as int? ?? 0,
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

  /// What a preparation spends.
  final List<ZcashMigrationInput> inputs;

  /// What a preparation makes, each a note at the wallet's internal Orchard
  /// address.
  final List<int> outputs;

  /// What a transfer moves to Ironwood.
  final int denominationZatoshis;

  /// The note a transfer spends: its amount and fee.
  final int fundingZatoshis;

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

  int get feeZatoshis => isPreparation
      ? zcash.zip318PreparationFeeZatoshis
      : fundingZatoshis - denominationZatoshis;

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
    inputs: inputs,
    outputs: outputs,
    denominationZatoshis: denominationZatoshis,
    fundingZatoshis: fundingZatoshis,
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
        inputs: inputs,
        outputs: outputs,
        denominationZatoshis: denominationZatoshis,
        fundingZatoshis: fundingZatoshis,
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
    inputs: inputs,
    outputs: outputs,
    denominationZatoshis: denominationZatoshis,
    fundingZatoshis: fundingZatoshis,
    state: ZcashMigrationStepState.sent,
    txid: txid,
    transactionHex: transactionHex,
    spends: spends,
    answered: true,
    handedHeight: handedHeight,
  );

  /// Built as [txid], which spends [spends].
  ZcashMigrationStep builtAs({
    required String txid,
    required String transactionHex,
    required List<String> spends,
  }) => ZcashMigrationStep(
    kind: kind,
    broadcastHeight: broadcastHeight,
    expiryHeight: expiryHeight,
    inputs: inputs,
    outputs: outputs,
    denominationZatoshis: denominationZatoshis,
    fundingZatoshis: fundingZatoshis,
    state: ZcashMigrationStepState.built,
    txid: txid,
    transactionHex: transactionHex,
    spends: spends,
  );

  /// Planned again for [broadcastHeight], to be built anew.
  ZcashMigrationStep plannedFor(int broadcastHeight, int expiryHeight) =>
      ZcashMigrationStep(
        kind: kind,
        broadcastHeight: broadcastHeight,
        expiryHeight: expiryHeight,
        inputs: inputs,
        outputs: outputs,
        denominationZatoshis: denominationZatoshis,
        fundingZatoshis: fundingZatoshis,
      );

  Map<String, Object?> toJson() => {
    'kind': kind.name,
    'broadcast': broadcastHeight,
    'expiry': expiryHeight,
    if (inputs.isNotEmpty)
      'inputs': [for (final input in inputs) input.toJson()],
    if (outputs.isNotEmpty) 'outputs': outputs,
    if (!isPreparation) 'denomination': denominationZatoshis,
    if (!isPreparation) 'funding': fundingZatoshis,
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
  });

  /// The migration of [plan], drawn as of [plannedAtHeight] from [notes],
  /// the notes whose values the plan was given, in that order.
  factory ZcashMigrationRecord.fromPlan({
    required zcash.Zip318MigrationPlan plan,
    required List<zcash.ZcashScannedNote> notes,
    required int plannedAtHeight,
  }) {
    final steps = <ZcashMigrationStep>[];
    final placeOf = <(int, int), int>{};
    for (final preparation in plan.preparations) {
      placeOf[(preparation.layer, preparation.index)] = steps.length;
      steps.add(
        ZcashMigrationStep(
          kind: ZcashMigrationStepKind.preparation,
          broadcastHeight: preparation.broadcastHeight,
          expiryHeight: preparation.expiryHeight,
          inputs: [
            for (final input in preparation.inputs)
              if (input.walletIndex case final index?)
                ZcashMigrationInput.note(
                  nullifier: notes[index].nullifier!,
                  valueZatoshis: input.valueZatoshis,
                )
              else
                ZcashMigrationInput.prior(
                  step: placeOf[(input.layer!, input.transaction!)]!,
                  valueZatoshis: input.valueZatoshis,
                ),
          ],
          outputs: [
            for (final output in preparation.outputs) output.valueZatoshis,
          ],
        ),
      );
    }
    // The transfers after the preparations, whose places their inputs name,
    // in the order of their schedule.
    steps.addAll(
      [
        for (final transfer in plan.transfers)
          ZcashMigrationStep(
            kind: ZcashMigrationStepKind.transfer,
            broadcastHeight: transfer.broadcastHeight,
            expiryHeight: transfer.expiryHeight,
            denominationZatoshis: transfer.denominationZatoshis,
            fundingZatoshis: transfer.fundingZatoshis,
          ),
      ]..sort((a, b) => a.broadcastHeight.compareTo(b.broadcastHeight)),
    );
    return ZcashMigrationRecord(
      steps: steps,
      plannedAtHeight: plannedAtHeight,
      residualZatoshis: plan.residualZatoshis,
    );
  }

  factory ZcashMigrationRecord.fromJson(Map<String, Object?> json) =>
      ZcashMigrationRecord(
        steps: [
          for (final step in json['steps']! as List)
            ZcashMigrationStep.fromJson((step as Map).cast()),
        ],
        plannedAtHeight: json['planned']! as int,
        residualZatoshis: json['residual']! as int,
        shiftedBlocks: json['shifted'] as int?,
        shiftedAt: json['shiftedAt'] as int?,
        outsideSpend: json['outside'] as bool? ?? false,
        stopped: json['stopped'] as bool? ?? false,
      );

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

  /// Whether every step is mined.
  bool get isMined =>
      steps.every((step) => step.state == ZcashMigrationStepState.mined);

  /// Whether every step is mined in a block too deep to leave the chain:
  /// until then a step keeps its transaction, to hand it to a node again
  /// if a reorganisation takes its block out.
  bool get isDone =>
      isMined && steps.every((step) => step.transactionHex == null);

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
  }) => ZcashMigrationRecord(
    steps: steps ?? this.steps,
    plannedAtHeight: plannedAtHeight,
    residualZatoshis: residualZatoshis,
    shiftedBlocks: shiftedBlocks == null ? this.shiftedBlocks : shiftedBlocks(),
    shiftedAt: shiftedAt ?? this.shiftedAt,
    outsideSpend: outsideSpend ?? this.outsideSpend,
    stopped: stopped ?? this.stopped,
  );

  Map<String, Object?> toJson() => {
    'steps': [for (final step in steps) step.toJson()],
    'planned': plannedAtHeight,
    'residual': residualZatoshis,
    'shifted': ?shiftedBlocks,
    'shiftedAt': ?shiftedAt,
    if (outsideSpend) 'outside': true,
    if (stopped) 'stopped': true,
  };
}

/// An unspent Orchard note of the wallet, as a migration sees it.
typedef ZcashMigrationNote = ({
  String nullifier,
  int value,
  String tx,
  int height,
});

/// What the steps of a migration are doing, worked out from a sync: see
/// [reconcile].
abstract final class ZcashOrchardMigrationSchedule {
  /// How late a step may be sent before the wallet calls it overdue: ZIP
  /// 318 treats a slip of about two hours as normal operation.
  static const slipReferenceBlocks = 96;

  /// How deep a block lies when no reorganisation can take it out of the
  /// chain: zebrad and zcashd finalise a block 100 blocks below the tip.
  static const finalDepth = 100;

  /// How many blocks before a network upgrade no step is built: a step is
  /// signed for the consensus branch of the block after the sync that
  /// builds it, and one signed for the branch before the upgrade can no
  /// longer be mined once it activates. ZIP 318's mining margin of a
  /// preparation.
  static const upgradeMarginBlocks = 10;

  /// [record] as of a sync that ended at [chainHeight], which found
  /// [unspent] Orchard notes and the transactions of [minedHeights].
  ///
  /// A step whose transaction a block holds is mined. One that was mined in
  /// a block that left the chain before it was final, also while the wallet
  /// was closed, is out again, and is
  /// handed to a node again, as are the steps that spend what it made. One
  /// that is out and can no longer be mined expired, as one signed for the
  /// consensus branch before a network upgrade that activates with the next
  /// block. One whose notes another transaction spent makes the record
  /// [ZcashMigrationRecord.outsideSpend], as does a transfer whose note no
  /// longer exists once every preparation is mined.
  ///
  /// With [atOpen], the first sync since the wallet was opened, the steps
  /// left to send are moved later when any of them is due, so that the
  /// earliest is due now and the others keep their place after it: ZIP 318
  /// sends no more than one overdue transfer when the wallet opens, and the
  /// steps were due while the wallet was closed. A step that was sent with
  /// no answer, and is sent again now, counts as the earliest. At any other
  /// sync they are moved so when the earliest is later than the slip ZIP 318
  /// calls normal, as after the app slept, the node or Tor could not be
  /// reached, or a transfer waited long for a preparation: one step a sync
  /// would otherwise send the overdue ones a few minutes apart. A step that
  /// waits for a preparation is not late.
  static ZcashMigrationRecord reconcile({
    required ZcashMigrationRecord record,
    required List<ZcashMigrationNote> unspent,
    required Map<String, int> minedHeights,
    required int chainHeight,
    required zcash.Zip318Parameters parameters,
    bool atOpen = false,
  }) {
    final unspentNullifiers = {for (final note in unspent) note.nullifier};
    var outside = record.outsideSpend;
    // What blocks hold first, as the steps that follow depend on it. A step
    // mined in a block that left the chain before it was final is out again:
    // it keeps its transaction until a sync finds its block final.
    final current = [
      for (final step in record.steps)
        if (step.txid case final txid?
            when minedHeights[txid.toLowerCase()] != null)
          step.minedAt(
            minedHeights[txid.toLowerCase()]!,
            keepTransaction:
                chainHeight - minedHeights[txid.toLowerCase()]! < finalDepth,
          )
        else if (step.state == ZcashMigrationStepState.mined &&
            step.transactionHex != null)
          step.outAgain()
        else
          step,
    ];
    final upgrade = parameters.nu7ActivationHeight;
    // A stopped record keeps only the steps that were sent or mined, so the
    // places its inputs name are no longer theirs: it builds nothing, and
    // its steps are followed as they are.
    bool waits(ZcashMigrationStep step) =>
        !record.stopped && _waits(current, step);
    final steps = [
      for (final step in current)
        switch (step) {
          _ when step.state == ZcashMigrationStepState.mined => step,
          _
              when step.isOut &&
                  (chainHeight >= step.expiryHeight ||
                      (upgrade != null &&
                          step.broadcastHeight + 1 < upgrade &&
                          chainHeight + 1 >= upgrade)) =>
            step.copyWith(state: ZcashMigrationStepState.expired),
          // What it spends was made by a step that is out again: a built one
          // is built again once that is mined, and a sent one is followed.
          _ when step.state == ZcashMigrationStepState.built && waits(step) =>
            step.plannedFor(step.broadcastHeight, step.expiryHeight),
          _ when step.state == ZcashMigrationStepState.sent && waits(step) =>
            step,
          _
              when step.isOut &&
                  step.spends.any(
                    (spent) => !unspentNullifiers.contains(spent),
                  ) =>
            step.copyWith(state: ZcashMigrationStepState.invalid),
          _
              when step.state == ZcashMigrationStepState.planned &&
                  step.inputs.any(
                    (input) =>
                        input.nullifier != null &&
                        !unspentNullifiers.contains(input.nullifier),
                  ) =>
            step.copyWith(state: ZcashMigrationStepState.invalid),
          _ => step,
        },
    ];
    if (steps.any((step) => step.state == ZcashMigrationStepState.invalid)) {
      outside = true;
    }
    // Once every preparation is mined, each transfer left to build has a
    // note of its funding value that nothing else of the migration spends.
    if (!outside &&
        steps
            .where((step) => step.isPreparation)
            .every((step) => step.state == ZcashMigrationStepState.mined)) {
      final held = <int, int>{};
      final reserved = reservedNullifiers(steps);
      for (final note in unspent) {
        if (!reserved.contains(note.nullifier)) {
          held[note.value] = (held[note.value] ?? 0) + 1;
        }
      }
      final needed = <int, int>{};
      for (final step in steps) {
        if (!step.isPreparation &&
            (step.state == ZcashMigrationStepState.planned ||
                step.needsRetry)) {
          needed[step.fundingZatoshis] =
              (needed[step.fundingZatoshis] ?? 0) + 1;
        }
      }
      if (needed.entries.any((entry) => (held[entry.key] ?? 0) < entry.value)) {
        outside = true;
      }
    }
    var reconciled = record.copyWith(steps: steps, outsideSpend: outside);
    if (!outside &&
        !reconciled.stopped &&
        (atOpen ||
            _lateness(reconciled, chainHeight) >
                _slip(chainHeight, parameters))) {
      reconciled = shiftOverdue(
        reconciled,
        chainHeight,
        parameters,
        unanswered: atOpen,
      );
    }
    return reconciled;
  }

  /// Whether [step] of [steps] waits for a preparation that is not mined: a
  /// transfer for any, and a preparation for the ones whose notes it
  /// spends.
  static bool _waits(List<ZcashMigrationStep> steps, ZcashMigrationStep step) =>
      (!step.isPreparation &&
          steps.any(
            (other) =>
                other.isPreparation &&
                other.state != ZcashMigrationStepState.mined,
          )) ||
      step.inputs.any(
        (input) =>
            input.step != null &&
            steps[input.step!].state != ZcashMigrationStepState.mined,
      );

  /// The nullifiers of the notes that the steps of [steps] which may still
  /// be mined spend, or will: a note is spent by one step only.
  static Set<String> reservedNullifiers(Iterable<ZcashMigrationStep> steps) => {
    for (final step in steps)
      if (step.isOut) ...step.spends,
    for (final step in steps)
      if (step.state == ZcashMigrationStepState.planned)
        for (final input in step.inputs)
          if (input.nullifier case final nullifier?) nullifier,
  };

  /// [record] with the steps left to send moved later by as many blocks as
  /// the earliest of them is late at [chainHeight], when any is, or with
  /// [unanswered] a step sent with no answer, which is sent again now. A
  /// built one keeps its transaction where it can: see [_moved].
  static ZcashMigrationRecord shiftOverdue(
    ZcashMigrationRecord record,
    int chainHeight,
    zcash.Zip318Parameters parameters, {
    bool unanswered = false,
  }) {
    final offset = _lateness(record, chainHeight, unanswered: unanswered);
    if (offset == 0) return record;
    final slip = _slip(chainHeight, parameters);
    return record.copyWith(
      steps: [
        for (final step in record.steps)
          if (step.isUnsent)
            _moved(step, step.broadcastHeight + offset, parameters)
          else
            step,
      ],
      shiftedBlocks: () => offset > slip ? offset : null,
      shiftedAt: chainHeight,
    );
  }

  /// [step], left to send, moved to [height]. A built one keeps its
  /// transaction, as ZIP 318 keeps a signed one, while that holds at
  /// [height]: its expiry is the canonical expiry of a step sent then, and
  /// it is signed for the consensus branch of then, as no network upgrade
  /// activates in between. Otherwise it is planned again, to be built anew.
  static ZcashMigrationStep _moved(
    ZcashMigrationStep step,
    int height,
    zcash.Zip318Parameters parameters,
  ) {
    final expiry = zcash.Zip318Schedule.canonicalExpiryHeight(
      height,
      parameters,
    );
    final upgrade = parameters.nu7ActivationHeight;
    if (step.state == ZcashMigrationStepState.built &&
        expiry == step.expiryHeight &&
        (upgrade == null ||
            (step.broadcastHeight + 1 < upgrade) == (height + 1 < upgrade))) {
      return step.copyWith(broadcastHeight: height);
    }
    return step.plannedFor(height, expiry);
  }

  /// How many blocks the earliest step left to send that can be built is
  /// late at [chainHeight], when one is. With [unanswered], a step sent with
  /// no answer that may still be mined counts as the earliest then, as it is
  /// sent again first: the steps after it keep their distance from when it
  /// was last sent, or from the last move of the schedule, which made that
  /// the time it is sent again, whichever came later. It does not count
  /// once no step left to send is late. 0 when none is.
  static int _lateness(
    ZcashMigrationRecord record,
    int chainHeight, {
    bool unanswered = false,
  }) {
    final steps = record.steps;
    final due = [
      for (final step in steps)
        if (step.broadcastHeight < chainHeight &&
            step.isUnsent &&
            !_waits(steps, step))
          step.broadcastHeight,
    ];
    if (due.isEmpty) return 0;
    if (unanswered) {
      for (final step in steps) {
        final since = max(
          step.broadcastHeight,
          max(step.handedHeight ?? 0, record.shiftedAt ?? 0),
        );
        if (step.state == ZcashMigrationStepState.sent &&
            !step.answered &&
            chainHeight < step.expiryHeight &&
            since < chainHeight) {
          due.add(since);
        }
      }
    }
    return chainHeight - due.reduce(min);
  }

  /// [slipReferenceBlocks] in the blocks of [chainHeight].
  static int _slip(int chainHeight, zcash.Zip318Parameters parameters) =>
      slipReferenceBlocks *
      parameters.blockSpacing.blocksPerReferenceBlock(chainHeight);

  /// The place of the step to build next as of [chainHeight]: the planned
  /// step whose block came first, when nothing built waits to be sent and
  /// every preparation it spends from is mined. A transfer waits until
  /// every preparation is mined: its note may be the output of any of them,
  /// and one that is due first would otherwise hold back a preparation
  /// planned again after it. Nothing is built in the [upgradeMarginBlocks]
  /// before the network upgrade of [parameters] activates: it is built for
  /// the upgrade's branch once that is next. Null when there is none.
  static int? nextToBuild(
    ZcashMigrationRecord record,
    int chainHeight, {
    zcash.Zip318Parameters? parameters,
  }) {
    if (record.outsideSpend) return null;
    final upgrade = parameters?.nu7ActivationHeight;
    if (upgrade != null &&
        chainHeight + 1 < upgrade &&
        upgrade - (chainHeight + 1) <= upgradeMarginBlocks) {
      return null;
    }
    final steps = record.steps;
    if (steps.any((step) => step.state == ZcashMigrationStepState.built)) {
      return null;
    }
    int? next;
    for (var place = 0; place < steps.length; place++) {
      final step = steps[place];
      if (step.state != ZcashMigrationStepState.planned ||
          step.broadcastHeight > chainHeight) {
        continue;
      }
      if (_waits(steps, step)) continue;
      if (next == null || step.broadcastHeight < steps[next].broadcastHeight) {
        next = place;
      }
    }
    return next;
  }

  /// How many blocks after a node took a step that no block holds yet it is
  /// handed to a node again, as a send is: a node that restarts loses what
  /// it held before it reached other nodes.
  static const handAgainAfterBlocks = 10;

  /// The place of the step to hand to a node as of [chainHeight]: one that
  /// was sent with no answer, or that a node took [handAgainAfterBlocks] or
  /// more before and no block holds, also in a migration that stopped; or
  /// else the one built for its block. A step with no answer that was the
  /// last handed over goes after the others, and the built one goes first
  /// then, so that the steps a node keeps refusing take turns with the rest
  /// and hold none of them back until they expire. Null when there is none.
  static int? nextToSend(ZcashMigrationRecord record, int chainHeight) {
    final steps = record.steps;
    final again = [
      for (var place = 0; place < steps.length; place++)
        if (steps[place] case final step
            when step.state == ZcashMigrationStepState.sent &&
                chainHeight < step.expiryHeight &&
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
            step.broadcastHeight <= chainHeight &&
            chainHeight < step.expiryHeight) {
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

  /// [record] with each step that expired or was refused planned again, a
  /// fresh delay after [chainHeight] drawn with [random], as ZIP 318 draws
  /// the delays of its schedule: a preparation's from its shorter
  /// distribution. With [expiredOnly], the steps that expired, which a sync
  /// plans again without the user: a refused one waits for the user, who
  /// sees why it was refused.
  static ZcashMigrationRecord retry(
    ZcashMigrationRecord record,
    int chainHeight,
    zcash.Zip318Parameters parameters,
    Random random, {
    bool expiredOnly = false,
  }) => record.copyWith(
    steps: [
      for (final step in record.steps)
        if (expiredOnly
            ? step.state == ZcashMigrationStepState.expired
            : step.needsRetry)
          () {
            final height = parameters.blockSpacing.advance(
              chainHeight,
              drawDelay(
                random,
                meanBlocks: step.isPreparation
                    ? parameters.prepMeanDelayBlocks
                    : parameters.meanDelayBlocks,
                maxBlocks: step.isPreparation
                    ? parameters.prepMaxDelayBlocks
                    : parameters.maxDelayBlocks,
              ),
            );
            return step.plannedFor(
              height,
              zcash.Zip318Schedule.canonicalExpiryHeight(height, parameters),
            );
          }()
        else
          step,
    ],
  );

  /// A delay in reference blocks from an exponential distribution of mean
  /// [meanBlocks], rounded, a draw above [maxBlocks] drawn again.
  static int drawDelay(
    Random random, {
    required int meanBlocks,
    required int maxBlocks,
  }) {
    while (true) {
      final u = 1 - random.nextDouble();
      final delay = (-meanBlocks * log(u)).round();
      if (delay <= maxBlocks) return delay;
    }
  }
}

/// Plans a migration of the Orchard notes worth [noteValues] as of
/// [tipHeight]: [zcash.planNativeZip318Migration], which tests replace.
typedef ZcashMigrationPlanner = zcash.Zip318MigrationPlan Function({
  required String network,
  required List<int> noteValues,
  required int tipHeight,
  int? regtestNu63ActivationHeight,
});

/// Where the migration of a wallet's Orchard funds to Ironwood stands.
final class ZcashOrchardMigration {
  const ZcashOrchardMigration({
    required this.orchardZatoshis,
    required this.chainHeight,
    this.record,
    this.unreadable = false,
    this.building = false,
    this.secondsPerBlock = 75,
    this.holdsSmallestTransfer = false,
  });

  /// What a note spends on ZIP 318's smallest transfer: 0.01 ZEC, and the
  /// transfer's fee.
  static final smallestTransferZatoshis =
      zcash.Zip318Parameters.provisional.maxResidualValueZatoshis +
      zcash.zip318TransferFeeZatoshis;

  /// The least Orchard funds a migration moves anything of: the smallest
  /// transfer, and the fee of the preparation that makes a note of exactly
  /// what it spends.
  static final minimumZatoshis =
      smallestTransferZatoshis + zcash.zip318PreparationFeeZatoshis;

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
  /// later version of the app wrote. Stopping the migration clears it.
  final bool unreadable;

  /// Whether a step is being built, which can take minutes: an action on
  /// the migration waits for it.
  final bool building;

  /// The last block a transaction of the migration that was sent can be
  /// mined in. Null when none was sent that may still be.
  int? get sentUntil => _steps
      .where((step) => step.state == ZcashMigrationStepState.sent)
      .map((step) => step.expiryHeight)
      .fold<int?>(null, (last, height) => max(last ?? height, height));

  /// How long a block takes at [chainHeight].
  final int secondsPerBlock;

  /// About how long until [height]. Zero once it is reached.
  Duration until(int height) =>
      Duration(seconds: max(0, height - chainHeight) * secondsPerBlock);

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
            step.state == ZcashMigrationStepState.sent &&
            !step.answered &&
            chainHeight < step.expiryHeight,
      )
      .firstOrNull;

  /// The step a broadcast hands to a node next, as Send now does. Null when
  /// there is none.
  ZcashMigrationStep? get toSend => switch (record) {
    final record? => switch (ZcashOrchardMigrationSchedule.nextToSend(
      record,
      chainHeight,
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
            step.broadcastHeight <= chainHeight,
      )
      .firstOrNull;

  /// The step to send next that is not built yet: the one whose block comes
  /// first. Null when there is none.
  /// A transfer is not next while a preparation is not mined: it waits for
  /// the notes the preparations make.
  ZcashMigrationStep? get next {
    final preparing = _steps.any(
      (step) =>
          step.isPreparation && step.state != ZcashMigrationStepState.mined,
    );
    final planned =
        _steps
            .where(
              (step) =>
                  step.state == ZcashMigrationStepState.planned &&
                  (step.isPreparation || !preparing),
            )
            .toList()
          ..sort((a, b) => a.broadcastHeight.compareTo(b.broadcastHeight));
    return planned.firstOrNull;
  }

  /// Whether [next] waits for a preparation it spends from to be mined.
  bool get nextWaits => switch ((record, next)) {
    (final record?, final step?) => ZcashOrchardMigrationSchedule._waits(
      record.steps,
      step,
    ),
    _ => false,
  };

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
  const ZcashOrchardMigrationProposal({
    required this.record,
    required this.orchardZatoshis,
    required this.migratedZatoshis,
    required this.feeZatoshis,
    required this.chainHeight,
    required this.secondsPerBlock,
  });

  final ZcashMigrationRecord record;

  /// What the wallet holds in Orchard.
  final int orchardZatoshis;

  /// What the transfers move to Ironwood together.
  final int migratedZatoshis;

  /// The fees of every transaction of the migration.
  final int feeZatoshis;

  /// The tip of the last sync, which the schedule starts from.
  final int chainHeight;
  final int secondsPerBlock;

  /// What stays in Orchard.
  int get remainingZatoshis => orchardZatoshis - migratedZatoshis - feeZatoshis;

  /// About how long until [height].
  Duration until(int height) =>
      Duration(seconds: max(0, height - chainHeight) * secondsPerBlock);
}
