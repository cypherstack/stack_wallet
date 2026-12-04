import 'package:fixnum/fixnum.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_account_session.dart';
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

zcash.ZcashTransactionSummary _summary(
  String txid, {
  List<Map<String, Object?>> inputs = const [],
  List<Map<String, Object?>> outputs = const [],
}) => zcash.ZcashTransactionSummary.fromJson({
  'network': 'mainnet',
  'txid': txid,
  'version': 'v5',
  'header': 2147483653,
  'version_group_id': 654776626,
  'consensus_branch_id': 'nu5',
  'consensus_branch_id_hex': 'c2d6d0b4',
  'lock_time': 0,
  'expiry_height': 0,
  'transparent': {
    'present': inputs.isNotEmpty || outputs.isNotEmpty,
    'vin': inputs.length,
    'vout': outputs.length,
    'inputs': inputs,
    'outputs': outputs,
  },
  'sapling': {'present': false, 'spends': 0, 'outputs': 0},
  'orchard': {'present': false, 'actions': 0},
  'ironwood': {'present': false, 'actions': 0},
  'sprout': {'present': false, 'joinsplits': 0},
});

List<int> _bytes(String hex) => [
  for (var i = 0; i < hex.length; i += 2)
    int.parse(hex.substring(i, i + 2), radix: 16),
];

zcash.CompactBlock _block({
  required int height,
  required String displayedTxid,
  String blockHash =
      'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
}) => zcash.CompactBlock(
  height: Int64(height),
  hash: _bytes(blockHash),
  time: 1700000000,
  vtx: [
    zcash.CompactTx(txid: _bytes(zcash.reverseTxidByteOrder(displayedTxid))),
  ],
);

