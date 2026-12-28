import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../providers/wallet/wallet_accounts.dart';
import '../../../utilities/amount/amount_formatter.dart';
import '../../../utilities/logger.dart';
import '../../../wallets/wallet/intermediate/external_wallet.dart';
import '../../../wallets/wallet/intermediate/cryptonote_accounts.dart';
import '../../../wallets/isar/providers/wallet_info_provider.dart';
import '../../../wallets/wallet/wallet_mixin_interfaces/accounts_interface.dart';
import '../../../wallets/wallet/wallet_mixin_interfaces/hd_accounts_interface.dart';

/// One selector for the phone wallet header and the desktop send/receive panel.
class WalletAccountSelector extends ConsumerWidget {
  const WalletAccountSelector(this.walletId, {super.key});

  final String walletId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(pWalletAccounts(walletId));
    if (state == null) return const SizedBox.shrink();
    final account = state.selected;
    final label = account == null
        ? state.accounts.isEmpty
              ? 'Loading accounts…'
              : 'All accounts'
        : accountName(account);
    return TextButton(
      onPressed: () => showDialog<void>(
        context: context,
        builder: (_) => _AccountDialog(walletId),
      ),
      child: Row(
        children: [
          const Icon(Icons.account_balance_wallet_outlined, size: 20),
          const SizedBox(width: 8),
          Expanded(
            child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
          const SizedBox(width: 8),
          const Text('Accounts'),
          const Icon(Icons.expand_more),
        ],
      ),
    );
  }
}

/// Exchange and shop lists may contain closed wallets. Only open the wallet
/// the user asks for, and keep the picker available after a selection.
Widget walletAccountAction(
  WidgetRef ref,
  String walletId,
  Widget Function(AccountSnapshot? accounts) action, {
  bool receive = false,
}) {
  final accounts = ref.watch(pWalletAccounts(walletId));
  if (accounts == null) return action(null);
  final name = ref.watch(pWalletName(walletId));
  if (!receive && ref.watch(pWalletInfo(walletId)).isViewOnly) {
    return Text('$name • View only');
  }
  return _AccountAction(
    key: ValueKey(accounts.wallet.accountSession),
    wallet: accounts.wallet,
    walletName: name,
    child: (receive ? accounts.canReceive : accounts.canSpend)
        ? action(accounts)
        : null,
  );
}

class _AccountAction extends StatefulWidget {
  const _AccountAction({
    required super.key,
    required this.wallet,
    required this.walletName,
    required this.child,
  });

  final AccountsInterface wallet;
  final String walletName;
  final Widget? child;

  @override
  State<_AccountAction> createState() => _AccountActionState();
}

