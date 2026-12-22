import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/providers/global/node_service_provider.dart';
import 'package:stackwallet/providers/global/prefs_provider.dart';
import 'package:stackwallet/utilities/enums/sync_type_enum.dart';
import 'package:stackwallet/utilities/open_wallet.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/providers/eth/current_token_wallet_provider.dart';
import 'package:stackwallet/wallets/isar/providers/solana/current_sol_token_wallet_provider.dart';
import 'package:stackwallet/wallets/wallet/intermediate/external_wallet.dart';

import '../pages/send_view/support/fake_wallets.dart';
import '../pages/send_view/support/send_view_harness.dart';
import '../support/wallet_opening_fakes.dart';

/// Records its lifecycle calls. Its init waits for [initDone] when
/// [isInitPending].
class _Wallet extends FakeBitcoinWallet {
  _Wallet({bool isInitPending = false}) {
    if (!isInitPending) initDone.complete();
  }

  final calls = <String>[];
  final initDone = Completer<void>();
  final _prefs = _SyncPrefs();

  @override
  _SyncPrefs get prefs => _prefs;

  @override
  Future<void> init() {
    calls.add("init");
    return initDone.future;
  }

  @override
  Future<void> exit() async => calls.add("exit");
}

class _SyncPrefs extends OpeningPrefs {
  @override
  SyncingType syncType = SyncingType.allWalletsOnStartup;

  @override
  List<String> walletIdsSyncOnStartup = [];
}

class _ExternalWallet extends _Wallet implements ExternalWallet<Bitcoin> {
  @override
  Future<void> open() async => calls.add("open");
}

mixin _CountedLifecycle<T extends CryptoCurrency> on FakeWallet<T> {
  Object? initError;
  Completer<void>? initHeld;
  var inits = 0;
  var exits = 0;

  Future<void> init() async {
    inits++;
    await initHeld?.future;
    if (initError != null) throw initError!;
  }

  Future<void> exit() async => exits++;
}

class _EthTokenWallet = FakeEthTokenWallet with _CountedLifecycle;

class _SolanaTokenWallet = FakeSolanaTokenWallet with _CountedLifecycle;

/// The context and ref of a widget that leaves the tree once [isShown] is
/// false.
class _Caller {
  final isShown = ValueNotifier(true);
  var builds = 0;
  late BuildContext context;
  late WidgetRef ref;
}

Future<_Caller> _pumpCaller(
  WidgetTester tester, {
  bool desktop = false,
  bool isClearnetEnabled = true,
  List<Override> overrides = const [],
}) async {
  final caller = _Caller();
  await pumpWalletOpener(
    tester,
    wallet: FakeBitcoinWallet(),
    desktop: desktop,
    view: ValueListenableBuilder(
      valueListenable: caller.isShown,
      builder: (_, isShown, _) => isShown
          ? Consumer(
              builder: (context, ref, _) {
                caller.builds++;
                caller.context = context;
                caller.ref = ref;
                return const SizedBox();
              },
            )
          : const SizedBox(),
    ),
    overrides: [
      nodeServiceChangeNotifierProvider.overrideWithValue(
        FakeNodeService(isClearnetEnabled: isClearnetEnabled),
      ),
      ...overrides,
    ],
  );
  return caller;
}

void _cover(_Caller caller) => unawaited(
  showDialog<void>(
    context: caller.context,
    builder: (_) => const Text("cover"),
  ),
);

void _leave(_Caller caller) => caller.isShown.value = false;

Future<void> _pumpDialog(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 100));
}

