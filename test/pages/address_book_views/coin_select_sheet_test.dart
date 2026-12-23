import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/app_config.dart';
import 'package:stackwallet/models/isar/stack_theme.dart';
import 'package:stackwallet/pages/address_book_views/subviews/coin_select_sheet.dart';
import 'package:stackwallet/providers/global/prefs_provider.dart';
import 'package:stackwallet/themes/coin_image_provider.dart';
import 'package:stackwallet/themes/stack_colors.dart';
import 'package:stackwallet/utilities/prefs.dart';
import 'package:stackwallet/wallets/crypto_currency/coins/firo.dart';

import '../../sample_data/theme_json.dart';

class _Prefs extends ChangeNotifier implements Prefs {
  _Prefs({required this.showTestNetCoins});

  @override
  final bool showTestNetCoins;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  Future<List<String?>> listedCoins(
    WidgetTester tester, {
    required bool showTestNetCoins,
  }) async {
    // Tall enough that the lazily built list builds every row.
    tester.view.physicalSize = const Size(800, 20000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final theme = StackTheme.fromJson(json: lightThemeJsonMap);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          prefsChangeNotifierProvider.overrideWithValue(
            _Prefs(showTestNetCoins: showTestNetCoins),
          ),
          coinImageProvider.overrideWithProvider(
            (coin) => Provider((ref) => "coin.svg"),
          ),
        ],
        child: MaterialApp(
          theme: ThemeData(
            extensions: [StackColors.fromStackColorTheme(theme)],
          ),
          home: const Scaffold(body: CoinSelectSheet()),
        ),
      ),
    );

    return tester
        .widgetList<Text>(
          find.descendant(
            of: find.byType(RawMaterialButton),
            matching: find.byType(Text),
          ),
        )
        .map((e) => e.data)
        .toList();
  }

  testWidgets("test coins are not listed when test coins are hidden", (
    tester,
  ) async {
    final listed = await listedCoins(tester, showTestNetCoins: false);

    expect(
      listed,
      AppConfig.coins
          .where((e) => !e.network.isTestNet)
          .map((e) => e.prettyName)
          .toList(),
    );
  });

  testWidgets("test coins are listed when test coins are shown", (
    tester,
  ) async {
    final listed = await listedCoins(tester, showTestNetCoins: true);

    expect(
      listed,
      AppConfig.coins
          .where((e) => !(e is Firo && e.network.isTestNet))
          .map((e) => e.prettyName)
          .toList(),
    );
  });
}
