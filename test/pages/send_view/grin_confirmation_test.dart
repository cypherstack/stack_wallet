import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grin_native/grin_native.dart';
import 'package:isar_community/isar.dart';
import 'package:platform/platform.dart' as platform;
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/address.dart';
import 'package:stackwallet/models/isar/models/transaction_note.dart';
import 'package:stackwallet/models/isar/stack_theme.dart';
import 'package:stackwallet/pages/send_view/confirm_transaction_view.dart';
import 'package:stackwallet/pages/send_view/sub_widgets/sending_transaction_dialog.dart';
import 'package:stackwallet/pages_desktop_specific/my_stack_view/wallet_view/sub_widgets/desktop_auth_send.dart';
import 'package:stackwallet/providers/db/main_db_provider.dart';
import 'package:stackwallet/providers/global/prefs_provider.dart';
import 'package:stackwallet/providers/global/wallets_provider.dart';
import 'package:stackwallet/services/event_bus/events/global/tor_connection_status_changed_event.dart';
import 'package:stackwallet/services/event_bus/global_event_bus.dart';
import 'package:stackwallet/themes/stack_colors.dart';
import 'package:stackwallet/themes/theme_providers.dart';
import 'package:stackwallet/utilities/amount/amount.dart';
import 'package:stackwallet/utilities/amount/amount_formatter.dart';
import 'package:stackwallet/utilities/amount/amount_unit.dart';
import 'package:stackwallet/utilities/enums/slatepack_method.dart';
import 'package:stackwallet/utilities/stack_file_system.dart';
import 'package:stackwallet/utilities/util.dart';
import 'package:stackwallet/wallets/isar/providers/wallet_info_provider.dart';
import 'package:stackwallet/wallets/models/tx_data.dart';
import 'package:stackwallet/wallets/wallet/supporting/grin/grin_errors.dart';
import 'package:stackwallet/wallets/wallet/wallet_mixin_interfaces/slatepack_interface.dart';
import 'package:stackwallet/widgets/desktop/primary_button.dart';

import '../../sample_data/theme_json.dart';
import '../../wallets/support/grin_fakes.dart';
import '../../wallets/support/xelis_test_fakes.dart';

/// A Grin test wallet that does not refresh, so a send can run inside a
/// widget test.
class _QuietWallet extends GrinTestWallet {
  _QuietWallet(GrinHarness h)
    : super(
        testWalletId: h.walletId,
        backend: h.backend,
        tor: h.tor,
        bus: h.bus,
        secrets: h.secrets,
        testPrefs: h.prefs,
      );

  final reposted = <String>[];
  final broadcastStatuses = <String?, bool?>{};

  @override
  Future<void> refresh() async {}

  @override
  Future<void> rememberSlateBroadcastStatus(
    String? slateId,
    bool? posted,
  ) async => broadcastStatuses[slateId] = posted;

  @override
  Future<void> repost(String txid) async => reposted.add(txid);
}

class _Notes extends Fake implements MainDB {
  final notes = <TransactionNote>[];
  @override
  Future<void> putTransactionNote(TransactionNote note) async =>
      notes.add(note);
}

