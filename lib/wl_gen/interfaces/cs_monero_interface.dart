import 'dart:async';

import '../../models/input.dart';
import 'cs_salvium_interface.dart' show WrappedWallet;

export '../generated/cs_monero_interface_impl.dart';

typedef CsAccount = ({
  int index,
  String label,
  int addressCount,
  BigInt balance,
  BigInt unlockedBalance,
});

abstract interface class CsAccountApi {
  int getTxPriorityHigh();
  int getTxPriorityMedium();
  int getTxPriorityNormal();
  FutureOr<BigInt?> getUnlockedBalance(
    WrappedWallet wallet, {
    int accountIndex = 0,
  });

  Future<CsPendingTransaction> createTx(
    WrappedWallet wallet, {
    required CsRecipient output,
    required int priority,
    required bool sweep,
    List<StandardInput>? preferredInputs,
    required int accountIndex,
    required int minConfirms,
    required int currentHeight,
  });

  Future<CsPendingTransaction> createTxMultiDest(
    WrappedWallet wallet, {
    required List<CsRecipient> outputs,
    required int priority,
    required bool sweep,
    List<StandardInput>? preferredInputs,
    required int accountIndex,
    required int minConfirms,
    required int currentHeight,
  });

  Future<void> commitTx(WrappedWallet wallet, CsPendingTransaction tx);

  Future<List<CsAccount>> getAccounts(WrappedWallet wallet);
  Future<int> createAccount(WrappedWallet wallet, String label);
  Future<void> renameAccount(WrappedWallet wallet, int index, String label);
  Future<int> createSubaddress(WrappedWallet wallet, int account, String label);
  Future<String> addressLabel(WrappedWallet wallet, int account, int index);
  Future<void> setAddressLabel(
    WrappedWallet wallet,
    int account,
    int index,
    String label,
  );
  Future<void> discardTx(WrappedWallet wallet, CsPendingTransaction tx);

  Future<List<CsTransaction>> getAllTxs(
    WrappedWallet wallet, {
    bool refresh = false,
  });
  Future<List<CsOutput>> getOutputs(
    WrappedWallet wallet, {
    bool refresh = false,
    bool includeSpent = false,
  });
  Future<bool> isSynced(WrappedWallet wallet);
}

abstract class CsMoneroInterface implements CsAccountApi {
  const CsMoneroInterface();

  void setUseCsMoneroLoggerInternal(bool enable);

  bool walletExists(String path);

  Future<int> estimateFee(
    int rate,
    BigInt amount, {
    required WrappedWallet wallet,
  });

  Future<WrappedWallet> loadWallet(
    String walletId, {
    required String path,
    required String password,
    required int network,
  });

  Future<String> getAddress(
    WrappedWallet wallet, {
    int accountIndex = 0,
    int addressIndex = 0,
  });

  Future<WrappedWallet> getCreatedWallet({
    required String path,
    required String password,
    required int wordCount,
    required String seedOffset,
    required int network,
  });

  Future<WrappedWallet> getRestoredWallet({
    required String walletId,
    required String path,
    required String password,
    required String mnemonic,
    required String seedOffset,
    required int network,
    int height = 0,
  });

  Future<WrappedWallet> getRestoredFromViewKeyWallet({
    required String walletId,
    required String path,
    required String password,
    required String address,
    required String privateViewKey,
    required int network,
    int height = 0,
  });

  Future<String> getTxKey(WrappedWallet wallet, String txid);

  Future<String> signMessage(
    WrappedWallet wallet, {
    required String message,
    required String address,
  });

  Future<bool> verifyMessage(
    WrappedWallet wallet, {
    required String message,
    required String address,
    required String signature,
  });

  Future<void> save(WrappedWallet wallet);

  Future<String> getPublicViewKey(WrappedWallet wallet);
  Future<String> getPrivateViewKey(WrappedWallet wallet);
  Future<String> getPublicSpendKey(WrappedWallet wallet);
  Future<String> getPrivateSpendKey(WrappedWallet wallet);

  Future<({int syncHeight, int nodeHeight})> getSyncHeights(
    WrappedWallet wallet,
  );
  Future<void> startSyncing(WrappedWallet wallet);
  Future<void> stopSyncing(WrappedWallet wallet);

  void startAutoSaving(WrappedWallet wallet);
  void stopAutoSaving(WrappedWallet wallet);

