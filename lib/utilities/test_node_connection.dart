import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:on_chain/ada/ada.dart';
import 'package:socks5_proxy/socks.dart';

import '../app_config.dart';
import '../models/node_model.dart';
import '../networking/http.dart';
import '../pages/settings_views/global_settings_view/manage_nodes_views/add_edit_node_view.dart';
import '../providers/global/prefs_provider.dart';
import '../providers/global/node_service_provider.dart';
import '../services/tor_service.dart';
import '../wallets/api/cardano/blockfrost_http_provider.dart';
import '../wallets/api/tezos/tezos_rpc_api.dart';
import '../wallets/crypto_currency/crypto_currency.dart';
import '../wallets/crypto_currency/interfaces/electrumx_currency_interface.dart';
import '../wallets/crypto_currency/intermediate/cryptonote_currency.dart';
import '../wallets/crypto_currency/intermediate/nano_currency.dart';
import '../wallets/wallet/impl/solana_wallet.dart';
import '../wallets/wallet/impl/zcash_wallet.dart';
import '../wallets/wallet/intermediate/zcash_account_session.dart';
import '../wl_gen/interfaces/lib_xelis_interface.dart';
import '../widgets/tls_certificate_dialog.dart' as electrum_tls;
import 'connection_check/electrum_connection_check.dart';
import 'logger.dart';
import 'test_epic_box_connection.dart';
import 'test_eth_node_connection.dart';
import 'test_grin_node_connection.dart';
import 'test_monero_node_connection.dart';
import 'test_mwcmqs_connection.dart';
import 'test_stellar_node_connection.dart';
import 'tor_plain_net_option_enum.dart';

typedef TestNodeConnectionCallback = Future<bool> Function({
  required BuildContext context,
  required NodeFormData nodeFormData,
  required CryptoCurrency cryptoCurrency,
  void Function(NodeFormData)? onSuccess,
});

final testNodeConnectionProvider = Provider<TestNodeConnectionCallback>((ref) {
  return ({
    required BuildContext context,
    required NodeFormData nodeFormData,
    required CryptoCurrency cryptoCurrency,
    void Function(NodeFormData)? onSuccess,
  }) {
    return testNodeConnection(
      context: context,
      nodeFormData: nodeFormData,
      cryptoCurrency: cryptoCurrency,
      read: ref.read,
      onSuccess: onSuccess,
    );
  };
});

Future<bool> _xmrHelper(
  NodeFormData nodeFormData,
  BuildContext context,
  void Function(NodeFormData)? onSuccess,
  ({InternetAddress host, int port})? proxyInfo,
) async {
  final data = nodeFormData;
  final url = data.host!;
  final port = data.port;
  final username = data.login;
  final password = data.password;

  final uri = Uri.parse(url);

  final String path = uri.path.isEmpty ? "/json_rpc" : uri.path;

  final uriString = "${uri.scheme}://${uri.host}:${port ?? 0}$path";

  if (proxyInfo == null && uri.host.endsWith(".onion")) {
    return false;
  }

  final response = await testMoneroNodeConnection(
    Uri.parse(uriString),
    username,
    password,
    false,
    proxyInfo: proxyInfo,
  ).timeout(Duration(seconds: proxyInfo != null ? 30 : 10));

  if (response.cert != null) {
    if (context.mounted) {
      final shouldAllowBadCert = await showBadX509CertificateDialog(
        response.cert!,
        response.url!,
        response.port!,
        context,
      );

      if (shouldAllowBadCert) {
        final response = await testMoneroNodeConnection(
          Uri.parse(uriString),
          username,
          password,
          true,
          proxyInfo: proxyInfo,
        );
        onSuccess?.call(data..host = url);
        return response.success;
      }
    }
  } else {
    onSuccess?.call(data..host = url);
    return response.success;
  }

  return false;
}