class _AccountActionState extends State<_AccountAction>
    with AutomaticKeepAliveClientMixin {
  bool _loading = false;
  bool _failed = false;
  ExternalWallet? _opened;

  // A list recycling an offscreen row must not invalidate a draft.
  @override
  bool get wantKeepAlive => _loading || _opened != null;

  Future<void> _exit(ExternalWallet wallet) async {
    try {
      if (!wallet.shouldAutoSync) await wallet.exit();
    } catch (error) {
      Logging.instance.w(
        'Closing an account picker wallet (${error.runtimeType})',
      );
    }
  }

  @override
  void dispose() {
    final opened = _opened;
    if (opened != null && !_loading) unawaited(_exit(opened));
    super.dispose();
  }

  Future<void> _choose() async {
    if (_loading) return;
    final wallet = widget.wallet;
    if (wallet.accountSession.accounts.isEmpty || _failed) {
      setState(() {
        _loading = true;
        _failed = false;
      });
      updateKeepAlive();
      try {
        if (wallet case final ExternalWallet external) {
          await external.init();
          if (!mounted) return;
          _opened = external;
          await external.open();
        } else {
          await wallet.refreshAccounts();
        }
        if (wallet.accountSession.accounts.isEmpty) {
          throw StateError('No accounts available');
        }
      } catch (_) {
        _failed = true;
      } finally {
        final opened = _opened;
        if (opened != null && (!mounted || _failed)) {
          _opened = null;
          await _exit(opened);
        }
        if (mounted) {
          setState(() => _loading = false);
          updateKeepAlive();
        }
      }
    }
    if (!mounted || _failed || ModalRoute.of(context)?.isCurrent == false) {
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (_) => _AccountDialog(wallet.accountSession.walletId),
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        TextButton(
          onPressed: _loading ? null : _choose,
          child: Row(
            children: [
              Expanded(
                child: Text(
                  widget.walletName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              Text(_loading ? 'Loading accounts…' : 'Accounts'),
              const Icon(Icons.expand_more),
            ],
          ),
        ),
        if (_failed) const Text('Unable to open accounts. Try again.'),
        if (!_loading && !_failed && widget.child != null) widget.child!,
      ],
    );
  }
}

class _AccountDialog extends ConsumerStatefulWidget {
  const _AccountDialog(this.walletId);
  final String walletId;
  @override
  ConsumerState<_AccountDialog> createState() => _AccountDialogState();
}

class _AccountDialogState extends ConsumerState<_AccountDialog> {
  bool _busy = false;
  bool _showHidden = false;
  String? _error;

  Future<void> _change(Future<void> Function() update) async {
    if (_busy) return;
    setState(() {
      _error = null;
      _busy = true;
    });
    try {
      await update();
    } catch (_) {
      if (mounted)
        setState(() => _error = 'Unable to update accounts. Try again.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _recover(AccountRecovery wallet) async {
    var account = '';
    var address = '0';
    final start = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Find a missing account'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                wallet is HDAccountsInterface
                    ? 'A seed scan can stop at an empty account or a long '
                          'gap between used addresses. Enter a known account '
                          'and its highest issued address number, counting '
                          'from 0. This scans receiving and change addresses '
                          'in each supported format.'
                    : 'A seed may miss activity after a large gap. Enter the account and address numbers used in your previous wallet. Counting starts at 0. This registers addresses and rescans from your restore height. It cannot recover labels.',
              ),
              TextField(
                keyboardType: TextInputType.number,
                onChanged: (v) => account = v,
                decoration: const InputDecoration(labelText: 'Account number'),
              ),
              TextFormField(
                initialValue: address,
                keyboardType: TextInputType.number,
                onChanged: (v) => address = v,
                decoration: const InputDecoration(
                  labelText: 'Highest address number',
                ),
              ),
              Text(
                wallet is HDAccountsInterface
                    ? 'Add up to 64 accounts at a time. Address numbers '
                          'range from 0 to 499.'
                    : 'Add up to 64 accounts and 500 addresses at a time.',
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Rescan'),
          ),
        ],
      ),
    );
    if (!mounted || start != true) return;
    await _change(() async {
      await wallet.recoverAccount(
        account: int.parse(account),
        address: int.parse(address),
      );
      if (mounted) Navigator.pop(context);
    });
  }

  Future<void> _edit(AccountsInterface wallet, [WalletAccount? account]) async {
    final title = account == null ? 'Create account' : 'Rename account';
    var name = account?.label ?? '';
    final label = await showDialog<String>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, update) {
          return AlertDialog(
            title: Text(title),
            content: TextFormField(
              initialValue: name,
              autofocus: true,
              maxLength: 64,
              decoration: const InputDecoration(labelText: 'Account name'),
              onChanged: (value) => update(() => name = value),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Cancel'),
              ),
              TextButton(
                onPressed: name.trim().isEmpty
                    ? null
                    : () => Navigator.pop(context, name.trim()),
                child: Text(account == null ? 'Create' : 'Save'),
              ),
            ],
          );
        },
      ),
    );
    if (label == null || !mounted) return;
    await _change(() async {
      if (account == null) {
        final created = await wallet.createAccount(label);
        if (mounted) wallet.accountSession.select(created);
      } else {
        await wallet.renameAccount(account.ref, label);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final id = widget.walletId;
    final state = ref.watch(pWalletAccounts(id));
    if (state == null) return const SizedBox.shrink();
    final wallet = state.wallet;
    final operations = wallet.accountOperations;
    final formatter = ref.watch(pAmountFormatter(ref.watch(pWalletCoin(id))));
    final viewOnly = ref.watch(pWalletInfo(id)).isViewOnly;
    final visible = state.accounts
        .where((a) => !a.hidden || _showHidden)
        .toList();

    void select(WalletAccountRef? ref) {
      wallet.accountSession.select(ref);
      Navigator.pop(context);
    }

    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520, maxHeight: 610),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              title: Text(
                'Accounts',
                style: Theme.of(context).textTheme.titleLarge,
              ),
              trailing: CloseButton(onPressed: () => Navigator.pop(context)),
            ),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Text(
                      viewOnly
                          ? wallet is HDAccountsInterface
                                ? 'View only. You can receive and track '
                                      'payments, but cannot spend from '
                                      'this wallet.'
                                : 'View only. Outgoing transfers and available funds can be incomplete without key images.'
                          : 'Accounts share one recovery phrase. An encrypted backup also preserves labels and unused accounts.',
                    ),
                  ),
                  if (ref
                          .watch(pWalletInfo(id))
                          .otherData['wallet2DiscoveryIncomplete'] ==
                      true)
                    const ListTile(
                      title: Text(
                        'Address limit reached. Automatic rotation and account backup may be incomplete. Keep your original wallet.',
                      ),
                    ),
                  if (operations.contains(AccountOperation.create))
                    TextButton.icon(
                      onPressed: _busy ? null : () => _edit(wallet),
                      icon: const Icon(Icons.add),
                      label: const Text('Create account'),
                    ),
                  if (wallet is AccountRecovery &&
                      (!viewOnly || wallet is! HDAccountsInterface))
                    TextButton(
                      onPressed: _busy
                          ? null
                          : () => _recover(wallet as AccountRecovery),
                      child: const Text('Find a missing account'),
                    ),
                  if (state.accounts.length > 1)
                    ListTile(
                      selected: state.selected == null,
                      title: const Text('All accounts'),
                      subtitle: Text(
                        formatter.format(ref.watch(pWalletBalance(id)).total),
                      ),
                      onTap: _busy ? null : () => select(null),
                    ),
                  for (final account in visible)
                    ListTile(
                      key: ValueKey(account.ref),
                      selected: state.selected?.ref == account.ref,
                      title: Text(
                        accountName(account),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        [
                          if (account.hidden) 'Hidden',
                          'Total ${formatter.format(account.balance.total)}',
                          if (account.balance.blockedTotal.raw > BigInt.zero)
                            'Frozen '
                                '${formatter.format(account.balance.blockedTotal)}',
                          if (!viewOnly)
                            'Unlocked ${formatter.format(account.balance.spendable)}',
                        ].join('\n'),
                      ),
                      onTap: _busy || account.hidden
                          ? null
                          : () => select(account.ref),
                      trailing: PopupMenuButton<String>(
                        enabled: !_busy,
                        tooltip: 'Manage ${accountName(account)}',
                        onSelected: (action) {
                          if (action == 'rename') {
                            _edit(wallet, account);
                          } else {
                            _change(
                              () => wallet.hideAccount(
                                account.ref,
                                !account.hidden,
                              ),
                            );
                          }
                        },
                        itemBuilder: (_) => [
                          if (operations.contains(AccountOperation.rename))
                            const PopupMenuItem(
                              value: 'rename',
                              child: Text('Rename'),
                            ),
                          if (operations.contains(AccountOperation.hide) &&
                              (account.hidden ||
                                  (account.balance.total.raw == BigInt.zero &&
                                      state.accounts
                                              .where((a) => !a.hidden)
                                              .length >
                                          1)))
                            PopupMenuItem(
                              value: 'hide',
                              child: Text(account.hidden ? 'Show' : 'Hide'),
                            ),
                        ],
                      ),
                    ),
                  if (state.accounts.any((a) => a.hidden))
                    SwitchListTile(
                      title: const Text('Show hidden accounts'),
                      value: _showHidden,
                      onChanged: (value) => setState(() => _showHidden = value),
                    ),
                  if (!viewOnly && wallet is CryptonoteAccounts)
                    const Padding(
                      padding: EdgeInsets.fromLTRB(16, 8, 16, 16),
                      child: Text(
                        'Frozen outputs stay on this device. After a seed or '
                        'backup restore, review coin control and freeze them '
                        'again before sending.',
                      ),
                    ),
                  if (_error != null) ListTile(title: Text(_error!)),
                  if (_busy) const LinearProgressIndicator(),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// No QR, max amount or send controls are built without an explicit source.
