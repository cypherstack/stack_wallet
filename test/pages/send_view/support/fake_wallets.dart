import 'dart:async';
import 'dart:typed_data';

import 'package:stackwallet/models/balance.dart';
import 'package:stackwallet/models/isar/models/ethereum/eth_contract.dart';
import 'package:stackwallet/models/isar/models/solana/sol_contract.dart';
import 'package:stackwallet/models/paymint/fee_object_model.dart';
import 'package:stackwallet/models/slatepack_models.dart';
import 'package:stackwallet/services/spark_names_service.dart';
import 'package:stackwallet/utilities/amount/amount.dart';
import 'package:stackwallet/utilities/enums/slatepack_method.dart';
import 'package:stackwallet/utilities/slatepack_terms.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/crypto_currency/intermediate/cryptonote_currency.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/models/tx_data.dart';
import 'package:stackwallet/wallets/wallet/impl/bitcoin_wallet.dart';
import 'package:stackwallet/wallets/wallet/impl/cardano_wallet.dart';
import 'package:stackwallet/wallets/wallet/impl/epiccash_wallet.dart';
import 'package:stackwallet/wallets/wallet/impl/ethereum_wallet.dart';
import 'package:stackwallet/wallets/wallet/impl/firo_wallet.dart';
import 'package:stackwallet/wallets/wallet/impl/monero_wallet.dart';
import 'package:stackwallet/wallets/wallet/impl/namecoin_wallet.dart';
import 'package:stackwallet/wallets/wallet/impl/mimblewimblecoin_wallet.dart';
import 'package:stackwallet/wallets/wallet/impl/solana_wallet.dart';
import 'package:stackwallet/wallets/wallet/impl/stellar_wallet.dart';
import 'package:stackwallet/wallets/wallet/impl/sub_wallets/eth_token_wallet.dart';
import 'package:stackwallet/wallets/wallet/impl/sub_wallets/solana_token_wallet.dart';
import 'package:stackwallet/wallets/wallet/impl/wownero_wallet.dart';
import 'package:stackwallet/wallets/wallet/impl/zcash_wallet.dart';
import 'package:stackwallet/wallets/wallet/wallet_mixin_interfaces/accounts_interface.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';
import 'package:stackwallet/wl_gen/interfaces/lib_spark_interface.dart';

/// A wallet answering what the send views read. It records the fee requests
/// and the prepared send.
abstract class FakeWallet<T extends CryptoCurrency> {
  FakeWallet(this.cryptoCurrency, [this.feeRates]);

  final T cryptoCurrency;

  /// Scaled by [feeRateFactor].
  FeeObject? feeRates;
  int feeRateFactor = 1;

  int feeEstimates = 0;
  final feeEstimateAmounts = <Amount>[];
  Object? feeError;
  int feeRateFetches = 0;
  int failingFeeRateFetches = 0;
  Completer<void>? holdFeeRateFetches;
  TxData? prepared;

  String get walletId => cryptoCurrency.identifier;

  late final WalletInfo info = TestWalletInfo(walletId, cryptoCurrency);

  bool get supportsMultiRecipient => false;

  bool get hasFunds => info.cachedBalance.spendable.raw > BigInt.zero;

  /// In the coin's smallest unit. The fee rate itself unless a fake overrides
  /// it.
  BigInt rawFee(Amount amount, BigInt feeRate) => feeRate;

  Future<FeeObject> get fees => recordFeeRateFetch(
    FeeObject(
      numberOfBlocksFast: feeRates!.numberOfBlocksFast,
      numberOfBlocksAverage: feeRates!.numberOfBlocksAverage,
      numberOfBlocksSlow: feeRates!.numberOfBlocksSlow,
      fast: feeRates!.fast * BigInt.from(feeRateFactor),
      medium: feeRates!.medium * BigInt.from(feeRateFactor),
      slow: feeRates!.slow * BigInt.from(feeRateFactor),
    ),
  );

