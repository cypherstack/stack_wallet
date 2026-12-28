import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:platform/platform.dart' as platform;
import 'package:stackwallet/models/isar/stack_theme.dart';
import 'package:stackwallet/pages/slatepack/slatepack_cancel_transaction_dialog.dart';
import 'package:stackwallet/pages/wallet_view/wallet_view.dart';
import 'package:stackwallet/themes/stack_colors.dart';
import 'package:stackwallet/utilities/util.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/wallet/impl/epiccash_wallet.dart';

import '../../sample_data/theme_json.dart';

class _CancelWallet extends EpiccashWallet {
  _CancelWallet({this.cancelError, this.cancelReturn})
    : super(CryptoCurrencyNetwork.main);

  final Exception? cancelError;
  final String? cancelReturn;
  int cancelCalls = 0;
  int refreshCalls = 0;

  @override
  Future<String> cancelPendingTransactionAndPost(String txSlateId) async {
    cancelCalls++;
    if (cancelError != null) throw cancelError!;
    return cancelReturn ?? '';
  }

  @override
  Future<void> refresh({bool doScan = true}) async {
    refreshCalls++;
  }
}

void main() {
  group('canCancelSlateTransaction', () {
    test('allows every pending slate state the wallet can cancel', () {
      expect(
        canCancelSlateTransaction(
          slateId: 'outgoing-s1',
          isCancelled: false,
          confirmations: 0,
        ),
        isTrue,
      );
      expect(
        canCancelSlateTransaction(
          slateId: 'incoming-s2',
          isCancelled: false,
          confirmations: 0,
        ),
        isTrue,
        reason: 'a receiver must be able to unlock an abandoned receive',
      );
      expect(
        canCancelSlateTransaction(
          slateId: 'finalized-but-not-broadcast',
          isCancelled: false,
          confirmations: 0,
        ),
        isTrue,
        reason: 'an unbroadcast finalized send must not leave funds stuck',
      );
    });

    test('rejects records that are not pending cancellable slates', () {
      expect(
        canCancelSlateTransaction(
          slateId: null,
          isCancelled: false,
          confirmations: 0,
        ),
        isFalse,
      );
      expect(
        canCancelSlateTransaction(
          slateId: '',
          isCancelled: false,
          confirmations: 0,
        ),
        isFalse,
      );
      expect(
        canCancelSlateTransaction(
          slateId: 'cancelled',
          isCancelled: true,
          confirmations: 0,
        ),
        isFalse,
      );
      expect(
        canCancelSlateTransaction(
          slateId: 'confirmed',
          isCancelled: false,
          confirmations: 1,
        ),
        isFalse,
      );
    });
  });

  for (final width in [320.0, 375.0, 412.0]) {
    testWidgets('cancel confirmation fits at ${width.toInt()} dp', (
      tester,
    ) async {
      final previousPlatform = Util.layoutPlatform;
      Util.layoutPlatform = platform.FakePlatform(operatingSystem: 'android');
      addTearDown(() => Util.layoutPlatform = previousPlatform);
      tester.view.physicalSize = Size(width, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final previousWidth = Util.screenWidth;
      Util.screenWidth = width;
      addTearDown(() => Util.screenWidth = previousWidth);

      final theme = StackTheme.fromJson(json: lightThemeJsonMap);
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(
            extensions: [StackColors.fromStackColorTheme(theme)],
          ),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(1.15)),
            child: child!,
          ),
          home: const SlatepackCancelTransactionDialog(),
        ),
      );

      expect(find.text('Go back'), findsOneWidget);
      expect(find.text('Cancel it'), findsOneWidget);
      expect(find.text('Cancel transaction'), findsNothing);
      expect(
        find.textContaining('may not prevent another party'),
        findsOneWidget,
      );
      expect(find.textContaining('can no longer complete'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('cancel confirmation returns the selected action', (
    tester,
  ) async {
    final theme = StackTheme.fromJson(json: lightThemeJsonMap);
    bool? result;
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(extensions: [StackColors.fromStackColorTheme(theme)]),
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              result = await showDialog<bool>(
                context: context,
                builder: (_) => const SlatepackCancelTransactionDialog(),
              );
            },
            child: const Text('Show'),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Show'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Go back'));
    await tester.pumpAndSettle();
    expect(result, isFalse);

    await tester.tap(find.text('Show'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel it'));
    await tester.pumpAndSettle();
    expect(result, isTrue);
  });

  testWidgets(
    'cancelSlatepackTransaction treats empty-message exception as failure',
    (tester) async {
      final previousPlatform = Util.layoutPlatform;
      final previousWidth = Util.screenWidth;
      Util.layoutPlatform = platform.FakePlatform(operatingSystem: 'android');
      Util.screenWidth = 400;
      addTearDown(() {
        Util.layoutPlatform = previousPlatform;
        Util.screenWidth = previousWidth;
      });

      final wallet = _CancelWallet(cancelError: Exception(''));
      final theme = StackTheme.fromJson(json: lightThemeJsonMap);
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(
            extensions: [StackColors.fromStackColorTheme(theme)],
          ),
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () {
                unawaited(
                  cancelSlatepackTransaction(
                    context: context,
                    wallet: wallet,
                    slateId: 'slate-1',
                  ),
                );
              },
              child: const Text('Cancel tx'),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Cancel tx'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel it'));
      await tester.pumpAndSettle();

      expect(wallet.cancelCalls, 1);
      expect(wallet.refreshCalls, 0);
      expect(find.text('Failed to cancel transaction'), findsNWidgets(2));
      expect(find.text('Transaction cancelled'), findsNothing);

      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      expect(find.text('Cancel tx'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'cancelSlatepackTransaction strips Exception prefix from returned error',
    (tester) async {
      final previousPlatform = Util.layoutPlatform;
      final previousWidth = Util.screenWidth;
      Util.layoutPlatform = platform.FakePlatform(operatingSystem: 'android');
      Util.screenWidth = 400;
      addTearDown(() {
        Util.layoutPlatform = previousPlatform;
        Util.screenWidth = previousWidth;
      });

      final wallet = _CancelWallet(
        cancelReturn: 'Exception: Wallet not initialized',
      );
      final theme = StackTheme.fromJson(json: lightThemeJsonMap);
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(
            extensions: [StackColors.fromStackColorTheme(theme)],
          ),
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () {
                unawaited(
                  cancelSlatepackTransaction(
                    context: context,
                    wallet: wallet,
                    slateId: 'slate-1',
                  ),
                );
              },
              child: const Text('Cancel tx'),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Cancel tx'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel it'));
      await tester.pumpAndSettle();

      expect(find.text('Failed to cancel transaction'), findsOneWidget);
      expect(find.text('Wallet not initialized'), findsOneWidget);
      expect(find.text('Exception: Wallet not initialized'), findsNothing);

      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      expect(find.text('Cancel tx'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'cancelSlatepackTransaction succeeds from desktop details dialog',
    (tester) async {
      final previousPlatform = Util.layoutPlatform;
      final previousWidth = Util.screenWidth;
      Util.layoutPlatform = platform.FakePlatform(operatingSystem: 'linux');
      Util.screenWidth = 1400;
      addTearDown(() {
        Util.layoutPlatform = previousPlatform;
        Util.screenWidth = previousWidth;
      });
      tester.view.physicalSize = const Size(1400, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final wallet = _CancelWallet();
      final theme = StackTheme.fromJson(json: lightThemeJsonMap);
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(
            extensions: [StackColors.fromStackColorTheme(theme)],
          ),
          home: Navigator(
            onGenerateRoute: (_) => MaterialPageRoute<void>(
              builder: (_) => Builder(
                builder: (hostContext) => TextButton(
                  onPressed: () {
                    unawaited(
                      showDialog<void>(
                        context: hostContext,
                        builder: (dialogContext) => TextButton(
                          onPressed: () {
                            unawaited(
                              cancelSlatepackTransaction(
                                context: dialogContext,
                                wallet: wallet,
                                slateId: 'slate-1',
                              ),
                            );
                          },
                          child: const Text('Cancel tx'),
                        ),
                      ),
                    );
                  },
                  child: const Text('Open details'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Open details'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel tx'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel it'));
      await tester.pumpAndSettle();

      expect(wallet.cancelCalls, 1);
      expect(find.text('Transaction cancelled'), findsOneWidget);
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();

      expect(find.text('Open details'), findsOneWidget);
      expect(find.text('Cancel tx'), findsNothing);
      expect(wallet.refreshCalls, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'cancelSlatepackTransaction pops inner navigator route back to wallet',
    (tester) async {
      final previousPlatform = Util.layoutPlatform;
      final previousWidth = Util.screenWidth;
      Util.layoutPlatform = platform.FakePlatform(operatingSystem: 'android');
      Util.screenWidth = 400;
      addTearDown(() {
        Util.layoutPlatform = previousPlatform;
        Util.screenWidth = previousWidth;
      });
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final wallet = _CancelWallet();
      final theme = StackTheme.fromJson(json: lightThemeJsonMap);
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(
            extensions: [StackColors.fromStackColorTheme(theme)],
          ),
          home: Navigator(
            onGenerateRoute: (_) => MaterialPageRoute<void>(
              settings: const RouteSettings(name: WalletView.routeName),
              builder: (walletContext) => TextButton(
                onPressed: () {
                  unawaited(
                    Navigator.of(walletContext).push(
                      MaterialPageRoute<void>(
                        builder: (detailsContext) => TextButton(
                          onPressed: () {
                            unawaited(
                              cancelSlatepackTransaction(
                                context: detailsContext,
                                wallet: wallet,
                                slateId: 'slate-1',
                              ),
                            );
                          },
                          child: const Text('Cancel tx'),
                        ),
                      ),
                    ),
                  );
                },
                child: const Text('Open details'),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Open details'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel tx'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel it'));
      await tester.pumpAndSettle();

      expect(wallet.cancelCalls, 1);
      expect(find.text('Transaction cancelled'), findsOneWidget);
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();

      expect(find.text('Open details'), findsOneWidget);
      expect(find.text('Cancel tx'), findsNothing);
      expect(wallet.refreshCalls, 1);
      expect(tester.takeException(), isNull);
    },
  );
}
