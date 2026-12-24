import 'package:dropdown_button2/dropdown_button2.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/app_config.dart';
import 'package:stackwallet/models/isar/stack_theme.dart';
import 'package:stackwallet/pages/address_book_views/subviews/coin_select_sheet.dart';
import 'package:stackwallet/pages/address_book_views/subviews/new_contact_address_entry_form.dart';
import 'package:stackwallet/providers/global/prefs_provider.dart';
import 'package:stackwallet/providers/ui/address_book_providers/address_entry_data_provider.dart';
import 'package:stackwallet/themes/coin_icon_provider.dart';
import 'package:stackwallet/themes/coin_image_provider.dart';
import 'package:stackwallet/themes/stack_colors.dart';
import 'package:stackwallet/utilities/clipboard_interface.dart';
import 'package:stackwallet/utilities/prefs.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';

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

  testWidgets('editing a mixed contact keeps only its selected hidden coin', (
    tester,
  ) async {
    final theme = StackTheme.fromJson(json: lightThemeJsonMap);
    final container = ProviderContainer(
      overrides: [
        prefsChangeNotifierProvider.overrideWithValue(
          _Prefs(showTestNetCoins: false),
        ),
        coinIconProvider.overrideWithProvider(
          (coin) =>
              Provider((ref) => 'test/sample_data/light/assets/dummy.svg'),
        ),
      ],
    );
    addTearDown(container.dispose);
    final main = Monero(CryptoCurrencyNetwork.main);
    final stage = Monero(CryptoCurrencyNetwork.stage);
    container.read(addressEntryDataProvider(0)).coin = main;
    container.read(addressEntryDataProvider(1)).coin = stage;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: ThemeData(
            extensions: [StackColors.fromStackColorTheme(theme)],
          ),
          home: Scaffold(
            body: SingleChildScrollView(
              child: Column(
                children: [
                  for (final id in [0, 1])
                    NewContactAddressEntryForm(
                      id: id,
                      clipboard: FakeClipboard(),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    final menus = tester
        .widgetList<DropdownButton2<CryptoCurrency>>(
          find.byType(DropdownButton2<CryptoCurrency>),
        )
        .toList();
    expect(menus.map((menu) => menu.value), [main, stage]);
    Iterable<CryptoCurrency?> testCoins(int index) => menus[index].items!
        .map((item) => item.value)
        .where((coin) => coin!.network.isTestNet);
    expect(testCoins(0), isEmpty);
    expect(testCoins(1), [stage]);

    menus[1].onChanged!(main);
    await tester.pumpAndSettle();
    final edited = tester.widget<DropdownButton2<CryptoCurrency>>(
      find.byType(DropdownButton2<CryptoCurrency>).last,
    );
    expect(edited.value, main);
    expect(edited.items!.map((item) => item.value), isNot(contains(stage)));
  });
}