  Future<Amount> estimateFeeFor(Amount amount, BigInt feeRate) {
    feeEstimateAmounts.add(amount);
    return recordFeeEstimate(
      Amount(
        rawValue: rawFee(amount, feeRate),
        fractionDigits: cryptoCurrency.fractionDigits,
      ),
    );
  }

  Future<Amount> recordFeeEstimate(Amount fee) async {
    feeEstimates++;
    if (feeError != null) throw feeError!;
    return fee;
  }

  Future<R> recordFeeRateFetch<R>(R rates) async {
    final fails = ++feeRateFetches <= failingFeeRateFetches;
    await holdFeeRateFetches?.future;
    if (fails) throw Exception("node down");
    return rates;
  }

  Future<TxData> prepareSend({required TxData txData}) async {
    prepared = txData;
    return txData.copyWith(
      fee: Amount(
        rawValue: BigInt.from(1000),
        fractionDigits: cryptoCurrency.fractionDigits,
      ),
    );
  }

  Future<void> cancelSend({required TxData txData}) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Rates in sats per kB, as the UTXO wallets give them.
final testFees = FeeObject(
  numberOfBlocksFast: 1,
  numberOfBlocksAverage: 3,
  numberOfBlocksSlow: 6,
  fast: BigInt.from(30000),
  medium: BigInt.from(20000),
  slow: BigInt.from(10000),
);

FeeObject _feeRates(int slow, int medium, int fast) => FeeObject(
  numberOfBlocksFast: 1,
  numberOfBlocksAverage: 1,
  numberOfBlocksSlow: 1,
  fast: BigInt.from(fast),
  medium: BigInt.from(medium),
  slow: BigInt.from(slow),
);

class TestWalletInfo extends WalletInfo {
  TestWalletInfo(String walletId, this._coin)
    : super(
        walletId: walletId,
        name: "${_coin.prettyName} test wallet",
        mainAddressType: _coin.defaultAddressType,
        coinName: _coin.identifier,
      );

  final CryptoCurrency _coin;

  // Desktop send takes its coin from the wallet info.
  @override
  CryptoCurrency get coin => _coin;

  Balance? balance;

