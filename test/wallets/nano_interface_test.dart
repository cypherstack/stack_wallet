import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/wallets/wallet/wallet_mixin_interfaces/nano_interface.dart';

void main() {
  test('Nano send state uses the live account balance', () {
    final state = parseNanoSendState({
      'frontier': 'frontier',
      'representative': 'representative',
      'balance': '15',
    }, BigInt.from(3));

    expect(state.frontier, 'frontier');
    expect(state.representative, 'representative');
    expect(state.balanceAfterSend, BigInt.from(12));
    expect(
      () => parseNanoSendState({'balance': '2'}, BigInt.from(3)),
      throwsException,
    );
  });

  test('Nano send state surfaces error and malformed responses clearly', () {
    expect(
      () => parseNanoSendState({'error': 'Account not found'}, BigInt.one),
      throwsA(predicate((e) => e.toString().contains('Account not found'))),
    );
    expect(
      () => parseNanoSendState({}, BigInt.one),
      throwsA(
        predicate((e) => e.toString().contains('Invalid account_info balance')),
      ),
    );
  });

  test('Nano receive state builds on the account_info frontier balance', () {
    // the frontier is an unconfirmed receive of 10 on top of a confirmed 5:
    // account_info reports the balance at that frontier, 15
    final state = parseNanoReceiveState({
      'frontier': 'frontier',
      'representative': 'representative',
      'balance': '15',
      'confirmed_balance': '5',
    }, BigInt.from(3));

    expect(state.frontier, 'frontier');
    expect(state.representative, 'representative');
    expect(state.balanceAfterReceive, BigInt.from(18));
    expect(
      () => parseNanoReceiveState({'frontier': 'frontier'}, BigInt.one),
      throwsA(
        predicate((e) => e.toString().contains('Invalid account_info balance')),
      ),
    );
  });

  test('Nano receive state opens an account that is not found', () {
    final state = parseNanoReceiveState({
      'error': 'Account not found',
    }, BigInt.from(7));

    expect(state.frontier, isNull);
    expect(state.representative, isNull);
    expect(state.balanceAfterReceive, BigInt.from(7));
  });

  test('Nano history paging keeps every page', () {
    final first = mergeNanoHistoryPage({
      'history': [
        {'hash': 'c'},
        {'hash': 'b'},
      ],
      'previous': 'a',
    }, null);
    final last = mergeNanoHistoryPage({
      'history': [
        {'hash': 'a'},
      ],
    }, first);

    expect((last['history'] as List).map((e) => e['hash']), ['c', 'b', 'a']);
  });
}
