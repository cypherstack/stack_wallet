import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/utilities/route_presentation.dart';

void main() {
  testWidgets('route presentation completes when the route is dismissed', (
    tester,
  ) async {
    late BuildContext context;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (builderContext) {
            context = builderContext;
            return const SizedBox();
          },
        ),
      ),
    );

    final route = DialogRoute<void>(
      context: context,
      builder: (_) => const Text('Progress'),
    );
    final navigator = Navigator.of(context);
    unawaited(navigator.push(route));
    await tester.pump();

    final presented = waitForRoutePresentation(route);
    await tester.pump();
    navigator.removeRoute(route);
    await tester.pumpAndSettle();

    await expectLater(
      presented.timeout(const Duration(seconds: 1)),
      completion(isFalse),
    );
  });

  testWidgets('current-aware dismissal waits below a newer lock route', (
    tester,
  ) async {
    late BuildContext context;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (builderContext) {
            context = builderContext;
            return const Text('Home');
          },
        ),
      ),
    );

    final navigator = Navigator.of(context);
    final progress = CurrentAwareDialogRoute<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const Text('Cancelling'),
    );
    unawaited(navigator.push(progress));
    await tester.pumpAndSettle();
    unawaited(
      navigator.push(
        MaterialPageRoute<void>(builder: (_) => const Text('Locked')),
      ),
    );
    await tester.pumpAndSettle();

    var completed = false;
    final dismissal =
        dismissCurrentAwareDialogRoute(
          navigator: navigator,
          route: progress,
        ).then((value) {
          completed = true;
          return value;
        });
    await tester.pump();

    expect(completed, isFalse);
    expect(find.text('Locked'), findsOneWidget);

    navigator.pop();
    await tester.pumpAndSettle();

    expect(await dismissal, isTrue);
    expect(find.text('Cancelling'), findsNothing);
    expect(find.text('Home'), findsOneWidget);
  });

  testWidgets('waitUntilCurrent waits across chained covering routes', (
    tester,
  ) async {
    late BuildContext context;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (builderContext) {
            context = builderContext;
            return const Text('Home');
          },
        ),
      ),
    );

    final navigator = Navigator.of(context);
    final progress = CurrentAwareDialogRoute<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const Text('Progress'),
    );
    unawaited(navigator.push(progress));
    await tester.pumpAndSettle();
    unawaited(
      navigator.push(
        MaterialPageRoute<void>(builder: (_) => const Text('Cover1')),
      ),
    );
    await tester.pumpAndSettle();

    var completed = false;
    final waitFuture = progress.waitUntilCurrent().then((_) {
      completed = true;
    });

    // Replace Cover1 with Cover2 in the same frame so Cover2 is now covering
    // before waitUntilCurrent wakes up cleanly.
    navigator.pop();
    unawaited(
      navigator.push(
        MaterialPageRoute<void>(builder: (_) => const Text('Cover2')),
      ),
    );
    await tester.pumpAndSettle();

    expect(completed, isFalse);
    expect(find.text('Cover2'), findsOneWidget);

    navigator.pop();
    await tester.pumpAndSettle();
    await waitFuture;
    expect(completed, isTrue);
    expect(find.text('Progress'), findsOneWidget);
  });

  testWidgets(
    'waitForRoutePresentation returns false if Navigator is disposed early',
    (tester) async {
      late BuildContext context;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (builderContext) {
              context = builderContext;
              return const SizedBox();
            },
          ),
        ),
      );

      final route = DialogRoute<void>(
        context: context,
        builder: (_) => const Text('Progress'),
      );
      unawaited(Navigator.of(context).push(route));
      await tester.pump();

      final presentedFuture = waitForRoutePresentation(route);
      await tester.pump();
      await tester.pumpWidget(const SizedBox.shrink());

      final presented = await presentedFuture.timeout(
        const Duration(seconds: 1),
      );
      expect(presented, isFalse);
    },
  );

  testWidgets('runWithCurrentAwareOverlay cleans up when action throws', (
    tester,
  ) async {
    ({bool aborted, bool canPresentResult, Object? error})? captured;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                final outcome = await runWithCurrentAwareOverlay<void>(
                  context: context,
                  builder: (_) => const Text('Overlay'),
                  action: () async => throw StateError('boom'),
                );
                captured = (
                  aborted: outcome.aborted,
                  canPresentResult: outcome.canPresentResult,
                  error: outcome.error,
                );
              },
              child: const Text('Run'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Run'));
    await tester.pumpAndSettle();

    expect(captured?.aborted, isFalse);
    expect(captured?.canPresentResult, isTrue);
    expect(captured?.error, isA<StateError>());
    expect(find.text('Overlay'), findsNothing);
    expect(find.text('Run'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'runWithCurrentAwareOverlay aborts for covered nested navigator',
    (tester) async {
      late BuildContext nestedContext;
      late BuildContext rootContext;

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (ctx) {
              rootContext = ctx;
              return Navigator(
                onGenerateRoute: (_) => MaterialPageRoute<void>(
                  builder: (innerCtx) {
                    nestedContext = innerCtx;
                    return const Text('Nested');
                  },
                ),
              );
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      unawaited(
        Navigator.of(
          rootContext,
          rootNavigator: true,
        ).push(MaterialPageRoute<void>(builder: (_) => const Text('Locked'))),
      );
      await tester.pumpAndSettle();

      var actionCalls = 0;
      final outcome = await runWithCurrentAwareOverlay<void>(
        context: nestedContext,
        builder: (_) => const Text('Overlay'),
        action: () async => actionCalls++,
      );

      expect(outcome.aborted, isTrue);
      expect(actionCalls, 0);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'runWithCurrentAwareOverlay aborts if covered during entrance animation',
    (tester) async {
      late BuildContext rootContext;
      ({bool aborted, bool canPresentResult})? captured;
      var actionCalls = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) {
                rootContext = ctx;
                return TextButton(
                  onPressed: () async {
                    final outcome = await runWithCurrentAwareOverlay<void>(
                      context: ctx,
                      builder: (_) => const Text('Overlay'),
                      action: () async => actionCalls++,
                    );
                    captured = (
                      aborted: outcome.aborted,
                      canPresentResult: outcome.canPresentResult,
                    );
                  },
                  child: const Text('Run'),
                );
              },
            ),
          ),
        ),
      );

      await tester.tap(find.text('Run'));
      await tester.pump(const Duration(milliseconds: 50));
      unawaited(
        Navigator.of(
          rootContext,
          rootNavigator: true,
        ).push(MaterialPageRoute<void>(builder: (_) => const Text('Locked'))),
      );
      await tester.pumpAndSettle();

      expect(actionCalls, 0);
      expect(find.text('Locked'), findsOneWidget);

      Navigator.of(rootContext, rootNavigator: true).pop();
      await tester.pumpAndSettle();

      expect(captured?.aborted, isTrue);
      expect(captured?.canPresentResult, isFalse);
      expect(find.text('Overlay'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'runWithCurrentAwareOverlay returns aborted for unmounted context',
    (tester) async {
      late BuildContext capturedContext;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (ctx) {
              capturedContext = ctx;
              return const SizedBox();
            },
          ),
        ),
      );
      await tester.pumpWidget(const SizedBox.shrink());

      var actionCalls = 0;
      final outcome = await runWithCurrentAwareOverlay<void>(
        context: capturedContext,
        builder: (_) => const Text('Overlay'),
        action: () async => actionCalls++,
      );

      expect(outcome.aborted, isTrue);
      expect(actionCalls, 0);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'runWithCurrentAwareOverlay succeeds for active nested navigator',
    (tester) async {
      late BuildContext nestedContext;

      await tester.pumpWidget(
        MaterialApp(
          home: Navigator(
            onGenerateRoute: (_) => MaterialPageRoute<void>(
              builder: (innerCtx) {
                nestedContext = innerCtx;
                return const Text('Nested');
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      var actionCalls = 0;
      final future = runWithCurrentAwareOverlay<String>(
        context: nestedContext,
        builder: (_) => const Text('Overlay'),
        action: () async {
          actionCalls++;
          return 'ok';
        },
      );
      await tester.pumpAndSettle();
      final outcome = await future;

      expect(outcome.aborted, isFalse);
      expect(outcome.canPresentResult, isTrue);
      expect(outcome.value, 'ok');
      expect(actionCalls, 1);
      expect(find.text('Overlay'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'runWithCurrentAwareOverlay handles a two-level nested navigator',
    (tester) async {
      late BuildContext rootContext;
      late BuildContext outerContext;
      late BuildContext innerContext;

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (rCtx) {
              rootContext = rCtx;
              return Navigator(
                onGenerateRoute: (_) => MaterialPageRoute<void>(
                  builder: (oCtx) {
                    outerContext = oCtx;
                    return Navigator(
                      onGenerateRoute: (_) => MaterialPageRoute<void>(
                        builder: (iCtx) {
                          innerContext = iCtx;
                          return const Text('Inner');
                        },
                      ),
                    );
                  },
                ),
              );
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      var actionCalls = 0;
      final okFuture = runWithCurrentAwareOverlay<void>(
        context: innerContext,
        builder: (_) => const Text('Overlay'),
        action: () async => actionCalls++,
      );
      await tester.pumpAndSettle();
      final okOutcome = await okFuture;
      expect(okOutcome.aborted, isFalse);
      expect(okOutcome.canPresentResult, isTrue);
      expect(actionCalls, 1);

      // Outer nested navigator pushes a covering route.
      unawaited(
        Navigator.of(outerContext).push(
          MaterialPageRoute<void>(builder: (_) => const Text('OuterCover')),
        ),
      );
      await tester.pumpAndSettle();
      final outerCoveredOutcome = await runWithCurrentAwareOverlay<void>(
        context: innerContext,
        builder: (_) => const Text('Overlay'),
        action: () async => actionCalls++,
      );
      expect(outerCoveredOutcome.aborted, isTrue);
      expect(actionCalls, 1);

      Navigator.of(outerContext).pop();
      await tester.pumpAndSettle();

      // Root navigator pushes a lock route.
      unawaited(
        Navigator.of(
          rootContext,
          rootNavigator: true,
        ).push(MaterialPageRoute<void>(builder: (_) => const Text('Locked'))),
      );
      await tester.pumpAndSettle();
      final rootCoveredOutcome = await runWithCurrentAwareOverlay<void>(
        context: innerContext,
        builder: (_) => const Text('Overlay'),
        action: () async => actionCalls++,
      );
      expect(rootCoveredOutcome.aborted, isTrue);
      expect(actionCalls, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'runWithCurrentAwareOverlay does not cause extra nested page rebuilds',
    (tester) async {
      late BuildContext rootContext;
      late BuildContext nestedContext;
      var navBuilds = 0;
      var pageBuilds = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (rCtx) {
              rootContext = rCtx;
              return _CountingNavigator(
                onBuild: () => navBuilds++,
                onGenerateRoute: (_) => MaterialPageRoute<void>(
                  builder: (innerCtx) {
                    nestedContext = innerCtx;
                    return Builder(
                      builder: (_) {
                        pageBuilds++;
                        return const Text('NestedPage');
                      },
                    );
                  },
                ),
              );
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(navBuilds, 1);
      expect(pageBuilds, 1);

      unawaited(
        showDialog<void>(
          context: rootContext,
          builder: (_) => const Text('DialogBefore'),
        ),
      );
      await tester.pumpAndSettle();
      Navigator.of(rootContext, rootNavigator: true).pop();
      await tester.pumpAndSettle();
      expect(navBuilds, 1);
      expect(pageBuilds, 1);

      final outcomeFuture = runWithCurrentAwareOverlay<void>(
        context: nestedContext,
        builder: (_) => const Text('Overlay'),
        action: () async {},
      );
      await tester.pumpAndSettle();
      final outcome = await outcomeFuture;
      expect(outcome.aborted, isFalse);
      expect(navBuilds, 1);
      expect(pageBuilds, 1);

      unawaited(
        showDialog<void>(
          context: rootContext,
          builder: (_) => const Text('DialogAfter'),
        ),
      );
      await tester.pumpAndSettle();
      Navigator.of(rootContext, rootNavigator: true).pop();
      await tester.pumpAndSettle();
      expect(navBuilds, 1);
      expect(pageBuilds, 1);

      unawaited(
        showDialog<void>(
          context: nestedContext,
          useRootNavigator: false,
          builder: (_) => const Text('InnerDialogAfter'),
        ),
      );
      await tester.pumpAndSettle();
      Navigator.of(nestedContext).pop();
      await tester.pumpAndSettle();
      expect(pageBuilds, 1);
      expect(tester.takeException(), isNull);
    },
  );
}

class _CountingNavigator extends Navigator {
  const _CountingNavigator({required this.onBuild, super.onGenerateRoute});

  final VoidCallback onBuild;

  @override
  NavigatorState createState() => _CountingNavigatorState();
}

class _CountingNavigatorState extends NavigatorState {
  @override
  Widget build(BuildContext context) {
    (widget as _CountingNavigator).onBuild();
    return super.build(context);
  }
}
