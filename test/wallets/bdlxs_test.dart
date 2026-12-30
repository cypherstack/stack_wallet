import 'package:coinlib_flutter/coinlib_flutter.dart' as coinlib;
import 'package:decimal/decimal.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/electrumx_rpc/cached_electrumx_client.dart';
import 'package:stackwallet/electrumx_rpc/electrumx_client.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/address.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/v2/output_v2.dart';
import 'package:stackwallet/utilities/enums/derive_path_type_enum.dart';
import 'package:stackwallet/utilities/payment_uri/payment_uri.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/wallet/impl/bdlxs_wallet.dart';

const _mnemonic12 =
    'abandon abandon abandon abandon abandon abandon '
    'abandon abandon abandon abandon abandon about';
const _mnemonic24 =
    'abandon abandon abandon abandon abandon abandon '
    'abandon abandon abandon abandon abandon abandon '
    'abandon abandon abandon abandon abandon abandon '
    'abandon abandon abandon abandon abandon art';
const _receivingAddress = 'bxl1qqx96qar2a4tu0lykys7rq59jys45hj8xe8xzkv';
const _scriptPubKey = '0014018ba0746aed57c7fc96243c3050b2242b4bc8e6';

class _Wallet extends BdlxsWallet {
  _Wallet({this.mnemonic = _mnemonic12, this.passphrase = ''})
    : super(CryptoCurrencyNetwork.main);

  final String mnemonic;
  final String passphrase;

  @override
  String get walletId => 'bdlxs-test';

  @override
  WalletInfo get info => WalletInfo(
    walletId: walletId,
    name: 'BDLXS fixture wallet',
    mainAddressType: AddressType.p2wpkh,
    coinName: 'bdlxs',
  );

  @override
  Future<String> getMnemonic() async => mnemonic;

  @override
  Future<String> getMnemonicPassphrase() async => passphrase;

  Future<String> addressAt(int chain, int index) async {
    final path = cryptoCurrency.constructDerivePath(
      derivePathType: DerivePathType.bip84,
      chain: chain,
      index: index,
    );
    final key = (await getRootHDNode()).derivePath(path);
    return cryptoCurrency
        .getAddressForPublicKey(
          publicKey: key.publicKey,
          derivePathType: DerivePathType.bip84,
        )
        .address
        .toString();
  }
}

Map<String, dynamic> _output() => {
  'n': 0,
  'value': 1.5,
  'scriptPubKey': {'address': _receivingAddress, 'hex': _scriptPubKey},
};

class _Transactions extends Fake implements CachedElectrumXClient {
  @override
  Future<Map<String, dynamic>> getTransaction({
    required String txHash,
    required CryptoCurrency cryptoCurrency,
    bool verbose = true,
  }) async => {
    'txid': txHash,
    'blockhash': 'block',
    'blocktime': 100,
    'vin': [
      {'coinbase': '00'},
    ],
    'vout': [_output()],
  };
}

class _FeeEstimates extends Fake implements ElectrumXClient {
  @override
  Future<Decimal> estimateFee({String? requestID, required int blocks}) async =>
      Decimal.parse(switch (blocks) {
        1 => '0.00002345',
        5 => '0.00000500',
        20 => '0',
        _ => throw ArgumentError.value(blocks),
      });
}