void main() {
  const txid =
      '000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f';

  ZcashDecodedTransparentTransactionCandidate candidate({
    String summaryTxid = txid,
    String computedTxid = txid,
    int height = 50,
    String rawTransactionHex = '00',
  }) => ZcashDecodedTransparentTransactionCandidate(
    summary: _summary(summaryTxid),
    computedTxid: computedTxid,
    height: height,
    rawTransactionHex: rawTransactionHex,
  );

  test(
    'authenticates exact txid membership and deduplicates raw results',
    () async {
      var loads = 0;
      final authenticated = await authenticateZcashTransparentTransactions(
        candidates: [candidate(), candidate()],
        startHeight: 40,
        chainHeight: 60,
        loadBlock: (height) async {
          loads++;
          return _block(height: height, displayedTxid: txid);
        },
      );

      expect(authenticated, hasLength(1));
      expect(authenticated.single.summary.txid, txid);
      expect(authenticated.single.height, 50);
      expect(loads, 1);
    },
  );

  test('rejects a decoded txid mismatch before loading a block', () async {
    var loaded = false;
    await expectLater(
      authenticateZcashTransparentTransactions(
        candidates: [candidate(computedTxid: 'ff' * 32)],
        startHeight: 40,
        chainHeight: 60,
        loadBlock: (_) async {
          loaded = true;
          return _block(height: 50, displayedTxid: txid);
        },
      ),
      throwsStateError,
    );
    expect(loaded, isFalse);
  });

  test('rejects a transaction served at the wrong block height', () async {
    await expectLater(
      authenticateZcashTransparentTransactions(
        candidates: [candidate()],
        startHeight: 40,
        chainHeight: 60,
        loadBlock: (_) async => _block(height: 51, displayedTxid: txid),
      ),
      throwsStateError,
    );
  });

  test(
    'rejects a transaction absent from the claimed canonical block',
    () async {
      await expectLater(
        authenticateZcashTransparentTransactions(
          candidates: [candidate()],
          startHeight: 40,
          chainHeight: 60,
          loadBlock: (height) async =>
              _block(height: height, displayedTxid: 'ff' * 32),
        ),
        throwsStateError,
      );
    },
  );

  test(
    'rejects duplicate raw transaction ids at conflicting heights',
    () async {
      await expectLater(
        authenticateZcashTransparentTransactions(
          candidates: [candidate(), candidate(height: 51)],
          startHeight: 40,
          chainHeight: 60,
          loadBlock: (height) async =>
              _block(height: height, displayedTxid: txid),
        ),
        throwsStateError,
      );
    },
  );

  test(
    'normalizes uppercase transaction ids before dedupe and membership',
    () async {
      final authenticated = await authenticateZcashTransparentTransactions(
        candidates: [
          candidate(summaryTxid: txid.toUpperCase()),
          candidate(computedTxid: txid.toUpperCase()),
        ],
        startHeight: 40,
        chainHeight: 60,
        loadBlock: (height) async =>
            _block(height: height, displayedTxid: txid),
      );

      expect(authenticated, hasLength(1));
      expect(authenticated.single.summary.txid, txid);
    },
  );

  test('rejects malformed transaction ids before loading blocks', () async {
    await expectLater(
      authenticateZcashTransparentTransactions(
        candidates: [candidate(computedTxid: 'not-a-txid')],
        startHeight: 40,
        chainHeight: 60,
        loadBlock: (_) async => _block(height: 50, displayedTxid: txid),
      ),
      throwsFormatException,
    );
  });

  test(
    'aborts a transaction stream as soon as its unique cap is exceeded',
    () async {
      var yielded = 0;
      Stream<ZcashDecodedTransparentTransactionCandidate> candidates() async* {
        for (var i = 0; i < 100; i++) {
          yielded++;
          final id = i.toRadixString(16).padLeft(64, '0');
          yield candidate(
            summaryTxid: id,
            computedTxid: id,
            rawTransactionHex: i.toRadixString(16).padLeft(2, '0'),
          );
        }
      }

      await expectLater(
        collectZcashTransparentTransactionStream(
          stream: candidates(),
          into: {},
          maxTransactions: 3,
        ),
        throwsA(isA<ZcashTransparentHistoryLimitException>()),
      );
      expect(yielded, 4);
    },
  );

  group('collectZcashTransparentActivityInWindows', () {
    ZcashAuthenticatedTransparentTransaction authenticated(int height) =>
        ZcashAuthenticatedTransparentTransaction(
          summary: _summary(height.toRadixString(16).padLeft(64, '0')),
          height: height,
          blockHash: 'aa' * 32,
          blockTime: null,
        );

    test('reads a window that holds too many again as its halves, lowest '
        'first, and keeps every transaction', () async {
      // Ten transactions, at heights 101 to 110, and room for three a window.
      final heights = [for (var height = 101; height <= 110; height++) height];
      final asked = <(int, int)>[];
      final read = <(int, int)>[];
      final returnedActive = <String>{};
      final result = await collectZcashTransparentActivityInWindows(
        startHeight: 100,
        chainHeight: 111,
        window: (start, end) async {
          asked.add((start, end));
          final inside = heights.where((h) => h >= start && h <= end).toList();
          if (inside.length > 3) {
            throw const ZcashTransparentHistoryLimitException(3);
          }
          read.add((start, end));
          final active = {if (inside.isNotEmpty) 't-$start'};
          returnedActive.addAll(active);
          return ZcashTransparentActivityResult(
            activeAddresses: active,
            transactions: inside.map(authenticated),
          );
        },
      );

      expect(asked.first, (100, 111));
      expect(
        result.transactions.map((transaction) => transaction.height),
        heights,
      );
      expect(result.activeAddresses, returnedActive);
      // The windows that were read cover the range once, in order.
      expect(read.first.$1, 100);
      expect(read.last.$2, 111);
      for (var i = 1; i < read.length; i++) {
        expect(read[i].$1, read[i - 1].$2 + 1);
      }
    });

    test('gives up on a single block that holds too many', () async {
      var reads = 0;
      await expectLater(
        collectZcashTransparentActivityInWindows(
          startHeight: 100,
          chainHeight: 103,
          window: (start, end) async {
            reads++;
            if (start <= 102 && end >= 102) {
              throw const ZcashTransparentHistoryLimitException(3);
            }
            return ZcashTransparentActivityResult.empty;
          },
        ),
        throwsA(isA<ZcashTransparentHistoryLimitException>()),
      );
      // 100-103, then 100-101, then 102-103, then 102 alone.
      expect(reads, 4);
    });
  });
}
