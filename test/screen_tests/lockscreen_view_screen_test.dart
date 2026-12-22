import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mockito/mockito.dart';
import 'package:platform/platform.dart';
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/isar/stack_theme.dart';
import 'package:stackwallet/pages/home_view/home_view.dart';
import 'package:stackwallet/pages/pinpad_views/lock_screen_view.dart';
import 'package:stackwallet/pages/wallet_view/wallet_view.dart';
import 'package:stackwallet/providers/global/auto_swb_service_provider.dart';
import 'package:stackwallet/providers/global/duress_provider.dart';
import 'package:stackwallet/providers/global/node_service_provider.dart';
import 'package:stackwallet/providers/global/prefs_provider.dart';
import 'package:stackwallet/providers/global/wallets_provider.dart';
import 'package:stackwallet/services/auto_swb_service.dart';
import 'package:stackwallet/services/wallets.dart';
import 'package:stackwallet/themes/stack_colors.dart';
import 'package:stackwallet/themes/theme_service.dart';
import 'package:stackwallet/utilities/biometrics.dart';
import 'package:stackwallet/utilities/flutter_secure_storage_interface.dart';
import 'package:stackwallet/utilities/prefs.dart';
import 'package:stackwallet/utilities/util.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';
import 'package:stackwallet/widgets/custom_pin_put/pin_keyboard.dart';

import '../sample_data/theme_json.dart';
import '../support/wallet_opening_fakes.dart';
import '../wallets/support/xelis_test_fakes.dart';
import '../widget_tests/custom_loading_overlay_test.mocks.dart';
import '../widget_tests/node_options_sheet_test.mocks.dart';
import '../widget_tests/support/platform_test_overrides.dart';

class SpyBiometrics extends Biometrics {
  SpyBiometrics({this.result = false});

  final bool result;
  int calls = 0;

  @override
  Future<bool> authenticate({
    required String cancelButtonText,
    required String localizedReason,
    required String title,
  }) async {
    calls += 1;
    return result;
  }
}

class _LoadedWallets extends ConfirmationWallets {
  _LoadedWallets(super.wallet);

  @override
  Future<void> load(Prefs prefs, MainDB mainDB, bool isDuress) async {}
}

class _NoWallets extends Fake implements Wallets {
  @override
  Future<void> load(Prefs prefs, MainDB mainDB, bool isDuress) async {}

  @override
  Wallet getWallet(String walletId) => throw Exception("not found");

  @override
  Object? get loadError => null;
}

/// Its loading failed as a whole.
class _UnloadedWallets extends _NoWallets {
  @override
  Object? get loadError => Exception("database unreadable");
}

class _FirstLoadWallets extends _NoWallets {
  _FirstLoadWallets(this.firstLoad);

  final Future<void> Function() firstLoad;
  var loadings = 0;

  @override
  Future<void> load(Prefs prefs, MainDB mainDB, bool isDuress) async {
    if (loadings++ == 0) await firstLoad();
  }
}

/// Notes the end of its loading in [events].
class _NotingWallets extends _NoWallets {
  _NotingWallets(this.events);

  final List<String> events;

  @override
  Future<void> load(Prefs prefs, MainDB mainDB, bool isDuress) async =>
      events.add('wallets loaded');
}

/// Notes its start in [events].
class _NotingBackups extends AutoSWBService {
  _NotingBackups(this.events)
    : super(secureStorageInterface: FakeSecureStorage());

  final List<String> events;

  @override
  void start(Prefs prefs) => events.add('automatic backups started');
}

