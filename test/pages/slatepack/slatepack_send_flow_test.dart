import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:platform/platform.dart' as platform;
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/isar/models/transaction_note.dart';
import 'package:stackwallet/models/isar/stack_theme.dart';
import 'package:stackwallet/models/slatepack_models.dart';
import 'package:stackwallet/pages/slatepack/slatepack_dialog.dart';
import 'package:stackwallet/pages/slatepack/slatepack_send_flow.dart';
import 'package:stackwallet/themes/stack_colors.dart';
import 'package:stackwallet/themes/theme_providers.dart';
import 'package:stackwallet/utilities/amount/amount.dart';
import 'package:stackwallet/utilities/amount/amount_formatter.dart';
import 'package:stackwallet/utilities/amount/amount_unit.dart';
import 'package:stackwallet/utilities/stack_file_system.dart';
import 'package:stackwallet/utilities/util.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/isar/models/wallet_info.dart';
import 'package:stackwallet/wallets/wallet/impl/epiccash_wallet.dart';
import 'package:stackwallet/wallets/wallet/impl/mimblewimblecoin_wallet.dart';
import 'package:stackwallet/wallets/wallet/wallet_mixin_interfaces/slatepack_interface.dart';
import 'package:stackwallet/widgets/custom_loading_overlay.dart';

import '../../sample_data/theme_json.dart';

class _Info extends Fake implements WalletInfo {
  _Info(this.coin);

  @override
  final CryptoCurrency coin;
}

class _Wallet extends EpiccashWallet {
  _Wallet({
    this.createdAmount,
    this.createdFee,
    this.createdSlatepack = '{}',
    this.createError,
    this.failedSlateId,
    this.cancelResult = '',
    this.gate,
    this.sendAllTerms,
    this.changedSendAllTerms,
  }) : super(CryptoCurrencyNetwork.main);

  /// What a send of the whole balance would give, for a wallet that can.
  ({Amount amount, Amount fee})? sendAllTerms;

  /// When set, the balance changes as the first send of it is created, to
  /// these terms.
  ({Amount amount, Amount fee})? changedSendAllTerms;
  final sendAllCreates = <({Amount amount, Amount fee})>[];
  int sendAllEstimates = 0;

  final int? createdAmount;
  final int? createdFee;
  final String? createdSlatepack;
  final String? createError;
  final String? failedSlateId;
  final String cancelResult;
  final Completer<void>? gate;

  int created = 0;
  int refreshed = 0;
  final cancelled = <String>[];
  String? requestedRecipient;

  @override
  String get walletId => 'wallet-1';

  @override
  WalletInfo get info => _Info(cryptoCurrency);

  @override
  Future<void> refresh({bool doScan = true}) async {
    refreshed++;
  }

  @override
  Future<SlatepackResult> createSlatepack({
    required Amount amount,
    String? recipientAddress,
    String? message,
  }) async {
    created++;
    requestedRecipient = recipientAddress;
    await gate?.future;
    if (createError != null) {
      return SlatepackResult(
        success: false,
        slateId: failedSlateId,
        error: createError,
      );
    }
    return SlatepackResult(
      success: true,
      slatepack: createdSlatepack,
      slateId: 'slate-1',
      state: SlateState.s1,
      amount: createdAmount == null ? null : _amount(createdAmount!),
      fee: createdFee == null ? null : _amount(createdFee!),
    );
  }

  @override
  Future<String> cancelPendingTransactionAndPost(String txSlateId) async {
    cancelled.add(txSlateId);
    return cancelResult;
  }

  @override
  bool get supportsSlatepackSendAll => sendAllTerms != null;

  @override
  Future<({Amount amount, Amount fee})> estimateSlatepackSendAll() async {
    sendAllEstimates++;
    return sendAllTerms!;
  }

  @override
  Future<SlatepackResult> createSlatepackSendAll({
    required Amount amount,
    required Amount fee,
    String? recipientAddress,
  }) async {
    sendAllCreates.add((amount: amount, fee: fee));
    final changed = changedSendAllTerms;
    if (changed != null) {
      changedSendAllTerms = null;
      sendAllTerms = changed;
      throw const SlatepackSendAllChangedException('terms changed');
    }
    return SlatepackResult(
      success: true,
      slatepack: createdSlatepack,
      slateId: 'slate-1',
      state: SlateState.s1,
      amount: amount,
      fee: fee,
    );
  }
}

