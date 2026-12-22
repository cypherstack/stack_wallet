import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show ValueListenable, ValueNotifier;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:platform/platform.dart' as platform;
import 'package:stackwallet/models/isar/stack_theme.dart';
import 'package:stackwallet/models/stack_restoring_ui_state.dart';
import 'package:stackwallet/models/wallet_restore_state.dart';
import 'package:stackwallet/pages/add_wallet_views/new_wallet_recovery_phrase_warning_view/new_wallet_recovery_phrase_warning_view.dart';
import 'package:stackwallet/pages/add_wallet_views/restore_wallet_view/confirm_recovery_dialog.dart';
import 'package:stackwallet/pages/add_wallet_views/restore_wallet_view/restore_wallet_view.dart';
import 'package:stackwallet/pages/add_wallet_views/restore_wallet_view/sub_widgets/restoring_dialog.dart';
import 'package:stackwallet/pages/settings_views/global_settings_view/stack_backup_views/stack_backup_view.dart';
import 'package:stackwallet/pages/settings_views/global_settings_view/stack_backup_views/sub_views/stack_restore_progress_view.dart';
import 'package:stackwallet/pages/settings_views/global_settings_view/stack_backup_views/sub_widgets/restoring_item_card.dart';
import 'package:stackwallet/pages/settings_views/global_settings_view/stack_backup_views/sub_widgets/restoring_wallet_card.dart';
import 'package:stackwallet/providers/global/secure_store_provider.dart';
import 'package:stackwallet/providers/stack_restore/stack_restoring_ui_state_provider.dart';
import 'package:stackwallet/services/zcash_sapling_parameters.dart';
import 'package:stackwallet/themes/coin_icon_provider.dart';
import 'package:stackwallet/themes/stack_colors.dart';
import 'package:stackwallet/themes/theme_service.dart';
import 'package:stackwallet/utilities/clipboard_interface.dart';
import 'package:stackwallet/utilities/enums/stack_restoring_status.dart';
import 'package:stackwallet/utilities/flutter_secure_storage_interface.dart';
import 'package:stackwallet/utilities/util.dart';
import 'package:stackwallet/utilities/zcash_sapling_parameters_gate.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/wallet/impl/zcash_wallet.dart';
import 'package:stackwallet/widgets/custom_buttons/app_bar_icon_button.dart';
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

import '../sample_data/theme_json.dart';
import '../support/wakelock_stand_in.dart';
import '../wallets/support/zcash_test_coins.dart';

/// Real parameters, for what a download returns: they cannot be made
/// otherwise. Of a pair small enough to serve from memory.
late zcash.SaplingProvingParameters _downloaded;

class _MemorySource implements zcash.SaplingParameterSource {
  const _MemorySource();

  @override
  Stream<List<int>> open(zcash.SaplingParameterArtifact artifact) =>
      Stream.value(utf8.encode(artifact.fileName));
}

zcash.SaplingParameterArtifact _artifact(String name) =>
    zcash.SaplingParameterArtifact(
      fileName: name,
      expectedBytes: utf8.encode(name).length,
      sha256Hex: sha256.convert(utf8.encode(name)).toString(),
    );