void main() {
  ThemeData buildTheme() {
    return ThemeData(
      extensions: [
        StackColors.fromStackColorTheme(
          StackTheme.fromJson(json: lightThemeJsonMap),
        ),
      ],
    );
  }

  void stubPrefs(MockPrefs prefs) {
    when(prefs.isInitialized).thenReturn(true);
    when(prefs.randomizePIN).thenReturn(false);
    when(prefs.autoPin).thenReturn(false);
    when(prefs.useBiometrics).thenReturn(false);
    when(prefs.biometricsDuress).thenReturn(false);
    when(prefs.lastUnlocked).thenReturn(0);
  }

  Future<ProviderContainer> pumpLockscreenView(
    WidgetTester tester, {
    required MockPrefs prefs,
    required SpyBiometrics biometrics,
    required List<Override> overrides,
    required bool isDuress,
    VoidCallback? onSuccess,
    String routeOnSuccess = '/unlocked',
    String? startupWalletId,
    bool isInitialAppLogin = false,
  }) async {
    final mockThemeService = MockThemeService();
    final theme = StackTheme.fromJson(json: lightThemeJsonMap);

    when(mockThemeService.getTheme(themeId: 'light')).thenReturn(theme);

    final container = ProviderContainer(
      overrides: [
        pThemeService.overrideWithValue(mockThemeService),
        prefsChangeNotifierProvider.overrideWithValue(prefs),
        ...overrides,
      ],
    );

    addTearDown(container.dispose);
    container.read(pDuress.notifier).state = isDuress;

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: buildTheme(),
          routes: {
            '/unlocked': (_) => const Scaffold(body: Text('unlocked route')),
            HomeView.routeName: (_) => const Text('home view'),
            WalletView.routeName: (_) => const Text('wallet view'),
          },
          home: LockscreenView(
            routeOnSuccess: routeOnSuccess,
            routeOnSuccessArguments: startupWalletId,
            isInitialAppLogin: isInitialAppLogin,
            biometricsAuthenticationTitle: 'Unlock wallet',
            biometricsLocalizedReason: 'Unlock Stack Wallet',
            biometricsCancelButtonString: 'Cancel',
            biometrics: biometrics,
            onSuccess: onSuccess,
          ),
        ),
      ),
    );

    await tester.pumpAndSettle();
    return container;
  }

  Future<void> tapDigit(WidgetTester tester, String digit) async {
    await tester.tap(
      find.byWidgetPredicate(
        (widget) => widget is NumberKey && widget.number == digit,
      ),
    );
    await tester.pump(const Duration(milliseconds: 250));
  }

  Future<void> enterAndSubmitPin(WidgetTester tester, String pin) async {
    for (final digit in pin.split('')) {
      await tapDigit(tester, digit);
    }

    await tester.tap(find.byType(SubmitKey));
    await tester.pump();
  }

  testWidgets('valid standard PIN unlocks through fake storage seam', (
    tester,
  ) async {
    final prefs = MockPrefs();
    final biometrics = SpyBiometrics();
    final platformOverrides = await createPlatformTestOverrides(
      secureStorageEntries: {kPinKey: '1234', kDuressPinKey: '9876'},
    );
    var onSuccessCalls = 0;

    stubPrefs(prefs);

    await pumpLockscreenView(
      tester,
      prefs: prefs,
      biometrics: biometrics,
      overrides: platformOverrides.overrides,
      isDuress: false,
      onSuccess: () => onSuccessCalls += 1,
    );

    expect(find.text('Enter PIN'), findsOneWidget);
    expect(
      platformOverrides.secureStorage.writtenKeys,
      containsAll(<String>[kPinKey, kDuressPinKey]),
    );

    await enterAndSubmitPin(tester, '1234');
    await tester.pumpAndSettle(const Duration(milliseconds: 200));

    expect(platformOverrides.secureStorage.readKeys, <String>[kPinKey]);
    expect(platformOverrides.secureStorage.reads, 1);
    expect(onSuccessCalls, 1);
    expect(biometrics.calls, 0);
    expect(find.text('unlocked route'), findsOneWidget);

    verify(prefs.lastUnlocked = any).called(1);
  });

  testWidgets('duress mode unlocks with the duress PIN only', (tester) async {
    final prefs = MockPrefs();
    final biometrics = SpyBiometrics();
    final platformOverrides = await createPlatformTestOverrides(
      secureStorageEntries: {kPinKey: '1234', kDuressPinKey: '9876'},
    );
    var onSuccessCalls = 0;

    stubPrefs(prefs);

    final container = await pumpLockscreenView(
      tester,
      prefs: prefs,
      biometrics: biometrics,
      overrides: platformOverrides.overrides,
      isDuress: true,
      onSuccess: () => onSuccessCalls += 1,
    );

    await enterAndSubmitPin(tester, '9876');
    await tester.pumpAndSettle(const Duration(milliseconds: 200));

    expect(platformOverrides.secureStorage.readKeys, <String>[kDuressPinKey]);
    expect(platformOverrides.secureStorage.reads, 1);
    expect(container.read(pDuress), isTrue);
    expect(onSuccessCalls, 1);
    expect(biometrics.calls, 0);
    expect(find.text('unlocked route'), findsOneWidget);

    verify(prefs.lastUnlocked = any).called(1);
  });

  testWidgets('duress mode rejects the standard PIN without unlocking', (
    tester,
  ) async {
    final prefs = MockPrefs();
    final biometrics = SpyBiometrics();
    final platformOverrides = await createPlatformTestOverrides(
      secureStorageEntries: {kPinKey: '1234', kDuressPinKey: '9876'},
    );
    var onSuccessCalls = 0;

    stubPrefs(prefs);

    final container = await pumpLockscreenView(
      tester,
      prefs: prefs,
      biometrics: biometrics,
      overrides: platformOverrides.overrides,
      isDuress: true,
      onSuccess: () => onSuccessCalls += 1,
    );

    await enterAndSubmitPin(tester, '1234');
    await tester.pump(const Duration(milliseconds: 900));

    expect(platformOverrides.secureStorage.readKeys, <String>[kDuressPinKey]);
    expect(platformOverrides.secureStorage.reads, 1);
    expect(container.read(pDuress), isTrue);
    expect(onSuccessCalls, 0);
    expect(biometrics.calls, 0);
    expect(find.text('Enter PIN'), findsOneWidget);
    expect(find.text('unlocked route'), findsNothing);

    verifyNever(prefs.lastUnlocked = any);
  });

  Future<void> pumpStartupLock(
    WidgetTester tester,
    Wallets wallets,
    String startupWalletId, {
    bool useTor = false,
  }) async {
    final previousPlatform = Util.layoutPlatform;
    addTearDown(() => Util.layoutPlatform = previousPlatform);
    Util.layoutPlatform = FakePlatform(operatingSystem: 'android');
    final prefs = MockPrefs();
    final platformOverrides = await createPlatformTestOverrides(
      secureStorageEntries: {kPinKey: '1234'},
    );

    stubPrefs(prefs);
    when(prefs.useTor).thenReturn(useTor);
    when(prefs.isAutoBackupEnabled).thenReturn(false);

    await pumpLockscreenView(
      tester,
      prefs: prefs,
      biometrics: SpyBiometrics(),
      overrides: [
        ...platformOverrides.overrides,
        pWallets.overrideWithValue(wallets),
        nodeServiceChangeNotifierProvider.overrideWithValue(FakeNodeService()),
      ],
      isDuress: false,
      routeOnSuccess: HomeView.routeName,
      startupWalletId: startupWalletId,
      isInitialAppLogin: true,
    );
  }

  Future<void> unlockInto(
    WidgetTester tester,
    Wallets wallets,
    String startupWalletId, {
    bool useTor = false,
  }) async {
    await pumpStartupLock(tester, wallets, startupWalletId, useTor: useTor);
    await enterAndSubmitPin(tester, '1234');
    await tester.pump(const Duration(milliseconds: 200));
  }

  testWidgets('a startup wallet that fails to open is still entered', (
    tester,
  ) async {
    final wallet = UnopenableWallet();
    await unlockInto(tester, _LoadedWallets(wallet), wallet.walletId);
    await tester.pumpAndSettle();

    expect(find.text('wallet view'), findsOneWidget);
  });

  for (final (button, view, inits) in [
    ('Continue', 'wallet view', 1),
    ('Cancel', 'home view', 0),
  ]) {
    testWidgets('$button on the Tor warning of a startup wallet leads to the '
        '$view', (tester) async {
      final wallet = TorlessWallet();
      await unlockInto(
        tester,
        _LoadedWallets(wallet),
        wallet.walletId,
        useTor: true,
      );
      await tester.tap(find.text(button));
      await tester.pumpAndSettle();

      expect(find.text(view), findsOneWidget);
      expect(wallet.inits, inits);
    });
  }

  testWidgets('a startup wallet that is not loaded leads to the home view', (
    tester,
  ) async {
    await unlockInto(tester, _NoWallets(), 'hidden wallet');
    await tester.pumpAndSettle();

    expect(find.text('home view'), findsOneWidget);
  });

  testWidgets('a failed wallet loading shows its error, then the app opens', (
    tester,
  ) async {
    await unlockInto(tester, _UnloadedWallets(), 'wallet');
    await tester.pumpAndSettle();

    expect(find.text('Wallets could not be loaded'), findsOneWidget);
    expect(find.textContaining('database unreadable'), findsOneWidget);
    expect(find.text('home view'), findsNothing);

    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();

    expect(find.text('home view'), findsOneWidget);
  });

  testWidgets('a PIN submitted during an unlock is ignored', (tester) async {
    final wallets = _FirstLoadWallets(
      () => Future<void>.delayed(const Duration(seconds: 1)),
    );
    await pumpStartupLock(tester, wallets, 'wallet');
    await enterAndSubmitPin(tester, '1234');
    await tester.tap(find.byType(SubmitKey));
    await tester.pumpAndSettle(const Duration(seconds: 1));

    expect(wallets.loadings, 1);
    expect(find.byType(LockscreenView, skipOffstage: false), findsNothing);
  });

  /// Shows the lock screen of an app start. [events] gets what an unlock does.
  Future<void> pumpBackupLock(WidgetTester tester, List<String> events) async {
    final prefs = MockPrefs();
    final platformOverrides = await createPlatformTestOverrides(
      secureStorageEntries: {kPinKey: '1234', kDuressPinKey: '9876'},
    );

    stubPrefs(prefs);

    await pumpLockscreenView(
      tester,
      prefs: prefs,
      biometrics: SpyBiometrics(),
      overrides: [
        ...platformOverrides.overrides,
        pWallets.overrideWithValue(_NotingWallets(events)),
        autoSWBServiceProvider.overrideWithValue(_NotingBackups(events)),
      ],
      isDuress: false,
      routeOnSuccess: HomeView.routeName,
      isInitialAppLogin: true,
    );
  }

  testWidgets('the first unlock of an app start loads the wallets, then '
      'starts the automatic backups', (tester) async {
    final events = <String>[];
    await pumpBackupLock(tester, events);

    await enterAndSubmitPin(tester, '1234');
    await tester.pumpAndSettle();

    expect(events, ['wallets loaded', 'automatic backups started']);
  });

  testWidgets('an unlock with the duress PIN starts no automatic backup', (
    tester,
  ) async {
    final events = <String>[];
    await pumpBackupLock(tester, events);

    await enterAndSubmitPin(tester, '9876');
    await tester.pumpAndSettle();

    expect(events, ['wallets loaded']);
  });
}