  bool hasListeners(WrappedWallet wallet);
  void addListener(WrappedWallet wallet, CsWalletListener listener);
  Future<void> startListeners(WrappedWallet wallet);
  Future<void> stopListeners(WrappedWallet wallet);

  Future<void> rescanBlockchain(WrappedWallet wallet);
  Future<bool> isConnectedToDaemon(WrappedWallet wallet);

  Future<int> getRefreshFromBlockHeight(WrappedWallet wallet);
  Future<void> setRefreshFromBlockHeight(WrappedWallet wallet, int height);

  Future<void> connect(
    WrappedWallet wallet, {
    required String daemonAddress,
    required bool trusted,
    String? daemonUsername,
    String? daemonPassword,
    bool useSSL = false,
    bool isLightWallet = false,
    String? socksProxyAddress,
  });

  Future<List<String>> getAllTxids(
    WrappedWallet wallet, {
    bool refresh = false,
  });

  Future<BigInt> getBalance(WrappedWallet wallet, {int accountIndex = 0});
  @override
  Future<BigInt> getUnlockedBalance(
    WrappedWallet wallet, {
    int accountIndex = 0,
  });

  Future<List<CsTransaction>> getTxs(
    WrappedWallet wallet, {
    required Set<String> txids,
    bool refresh = false,
  });

  Future<void> freezeOutput(WrappedWallet wallet, String keyImage);
  Future<void> thawOutput(WrappedWallet wallet, String keyImage);

  List<String> getMoneroWordList(String language);

  int getHeightByDate(DateTime date);

  bool validateAddress(String address, int network);

  Future<String> getSeed(WrappedWallet wallet);

  Future<void> close(WrappedWallet wallet, {bool save = false});
}

// forwarding class
final class CsWalletListener {
  CsWalletListener({
    this.onSyncingUpdate,
    this.onNewBlock,
    this.onBalancesChanged,
    this.onError,
  });

  /// Called when the wallet sync progress is updated.
  ///
  /// Parameters:
  /// - [syncHeight]: The current syncing height of the wallet.
  /// - [nodeHeight]: The height of the blockchain on the connected node.
  /// - [message]: An optional message that may provide additional context.
  final void Function({
    required int syncHeight,
    required int nodeHeight,
    String? message,
  })?
  onSyncingUpdate;

  /// Called when the daemon’s chain height changes, indicating new blocks.
  ///
  /// Parameters:
  /// - [height]: The new height of the blockchain.
  final void Function(int height)? onNewBlock;

  /// Called when the wallet balance or unlocked balance updates.
  ///
  /// Parameters:
  /// - [newBalance]: The updated total wallet balance in atomic units.
  /// - [newUnlockedBalance]: The updated unlocked balance in atomic units.
  final void Function({
    required BigInt newBalance,
    required BigInt newUnlockedBalance,
  })?
  onBalancesChanged;

  /// Called when an error occurs during synchronization/polling.
  ///
  /// Parameters:
  /// - [error]: The error object describing what went wrong.
  /// - [stackTrace]: The stack trace at the point where the error occurred.
  final void Function(Object? error, StackTrace? stackTrace)? onError;
}

// stupid
final class CsPendingTransaction {
  /// should only ever be lib_monero.PendingTransaction but we can't strongly
  /// type that because we cannot conditionally import in dart so now we have
  /// this hack yay
  final Object value;

  // stupid duplicates
  final BigInt amount, fee;

  /// One hash per transaction in the pending payment.
  final List<String> txids;

  final int accountIndex;
  CsPendingTransaction(
    this.value,
    this.amount,
    this.fee,
    List<String> txids, {
    this.accountIndex = -1,
  }) : txids = List.unmodifiable(txids);
}

// forwarding class
final class CsTransaction {
  final bool isFailed;
  final bool isPoolPending;
  final List<CsRecipient> transfers;

  CsTransaction({
    this.isFailed = false,
    this.isPoolPending = false,
    this.transfers = const [],
    required this.displayLabel,
    required this.description,
    required this.fee,
    required this.confirmations,
    required this.blockHeight,
    required this.accountIndex,
    required this.addressIndexes,
    required this.paymentId,
    required this.amount,
    required this.isSpend,
    required this.hash,
    required this.key,
    required this.timeStamp,
    required this.minConfirms,
    this.salviumData,
  }) {
    if (fee.isNegative) throw Exception("negative fee");
    if (confirmations.isNegative) throw Exception("negative confirmations");
    if (accountIndex.isNegative) throw Exception("negative accountIndex");
    if (amount.isNegative) throw Exception("negative amount");
  }

