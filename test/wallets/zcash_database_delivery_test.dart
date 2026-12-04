import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_account_session.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_database_delivery.dart';

void main() {
  test('a retry takes the original bytes from WalletDb', () async {
    final actions = <String>[];
    await submitZcashDelivery(
      checkNetwork: () => null,
      invoke: (request) async {
        actions.add(request['action']! as String);
        if (request['action'] == 'begin') {
          expect(request['migration'], isFalse);
          expect(request['retry'], isTrue);
          expect(request.containsKey('hex'), isFalse);
          expect(request.containsKey('token'), isFalse);
          return {'hex': 'cafe', 'initial': false, 'attempt': 'retry'};
        }
        expect(request['attempt'], 'retry');
        return {};
      },
      txid: 'tx',
      retry: true,
      check: () {},
      submit: (bytes) async {
        expect(bytes, 'cafe');
        return const ZcashSubmissionAcknowledgement(
          errorCode: 0,
          errorMessage: '',
        );
      },
    );
    expect(actions, ['begin', 'accepted']);
  });

  test(
    'a route change during the commit cancels the live first attempt',
    () async {
      var current = true;
      var calls = 0;
      final actions = <String>[];
      await expectLater(
        submitZcashDelivery(
          checkNetwork: () => null,
          invoke: (request) async {
            actions.add(request['action']! as String);
            if (request['action'] == 'begin') {
              current = false;
              return {'hex': '01', 'initial': true, 'attempt': 'nonce'};
            }
            expect(request['attempt'], 'nonce');
            return {};
          },
          txid: 'id',
          raw: '01',
          check: () {
            if (!current) {
              throw const ZcashNotSubmittedException('route changed');
            }
          },
          submit: (bytes) async {
            calls++;
            throw StateError('unexpected submission');
          },
        ),
        throwsA(isA<ZcashNotSubmittedException>()),
      );
      expect(calls, 0);
      expect(actions, ['begin', 'refused']);
    },
  );
}
