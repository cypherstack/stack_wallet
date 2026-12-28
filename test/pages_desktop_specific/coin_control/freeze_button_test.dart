import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
import 'package:platform/platform.dart' as platform;
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/utxo.dart';
import 'package:stackwallet/models/isar/stack_theme.dart';
import 'package:stackwallet/pages_desktop_specific/coin_control/freeze_button.dart';
import 'package:stackwallet/pages_desktop_specific/coin_control/utxo_row.dart';
import 'package:stackwallet/themes/stack_colors.dart';
import 'package:stackwallet/utilities/util.dart';

import '../../sample_data/theme_json.dart';
import '../../support/isar_test_utils.dart';

void main() {
  late Directory directory;
  late Isar isar;

  setUp(() async {
    await initializeTestIsar();
    directory = await Directory.systemTemp.createTemp('freeze_button_');
    isar = await Isar.open(
      [UTXOSchema],
      directory: directory.path,
      name: 'freeze-button',
      inspector: false,
    );
    await MainDB.instance.initMainDB(mock: isar);
  });

  tearDown(() async {
    if (isar.isOpen) {
      await isar.close().timeout(
        const Duration(seconds: 5),
        onTimeout: () => false,
      );
    }
    await directory.delete(recursive: true);
  });

  UTXO coin(int vout, {bool frozen = false}) => UTXO(
    walletId: 'wallet',
    txid: 'txid',
    vout: vout,
    value: 1000,
    name: '',
    isBlocked: frozen,
    blockedReason: null,
    isCoinbase: false,
    blockHash: null,
    blockHeight: 1,
    blockTime: 1,
  );

  List<UTXO> receive(List<UTXO> coins) {
    isar.writeTxnSync(() => isar.utxos.putAllSync(coins));
    return coins;
  }

  void spend(UTXO coin) =>
      isar.writeTxnSync(() => isar.utxos.deleteSync(coin.id));

  bool frozen(UTXO coin) => isar.utxos.getSync(coin.id)!.isBlocked;

  Future<void> pumpButton(WidgetTester tester, List<UTXO> selected) async {
    final previousPlatform = Util.layoutPlatform;
    Util.layoutPlatform = platform.FakePlatform(operatingSystem: 'linux');
    addTearDown(() => Util.layoutPlatform = previousPlatform);
    final theme = StackTheme.fromJson(json: lightThemeJsonMap);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(extensions: [StackColors.fromStackColorTheme(theme)]),
        home: Scaffold(
          body: Center(
            child: FreezeButton(
              // As the coin control view keys it.
              key: Key("${selected.length}"),
              selectedUTXOs: {
                for (final coin in selected) UtxoRowData(coin.id, true),
              },
            ),
          ),
        ),
      ),
    );
  }

  // The database answers in real time only.
  Future<void> wait(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 500 && !done(); i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    expect(done(), isTrue);
  }

  // The button relabels itself once it is told of the write.
  Future<void> press(WidgetTester tester, String label, String next) async {
    await tester.runAsync(() => tester.tap(find.text(label)));
    await wait(tester, () => find.text(next).evaluate().isNotEmpty);
  }

  // The button reads a coin again each time it is told of a change, and the
  // database waits for the reads under way before it closes. They end once
  // the button is gone.
  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    var closed = false;
    unawaited(isar.close().then((_) => closed = true));
    await wait(tester, () => closed);
  }

  testWidgets('freezes and unfreezes the coins that are left when a selected '
      'coin was spent', (tester) async {
    final coins = receive([coin(0), coin(1), coin(2, frozen: true)]);
    await pumpButton(tester, coins);
    expect(find.text('Freeze'), findsOneWidget);

    spend(coins[1]);
    await tester.pumpWidget(const SizedBox());
    await pumpButton(tester, coins);
    expect(tester.takeException(), isNull);
    expect(find.text('Freeze'), findsOneWidget);

    await press(tester, 'Freeze', 'Unfreeze');
    expect(tester.takeException(), isNull);
    expect(frozen(coins[0]), isTrue);
    expect(frozen(coins[2]), isTrue);
    expect(isar.utxos.getSync(coins[1].id), isNull);

    await press(tester, 'Unfreeze', 'Freeze');
    expect(tester.takeException(), isNull);
    await wait(tester, () => !frozen(coins[2]));
    expect(frozen(coins[0]), isFalse);
    expect(isar.utxos.getSync(coins[1].id), isNull);

    await close(tester);
  });

  testWidgets('keeps its label and writes nothing when every selected coin '
      'was spent', (tester) async {
    final coins = receive([coin(0), coin(1, frozen: true)]);
    coins.forEach(spend);

    await pumpButton(tester, coins);
    expect(tester.takeException(), isNull);
    expect(find.text('Freeze'), findsOneWidget);

    await tester.tap(find.text('Freeze'));
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(isar.utxos.countSync(), 0);

    await close(tester);
  });

  testWidgets('stops watching its coins once it is gone', (tester) async {
    final coins = receive([coin(0)]);
    await pumpButton(tester, coins);
    await tester.pumpWidget(const SizedBox());

    // A change the button is told of starts a read, which the database
    // would wait for.
    await tester.runAsync(
      () => MainDB.instance.putUTXOs([coins[0].copyWith(isBlocked: true)]),
    );
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    final closed = await tester.runAsync(
      () => isar
          .close()
          .then((_) => true)
          .timeout(const Duration(seconds: 2), onTimeout: () => false),
    );
    expect(closed, isTrue);
  });
}
