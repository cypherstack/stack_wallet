import 'package:decimal/decimal.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/models/isar/stack_theme.dart';
import 'package:stackwallet/pages_desktop_specific/my_stack_view/wallet_summary_table.dart';
import 'package:stackwallet/providers/global/locale_provider.dart';
import 'package:stackwallet/providers/global/prefs_provider.dart';
import 'package:stackwallet/services/locale_service.dart';
import 'package:stackwallet/themes/stack_colors.dart';
import 'package:stackwallet/utilities/prefs.dart';
import 'package:stackwallet/utilities/util.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';

import '../sample_data/theme_json.dart';

class _Locale extends LocaleService {
  String value = 'en_US';

  @override
  String get locale => value;

  void change(String next) {
    value = next;
    notifyListeners();
  }
}

class _Prefs extends ChangeNotifier implements Prefs {
  @override
  String get currency => 'USD';

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets('fiat prices rebuild when the number format changes', (
    tester,
  ) async {
    final locale = _Locale();
    final theme = StackTheme.fromJson(json: lightThemeJsonMap);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          prefsChangeNotifierProvider.overrideWithValue(_Prefs()),
          localeServiceChangeNotifierProvider.overrideWithValue(locale),
        ],
        child: MaterialApp(
          theme: ThemeData(
            extensions: [StackColors.fromStackColorTheme(theme)],
          ),
          home: Scaffold(
            body: TablePriceInfo(
              coin: Bitcoin(CryptoCurrencyNetwork.main),
              price: (value: Decimal.parse('1.23'), change24h: 0),
            ),
          ),
        ),
      ),
    );

    expect(find.text('1.23 USD/BTC'), findsOneWidget);

    locale.change(
      Util.deviceNumberFormat(
        locale: 'en_US',
        decimalSeparator: ',',
        groupingSeparator: '.',
      ),
    );
    await tester.pump();

    expect(find.text('1,23 USD/BTC'), findsOneWidget);
  });
}
