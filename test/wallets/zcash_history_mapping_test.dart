import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/models/balance.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/transaction.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/v2/transaction_v2.dart';
import 'package:stackwallet/wallets/wallet/impl/zcash_wallet.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_wallet_state_controller.dart';
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

const _mapper = ZcashStackStateMapper(walletId: 'wallet-1');

final _receiveTxid = '22' * 32;
final _sendTxid = 'aa' * 32;
final _blockHash = 'bb' * 32;

final _sourceNullifier = '11' * 32;
final _changeNullifier = '33' * 32;
final _otherNullifier = '44' * 32;

/// A wallet that received ten million zatoshis at height 120 and, when
/// [sendMinedAt] is set, spent that note there for a payment of one million
/// and a fee of twenty thousand. With [otherNote], it also holds a second
/// note of five million.
///
/// The notes are what a sync stores: a position in the note commitment tree
/// and no witness, which a send fetches for the notes it spends.
zcash.ZcashWalletSyncState _state({int? sendMinedAt, bool otherNote = false}) {
  final sourceNullifier = _sourceNullifier;
  final state = zcash.ZcashWalletSyncState.atBirthday(
    nextHeight: 131,
    network: zcash.ZcashAddressNetwork.regtest,
    accountFingerprint: 'account-a',
  );
  final scan = zcash.ZcashScanResult(
    scannedBlocks: 2,
    discoveredNotes: (sendMinedAt == null ? 1 : 2) + (otherNote ? 1 : 0),
    totalValue: otherNote ? 15000000 : 10000000,
    scannedHeightRange: const zcash.CompactBlockScanRange(start: 120, end: 131),
    notes: [
      zcash.ZcashScannedNote(
        height: 120,
        tx: _receiveTxid,
        output: 0,
        value: 10000000,
        pool: 'ironwood',
        nullifier: sourceNullifier,
        commitmentPosition: 0,
        blockHash: _blockHash,
      ),
      if (otherNote)
        zcash.ZcashScannedNote(
          height: 120,
          tx: _receiveTxid,
          output: 1,
          value: 5000000,
          pool: 'ironwood',
          nullifier: _otherNullifier,
          commitmentPosition: 1,
          blockHash: _blockHash,
        ),
      if (sendMinedAt != null)
        zcash.ZcashScannedNote(
          height: sendMinedAt,
          tx: _sendTxid,
          output: 0,
          value: 8980000,
          pool: 'ironwood',
          nullifier: _changeNullifier,
          commitmentPosition: 2,
          blockHash: _blockHash,
        ),
    ],
    spends: [
      if (sendMinedAt != null)
        zcash.ZcashObservedSpend(
          height: sendMinedAt,
          tx: _sendTxid,
          pool: 'ironwood',
          nullifier: sourceNullifier,
          index: 0,
        ),
    ],
  );
  state.ironwood.apply(scan, accountFingerprint: 'account-a');
  return state;
}

zcash.ZcashTransactionHistory _history({int? sendMinedAt}) =>
    _state(sendMinedAt: sendMinedAt).history();

/// What a sync of [_state] reports at height 131.
ZcashWalletSnapshot _snapshot({
  int? sendMinedAt,
  bool otherNote = false,
  Map<int, int> blockTimes = const {},
  int chainHeight = 131,
  int? spendableIronwood,
}) {
  final state = _state(sendMinedAt: sendMinedAt, otherNote: otherNote);
  return ZcashWalletSnapshot(
    chainHeight: chainHeight,
    spendableIronwood: spendableIronwood,
    balance: state.balance(),
    history: state.history(),
    blockTimes: blockTimes,
    spendableNotes: ZcashWalletSnapshot.spendableNotesOf(state),
    unanchoredNotes: ZcashWalletSnapshot.unanchoredNotesOf(state, chainHeight),
  );
}

/// A send of [_state]. With [alsoToOwn], it also pays that many zatoshis to
/// 'uregtest1own', out of the change.
List<zcash.ZcashWalletSend> _pending({
  bool accepted = true,
  int expiryHeight = 200,
  String sourcePool = 'ironwood',
  int alsoToOwn = 0,
  String ownPool = 'ironwood',
  String? address = 'uregtest1destination',
}) => zcash.ZcashWalletSend.listFromJson({
  'sends': [
    {
      'txid': _sendTxid,
      'accepted': accepted,
      'source': sourcePool,
      'nullifiers': ['11' * 32],
      'fee': 20000,
      'expiry': expiryHeight,
      'created': 130,
      'payments': [
        {'address': address, 'pool': 'ironwood', 'amount': 1000000},
        if (alsoToOwn > 0)
          {'address': 'uregtest1own', 'pool': ownPool, 'amount': alsoToOwn},
      ],
    },
  ],
});