  @override
  Balance get cachedBalance => balance ?? Balance.zeroFor(currency: _coin);
}

Balance testBalance(String spendable, int fractionDigits) {
  final amount = Amount.tryParseCanonicalAmount(
    spendable,
    fractionDigits: fractionDigits,
  )!;
  final zero = Amount.zeroWith(fractionDigits: fractionDigits);
  return Balance(
    total: amount,
    spendable: amount,
    blockedTotal: zero,
    pendingSpendable: zero,
  );
}

const btcAddress = "bc1qu58svs9983e2vuyqh7gq7ratf8k5qehz5k0cn5";
const otherBtcAddress = "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4";
const ethAddress = "0x2744ea5ac9b11cb5e3cd63d3a88e858336aeddc2";
const solAddress = "9WzDXwBbmkg8ZTbNMqUxvQRAyrZzDsGYdLVL9zYtAWWM";
const firoAddress = "a6ESWKz7szru5syLtYAPRhHLdKvMq3Yt1j";
const firoExchangeAddress = "EXXMGtieRLNGfgewJ4jJCN4kZFTUcjYMDdHs";
const xlmAddress = "GA7QYNF7SOWQ3GLR2BGMZEHXAVIRZA4KVWLTJJFC7MGXUA74P7UJVSGZ";
const paymentCode =
    "PM8TJS2JxQ5ztXUpBBRnpTbcUXbUHy2T1abfrb3KkAAtMEGNbey4oumH7Hc578WgQJhPj"
    "BxteQ5GHHToTYHE3A1w6p7tU6KSoFmWBVbFGjKPisZDbP97";

/// Makes the Spark name "alice" resolve to the Spark address it returns. The
/// names service takes one update per 10 s.
Future<String> registerTestSparkName() async {
  final address = await libSpark.getAddress(
    privateKey: Uint8List(32)..[31] = 1,
    index: 1,
    diversifier: 0,
  );
  await SparkNamesService.update([(name: "ALICE", address: address)]);
  return address;
}

class FakeBitcoinWallet extends FakeWallet<Bitcoin>
    implements BitcoinWallet<Bitcoin> {
  FakeBitcoinWallet() : super(Bitcoin(CryptoCurrencyNetwork.main), testFees);

  /// A 100-vbyte transaction.
  @override
  BigInt rawFee(Amount amount, BigInt feeRate) =>
      feeRate * BigInt.from(100) ~/ BigInt.from(1000);
}

final testEthFees = EthFeeObject(
  suggestBaseFee: BigInt.from(1000000000),
  numberOfBlocksFast: 1,
  numberOfBlocksAverage: 3,
  numberOfBlocksSlow: 6,
  fast: BigInt.from(3000000000),
  medium: BigInt.from(2000000000),
  slow: BigInt.from(1000000000),
);

final testEthContract = EthContract(
  address: "0xdAC17F958D2ee523a2206206994597C13D831ec7",
  name: "Tether USD",
  symbol: "USDT",
  decimals: 6,
  type: EthContractType.erc20,
);

final testSolContract = SolContract(
  address: "Es9vMFrzaCERmJfrF4H2FYD4KCoNkY11McCe8BenwNYB",
  name: "Tether USD",
  symbol: "USDT",
  decimals: 6,
);

class FakeEthereumWallet extends FakeWallet<Ethereum>
    implements EthereumWallet {
  FakeEthereumWallet() : super(Ethereum(CryptoCurrencyNetwork.main));

  late final tokenWallet = FakeEthTokenWallet(this);

  @override
  Future<EthFeeObject> get fees => recordFeeRateFetch(testEthFees);

  /// A 21000-gas transfer.
  @override
  BigInt rawFee(Amount amount, BigInt feeRate) => BigInt.from(21000) * feeRate;
}

class FakeEthTokenWallet extends FakeWallet<Ethereum>
    implements EthTokenWallet {
  FakeEthTokenWallet(FakeEthereumWallet ethWallet)
    : super(ethWallet.cryptoCurrency);

  @override
  EthContract get tokenContract => testEthContract;

  @override
  Future<EthFeeObject> get fees => recordFeeRateFetch(testEthFees);

  /// A 65000-gas transfer.
  @override
  BigInt rawFee(Amount amount, BigInt feeRate) => BigInt.from(65000) * feeRate;
}

class FakeSolanaWallet extends FakeWallet<Solana> implements SolanaWallet {
  /// The fee of each priority, in lamports.
  FakeSolanaWallet()
    : super(Solana(CryptoCurrencyNetwork.main), _feeRates(10000, 15000, 20000));

  late final tokenWallet = FakeSolanaTokenWallet(this);

  @override
  BigInt rawFee(Amount amount, BigInt feeRate) =>
      hasFunds ? feeRate : BigInt.zero;
}

class FakeSolanaTokenWallet extends FakeWallet<Solana>
    implements SolanaTokenWallet {
  FakeSolanaTokenWallet(FakeSolanaWallet parentSolanaWallet)
    : super(parentSolanaWallet.cryptoCurrency);

  @override
  SolContract get solContract => testSolContract;

  @override
  String get tokenMint => testSolContract.address;

  @override
  String get tokenSymbol => testSolContract.symbol;

  @override
  int get tokenDecimals => testSolContract.decimals;
}

class FakeFiroWallet extends FakeWallet<Firo> implements FiroWallet<Firo> {
  FakeFiroWallet() : super(Firo(CryptoCurrencyNetwork.main), testFees);

  /// A 50-vbyte transaction.
  @override
  BigInt rawFee(Amount amount, BigInt feeRate) =>
      feeRate * BigInt.from(50) ~/ BigInt.from(1000);

  @override
  int estimateTxFee({required int vSize, required BigInt feeRatePerKB}) =>
      (feeRatePerKB * BigInt.from(vSize) ~/ BigInt.from(1000)).toInt();

  @override
  Future<TxData> prepareSendSpark({
    required TxData txData,
    bool requireChaumV2 = false,
  }) => prepareSend(txData: txData);

