import 'package:coinlib_flutter/coinlib_flutter.dart' as coinlib;
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/balance.dart';
import 'package:stackwallet/models/input.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/utxo.dart';
import 'package:stackwallet/services/bip39_migration.dart';
import 'package:stackwallet/services/wallets.dart';
import 'package:stackwallet/utilities/amount/amount.dart';
import 'package:stackwallet/utilities/enums/derive_path_type_enum.dart';
import 'package:stackwallet/utilities/flutter_secure_storage_interface.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/models/tx_data.dart';
import 'package:stackwallet/wallets/wallet/impl/bitcoin_wallet.dart';
import 'package:stackwallet/wallets/wallet/impl/ecash_wallet.dart';
import 'package:stackwallet/wallets/wallet/impl/ethereum_wallet.dart';
import 'package:stackwallet/wallets/wallet/intermediate/bip39_hd_wallet.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';

import '../support/isar_test_utils.dart';
import '../support/offline_wallets.dart';

const _mnemonic =
    'abandon abandon abandon abandon abandon abandon abandon abandon abandon '
    'abandon abandon about';
const _cafeNfc = 'café';
const _cafeNfkd = 'café';

// Stand-ins for a wallet already in the database that record what they
// would send instead of reaching the network.
class _Bitcoin extends BitcoinWallet {
  _Bitcoin(this.walletId) : super(CryptoCurrencyNetwork.main) {
    mainDB = MainDB.instance;
  }
  @override
  final String walletId;
  final sent = <TxData>[];
  @override
  Future<TxData> prepareSend({required TxData txData}) async {
    sent.add(txData);
    return txData;
  }
}

class _Ecash extends EcashWallet {
  _Ecash(this.walletId) : super(CryptoCurrencyNetwork.main) {
    mainDB = MainDB.instance;
  }
  @override
  final String walletId;
  final sent = <TxData>[];
  @override
  Future<TxData> prepareSend({required TxData txData}) async {
    sent.add(txData);
    return txData;
  }
}

