import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../wallets/wallet/wallet_mixin_interfaces/hd_accounts_interface.dart';
import '../../models/isar/models/blockchain_data/address.dart';
import '../../models/balance.dart';
import '../../wallets/isar/providers/wallet_info_provider.dart';
import '../../wallets/wallet/wallet_mixin_interfaces/accounts_interface.dart';
import '../global/wallets_provider.dart';

/// Immutable snapshots allow a listener to distinguish a balance refresh from
/// an account change. Only the wallet owns and disposes the native session.
class AccountSnapshot {
  AccountSnapshot(this.wallet)
    : accounts = wallet.accountSession.accounts,
      source = wallet.accountSession.source,
      selected = wallet.accountSession.selected;

  final AccountsInterface wallet;
  final List<WalletAccount> accounts;
  final AccountSource? source;
  final WalletAccount? selected;

  // PayNym and MWEB currently use the primary HD account only.
  bool get supportsWalletFeatures =>
      wallet is! HDAccountsInterface ||
      (wallet as HDAccountsInterface).isPrimarySource;

  // A callback can still refer to the previous frame after a switch.
  bool get isCurrent =>
      source != null && identical(wallet.accountSession.source, source);
  bool get hasCurrentAddress =>
      isCurrent &&
      selected?.receivingAddress ==
          wallet.accountSession.selected?.receivingAddress;

  bool get canSpend =>
      selected != null &&
      wallet.accountOperations.contains(AccountOperation.spend);
  bool get canReceive =>
      selected?.receivingAddress.isNotEmpty == true &&
      wallet.accountOperations.contains(AccountOperation.receive);

  WalletAccount? find(WalletAccountRef ref) =>
      accounts.where((a) => a.ref == ref).firstOrNull;
}

String accountName(WalletAccount account) {
  final label = account.label.trim();
  final id = account.ref.accountId;
  return label.isEmpty ? 'Account $id' : '$label (#$id)';
}

class AccountObserver extends StateNotifier<AccountSnapshot?> {
  AccountObserver(this.wallet) : super(_snapshot(wallet)) {
    wallet?.accountSession.addListener(_update);
  }

  final AccountsInterface? wallet;

  // A backend can establish on open that its installed library only
  // supports the original single-wallet UI. Keep listening through a
  // reconnect. Never substitute the portfolio for a multi-account source.
  static AccountSnapshot? _snapshot(AccountsInterface? wallet) {
    if (wallet == null) return null;
    if (wallet.accountOperations.isEmpty &&
        wallet.accountSession.accounts.length <= 1) {
      return null;
    }
    return AccountSnapshot(wallet);
  }

  void _update() => state = _snapshot(wallet);

  @override
  void dispose() {
    wallet?.accountSession.removeListener(_update);
    super.dispose();
  }
}

final pWalletAccounts = StateNotifierProvider.autoDispose
    .family<AccountObserver, AccountSnapshot?, String>((ref, id) {
      final wallet = ref.watch(pWallets).getWallet(id);
      return AccountObserver(
        wallet is AccountsInterface ? wallet as AccountsInterface : null,
      );
    });

final pWalletAccount = Provider.autoDispose
    .family<WalletAccount?, WalletAccountRef>(
      (ref, account) =>
          ref.watch(pWalletAccounts(account.walletId))?.find(account),
    );

final pAccountAllowsWalletFeatures = Provider.autoDispose.family<bool, String>(
  (ref, id) => ref.watch(pWalletAccounts(id))?.supportsWalletFeatures ?? true,
);

final pAccountMweb = Provider.autoDispose.family<bool, String>(
  (ref, id) =>
      ref.watch(pAccountAllowsWalletFeatures(id)) &&
      ref.watch(pWalletInfo(id).select((s) => s.isMwebEnabled)),
);

/// The aggregate wallet balance is for the overview and portfolio only.
final pAccountDisplayBalance = Provider.autoDispose.family<Balance, String>((
  ref,
  id,
) {
  final accounts = ref.watch(pWalletAccounts(id));
  final Balance balance =
      accounts?.selected?.balance ?? ref.watch(pWalletBalance(id));
  if (accounts == null ||
      accounts.wallet.accountOperations.contains(AccountOperation.spend)) {
    return balance;
  }
  final zero = Balance.zeroWith(fractionDigits: balance.total.fractionDigits);
  return Balance(
    total: balance.total,
    spendable: zero.spendable,
    blockedTotal: balance.blockedTotal,
    pendingSpendable: zero.pendingSpendable,
  );
});

final pAccountSendBalance = Provider.autoDispose.family<Balance, String>((
  ref,
  id,
) {
  final accounts = ref.watch(pWalletAccounts(id));
  if (accounts == null) return ref.watch(pWalletBalance(id));
  if (accounts.canSpend) return accounts.selected!.balance;
  return Balance.zeroFor(currency: ref.watch(pWalletCoin(id)));
});

final pAccountReceivingAddress = Provider.autoDispose.family<String, String>((
  ref,
  id,
) {
  final accounts = ref.watch(pWalletAccounts(id));
  if (accounts == null) return ref.watch(pWalletReceivingAddress(id));
  if (!accounts.canReceive) return '';
  return accounts.selected!.receivingAddress;
});

typedef AccountAddressRequest = ({AccountSource source, AddressType type});

final pTypedAccountAddress = FutureProvider.autoDispose
    .family<String, AccountAddressRequest>((ref, request) async {
      final source = request.source;
      final state = ref.watch(pWalletAccounts(source.ref.walletId));
      final wallet = state?.wallet;
      if (wallet is! HDAccountsInterface ||
          state?.canReceive != true ||
          !identical(source, state?.source)) {
        throw StateError('Account unavailable');
      }
      final address = await wallet.typedReceivingAddress(
        source.ref,
        request.type,
      );
      wallet.accountSession.requireSource(source);
      if (address.type != request.type || address.value.isEmpty) {
        throw StateError('Address unavailable');
      }
      return address.value;
    });

/// Never retain a previous account's rows during a switch. The current receive
/// cursor also invalidates this query when a new address has been issued.
final pAccountAddresses = FutureProvider.autoDispose
    .family<List<Address>, AccountSource>((ref, source) async {
      final id = source.ref.walletId;
      final state = ref.watch(
        pWalletAccounts(id).select(
          (a) => (
            wallet: a?.wallet,
            source: a?.source,
            address: a?.selected?.receivingAddress,
          ),
        ),
      );
      final wallet = state.wallet;
      if (wallet == null || !identical(state.source, source)) return [];
      final addresses = await wallet.accountAddresses(source.ref);
      wallet.accountSession.requireSource(source);
      return addresses;
    });
