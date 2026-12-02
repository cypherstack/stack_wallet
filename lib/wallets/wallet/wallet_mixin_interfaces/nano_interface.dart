import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:bip39/bip39.dart' as bip39;
import 'package:ed25519_hd_key/ed25519_hd_key.dart';
import 'package:isar_community/isar.dart';
import 'package:nanodart/nanodart.dart';
import 'package:tuple/tuple.dart';
import 'package:unorm_dart/unorm_dart.dart' as unorm;

import '../../../app_config.dart';
import '../../../exceptions/wallet/node_tor_mismatch_config_exception.dart';
import '../../../external_api_keys.dart';
import '../../../models/balance.dart';
import '../../../models/isar/models/blockchain_data/address.dart';
import '../../../models/isar/models/blockchain_data/transaction.dart';
import '../../../models/node_model.dart';
import '../../../models/paymint/fee_object_model.dart';
import '../../../networking/http.dart';
import '../../../services/nano_api.dart';
import '../../../services/node_service.dart';
import '../../../services/tor_service.dart';
import '../../../utilities/amount/amount.dart';
import '../../../utilities/extensions/impl/string.dart';
import '../../../utilities/logger.dart';
import '../../../utilities/tor_plain_net_option_enum.dart';
import '../../crypto_currency/intermediate/nano_currency.dart';
import '../../isar/models/wallet_info.dart';
import '../../models/tx_data.dart';
import '../intermediate/bip39_wallet.dart';

// const _kWorkServer = "https://rpc.nano.to";
const _kWorkServer = "https://nodes.nanswap.com/XNO";

Map<String, String> _buildHeaders(String url) {
  final result = {'Content-type': 'application/json'};
  if (url
      case "https://nodes.nanswap.com/XNO" || "https://nodes.nanswap.com/BAN") {
    result["nodes-api-key"] = kNanoSwapRpcApiKey;
  }
  return result;
}

/// Adds the history already fetched from newer `account_history` pages to
/// [page], so the last page reached while paging holds the full history.
Map<String, dynamic> mergeNanoHistoryPage(
  Map<String, dynamic> page,
  Map<String, dynamic>? fetched,
) {
  if (fetched?["history"] is List) {
    page["history"] = [
      ...fetched!["history"] as List,
      if (page["history"] is List) ...page["history"] as List,
    ];
  }
  return page;
}

({String frontier, String representative, BigInt balanceAfterSend})
parseNanoSendState(Map<String, dynamic> accountInfo, BigInt sendAmount) {
  if (accountInfo["error"] != null) {
    throw Exception("account_info error: ${accountInfo["error"]}");
  }
  final liveBalance = BigInt.tryParse(accountInfo["balance"].toString());
  if (liveBalance == null) {
    throw Exception("Invalid account_info balance");
  }
  if (sendAmount > liveBalance) {
    throw Exception("Insufficient balance");
  }
  return (
    frontier: accountInfo["frontier"].toString(),
    representative: accountInfo["representative"].toString(),
    balanceAfterSend: liveBalance - sendAmount,
  );
}

/// The state a receive block builds on, read from a single `account_info`
/// response so the new balance belongs to the same block as the frontier it
/// links to. `account_balance` only counts confirmed blocks by default while
/// `account_info` returns the latest, possibly unconfirmed, frontier.
/// An error means the account is not opened yet: the receive is the open
/// block and [frontier] is null.
({String? frontier, String? representative, BigInt balanceAfterReceive})
parseNanoReceiveState(Map<String, dynamic> accountInfo, BigInt receiveAmount) {
  if (accountInfo["error"] != null) {
    return (
      frontier: null,
      representative: null,
      balanceAfterReceive: receiveAmount,
    );
  }
  final liveBalance = BigInt.tryParse(accountInfo["balance"].toString());
  if (liveBalance == null) {
    throw Exception("Invalid account_info balance");
  }
  return (
    frontier: accountInfo["frontier"].toString(),
    representative: accountInfo["representative"].toString(),
    balanceAfterReceive: liveBalance + receiveAmount,
  );
}

