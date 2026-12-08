import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:grpc/grpc.dart' show GrpcError;
import 'package:stackwallet/models/node_model.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_account_session.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_send.dart';
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

void main() {
  String amount(int zatoshis) => '${zatoshis / 100000000} ZEC';

  test('a fixed payment shows the fee shortfall only to the user', () {
    final error = ZcashFeeShortException(10000);
    expect(zcashErrorText(error, amount), contains('0.0001 ZEC'));
    expect(error.toString(), isNot(contains('10000')));
  });

  test('a send that the funds do not cover says so, and when funds that '
      'were just received can be spent', () {
    final text = zcashErrorText(
      zcash.IronwoodSelectionException(
        zcash.IronwoodSelectionRefusal.insufficientFunds,
        'the spendable Ironwood notes total 199990000 zatoshis, which does '
        'not cover 500000000 plus its fee',
      ),
      amount,
    );

    expect(text, contains('do not cover the amount and its fee'));
    expect(text, contains('4 confirmations'));
    expect(text, isNot(contains('Exception')));
    expect(text, isNot(contains('zatoshis')));
  });

  test('a send that the funds do not cover, while no funds wait for '
      'confirmations, is not told to wait for them', () {
    expect(
      zcashErrorText(
        ZcashFundsShortException(
          'this wallet has no Ironwood notes that are free to spend',
        ),
        amount,
      ),
      'The funds this wallet can spend now do not cover the amount and its '
      'fee.',
    );
  });

  test('a memo for a transparent address says what to do about it', () {
    final text = zcashErrorText(
      const zcash.ProposalRoutingException(
        zcash.ProposalRoutingRefusal.transparentMemo,
        'a memo cannot be delivered to a transparent output',
      ),
      amount,
    );

    expect(text, startsWith('A transparent address cannot take a memo.'));
  });

  test('a send of everything in too many notes shows the amount it can '
      'send as the wallet shows amounts', () {
    const refusal = ZcashTooManyNotesException(
      notes: 60,
      maximum: 50,
      sendableZatoshis: 150000000,
    );

    expect(zcashErrorText(refusal, amount), refusal.describe('1.5 ZEC'));
  });

  test('funds in other pools that would cover a send are named, with where '
      'to move them', () {
    const refusal = ZcashFundsOutsideIronwoodException(250000000);

    expect(
      zcashErrorText(refusal, amount),
      'This wallet holds 2.5 ZEC in other pools, which a send cannot spend. '
      "Move those funds to Ironwood first, from Migrate in the wallet's "
      'menu.',
    );
  });

  test('what the log is given of a refused send names no amount', () {
    // The send views write the error they catch to the log. The user is
    // told the amounts by zcashErrorText.
    const tooManyNotes = ZcashTooManyNotesException(
      notes: 60,
      maximum: 50,
      sendableZatoshis: 150000000,
    );
    expect(tooManyNotes.toString(), isNot(contains('150000000')));
    expect(zcashErrorText(tooManyNotes, amount), contains('1.5 ZEC'));

    const outside = ZcashFundsOutsideIronwoodException(250000000);
    expect(outside.toString(), isNot(contains('250000000')));
    expect(zcashErrorText(outside, amount), contains('2.5 ZEC'));
  });

  test('another error of the backend is shown without the name of its '
      'class, with its zatoshis as amounts', () {
    expect(
      zcashErrorText(
        zcash.IronwoodSelectionException(
          zcash.IronwoodSelectionRefusal.tooManyNotes,
          'covering 250000000 zatoshis would take more than 50 notes',
        ),
        amount,
      ),
      'Covering 2.5 ZEC would take more than 50 notes',
    );
    expect(
      zcashErrorText(Exception('the node is unreachable'), amount),
      'The node is unreachable',
    );
  });

  test('a number that is no amount of zatoshis is left as it is written', () {
    expect(
      zcashErrorText(
        Exception('the node counts 99999999999999999999999 zatoshis'),
        amount,
      ),
      'The node counts 99999999999999999999999 zatoshis',
    );
    expect(
      zcashErrorText(Exception('a rate of 1.5 zatoshis'), amount),
      'A rate of 1.5 zatoshis',
    );
  });

  test('what Dart writes for a state or an argument error is left out, and '
      'an error that names no class is shown as it is', () {
    expect(
      zcashErrorText(StateError('no wallet state'), amount),
      'No wallet state',
    );
    expect(
      zcashErrorText(ArgumentError('the amount is negative'), amount),
      'The amount is negative',
    );
    expect(
      zcashErrorText(
        ArgumentError.value(-1, 'amount', 'must not be negative'),
        amount,
      ),
      'Must not be negative: -1',
    );
    expect(zcashErrorText('Exception: ', amount), 'Exception: ');
    expect(zcashErrorText('Bad state: ', amount), 'Bad state: ');
  });

  test('a node that cannot be reached says so, whatever the error', () {
    final unreachable = [
      const ZcashReadinessTimeoutException(
        phase: 'getLightdInfo',
        timeout: Duration(seconds: 5),
      ),
      TimeoutException('No stream event', const Duration(seconds: 30)),
      const SocketException('Connection refused'),
      const GrpcError.unavailable('Error connecting'),
      const zcash.LightwalletdClientException(
        'gRPC stream failed',
        method: 'GetBlockRange',
      ),
      const zcash.Socks5Exception('the proxy refused the connection'),
    ];

    for (final error in unreachable) {
      expect(
        zcashErrorText(error, amount),
        startsWith('The wallet could not reach its node'),
        reason: '$error',
      );
    }
  });

  test('Tor that is not connected, while its killswitch is on, says so', () {
    expect(
      zcashErrorText(const ZcashTorNotConnectedException(), amount),
      startsWith('Tor is not connected, and the Tor killswitch is on.'),
    );
  });

  test('a node that refuses a transaction says why, without the name of the '
      'error or its code', () {
    expect(
      zcashErrorText(
        const ZcashBroadcastRejectedException(
          errorCode: -26,
          message: 'bad-txns-spend-description-invalid',
        ),
        amount,
      ),
      'The node refused the transaction: bad-txns-spend-description-invalid',
    );
    expect(
      zcashErrorText(
        const ZcashBroadcastRejectedException(errorCode: -26, message: ''),
        amount,
      ),
      'The node refused the transaction.',
    );
  });

  test('a node of another network, or settings that name no node, say '
      'so in words', () {
    expect(
      zcashErrorText(
        const ZcashNetworkMismatchException(expected: 'main', actual: 'test'),
        amount,
      ),
      startsWith('The node is on another Zcash network than this wallet.'),
    );

    Object? error;
    try {
      ZcashEndpoint.fromNode(
        NodeModel(
          host: 'https://lightwalletd.example',
          port: 443,
          name: 'fixture',
          id: 'fixture-node',
          useSSL: false,
          enabled: true,
          coinName: 'zcash',
          isFailover: false,
          isDown: false,
          torEnabled: false,
          clearnetEnabled: true,
          isPrimary: true,
        ),
        zcash.ZcashNetwork.mainnet,
      );
    } catch (e) {
      error = e;
    }
    expect(
      zcashErrorText(error!, amount),
      startsWith('The node address and Use SSL disagree'),
    );
  });
}