void main() {
  useGrinCoinConfig();
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dataRoot;
  late Directory isarRoot;
  late Isar isar;
  late GrinHarness h;

  setUpAll(() async => dataRoot = await setUpGrinTests());
  tearDownAll(() => dataRoot.delete(recursive: true));
  setUp(() async {
    isarRoot = await Directory.systemTemp.createTemp('stack_grin_isar_');
    isar = await openTestIsar(isarRoot);
    h = await GrinHarness.create();
  });
  tearDown(() async {
    await h.dispose();
    await isar.close();
    await isarRoot.delete(recursive: true);
  });

  TxData direct(String address) => TxData(
    recipients: [
      TxRecipient(
        address: address,
        amount: Amount(rawValue: BigInt.from(1000000000), fractionDigits: 9),
        isChange: false,
        addressType: AddressType.mimbleWimble,
      ),
    ],
    fee: Amount(rawValue: BigInt.from(23500000), fractionDigits: 9),
    // The send views always set a note.
    note: '',
    otherData: slatepackMethodOtherData(SlatepackMethod.http),
  );

  Future<void> pumpConfirm(
    WidgetTester tester,
    TxData txData, {
    GrinTestWallet? sender,
    MainDB? db,
    VoidCallback? onSuccess,
    Size size = const Size(1400, 2400),
    bool mobile = false,
    bool pushed = false,
  }) async {
    final oldPlatform = Util.layoutPlatform;
    if (mobile) {
      Util.layoutPlatform = platform.FakePlatform(operatingSystem: 'android');
    }
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(() => Util.layoutPlatform = oldPlatform);
    final previousThemesDir = StackFileSystem.themesDir;
    addTearDown(() => StackFileSystem.themesDir = previousThemesDir);
    StackFileSystem.themesDir = Directory('test/sample_data').absolute;

    final wallet = sender ?? h.wallet;
    final coin = wallet.cryptoCurrency;
    final theme = StackTheme.fromJson(json: lightThemeJsonMap);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          if (db != null) mainDBProvider.overrideWithValue(db),
          pWallets.overrideWithValue(ConfirmationWallets(wallet)),
          pWalletCoin(h.walletId).overrideWithValue(coin),
          prefsChangeNotifierProvider.overrideWithValue(ConfirmationPrefs()),
          themeProvider.overrideWithProvider(StateProvider((ref) => theme)),
          pAmountFormatter(coin).overrideWithValue(
            AmountFormatter(
              unit: AmountUnit.normal,
              locale: 'en_US',
              coin: coin,
              maxDecimals: 9,
            ),
          ),
        ],
        child: MaterialApp(
          theme: ThemeData(
            extensions: [StackColors.fromStackColorTheme(theme)],
          ),
          home: Builder(
            builder: (context) {
              Widget confirm() => ConfirmTransactionView(
                txData: txData,
                walletId: h.walletId,
                onSuccess: onSuccess ?? () {},
                onSuccessInsteadOfRouteOnSuccess: () {},
              );
              if (!pushed) return Scaffold(body: confirm());
              // Stands in for the send form the confirmation was opened from.
              return Scaffold(
                body: TextButton(
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => Scaffold(body: confirm()),
                    ),
                  ),
                  child: const Text('Send form'),
                ),
              );
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    if (pushed) {
      await tester.tap(find.text('Send form'));
      await tester.pumpAndSettle();
    }
    expect(tester.takeException(), isNull);
  }

  bool sendEnabled(WidgetTester tester) => tester
      .widget<PrimaryButton>(find.widgetWithText(PrimaryButton, 'Send'))
      .enabled;

  testWidgets('clearnet https with Tor off needs the IP warning', (
    tester,
  ) async {
    await pumpConfirm(tester, direct('https://payee.example'));
    expect(find.byKey(const Key('slatepackClearnetAck')), findsOneWidget);
    expect(find.byKey(const Key('slatepackPlaintextAck')), findsNothing);
    expect(sendEnabled(tester), isFalse);
    await tester.ensureVisible(find.byKey(const Key('slatepackClearnetAck')));
    await tester.tap(find.byKey(const Key('slatepackClearnetAck')));
    await tester.pumpAndSettle();
    expect(sendEnabled(tester), isTrue);
  });

  testWidgets('plain http with Tor off needs both warnings', (tester) async {
    await pumpConfirm(tester, direct('http://payee.example'));
    await tester.ensureVisible(find.byKey(const Key('slatepackClearnetAck')));
    await tester.tap(find.byKey(const Key('slatepackClearnetAck')));
    await tester.pumpAndSettle();
    expect(sendEnabled(tester), isFalse);
    await tester.ensureVisible(find.byKey(const Key('slatepackPlaintextAck')));
    await tester.tap(find.byKey(const Key('slatepackPlaintextAck')));
    await tester.pumpAndSettle();
    expect(sendEnabled(tester), isTrue);
  });

  testWidgets('plain http over Tor still warns', (tester) async {
    h.prefs.tor = true;
    h.tor.current = TorConnectionStatus.connected;
    await pumpConfirm(tester, direct('http://payee.example'));
    expect(find.byKey(const Key('slatepackClearnetAck')), findsNothing);
    expect(find.byKey(const Key('slatepackPlaintextAck')), findsOneWidget);
    expect(sendEnabled(tester), isFalse);
  });

  testWidgets('transport warnings fit a 320px mobile screen', (tester) async {
    await pumpConfirm(
      tester,
      direct('http://payee.example'),
      size: const Size(320, 640),
      mobile: true,
    );
    expect(tester.takeException(), isNull);
    for (final key in const [
      Key('slatepackClearnetAck'),
      Key('slatepackPlaintextAck'),
    ]) {
      await tester.ensureVisible(find.byKey(key));
      await tester.tap(find.byKey(key));
      await tester.pumpAndSettle();
    }
    await tester.ensureVisible(find.text('Send'));
    expect(sendEnabled(tester), isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a grin1 target without Tor is blocked', (tester) async {
    await pumpConfirm(tester, direct('grin1payee'));
    expect(find.textContaining('needs Tor'), findsOneWidget);
    expect(find.byType(Checkbox), findsNothing);
    expect(sendEnabled(tester), isFalse);
  });

  testWidgets('Tor wanted but down blocks everything', (tester) async {
    h.prefs.tor = true;
    h.prefs.killSwitch = false;
    h.tor.current = TorConnectionStatus.disconnected;
    await pumpConfirm(tester, direct('https://payee.example'));
    expect(find.textContaining('Tor is not connected'), findsOneWidget);
    expect(sendEnabled(tester), isFalse);
  });

  testWidgets('the warnings follow Tor while the screen is open', (
    tester,
  ) async {
    h.prefs.tor = true;
    h.prefs.killSwitch = false;
    h.tor.current = TorConnectionStatus.connecting;
    await pumpConfirm(tester, direct('https://payee.example'));
    expect(find.textContaining('Tor is not connected'), findsOneWidget);

    h.tor.current = TorConnectionStatus.connected;
    GlobalEventBus.instance.fire(
      TorConnectionStatusChangedEvent(TorConnectionStatus.connected, ''),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('Tor is not connected'), findsNothing);
    expect(sendEnabled(tester), isTrue);

    // Tor off: the IP warning appears and has to be accepted.
    h.prefs.tor = false;
    GlobalEventBus.instance.fire(
      TorConnectionStatusChangedEvent(TorConnectionStatus.disconnected, ''),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('slatepackClearnetAck')), findsOneWidget);
    expect(sendEnabled(tester), isFalse);
  });

  testWidgets('a direct send the node did not take ends the send and offers '
      'repost', (tester) async {
    final wallet = _QuietWallet(h);
    await tester.runAsync(wallet.init);
    addTearDown(() async {
      try {
        await wallet.exit();
      } catch (_) {}
    });
    h.backend.api.sendError = grinError(
      9,
      details: {'slate_id': 'slate-f', 'finalized': true},
    );
    final notes = _Notes();
    var succeeded = false;
    await pumpConfirm(
      tester,
      direct('https://payee.example').copyWith(note: 'for lunch'),
      sender: wallet,
      db: notes,
      onSuccess: () => succeeded = true,
    );
    await tester.ensureVisible(find.byKey(const Key('slatepackClearnetAck')));
    await tester.tap(find.byKey(const Key('slatepackClearnetAck')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Send'));
    await tester.tap(find.text('Send'));
    await tester.pumpAndSettle();
    Navigator.of(tester.element(find.byType(DesktopAuthSend))).pop(true);
    for (var i = 0; i < 40; i++) {
      await tester.pump(const Duration(milliseconds: 250));
      if (h.backend.api.calls.contains('sendHttp') &&
          find.byType(SendingTransactionDialog).evaluate().isEmpty) {
        break;
      }
    }

    expect(h.backend.api.calls, contains('sendHttp'));
    expect(find.byType(SendingTransactionDialog), findsNothing);
    expect(find.text('Broadcast transaction failed'), findsNothing);
    expect(find.text('Broadcast not acknowledged'), findsOneWidget);
    expect(find.textContaining('may still have it'), findsOneWidget);
    expect(succeeded, isFalse);
    expect(notes.notes.single.txid, 'slate-f');
    expect(notes.notes.single.value, 'for lunch');
    expect(wallet.broadcastStatuses, {'slate-f': false});

    await tester.tap(find.text('Later'));
    await tester.pumpAndSettle();
    expect(wallet.reposted, isEmpty);
    expect(succeeded, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a send whose fee changed after review goes back to the send '
      'form', (tester) async {
    final wallet = _QuietWallet(h);
    await tester.runAsync(wallet.init);
    addTearDown(() async {
      try {
        await wallet.exit();
      } catch (_) {}
    });
    // The wallet's funds changed since the review: a send now costs more.
    h.backend.api.fee = GrinFeeEstimate(
      fee: BigInt.from(31000000),
      amount: BigInt.zero,
      netAmount: BigInt.zero,
      total: BigInt.zero,
      inputsCount: 2,
      changeOutputs: 1,
    );
    var succeeded = false;
    await pumpConfirm(
      tester,
      direct('https://payee.example'),
      sender: wallet,
      onSuccess: () => succeeded = true,
      pushed: true,
    );
    expect(find.byType(ConfirmTransactionView), findsOneWidget);
    await tester.ensureVisible(find.byKey(const Key('slatepackClearnetAck')));
    await tester.tap(find.byKey(const Key('slatepackClearnetAck')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Send'));
    await tester.tap(find.text('Send'));
    await tester.pumpAndSettle();
    Navigator.of(tester.element(find.byType(DesktopAuthSend))).pop(true);
    for (var i = 0; i < 40; i++) {
      await tester.pump(const Duration(milliseconds: 250));
      if (find.text('Broadcast transaction failed').evaluate().isNotEmpty) {
        break;
      }
    }

    expect(find.textContaining(grinTermsChangedMessage), findsOneWidget);
    expect(h.backend.api.httpSends, isEmpty);
    await tester.tap(find.text('Ok'));
    await tester.pumpAndSettle();
    expect(find.byType(ConfirmTransactionView), findsNothing);
    expect(find.text('Send form'), findsOneWidget);
    expect(succeeded, isFalse);
    expect(tester.takeException(), isNull);
  });
}