class _SynchronousMwcWallet extends MimblewimblecoinWallet {
  _SynchronousMwcWallet({required this.onCreate, required this.gate})
    : super(CryptoCurrencyNetwork.main);

  final VoidCallback onCreate;
  final Completer<void> gate;

  @override
  String get walletId => 'wallet-1';

  @override
  WalletInfo get info => _Info(cryptoCurrency);

  @override
  Future<SlatepackResult> createSlatepack({
    required Amount amount,
    String? recipientAddress,
    String? message,
  }) async {
    onCreate();
    await gate.future;
    return SlatepackResult(
      success: true,
      slatepack: 'BEGINSLATEPACK. test. ENDSLATEPACK.',
      slateId: 'mwc-slate-1',
      state: SlateState.s1,
      amount: amount,
      fee: _amount(1),
    );
  }
}

class _Notes extends Fake implements MainDB {
  _Notes({this.fail = false});

  final bool fail;
  final notes = <TransactionNote>[];

  @override
  Future<void> putTransactionNote(TransactionNote note) async {
    if (fail) throw StateError('note unavailable');
    notes.add(note);
  }
}

Amount _amount(int raw) =>
    Amount(rawValue: BigInt.from(raw), fractionDigits: 8);

AmountFormatter _formatter(CryptoCurrency coin) => AmountFormatter(
  unit: AmountUnit.normal,
  locale: 'en_US',
  coin: coin,
  maxDecimals: coin.fractionDigits,
);

Future<ValueNotifier<bool>> _pumpSend(
  WidgetTester tester,
  SlatepackInterface wallet, {
  MainDB? db,
  bool nestedNavigator = false,
  String? recipientAddress,
  bool sendAll = false,
}) async {
  tester.view.physicalSize = const Size(1400, 2400);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final previousThemes = StackFileSystem.themesDir;
  StackFileSystem.themesDir = Directory('test/sample_data').absolute;
  addTearDown(() => StackFileSystem.themesDir = previousThemes);

  final succeeded = ValueNotifier(false);
  addTearDown(succeeded.dispose);
  final theme = StackTheme.fromJson(json: lightThemeJsonMap);
  final format = _formatter(wallet.cryptoCurrency).format;
  final homeBody = Scaffold(
    body: Builder(
      builder: (context) => TextButton(
        key: const Key('createSlate'),
        onPressed: () {
          unawaited(
            SlatepackSendFlow.run(
              context: context,
              wallet: wallet,
              amount: _amount(100),
              recipientAddress: recipientAddress,
              message: 'on-chain note',
              localNote: 'local note',
              db: db ?? _Notes(),
              format: format,
              sendAll: sendAll,
            ).then((value) => succeeded.value = value),
          );
        },
        child: const Text('Create'),
      ),
    ),
  );
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        themeProvider.overrideWithProvider(StateProvider((_) => theme)),
      ],
      child: MaterialApp(
        theme: ThemeData(extensions: [StackColors.fromStackColorTheme(theme)]),
        home: nestedNavigator
            ? Navigator(
                onGenerateRoute: (_) =>
                    MaterialPageRoute<void>(builder: (_) => homeBody),
              )
            : homeBody,
      ),
    ),
  );
  await tester.tap(find.byKey(const Key('createSlate')));
  await tester.pump();
  return succeeded;
}

