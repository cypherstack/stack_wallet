import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/models/balance.dart';
import 'package:stackwallet/wallets/wallet/wallet_mixin_interfaces/accounts_interface.dart';

void main() {
  WalletAccount account(String id, {String wallet = 'one'}) => WalletAccount(
    ref: WalletAccountRef(wallet, id),
    label: 'Duplicate',
    balance: Balance.zeroWith(fractionDigits: 12),
    receivingAddress: 'receive-$wallet-$id',
  );

  final first = account('a');
  final second = account('b');
  final foreign = account('a', wallet: 'two');

  test('a primary-only wallet becomes an overview on discovery', () {
    final session = AccountSession('one');
    expect(session.source, isNull);
    session.replace([first]);
    final previous = session.source!;
    session.requireSource(previous);
    session.replace([first, second]);
    expect(session.selected, isNull);
    expect(session.source, isNull);
    expect(() => session.requireSource(null), throwsStateError);
    expect(() => session.requireSource(previous), throwsStateError);
    expect(() => session.select(foreign.ref), throwsStateError);
    expect(
      () => session.select(const WalletAccountRef('one', 'missing')),
      throwsStateError,
    );
  });

  test('refresh preserves selection but cannot revive previews', () {
    final session = AccountSession('one')
      ..replace([first, second])
      ..select(second.ref);
    final original = session.source!;
    session.replace([account('b'), first]);
    expect(session.selected?.ref, second.ref);
    session.requireSource(original);
    session.invalidateDrafts();
    expect(session.selected?.ref, second.ref);
    expect(() => session.requireSource(original), throwsStateError);
    session.select(first.ref);
    session.select(second.ref);
    expect(() => session.requireSource(original), throwsStateError);
    final reopened = AccountSession('one')
      ..replace([first, second])
      ..select(second.ref);
    expect(() => reopened.requireSource(session.source), throwsStateError);
    session.invalidate();
    expect(session.source, isNull);
  });

  test(
    'invalid snapshots are rejected atomically, missing selection fails closed',
    () {
      final session = AccountSession('one')
        ..replace([first, second])
        ..select(second.ref);
      expect(() => session.replace([first, foreign]), throwsStateError);
      expect(() => session.replace([first, first]), throwsStateError);
      expect(session.selected?.ref, second.ref);
      session.replace([first]);
      expect(session.source, isNull);
      session.replace([first]);
      expect(session.source, isNull);
    },
  );
}
