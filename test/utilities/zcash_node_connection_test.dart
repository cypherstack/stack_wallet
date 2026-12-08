import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
// The client of zcash_flutter speaks to this server.
// ignore: depend_on_referenced_packages
import 'package:grpc/grpc.dart';
import 'package:stackwallet/models/node_form_data.dart';
import 'package:stackwallet/providers/global/prefs_provider.dart';
import 'package:stackwallet/services/event_bus/events/global/tor_connection_status_changed_event.dart';
import 'package:stackwallet/services/tor_service.dart';
import 'package:stackwallet/utilities/prefs.dart';
import 'package:stackwallet/utilities/test_node_connection.dart';
import 'package:stackwallet/utilities/tor_plain_net_option_enum.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

import '../wallets/support/grin_fakes.dart' show FakeTorService;

void main() {
  test('while Tor is not connected the node form tests a node the way its '
      'wallet connects to it', () async {
    final node = _Lightwalletd();
    final server = Server.create(services: [node]);
    await server.serve(address: InternetAddress.loopbackIPv4, port: 0);
    addTearDown(server.shutdown);
    Future<bool> passes(
      TorPlainNetworkOption option, {
      required bool killSwitch,
    }) {
      final container = ProviderContainer(
        overrides: [
          prefsChangeNotifierProvider.overrideWithValue(_Prefs(killSwitch)),
          pTorService.overrideWithValue(
            FakeTorService()..current = TorConnectionStatus.connecting,
          ),
        ],
      );
      addTearDown(container.dispose);
      return testNodeConnection(
        context: _Context(),
        nodeFormData: NodeFormData()
          ..host = '127.0.0.1'
          ..port = server.port
          ..useSSL = false
          ..netOption = option,
        cryptoCurrency: Zcash(CryptoCurrencyNetwork.main),
        read: container.read,
      );
    }

    // Directly, unless the kill switch or the node keeps it from that.
    expect(await passes(TorPlainNetworkOption.both, killSwitch: false), isTrue);
    final asked = node.asked;
    expect(asked, greaterThan(0));
    expect(await passes(TorPlainNetworkOption.both, killSwitch: true), isFalse);
    expect(await passes(TorPlainNetworkOption.tor, killSwitch: false), isFalse);
    expect(node.asked, asked);
  });
}

class _Context extends Fake implements BuildContext {}

class _Prefs extends ChangeNotifier implements Prefs {
  _Prefs(this.torKillSwitch);

  @override
  final bool torKillSwitch;

  @override
  bool get useTor => true;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// The two requests that the test of a node makes.
class _Lightwalletd extends Service {
  _Lightwalletd() {
    void answer(String name, List<int> Function() reply) => $addMethod(
      ServiceMethod<List<int>, List<int>>(
        name,
        (ServiceCall _, Future<List<int>> request) async {
          await request;
          asked++;
          return reply();
        },
        false,
        false,
        (request) => request,
        (reply) => reply,
      ),
    );
    answer(
      'GetLightdInfo',
      () => zcash.LightdInfo(
        chainName: 'main',
        lightwalletProtocolVersion: 'v0.5.0',
      ).writeToBuffer(),
    );
    // Height 42, and a hash.
    answer('GetLatestBlock', () => [8, 42, 18, 32, ...List.filled(32, 1)]);
  }

  int asked = 0;

  @override
  String get $name => 'cash.z.wallet.sdk.rpc.CompactTxStreamer';
}
