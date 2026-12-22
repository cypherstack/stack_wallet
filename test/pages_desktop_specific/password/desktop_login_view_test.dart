import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/db/hive/db.dart';
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/pages_desktop_specific/desktop_home_view.dart';
import 'package:stackwallet/pages_desktop_specific/password/desktop_login_view.dart';
import 'package:stackwallet/providers/desktop/storage_crypto_handler_provider.dart';
import 'package:stackwallet/providers/global/auto_swb_service_provider.dart';
import 'package:stackwallet/providers/global/secure_store_provider.dart';
import 'package:stackwallet/providers/global/wallets_provider.dart';
import 'package:stackwallet/services/auto_swb_service.dart';
import 'package:stackwallet/services/wallets.dart';
import 'package:stackwallet/utilities/constants.dart';
import 'package:stackwallet/utilities/desktop_password_service.dart';
import 'package:stackwallet/utilities/flutter_secure_storage_interface.dart';
import 'package:stackwallet/utilities/prefs.dart';

import '../../hive/hive_ce_test_utils.dart';
import '../../pages/send_view/support/fake_wallets.dart';
import '../../support/wallet_opening_fakes.dart';

class _AnyPassword extends Fake implements DPS {
  @override
  Future<void> initFromExisting(String passphrase) async {}
}

class _OpenStore extends Fake implements DesktopSecureStore {
  @override
  Future<void> init() async {}
}

class _Secrets extends FakeSecureStorage {
  @override
  dynamic get store => _OpenStore();
}

/// Notes its loading in [events]. The loading ends with [loadError].
class _Wallets extends Fake implements Wallets {
  _Wallets(this.events, this.loadError);

  final List<String> events;

  @override
  Object? loadError;

  @override
  Future<void> load(Prefs prefs, MainDB mainDB, bool isDuress) async =>
      events.add("wallets loaded");
}

/// Notes its start in [events].
class _NotingBackups extends AutoSWBService {
  _NotingBackups(this.events)
    : super(secureStorageInterface: FakeSecureStorage());

  final List<String> events;

  @override
  void start(Prefs prefs) => events.add("automatic backups started");
}

/// Shows the desktop login of an app whose data version is current. [events]
/// gets what a login does. The wallet loading ends with [loadError].
Future<void> _pumpLogin(
  WidgetTester tester,
  List<String> events, {
  Object? loadError,
}) async {
  // The login reads the version of the app data.
  await tester.runAsync(() async {
    await setUpHiveCeTest();
    final info = await DB.instance.hive.openBox<dynamic>(DB.boxNameDBInfo);
    await info.put("hive_data_version", Constants.currentDataVersion);
  });
  addTearDown(() => tester.runAsync(tearDownHiveCeTest));
  await pumpWalletOpener(
    tester,
    wallet: FakeBitcoinWallet(),
    desktop: true,
    view: DesktopLoginView(load: () async => events.add("startup ended")),
    overrides: [
      storageCryptoHandlerProvider.overrideWithValue(_AnyPassword()),
      secureStoreProvider.overrideWithValue(_Secrets()),
      pWallets.overrideWithValue(_Wallets(events, loadError)),
      autoSWBServiceProvider.overrideWithValue(_NotingBackups(events)),
    ],
    onGenerateRoute: (settings) => MaterialPageRoute<void>(
      settings: settings,
      builder: (_) => Text("opened ${settings.name}"),
    ),
  );
}

/// Types a password, then asks to continue.
Future<void> _logIn(WidgetTester tester) async {
  await tester.enterText(
    find.byKey(const Key("desktopLoginPasswordFieldKey")),
    "password",
  );
  await tester.pump();
  await tester.tap(find.text("Continue"));
  await tester.pump(const Duration(seconds: 1));
  await tester.pump(const Duration(milliseconds: 500));
}

void main() {
  testWidgets("the desktop login loads the wallets once the startup ended", (
    tester,
  ) async {
    final events = <String>[];
    await _pumpLogin(tester, events);

    await _logIn(tester);
    await tester.pump(const Duration(milliseconds: 500));

    expect(events, containsAllInOrder(["startup ended", "wallets loaded"]));
    expect(find.text("opened ${DesktopHomeView.routeName}"), findsOneWidget);
  });

  testWidgets("a failed wallet loading shows its error at the desktop login, "
      "then the app opens", (tester) async {
    await _pumpLogin(tester, [], loadError: Exception("database unreadable"));

    await _logIn(tester);

    expect(find.text("Wallets could not be loaded"), findsOneWidget);
    expect(find.textContaining("database unreadable"), findsOneWidget);
    expect(find.textContaining("opened"), findsNothing);

    await tester.tap(find.text("OK"));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500));

    expect(find.text("opened ${DesktopHomeView.routeName}"), findsOneWidget);
  });

  testWidgets("the desktop login starts the automatic backups once the "
      "wallets are loaded", (tester) async {
    final events = <String>[];
    await _pumpLogin(tester, events);

    await _logIn(tester);

    expect(
      events,
      containsAllInOrder(["wallets loaded", "automatic backups started"]),
    );
  });
}