void main() {
  testWidgets('the recipient address is forwarded', (tester) async {
    final wallet = _Wallet(createdAmount: 100, createdFee: 1);

    await _pumpSend(tester, wallet, recipientAddress: 'grin1recipient');
    await tester.pumpAndSettle();

    expect(wallet.requestedRecipient, 'grin1recipient');
    expect(find.byType(SlatepackDialog), findsOneWidget);
  });

  testWidgets('send all is approved at the amount after the fee, and the '
      'slate is created for that amount', (tester) async {
    final wallet = _Wallet(
      sendAllTerms: (amount: _amount(97), fee: _amount(3)),
    );
    final format = _formatter(wallet.cryptoCurrency).format;
    final succeeded = await _pumpSend(tester, wallet, sendAll: true);
    await tester.pumpAndSettle();

    expect(
      find.textContaining(
        'The recipient gets ${format(_amount(97))} and the fee is '
        '${format(_amount(3))}.',
      ),
      findsOneWidget,
    );
    expect(wallet.sendAllCreates, isEmpty);
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();

    expect(wallet.sendAllCreates, [(amount: _amount(97), fee: _amount(3))]);
    expect(wallet.created, 0);
    expect(wallet.cancelled, isEmpty);
    expect(find.byType(SlatepackDialog), findsOneWidget);
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(succeeded.value, isTrue);
  });

  testWidgets('a send all whose balance changed before it was created is '
      'estimated and approved again', (tester) async {
    final wallet = _Wallet(
      sendAllTerms: (amount: _amount(97), fee: _amount(3)),
      changedSendAllTerms: (amount: _amount(146), fee: _amount(4)),
    );
    final format = _formatter(wallet.cryptoCurrency).format;
    final succeeded = await _pumpSend(tester, wallet, sendAll: true);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();

    expect(find.text('Balance changed'), findsOneWidget);
    expect(find.byType(SlatepackDialog), findsNothing);
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();

    expect(wallet.sendAllEstimates, 2);
    expect(
      find.textContaining(
        'The recipient gets ${format(_amount(146))} and the fee is '
        '${format(_amount(4))}.',
      ),
      findsOneWidget,
    );
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();

    expect(wallet.sendAllCreates, [
      (amount: _amount(97), fee: _amount(3)),
      (amount: _amount(146), fee: _amount(4)),
    ]);
    expect(find.byType(SlatepackDialog), findsOneWidget);
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(succeeded.value, isTrue);
  });

  testWidgets('a send all that is not approved creates nothing', (
    tester,
  ) async {
    final wallet = _Wallet(
      sendAllTerms: (amount: _amount(97), fee: _amount(3)),
    );
    final succeeded = await _pumpSend(tester, wallet, sendAll: true);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(wallet.sendAllCreates, isEmpty);
    expect(wallet.created, 0);
    expect(succeeded.value, isFalse);
  });

  testWidgets('native creation starts after the progress route is visible', (
    tester,
  ) async {
    double? routeOpacity;
    final gate = Completer<void>();
    late final _SynchronousMwcWallet wallet;
    wallet = _SynchronousMwcWallet(
      gate: gate,
      onCreate: () {
        final overlays = find.byType(CustomLoadingOverlay).evaluate();
        routeOpacity = overlays.isEmpty
            ? -1
            : ModalRoute.of(overlays.single)!.animation!.value;
      },
    );

    await _pumpSend(tester, wallet);
    for (var i = 0; i < 10 && routeOpacity == null; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }

    expect(routeOpacity, 1);
    expect(find.text('Building slatepack...'), findsOneWidget);

    gate.complete();
    await tester.pumpAndSettle();
    expect(find.byType(SlatepackDialog), findsOneWidget);
  });

  testWidgets(
    'the result shows actual fee, saves note, and refreshes on close',
    (tester) async {
      final wallet = _Wallet(createdAmount: 100, createdFee: 3);
      final notes = _Notes();
      final succeeded = await _pumpSend(tester, wallet, db: notes);
      await tester.pumpAndSettle();

      final format = _formatter(wallet.cryptoCurrency).format;
      final dialog = find.byType(SlatepackDialog);
      expect(dialog, findsOneWidget);
      expect(
        find.descendant(of: dialog, matching: find.text(format(_amount(3)))),
        findsOneWidget,
      );
      expect(notes.notes.single.txid, 'slate-1');
      expect(notes.notes.single.value, 'local note');
      expect(wallet.refreshed, 0);

      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(succeeded.value, isTrue);
      expect(wallet.refreshed, 1);
    },
  );

  testWidgets('a local-note failure does not hide the created slate', (
    tester,
  ) async {
    final wallet = _Wallet(createdAmount: 100, createdFee: 3);
    await _pumpSend(tester, wallet, db: _Notes(fail: true));
    await tester.pumpAndSettle();

    expect(find.byType(SlatepackDialog), findsOneWidget);
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(
      find.text(
        'The transaction was created successfully, but its local '
        'note could not be saved.',
      ),
      findsOneWidget,
    );
  });

  testWidgets('a slate for another amount is cancelled and not shown', (
    tester,
  ) async {
    final wallet = _Wallet(createdAmount: 90, createdFee: 1);
    final succeeded = await _pumpSend(tester, wallet);
    await tester.pumpAndSettle();

    expect(wallet.cancelled, ['slate-1']);
    expect(find.byType(SlatepackDialog), findsNothing);
    expect(find.text('Could not create the slate'), findsOneWidget);
    expect(find.textContaining('instead of the requested'), findsOneWidget);
    expect(succeeded.value, isFalse);
  });

  testWidgets('a failed cancellation is reported after an amount mismatch', (
    tester,
  ) async {
    final wallet = _Wallet(
      createdAmount: 90,
      createdFee: 1,
      cancelResult: 'wallet busy',
    );
    await _pumpSend(tester, wallet);
    await tester.pumpAndSettle();

    expect(wallet.cancelled, ['slate-1']);
    expect(find.textContaining('wallet busy'), findsOneWidget);
    expect(find.textContaining('Cancel it from its details'), findsOneWidget);
  });

  testWidgets('an incomplete native result is cancelled and not shown', (
    tester,
  ) async {
    final wallet = _Wallet();
    final succeeded = await _pumpSend(tester, wallet);
    await tester.pumpAndSettle();

    expect(wallet.cancelled, ['slate-1']);
    expect(find.byType(SlatepackDialog), findsNothing);
    expect(find.text('Could not create the slate'), findsOneWidget);
    expect(find.textContaining('complete amount'), findsOneWidget);
    expect(succeeded.value, isFalse);
  });

  testWidgets('a native error is shown without an exception prefix', (
    tester,
  ) async {
    final wallet = _Wallet(createError: 'Exception: wallet is locked');
    await _pumpSend(tester, wallet);
    await tester.pumpAndSettle();

    expect(find.text('wallet is locked'), findsOneWidget);
    expect(find.textContaining('Exception:'), findsNothing);
    expect(wallet.cancelled, isEmpty);
  });

  testWidgets('a completed slate waits below an intervening lock route', (
    tester,
  ) async {
    final gate = Completer<void>();
    final wallet = _Wallet(gate: gate, createdAmount: 100, createdFee: 1);
    await _pumpSend(tester, wallet);
    await tester.pump(const Duration(milliseconds: 500));

    final root = Navigator.of(
      tester.element(find.byType(CustomLoadingOverlay)),
      rootNavigator: true,
    );
    unawaited(
      root.push(
        MaterialPageRoute<void>(builder: (_) => const Text('lock route')),
      ),
    );
    await tester.pumpAndSettle();

    gate.complete();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('lock route'), findsOneWidget);
    expect(find.byType(SlatepackDialog), findsNothing);

    root.pop();
    await tester.pumpAndSettle();
    expect(find.byType(SlatepackDialog), findsOneWidget);
  });

  testWidgets('desktop OK on create error keeps Home on root navigator', (
    tester,
  ) async {
    final previousPlatform = Util.layoutPlatform;
    final previousWidth = Util.screenWidth;
    Util.layoutPlatform = platform.FakePlatform(operatingSystem: 'linux');
    Util.screenWidth = 1400;
    addTearDown(() {
      Util.layoutPlatform = previousPlatform;
      Util.screenWidth = previousWidth;
    });

    final wallet = _Wallet(createError: 'Exception: wallet is locked');
    await _pumpSend(tester, wallet);
    await tester.pumpAndSettle();

    expect(find.text('Could not create the slate'), findsOneWidget);
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('createSlate')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('desktop OK on note failure keeps Home on root navigator', (
    tester,
  ) async {
    final previousPlatform = Util.layoutPlatform;
    final previousWidth = Util.screenWidth;
    Util.layoutPlatform = platform.FakePlatform(operatingSystem: 'linux');
    Util.screenWidth = 1400;
    addTearDown(() {
      Util.layoutPlatform = previousPlatform;
      Util.screenWidth = previousWidth;
    });

    final wallet = _Wallet(createdAmount: 100, createdFee: 3);
    final succeeded = await _pumpSend(tester, wallet, db: _Notes(fail: true));
    await tester.pumpAndSettle();

    expect(find.byType(SlatepackDialog), findsOneWidget);
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();

    expect(find.text('Local note not saved'), findsOneWidget);
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('createSlate')), findsOneWidget);
    expect(succeeded.value, isTrue);
    expect(wallet.refreshed, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('aborts without creating when covered by a lock screen', (
    tester,
  ) async {
    final previousThemes = StackFileSystem.themesDir;
    StackFileSystem.themesDir = Directory('test/sample_data').absolute;
    addTearDown(() => StackFileSystem.themesDir = previousThemes);
    final theme = StackTheme.fromJson(json: lightThemeJsonMap);
    final wallet = _Wallet(createdAmount: 100, createdFee: 1);
    late BuildContext hostContext;

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          themeProvider.overrideWithProvider(StateProvider((_) => theme)),
        ],
        child: MaterialApp(
          theme: ThemeData(
            extensions: [StackColors.fromStackColorTheme(theme)],
          ),
          home: Builder(
            builder: (context) {
              hostContext = context;
              return const Scaffold(body: Text('Host'));
            },
          ),
        ),
      ),
    );

    unawaited(
      Navigator.of(
        hostContext,
      ).push(MaterialPageRoute<void>(builder: (_) => const Text('lock route'))),
    );
    await tester.pumpAndSettle();

    final created = await SlatepackSendFlow.run(
      context: hostContext,
      wallet: wallet,
      amount: _amount(100),
      message: '',
      localNote: '',
      db: _Notes(),
      format: _formatter(wallet.cryptoCurrency).format,
    );
    expect(created, isFalse);
    expect(wallet.created, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('aborts without creating if overlay closes before presentation', (
    tester,
  ) async {
    final wallet = _Wallet(createdAmount: 100, createdFee: 1);
    final succeeded = await _pumpSend(tester, wallet);
    await tester.pump();

    Navigator.of(
      tester.element(find.byType(CustomLoadingOverlay)),
      rootNavigator: true,
    ).pop();
    await tester.pumpAndSettle();

    expect(wallet.created, 0);
    expect(succeeded.value, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('blank slatepack payload with slateId rolls back', (
    tester,
  ) async {
    final wallet = _Wallet(
      createdAmount: 100,
      createdFee: 1,
      createdSlatepack: '   ',
    );
    final succeeded = await _pumpSend(tester, wallet);
    await tester.pumpAndSettle();

    expect(wallet.cancelled, ['slate-1']);
    expect(find.byType(SlatepackDialog), findsNothing);
    expect(find.text('Could not create the slate'), findsOneWidget);
    expect(find.textContaining('did not return a slate'), findsOneWidget);
    expect(succeeded.value, isFalse);
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(wallet.refreshed, 0);
  });

  testWidgets(
    'failed creation returning a locked slateId refreshes after error OK',
    (tester) async {
      final wallet = _Wallet(
        createError: 'encode failed (Note: failed to cancel)',
        failedSlateId: 'locked-slate-1',
      );
      final succeeded = await _pumpSend(tester, wallet);
      await tester.pumpAndSettle();

      expect(find.text('Could not create the slate'), findsOneWidget);
      expect(wallet.refreshed, 0);
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();

      expect(wallet.refreshed, 1);
      expect(succeeded.value, isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('desktop send flow completes inside a nested navigator', (
    tester,
  ) async {
    final previousPlatform = Util.layoutPlatform;
    final previousWidth = Util.screenWidth;
    Util.layoutPlatform = platform.FakePlatform(operatingSystem: 'linux');
    Util.screenWidth = 1400;
    addTearDown(() {
      Util.layoutPlatform = previousPlatform;
      Util.screenWidth = previousWidth;
    });

    final wallet = _Wallet(createdAmount: 100, createdFee: 3);
    final succeeded = await _pumpSend(tester, wallet, nestedNavigator: true);
    await tester.pumpAndSettle();

    expect(find.byType(SlatepackDialog), findsOneWidget);
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();

    expect(succeeded.value, isTrue);
    expect(wallet.refreshed, 1);
    expect(tester.takeException(), isNull);
  });
}