/// Lets the loading overlay of a token come and go.
Future<void> _pumpTokenLoading(WidgetTester tester) async {
  for (var i = 0; i < 5; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

/// Opens [wallet], runs [interrupt] under its loading dialog, then lets
/// [wallet] finish initializing.
Future<bool> _openInterrupted(
  WidgetTester tester,
  _Wallet wallet, {
  required bool desktop,
  required void Function(_Caller) interrupt,
}) async {
  final caller = await _pumpCaller(tester, desktop: desktop);
  final opened = openWallet(caller.context, caller.ref, wallet);
  await _pumpDialog(tester);
  interrupt(caller);
  await _pumpDialog(tester);
  wallet.initDone.complete();
  await tester.pumpAndSettle();
  return opened;
}

void main() {
  group("startWallet", () {
    test("initializes a wallet", () async {
      final wallet = _Wallet();
      await startWallet(wallet);
      expect(wallet.calls, ["init"]);
    });

    test("opens a wallet holding its own storage once initialized", () async {
      final wallet = _ExternalWallet();
      await startWallet(wallet);
      expect(wallet.calls, ["init", "open"]);
    });
  });

  for (final desktop in [false, true]) {
    group("openWallet (${desktop ? "desktop" : "mobile"})", () {
      testWidgets("opens the wallet under a loading dialog", (tester) async {
        final caller = await _pumpCaller(tester, desktop: desktop);
        final wallet = _Wallet(isInitPending: true);
        final loading = find.text("Opening ${wallet.info.name}");

        final opened = openWallet(caller.context, caller.ref, wallet);
        await _pumpDialog(tester);
        expect(loading, findsOneWidget);
        expect(wallet.calls, ["init"]);

        wallet.initDone.complete();
        await tester.pumpAndSettle();
        expect(await opened, isTrue);
        expect(loading, findsNothing);
      });

      for (final (button, outcome, isOpened, calls) in [
        ("Continue", "opens the wallet", true, ["init"]),
        ("Cancel", "keeps the wallet closed", false, <String>[]),
      ]) {
        testWidgets("a node warning closed with $button $outcome", (
          tester,
        ) async {
          final caller = await _pumpCaller(
            tester,
            desktop: desktop,
            isClearnetEnabled: false,
          );
          final wallet = _Wallet();

          final opened = openWallet(caller.context, caller.ref, wallet);
          await _pumpDialog(tester);
          expect(find.textContaining("Node connection issue"), findsOneWidget);
          await tester.tap(find.text(button));
          await tester.pumpAndSettle();

          expect(await opened, isOpened);
          expect(wallet.calls, calls);
        });
      }

      for (final (button, outcome, isOpened, inits) in [
        ("Continue", "opens the wallet", true, 1),
        ("Cancel", "keeps the wallet closed", false, 0),
      ]) {
        testWidgets("a Tor warning closed with $button $outcome", (
          tester,
        ) async {
          final caller = await _pumpCaller(
            tester,
            desktop: desktop,
            overrides: [
              prefsChangeNotifierProvider.overrideWithValue(TorPrefs()),
            ],
          );
          final wallet = TorlessWallet();

          final opened = openWallet(caller.context, caller.ref, wallet);
          await _pumpDialog(tester);
          expect(find.text("Warning!  Tor not supported."), findsOneWidget);
          await tester.tap(find.text(button));
          await tester.pumpAndSettle();

          expect(await opened, isOpened);
          expect(wallet.inits, inits);
        });
      }

      testWidgets(
        "a node warning closed with the back button keeps the wallet closed",
        (tester) async {
          final caller = await _pumpCaller(
            tester,
            desktop: desktop,
            isClearnetEnabled: false,
          );
          final wallet = _Wallet();

          final opened = openWallet(caller.context, caller.ref, wallet);
          await _pumpDialog(tester);
          await tester.binding.handlePopRoute();
          await tester.pumpAndSettle();

          expect(find.textContaining("Node connection issue"), findsNothing);
          expect(await opened, isFalse);
          expect(wallet.calls, isEmpty);
        },
      );

      testWidgets("keeps the wallet closed once its caller left the tree", (
        tester,
      ) async {
        final caller = await _pumpCaller(
          tester,
          desktop: desktop,
          isClearnetEnabled: false,
        );
        final wallet = _Wallet();

        final opened = openWallet(caller.context, caller.ref, wallet);
        await _pumpDialog(tester);
        caller.isShown.value = false;
        await tester.pump();
        await tester.tap(find.text("Continue"));
        await tester.pumpAndSettle();

        expect(await opened, isFalse);
        expect(wallet.calls, isEmpty);
      });

      for (final (where, interrupt, cover) in [
        ("of a caller that left the tree", _leave, findsNothing),
        ("under another route", _cover, findsOneWidget),
      ]) {
        testWidgets("closes the loading dialog $where", (tester) async {
          await _openInterrupted(
            tester,
            _Wallet(isInitPending: true),
            desktop: desktop,
            interrupt: interrupt,
          );

          expect(find.textContaining("Opening"), findsNothing);
          expect(find.text("cover"), cover);
        });
      }

      for (final (syncType, syncedIds, verb, calls) in [
        (SyncingType.currentWalletOnly, <String>[], "exits", ["init", "exit"]),
        (
          SyncingType.selectedWalletsAtStartup,
          <String>[],
          "exits",
          ["init", "exit"],
        ),
        (SyncingType.selectedWalletsAtStartup, ["bitcoin"], "keeps", ["init"]),
        (SyncingType.allWalletsOnStartup, <String>[], "keeps", ["init"]),
      ]) {
        testWidgets("$verb a wallet whose caller left "
            "the tree with ${syncType.name} $syncedIds", (tester) async {
          final wallet = _Wallet(isInitPending: true)
            ..prefs.syncType = syncType
            ..prefs.walletIdsSyncOnStartup = syncedIds;

          expect(
            await _openInterrupted(
              tester,
              wallet,
              desktop: desktop,
              interrupt: _leave,
            ),
            isFalse,
          );
          expect(wallet.calls, calls);
        });
      }

      testWidgets("refuses a second opening of a wallet that is loading", (
        tester,
      ) async {
        final caller = await _pumpCaller(tester, desktop: desktop);
        final wallet = _Wallet(isInitPending: true)
          ..prefs.syncType = SyncingType.currentWalletOnly;

        final first = openWallet(caller.context, caller.ref, wallet);
        await _pumpDialog(tester);
        final second = openWallet(caller.context, caller.ref, wallet);
        await _pumpDialog(tester);
        wallet.initDone.complete();
        await tester.pumpAndSettle();

        expect(await second, isFalse);
        expect(await first, isTrue);
        expect(wallet.calls, ["init"]);
        expect(
          await openWallet(caller.context, caller.ref, wallet),
          isTrue,
          reason: "the wallet is loaded again by a later opening",
        );
      });

      testWidgets("cancels the opening once a route covers its opener", (
        tester,
      ) async {
        final wallet = _Wallet(isInitPending: true)
          ..prefs.syncType = SyncingType.currentWalletOnly;

        expect(
          await _openInterrupted(
            tester,
            wallet,
            desktop: desktop,
            interrupt: _cover,
          ),
          isFalse,
        );
        expect(wallet.calls, ["init", "exit"]);
      });

      testWidgets("does not rebuild its opener on a later route change", (
        tester,
      ) async {
        final caller = await _pumpCaller(tester, desktop: desktop);
        final opened = openWallet(caller.context, caller.ref, _Wallet());
        await tester.pumpAndSettle();
        await opened;
        final builds = caller.builds;

        _cover(caller);
        await _pumpDialog(tester);

        expect(caller.builds, builds);
      });

      testWidgets("opens a wallet from an opener that was already covered", (
        tester,
      ) async {
        final caller = await _pumpCaller(tester, desktop: desktop);
        _cover(caller);
        await _pumpDialog(tester);

        final opened = openWallet(caller.context, caller.ref, _Wallet());
        await tester.pumpAndSettle();

        expect(await opened, isTrue);
      });

      testWidgets("counts a wallet that fails to initialize as opened", (
        tester,
      ) async {
        final caller = await _pumpCaller(tester, desktop: desktop);

        final opened = openWallet(
          caller.context,
          caller.ref,
          UnopenableWallet(),
        );
        await tester.pumpAndSettle();

        expect(await opened, isTrue);
      });
    });
  }

  group("openTokenWallet", () {
    testWidgets("an Ethereum token wallet replaces the current one", (
      tester,
    ) async {
      final caller = await _pumpCaller(tester);
      final previous = _EthTokenWallet(FakeEthereumWallet());
      caller.ref.read(tokenServiceStateProvider.notifier).state = previous;
      final tokenWallet = _EthTokenWallet(FakeEthereumWallet());

      final opened = openTokenWallet(caller.context, caller.ref, tokenWallet);
      await _pumpTokenLoading(tester);

      expect(await opened, isTrue);
      expect(previous.exits, 1);
      expect(tokenWallet.inits, 1);
      expect(caller.ref.read(tokenServiceStateProvider), same(tokenWallet));
    });

    testWidgets("a Solana token wallet replaces the current one", (
      tester,
    ) async {
      final caller = await _pumpCaller(tester);
      final previous = _SolanaTokenWallet(FakeSolanaWallet());
      caller.ref.read(solanaTokenServiceStateProvider.notifier).state =
          previous;
      final tokenWallet = _SolanaTokenWallet(FakeSolanaWallet());

      final opened = openTokenWallet(caller.context, caller.ref, tokenWallet);
      await _pumpTokenLoading(tester);

      expect(await opened, isTrue);
      expect(previous.exits, 1);
      expect(tokenWallet.inits, 1);
      expect(
        caller.ref.read(solanaTokenServiceStateProvider),
        same(tokenWallet),
      );
    });

    testWidgets("keeps the current token wallet when the opening cannot "
        "start", (tester) async {
      final caller = await _pumpCaller(tester);
      final previous = _SolanaTokenWallet(FakeSolanaWallet());
      caller.ref.read(solanaTokenServiceStateProvider.notifier).state =
          previous;
      final tokenWallet = _SolanaTokenWallet(FakeSolanaWallet());
      _cover(caller);
      await _pumpDialog(tester);

      expect(
        await openTokenWallet(caller.context, caller.ref, tokenWallet),
        isFalse,
      );

      expect(previous.exits, 0);
      expect(tokenWallet.inits, 0);
      expect(caller.ref.read(solanaTokenServiceStateProvider), same(previous));
    });

    for (final (opaqueBG, overlay, alpha) in [
      (false, "a see-through", 0.6),
      (true, "an opaque", 1.0),
    ]) {
      testWidgets("loads a token under $overlay overlay", (tester) async {
        final caller = await _pumpCaller(tester);
        final tokenWallet = _SolanaTokenWallet(FakeSolanaWallet())
          ..initHeld = Completer();

        final opened = openTokenWallet(
          caller.context,
          caller.ref,
          tokenWallet,
          opaqueBG: opaqueBG,
        );
        await _pumpTokenLoading(tester);

        expect(
          overlayAlpha(tester, find.text("Loading ${testSolContract.name}")),
          alpha,
        );

        tokenWallet.initHeld!.complete();
        await _pumpTokenLoading(tester);
        expect(await opened, isTrue);
      });
    }

    testWidgets("a wallet that is no token wallet is refused", (tester) async {
      final caller = await _pumpCaller(tester);

      expect(
        openTokenWallet(caller.context, caller.ref, FakeBitcoinWallet()),
        throwsArgumentError,
      );
    });

    testWidgets("a token wallet that fails to initialize shows a dialog", (
      tester,
    ) async {
      final caller = await _pumpCaller(tester);
      final tokenWallet = _SolanaTokenWallet(FakeSolanaWallet())
        ..initError = Exception("token mint unreadable");

      late Future<bool> opened;
      final logged = await logs(() async {
        opened = openTokenWallet(caller.context, caller.ref, tokenWallet);
        await _pumpTokenLoading(tester);
      });
      expect(
        logged.join(),
        allOf(
          contains("${testSolContract.name} (${testSolContract.address})"),
          contains("token mint unreadable"),
        ),
      );
      expect(find.text("Failed to load token data"), findsOneWidget);
      expect(find.textContaining("A send will try"), findsNothing);
      await tester.tap(find.text("OK"));
      await tester.pumpAndSettle();

      expect(await opened, isFalse);
      expect(find.text("Failed to load token data"), findsNothing);
    });

    testWidgets("an Ethereum token wallet that fails to initialize is opened "
        "after the dialog", (tester) async {
      final caller = await _pumpCaller(tester);
      final tokenWallet = _EthTokenWallet(FakeEthereumWallet())
        ..initError = Exception("token contract unreadable");

      late Future<bool> opened;
      final logged = await logs(() async {
        opened = openTokenWallet(caller.context, caller.ref, tokenWallet);
        await _pumpTokenLoading(tester);
      });
      expect(
        find.text(
          "The token opens with its last known balance and history. "
          "A send will try to load its data again.",
        ),
        findsOneWidget,
      );
      await tester.tap(find.text("OK"));
      await tester.pumpAndSettle();

      expect(
        logged.join(),
        contains("${testEthContract.name} (${testEthContract.address})"),
      );
      expect(await opened, isTrue);
    });

    testWidgets("a token failure is shown once the route covering its "
        "loading left", (tester) async {
      final caller = await _pumpCaller(tester);
      final tokenWallet = _SolanaTokenWallet(FakeSolanaWallet())
        ..initHeld = Completer()
        ..initError = Exception("token mint unreadable");

      final opened = openTokenWallet(caller.context, caller.ref, tokenWallet);
      await _pumpTokenLoading(tester);
      _cover(caller);
      await _pumpDialog(tester);
      tokenWallet.initHeld!.complete();
      await _pumpTokenLoading(tester);
      expect(find.text("Failed to load token data"), findsNothing);

      Navigator.of(caller.context).pop();
      await _pumpTokenLoading(tester);
      await tester.tap(find.text("OK"));
      await tester.pumpAndSettle();

      expect(await opened, isFalse);
    });

    testWidgets("a token wallet failing once its caller left the tree is "
        "left unreported", (tester) async {
      final caller = await _pumpCaller(tester);
      final tokenWallet = _SolanaTokenWallet(FakeSolanaWallet())
        ..initHeld = Completer()
        ..initError = Exception("token mint unreadable");

      final opened = openTokenWallet(caller.context, caller.ref, tokenWallet);
      await _pumpTokenLoading(tester);
      caller.isShown.value = false;
      await tester.pump();
      tokenWallet.initHeld!.complete();
      await _pumpTokenLoading(tester);

      expect(await opened, isFalse);
      expect(find.text("Failed to load token data"), findsNothing);
    });
  });
}
