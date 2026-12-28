import 'package:flutter/foundation.dart';

import '../../../models/balance.dart';
import '../../../models/isar/models/blockchain_data/address.dart';

/// Account IDs are opaque outside their adapter and scoped to one wallet.
@immutable
final class WalletAccountRef {
  const WalletAccountRef(this.walletId, this.accountId);

  final String walletId;
  final String accountId;

  @override
  bool operator ==(Object other) =>
      other is WalletAccountRef &&
      other.walletId == walletId &&
      other.accountId == accountId;

  @override
  int get hashCode => Object.hash(walletId, accountId);
}

@immutable
final class WalletAccount {
  const WalletAccount({
    required this.ref,
    required this.label,
    required this.balance,
    required this.receivingAddress,
    this.hidden = false,
  });

  final WalletAccountRef ref;
  final String label;
  final Balance balance;
  final String receivingAddress;
  final bool hidden;
}

/// Captured when a draft is started. Identity is deliberately session-local.
/// A return to the same account must not revive an old transaction.
final class AccountSource {
  AccountSource._(this.ref);
  final WalletAccountRef ref;
}

enum AccountOperation { create, rename, hide, receive, spend, history }

/// Optional recovery of an account used beyond a backend's normal scan range.
abstract interface class AccountRecovery {
  Future<void> recoverAccount({required int account, required int address});
}

abstract interface class AccountsInterface {
  AccountSession get accountSession;
  Set<AccountOperation> get accountOperations;
  Future<void> refreshAccounts();
  Future<List<Address>> accountAddresses(WalletAccountRef account);
  Future<WalletAccountRef> createAccount(String label);
  Future<void> renameAccount(WalletAccountRef account, String label);
  Future<void> hideAccount(WalletAccountRef account, bool hidden);
}

/// Owned by a wallet instance. A null selection is the wallet-wide overview.
/// Only a previously unopened, single-account wallet selects automatically.
final class AccountSession extends ChangeNotifier {
  AccountSession(this.walletId);

  final String walletId;
  List<WalletAccount> _accounts = const [];
  List<WalletAccount> get accounts => _accounts;
  AccountSource? _source;
  AccountSource? get source => _source;
  // Native handles can outlive their UI session. Ignore refreshes that
  // started before the last reset, even on the same handle.
  int _generation = 0;
  int get generation => _generation;
  bool _initial = true;
  bool _automatic = false;

  WalletAccount? get selected => _source == null ? null : lookup(_source!.ref);

  WalletAccount lookup(WalletAccountRef ref) => accounts.singleWhere(
    (a) => a.ref == ref,
    orElse: () => throw StateError('Unknown wallet account'),
  );

  void replace(Iterable<WalletAccount> snapshot) {
    final next = List<WalletAccount>.unmodifiable(snapshot);
    final refs = <WalletAccountRef>{};
    for (final account in next) {
      if (account.ref.walletId != walletId ||
          account.ref.accountId.isEmpty ||
          !refs.add(account.ref)) {
        throw StateError('Invalid wallet account snapshot');
      }
    }
    _accounts = next;
    if (_initial && next.length == 1 && !next.single.hidden) {
      _automatic = true;
      _source = AccountSource._(next.single.ref);
    } else if ((_automatic && next.length != 1) ||
        !next.any((a) => a.ref == _source?.ref && !a.hidden)) {
      _source = null;
      _automatic = false;
    }
    if (next.isNotEmpty) _initial = false;
    notifyListeners();
  }

  void select(WalletAccountRef? ref) {
    if (ref != null && lookup(ref).hidden) {
      throw StateError('Unhide this account before selecting it');
    }
    if (_source?.ref == ref) return;
    _automatic = false;
    _source = ref == null ? null : AccountSource._(ref);
    notifyListeners();
  }

  WalletAccountRef requireSource(AccountSource? captured) {
    if (captured == null || !identical(captured, _source)) {
      throw StateError('Select a source account and review the payment again');
    }
    return captured.ref;
  }

  /// Keep the active view but cancel authority issued before a reconnect,
  /// rescan or a change to the available input set.
  void invalidateDrafts() {
    final old = _source;
    if (old == null) return;
    _source = AccountSource._(old.ref);
    notifyListeners();
  }

  void invalidate() {
    _generation++;
    _initial = true;
    _automatic = false;
    _source = null;
    _accounts = const [];
    notifyListeners();
  }
}