  /// One mint of the whole amount.
  @override
  Future<TxData> prepareSparkMintTransaction({required TxData txData}) async =>
      txData.copyWith(sparkMints: [await prepareSend(txData: txData)]);

  @override
  Future<Amount> estimateFeeForSpark(Amount amount) => recordFeeEstimate(
    Amount(
      rawValue: BigInt.from(amount.raw > BigInt.zero ? 2000 : 0),
      fractionDigits: 8,
    ),
  );
}

/// The published Zcash backend provides just the existing wallet UI.
mixin LegacyZcashAccounts {
  String get walletId;
  late final AccountSession accountSession = AccountSession(walletId);
  Set<AccountOperation> get accountOperations => const {};
}

class FakeZcashWallet extends FakeWallet<Zcash>
    with LegacyZcashAccounts
    implements ZcashWallet {
  FakeZcashWallet() : super(Zcash(CryptoCurrencyNetwork.main));

  @override
  bool get supportsMultiRecipient => true;

  /// The recipients of each fee estimate, in order.
  final feeRecipients = <List<String>?>[];

  @override
  Future<Amount> estimateFeeTo(List<String>? recipients, Amount amount) {
    feeRecipients.add(recipients);
    return recordFeeEstimate(
      Amount(rawValue: BigInt.from(10000), fractionDigits: 8),
    );
  }
}

/// Epic Cash checking http(s) and epicbox addresses, as tests lack its native
/// library.
class TestEpiccash extends Epiccash {
  TestEpiccash() : super(CryptoCurrencyNetwork.main);

  @override
  bool validateAddress(String address) {
    if (address.startsWith("http://") || address.startsWith("https://")) {
      return !address.contains("@") && Uri.tryParse(address) != null;
    }
    return address.contains("@");
  }
}

class FakeEpiccashWallet extends FakeWallet<Epiccash>
    implements EpiccashWallet {
  FakeEpiccashWallet() : super(TestEpiccash(), testFees);

  int slateCreates = 0;
  String? lastMessage;
  String? requestedSlateRecipient;

  @override
  Future<SlatepackResult> createSlatepack({
    required Amount amount,
    String? recipientAddress,
    String? message,
  }) async {
    slateCreates++;
    lastMessage = message;
    requestedSlateRecipient = recipientAddress;
    return SlatepackResult(
      success: true,
      slatepack: '{"id":"test-slate","amount":"${amount.raw}"}',
      slateJson: '{"id":"test-slate","amount":"${amount.raw}"}',
      slateId: 'test-slate',
      state: SlateState.s1,
      amount: amount,
      fee: Amount(rawValue: BigInt.one, fractionDigits: amount.fractionDigits),
    );
  }

  @override
  List<SlatepackMethod> get supportedMethods => const [
    SlatepackMethod.relay,
    SlatepackMethod.slatepack,
  ];

  @override
  bool get hasSlatepackMethodToggle => true;

  @override
  bool get supportsSlatepackEncryption => false;

  @override
  bool get supportsSlatepackRecipient => false;

  @override
  String? manualSlatepackRecipientForAddress(String address) => null;

  @override
  bool get supportsOnChainNote => true;

  @override
  String? get directSendAddressHint => null;

  @override
  SlatepackTerms get slatepackTerms => SlatepackTerms.slate;
}

class FakeNamecoinWallet extends FakeWallet<Namecoin>
    implements NamecoinWallet<Namecoin> {
  FakeNamecoinWallet() : super(Namecoin(CryptoCurrencyNetwork.main));
}

class FakeRecipientSlateWallet extends FakeEpiccashWallet {
  @override
  bool get supportsSlatepackRecipient => true;

  @override
  String? manualSlatepackRecipientForAddress(String address) =>
      address == 'https://manual-slate.example' ? address : null;
}

/// MWC checking only transport prefixes, as tests lack its native library.
class TestMimblewimblecoin extends Mimblewimblecoin {
  TestMimblewimblecoin() : super(CryptoCurrencyNetwork.main);

