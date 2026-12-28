import 'dart:convert';

import 'package:isar_community/isar.dart';

import '../models/input.dart';
import '../models/isar/models/blockchain_data/utxo.dart';
import '../utilities/amount/amount.dart';
import '../utilities/bip39_passphrase.dart';
import '../utilities/enums/fee_rate_type_enum.dart';
import '../wallets/crypto_currency/crypto_currency.dart';
import '../wallets/isar/models/wallet_info.dart';
import '../wallets/models/tx_data.dart';
import '../wallets/wallet/impl/ethereum_wallet.dart';
import '../wallets/wallet/impl/firo_wallet.dart';
import '../wallets/wallet/intermediate/bip39_hd_wallet.dart';
import '../wallets/wallet/wallet.dart';
import '../wallets/wallet/wallet_mixin_interfaces/mnemonic_interface.dart';
import '../wallets/wallet/wallet_mixin_interfaces/mweb_interface.dart';
import '../wallets/wallet/wallet_mixin_interfaces/spark_interface.dart';
import 'wallets.dart';

/// Moves funds that older Stack Wallet versions put where other wallets
/// restoring the same phrase don't look:
///
/// - Passphrase: BIP39 seeds from a passphrase that NFKD changes. See
///   bip39SeedPassphrase. The two derivations are different seeds, so the
///   funds move between two wallets with the same phrase, one of them added
///   by [addBip39MigrationPartner].
/// - Old paths: addresses on a derivation path Stack Wallet no longer gives
///   out. See [oldStackDerivationPrefixes]. Same seed, so the funds move
///   within the wallet.
///
/// Nothing is sent without the user confirming the transaction.

/// Derivation path prefixes where an older Stack Wallet gave out addresses
/// that wallets restoring the same phrase elsewhere don't scan. The wallet
/// still scans and spends them.
List<String> oldStackDerivationPrefixes(CryptoCurrency coin) {
  // Until 2023-04-17 (8b76ef4f3) eCash used m/44'/145', the Bitcoin Cash
  // path. It now uses 899', as Electrum ABC does.
  if (coin is Ecash && coin.network == CryptoCurrencyNetwork.main) {
    return const ["m/44'/145'"];
  }
  return const [];
}

/// Whether [wallet] derives keys from a BIP39 seed with the passphrase, so
/// that the migration can apply to it.
bool walletSupportsBip39Migration(Wallet wallet) =>
    (wallet is Bip39HDWallet || wallet is EthereumWallet) &&
    !wallet.info.isViewOnly;

class Bip39MigrationStatus {
  const Bip39MigrationStatus({
    required this.passphraseChanges,
    required this.usesStandardPassphrase,
    required this.partnerWalletId,
    required this.oldPathUtxos,
  });

  static const none = Bip39MigrationStatus(
    passphraseChanges: false,
    usesStandardPassphrase: true,
    partnerWalletId: null,
    oldPathUtxos: [],
  );

  /// The passphrase gives different seeds under the old and the standard
  /// derivation.
  final bool passphraseChanges;

  /// This wallet derives the standard way.
  final bool usesStandardPassphrase;

  /// The wallet with the same phrase under the other derivation, if one was
  /// added and still exists.
  final String? partnerWalletId;

  /// Spendable outputs on [oldStackDerivationPrefixes] paths.
  final List<UTXO> oldPathUtxos;

  BigInt get oldPathValue =>
      oldPathUtxos.fold(BigInt.zero, (sum, u) => sum + BigInt.from(u.value));

  bool get hasWork => passphraseChanges || oldPathUtxos.isNotEmpty;
}

Future<Bip39MigrationStatus> bip39MigrationStatus(Wallet wallet) async {
  if (!walletSupportsBip39Migration(wallet)) return Bip39MigrationStatus.none;

  final passphrase = await (wallet as MnemonicInterface)
      .getMnemonicPassphrase();
  final passphraseChanges = bip39PassphraseChangesUnderNfkd(passphrase);

  String? partner;
  if (passphraseChanges) {
    final id =
        wallet.info.otherData[WalletInfoKeys.bip39MigrationPartner] as String?;
    if (id != null &&
        await wallet.mainDB.isar.walletInfo.getByWalletId(id) != null) {
      partner = id;
    }
  }

  return Bip39MigrationStatus(
    passphraseChanges: passphraseChanges,
    usesStandardPassphrase: wallet.info.usesNfkdBip39Passphrase,
    partnerWalletId: partner,
    oldPathUtxos: await _oldPathUtxos(wallet),
  );
}

