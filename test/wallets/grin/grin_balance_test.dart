import 'package:flutter_test/flutter_test.dart';
import 'package:grin_native/grin_native.dart';
import 'package:stackwallet/wallets/wallet/impl/grin_wallet.dart';

import '../support/grin_fakes.dart';

void main() {
  BigInt raw(int whole) => BigInt.from(whole) * BigInt.from(1000000000);
  GrinBalance balance({
    int spendable = 0,
    int awaitingFinalization = 0,
    int awaitingConfirmation = 0,
    int locked = 0,
  }) => balanceOf(
    spendable: spendable * 1000000000,
    awaitingFinalization: awaitingFinalization * 1000000000,
    awaitingConfirmation: awaitingConfirmation * 1000000000,
    locked: locked * 1000000000,
  );

  test('an invoice the wallet issued is not counted until it is paid', () {
    // 100 held, an invoice for 1,000 issued.
    final b = grinBalanceToStack(
      balance(spendable: 100, awaitingFinalization: 1000),
      9,
      entries: [
        entryOf(
          id: 1,
          type: GrinTxType.txReceived,
          state: GrinSlateState.i1,
          credited: 1000 * 1000000000,
          fee: null,
        ),
      ],
    );
    expect(b.total.raw, raw(100));
    expect(b.pendingSpendable.raw, BigInt.zero);
  });

  test('an S2 the wallet answered is not counted until it confirms', () {
    final b = grinBalanceToStack(
      balance(spendable: 100, awaitingFinalization: 50),
      9,
      entries: [
        entryOf(
          id: 1,
          type: GrinTxType.txReceived,
          state: GrinSlateState.s2,
          credited: 50 * 1000000000,
          fee: null,
        ),
      ],
    );
    expect(b.total.raw, raw(100));
  });

  test('the change of an unconfirmed send stays pending', () {
    // 360 held, 50 sent: the 360 is locked and 309 comes back as change.
    final b = grinBalanceToStack(
      balance(locked: 360, awaitingFinalization: 309),
      9,
      entries: [
        entryOf(id: 1, debited: 360 * 1000000000, credited: 309 * 1000000000),
      ],
    );
    expect(b.pendingSpendable.raw, raw(309));
    expect(b.total.raw, raw(309));
  });

  test('both halves of a send to itself stay pending', () {
    final b = grinBalanceToStack(
      balance(locked: 100, awaitingFinalization: 99),
      9,
      entries: [
        entryOf(id: 1, debited: 100 * 1000000000, credited: 49 * 1000000000),
        entryOf(
          id: 2,
          type: GrinTxType.txReceived,
          state: GrinSlateState.s2,
          credited: 50 * 1000000000,
          fee: null,
        ),
      ],
    );
    expect(b.pendingSpendable.raw, raw(99));
  });

  test('confirmed and cancelled entries add nothing', () {
    final b = grinBalanceToStack(
      balance(spendable: 10, awaitingConfirmation: 5),
      9,
      entries: [
        entryOf(id: 1, credited: 7, confirmed: true, confirmedHeight: 90),
        entryOf(id: 2, type: GrinTxType.txSentCancelled, credited: 3),
      ],
    );
    expect(b.pendingSpendable.raw, raw(5));
    expect(b.total.raw, raw(15));
  });
}