/// How a Nano or Banano phrase becomes keys. The same 24 words are valid
/// under both, with different addresses.
enum NanoDerivation {
  /// The 24 words encode the 32 byte seed itself; key i is
  /// blake2b(seed || i). Natrium, Nautilus "Import Standard", Nault "Nano
  /// Mnemonic", Kalium, Banano Vault, and every 24 word wallet Stack made
  /// before BIP39 support.
  legacy,

  /// BIP39 seed (with the passphrase), then SLIP-0010 ed25519 along
  /// m/44'/coin'/i'. Ledger, Trust Wallet, Nault "BIP39 Mnemonic", Nautilus
  /// "Import HD", Cake Wallet's default seed type.
  bip39,
}

/// The scheme a wallet uses when none is stored: only a 24 word phrase
/// without a passphrase can be legacy, and stays legacy so existing wallets
/// keep their addresses.
NanoDerivation defaultNanoDerivation({
  required int wordCount,
  required String passphrase,
}) => wordCount == 24 && passphrase.isEmpty
    ? NanoDerivation.legacy
    : NanoDerivation.bip39;

/// Private key for [index] of a BIP39 phrase, by SLIP-0010 ed25519 along
/// m/44'/[coinType]'/[index]'. Nano expands the key with blake2b, which
/// NanoKeys.createPublicKey handles. The passphrase is NFKD normalized as
/// BIP39 requires, which the bip39 package doesn't do itself.
Future<String> nanoBip39PrivateKey({
  required String mnemonic,
  required String passphrase,
  required int coinType,
  int index = 0,
}) async {
  final seed = bip39.mnemonicToSeed(
    mnemonic,
    passphrase: unorm.nfkd(passphrase),
  );
  final key = await ED25519_HD_KEY.derivePath("m/44'/$coinType'/$index'", seed);
  return NanoHelpers.byteToHex(Uint8List.fromList(key.key)).toUpperCase();
}

/// Whether an account_info response shows an opened account.
bool nanoAccountInfoIsOpen(Map<String, dynamic> response) =>
    response["error"] == null && response["frontier"] != null;

/// Whether a receivable response lists any blocks waiting for the account.
bool nanoReceivableHasBlocks(Map<String, dynamic> response) {
  final blocks = response["blocks"];
  return (blocks is Map && blocks.isNotEmpty) ||
      (blocks is List && blocks.isNotEmpty);
}

/// The scheme to restore with when exactly one has been used on chain.
/// Null when both or neither have, so the user has to pick.
NanoDerivation? pickNanoDerivation({
  required bool legacyUsed,
  required bool bip39Used,
}) {
  if (legacyUsed == bip39Used) return null;
  return legacyUsed ? NanoDerivation.legacy : NanoDerivation.bip39;
}