// TODO: probably pull this into each coin's functionality otherwise updating this separately will get irritating
Future<bool> testNodeConnection({
  required BuildContext context,
  required NodeFormData nodeFormData,
  required CryptoCurrency cryptoCurrency,
  required Reader read,
  void Function(NodeFormData)? onSuccess,
}) async {
  final formData = nodeFormData;

  if (read(prefsChangeNotifierProvider).useTor) {
    if (formData.netOption! == TorPlainNetworkOption.clear) {
      Logging.instance.w(
        "This node is configured for non-TOR only but TOR is enabled",
      );
      return false;
    }
  } else {
    if (formData.netOption! == TorPlainNetworkOption.tor) {
      Logging.instance.w(
        "This node is configured for TOR only but TOR is disabled",
      );
      return false;
    }
  }

  bool testPassed = false;

  switch (cryptoCurrency) {
    case Epiccash():
      try {
        final data = await testEpicNodeConnection(formData);

        if (data != null) {
          testPassed = true;
          onSuccess?.call(data);
        }
      } catch (e, s) {
        Logging.instance.w("$e\n$s", error: e, stackTrace: s);
      }
      break;

    case Mimblewimblecoin():
      try {
        final data = await testMwcNodeConnection(formData);

        if (data != null) {
          testPassed = true;
          onSuccess?.call(data);
        }
      } catch (e, s) {
        Logging.instance.w("$e\n$s");
      }
      break;

    case final Grin grin:
      final data = await testGrinNodeConnection(
        formData,
        network: grin.grinNetwork,
        prefs: read(prefsChangeNotifierProvider),
        torService: () => read(pTorService),
      );
      if (data != null) {
        testPassed = true;
        onSuccess?.call(data);
      }
      break;

    case CryptonoteCurrency():
      try {
        final proxyInfo = !AppConfig.hasFeature(AppFeature.tor)
            ? null
            : read(prefsChangeNotifierProvider).useTor
            ? read(pTorService).getProxyInfo()
            : null;

        final url = formData.host!;
        final uri = Uri.tryParse(url);
        if (uri != null) {
          if (!uri.hasScheme && !uri.host.endsWith(".onion")) {
            // try https first
            testPassed = await _xmrHelper(
              formData
                ..host = "https://$url"
                ..useSSL = true,
              context,
              onSuccess,
              proxyInfo,
            );

            if (testPassed == false && context.mounted) {
              // try http
              testPassed = await _xmrHelper(
                formData
                  ..host = "http://$url"
                  ..useSSL = false,
                context,
                onSuccess,
                proxyInfo,
              );
            }
          } else {
            testPassed = await _xmrHelper(
              formData
                ..host = url
                ..useSSL = true,
              context,
              onSuccess,
              proxyInfo,
            );
          }
        }
      } catch (e, s) {
        Logging.instance.w("$e\n$s", error: e, stackTrace: s);
      }

      break;

    case ElectrumXCurrencyInterface():
    case BitcoinFrost():
      try {
        if (!read(nodeServiceChangeNotifierProvider)
            .prepareCertificateTest(formData)) {
          return false;
        }
        final prefs = read(prefsChangeNotifierProvider);
        final torService = read(pTorService);
        final useTor = prefs.useTor;
        final torStatus = AppConfig.hasFeature(AppFeature.tor) && useTor
            ? torService.status
            : null;
        testPassed = await testElectrumNodeConnection(
          formData,
          isActive: () =>
              context.mounted &&
              ModalRoute.of(context)?.isCurrent != false &&
              prefs.useTor == useTor &&
              (torStatus == null || torService.status == torStatus),
          onSuccess: onSuccess,
          requestTrust: (certificate, host, port) => electrum_tls
              .showBadX509CertificateDialog(certificate, host, port, context),
          testConnection:
              ({
                required host,
                required port,
                required useSSL,
                trustedCertificatePem,
              }) => checkElectrumServer(
                host: host,
                port: port,
                useSSL: useSSL,
                trustedCertificatePem: trustedCertificatePem,
                overridePrefs: prefs,
                overrideTorService: torService,
              ),
        );
      } catch (_) {
        testPassed = false;
      }

      break;

    case Ethereum():
      try {
        testPassed = await testEthNodeConnection(
          formData.host!,
          prefs: read(prefsChangeNotifierProvider),
          torService: read(pTorService),
        );
      } catch (_) {
        testPassed = false;
      }
      break;

    case Stellar():
      try {
        testPassed = await testStellarNodeConnection(
          formData.host!,
          formData.port!,
        );
      } catch (_) {}
      break;

    case NanoCurrency():
      try {
        final uri = Uri.parse(formData.host!);

        final response = await HTTP().post(
          url: uri,
          headers: {"Content-Type": "application/json"},
          body: jsonEncode({"action": "version"}),
          proxyInfo: !AppConfig.hasFeature(AppFeature.tor)
              ? null
              : read(prefsChangeNotifierProvider).useTor
              ? read(pTorService).getProxyInfo()
              : null,
        );

        testPassed = response.code == 200;
      } catch (_) {}
      break;

    case Tezos():
      try {
        testPassed = await TezosRpcAPI.testNetworkConnection(
          nodeInfo: (host: formData.host!, port: formData.port!),
        );
      } catch (_) {}
      break;

    case Solana():
      try {
        final rpcClient = SolanaWallet.createRpcClient(
          formData.host!,
          formData.port!,
          formData.useSSL ?? false,
          read(prefsChangeNotifierProvider),
          read(pTorService),
        );

        final health = await rpcClient.getHealth();
        Logging.instance.i("Solana testNodeConnection \"health=$health\"");
        return true;
      } catch (_) {
        testPassed = false;
      }
      break;

    case Cardano():
      try {
        final client = HttpClient();
        if (AppConfig.hasFeature(AppFeature.tor) &&
            read(prefsChangeNotifierProvider).useTor) {
          final proxyInfo = TorService.sharedInstance.getProxyInfo();
          final proxySettings = ProxySettings(proxyInfo.host, proxyInfo.port);
          SocksTCPClient.assignToHttpClient(client, [proxySettings]);
        }
        final blockfrostProvider = BlockforestProvider(
          BlockfrostHttpProvider(
            url: "${formData.host!}:${formData.port!}/api/v0",
            client: client,
          ),
        );

        final health = await blockfrostProvider.request(
          BlockfrostRequestBackendHealthStatus(),
        );

        Logging.instance.i("Cardano testNodeConnection \"health=$health\"");

        return health;
      } catch (_) {
        testPassed = false;
      }
      break;

    case Xelis():
      try {
        testPassed = await libXelis.testDaemonConnection(
          "${formData.host!}:${formData.port!}",
          formData.useSSL ?? false,
          cryptoCurrency.network,
        );
      } catch (_) {
        testPassed = false;
      }
      break;

    case Zcash():
      try {
        final node = NodeModel(
          host: formData.host!,
          port: formData.port!,
          name: "",
          id: "",
          useSSL: formData.useSSL ?? false,
          enabled: true,
          coinName: cryptoCurrency.identifier,
          isFailover: false,
          isDown: false,
          torEnabled: formData.netOption!.allowsTor(),
          clearnetEnabled: formData.netOption!.allowsClear(),
          isPrimary: false,
        );
        final prefs = read(prefsChangeNotifierProvider);
        final tor = read(pTorService);
        testPassed = await ZcashAccountSession.answers(
          node,
          cryptoCurrency.nativeNetwork,
          // The way the wallet would take to it.
          proxy: ZcashWallet.torRoute(
            node: node,
            useTor: AppConfig.hasFeature(AppFeature.tor) && prefs.useTor,
            killSwitch: prefs.torKillSwitch,
            status: tor.status,
            proxy: tor.getProxyInfo,
          ),
        );
      } catch (_) {
        // The wallet would not connect to it.
      }
      break;
  }

  return testPassed;
}
