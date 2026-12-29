import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:platform/platform.dart' as platform;
import 'package:stackwallet/models/isar/stack_theme.dart';
import 'package:stackwallet/pages/add_wallet_views/restore_wallet_view/restore_options_view/restore_options_view.dart';
import 'package:stackwallet/pages/add_wallet_views/restore_wallet_view/restore_options_view/sub_widgets/restore_from_date_picker.dart';
import 'package:stackwallet/pages/add_wallet_views/restore_wallet_view/restore_options_view/sub_widgets/restore_options_next_button.dart';
import 'package:stackwallet/pages/add_wallet_views/restore_wallet_view/restore_wallet_view.dart';
import 'package:stackwallet/providers/ui/verify_recovery_phrase/mnemonic_word_count_state_provider.dart';
import 'package:stackwallet/themes/stack_colors.dart';
import 'package:stackwallet/themes/theme_service.dart';
import 'package:stackwallet/utilities/util.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/widgets/custom_buttons/blue_text_button.dart';
import 'package:tuple/tuple.dart';

import '../../sample_data/theme_json.dart';

void main() {
  late platform.Platform originalPlatform;

  setUp(() => originalPlatform = Util.layoutPlatform);
  tearDown(() => Util.layoutPlatform = originalPlatform);

  /// Pumps the restore options of [coin] and returns the arguments the
  /// restore view is opened with, once it is.
  Future<List<Object?>> pump(WidgetTester tester, CryptoCurrency coin) async {
    final theme = StackTheme.fromJson(json: lightThemeJsonMap);
    final opened = <Object?>[];
    tester.view.physicalSize = const Size(1200, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          pThemeService.overrideWithValue(_TestThemeService(theme)),
          // The screen before this one sets the phrase length.
          mnemonicWordCountStateProvider.overrideWithValue(
            StateController(coin.defaultSeedPhraseLength),
          ),
        ],
        child: MaterialApp(
          theme: ThemeData(
            extensions: [StackColors.fromStackColorTheme(theme)],
          ),
          home: RestoreOptionsView(walletName: 'restored', coin: coin),
          onGenerateRoute: (settings) {
            expect(settings.name, RestoreWalletView.routeName);
            opened.add(settings.arguments);
            return MaterialPageRoute<void>(builder: (_) => const SizedBox());
          },
        ),
      ),
    );
    await tester.pump();
    return opened;
  }

  Finder toggle(String text) => find.byWidgetPredicate(
    (widget) => widget is CustomTextButton && widget.text == text,
  );

  bool nextEnabled(WidgetTester tester) =>
      tester
          .widget<RestoreOptionsNextButton>(
            find.byType(RestoreOptionsNextButton),
          )
          .onPressed !=
      null;

  Future<void> enterHeight(WidgetTester tester, String height) async {
    await tester.enterText(
      find.widgetWithText(TextField, 'Start scanning from...'),
      height,
    );
    // The view reads the field in a frame callback.
    await tester.pump();
    await tester.pump();
  }

  for (final os in ['android', 'linux']) {
    testWidgets('$os: a Zcash restore takes a block height, and waits for '
        'one', (tester) async {
      Util.layoutPlatform = platform.FakePlatform(operatingSystem: os);
      final opened = await pump(tester, Zcash(CryptoCurrencyNetwork.main));

      await tester.tap(toggle('Use block height'));
      await tester.pump();
      expect(find.text('Block height'), findsOneWidget);
      expect(toggle('Use date'), findsOneWidget);
      expect(nextEnabled(tester), isFalse);

      await enterHeight(tester, '0');
      expect(nextEnabled(tester), isFalse);

      await enterHeight(tester, '2500000');
      expect(nextEnabled(tester), isTrue);

      await tester.tap(find.byType(RestoreOptionsNextButton));
      await tester.pumpAndSettle();
      final arguments = opened.single! as Tuple5;
      expect(arguments.item2, Zcash(CryptoCurrencyNetwork.main));
      expect(arguments.item4, 2500000);
    });

    testWidgets('$os: a Zcash restore takes a date, and scans from a height '
        'a little before it', (tester) async {
      Util.layoutPlatform = platform.FakePlatform(operatingSystem: os);
      final zcash = Zcash(CryptoCurrencyNetwork.main);
      final opened = await pump(tester, zcash);

      expect(find.text('Choose start date'), findsOneWidget);
      expect(toggle('Use block height'), findsOneWidget);
      expect(nextEnabled(tester), isTrue);

      // The first of this month, in the date picker.
      await tester.tap(find.byType(RestoreFromDatePicker));
      // The phone layout waits for the keyboard to close first.
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      await tester.tap(find.text('1'));
      await tester.pump();
      await tester.tap(find.text('Ok'));
      await tester.pumpAndSettle();

      await tester.tap(find.byType(RestoreOptionsNextButton));
      await tester.pumpAndSettle();
      final now = DateTime.now();
      final arguments = opened.single! as Tuple5;
      expect(
        arguments.item4,
        zcash.restoreHeightFromDate(DateTime(now.year, now.month)),
      );
    });

    testWidgets('$os: a Zcash restore without a date scans from Sapling '
        'activation', (tester) async {
      Util.layoutPlatform = platform.FakePlatform(operatingSystem: os);
      final opened = await pump(tester, Zcash(CryptoCurrencyNetwork.main));

      await tester.tap(find.byType(RestoreOptionsNextButton));
      await tester.pumpAndSettle();
      final arguments = opened.single! as Tuple5;
      expect(arguments.item4, 419200);
    });
  }

  testWidgets('other coins keep the choice between a date and a height', (
    tester,
  ) async {
    Util.layoutPlatform = platform.FakePlatform(operatingSystem: 'android');
    await pump(tester, Epiccash(CryptoCurrencyNetwork.main));

    expect(find.text('Choose start date'), findsOneWidget);
    expect(toggle('Use block height'), findsOneWidget);
    // A restore by date needs no height.
    expect(nextEnabled(tester), isTrue);

    await tester.tap(toggle('Use block height'));
    await tester.pump();
    expect(find.text('Block height'), findsOneWidget);
    expect(toggle('Use date'), findsOneWidget);
  });

  testWidgets('a coin restored without a height goes on with none', (
    tester,
  ) async {
    Util.layoutPlatform = platform.FakePlatform(operatingSystem: 'android');
    final opened = await pump(tester, Bitcoin(CryptoCurrencyNetwork.main));

    expect(find.text('Block height'), findsNothing);
    expect(find.text('Choose start date'), findsNothing);
    expect(nextEnabled(tester), isTrue);

    await tester.tap(find.byType(RestoreOptionsNextButton));
    await tester.pumpAndSettle();
    final arguments = opened.single! as Tuple5;
    expect(arguments.item2, Bitcoin(CryptoCurrencyNetwork.main));
    expect(arguments.item4, 0);
  });
}

class _TestThemeService extends Fake implements ThemeService {
  _TestThemeService(this.theme);

  final StackTheme theme;

  @override
  StackTheme? getTheme({required String themeId}) => theme;
}