class AccountRequired extends StatelessWidget {
  const AccountRequired(
    this.walletId, {
    required this.desktop,
    this.stale = false,
    this.receive = false,
    super.key,
  });
  final String walletId;
  final bool desktop;
  final bool stale;
  final bool receive;
  @override
  Widget build(BuildContext context) {
    final body = Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            stale
                ? 'The account changed. Return to the wallet to start again.'
                : receive
                ? 'Choose an account with a receiving address.'
                : 'Choose an account that can spend.',
          ),
          if (!stale) WalletAccountSelector(walletId),
          if (stale && desktop)
            TextButton(
              onPressed: () => Navigator.of(context).maybePop(),
              child: const Text('Close'),
            ),
        ],
      ),
    );
    if (desktop) return body;
    return Scaffold(
      appBar: AppBar(title: Text(receive ? 'Receive' : 'Send')),
      body: body,
    );
  }
}

class AccountSendHeader extends StatelessWidget {
  const AccountSendHeader(this.accounts, {required this.transfer, super.key});

  final AccountSnapshot accounts;
  final ValueChanged<String>? transfer;

  @override
  Widget build(BuildContext context) {
    final destinations = accounts.accounts.where(
      (a) =>
          a.ref != accounts.source?.ref &&
          !a.hidden &&
          a.receivingAddress.isNotEmpty,
    );
    return Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 8,
      children: [
        Text('From ${accountName(accounts.selected!)}'),
        if (transfer != null && destinations.isNotEmpty)
          PopupMenuButton<WalletAccount>(
            tooltip: 'Transfer to another account',
            onSelected: (account) => transfer!(account.receivingAddress),
            itemBuilder: (_) => [
              for (final destination in destinations)
                PopupMenuItem(
                  value: destination,
                  child: Text(accountName(destination)),
                ),
            ],
            child: const Padding(
              padding: EdgeInsets.symmetric(vertical: 12),
              child: Text('Transfer between accounts ▾'),
            ),
          ),
      ],
    );
  }
}