void main() {
  listZcashCoins();
  late platform.Platform originalPlatform;

  setUpAll(() async {
    standInForWakelock();
    final root = await Directory.systemTemp.createTemp('zcash_gate_');
    addTearDown(() => root.delete(recursive: true));
    _downloaded = await ZcashSaplingParameters(
      cacheRoot: () async => root,
      source: const _MemorySource(),
      manifest: zcash.SaplingParameterManifest(
        version: 'test-v1',
        spend: _artifact('sapling-spend.params'),
        output: _artifact('sapling-output.params'),
      ),
      downloadRefusal: () async => null,
    ).resolve();
  });

  setUp(() => originalPlatform = Util.layoutPlatform);
  tearDown(() => Util.layoutPlatform = originalPlatform);

  /// Shows a button that runs the gate, and returns what the gate said, once
  /// it has said it.
  Future<bool? Function()> pump(
    WidgetTester tester,
    _Parameters parameters, {
    List<ZcashSaplingDownloadSetting> settings = const [],
    EdgeInsets padding = EdgeInsets.zero,
    Color? overlay,
    Color? appBar,
  }) async {
    final theme = StackTheme.fromJson(json: lightThemeJsonMap);
    final colors = StackColors.fromStackColorTheme(theme);
    tester.view.physicalSize = const Size(1200, 2400);
    tester.view.devicePixelRatio = 1;
    tester.view.padding = FakeViewPadding(
      top: padding.top,
      bottom: padding.bottom,
    );
    addTearDown(tester.view.reset);
    bool? result;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [pThemeService.overrideWithValue(_TestThemeService(theme))],
        child: MaterialApp(
          theme: ThemeData(
            extensions: [
              if (overlay == null)
                colors
              else
                colors.copyWith(overlay: overlay),
            ],
          ),
          home: Scaffold(
            appBar: appBar == null ? null : AppBar(backgroundColor: appBar),
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () async =>
                    result = await ensureZcashSaplingParameters(
                      context: context,
                      parameters: parameters,
                      blockingSettings: () async => settings,
                    ),
                child: const Text('Create'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Create'));
    await tester.pump();
    return () => result;
  }

  testWidgets('parameters on the device let the flow go on at once', (
    tester,
  ) async {
    final parameters = _Parameters(installed: true);
    final result = await pump(tester, parameters);
    await tester.pump();

    expect(result(), isTrue);
    expect(parameters.downloads, isEmpty);
    expect(find.byType(Dialog), findsNothing);
  });

  testWidgets('with the default settings the flow waits for the download, '
      'and is shown how far it is', (tester) async {
    final parameters = _Parameters();
    final result = await pump(tester, parameters);
    await tester.pump();

    expect(find.text('Downloading the Sapling parameters'), findsOneWidget);
    expect(find.text('Download the Sapling parameters?'), findsNothing);
    expect(find.text('Connecting'), findsOneWidget);
    parameters.received.value = 12000000;
    await tester.pump();
    expect(find.text('12 of 52\u00a0MB'), findsOneWidget);
    expect(result(), isNull);

    parameters.finish();
    await tester.pumpAndSettle();
    expect(result(), isTrue);
    expect(parameters.downloads, [false]);
    expect(find.text('Downloading the Sapling parameters'), findsNothing);
  });

  for (final desktop in [false, true]) {
    final where = desktop ? 'on the desktop' : 'on a phone';

    testWidgets('a setting that refuses the download asks first, $where', (
      tester,
    ) async {
      if (desktop) {
        Util.layoutPlatform = platform.FakePlatform(operatingSystem: 'linux');
      }
      final parameters = _Parameters();
      final result = await pump(
        tester,
        parameters,
        settings: [ZcashSaplingDownloadSetting.externalCalls],
      );
      await tester.pumpAndSettle();

      expect(find.text('Download the Sapling parameters?'), findsOneWidget);
      // The parameters only make Sapling proofs, and one download serves
      // every Zcash wallet on the device.
      expect(
        find.textContaining(
          'A Zcash wallet needs the Sapling parameters to spend Sapling funds '
          'or pay a Sapling address. They are a one-time download of '
          '52\u00a0MB from download.z.cash, shared by all Zcash wallets on '
          'this device.',
        ),
        findsOneWidget,
      );
      expect(
        find.textContaining(
          'External calls are turned off in the privacy settings. Download '
          'them anyway? The setting stays as it is.',
        ),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('zcash_sapling_confirm')));
      await tester.pump();
      expect(find.text('Downloading the Sapling parameters'), findsOneWidget);

      parameters.finish();
      await tester.pumpAndSettle();
      expect(result(), isTrue);
      // Against the setting, as the user agreed.
      expect(parameters.downloads, [true]);
    });

    testWidgets('no wallet is made when the user declines, $where', (
      tester,
    ) async {
      if (desktop) {
        Util.layoutPlatform = platform.FakePlatform(operatingSystem: 'linux');
      }
      final parameters = _Parameters();
      final result = await pump(
        tester,
        parameters,
        settings: [ZcashSaplingDownloadSetting.wifiOnly],
      );
      await tester.pumpAndSettle();

      expect(
        find.textContaining(
          'This app is set to sync on Wi-Fi only, and this device is not on '
          'Wi-Fi.',
        ),
        findsOneWidget,
      );
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();

      expect(result(), isFalse);
      expect(parameters.downloads, isEmpty);
    });
  }

  testWidgets('a failed download can be tried again', (tester) async {
    final parameters = _Parameters();
    final result = await pump(tester, parameters);
    await tester.pump();

    parameters.fail(
      const ZcashSaplingParameterDownloadRefused('The server said no.'),
    );
    await tester.pumpAndSettle();
    expect(find.text('Download failed'), findsOneWidget);
    expect(find.textContaining('The server said no.'), findsOneWidget);

    await tester.tap(find.byKey(const Key('zcash_sapling_confirm')));
    await tester.pump();
    parameters.finish();
    await tester.pumpAndSettle();

    expect(result(), isTrue);
    expect(parameters.downloads, [false, false]);
  });

  testWidgets('a download tried again after a failure does not ask again '
      'about the setting the user agreed to download against', (tester) async {
    final parameters = _Parameters();
    final result = await pump(
      tester,
      parameters,
      settings: [ZcashSaplingDownloadSetting.externalCalls],
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('zcash_sapling_confirm')));
    await tester.pump();

    parameters.fail(
      const ZcashSaplingParameterDownloadRefused('The server said no.'),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('zcash_sapling_confirm')));
    await tester.pump();

    expect(find.text('Download the Sapling parameters?'), findsNothing);
    expect(find.text('Downloading the Sapling parameters'), findsOneWidget);
    parameters.finish();
    await tester.pumpAndSettle();
    expect(result(), isTrue);
    expect(parameters.downloads, [true, true]);
  });

  testWidgets('every setting that refuses the download is named', (
    tester,
  ) async {
    final parameters = _Parameters();
    final result = await pump(
      tester,
      parameters,
      settings: [
        ZcashSaplingDownloadSetting.externalCalls,
        ZcashSaplingDownloadSetting.wifiOnly,
      ],
    );
    await tester.pumpAndSettle();

    expect(
      find.textContaining(
        'External calls are turned off in the privacy settings. This app is '
        'set to sync on Wi-Fi only, and this device is not on Wi-Fi. '
        'Download them anyway? The settings stay as they are.',
      ),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const Key('zcash_sapling_confirm')));
    await tester.pump();
    parameters.finish();
    await tester.pumpAndSettle();
    expect(result(), isTrue);
    expect(parameters.downloads, [true]);
  });

  testWidgets('a download tried again asks about a setting that refuses it '
      'since, which the user did not agree to', (tester) async {
    final parameters = _Parameters();
    final settings = [ZcashSaplingDownloadSetting.wifiOnly];
    final result = await pump(tester, parameters, settings: settings);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('zcash_sapling_confirm')));
    await tester.pump();
    parameters.fail(
      const ZcashSaplingParameterDownloadRefused('The server said no.'),
    );
    await tester.pumpAndSettle();

    settings.insert(0, ZcashSaplingDownloadSetting.externalCalls);
    await tester.tap(find.byKey(const Key('zcash_sapling_confirm')));
    await tester.pumpAndSettle();
    expect(find.text('Download the Sapling parameters?'), findsOneWidget);
    expect(parameters.downloads, [true]);

    await tester.tap(find.byKey(const Key('zcash_sapling_confirm')));
    await tester.pump();
    parameters.finish();
    await tester.pumpAndSettle();
    expect(result(), isTrue);
    expect(parameters.downloads, [true, true]);
  });

  testWidgets('a download the user stopped waiting for is waited for again, '
      'without asking', (tester) async {
    final parameters = _Parameters();
    var result = await pump(
      tester,
      parameters,
      settings: [ZcashSaplingDownloadSetting.externalCalls],
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('zcash_sapling_confirm')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('zcash_sapling_download_cancel')));
    await tester.pumpAndSettle();
    expect(result(), isFalse);

    result = await pump(
      tester,
      parameters,
      settings: [ZcashSaplingDownloadSetting.externalCalls],
    );
    await tester.pump();
    expect(find.text('Download the Sapling parameters?'), findsNothing);
    expect(find.text('Downloading the Sapling parameters'), findsOneWidget);
    parameters.finish();
    await tester.pumpAndSettle();
    expect(result(), isTrue);
    // The second waited for the first, as it was started.
    expect(parameters.downloads, [true, false]);
  });

  testWidgets('a second tap while the flow waits makes nothing', (
    tester,
  ) async {
    final parameters = _Parameters();
    final result = await pump(tester, parameters);
    await tester.pump();

    bool? second;
    final context = tester.element(find.text('Create'));
    unawaited(
      ensureZcashSaplingParameters(
        context: context,
        parameters: parameters,
        blockingSettings: () async => const [],
      ).then((value) => second = value),
    );
    await tester.pump();
    expect(second, isFalse);
    expect(parameters.downloads, [false]);

    parameters.finish();
    await tester.pumpAndSettle();
    expect(result(), isTrue);
  });

  testWidgets('the download covers the strips of the system bars', (
    tester,
  ) async {
    final parameters = _Parameters();
    await pump(
      tester,
      parameters,
      padding: const EdgeInsets.only(top: 48, bottom: 34),
    );
    await tester.pump();

    final screen = find
        .ancestor(
          of: find.text('Downloading the Sapling parameters'),
          matching: find.byType(Material),
        )
        .first;
    expect(tester.getRect(screen), const Rect.fromLTWH(0, 0, 1200, 2400));
    parameters.finish();
    await tester.pumpAndSettle();
  });

  // The status bar icons are drawn for the colour under them: that of the
  // download while it shows, and that of the app bar of the page again once
  // it is gone.
  for (final (screen, overlay, appBar, icons) in [
    ('dark', const Color(0xFF111215), Colors.white, Brightness.light),
    ('light', const Color(0xFFF4F4F4), Colors.black, Brightness.dark),
  ]) {
    testWidgets('the status bar icons show on a $screen download', (
      tester,
    ) async {
      final parameters = _Parameters();
      await pump(
        tester,
        parameters,
        padding: const EdgeInsets.only(top: 48),
        overlay: overlay,
        appBar: appBar,
      );
      // Past the fade of the screen in.
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.text('Downloading the Sapling parameters'), findsOneWidget);
      expect(SystemChrome.latestStyle?.statusBarIconBrightness, icons);
      parameters.finish();
      await tester.pumpAndSettle();
      expect(find.text('Downloading the Sapling parameters'), findsNothing);
      expect(
        SystemChrome.latestStyle?.statusBarIconBrightness,
        icons == Brightness.light ? Brightness.dark : Brightness.light,
      );
    });
  }

  testWidgets('a page put over the download, as a lock screen, stays when '
      'the download ends', (tester) async {
    final parameters = _Parameters();
    final result = await pump(tester, parameters);
    await tester.pump();

    final navigator = Navigator.of(
      tester.element(find.text('Downloading the Sapling parameters')),
      rootNavigator: true,
    );
    unawaited(
      navigator.push(
        MaterialPageRoute<void>(builder: (_) => const Text('Locked')),
      ),
    );
    await tester.pumpAndSettle();
    parameters.finish();
    await tester.pumpAndSettle();

    expect(find.text('Locked'), findsOneWidget);
    expect(find.text('Downloading the Sapling parameters'), findsNothing);
    expect(result(), isTrue);
  });

  testWidgets('a download that fails under a page put over it, as a lock '
      'screen, asks nothing over that page', (tester) async {
    final parameters = _Parameters();
    final result = await pump(tester, parameters);
    await tester.pump();

    unawaited(
      Navigator.of(
        tester.element(find.text('Downloading the Sapling parameters')),
        rootNavigator: true,
      ).push(MaterialPageRoute<void>(builder: (_) => const Text('Locked'))),
    );
    await tester.pumpAndSettle();
    parameters.fail(
      const ZcashSaplingParameterDownloadRefused('The server said no.'),
    );
    await tester.pumpAndSettle();

    expect(find.text('Download failed'), findsNothing);
    expect(find.text('Locked'), findsOneWidget);
    expect(result(), isFalse);
    expect(parameters.downloads, [false]);
  });

  testWidgets('Cancel stops waiting for the download', (tester) async {
    final parameters = _Parameters();
    final result = await pump(tester, parameters);
    await tester.pump();

    await tester.tap(find.byKey(const Key('zcash_sapling_download_cancel')));
    await tester.pumpAndSettle();

    expect(result(), isFalse);
    expect(find.text('Downloading the Sapling parameters'), findsNothing);
    // A download that goes on only because the user agreed to it stops.
    expect(parameters.withdrawn, 1);
    // It ends later, with nobody waiting.
    parameters.finish();
    await tester.pumpAndSettle();
    expect(result(), isFalse);
  });

  group('a flow that waited for the download', () {
    late ZcashSaplingParameters original;
    setUp(() => original = ZcashSaplingParameters.instance);
    tearDown(() => ZcashSaplingParameters.instance = original);

    /// Shows [page] on a phone, and names in [opened] the routes it opens by
    /// name.
    Future<void> pumpPage(
      WidgetTester tester,
      Widget page,
      List<String?> opened, {
      List<Override> overrides = const [],
    }) async {
      Util.layoutPlatform = platform.FakePlatform(operatingSystem: 'android');
      final theme = StackTheme.fromJson(json: lightThemeJsonMap);
      tester.view.physicalSize = const Size(1200, 2400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            pThemeService.overrideWithValue(_TestThemeService(theme)),
            ...overrides,
          ],
          child: MaterialApp(
            theme: ThemeData(
              extensions: [StackColors.fromStackColorTheme(theme)],
            ),
            home: page,
            onGenerateRoute: (settings) {
              opened.add(settings.name);
              return MaterialPageRoute<void>(builder: (_) => const SizedBox());
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    /// The app locks while the download goes on, which then ends.
    Future<void> lockUntilDownloaded(
      WidgetTester tester,
      _Parameters parameters,
    ) async {
      expect(find.text('Downloading the Sapling parameters'), findsOneWidget);
      unawaited(
        Navigator.of(
          tester.element(find.text('Downloading the Sapling parameters')),
          rootNavigator: true,
        ).push(MaterialPageRoute<void>(builder: (_) => const Text('Locked'))),
      );
      await tester.pumpAndSettle();
      parameters.finish();
      await tester.pumpAndSettle();
    }

    bool onTop(WidgetTester tester, String text) =>
        ModalRoute.of(tester.element(find.text(text)))!.isCurrent;

    testWidgets('a new wallet\'s phrase is not shown over the lock', (
      tester,
    ) async {
      final parameters = _Parameters();
      ZcashSaplingParameters.instance = parameters;
      final opened = <String?>[];
      await pumpPage(
        tester,
        NewWalletRecoveryPhraseWarningView(
          coin: Zcash(CryptoCurrencyNetwork.main),
          walletName: 'zcash',
        ),
        opened,
      );

      await tester.tap(find.byType(Checkbox));
      await tester.pump();
      await tester.tap(find.text('View recovery phrase'));
      await tester.pump();
      await lockUntilDownloaded(tester, parameters);

      // The wallet is made when the user asks again, once unlocked.
      expect(onTop(tester, 'Locked'), isTrue);
      expect(find.text('Generating...'), findsNothing);
      expect(opened, isEmpty);
    });

    /// Opens the view that restores a backup with wallets of [coins], over the
    /// page of the backup, and says whether it came to the restore, which goes
    /// no further here.
    Future<bool Function()> pumpRestore(
      WidgetTester tester,
      List<CryptoCurrency> coins,
    ) async {
      var restoring = false;
      await pumpPage(
        tester,
        const SizedBox(),
        [],
        overrides: [
          // The restore reads it first.
          secureStoreProvider.overrideWithProvider(
            Provider<SecureStorageInterface>((_) {
              restoring = true;
              throw StateError('no storage in this test');
            }),
          ),
        ],
      );
      for (final (name, page) in [
        (StackBackupView.routeName, const Text('Backup')),
        (
          null,
          StackRestoreProgressView(
            jsonString: jsonEncode({
              'wallets': [
                for (final coin in coins) {'coinName': coin.identifier},
              ],
            }),
          ),
        ),
      ]) {
        unawaited(
          tester
              .state<NavigatorState>(find.byType(Navigator))
              .push(
                MaterialPageRoute<void>(
                  settings: RouteSettings(name: name),
                  builder: (_) => page,
                ),
              ),
        );
      }
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      return () => restoring;
    }

    for (final fails in [true, false])
      testWidgets('a Stack Backup restore whose download ends under the lock '
          'closes, and the lock stays (fails=$fails)', (tester) async {
        final parameters = _Parameters();
        ZcashSaplingParameters.instance = parameters;
        await pumpRestore(tester, [Zcash(CryptoCurrencyNetwork.main)]);
        expect(find.text('Downloading the Sapling parameters'), findsOneWidget);
        unawaited(
          Navigator.of(
            tester.element(find.text('Downloading the Sapling parameters')),
            rootNavigator: true,
          ).push(MaterialPageRoute<void>(builder: (_) => const Text('Locked'))),
        );
        await tester.pump(const Duration(seconds: 1));
        if (fails) {
          parameters.fail(
            const ZcashSaplingParameterDownloadRefused('The server said no.'),
          );
        } else {
          parameters.finish();
        }
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));

        expect(find.text('Download failed'), findsNothing);
        expect(onTop(tester, 'Locked'), isTrue);
        expect(find.byType(StackRestoreProgressView), findsNothing);
        // Unlocked, the backup is where it was.
        Navigator.of(tester.element(find.text('Locked'))).pop();
        await tester.pump(const Duration(seconds: 1));
        expect(onTop(tester, 'Backup'), isTrue);
      });

    testWidgets('a Stack Backup restore whose download is cancelled restores '
        'the rest of the backup', (tester) async {
      final parameters = _Parameters();
      ZcashSaplingParameters.instance = parameters;
      final restoring = await pumpRestore(tester, [
        Bitcoin(CryptoCurrencyNetwork.main),
        Zcash(CryptoCurrencyNetwork.main),
      ]);
      expect(find.text('Downloading the Sapling parameters'), findsOneWidget);
      await tester.tap(find.byKey(const Key('zcash_sapling_download_cancel')));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      expect(restoring(), isTrue);
      // The restore ended with an error, which is shown.
      expect(find.text('The backup was not restored'), findsOneWidget);
      await tester.tap(find.text('OK'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(
        ModalRoute.of(tester.element(find.byType(StackRestoreProgressView)))!
            .isCurrent,
        isTrue,
      );
    });

    for (final cancels in [true, false])
      for (final answeredFirst in [true, false])
        testWidgets('a Stack Backup restore asked to stop while it looks for '
            'the parameters does as told (cancels=$cancels, '
            'answeredFirst=$answeredFirst)', (tester) async {
          final parameters = _Parameters()..check = Completer();
          ZcashSaplingParameters.instance = parameters;
          final restoring = await pumpRestore(tester, [
            Zcash(CryptoCurrencyNetwork.main),
          ]);
          Future<void> settle() async {
            await tester.pump();
            await tester.pump(const Duration(seconds: 1));
          }

          await tester.tap(find.text('Cancel restore process'));
          await settle();
          final answer = find.text(cancels ? 'Yes, cancel' : 'Back');
          if (answeredFirst) {
            await tester.tap(answer);
            await settle();
          }
          parameters.check!.complete(true);
          await settle();
          if (!answeredFirst) {
            expect(restoring(), isFalse);
            await tester.tap(answer);
            await settle();
          }

          expect(restoring(), !cancels);
          expect(
            find.byType(StackRestoreProgressView),
            cancels ? findsNothing : findsOneWidget,
          );
          expect(find.textContaining('Cancelling restore'), findsNothing);
        });

    testWidgets('the card of a Zcash wallet restored without the Sapling '
        'parameters says so, and its retry asks for them', (tester) async {
      final parameters = _Parameters();
      ZcashSaplingParameters.instance = parameters;
      final zcash = Zcash(CryptoCurrencyNetwork.main);
      final bitcoin = Bitcoin(CryptoCurrencyNetwork.main);
      final uiState = StackRestoringUIState()
        ..walletStates = {
          'zcash': WalletRestoreState(
            walletId: 'zcash',
            walletName: 'Zcash',
            coin: zcash,
            restoringStatus: StackRestoringStatus.failed,
            wallet: _ZcashWallet(),
          ),
          'bitcoin': WalletRestoreState(
            walletId: 'bitcoin',
            walletName: 'Bitcoin',
            coin: bitcoin,
            restoringStatus: StackRestoringStatus.failed,
          ),
        };
      final icon = File('test/sample_data/light/assets/dummy.svg')
          .absolute
          .path;
      await pumpPage(
        tester,
        Scaffold(
          body: Column(
            children: [
              for (final id in ['zcash', 'bitcoin'])
                RestoringWalletCard(
                  provider: uiState.getWalletRestoreStateProvider(id),
                ),
            ],
          ),
        ),
        [],
        overrides: [
          stackRestoringUIStateProvider.overrideWithValue(uiState),
          coinIconProvider(zcash).overrideWithValue(icon),
          coinIconProvider(bitcoin).overrideWithValue(icon),
        ],
      );
      // Until the restore has ended, which can still be cancelled, neither
      // offers to try again.
      expect(
        find.text('Unable to restore without the Sapling parameters.'),
        findsOneWidget,
      );
      expect(find.text('Unable to restore.'), findsOneWidget);
      expect(
        tester
            .widgetList<RestoringItemCard>(find.byType(RestoringItemCard))
            .map((card) => card.onRightTapped),
        [null, null],
      );
      uiState.loaded = true;
      await tester.pump();
      const without =
          'Unable to restore without the Sapling parameters. Tap icon to '
          'retry.';
      expect(find.text(without), findsOneWidget);
      // Another coin's card says what it said.
      expect(
        find.text('Unable to restore. Tap icon to retry.'),
        findsOneWidget,
      );

      await tester.tap(find.byType(AppBarIconButton).first);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Downloading the Sapling parameters'), findsOneWidget);
      await tester.tap(find.byKey(const Key('zcash_sapling_download_cancel')));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.text(without), findsOneWidget);

      // With the parameters on the device, a failure is told as before.
      parameters.installed = true;
      uiState.update(
        walletId: 'zcash',
        restoringStatus: StackRestoringStatus.restoring,
      );
      uiState.update(
        walletId: 'zcash',
        restoringStatus: StackRestoringStatus.failed,
      );
      await tester.pump();
      expect(find.text(without), findsNothing);
      expect(
        find.text('Unable to restore. Tap icon to retry.'),
        findsNWidgets(2),
      );
    });

    testWidgets('a restore does not start over the lock', (tester) async {
      final parameters = _Parameters();
      ZcashSaplingParameters.instance = parameters;
      final clipboard = FakeClipboard();
      await clipboard.setData(ClipboardData(text: '${'abandon ' * 23}art'));
      final opened = <String?>[];
      await pumpPage(
        tester,
        RestoreWalletView(
          walletName: 'zcash',
          coin: Zcash(CryptoCurrencyNetwork.main),
          seedWordsLength: 24,
          mnemonicPassphrase: '',
          restoreBlockHeight: 1,
          clipboard: clipboard,
        ),
        opened,
      );

      await tester.tap(find.byKey(const Key('restoreWalletPasteButton')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Restore'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byType(ConfirmRecoveryDialog),
          matching: find.text('Restore'),
        ),
      );
      await tester.pump();
      await lockUntilDownloaded(tester, parameters);

      // The restore starts when the user asks again, once unlocked.
      expect(onTop(tester, 'Locked'), isTrue);
      expect(find.byType(RestoringDialog), findsNothing);
      expect(opened, isEmpty);
    });
  });
}

class _Parameters extends Fake implements ZcashSaplingParameters {
  _Parameters({this.installed = false});

  bool installed;

  /// Whether each download was against the settings.
  final downloads = <bool>[];

  /// How many times the user stopped waiting for a download.
  var withdrawn = 0;

  @override
  void withdrawAgreement() => withdrawn++;
  final received = ValueNotifier<int?>(null);
  Completer<zcash.SaplingProvingParameters>? _download;

  void finish() => _download!.complete(_downloaded);

  void fail(Object error) => _download!.completeError(error);

  @override
  int get totalBytes => 51551256;

  @override
  ValueListenable<int?> get progress => received;

  @override
  bool get downloading => _download != null && !_download!.isCompleted;

  /// What a look at the disk waits for, when it takes a while.
  Completer<bool>? check;

  @override
  Future<bool> isInstalled() async => await check?.future ?? installed;

  @override
  Future<zcash.SaplingProvingParameters> resolve({
    bool overrideSettings = false,
  }) {
    downloads.add(overrideSettings);
    final running = _download;
    if (running != null && !running.isCompleted) return running.future;
    return (_download = Completer()).future;
  }
}

class _ZcashWallet extends Fake implements ZcashWallet {
  @override
  String get walletId => 'zcash';
}

class _TestThemeService extends Fake implements ThemeService {
  _TestThemeService(this.theme);

  final StackTheme theme;

  @override
  StackTheme? getTheme({required String themeId}) => theme;
}
