import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

/// A dialog route that can wait until a newer route, such as the app lock
/// screen, has been dismissed. Results must not be pushed above a lock route.
class CurrentAwareDialogRoute<T> extends DialogRoute<T> {
  CurrentAwareDialogRoute({
    required super.context,
    required super.builder,
    super.barrierDismissible,
    super.useSafeArea,
    super.themes,
  });

  final List<Completer<void>> _currentWaiters = [];

  void _completeCurrentWaiters() {
    for (final waiter in _currentWaiters.toList()) {
      if (!waiter.isCompleted) waiter.complete();
    }
  }

  Future<void> waitUntilCurrent() async {
    while (isActive && !isCurrent) {
      final waiter = Completer<void>();
      _currentWaiters.add(waiter);
      try {
        await Future.any([waiter.future, popped]);
      } finally {
        _currentWaiters.remove(waiter);
      }
    }
  }

  @override
  void didChangeNext(Route<dynamic>? nextRoute) {
    super.didChangeNext(nextRoute);
    if (nextRoute == null) {
      _completeCurrentWaiters();
    }
  }

  @override
  void didPopNext(Route<dynamic> nextRoute) {
    super.didPopNext(nextRoute);
    _completeCurrentWaiters();
  }

  @override
  void dispose() {
    _completeCurrentWaiters();
    _currentWaiters.clear();
    super.dispose();
  }
}

/// Dismisses [route] only after routes above it (notably the app lock) leave.
///
/// Returns false when the route was removed while waiting, so callers do not
/// present a result dialog above whatever replaced it.
Future<bool> dismissCurrentAwareDialogRoute({
  required NavigatorState navigator,
  required CurrentAwareDialogRoute<void> route,
}) async {
  await route.waitUntilCurrent();
  if (!navigator.mounted || !route.isActive || !route.isCurrent) return false;
  navigator.pop();
  return true;
}

/// Shows a dialog that the user cannot close, over work whose result is shown
/// next. What this returns closes it, as [dismissCurrentAwareDialogRoute] does.
Future<bool> Function() showCurrentAwareDialog({
  required BuildContext context,
  required WidgetBuilder builder,
}) {
  final navigator = Navigator.of(context, rootNavigator: true);
  final route = CurrentAwareDialogRoute<void>(
    context: context,
    barrierDismissible: false,
    useSafeArea: false,
    themes: InheritedTheme.capture(from: context, to: navigator.context),
    builder: builder,
  );
  unawaited(navigator.push(route));
  return () =>
      dismissCurrentAwareDialogRoute(navigator: navigator, route: route);
}

/// Completes with true after [route] has finished appearing, or false if the
/// route was popped/disposed before finishing its entrance transition.
///
/// Some native wallet calls do synchronous work before returning their
/// Future. Waiting for the first frame is not enough for a transition route:
/// its contents can be built while the route opacity is still zero.
Future<bool> waitForRoutePresentation(TransitionRoute<void> route) async {
  if (!route.isActive) return false;

  await WidgetsBinding.instance.endOfFrame;
  if (!route.isActive) return false;

  final animation = route.animation;
  if (animation == null) {
    return route.isActive;
  }

  if (animation.status == AnimationStatus.completed) {
    await WidgetsBinding.instance.endOfFrame;
    return route.isActive;
  }

  final completer = Completer<void>();
  void listener(AnimationStatus status) {
    if ((status == AnimationStatus.completed ||
            status == AnimationStatus.dismissed) &&
        !completer.isCompleted) {
      completer.complete();
    }
  }

  animation.addStatusListener(listener);
  try {
    final appeared = await Future.any([
      completer.future.then((_) => true),
      route.popped.then((_) => false),
      route.completed.then((_) => false),
    ]);
    if (appeared &&
        route.isActive &&
        animation.status == AnimationStatus.completed) {
      // Animation completion precedes the paint of its final frame.
      await WidgetsBinding.instance.endOfFrame;
    }
  } finally {
    animation.removeStatusListener(listener);
  }
  return route.isActive && animation.status == AnimationStatus.completed;
}

bool isHostRouteCurrent(BuildContext context, NavigatorState root) {
  if (!context.mounted) return false;
  if (modalRouteOfUnwatched(context)?.isCurrent == false) return false;
  var nav = Navigator.maybeOf(context);
  while (nav != null && nav != root) {
    final hostRoute = modalRouteOfUnwatched(nav.context);
    if (hostRoute != null && !hostRoute.isCurrent) return false;
    nav = nav.context.findAncestorStateOfType<NavigatorState>();
  }
  return true;
}

/// Reads the enclosing [ModalRoute] without subscribing [context] to route
/// status changes.
ModalRoute<dynamic>? modalRouteOfUnwatched(BuildContext context) {
  if (!context.mounted) return null;
  return ModalRoute.of(_UnwatchedBuildContext(context));
}