  /// A label to display for the transaction, providing a human-readable identifier.
  final String displayLabel;

  /// A description of the transaction, providing additional context or details.
  final String description;

  /// The transaction fee in atomic units.
  final BigInt fee;

  /// The number of confirmations this transaction has received.
  final int confirmations;

  /// The block height at which this transaction was included.
  final int blockHeight;

  /// A set of indexes corresponding to addresses associated with this transaction.
  final Set<int> addressIndexes;

  /// The index of the account associated with this transaction.
  final int accountIndex;

  /// An optional payment identifier, used to associate this transaction with a payment.
  final String paymentId;

  /// The amount of funds transferred in this transaction, represented in atomic units.
  final BigInt amount;

  /// Flag indicating whether this transaction is a spend transaction.
  final bool isSpend;

  /// The timestamp of when this transaction was created or recorded.
  final DateTime timeStamp;

  /// The unique hash of this transaction (txid).
  final String hash;

  /// A key used to prove a transaction was made and relayed and to verify its details.
  final String key;

  /// The minimum number of confirmations required for this transaction.
  final int minConfirms;

  /// Flag indicating whether the transaction is confirmed.
  bool get isConfirmed => !isPending;

  /// Flag indicating whether the transaction is pending (i.e., not yet confirmed).
  bool get isPending => confirmations < minConfirms;

  final ({int type, String typeDisplay, String asset})? salviumData;
}

// forwarding class
final class CsRecipient {
  final String address;
  final BigInt amount;

  CsRecipient(this.address, this.amount);
}

// forwarding class
final class CsOutput {
  /// Creates an [CsOutput] with the specified Monero transaction details. NOTE:
  /// No validation of any properties (besides a negative [value] or [vout],
  /// and a non empty [keyImage]) occurs here.
  ///
  /// [address] is the receiving Monero address.
  /// [hash] is the transaction hash of the output.
  /// [keyImage] is the unique identifier of the output.
  /// [value] represents the amount of Monero in atomic units.
  /// [isFrozen] indicates if the output is currently frozen.
  /// [isUnlocked] shows if the output is available for spending.
  /// [height] is the blockchain height at which the output was created.
  /// [spentHeight] is the blockchain height at which the output was spent,
  /// or `null` if it is unspent.
  /// [vout] represents the output index within the transaction.
  /// [spent] indicates if the output has been spent.
  /// [coinbase] identifies if the output is from a coinbase transaction.
  final int accountIndex;
  final int addressIndex;

  CsOutput({
    this.accountIndex = -1,
    this.addressIndex = -1,
    required this.address,
    required this.hash,
    required this.keyImage,
    required this.value,
    required this.isFrozen,
    required this.isUnlocked,
    required this.height,
    required this.spentHeight,
    required this.vout,
    required this.spent,
    required this.coinbase,
  }) : assert(!value.isNegative && !vout.isNegative && keyImage.isNotEmpty);

  /// The receiving Monero address.
  final String address;

  /// The hash of the transaction in which this output was created.
  final String hash;

  /// The value of the output, in atomic units.
  final BigInt value;

  /// A unique identifier for this output.
  /// See https://monero.stackexchange.com/questions/2883/what-is-a-key-image
  final String keyImage;

  /// Whether this output is frozen, preventing it from being spent.
  final bool isFrozen;

  /// Whether this output is unlocked and available for spending.
  final bool isUnlocked;

  /// The blockchain height where this output was created.
  final int height;

  /// The blockchain height where this output was spent, or `null` if unspent.
  final int? spentHeight;

  /// The output index within the transaction.
  final int vout;

  /// Whether this output has already been spent.
  final bool spent;

  /// Whether this output originates from a coinbase transaction.
  final bool coinbase;

  /// Returns a copy of this [Output] instance, with the [isFrozen] status
  /// updated.
  CsOutput copyWithFrozen(bool isFrozen) => CsOutput(
    accountIndex: accountIndex,
    addressIndex: addressIndex,
    address: address,
    hash: hash,
    keyImage: keyImage,
    value: value,
    isFrozen: isFrozen,
    isUnlocked: isUnlocked,
    height: height,
    spentHeight: spentHeight,
    vout: vout,
    spent: spent,
    coinbase: coinbase,
  );
}