class _Ethereum extends EthereumWallet {
  _Ethereum(this.walletId, this.fee) : super(CryptoCurrencyNetwork.main) {
    mainDB = MainDB.instance;
  }
  @override
  final String walletId;
  final Amount fee;
  final sent = <TxData>[];
  @override
  Future<TxData> prepareSend({required TxData txData}) async {
    sent.add(txData);
    return txData.copyWith(fee: fee);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('old Stack paths', () {
    expect(oldStackDerivationPrefixes(Ecash(CryptoCurrencyNetwork.main)), [
      "m/44'/145'",
    ]);
    for (final coin in [
      Bitcoin(CryptoCurrencyNetwork.main),
      Bitcoincash(CryptoCurrencyNetwork.main),
      Firo(CryptoCurrencyNetwork.main),
    ]) {
      expect(oldStackDerivationPrefixes(coin), isEmpty, reason: coin.ticker);
    }
  });

  test('partner names do not collide', () {
    expect(
      bip39MigrationPartnerName(name: 'Savings', standard: true, taken: []),
      'Savings (standard)',
    );
    expect(
      bip39MigrationPartnerName(
        name: 'Savings',
        standard: false,
        taken: ['Savings (old Stack)', 'Savings (old Stack) 2'],
      ),
      'Savings (old Stack) 3',
    );
  });

  group('with wallets', () {
    late FakeSecureStorage storage;

    setUpAll(() async {
      await initializeTestIsar();
      await coinlib.loadCoinlib();
    });
    setUp(() async {
      await openTestMainDB('bip39_migration');
      storage = FakeSecureStorage();
    });

    Future<Wallet> make(
      CryptoCurrency coin,
      String passphrase, {
      required bool standard,
      String name = 'w',
    }) => createOfflineWallet(
      info: standard
          ? WalletInfo.createNew(coin: coin, name: name)
          : oldStackWalletInfo(coin, name: name),
      storage: storage,
      mnemonic: _mnemonic,
      passphrase: passphrase,
    );

    Future<void> setBalance(Wallet wallet, int raw, int digits) async {
      final amount = Amount(rawValue: BigInt.from(raw), fractionDigits: digits);
      await wallet.info.updateBalance(
        newBalance: Balance(
          total: amount,
          spendable: amount,
          blockedTotal: Amount.zeroWith(fractionDigits: digits),
          pendingSpendable: Amount.zeroWith(fractionDigits: digits),
        ),
        isar: MainDB.instance.isar,
      );
    }

    test('nothing to do for an ASCII passphrase', () async {
      for (final standard in [true, false]) {
        final wallet = await make(
          Bitcoin(CryptoCurrencyNetwork.main),
          'TREZOR',
          standard: standard,
          name: '$standard',
        );
        expect((await bip39MigrationStatus(wallet)).hasWork, isFalse);
      }
    });

    test('nothing to do for coins without BIP39 passphrase seeds', () async {
      final wallet = await make(
        Solana(CryptoCurrencyNetwork.main),
        '',
        standard: false,
      );
      expect(walletSupportsBip39Migration(wallet), isFalse);
      expect((await bip39MigrationStatus(wallet)).hasWork, isFalse);
    });

    for (final standard in [false, true]) {
      test('a ${standard ? 'standard' : 'old Stack'} wallet gets a partner '
          'on the other derivation', () async {
        final coin = Bitcoin(CryptoCurrencyNetwork.main);
        final wallet = await make(coin, _cafeNfc, standard: standard);
        final before = await bip39MigrationStatus(wallet);
        expect(before.passphraseChanges, isTrue);
        expect(before.usesStandardPassphrase, standard);
        expect(before.partnerWalletId, isNull);

        final partner = await addBip39MigrationPartner(
          wallet: wallet,
          wallets: Wallets.sharedInstance,
        );
        expect(partner.info.usesNfkdBip39Passphrase, !standard);
        expect(partner.info.name, standard ? 'w (old Stack)' : 'w (standard)');
        expect(
          partner.info.otherData[WalletInfoKeys.bip39MigrationPartner],
          wallet.walletId,
        );
        expect(Wallets.sharedInstance.getWallet(partner.walletId), partner);
        expect(
          (await bip39MigrationStatus(wallet)).partnerWalletId,
          partner.walletId,
        );
        expect(
          (await bip39MigrationStatus(partner)).partnerWalletId,
          wallet.walletId,
        );

        // The partner holds the other seed: standard is the old derivation
        // of the NFKD passphrase.
        final reference = await make(
          coin,
          standard ? _cafeNfc : _cafeNfkd,
          standard: false,
          name: 'reference',
        );
        expect(
          (await partner.getCurrentReceivingAddress())!.value,
          (await reference.getCurrentReceivingAddress())!.value,
        );
        expect(
          (await partner.getCurrentReceivingAddress())!.value,
          isNot((await wallet.getCurrentReceivingAddress())!.value),
        );
      });
    }

    test('moving sends the whole balance to the standard wallet', () async {
      final coin = Bitcoin(CryptoCurrencyNetwork.main);
      final old = await make(coin, _cafeNfc, standard: false);
      final standard = await addBip39MigrationPartner(
        wallet: old,
        wallets: Wallets.sharedInstance,
      );
      await setBalance(old, 123456, coin.fractionDigits);

      final source = _Bitcoin(old.walletId);
      expect(
        bip39MigrationBalances(source).single.$1,
        Bip39MigrationBalance.main,
      );
      await prepareBip39MigrationMove(
        source: source,
        destination: standard,
        kind: Bip39MigrationBalance.main,
      );
      final recipient = source.sent.single.recipients!.single;
      expect(
        recipient.address,
        (await standard.getCurrentReceivingAddress())!.value,
      );
      expect(recipient.amount.raw, BigInt.from(123456));
      expect(source.sent.single.utxos, isNull);
    });

    test('Ethereum leaves room for the fee', () async {
      final coin = Ethereum(CryptoCurrencyNetwork.main);
      final old = await make(coin, _cafeNfc, standard: false);
      final standard = await addBip39MigrationPartner(
        wallet: old,
        wallets: Wallets.sharedInstance,
      );
      final wei = BigInt.from(10).pow(18);
      final amount = Amount(rawValue: wei, fractionDigits: 18);
      await old.info.updateBalance(
        newBalance: Balance(
          total: amount,
          spendable: amount,
          blockedTotal: Amount.zeroWith(fractionDigits: 18),
          pendingSpendable: Amount.zeroWith(fractionDigits: 18),
        ),
        isar: MainDB.instance.isar,
      );
      final fee = Amount(rawValue: BigInt.from(21000 * 30), fractionDigits: 18);

      final source = _Ethereum(old.walletId, fee);
      await prepareBip39MigrationMove(
        source: source,
        destination: standard,
        kind: Bip39MigrationBalance.main,
      );
      expect(source.sent, hasLength(2));
      expect(source.sent.first.recipients!.single.amount.raw, wei);
      expect(source.sent.last.recipients!.single.amount.raw, wei - fee.raw);
      expect(
        source.sent.last.recipients!.single.address,
        (await standard.getCurrentReceivingAddress())!.value,
      );
    });

    test('eCash outputs on the old Stack path are found and swept', () async {
      final coin = Ecash(CryptoCurrencyNetwork.main);
      final wallet = await make(coin, '', standard: false);
      final isar = MainDB.instance.isar;
      await wallet.info.updateCachedChainHeight(newHeight: 1000, isar: isar);

      final current = (await wallet.getCurrentReceivingAddress())!;
      expect(current.derivationPath!.value, startsWith("m/44'/899'"));
      final old = await (wallet as Bip39HDWallet).generateNextReceivingAddress(
        derivePathType: DerivePathType.bip44,
      );
      expect(old.derivationPath!.value, startsWith("m/44'/145'"));
      await MainDB.instance.putAddress(old);

      UTXO utxo(
        String txid,
        String address, {
        bool blocked = false,
        bool used = false,
      }) => UTXO(
        walletId: wallet.walletId,
        txid: txid,
        vout: 0,
        value: 50000,
        name: '',
        isBlocked: blocked,
        blockedReason: null,
        isCoinbase: false,
        blockHash: null,
        blockHeight: 900,
        blockTime: null,
        address: address,
        used: used,
      );
      final swept = utxo('aa', old.value);
      await isar.writeTxn(
        () => isar.utxos.putAll([
          swept,
          utxo('bb', current.value),
          utxo('cc', old.value, blocked: true),
          utxo('dd', old.value, used: true),
        ]),
      );

      final status = await bip39MigrationStatus(wallet);
      expect(status.passphraseChanges, isFalse);
      expect(status.oldPathUtxos.map((e) => e.txid), ['aa']);
      expect(status.hasWork, isTrue);

      final sweeper = _Ecash(wallet.walletId);
      await prepareOldPathSweep(wallet: sweeper, utxos: status.oldPathUtxos);
      final txData = sweeper.sent.single;
      expect(txData.recipients!.single.address, current.value);
      expect(txData.recipients!.single.amount.raw, BigInt.from(50000));
      expect(txData.utxos!.map((e) => (e as StandardInput).utxo.txid), ['aa']);
    });
  });
}