mixin NanoInterface<T extends NanoCurrency> on Bip39Wallet<T> {
  // since nano based coins only have a single address/account we can cache
  // the address instead of fetching from db every time we need it in certain
  // cases
  Address? _cachedAddress;

  NodeModel? _cachedNode;

  final _httpClient = HTTP();

  Future<String?> _requestWork(String hash) async {
    _hackedCheckTorNodePrefs();
    return _httpClient
        .post(
          url: Uri.parse(_kWorkServer), // this should be a
          headers: _buildHeaders(_kWorkServer),
          body: json.encode({"action": "work_generate", "hash": hash}),
          proxyInfo: AppConfig.hasFeature(AppFeature.tor) && prefs.useTor
              ? TorService.sharedInstance.getProxyInfo()
              : null,
        )
        .then((_httpClient) {
          if (_httpClient.code == 200) {
            final Map<String, dynamic> decoded =
                json.decode(_httpClient.body) as Map<String, dynamic>;
            if (decoded.containsKey("error")) {
              throw Exception("Received error ${decoded["error"]}");
            }
            return decoded["work"] as String?;
          } else {
            throw Exception("Received error ${_httpClient.code}");
          }
        });
  }

  /// The scheme this wallet derives keys with.
  Future<NanoDerivation> getNanoDerivation() async {
    final stored = info.otherData[WalletInfoKeys.nanoDerivation] as String?;
    if (stored != null) return NanoDerivation.values.byName(stored);
    return defaultNanoDerivation(
      wordCount: (await getMnemonicAsWords()).length,
      passphrase: await getMnemonicPassphrase(),
    );
  }

  /// Stores the scheme. Call before init on restore, since init derives the
  /// first address.
  Future<void> setNanoDerivation(NanoDerivation derivation) =>
      info.updateOtherData(
        newEntries: {WalletInfoKeys.nanoDerivation: derivation.name},
        isar: mainDB.isar,
      );

  /// Whether the phrase is valid under both schemes, so a restore has to
  /// pick one. A passphrase only exists under BIP39.
  Future<bool> hasAmbiguousNanoDerivation() async =>
      (await getMnemonicAsWords()).length == 24 &&
      (await getMnemonicPassphrase()).isEmpty;

  Future<String> _getPrivateKeyFromMnemonic([
    NanoDerivation? derivation,
  ]) async {
    final mnemonicList = await getMnemonicAsWords();
    switch (derivation ?? await getNanoDerivation()) {
      case NanoDerivation.legacy:
        final seed = NanoMnemomics.mnemonicListToSeed(mnemonicList);
        return NanoKeys.seedToPrivate(seed, 0);
      case NanoDerivation.bip39:
        return nanoBip39PrivateKey(
          mnemonic: mnemonicList.join(" "),
          passphrase: await getMnemonicPassphrase(),
          coinType: cryptoCurrency.bip44CoinType,
        );
    }
  }

  /// The first address under [derivation], whichever the wallet uses.
  Future<String> nanoAddressFor(NanoDerivation derivation) async =>
      NanoAccounts.createAccount(
        cryptoCurrency.nanoAccountType,
        NanoKeys.createPublicKey(await _getPrivateKeyFromMnemonic(derivation)),
      );

  /// Asks the node whether [address] has been used: opened, or with funds
  /// waiting to be received. Throws if the node can't be reached.
  Future<bool> nanoAccountIsUsed(String address) async {
    _hackedCheckTorNodePrefs();
    final node = getCurrentNode();
    Future<Map<String, dynamic>> call(Map<String, String> body) async {
      final response = await _httpClient.post(
        url: Uri.parse(node.host),
        headers: _buildHeaders(node.host),
        body: jsonEncode(body),
        proxyInfo: AppConfig.hasFeature(AppFeature.tor) && prefs.useTor
            ? TorService.sharedInstance.getProxyInfo()
            : null,
      );
      if (response.code != 200) {
        throw Exception("Node returned ${response.code}");
      }
      return Map<String, dynamic>.from(jsonDecode(response.body) as Map);
    }

    final accountInfo = await call({
      "action": "account_info",
      "account": address,
    });
    if (nanoAccountInfoIsOpen(accountInfo)) return true;
    final error = accountInfo["error"]?.toString();
    if (error != null && error != "Account not found") {
      throw Exception("account_info error: $error");
    }
    final receivable = await call({
      "action": "receivable",
      "account": address,
      "count": "1",
    });
    return nanoReceivableHasBlocks(receivable);
  }

  Future<Address> _getAddressFromMnemonic() async {
    final publicKey = NanoKeys.createPublicKey(
      await _getPrivateKeyFromMnemonic(),
    );

    final addressString = NanoAccounts.createAccount(
      cryptoCurrency.nanoAccountType,
      publicKey,
    );

    return Address(
      walletId: walletId,
      value: addressString,
      publicKey: publicKey.toUint8ListFromHex,
      derivationIndex: 0,
      derivationPath: null,
      type: info.mainAddressType,
      subType: AddressSubType.receiving,
    );
  }

  Future<void> _receiveBlock(
    String blockHash,
    String source,
    String amountRaw,
    String publicAddress,
  ) async {
    _hackedCheckTorNodePrefs();
    // first check if the account is open:
    // get the account info (we need the frontier, representative and
    // balance of the same block):
    final infoBody = jsonEncode({
      "action": "account_info",
      "representative": "true",
      "account": publicAddress,
    });
    final node = getCurrentNode();
    final infoResponse = await _httpClient.post(
      url: Uri.parse(node.host),
      headers: _buildHeaders(node.host),
      body: infoBody,
      proxyInfo: AppConfig.hasFeature(AppFeature.tor) && prefs.useTor
          ? TorService.sharedInstance.getProxyInfo()
          : null,
    );
    final receiveState = parseNanoReceiveState(
      Map<String, dynamic>.from(jsonDecode(infoResponse.body) as Map),
      BigInt.parse(amountRaw),
    );

    // account is not open yet, we need to create an open block:
    final bool openBlock = receiveState.frontier == null;
    final BigInt balanceAfterTx = receiveState.balanceAfterReceive;
    final String frontier = receiveState.frontier ?? "";
    // an open block has no representative set yet:
    final String representative =
        receiveState.representative ?? cryptoCurrency.defaultRepresentative;

    // link = send block hash:
    final String link = blockHash;
    // this "linkAsAccount" is meaningless:
    final String linkAsAccount = NanoAccounts.createAccount(
      NanoAccountType.BANANO,
      blockHash,
    );

    // construct the receive block:
    final Map<String, String> receiveBlock = {
      "type": "state",
      "account": publicAddress,
      "previous": openBlock
          ? "0000000000000000000000000000000000000000000000000000000000000000"
          : frontier,
      "representative": representative,
      "balance": balanceAfterTx.toString(),
      "link": link,
      "link_as_account": linkAsAccount,
    };

    // sign the receive block:
    final String hash = NanoBlocks.computeStateHash(
      NanoAccountType.BANANO,
      receiveBlock["account"]!,
      receiveBlock["previous"]!,
      receiveBlock["representative"]!,
      BigInt.parse(receiveBlock["balance"]!),
      receiveBlock["link"]!,
    );
    final String privateKey = await _getPrivateKeyFromMnemonic();
    final String signature = NanoSignatures.signBlock(hash, privateKey);

    // get PoW for the receive block:
    String? work;
    if (openBlock) {
      work = await _requestWork(NanoAccounts.extractPublicKey(publicAddress));
    } else {
      work = await _requestWork(frontier);
    }
    if (work == null) {
      throw Exception("Failed to get PoW for receive block");
    }
    receiveBlock["link_as_account"] = linkAsAccount;
    receiveBlock["signature"] = signature;
    receiveBlock["work"] = work;

    // process the receive block:

    final processBody = jsonEncode({
      "action": "process",
      "json_block": "true",
      "subtype": "receive",
      "block": receiveBlock,
    });
    final processResponse = await _httpClient.post(
      url: Uri.parse(node.host),
      headers: _buildHeaders(node.host),
      body: processBody,
      proxyInfo: AppConfig.hasFeature(AppFeature.tor) && prefs.useTor
          ? TorService.sharedInstance.getProxyInfo()
          : null,
    );

    final Map<String, dynamic> decoded =
        json.decode(processResponse.body) as Map<String, dynamic>;
    if (decoded.containsKey("error")) {
      throw Exception("Received error ${decoded["error"]}");
    }
  }

  Future<void> _confirmAllReceivable(String accountAddress) async {
    _hackedCheckTorNodePrefs();
    final node = getCurrentNode();
    final receivableResponse = await _httpClient.post(
      url: Uri.parse(node.host),
      headers: _buildHeaders(node.host),
      body: jsonEncode({
        "action": "receivable",
        "source": "true",
        "account": accountAddress,
      }),
      proxyInfo: AppConfig.hasFeature(AppFeature.tor) && prefs.useTor
          ? TorService.sharedInstance.getProxyInfo()
          : null,
    );

    final receivableData = await jsonDecode(receivableResponse.body);
    if (receivableData["blocks"] == "") {
      return;
    }
    final blocks = receivableData["blocks"] as Map<String, dynamic>;
    // confirm all receivable blocks:
    for (final blockHash in blocks.keys) {
      final block = blocks[blockHash];
      final String amountRaw = block["amount"] as String;
      final String source = block["source"] as String;
      await _receiveBlock(blockHash, source, amountRaw, accountAddress);
      // a bit of a hack:
      await Future<void>.delayed(const Duration(seconds: 1));
    }
  }

  //========= public ===========================================================

  Future<String> getCurrentRepresentative() async {
    _hackedCheckTorNodePrefs();
    final serverURI = Uri.parse(getCurrentNode().host);
    final address =
        (_cachedAddress ?? await getCurrentReceivingAddress())!.value;

    final node = getCurrentNode();
    final response = await NanoAPI.getAccountInfo(
      server: serverURI,
      representative: true,
      account: address,
      headers: _buildHeaders(node.host),
    );

    return response.accountInfo?.representative ??
        cryptoCurrency.defaultRepresentative;
  }

  Future<bool> changeRepresentative(String newRepresentative) async {
    try {
      _hackedCheckTorNodePrefs();
      final node = getCurrentNode();
      final serverURI = Uri.parse(node.host);
      await updateBalance();
      final balance = info.cachedBalance.spendable.raw.toString();
      final String privateKey = await _getPrivateKeyFromMnemonic();
      final address =
          (_cachedAddress ?? await getCurrentReceivingAddress())!.value;

      final response = await NanoAPI.getAccountInfo(
        server: serverURI,
        representative: true,
        account: address,
        headers: _buildHeaders(node.host),
      );

      if (response.accountInfo == null) {
        throw response.exception ?? Exception("Failed to get account info");
      }

      final work = await _requestWork(response.accountInfo!.frontier);

      return await NanoAPI.changeRepresentative(
        server: serverURI,
        accountType: NanoAccountType.BANANO,
        account: address,
        newRepresentative: newRepresentative,
        previousBlock: response.accountInfo!.frontier,
        balance: balance,
        privateKey: privateKey,
        work: work!,
        headers: _buildHeaders(node.host),
      );
    } catch (_) {
      rethrow;
    }
  }

  //========= overrides ========================================================

  @override
  Future<void> updateNode() async {
    _cachedNode =
        NodeService(secureStorageInterface: secureStorageInterface)
            .getPrimaryNodeFor(currency: info.coin) ??
        info.coin.defaultNode(isPrimary: true);

    unawaited(refresh());
  }

  @override
  NodeModel getCurrentNode() {
    return _cachedNode ??
        NodeService(secureStorageInterface: secureStorageInterface)
            .getPrimaryNodeFor(currency: info.coin) ??
        info.coin.defaultNode(isPrimary: true);
  }

  @override
  Future<void> checkSaveInitialReceivingAddress() async {
    try {
      _cachedAddress = await getCurrentReceivingAddress();
      if (_cachedAddress == null) {
        _cachedAddress = await _getAddressFromMnemonic();
        await mainDB.updateOrPutAddresses([_cachedAddress!]);
      }
    } catch (e, s) {
      // do nothing, still allow user into wallet
      Logging.instance.e(
        "$runtimeType  checkSaveInitialReceivingAddress() failed: ",
        error: e,
        stackTrace: s,
      );
    }
  }

  @override
  Future<bool> pingCheck() async {
    try {
      _hackedCheckTorNodePrefs();
    } catch (_) {
      return false;
    }
    final node = getCurrentNode();
    final uri = Uri.parse(node.host);
    final response = await _httpClient.post(
      url: uri,
      headers: _buildHeaders(node.host),
      body: jsonEncode({"action": "version"}),
      proxyInfo: AppConfig.hasFeature(AppFeature.tor) && prefs.useTor
          ? TorService.sharedInstance.getProxyInfo()
          : null,
    );

    return response.code == 200;
  }

  @override
  Future<TxData> prepareSend({required TxData txData}) async {
    _hackedCheckTorNodePrefs();
    if (txData.recipients!.length != 1) {
      throw ArgumentError(
        "${cryptoCurrency.runtimeType} currently only "
        "supports one recipient per transaction",
      );
    }

    return txData.copyWith(
      fee: Amount(
        rawValue: BigInt.zero,
        fractionDigits: cryptoCurrency.fractionDigits,
      ),
    );
  }

  @override
  Future<TxData> confirmSend({required TxData txData}) async {
    try {
      _hackedCheckTorNodePrefs();
      // our address:
      final String publicAddress =
          (_cachedAddress ?? await getCurrentReceivingAddress())!.value;

      // get the account info (we need the frontier and representative):
      final infoBody = jsonEncode({
        "action": "account_info",
        "representative": "true",
        "account": publicAddress,
      });

      final node = getCurrentNode();
      final infoResponse = await _httpClient.post(
        url: Uri.parse(node.host),
        headers: _buildHeaders(node.host),
        body: infoBody,
        proxyInfo: AppConfig.hasFeature(AppFeature.tor) && prefs.useTor
            ? TorService.sharedInstance.getProxyInfo()
            : null,
      );

      final accountInfo = Map<String, dynamic>.from(
        jsonDecode(infoResponse.body) as Map,
      );
      final sendState = parseNanoSendState(accountInfo, txData.amount!.raw);
      // link = destination address:
      final String linkAsAccount = txData.recipients!.first.address;
      final String link = NanoAccounts.extractPublicKey(linkAsAccount);

      // construct the send block:
      final Map<String, String> sendBlock = {
        "type": "state",
        "account": publicAddress,
        "previous": sendState.frontier,
        "representative": sendState.representative,
        "balance": sendState.balanceAfterSend.toString(),
        "link": link,
      };

      // sign the send block:
      final String hash = NanoBlocks.computeStateHash(
        NanoAccountType.BANANO,
        sendBlock["account"]!,
        sendBlock["previous"]!,
        sendBlock["representative"]!,
        BigInt.parse(sendBlock["balance"]!),
        sendBlock["link"]!,
      );
      final String privateKey = await _getPrivateKeyFromMnemonic();
      final String signature = NanoSignatures.signBlock(hash, privateKey);

      // get PoW for the send block:
      final String? work = await _requestWork(sendState.frontier);
      if (work == null) {
        throw Exception("Failed to get PoW for send block");
      }

      sendBlock["link_as_account"] = linkAsAccount;
      sendBlock["signature"] = signature;
      sendBlock["work"] = work;

      final processBody = jsonEncode({
        "action": "process",
        "json_block": "true",
        "subtype": "send",
        "block": sendBlock,
      });
      final processResponse = await _httpClient.post(
        url: Uri.parse(node.host),
        headers: _buildHeaders(node.host),
        body: processBody,
        proxyInfo: AppConfig.hasFeature(AppFeature.tor) && prefs.useTor
            ? TorService.sharedInstance.getProxyInfo()
            : null,
      );

      final Map<String, dynamic> decoded =
          json.decode(processResponse.body) as Map<String, dynamic>;
      if (decoded.containsKey("error")) {
        throw Exception("Received error ${decoded["error"]}");
      }

      // return the hash of the transaction:
      return txData.copyWith(txid: decoded["hash"].toString());
    } catch (e, s) {
      Logging.instance.e("Error sending transaction", error: e, stackTrace: s);
      rethrow;
    }
  }

  @override
  Future<void> recover({required bool isRescan}) async {
    try {
      _hackedCheckTorNodePrefs();
      await refreshMutex.protect(() async {
        if (isRescan) {
          await mainDB.deleteWalletBlockchainData(walletId);
        }
        _cachedAddress = await _getAddressFromMnemonic();

        await mainDB.updateOrPutAddresses([_cachedAddress!]);
      });

      await refresh();
    } catch (e) {
      rethrow;
    }
  }

  // recurse over api calls if required
  // (if more than 200 history items)
  Future<Map<String, dynamic>> _fetchAll(
    String publicAddress,
    String? previous,
    Map<String, dynamic>? data,
  ) async {
    _hackedCheckTorNodePrefs();
    final node = getCurrentNode();
    final body = {
      "action": "account_history",
      "account": publicAddress,
      "count": "200",
    };

    if (previous is String) {
      body["head"] = previous;
    }

    final response = await _httpClient.post(
      url: Uri.parse(node.host),
      headers: _buildHeaders(node.host),
      body: jsonEncode(body),
      proxyInfo: AppConfig.hasFeature(AppFeature.tor) && prefs.useTor
          ? TorService.sharedInstance.getProxyInfo()
          : null,
    );

    // this should really have proper type checking and error propagation but I'm out of time
    final newData = mergeNanoHistoryPage(
      Map<String, dynamic>.from((await jsonDecode(response.body)) as Map),
      data,
    );

    if (newData["previous"] is String) {
      return await _fetchAll(
        publicAddress,
        newData["previous"] as String,
        newData,
      );
    }

    return newData;
  }

  @override
  Future<void> updateTransactions() async {
    _hackedCheckTorNodePrefs();
    await updateChainHeight();
    final receivingAddress =
        (_cachedAddress ?? await getCurrentReceivingAddress())!;
    final String publicAddress = receivingAddress.value;
    await _confirmAllReceivable(publicAddress);

    final data = await _fetchAll(publicAddress, null, null);

    final transactions = data["history"] is List
        ? data["history"] as List<dynamic>
        : <dynamic>[];
    if (transactions.isEmpty) {
      return;
    } else {
      final List<Tuple2<Transaction, Address?>> transactionList = [];
      for (final tx in transactions) {
        final typeString = tx["type"].toString();
        TransactionType transactionType = TransactionType.unknown;
        if (typeString == "send") {
          transactionType = TransactionType.outgoing;
        } else if (typeString == "receive") {
          transactionType = TransactionType.incoming;
        }
        final amount = Amount(
          rawValue: BigInt.parse(tx["amount"].toString()),
          fractionDigits: cryptoCurrency.fractionDigits,
        );

        final transaction = Transaction(
          walletId: walletId,
          txid: tx["hash"].toString(),
          timestamp: int.parse(tx["local_timestamp"].toString()),
          type: transactionType,
          subType: TransactionSubType.none,
          amount: 0,
          amountString: amount.toJsonString(),
          fee: 0,
          height: int.parse(tx["height"].toString()),
          isCancelled: false,
          isLelantus: false,
          slateId: "",
          otherData: "",
          inputs: [],
          outputs: [],
          nonce: 0,
          numberOfMessages: null,
        );

        final Address address = transactionType == TransactionType.incoming
            ? receivingAddress
            : Address(
                walletId: walletId,
                publicKey: [],
                value: tx["account"].toString(),
                derivationIndex: 0,
                derivationPath: null,
                type: info.mainAddressType,
                subType: AddressSubType.nonWallet,
              );
        final Tuple2<Transaction, Address> tuple = Tuple2(transaction, address);
        transactionList.add(tuple);
      }

      await mainDB.addNewTransactionData(transactionList, walletId);
    }
  }

  @override
  Future<void> updateBalance() async {
    try {
      _hackedCheckTorNodePrefs();
      final addressString =
          (_cachedAddress ??= (await getCurrentReceivingAddress())!).value;
      final body = jsonEncode({
        "action": "account_balance",
        "account": addressString,
      });

      final node = getCurrentNode();
      final response = await _httpClient.post(
        url: Uri.parse(node.host),
        headers: _buildHeaders(node.host),
        body: body,
        proxyInfo: AppConfig.hasFeature(AppFeature.tor) && prefs.useTor
            ? TorService.sharedInstance.getProxyInfo()
            : null,
      );
      final data = jsonDecode(response.body);
      final balance = Balance(
        total: Amount(
          rawValue:
              (BigInt.parse(data["balance"].toString()) +
              BigInt.parse(data["receivable"].toString())),
          fractionDigits: cryptoCurrency.fractionDigits,
        ),
        spendable: Amount(
          rawValue: BigInt.parse(data["balance"].toString()),
          fractionDigits: cryptoCurrency.fractionDigits,
        ),
        blockedTotal: Amount(
          rawValue: BigInt.parse("0"),
          fractionDigits: cryptoCurrency.fractionDigits,
        ),
        pendingSpendable: Amount(
          rawValue: BigInt.parse(data["receivable"].toString()),
          fractionDigits: cryptoCurrency.fractionDigits,
        ),
      );

      await info.updateBalance(newBalance: balance, isar: mainDB.isar);
    } catch (e, s) {
      Logging.instance.w(
        "Failed to update ${cryptoCurrency.runtimeType} balance: ",
        error: e,
        stackTrace: s,
      );
    }
  }

  @override
  Future<void> updateChainHeight() async {
    try {
      _hackedCheckTorNodePrefs();
      final String publicAddress =
          (_cachedAddress ??= (await getCurrentReceivingAddress())!).value;

      final infoBody = jsonEncode({
        "action": "account_info",
        "account": publicAddress,
      });

      final node = getCurrentNode();
      final infoResponse = await _httpClient.post(
        url: Uri.parse(node.host),
        headers: _buildHeaders(node.host),
        body: infoBody,
        proxyInfo: AppConfig.hasFeature(AppFeature.tor) && prefs.useTor
            ? TorService.sharedInstance.getProxyInfo()
            : null,
      );
      final infoData = jsonDecode(infoResponse.body);

      final height =
          int.tryParse(infoData["confirmation_height"].toString()) ?? 0;

      await info.updateCachedChainHeight(newHeight: height, isar: mainDB.isar);
    } catch (e, s) {
      Logging.instance.w(
        "Failed to update ${cryptoCurrency.runtimeType} chain height: ",
        error: e,
        stackTrace: s,
      );
    }
  }

  @override
  FilterOperation? get changeAddressFilterOperation =>
      FilterGroup.and(standardChangeAddressFilters);

  @override
  FilterOperation? get receivingAddressFilterOperation =>
      FilterGroup.and(standardReceivingAddressFilters);

  @override
  Future<bool> updateUTXOs() async {
    // do nothing for nano based coins
    return false;
  }

  @override
  // nano has no fees
  Future<Amount> estimateFeeFor(Amount amount, BigInt feeRate) async => Amount(
    rawValue: BigInt.from(0),
    fractionDigits: cryptoCurrency.fractionDigits,
  );

  @override
  // nano has no fees
  Future<FeeObject> get fees async => FeeObject(
    numberOfBlocksFast: 1,
    numberOfBlocksAverage: 1,
    numberOfBlocksSlow: 1,
    fast: BigInt.zero,
    medium: BigInt.zero,
    slow: BigInt.zero,
  );

  void _hackedCheckTorNodePrefs() {
    final node = getCurrentNode();
    final netOption = TorPlainNetworkOption.fromNodeData(
      node.torEnabled,
      node.clearnetEnabled,
    );

    if (prefs.useTor) {
      if (netOption == TorPlainNetworkOption.clear) {
        throw NodeTorMismatchConfigException(
          message: "TOR enabled but node set to clearnet only",
        );
      }
    } else {
      if (netOption == TorPlainNetworkOption.tor) {
        throw NodeTorMismatchConfigException(
          message: "TOR off but node set to TOR only",
        );
      }
    }
  }
}
