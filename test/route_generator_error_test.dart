import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/pages/exchange_view/trade_details_view.dart';
import 'package:stackwallet/route_generator.dart';

void main() {
  const baseMessage =
      'Error handling route, this is not supposed to happen. '
      'Try restarting the app.';

  group('RouteGenerator.routeErrorText', () {
    test('omits message details when includeMessage is false', () {
      const sensitiveMessage = '/tradeDetails invalid args: secret-wallet-id';

      final text = RouteGenerator.routeErrorText(
        sensitiveMessage,
        includeMessage: false,
      );

      expect(text, baseMessage);
      expect(text, isNot(contains('secret-wallet-id')));
    });

    test('appends non-empty message details when includeMessage is true', () {
      const detailMessage = '/tradeDetails invalid args: bad-arg';

      final text = RouteGenerator.routeErrorText(
        detailMessage,
        includeMessage: true,
      );

      expect(text, '$baseMessage\n$detailMessage');
    });

    test('omits trailing newline when message is empty', () {
      expect(
        RouteGenerator.routeErrorText('', includeMessage: true),
        baseMessage,
      );
      expect(
        RouteGenerator.routeErrorText('', includeMessage: false),
        baseMessage,
      );
    });

    test('uses kDebugMode by default', () {
      const detailMessage = '/tradeDetails invalid args: bad-arg';

      expect(kDebugMode, isTrue);
      expect(
        RouteGenerator.routeErrorText(detailMessage),
        '$baseMessage\n$detailMessage',
      );
    });
  });

  group('RouteGenerator.generateRoute error screen', () {
    testWidgets('shows invalid args details on known route in debug mode', (
      tester,
    ) async {
      final navigator = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navigator,
          onGenerateRoute: RouteGenerator.generateRoute,
          home: const SizedBox(),
        ),
      );

      const invalidArgs = 'secret-wallet-id';
      unawaited(
        navigator.currentState!.pushNamed(
          TradeDetailsView.routeName,
          arguments: invalidArgs,
        ),
      );
      await tester.pumpAndSettle();

      const expected =
          '$baseMessage\n'
          '${TradeDetailsView.routeName} invalid args: $invalidArgs';
      expect(kDebugMode, isTrue);
      expect(find.text('Navigation error'), findsOneWidget);
      expect(find.text(expected), findsOneWidget);
      expect(find.textContaining(invalidArgs), findsOneWidget);
    });

    testWidgets('shows only base message for unknown route', (tester) async {
      final navigator = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navigator,
          onGenerateRoute: RouteGenerator.generateRoute,
          home: const SizedBox(),
        ),
      );

      unawaited(
        navigator.currentState!.pushNamed(
          '/unknown/private-wallet-id',
          arguments: 'private-wallet-id',
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Navigation error'), findsOneWidget);
      expect(find.text(baseMessage), findsOneWidget);
      expect(find.textContaining('private-wallet-id'), findsNothing);
    });
  });
}