  @override
  bool validateAddress(String address) =>
      address.startsWith("mwcmqs://") ||
      address.startsWith("https://") ||
      address.startsWith("mwc1");
}

class FakeMimblewimblecoinWallet extends FakeWallet<Mimblewimblecoin>
    implements MimblewimblecoinWallet {
  FakeMimblewimblecoinWallet() : super(TestMimblewimblecoin(), testFees);

  int slateCreates = 0;

  @override
  Future<SlatepackResult> createSlatepack({
    required Amount amount,
    String? recipientAddress,
    String? message,
  }) async {
    slateCreates++;
    return SlatepackResult(
      success: true,
      slatepack: 'BEGINSLATEPACK. test. ENDSLATEPACK.',
      slateJson: '{"id":"test-slate","amount":"${amount.raw}"}',
      slateId: 'test-slate',
      state: SlateState.s1,
      amount: amount,
      fee: Amount(rawValue: BigInt.one, fractionDigits: amount.fractionDigits),
    );
  }

  @override
  List<SlatepackMethod> get supportedMethods => const [
    SlatepackMethod.slatepack,
    SlatepackMethod.relay,
  ];

  @override
  bool get hasSlatepackMethodToggle => true;

  @override
  bool get supportsSlatepackEncryption => true;

  @override
  bool get supportsSlatepackRecipient => false;

  @override
  String? manualSlatepackRecipientForAddress(String address) => null;

  @override
  bool get supportsOnChainNote => true;

  @override
  String? get directSendAddressHint => null;

  @override
  SlatepackTerms get slatepackTerms => SlatepackTerms.slatepack;
}

/// Monero checking only an address prefix, as tests lack its native library.
class TestMonero extends Monero {
  TestMonero() : super(CryptoCurrencyNetwork.main);

  @override
  bool validateAddress(String address) => address.startsWith("address");
}

abstract class FakeSyncDependentFeeWallet<T extends CryptonoteCurrency>
    extends FakeWallet<T>
    implements Wallet<CryptonoteCurrency> {
  /// Cryptonote wallets give their tx priorities as fee rates.
  FakeSyncDependentFeeWallet(T coin) : super(coin, _feeRates(1, 2, 3));

  // The send views of the test-first commit take the Average priority from
  // the wallet.
  int getTxPriorityMedium() => 2;

  /// The real wallet estimates a zero fee until it has synchronized.
  bool isSynced = true;

  bool get canEstimateFee => isSynced;

  @override
  BigInt rawFee(Amount amount, BigInt feeRate) =>
      isSynced && amount.raw > BigInt.zero
      ? feeRate * BigInt.from(10000000)
      : BigInt.zero;
}

class FakeMoneroWallet extends FakeSyncDependentFeeWallet<Monero>
    implements MoneroWallet {
  FakeMoneroWallet() : super(TestMonero());

  @override
  bool get supportsMultiRecipient => true;
}

class FakeWowneroWallet extends FakeSyncDependentFeeWallet<Wownero>
    implements WowneroWallet {
  FakeWowneroWallet() : super(Wownero(CryptoCurrencyNetwork.main));
}

// XelisWallet's fee estimate takes more parameters.
class FakeXelisWallet extends FakeWallet<Xelis> implements Wallet<Xelis> {
  FakeXelisWallet() : super(Xelis(CryptoCurrencyNetwork.main), testFees);
}

class FakeStellarWallet extends FakeWallet<Stellar> implements StellarWallet {
  /// The base fee at every rate, in stroops.
  FakeStellarWallet()
    : super(Stellar(CryptoCurrencyNetwork.main), _feeRates(100, 100, 100));
}

class FakeCardanoWallet extends FakeWallet<Cardano> implements CardanoWallet {
  /// The fee of a basic transaction at every rate, in lovelace.
  FakeCardanoWallet()
    : super(
        Cardano(CryptoCurrencyNetwork.main),
        _feeRates(170000, 170000, 170000),
      );

  @override
  BigInt rawFee(Amount amount, BigInt feeRate) =>
      hasFunds ? feeRate : BigInt.zero;
}