TransactionV2 _row(
  String txid, {
  required int? height,
  required int timestamp,
  String? blockHash,
}) => TransactionV2(
  walletId: 'wallet-1',
  blockHash: blockHash,
  hash: txid,
  txid: txid,
  timestamp: timestamp,
  height: height,
  inputs: const [],
  outputs: const [],
  version: -1,
  type: TransactionType.incoming,
  subType: TransactionSubType.none,
  otherData: null,
);

BigInt _sent(TransactionV2 tx) =>
    tx.getAmountSentFromThisWallet(fractionDigits: 8, subtractFee: true).raw;

class _RestoredHistory implements zcash.ZcashTransactionHistory {
  const _RestoredHistory(this.entries);

  @override
  final List<zcash.ZcashHistoryEntry> entries;
}

void main() {
  group('a send that is not mined', () {
    test('is listed once it was submitted', () {
      for (final accepted in [false, true]) {
        final transactions = _mapper.transactions(
          _history(),
          pendingSends: _pending(accepted: accepted),
          timestamps: {_sendTxid: 1700000500},
          chainHeight: 131,
        );

        expect(transactions.map((tx) => tx.txid), [_receiveTxid, _sendTxid]);
        final send = transactions.last;
        expect(send.height, isNull, reason: '$accepted');
        expect(send.blockHash, isNull);
        expect(send.getConfirmations(131), 0);
        expect(send.type, TransactionType.outgoing);
        expect(send.timestamp, 1700000500);
        expect(_sent(send), BigInt.from(1000000));
        expect(send.getFee(fractionDigits: 8).raw, BigInt.from(20000));
      }
    });

    test('is listed as expired once it can no longer be mined', () {
      TransactionV2? send(int chainHeight, {int? sendMinedAt}) => _mapper
          .transactions(
            _history(sendMinedAt: sendMinedAt),
            pendingSends: _pending(expiryHeight: 140),
            chainHeight: chainHeight,
          )
          .where((tx) => tx.txid == _sendTxid)
          .singleOrNull;
      String status(TransactionV2 tx) => tx.statusLabel(
        currentChainHeight: 140,
        minConfirms: 3,
        minCoinbaseConfirms: 100,
      );

      expect(send(139)!.isExpired, isFalse);
      expect(status(send(139)!), startsWith('Sending'));
      final expired = send(140)!;
      expect(expired.isExpired, isTrue);
      expect(status(expired), 'Expired');
      expect(expired.height, isNull);
      expect(expired.type, TransactionType.outgoing);
      expect(_sent(expired), BigInt.from(1000000));
      expect(expired.getFee(fractionDigits: 8).raw, BigInt.from(20000));
      // One that a block holds is mined.
      expect(send(140, sendMinedAt: 131)!.isExpired, isFalse);
    });

    test('is listed once, as mined, when a block contains it', () {
      final transactions = _mapper.transactions(
        _history(sendMinedAt: 131),
        pendingSends: _pending(),
        chainHeight: 131,
      );

      expect(transactions.map((tx) => tx.txid), [_sendTxid, _receiveTxid]);
      final send = transactions.first;
      expect(send.height, 131);
      expect(send.type, TransactionType.outgoing);
      // The scan does not carry a shielded fee: the wallet's record does.
      expect(send.getFee(fractionDigits: 8).raw, BigInt.from(20000));
      expect(ZcashStackStateMapper.isFeeUnknown(send), isFalse);
      expect(_sent(send), BigInt.from(1000000));
    });
  });

  test('a send that pays only the wallet\'s own address is a transfer to '
      'self of the amount it paid', () {
    BigInt received(TransactionV2 tx) =>
        tx.getAmountReceivedInThisWallet(fractionDigits: 8).raw;

    final unmined = _mapper
        .transactions(
          _history(),
          pendingSends: _pending(),
          chainHeight: 131,
          ownAddresses: {'uregtest1destination'},
        )
        .last;
    expect(unmined.txid, _sendTxid);
    expect(unmined.type, TransactionType.sentToSelf);
    expect(received(unmined), BigInt.from(1000000));
    expect(unmined.getFee(fractionDigits: 8).raw, BigInt.from(20000));

    // Mined, the wallet also receives the change: the amount stays the
    // payment.
    final mined = _mapper
        .transactions(
          _history(sendMinedAt: 131),
          pendingSends: _pending(),
          chainHeight: 131,
          ownAddresses: {'uregtest1destination'},
        )
        .first;
    expect(mined.txid, _sendTxid);
    expect(mined.type, TransactionType.sentToSelf);
    expect(received(mined), BigInt.from(1000000));
    expect(mined.getFee(fractionDigits: 8).raw, BigInt.from(20000));

    // To another address it is a send.
    final other = _mapper
        .transactions(
          _history(sendMinedAt: 131),
          pendingSends: _pending(),
          chainHeight: 131,
          ownAddresses: {'uregtest1other'},
        )
        .first;
    expect(other.type, TransactionType.outgoing);
    expect(_sent(other), BigInt.from(1000000));

    // A move of transparent coins has no pending record, and the mapper has
    // its fee from the wallet's record of it. This entry stands in for one:
    // it spends 10000000 and receives 8980000, so with a fee of the
    // difference all that was spent came back. The regtest suite maps a
    // real move.
    final move = _mapper
        .transactions(
          _history(sendMinedAt: 131),
          moveFees: {_sendTxid: 1020000},
        )
        .first;
    expect(move.type, TransactionType.sentToSelf);
    expect(received(move), BigInt.from(8980000));
    expect(move.getFee(fractionDigits: 8).raw, BigInt.from(1020000));

    // A transfer from Orchard also returns change to Orchard. Its row shows
    // what the record says was moved, mined as before it was mined.
    final transfer = _mapper
        .transactions(
          _history(sendMinedAt: 131),
          moveFees: {_sendTxid: 1020000},
          moveAmounts: {_sendTxid: 5000000},
        )
        .first;
    expect(transfer.type, TransactionType.sentToSelf);
    expect(received(transfer), BigInt.from(5000000));
    expect(transfer.getFee(fractionDigits: 8).raw, BigInt.from(1020000));
  });

  test('a transfer from Orchard that the wallet has no record of, as after a '
      'restore, shows what it moved and its fee', () {
    // An Orchard note of ten million, then a transfer that spends it and
    // pays five million to Ironwood and the change, less 15000, to Orchard.
    final transferTxid = 'cc' * 32;
    final state = zcash.ZcashWalletSyncState.atBirthday(
      nextHeight: 131,
      network: zcash.ZcashAddressNetwork.regtest,
      accountFingerprint: 'account-a',
    );
    zcash.ZcashScannedNote note(
      String tx,
      int height,
      String pool,
      int value,
      String nullifier,
    ) => zcash.ZcashScannedNote(
      height: height,
      tx: tx,
      output: 0,
      value: value,
      pool: pool,
      nullifier: nullifier,
      commitmentPosition: 0,
      blockHash: _blockHash,
    );
    zcash.ZcashScanResult scan(
      List<zcash.ZcashScannedNote> notes, [
      List<zcash.ZcashObservedSpend> spends = const [],
    ]) => zcash.ZcashScanResult(
      scannedBlocks: 12,
      discoveredNotes: notes.length,
      totalValue: notes.fold(0, (sum, note) => sum + note.value),
      scannedHeightRange: const zcash.CompactBlockScanRange(
        start: 120,
        end: 131,
      ),
      notes: notes,
      spends: spends,
    );
    state.orchard.apply(
      scan(
        [
          note(_receiveTxid, 120, 'orchard', 10000000, _sourceNullifier),
          note(transferTxid, 130, 'orchard', 4985000, _changeNullifier),
        ],
        [
          zcash.ZcashObservedSpend(
            height: 130,
            tx: transferTxid,
            pool: 'orchard',
            nullifier: _sourceNullifier,
            index: 0,
            blockHash: _blockHash,
          ),
        ],
      ),
      accountFingerprint: 'account-a',
    );
    state.ironwood.apply(
      scan([note(transferTxid, 130, 'ironwood', 5000000, _otherNullifier)]),
      accountFingerprint: 'account-a',
    );
    final ironwood = ZcashWalletSnapshot.ironwoodReceivedOf(state);
    expect(ironwood, {transferTxid: 5000000});

    TransactionV2 row(Map<String, int> ironwoodReceived) => _mapper
        .transactions(state.history(), ironwoodReceived: ironwoodReceived)
        .firstWhere(
          (tx) => tx.txid == zcash.reverseTxidByteOrder(transferTxid),
        );
    final transfer = row(ironwood);
    expect(transfer.type, TransactionType.sentToSelf);
    expect(
      transfer.getAmountReceivedInThisWallet(fractionDigits: 8).raw,
      BigInt.from(5000000),
    );
    expect(transfer.getFee(fractionDigits: 8).raw, BigInt.from(15000));

    // Without what it paid to Ironwood it is not known for one.
    expect(row(const {}).type, isNot(TransactionType.sentToSelf));
  });

  test(
    'mined classification and crossing amount survive spending the output',
    () {
      zcash.ZcashHistoryEntry row(int kind, int fee) => zcash.ZcashHistoryEntry(
        protocolTxid: _sendTxid,
        height: 125,
        receivedZatoshis: 10000000 - fee,
        spentZatoshis: 10000000,
        pools: {'orchard', 'ironwood'},
        unvaluedSpends: 0,
        zip318Kind: kind,
        poolCrossingValue: 5000000,
        ironwoodReceived: 5000000,
      );
      final transfer = row(3, 1000);
      expect(
        ZcashStackStateMapper.isUnrecordedOrchardTransfer(transfer, null),
        isTrue,
      );
      final mapped = _mapper.transactions(_RestoredHistory([transfer])).single;
      expect(mapped.type, TransactionType.sentToSelf);
      expect(
        mapped.getAmountReceivedInThisWallet(fractionDigits: 8).raw,
        BigInt.from(5000000),
      );
      expect(
        ZcashStackStateMapper.isUnrecordedOrchardTransfer(
          row(1, 15000),
          5000000,
        ),
        isFalse,
      );
      // Unclassified compact history still gets the conservative memo policy.
      expect(
        ZcashStackStateMapper.isUnrecordedOrchardTransfer(row(0, 15000), null),
        isTrue,
      );
      expect(
        ZcashStackStateMapper.isUnrecordedOrchardTransfer(row(0, 1000), null),
        isFalse,
      );
    },
  );

  test('restored Orchard steps use the mined fee or a recorded fee', () {
    for (final (network, height, transfer, preparation, known) in [
      ('main', 3589999, 3000, 16000, false),
      ('main', 3590000, 3000, 16000, true),
      ('main', 3590001, 15000, 80000, true),
      ('main', 3590001, 3001, 16001, false),
      ('test', 4465025, 3000, 16000, false),
      ('test', 4465026, 3000, 16000, true),
      ('regtest', 4465026, 3000, 16000, false),
    ]) {
      for (final crossing in [true, false]) {
        final fee = crossing ? transfer : preparation;
        final entry = zcash.ZcashHistoryEntry(
          protocolTxid: _sendTxid,
          height: height,
          receivedZatoshis: 10000000 - fee,
          spentZatoshis: 10000000,
          pools: {'orchard', if (crossing) 'ironwood'},
          unvaluedSpends: 0,
        );
        final received = crossing ? 5000000 : null;
        TransactionV2 row({Map<String, int> recorded = const {}}) => _mapper
            .transactions(
              _RestoredHistory([entry]),
              network: network,
              nu63ActivationHeight: 100,
              ironwoodReceived: {if (received != null) _sendTxid: received},
              moveFees: recorded,
            )
            .single;
        final tx = row();
        expect(ZcashStackStateMapper.isFeeUnknown(tx), !known);
        expect(tx.getFee(fractionDigits: 8).raw, BigInt.from(known ? fee : 0));
        expect(
          tx.type,
          known ? TransactionType.sentToSelf : TransactionType.outgoing,
        );
        // The memo lookup must recognize the same steps after a restore.
        expect(
          crossing
              ? ZcashStackStateMapper.isUnrecordedOrchardTransfer(
                  entry,
                  received,
                  network: network,
                )
              : ZcashStackStateMapper.isUnrecordedOrchardPreparation(
                  entry,
                  100,
                  network: network,
                ),
          known,
        );
        final recorded = row(recorded: {_sendTxid: 2000});
        expect(recorded.getFee(fractionDigits: 8).raw, BigInt.from(2000));
      }
    }
  });

  test('a note preparation that the wallet has no record of, as after a '
      'restore, is a transfer to self with its fee, from NU6.3', () {
    // An Orchard note of ten million, then a preparation that spends it and
    // pays two notes of the wallet, less the fee of its 16 actions.
    final preparationTxid = 'dd' * 32;
    final state = zcash.ZcashWalletSyncState.atBirthday(
      nextHeight: 131,
      network: zcash.ZcashAddressNetwork.regtest,
      accountFingerprint: 'account-a',
    );
    zcash.ZcashScannedNote note(
      String tx,
      int height,
      int output,
      int value,
      String nullifier,
    ) => zcash.ZcashScannedNote(
      height: height,
      tx: tx,
      output: output,
      value: value,
      pool: 'orchard',
      nullifier: nullifier,
      commitmentPosition: output,
      blockHash: _blockHash,
    );
    const half = (10000000 - zcash.zip318PreparationFeeZatoshis) ~/ 2;
    state.orchard.apply(
      zcash.ZcashScanResult(
        scannedBlocks: 12,
        discoveredNotes: 3,
        totalValue: 10000000 + 2 * half,
        scannedHeightRange: const zcash.CompactBlockScanRange(
          start: 120,
          end: 131,
        ),
        notes: [
          note(_receiveTxid, 120, 0, 10000000, _sourceNullifier),
          note(preparationTxid, 130, 0, half, _changeNullifier),
          note(preparationTxid, 130, 1, half, _otherNullifier),
        ],
        spends: [
          zcash.ZcashObservedSpend(
            height: 130,
            tx: preparationTxid,
            pool: 'orchard',
            nullifier: _sourceNullifier,
            index: 0,
            blockHash: _blockHash,
          ),
        ],
      ),
      accountFingerprint: 'account-a',
    );

    TransactionV2 row(int? nu63ActivationHeight) => _mapper
        .transactions(
          state.history(),
          nu63ActivationHeight: nu63ActivationHeight,
        )
        .firstWhere(
          (tx) => tx.txid == zcash.reverseTxidByteOrder(preparationTxid),
        );
    final preparation = row(125);
    expect(preparation.type, TransactionType.sentToSelf);
    expect(
      preparation.getAmountReceivedInThisWallet(fractionDigits: 8).raw,
      BigInt.from(2 * half),
    );
    expect(
      preparation.getFee(fractionDigits: 8).raw,
      BigInt.from(zcash.zip318PreparationFeeZatoshis),
    );

    // Before NU6.3 an Orchard bundle could pay others, and without the
    // height it is not known: either is listed as a send.
    expect(row(131).type, TransactionType.outgoing);
    expect(row(null).type, TransactionType.outgoing);
  });

  test('what a send pays the wallet as well as others is received, and not '
      'sent', () {
    BigInt received(TransactionV2 tx) =>
        tx.getAmountReceivedInThisWallet(fractionDigits: 8).raw;
    BigInt paidOut(TransactionV2 tx) => tx.outputs
        .where((output) => !output.walletOwns)
        .fold(BigInt.zero, (total, output) => total + output.value);

    final unmined = _mapper
        .transactions(
          _history(),
          pendingSends: _pending(alsoToOwn: 300000),
          chainHeight: 131,
          ownAddresses: {'uregtest1own'},
        )
        .last;
    expect(unmined.txid, _sendTxid);
    expect(unmined.type, TransactionType.outgoing);
    expect(_sent(unmined), BigInt.from(1000000));
    expect(received(unmined), BigInt.from(300000));
    expect(paidOut(unmined), BigInt.from(1000000));

    // Mined, the wallet receives the change with it: what it sent stays the
    // same, and so does what it paid out.
    final mined = _mapper
        .transactions(
          _history(sendMinedAt: 131),
          pendingSends: _pending(alsoToOwn: 300000),
          chainHeight: 131,
          ownAddresses: {'uregtest1own'},
        )
        .first;
    expect(mined.txid, _sendTxid);
    expect(mined.type, TransactionType.outgoing);
    expect(_sent(mined), BigInt.from(1000000));
    expect(paidOut(mined), BigInt.from(1000000));
  });

  test('a recorded move is listed as not confirmed until a block holds '
      'it', () {
    final ZcashUnminedMove move = (
      txid: _sendTxid,
      movedZatoshis: 8980000,
      feeZatoshis: 1020000,
      pool: 'transparent',
    );
    final unmined = _mapper
        .transactions(
          _history(),
          unminedMoves: [move],
          timestamps: {_sendTxid: 1700000000},
        )
        .singleWhere((tx) => tx.txid == _sendTxid);
    expect(unmined.height, isNull);
    expect(unmined.timestamp, 1700000000);
    expect(unmined.type, TransactionType.sentToSelf);
    expect(
      unmined.getAmountReceivedInThisWallet(fractionDigits: 8).raw,
      BigInt.from(8980000),
    );
    expect(unmined.getFee(fractionDigits: 8).raw, BigInt.from(1020000));
    expect(jsonDecode(unmined.otherData!)[ZcashStackStateMapper.poolsKey], [
      'transparent',
    ]);

    // Once a block holds it, the row is the one of the history.
    final mined = _mapper
        .transactions(
          _history(sendMinedAt: 131),
          moveFees: {_sendTxid: 1020000},
          unminedMoves: [move],
        )
        .where((tx) => tx.txid == _sendTxid);
    expect(mined.single.height, 131);

    // Until then its fee leaves the total, and what it moves is pending,
    // as for a move from Sapling.
    final snapshot = _snapshot();
    final before = _mapper.balance(snapshot);
    final moving = _mapper.balance(snapshot, unminedMoves: [move]);
    expect(moving.total.raw, before.total.raw - BigInt.from(1020000));
    expect(moving.spendable.raw, before.spendable.raw);
    expect(
      moving.pendingSpendable.raw,
      before.pendingSpendable.raw + BigInt.from(8980000),
    );
    // Once a block holds it, the scanned state counts what it moved. The
    // wallet still lists it while the state counts the coins it spent, read
    // before that block: they leave the total.
    final minedSnapshot = _snapshot(sendMinedAt: 131);
    final coinsHeld = _mapper.balance(minedSnapshot, unminedMoves: [move]);
    final coinsRead = _mapper.balance(minedSnapshot);
    expect(
      coinsHeld.total.raw,
      coinsRead.total.raw - BigInt.from(8980000 + 1020000),
    );
    expect(coinsHeld.spendable.raw, coinsRead.spendable.raw);
    expect(coinsHeld.pendingSpendable.raw, coinsRead.pendingSpendable.raw);

    // It keeps the time it was first listed with.
    final first = zcashHistoryTimestamps(
      snapshot: _snapshot(),
      pendingSends: const [],
      stored: const {},
      now: 1700000000,
      unminedMoves: [move],
    );
    expect(first[_sendTxid], 1700000000);
    final later = zcashHistoryTimestamps(
      snapshot: _snapshot(),
      pendingSends: const [],
      stored: {_sendTxid: unmined},
      now: 1700000900,
      unminedMoves: [move],
    );
    expect(later[_sendTxid], 1700000000);
  });

  test('a mined move whose coins were read before its block is a transfer '
      'to self', () {
    // The history has only what the move brought to Ironwood.
    TransactionV2 row({Map<String, int> moveFees = const {}}) => _mapper
        .transactions(_history(), moveFees: moveFees)
        .singleWhere((tx) => tx.txid == _receiveTxid);
    final move = row(moveFees: {_receiveTxid: 15000});
    expect(move.type, TransactionType.sentToSelf);
    expect(move.getFee(fractionDigits: 8).raw, BigInt.from(15000));
    expect(
      move.getAmountReceivedInThisWallet(fractionDigits: 8).raw,
      BigInt.from(10000000),
    );
    // Without the wallet's record of the move, it is a payment received.
    expect(row().type, TransactionType.incoming);
  });

  test('a send without the wallet\'s record includes its fee in the '
      'amount, and has no fee of its own to show', () {
    final transactions = _mapper.transactions(_history(sendMinedAt: 131));
    final send = transactions.first;

    // Stored as 0, so that reading it does not fail, and marked unknown.
    expect(send.getFee(fractionDigits: 8).raw, BigInt.zero);
    expect(ZcashStackStateMapper.isFeeUnknown(send), isTrue);
    expect(_sent(send), BigInt.from(1020000));
    // Nor is the fee of a received transaction known.
    expect(ZcashStackStateMapper.isFeeUnknown(transactions.last), isTrue);
  });

  group('timestamps', () {
    test('come from the block times the scan kept', () {
      final snapshot = _snapshot(
        sendMinedAt: 131,
        blockTimes: {120: 1700000120, 131: 1700000131},
      );
      final timestamps = zcashHistoryTimestamps(
        snapshot: snapshot,
        pendingSends: const [],
        stored: const {},
        now: 5,
      );

      expect(timestamps, {_receiveTxid: 1700000120, _sendTxid: 1700000131});
      final transactions = _mapper.transactions(
        snapshot.history,
        timestamps: timestamps,
      );
      expect(transactions.map((tx) => tx.timestamp), [1700000131, 1700000120]);
    });

    test('are left unknown for a block whose time was not kept', () {
      final snapshot = _snapshot();
      final timestamps = zcashHistoryTimestamps(
        snapshot: snapshot,
        pendingSends: const [],
        stored: const {},
        now: 5,
      );

      expect(timestamps, isEmpty);
      expect(
        _mapper.transactions(snapshot.history).single.timestamp,
        ZcashStackStateMapper.unknownTimestampSentinel,
      );
    });

    test('date a send that is not mined when it was first listed', () {
      Map<String, int> timestamps(Map<String, TransactionV2> stored) =>
          zcashHistoryTimestamps(
            snapshot: _snapshot(blockTimes: {120: 111}),
            pendingSends: _pending(),
            stored: stored,
            now: 1700000900,
          );

      expect(timestamps(const {}), {_receiveTxid: 111, _sendTxid: 1700000900});
      expect(
        timestamps({
          _sendTxid: _row(_sendTxid, height: null, timestamp: 1700000500),
        })[_sendTxid],
        1700000500,
      );
    });

    test('keep the time of a send that expired', () {
      final timestamps = zcashHistoryTimestamps(
        snapshot: _snapshot(chainHeight: 140),
        pendingSends: _pending(expiryHeight: 140),
        stored: {
          _sendTxid: _row(_sendTxid, height: null, timestamp: 1700000500),
        },
        now: 1700000900,
      );

      expect(timestamps[_sendTxid], 1700000500);
    });
  });

  group('balance', () {
    test('is the scanned balance without a send in flight', () {
      final snapshot = _snapshot();

      for (final pending in [
        const <zcash.ZcashWalletSend>[],
        // Can no longer be mined: its notes are the wallet's again.
        _pending(expiryHeight: 131),
      ]) {
        final balance = _mapper.balance(snapshot, pendingSends: pending);
        expect(balance.total.raw, BigInt.from(10000000));
        expect(balance.spendable.raw, BigInt.from(10000000));
        expect(balance.pendingSpendable.raw, BigInt.zero);
        expect(balance.blockedTotal.raw, BigInt.zero);
      }
    });

    test('respects wallet locks and never deducts a submitted input twice', () {
      final locked = _mapper.balance(_snapshot(spendableIronwood: 0));
      expect(locked.spendable.raw, BigInt.zero);
      expect(locked.blockedTotal.raw, BigInt.from(10000000));
      final awaiting = _mapper.balance(
        _snapshot(otherNote: true, spendableIronwood: 5000000),
        pendingSends: _pending(),
      );
      expect(awaiting.spendable.raw, BigInt.from(5000000));
      expect(awaiting.pendingSpendable.raw, BigInt.from(8980000));
      expect(awaiting.blockedTotal.raw, BigInt.zero);
    });

    test('counts a send that is not mined as spent', () {
      final snapshot = _snapshot(otherNote: true);

      for (final accepted in [false, true]) {
        final balance = _mapper.balance(
          snapshot,
          pendingSends: _pending(accepted: accepted),
        );

        // The payment and the fee have left. The change is not spendable
        // until a block holds it. The note the send did not use still is.
        expect(balance.total.raw, BigInt.from(13980000), reason: '$accepted');
        expect(balance.spendable.raw, BigInt.from(5000000));
        expect(balance.pendingSpendable.raw, BigInt.from(8980000));
        expect(balance.blockedTotal.raw, BigInt.zero);
      }
    });

    test('keeps what a send pays the wallet in the total, pending only when '
        'it pays Ironwood', () {
      final snapshot = _snapshot(otherNote: true);
      Balance paying(String pool) => _mapper.balance(
        snapshot,
        pendingSends: _pending(alsoToOwn: 300000, ownPool: pool),
        ownAddresses: {'uregtest1own'},
      );

      // Of the note of 10000000, 1000000 is paid to another and 20000 is
      // the fee: the rest is the wallet's, the change of 8680000 and the
      // 300000 paid to it.
      final ironwood = paying('ironwood');
      expect(ironwood.total.raw, BigInt.from(13980000));
      expect(ironwood.spendable.raw, BigInt.from(5000000));
      expect(ironwood.pendingSpendable.raw, BigInt.from(8980000));

      // Paid to its Sapling address, it is moved to Ironwood as other
      // Sapling funds are: in the total, and never spendable as it is.
      final sapling = paying('sapling');
      expect(sapling.total.raw, BigInt.from(13980000));
      expect(sapling.spendable.raw, BigInt.from(5000000));
      expect(sapling.pendingSpendable.raw, BigInt.from(8680000));
    });

    test('is the scanned balance again once the send is mined', () {
      final snapshot = _snapshot(sendMinedAt: 131);

      final balance = _mapper.balance(snapshot, pendingSends: _pending());

      // The change is in the tip block: above the anchor of a send, so not
      // spendable yet.
      expect(balance.total.raw, BigInt.from(8980000));
      expect(balance.spendable.raw, BigInt.zero);
      expect(balance.pendingSpendable.raw, BigInt.from(8980000));
      expect(balance.blockedTotal.raw, BigInt.zero);
    });

    test('a note is pending until it is below the anchor of a send', () {
      final state = _state(sendMinedAt: 131);
      Balance at(int chainHeight) => _mapper.balance(
        ZcashWalletSnapshot(
          chainHeight: chainHeight,
          balance: state.balance(),
          history: state.history(),
          spendableNotes: ZcashWalletSnapshot.spendableNotesOf(state),
          unanchoredNotes: ZcashWalletSnapshot.unanchoredNotesOf(
            state,
            chainHeight,
          ),
        ),
      );

      // Received in block 131: a send prepared at height 133 anchors to
      // block 130, one prepared at 134 to block 131.
      expect(at(133).spendable.raw, BigInt.zero);
      expect(at(133).pendingSpendable.raw, BigInt.from(8980000));
      expect(at(134).spendable.raw, BigInt.from(8980000));
      expect(at(134).pendingSpendable.raw, BigInt.zero);
      expect(at(134).total.raw, BigInt.from(8980000));
    });

    test('a note above the anchor that an unmined send holds is counted '
        'once', () {
      final state = _state();
      // The chain was reorganised: the note the send spends is now in a
      // block above the anchor.
      final snapshot = ZcashWalletSnapshot(
        chainHeight: 121,
        balance: state.balance(),
        history: state.history(),
        spendableNotes: ZcashWalletSnapshot.spendableNotesOf(state),
        unanchoredNotes: ZcashWalletSnapshot.unanchoredNotesOf(state, 121),
      );

      final balance = _mapper.balance(snapshot, pendingSends: _pending());

      expect(balance.total.raw, BigInt.from(8980000));
      expect(balance.spendable.raw, BigInt.zero);
      expect(balance.pendingSpendable.raw, BigInt.from(8980000));
      expect(balance.blockedTotal.raw, BigInt.zero);
    });

    test('an unmined move from Sapling costs its fee, and what it moves is '
        'pending', () {
      // The wallet holds the Ironwood note of ten million and a Sapling
      // note of two million, which a move to its own address spends.
      final state = _state();
      state.sapling.apply(
        zcash.ZcashScanResult(
          scannedBlocks: 12,
          discoveredNotes: 1,
          totalValue: 2000000,
          scannedHeightRange: const zcash.CompactBlockScanRange(
            start: 120,
            end: 131,
          ),
          notes: [
            zcash.ZcashScannedNote(
              height: 120,
              tx: _receiveTxid,
              output: 0,
              value: 2000000,
              pool: 'sapling',
              nullifier: _sourceNullifier,
              commitmentPosition: 0,
              blockHash: _blockHash,
            ),
          ],
        ),
        accountFingerprint: 'account-a',
      );
      final snapshot = ZcashWalletSnapshot(
        chainHeight: 131,
        balance: state.balance(),
        history: state.history(),
        spendableNotes: ZcashWalletSnapshot.spendableNotesOf(state),
        unanchoredNotes: ZcashWalletSnapshot.unanchoredNotesOf(state, 131),
        saplingNotes: ZcashWalletSnapshot.saplingNotesOf(state),
      );
      expect(snapshot.saplingNotes, {_sourceNullifier: 2000000});

      final before = _mapper.balance(snapshot);
      expect(before.total.raw, BigInt.from(12000000));
      expect(before.spendable.raw, BigInt.from(10000000));
      expect(before.blockedTotal.raw, BigInt.from(2000000));

      // The record names the Sapling note, whose nullifier an Ironwood note
      // of the wallet happens to share: only the Sapling one is its source.
      final moving = _mapper.balance(
        snapshot,
        pendingSends: _pending(sourcePool: 'sapling'),
        ownAddresses: {'uregtest1destination'},
      );
      expect(moving.total.raw, BigInt.from(11980000));
      expect(moving.spendable.raw, BigInt.from(10000000));
      expect(moving.pendingSpendable.raw, BigInt.from(1980000));
      expect(moving.blockedTotal.raw, BigInt.zero);

      // The wallet's database names no address for its internal receiver.
      final internal = _mapper.balance(
        snapshot,
        pendingSends: _pending(sourcePool: 'sapling', address: null),
      );
      expect(internal.toJsonIgnoreCoin(), moving.toJsonIgnoreCoin());
      final row = _mapper
          .transactions(
            _history(),
            pendingSends: _pending(sourcePool: 'sapling', address: null),
            chainHeight: 131,
          )
          .last;
      expect(row.txid, _sendTxid);
      expect(row.type, TransactionType.sentToSelf);
    });

    test('keeps what an unmined send pays to the wallet itself', () {
      final snapshot = _snapshot();

      final own = _mapper.balance(
        snapshot,
        pendingSends: _pending(),
        ownAddresses: {'uregtest1destination'},
      );
      // Only the fee leaves. The payment and the change come back.
      expect(own.total.raw, BigInt.from(9980000));
      expect(own.spendable.raw, BigInt.zero);
      expect(own.pendingSpendable.raw, BigInt.from(9980000));
      expect(own.blockedTotal.raw, BigInt.zero);

      final other = _mapper.balance(
        snapshot,
        pendingSends: _pending(),
        ownAddresses: {'uregtest1another'},
      );
      expect(other.total.raw, BigInt.from(8980000));
      expect(other.pendingSpendable.raw, BigInt.from(8980000));
    });
  });

  test('the share of a scan that is done counts from the birthday', () {
    double? fraction(int scannedThrough, {int birthday = 1001}) =>
        ZcashWallet.scanFraction(
          birthday: birthday,
          scannedThrough: scannedThrough,
          chainHeight: 2000,
        );

    expect(fraction(1000), 0);
    expect(fraction(1250), 0.25);
    expect(fraction(1999), closeTo(0.999, 1e-9));
    // The refresh reports the tip itself.
    expect(fraction(2000), isNull);
    // A state scanned from below a birthday that was raised since.
    expect(fraction(900), 0);
    // A birthday above the tip: nothing to scan.
    expect(fraction(1999, birthday: 2001), isNull);
  });
}
