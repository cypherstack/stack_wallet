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
    cursor: zcash.ZcashLightwalletdSyncCursor.origin(height: 131),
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
}) {
  final state = _state(sendMinedAt: sendMinedAt, otherNote: otherNote);
  return ZcashWalletSnapshot(
    chainHeight: chainHeight,
    balance: state.balance(),
    history: state.history(),
    blockTimes: blockTimes,
    spendableNotes: ZcashWalletSnapshot.spendableNotesOf(state),
    unanchoredNotes: ZcashWalletSnapshot.unanchoredNotesOf(state, chainHeight),
  );
}

zcash.IronwoodPendingSendState _pending({
  String broadcastState = 'acknowledged',
  int expiryHeight = 200,
  String sourcePool = 'ironwood',
}) => zcash.IronwoodPendingSendState.fromJson({
  'pending_send_state_version': 2,
  'records': [
    {
      'pending_send_version': 3,
      'transaction': '00',
      'txid': _sendTxid,
      'selected_nullifiers': ['11' * 32],
      'source_pool': sourcePool,
      'recipient': 'uregtest1destination',
      'actual_destination_pool': 'ironwood',
      'amount_zatoshis': 1000000,
      'fee_zatoshis': 20000,
      'expiry_height': expiryHeight,
      'created_height': 130,
      'broadcast_state': broadcastState,
      'payment_outputs': [
        {
          'encoded_recipient': 'uregtest1destination',
          'receiver_address': 'uregtest1destination',
          'actual_destination_pool': 'ironwood',
          'amount_zatoshis': 1000000,
        },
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

void main() {
  group('a send that is not mined', () {
    test('is listed once it was submitted', () {
      for (final state in ['submitting', 'acknowledged', 'indeterminate']) {
        final transactions = _mapper.transactions(
          _history(),
          pendingSends: _pending(broadcastState: state),
          timestamps: {_sendTxid: 1700000500},
          chainHeight: 131,
        );

        expect(transactions.map((tx) => tx.txid), [_receiveTxid, _sendTxid]);
        final send = transactions.last;
        expect(send.height, isNull, reason: state);
        expect(send.blockHash, isNull);
        expect(send.getConfirmations(131), 0);
        expect(send.type, TransactionType.outgoing);
        expect(send.timestamp, 1700000500);
        expect(_sent(send), BigInt.from(1000000));
        expect(send.getFee(fractionDigits: 8).raw, BigInt.from(20000));
      }
    });

    test('is not listed while it is only prepared', () {
      final transactions = _mapper.transactions(
        _history(),
        pendingSends: _pending(broadcastState: 'prepared'),
        chainHeight: 131,
      );

      expect(transactions.map((tx) => tx.txid), [_receiveTxid]);
    });

    test('is not listed once it can no longer be mined', () {
      final pending = _pending(expiryHeight: 140);

      expect(
        _mapper
            .transactions(_history(), pendingSends: pending, chainHeight: 139)
            .map((tx) => tx.txid),
        [_receiveTxid, _sendTxid],
      );
      expect(
        _mapper
            .transactions(_history(), pendingSends: pending, chainHeight: 140)
            .map((tx) => tx.txid),
        [_receiveTxid],
      );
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

    // It keeps the time it was first listed with.
    final first = zcashHistoryTimestamps(
      snapshot: _snapshot(),
      pendingSends: null,
      stored: const {},
      now: 1700000000,
      unminedMoves: [move],
    );
    expect(first[_sendTxid], 1700000000);
    final later = zcashHistoryTimestamps(
      snapshot: _snapshot(),
      pendingSends: null,
      stored: {_sendTxid: unmined},
      now: 1700000900,
      unminedMoves: [move],
    );
    expect(later[_sendTxid], 1700000000);
  });

  test('a send without the wallet\'s record includes its fee in the '
      'amount', () {
    final send = _mapper.transactions(_history(sendMinedAt: 131)).first;

    expect(send.getFee(fractionDigits: 8).raw, BigInt.zero);
    expect(_sent(send), BigInt.from(1020000));
  });

  group('timestamps', () {
    test('come from the block times the scan kept', () {
      final snapshot = _snapshot(
        sendMinedAt: 131,
        blockTimes: {120: 1700000120, 131: 1700000131},
      );
      final timestamps = zcashHistoryTimestamps(
        snapshot: snapshot,
        pendingSends: null,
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
        pendingSends: null,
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
  });

  group('balance', () {
    test('is the scanned balance without a send in flight', () {
      final snapshot = _snapshot();

      for (final pending in [
        null,
        zcash.IronwoodPendingSendState(),
        // Reserved for a send the user has not confirmed.
        _pending(broadcastState: 'prepared'),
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

    test('counts a send that is not mined as spent', () {
      final snapshot = _snapshot(otherNote: true);

      for (final state in ['submitting', 'acknowledged', 'indeterminate']) {
        final balance = _mapper.balance(
          snapshot,
          pendingSends: _pending(broadcastState: state),
        );

        // The payment and the fee have left. The change is not spendable
        // until a block holds it. The note the send did not use still is.
        expect(balance.total.raw, BigInt.from(13980000), reason: state);
        expect(balance.spendable.raw, BigInt.from(5000000));
        expect(balance.pendingSpendable.raw, BigInt.from(8980000));
        expect(balance.blockedTotal.raw, BigInt.zero);
      }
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

  test('a send mined a hundred blocks below the tip drops its transaction '
      'and keeps its row', () {
    String row(zcash.IronwoodPendingSendState pending, int chainHeight) =>
        _mapper
            .transactions(
              _history(sendMinedAt: 131),
              pendingSends: pending,
              timestamps: {_sendTxid: 1700000500},
              chainHeight: chainHeight,
            )
            .singleWhere((transaction) => transaction.txid == _sendTxid)
            .toString();

    final pending = _pending();
    final before = row(pending, 231);

    // In no block yet, however far the chain is.
    expect(
      ZcashWallet.dropSettledSends(pending, _snapshot(chainHeight: 9999)),
      isFalse,
    );
    // A node can still reorganise 99 blocks.
    expect(
      ZcashWallet.dropSettledSends(
        pending,
        _snapshot(sendMinedAt: 131, chainHeight: 230),
      ),
      isFalse,
    );
    expect(pending.records.single.transactionHex, '00');

    final settled = _snapshot(sendMinedAt: 131, chainHeight: 231);
    expect(ZcashWallet.dropSettledSends(pending, settled), isTrue);
    expect(ZcashWallet.dropSettledSends(pending, settled), isFalse);
    final record = zcash.IronwoodPendingSendState.fromJson(pending.toJson())
        .records
        .single;
    expect(record.transactionHex, isEmpty);
    expect(record.settledHeight, 131);
    // The row has the fee and the recipient it had.
    expect(row(pending, 231), before);
    // A later reconciliation keeps the record.
    ZcashWallet.reconcileLeftoverSends(pending, settled);
    expect(pending.records, hasLength(1));
  });

  test('the records of sends that were never mined and cannot be any more '
      'are dropped, and those of mined sends are kept', () {
    List<String> left(
      zcash.IronwoodPendingSendState pending, {
      int? sendMinedAt,
    }) {
      ZcashWallet.reconcileLeftoverSends(
        pending,
        _snapshot(sendMinedAt: sendMinedAt),
      );
      return [for (final record in pending.records) record.broadcastState.name];
    }

    // The chain is at height 131.
    for (final state in ['acknowledged', 'indeterminate']) {
      // Expired and in no block: nothing reads it.
      expect(left(_pending(broadcastState: state, expiryHeight: 131)), isEmpty);
      // It may still be mined.
      expect(left(_pending(broadcastState: state)), [state]);
      // Mined: its history row takes the fee and recipients from it.
      expect(
        left(
          _pending(broadcastState: state, expiryHeight: 131),
          sendMinedAt: 131,
        ),
        [state],
      );
    }
    // Never left the wallet.
    expect(left(_pending(broadcastState: 'prepared')), isEmpty);
    // The wallet closed before the node answered: it may have it.
    expect(left(_pending(broadcastState: 'submitting')), ['indeterminate']);
  });
}
