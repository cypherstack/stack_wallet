import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/models/isar/stack_theme.dart';
import 'package:stackwallet/pages/add_wallet_views/restore_wallet_view/sub_widgets/nano_derivation_dialog.dart';
import 'package:stackwallet/themes/stack_colors.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/wallet/impl/nano_wallet.dart';
import 'package:stackwallet/wallets/wallet/wallet_mixin_interfaces/nano_interface.dart';

import '../../sample_data/theme_json.dart';

const _legacy =
    'nano_3msh5b7t9fsge5dna87xgj5pszhqzx4xbx4jj98k1uiq9s7qzipuxburz59w';
const _bip39 =
    'nano_3yyipbgtnd7183k61nkh5mxnt9wpsfhto95mksdqj6s7p45mwj9osai7asad';

class _Wallet extends NanoWallet {
  _Wallet(this.used) : super(CryptoCurrencyNetwork.main);

  /// Which addresses the node reports as used, or null if it can't be
  /// reached.
  final Set<String>? used;
  int checks = 0;

  @override
  Future<String> nanoAddressFor(NanoDerivation derivation) async =>
      derivation == NanoDerivation.legacy ? _legacy : _bip39;

  @override
  Future<bool> nanoAccountIsUsed(String address) async {
    checks++;
    if (used == null) throw Exception('offline');
    return used!.contains(address);
  }
}

void main() {
  final theme = StackTheme.fromJson(json: lightThemeJsonMap);

  // Pumps a page that runs chooseNanoRestoreDerivation and keeps the result.
  Future<NanoDerivation? Function()> start(
    WidgetTester tester,
    _Wallet wallet,
  ) async {
    NanoDerivation? result;
    await tester.binding.setSurfaceSize(const Size(420, 920));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(extensions: [StackColors.fromStackColorTheme(theme)]),
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                result = await chooseNanoRestoreDerivation(
                  context: context,
                  wallet: wallet,
                );
              },
              child: const Text('restore'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('restore'));
    await tester.pumpAndSettle();
    return () => result;
  }

  testWidgets('uses the only scheme with history without asking', (
    tester,
  ) async {
    for (final (used, expected) in [
      ({_legacy}, NanoDerivation.legacy),
      ({_bip39}, NanoDerivation.bip39),
    ]) {
      final wallet = _Wallet(used);
      final result = await start(tester, wallet);
      expect(find.byType(NanoDerivationDialog), findsNothing);
      expect(result(), expected);
      expect(wallet.checks, 2);
    }
  });

  for (final (name, used, status) in [
    ('both used', {_legacy, _bip39}, 'Both addresses below have been used.'),
    ('neither used', <String>{}, 'Neither address below has been used yet.'),
    ('offline', null, 'Stack Wallet could not check the network.'),
  ]) {
    testWidgets('asks when $name', (tester) async {
      final result = await start(tester, _Wallet(used));
      expect(find.byType(NanoDerivationDialog), findsOneWidget);
      expect(find.textContaining(status), findsOneWidget);
      expect(find.text(_legacy), findsOneWidget);
      expect(find.text(_bip39), findsOneWidget);
      expect(find.textContaining('Natrium'), findsOneWidget);
      expect(find.textContaining('Ledger'), findsOneWidget);

      await tester.tap(find.byKey(const Key('nanoDerivationBip39Option')));
      await tester.pumpAndSettle();
      expect(find.byType(NanoDerivationDialog), findsNothing);
      expect(result(), NanoDerivation.bip39);
    });
  }

  testWidgets('the legacy option returns legacy', (tester) async {
    final result = await start(tester, _Wallet(const {}));
    await tester.tap(find.byKey(const Key('nanoDerivationLegacyOption')));
    await tester.pumpAndSettle();
    expect(result(), NanoDerivation.legacy);
  });

  testWidgets('no dialog once the restore was cancelled', (tester) async {
    NanoDerivation? result = NanoDerivation.legacy;
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(extensions: [StackColors.fromStackColorTheme(theme)]),
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              result = await chooseNanoRestoreDerivation(
                context: context,
                wallet: _Wallet(null),
                isCancelled: () => true,
              );
            },
            child: const Text('restore'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('restore'));
    await tester.pumpAndSettle();
    expect(find.byType(NanoDerivationDialog), findsNothing);
    expect(result, isNull);
  });

  testWidgets('back does not dismiss the dialog', (tester) async {
    await start(tester, _Wallet(const {}));
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(NanoDerivationDialog), findsOneWidget);
  });
}
