import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/models/balance.dart';
import 'package:stackwallet/pages/token_view/sub_widgets/my_token_select_item.dart';
import 'package:stackwallet/pages/token_view/sub_widgets/sol_token_select_item.dart';
import 'package:stackwallet/networking/http.dart';
import 'package:stackwallet/services/ethereum/ethereum_api.dart';
import 'package:stackwallet/wallets/isar/providers/eth/token_balance_provider.dart';
import 'package:stackwallet/wallets/isar/providers/solana/sol_token_balance_provider.dart';
import 'package:stackwallet/wallets/isar/providers/wallet_info_provider.dart';

import '../../../support/wallet_opening_fakes.dart';
import '../../send_view/support/fake_wallets.dart';
import '../../send_view/support/send_view_harness.dart';

class _SilentServer extends HTTP {
  @override
  Future<Response> get({
    required Uri url,
    Map<String, String>? headers,
    required ({InternetAddress host, int port})? proxyInfo,
    Duration? connectionTimeout,
  }) => Completer<Response>().future;
}

void main() {
  setUpAll(setUpSendViews);

  for (final desktop in [false, true]) {
    final layout = desktop ? "desktop" : "mobile";

    testWidgets("a Solana token that fails to load leaves its list open "
        "($layout)", (tester) async {
      final wallet = SolanaWalletOfFailingTokens();
      await pumpWalletOpener(
        tester,
        wallet: wallet,
        desktop: desktop,
        view: SolTokenSelectItem(
          walletId: wallet.walletId,
          token: testSolContract,
        ),
        overrides: [
          pSolanaTokenBalance.overrideWithProvider(
            (_) => Provider((_) => Balance.zeroWith(fractionDigits: 6)),
          ),
        ],
      );

      await failTokenLoad(tester, find.text(testSolContract.name));
    });

    testWidgets("an Ethereum token that fails to load is opened after the "
        "failure dialog ($layout)", (tester) async {
      final wallet = EthereumWalletOfFailingTokens();
      final routes = RecordedRoutes();
      final server = EthereumAPI.client;
      addTearDown(() => EthereumAPI.client = server);
      // The item fetches its balance at start, then saves it.
      EthereumAPI.client = _SilentServer();
      await pumpWalletOpener(
        tester,
        wallet: wallet,
        desktop: desktop,
        view: MyTokenSelectItem(
          walletId: wallet.walletId,
          token: testEthContract,
        ),
        overrides: [
          pWalletReceivingAddress(wallet.walletId).overrideWithValue("0x0"),
          pTokenBalance.overrideWithProvider(
            (_) => Provider((_) => Balance.zeroWith(fractionDigits: 6)),
          ),
        ],
        onGenerateRoute: routes.generate,
      );

      await failTokenLoad(tester, find.text(testEthContract.name));
      expect(routes.arguments, [wallet.walletId]);
    });
  }
}