Future<List<UTXO>> _oldPathUtxos(Wallet wallet) async {
  final prefixes = oldStackDerivationPrefixes(wallet.cryptoCurrency);
  if (prefixes.isEmpty) return const [];

  final coin = wallet.cryptoCurrency;
  final height = wallet.info.cachedChainHeight;
  final utxos = await wallet.mainDB.getUTXOs(wallet.walletId).findAll();
  final result = <UTXO>[];
  for (final utxo in utxos) {
    if (utxo.isBlocked ||
        utxo.used == true ||
        utxo.address == null ||
        !utxo.isConfirmed(height, coin.minConfirms, coin.minCoinbaseConfirms)) {
      continue;
    }
    final address = await wallet.mainDB.getAddress(
      wallet.walletId,
      utxo.address!,
    );
    final path = address?.derivationPath?.value;
    if (path != null && prefixes.any(path.startsWith)) result.add(utxo);
  }
  return result;
}

/// Name for the wallet added beside [name], unique among [taken].
String bip39MigrationPartnerName({
  required String name,
  required bool standard,
  required Iterable<String> taken,
}) {
  final base = "$name (${standard ? "standard" : "old Stack"})";
  final names = taken.toSet();
  if (!names.contains(base)) return base;
  for (var i = 2; ; i++) {
    final candidate = "$base $i";
    if (!names.contains(candidate)) return candidate;
  }
}

/// Adds a wallet with [wallet]'s phrase and passphrase under the other
/// passphrase derivation, links the two, and puts it in [wallets]. The
/// caller should then start `recover(isRescan: false)` on it to find its
/// history.
Future<Wallet> addBip39MigrationPartner({
  required Wallet wallet,
  required Wallets wallets,
}) async {
  final mnemonicWallet = wallet as MnemonicInterface;
  final standard = !wallet.info.usesNfkdBip39Passphrase;
  final isar = wallet.mainDB.isar;

  final info = WalletInfo.createNew(
    coin: wallet.cryptoCurrency,
    name: bip39MigrationPartnerName(
      name: wallet.info.name,
      standard: standard,
      taken: (await isar.walletInfo.where().findAll()).map((e) => e.name),
    ),
    restoreHeight: wallet.info.restoreHeight,
    otherDataJsonString: jsonEncode({
      WalletInfoKeys.bip39PassphraseNfkd: standard,
      WalletInfoKeys.bip39MigrationPartner: wallet.walletId,
    }),
  );

  final partner = await Wallet.create(
    walletInfo: info,
    mainDB: wallet.mainDB,
    secureStorageInterface: wallet.secureStorageInterface,
    nodeService: wallet.nodeService,
    prefs: wallet.prefs,
    mnemonic: await mnemonicWallet.getMnemonic(),
    mnemonicPassphrase: await mnemonicWallet.getMnemonicPassphrase(),
  );
  await partner.init();
  await partner.info.setMnemonicVerified(isar: isar);
  if (wallet.info.isDuressVisible) {
    await partner.info.updateDuressVisibilityStatus(
      isDuressVisible: true,
      isar: isar,
    );
  }
  await wallet.info.updateOtherData(
    newEntries: {WalletInfoKeys.bip39MigrationPartner: partner.walletId},
    isar: isar,
  );
  wallets.addWallet(partner);
  return partner;
}

/// A balance the migration can move in one transaction.
enum Bip39MigrationBalance {
  /// The wallet's main balance: transparent for Firo, base layer for
  /// Litecoin.
  main,

  /// Firo Spark.
  spark,

  /// Litecoin MWEB.
  mweb,
}

/// The balances of [info] that have something to move, with the amounts.
List<(Bip39MigrationBalance, Amount)> bip39MigrationBalances(Wallet source) {
  final info = source.info;
  return [
    (Bip39MigrationBalance.main, info.cachedBalance.spendable),
    if (source is FiroWallet)
      (Bip39MigrationBalance.spark, info.cachedBalanceTertiary.spendable),
    if (source is MwebInterface && info.isMwebEnabled)
      (Bip39MigrationBalance.mweb, info.cachedBalanceSecondary.spendable),
  ].where((e) => e.$2.raw > BigInt.zero).toList();
}