void main() {
  setUpAll(coinlib.loadCoinlib);

  final coin = Bdlxs(CryptoCurrencyNetwork.main);

  test('uses BDLXS mainnet parameters', () {
    expect(coin.identifier, 'bdlxs');
    expect(coin.mainNetId, 'bdlxs');
    expect(coin.prettyName, 'BDLXS');
    expect(coin.ticker, 'BXL');
    expect(coin.fractionDigits, 8);
    expect(coin.targetBlockTimeSeconds, 60);
    expect(coin.minConfirms, 30);
    expect(coin.minCoinbaseConfirms, 100);
    expect(coin.dustLimit.raw, BigInt.from(546));
    expect(coin.defaultFeeRate, BigInt.from(1000));
    expect(coin.transactionVersion, 2);
    expect(
      coin.genesisHash,
      '00000000bc5af3eaeb3645bd8112dfcd58c3b6ef57817a5adf18a9829cdd267e',
    );

    for (final network in CryptoCurrencyNetwork.values) {
      if (network != CryptoCurrencyNetwork.main) {
        expect(() => Bdlxs(network), throwsUnsupportedError);
        expect(() => BdlxsWallet(network), throwsUnsupportedError);
      }
    }
  });

  test('uses the official BIP84 path and defaults to 24 words', () {
    expect(coin.defaultSeedPhraseLength, 24);
    expect(coin.possibleMnemonicLengths, [24, 12]);
    expect(coin.hasMnemonicPassphraseSupport, isTrue);
    expect(coin.supportedDerivationPathTypes, [DerivePathType.bip84]);
    expect(
      coin.constructDerivePath(
        derivePathType: DerivePathType.bip84,
        account: 2,
        chain: 1,
        index: 7,
      ),
      "m/84'/4347980'/2'/1/7",
    );
    expect(
      () => coin.constructDerivePath(
        derivePathType: DerivePathType.bip44,
        chain: 0,
        index: 0,
      ),
      throwsUnsupportedError,
    );
  });

  test('derives the BIP84 receiving and change address vectors', () async {
    final wallet12 = _Wallet();
    final wallet24 = _Wallet(mnemonic: _mnemonic24);
    expect(await wallet12.addressAt(0, 0), _receivingAddress);
    expect(
      await wallet12.addressAt(0, 1),
      'bxl1qsz5kqwhphczzz866wxlnc08xe4nf4rnw78hzvu',
    );
    expect(
      await wallet12.addressAt(1, 0),
      'bxl1qfyrrnv64qzx970jqsslajyxksjgte356d7rdel',
    );
    expect(
      await wallet24.addressAt(0, 0),
      'bxl1q66y4mafz5cpfvre09lrx2erjfxdqa7c68ds696',
    );
    expect(
      await wallet24.addressAt(0, 1),
      'bxl1qp23vq8vfp9hzptph2p8w89kmskqln9mpmjlysr',
    );
    expect(
      await wallet24.addressAt(1, 0),
      'bxl1qeel407kvvcz94cx20s7fr0tvd8q9myswa8fpyv',
    );
  });

  test('derives addresses with a BIP39 passphrase', () async {
    expect(
      await _Wallet(passphrase: 'TREZOR').addressAt(0, 0),
      'bxl1q6vdztfs27r2dsz3knevklnxlnld70qgsxa8g44',
    );
  });

  test('validates legacy and witness v0 destinations', () {
    const accepted = {
      'NL498PMhwJ8aGMFiZdZ4TghPMst7BXAyVq': AddressType.p2pkh,
      'WNpCpZKU8uQ6d23T42DSAC97wy2yQ4Gk6X': AddressType.p2sh,
      _receivingAddress: AddressType.p2wpkh,
      'bxl1qqqqsyqcyq5rqwzqfpg9scrgwpugpzysnzs23v9ccrydpk8qarc0strvk5y':
          AddressType.p2sh,
    };
    for (final entry in accepted.entries) {
      expect(coin.validateAddress(entry.key), isTrue, reason: entry.key);
      expect(coin.getAddressType(entry.key), entry.value);
    }

    const rejected = [
      'bxl1p0xlxvlhemja6c4dqv22uapctqupfhlxm9h8z3k2e72q4k9hcz7vqtknkd4',
      'bxl1zqqqsyqcyq5rqwzqfpg9scrgwpugpzysnzs23v9ccrydpk8qarc0sff4szn',
      'bc1qqx96qar2a4tu0lykys7rq59jys45hj8x3khvq3',
      'bxl1qqx96qar2a4tu0lykys7rq59jys45hj8xe8xzkw',
    ];
    for (final address in rejected) {
      expect(coin.validateAddress(address), isFalse, reason: address);
      expect(coin.getAddressType(address), isNull);
    }
  });

  test('keeps the transaction route in the explorer URI fragment', () {
    final explorer = coin.defaultBlockExplorer('abc123');
    expect(explorer.fragment, 'tx/abc123');
    expect(explorer.toString(), 'https://bdl-pool.com/#tx/abc123');
  });

  test('uses the default Electrum server over TLS', () {
    final node = coin.defaultNode(isPrimary: true);
    expect(node.host, 'mine.bdl-pool.com');
    expect(node.port, 22045);
    expect(node.useSSL, isTrue);
    expect(node.clearnetEnabled, isTrue);
    expect(node.torEnabled, isTrue);
    expect(node.isFailover, isTrue);
    expect(node.isPrimary, isTrue);
    expect(coin.hasBuySupport, isFalse);
  });

  test('reads and writes BDLXS payment requests', () {
    const uri = 'bdlxs:$_receivingAddress?amount=1.5';
    final format = PaymentUriFormat.forScheme(coin.uriScheme);
    expect(format, isA<Bip21UriFormat>());
    expect(
      format.buildPayment(coin.uriScheme, _receivingAddress, amount: '1.5'),
      uri,
    );

    final payment = PaymentUriFormat.read(uri)!;
    expect(payment.scheme, coin.uriScheme);
    expect(payment.address, _receivingAddress);
    expect(payment.amountFor(coin.fractionDigits)?.raw, BigInt.from(150000000));
  });

  test('reads Electrum outputs and checks coinbase maturity', () async {
    final wallet = _Wallet()..electrumXCachedClient = _Transactions();
    final output = OutputV2.fromElectrumXJson(
      _output(),
      walletOwns: false,
      decimalPlaces: coin.fractionDigits,
      isFullAmountNotSats: true,
    );
    expect(output.addresses, [_receivingAddress]);
    expect(output.value, BigInt.from(150000000));

    final utxo = await wallet.parseUTXO(
      jsonUTXO: {
        'tx_hash': 'funding-transaction',
        'tx_pos': 0,
        'height': 100,
        'value': 150000000,
      },
    );
    expect(utxo.address, _receivingAddress);
    expect(utxo.isCoinbase, isTrue);
    expect(utxo.isBlocked, isFalse);
    expect(
      utxo.isConfirmed(198, coin.minConfirms, coin.minCoinbaseConfirms),
      isFalse,
    );
    expect(
      utxo.isConfirmed(199, coin.minConfirms, coin.minCoinbaseConfirms),
      isTrue,
    );
  });

  test('estimates fees at or above 1000 satoshis per kvB', () async {
    final wallet = _Wallet()..electrumXClient = _FeeEstimates();
    final fees = await wallet.fees;
    expect(fees.fast, BigInt.from(2345));
    expect(fees.medium, BigInt.from(1000));
    expect(fees.slow, BigInt.from(1000));
    expect(wallet.roughFeeEstimate(1, 2, BigInt.zero).raw, BigInt.from(165));
    expect(wallet.estimateTxFee(vSize: 191, feeRatePerKB: BigInt.zero), 191);
    expect(
      wallet.estimateTxFee(vSize: 191, feeRatePerKB: BigInt.from(1001)),
      192,
    );
  });
}