class _UnwatchedBuildContext implements BuildContext {
  const _UnwatchedBuildContext(this._inner);

  final BuildContext _inner;

  @override
  Widget get widget => _inner.widget;

  @override
  BuildOwner? get owner => _inner.owner;

  @override
  bool get mounted => _inner.mounted;

  @override
  bool get debugDoingBuild => _inner.debugDoingBuild;

  @override
  RenderObject? findRenderObject() => _inner.findRenderObject();

  @override
  Size? get size => _inner.size;

  @override
  InheritedWidget dependOnInheritedElement(
    InheritedElement ancestor, {
    Object? aspect,
  }) => ancestor.widget as InheritedWidget;

  @override
  T? dependOnInheritedWidgetOfExactType<T extends InheritedWidget>({
    Object? aspect,
  }) => _inner.getInheritedWidgetOfExactType<T>();

  @override
  T? getInheritedWidgetOfExactType<T extends InheritedWidget>() =>
      _inner.getInheritedWidgetOfExactType<T>();

  @override
  InheritedElement?
  getElementForInheritedWidgetOfExactType<T extends InheritedWidget>() =>
      _inner.getElementForInheritedWidgetOfExactType<T>();

  @override
  T? findAncestorWidgetOfExactType<T extends Widget>() =>
      _inner.findAncestorWidgetOfExactType<T>();

  @override
  T? findAncestorStateOfType<T extends State>() =>
      _inner.findAncestorStateOfType<T>();

  @override
  T? findRootAncestorStateOfType<T extends State>() =>
      _inner.findRootAncestorStateOfType<T>();

  @override
  T? findAncestorRenderObjectOfType<T extends RenderObject>() =>
      _inner.findAncestorRenderObjectOfType<T>();

  @override
  void visitAncestorElements(ConditionalElementVisitor visitor) =>
      _inner.visitAncestorElements(visitor);

  @override
  void visitChildElements(ElementVisitor visitor) =>
      _inner.visitChildElements(visitor);

  @override
  void dispatchNotification(Notification notification) =>
      _inner.dispatchNotification(notification);

  @override
  DiagnosticsNode describeElement(
    String name, {
    DiagnosticsTreeStyle style = DiagnosticsTreeStyle.errorProperty,
  }) => _inner.describeElement(name, style: style);

  @override
  DiagnosticsNode describeWidget(
    String name, {
    DiagnosticsTreeStyle style = DiagnosticsTreeStyle.errorProperty,
  }) => _inner.describeWidget(name, style: style);

  @override
  List<DiagnosticsNode> describeMissingAncestor({
    required Type expectedAncestorType,
  }) => _inner.describeMissingAncestor(
    expectedAncestorType: expectedAncestorType,
  );

  @override
  DiagnosticsNode describeOwnershipChain(String name) =>
      _inner.describeOwnershipChain(name);
}

/// Pushes a non-dismissible [CurrentAwareDialogRoute], waits for it to finish
/// appearing, runs [action], and guarantees cleanup even if [action] throws.
Future<
  ({
    T? value,
    Object? error,
    StackTrace? stackTrace,
    bool canPresentResult,
    bool aborted,
  })
>
runWithCurrentAwareOverlay<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  required Future<T> Function() action,
  bool useSafeArea = true,
}) async {
  if (!context.mounted) {
    return (
      value: null,
      error: null,
      stackTrace: null,
      canPresentResult: false,
      aborted: true,
    );
  }

  final root = Navigator.of(context, rootNavigator: true);
  if (!isHostRouteCurrent(context, root)) {
    return (
      value: null,
      error: null,
      stackTrace: null,
      canPresentResult: false,
      aborted: true,
    );
  }

  final overlay = CurrentAwareDialogRoute<void>(
    context: context,
    barrierDismissible: false,
    useSafeArea: useSafeArea,
    themes: InheritedTheme.capture(from: context, to: root.context),
    builder: builder,
  );
  unawaited(root.push(overlay));

  final presented = await waitForRoutePresentation(overlay);
  if (!presented || !overlay.isCurrent) {
    if (root.mounted && overlay.isActive) {
      await dismissCurrentAwareDialogRoute(navigator: root, route: overlay);
    }
    return (
      value: null,
      error: null,
      stackTrace: null,
      canPresentResult: false,
      aborted: true,
    );
  }

  T? value;
  Object? error;
  StackTrace? stackTrace;
  var canPresentResult = false;
  try {
    value = await action();
  } catch (e, s) {
    error = e;
    stackTrace = s;
  } finally {
    if (root.mounted && overlay.isActive) {
      canPresentResult = await dismissCurrentAwareDialogRoute(
        navigator: root,
        route: overlay,
      );
    }
  }

  return (
    value: value,
    error: error,
    stackTrace: stackTrace,
    canPresentResult: canPresentResult,
    aborted: false,
  );
}
