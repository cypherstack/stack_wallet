import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/utxo.dart';
import 'package:stackwallet/models/isar/stack_theme.dart';
import 'package:stackwallet/pages/bip39_migration/bip39_migration_view.dart';
import 'package:stackwallet/services/bip39_migration.dart';
import 'package:stackwallet/themes/stack_colors.dart';

import '../../sample_data/theme_json.dart';

final _utxo = UTXO(
  walletId: 'w',
  txid: 'aa',
  vout: 0,
  value: 1,
  name: '',
  isBlocked: false,
  blockedReason: null,
  isCoinbase: false,
  blockHash: null,
  blockHeight: null,
  blockTime: null,
);

Bip39MigrationStatus _status({
  bool passphrase = true,
  bool standard = false,
  String? partner,
  bool oldPath = false,
}) => Bip39MigrationStatus(
  passphraseChanges: passphrase,
  usesStandardPassphrase: standard,
  partnerWalletId: partner,
  oldPathUtxos: oldPath ? [_utxo] : const [],
);

void main() {
  final theme = StackTheme.fromJson(json: lightThemeJsonMap);
  late List<String> calls;

  Future<void> pump(
    WidgetTester tester,
    Bip39MigrationStatus status, {
    String? partnerName,
    bool isEthereum = false,
    List<(Bip39MigrationBalance, String)> moves = const [],
  }) async {
    calls = [];
    await tester.binding.setSurfaceSize(const Size(500, 1400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(extensions: [StackColors.fromStackColorTheme(theme)]),
        home: Scaffold(
          body: Bip39MigrationPanel(
            walletName: 'Savings',
            coinName: 'eCash',
            status: status,
            partnerName: partnerName,
            isEthereum: isEthereum,
            moves: moves,
            oldPathAmount: '1.00 XEC',
            onAddPartner: () => calls.add('add'),
            onMove: (kind) => calls.add('move ${kind.name}'),
            onSweepOldPath: () => calls.add('sweep'),
          ),
        ),
      ),
    );
  }

  testWidgets('old Stack wallet offers a standard wallet', (tester) async {
    await pump(tester, _status());
    expect(find.textContaining('still uses the old derivation'), findsOne);
    expect(find.text('Add standard wallet'), findsOne);
    await tester.tap(find.byKey(const Key('bip39MigrationAddPartner')));
    expect(calls, ['add']);
  });

  testWidgets('standard wallet offers to look for old funds', (tester) async {
    await pump(tester, _status(standard: true));
    expect(find.textContaining('uses the standard derivation'), findsOne);
    expect(find.text('Find old Stack funds'), findsOne);
  });

  testWidgets('with a partner, each balance moves to the standard wallet', (
    tester,
  ) async {
    await pump(
      tester,
      _status(standard: true, partner: 'p'),
      partnerName: 'Savings (old Stack)',
      moves: const [
        (Bip39MigrationBalance.main, '1 FIRO'),
        (Bip39MigrationBalance.spark, '2 FIRO'),
      ],
    );
    expect(find.byKey(const Key('bip39MigrationAddPartner')), findsNothing);
    expect(find.text('Balance in Savings (old Stack): 1 FIRO'), findsOne);
    expect(find.text('Spark balance in Savings (old Stack): 2 FIRO'), findsOne);
    expect(find.text('Move to Savings'), findsNWidgets(2));
    await tester.tap(find.byKey(const Key('bip39MigrationMove_spark')));
    await tester.tap(find.byKey(const Key('bip39MigrationMove_main')));
    expect(calls, ['move spark', 'move main']);
  });

  testWidgets('with a partner and nothing to move', (tester) async {
    await pump(
      tester,
      _status(partner: 'p'),
      partnerName: 'Savings (standard)',
    );
    expect(find.textContaining('Savings has nothing to move'), findsOne);
  });

  testWidgets('Ethereum says to move tokens first', (tester) async {
    await pump(
      tester,
      _status(partner: 'p'),
      partnerName: 'Savings (standard)',
      isEthereum: true,
      moves: const [(Bip39MigrationBalance.main, '1 ETH')],
    );
    expect(find.textContaining('Tokens are not moved here'), findsOne);
  });

  testWidgets('old eCash addresses can be swept', (tester) async {
    await pump(tester, _status(passphrase: false, oldPath: true));
    expect(find.text('Passphrase derivation'), findsNothing);
    expect(find.text('Old eCash addresses'), findsOne);
    expect(find.text('On old addresses: 1.00 XEC'), findsOne);
    await tester.tap(find.byKey(const Key('bip39MigrationSweepOldPath')));
    expect(calls, ['sweep']);
  });

  testWidgets('nothing to migrate', (tester) async {
    await pump(tester, Bip39MigrationStatus.none);
    expect(find.text('Nothing to migrate in this wallet.'), findsOne);
  });
}
