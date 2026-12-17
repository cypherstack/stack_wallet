import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/address.dart';
import 'package:stackwallet/models/isar/models/ethereum/eth_contract.dart';
import 'package:stackwallet/networking/http.dart';
import 'package:stackwallet/services/ethereum/ethereum_api.dart';
import 'package:stackwallet/wallets/models/tx_data.dart';
import 'package:stackwallet/wallets/wallet/impl/sub_wallets/eth_token_wallet.dart';

import '../pages/send_view/support/fake_wallets.dart';

/// Answers with the contract once [isUp].
class _Server extends HTTP {
  var isUp = false;
  var fetches = 0;

  @override
  Future<Response> get({
    required Uri url,
    Map<String, String>? headers,
    required ({InternetAddress host, int port})? proxyInfo,
    Duration? connectionTimeout,
  }) async {
    fetches++;
    if (!isUp) return Response(const [], 503);
    return Response(utf8.encode('{"data":$_transferAbi}'), 200);
  }
}

class _ContractStore implements MainDB {
  @override
  Future<int> putEthContract(EthContract contract) async => 1;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ParentWallet extends FakeEthereumWallet {
  @override
  Future<void> checkSaveInitialReceivingAddress() async {}
}

class _TokenWallet extends EthTokenWallet {
  _TokenWallet(EthContract contract) : super(_ParentWallet(), contract);

  @override
  Future<Address?> getCurrentReceivingAddress() async => null;
}

const _transferAbi =
    '[{"type":"function","name":"transfer","stateMutability":"nonpayable",'
    '"inputs":[{"name":"to","type":"address"},'
    '{"name":"value","type":"uint256"}],'
    '"outputs":[{"name":"","type":"bool"}]}]';

void main() {
  late _Server server;

  setUp(() {
    final client = EthereumAPI.client;
    addTearDown(() => EthereumAPI.client = client);
    server = _Server();
    EthereumAPI.client = server;
  });

  test("a send fetches again a contract that failed to load", () async {
    final wallet = _TokenWallet(testEthContract);
    await expectLater(wallet.init(), throwsA(isA<EthApiException>()));

    expect(
      wallet.prepareSend(txData: TxData()),
      throwsA(isA<EthApiException>()),
    );
  });

  test("a send goes on with a contract fetched at its retry", () async {
    final wallet = _TokenWallet(testEthContract)..mainDB = _ContractStore();
    await expectLater(wallet.init(), throwsA(isA<EthApiException>()));
    server.isUp = true;
    final failedFetches = server.fetches;

    // A send without recipient stops right after the contract load.
    await expectLater(
      wallet.prepareSend(txData: TxData()),
      throwsA(isA<TypeError>()),
    );
    final fetches = server.fetches;
    expect(fetches, greaterThan(failedFetches));
    await expectLater(
      wallet.prepareSend(txData: TxData()),
      throwsA(isA<TypeError>()),
    );
    expect(server.fetches, fetches);
  });

  test("a token with a stored contract initializes off the network", () async {
    final wallet = _TokenWallet(testEthContract.copyWith(abi: _transferAbi));
    await wallet.init();
  });
}