/// Prepares a transaction moving all of [kind] from [source], the wallet on
/// the old passphrase derivation, to [destination]. Spark goes to Spark and
/// MWEB to MWEB where the destination has an address for it.
Future<TxData> prepareBip39MigrationMove({
  required Wallet source,
  required Wallet destination,
  required Bip39MigrationBalance kind,
}) async {
  final amount = bip39MigrationBalances(source)
      .firstWhere(
        (e) => e.$1 == kind,
        orElse: () => throw Exception("Nothing to move"),
      )
      .$2;
  final coin = source.cryptoCurrency;

  TxRecipient recipient(String address, Amount amount) => TxRecipient(
    address: address,
    amount: amount,
    isChange: false,
    addressType: coin.getAddressType(address)!,
  );

  switch (kind) {
    case Bip39MigrationBalance.main:
      final to = (await destination.getCurrentReceivingAddress())!.value;
      TxData txData(Amount amount) => TxData(
        recipients: [recipient(to, amount)],
        feeRateType: FeeRateType.average,
      );
      if (source is EthereumWallet) {
        // Ethereum takes the fee on top of the amount, so a full balance
        // send needs the fee taken off first.
        final quote = await source.prepareSend(txData: txData(amount));
        final rest = amount - quote.fee!;
        if (rest.raw <= BigInt.zero) {
          throw Exception("The balance does not cover the fee");
        }
        return source.prepareSend(txData: txData(rest));
      }
      // An amount equal to the spendable balance is a send all, which takes
      // the fee from the amount.
      return source.prepareSend(txData: txData(amount));

    case Bip39MigrationBalance.spark:
      final to = await (destination as SparkInterface)
          .getCurrentReceivingSparkAddress();
      if (to == null) throw Exception("No Spark address to move to");
      // Spending every Spark coin takes the fee from the amount.
      return (source as SparkInterface).prepareSendSpark(
        txData: TxData(
          sparkRecipients: [
            (address: to.value, amount: amount, memo: "", isChange: false),
          ],
        ),
      );

    case Bip39MigrationBalance.mweb:
      final mweb =
          destination is MwebInterface && destination.info.isMwebEnabled
          ? await destination.getCurrentReceivingMwebAddress()
          : null;
      final to =
          mweb?.value ??
          (await destination.getCurrentReceivingAddress())!.value;
      return (source as MwebInterface).prepareSendMweb(
        txData: TxData(
          recipients: [recipient(to, amount)],
          feeRateType: FeeRateType.average,
        ),
      );
  }
}

/// Prepares a transaction moving [utxos], which sit on old Stack Wallet
/// paths, to [wallet]'s current receiving address.
Future<TxData> prepareOldPathSweep({
  required Wallet wallet,
  required List<UTXO> utxos,
}) async {
  if (utxos.isEmpty) throw Exception("Nothing to move");
  final to = (await wallet.getCurrentReceivingAddress())!.value;
  final prefixes = oldStackDerivationPrefixes(wallet.cryptoCurrency);
  final toPath = (await wallet.mainDB.getAddress(
    wallet.walletId,
    to,
  ))?.derivationPath?.value;
  if (toPath == null || prefixes.any(toPath.startsWith)) {
    throw Exception("No current receiving address to move to");
  }

  final total = utxos.fold(BigInt.zero, (s, u) => s + BigInt.from(u.value));
  // Spending exactly the selected outputs is a send all, which takes the fee
  // from the amount and leaves no change.
  return wallet.prepareSend(
    txData: TxData(
      recipients: [
        TxRecipient(
          address: to,
          amount: Amount(
            rawValue: total,
            fractionDigits: wallet.cryptoCurrency.fractionDigits,
          ),
          isChange: false,
          addressType: wallet.cryptoCurrency.getAddressType(to)!,
        ),
      ],
      feeRateType: FeeRateType.average,
      utxos: utxos.map(StandardInput.new).toSet(),
    ),
  );
}
