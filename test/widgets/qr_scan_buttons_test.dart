import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:platform/platform.dart';
import 'package:stackwallet/models/isar/stack_theme.dart';
import 'package:stackwallet/pages/add_wallet_views/frost_ms/restore/restore_frost_ms_wallet_view.dart';
import 'package:stackwallet/pages/settings_views/global_settings_view/manage_nodes_views/add_edit_node_view.dart';
import 'package:stackwallet/providers/global/barcode_scanner_provider.dart';
import 'package:stackwallet/providers/global/secure_store_provider.dart';
import 'package:stackwallet/themes/stack_colors.dart';
import 'package:stackwallet/themes/theme_providers.dart';
import 'package:stackwallet/utilities/flutter_secure_storage_interface.dart';
import 'package:stackwallet/utilities/util.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/widgets/icon_widgets/qrcode_icon.dart';
import 'package:stackwallet/widgets/textfields/frost_step_field.dart';

import '../sample_data/theme_json.dart';
import '../utilities/fake_scanner.dart';

void main() {
  setUp(() {
    final previousPlatform = Util.layoutPlatform;
    addTearDown(() => Util.layoutPlatform = previousPlatform);
    Util.layoutPlatform = FakePlatform(operatingSystem: "linux");
  });

  Future<void> pumpView(
    WidgetTester tester,
    Widget view, {
    required String? scanned,
  }) async {
    tester.view.physicalSize = const Size(1200, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final theme = StackTheme.fromJson(json: lightThemeJsonMap);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          pBarcodeScanner.overrideWithValue(FakeScanner(scanned)),
          secureStoreProvider.overrideWithValue(FakeSecureStorage()),
          themeProvider.overrideWithValue(StateController(theme)),
        ],
        child: MaterialApp(
          theme: ThemeData(
            extensions: [StackColors.fromStackColorTheme(theme)],
          ),
          // The node form's buttons overflow at the width of the test font.
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(.8)),
            child: child!,
          ),
          home: Scaffold(body: view),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> pumpAndScan(
    WidgetTester tester,
    Widget view, {
    required String? scanned,
  }) async {
    await pumpView(tester, view, scanned: scanned);

    await tester.tap(find.byType(QrCodeIcon));
    await tester.pumpAndSettle();
  }

  Widget nodeForm() => AddEditNodeView(
    viewType: AddEditNodeViewType.add,
    coin: Monero(CryptoCurrencyNetwork.main),
    nodeId: null,
    routeOnSuccessOrDelete: "/",
  );

  for (final (layout, system) in [
    ("desktop", "linux"),
    ("mobile", "android"),
  ]) {
    testWidgets("a scanned node fills the form of a new node on $layout", (
      tester,
    ) async {
      Util.layoutPlatform = FakePlatform(operatingSystem: system);

      await pumpAndScan(
        tester,
        nodeForm(),
        scanned: "xmrrpc://node.example:18081?label=Node",
      );

      expect(find.text("node.example"), findsOneWidget);
    });
  }

  testWidgets("a closed scanner leaves the form of a new node empty on "
      "desktop", (tester) async {
    await pumpAndScan(tester, nodeForm(), scanned: null);

    expect(
      tester
          .widget<TextField>(
            find.byKey(const Key("addCustomNodeNodeAddressFieldKey")),
          )
          .controller!
          .text,
      isEmpty,
    );
  });

  testWidgets("a scanned config fills the restore of a FROST wallet on "
      "desktop", (tester) async {
    await pumpAndScan(
      tester,
      RestoreFrostMsWalletView(
        walletName: "wallet",
        frostCurrency: BitcoinFrost(CryptoCurrencyNetwork.main),
      ),
      scanned: "config",
    );

    expect(find.text("config"), findsOneWidget);
  });

  testWidgets("a scanned text fills a FROST step field on desktop", (
    tester,
  ) async {
    final controller = TextEditingController();
    addTearDown(controller.dispose);
    final focusNode = FocusNode();
    addTearDown(focusNode.dispose);

    await pumpAndScan(
      tester,
      FrostStepField(
        controller: controller,
        focusNode: focusNode,
        onChanged: (_) {},
        showQrScanOption: true,
      ),
      scanned: "step data",
    );

    expect(controller.text, "step data");
  });

  testWidgets("a closed scanner leaves the restore of a FROST wallet empty on "
      "desktop", (tester) async {
    await pumpAndScan(
      tester,
      RestoreFrostMsWalletView(
        walletName: "wallet",
        frostCurrency: BitcoinFrost(CryptoCurrencyNetwork.main),
      ),
      scanned: null,
    );

    expect(
      tester
          .widgetList<EditableText>(find.byType(EditableText))
          .map((field) => field.controller.text),
      everyElement(isEmpty),
    );
  });

  testWidgets("a closed scanner leaves a FROST step field empty on desktop", (
    tester,
  ) async {
    final controller = TextEditingController();
    addTearDown(controller.dispose);
    final focusNode = FocusNode();
    addTearDown(focusNode.dispose);

    await pumpAndScan(
      tester,
      FrostStepField(
        controller: controller,
        focusNode: focusNode,
        onChanged: (_) {},
        showQrScanOption: true,
      ),
      scanned: null,
    );

    expect(controller.text, isEmpty);
  });

  testWidgets("a scan keeps the focus in a FROST step field on desktop", (
    tester,
  ) async {
    final controller = TextEditingController();
    addTearDown(controller.dispose);
    final focusNode = FocusNode();
    addTearDown(focusNode.dispose);
    await pumpView(
      tester,
      FrostStepField(
        controller: controller,
        focusNode: focusNode,
        onChanged: (_) {},
        showQrScanOption: true,
      ),
      scanned: null,
    );
    focusNode.requestFocus();
    await tester.pump();

    await tester.tap(find.byType(QrCodeIcon));
    await tester.pumpAndSettle();

    expect(focusNode.hasFocus, isTrue);
  });

  testWidgets("a scan keeps the focus in the restore of a FROST wallet on "
      "desktop", (tester) async {
    await pumpView(
      tester,
      RestoreFrostMsWalletView(
        walletName: "wallet",
        frostCurrency: BitcoinFrost(CryptoCurrencyNetwork.main),
      ),
      scanned: null,
    );
    await tester.tap(find.byType(EditableText).first);
    await tester.pump();
    final focused = FocusManager.instance.primaryFocus;

    await tester.tap(find.byType(QrCodeIcon));
    await tester.pumpAndSettle();

    expect(FocusManager.instance.primaryFocus, focused);
  });
}
