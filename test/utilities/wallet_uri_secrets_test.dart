import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/utilities/address_utils.dart';

void main() {
  const seed =
      "abandon ability able about above absent absorb abstract absurd abuse "
      "access accident account accuse achieve acid acoustic acquire across act "
      "action actor actress actual";
  const viewKey =
      "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
  const spendKey =
      "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210";
  const address =
      "4AeRgkWZsMJhAWKMeCZ3h4ZSPnAcW5VBtRFyLd6gBEf6GgJU2FHXDA6i1DnQTd6h8R3VU5"
      "AkbGcWSNhtSwNNPgaD48gp4nn";

  String logsWhileParsing(String uri) {
    final lines = <String>[];
    runZoned(
      () {
        try {
          WalletUriData.fromUriString(uri);
        } catch (e) {
          // The parse is expected to fail; whatever it logs or throws must not
          // carry the pasted text.
          lines.add(e.toString());
        }
      },
      zoneSpecification: ZoneSpecification(
        print: (_, _, _, line) => lines.add(line),
      ),
    );
    return lines.join("\n");
  }

  group("a malformed wallet URI must not reach the log or the error", () {
    // Each of these makes Uri.parse itself throw a FormatException whose
    // source is the caller's text.
    final malformed = <String, String>{
      "label pasted in front": "Wallet URI: monero_wallet:?seed=$seed",
      "invalid port": "monero_wallet://$address:1x?seed=$seed",
      "unterminated bracket": "monero_wallet://[$address?seed=$seed",
      "leading space": " monero_wallet:?seed=$seed",
    };

    malformed.forEach((name, uri) {
      test(name, () {
        final log = logsWhileParsing(uri);
        expect(log, contains("FormatException"));
        expect(log, isNot(contains("abandon")));
        expect(log, isNot(contains("ability")));
        expect(log, isNot(contains(uri)));
      });
    });

    test("private keys", () {
      final log = logsWhileParsing(
        "monero_wallet://$address:1x?view_key=$viewKey&spend_key=$spendKey",
      );
      expect(log, contains("FormatException"));
      expect(log, isNot(contains(viewKey)));
      expect(log, isNot(contains(spendKey)));
    });
  });

  group("WalletUriData diagnostics", () {
    test("does not print a seed", () {
      final data = WalletUriData.fromUriString("monero_wallet:?seed=$seed");
      expect(data.seed, seed);
      expect(data.toString(), isNot(contains("abandon")));
    });

    test("does not print private keys", () {
      final data = WalletUriData.fromUriString(
        "monero_wallet:$address?view_key=$viewKey&spend_key=$spendKey",
      );
      expect(data.viewKey, viewKey);
      expect(data.spendKey, spendKey);
      expect(data.toString(), isNot(contains(viewKey)));
      expect(data.toString(), isNot(contains(spendKey)));
    });
  });

  test(
    'wallet URI secrets stay redacted and malformed restores are rejected',
    () {
      final data = WalletUriData.fromUriString(
        'monero_wallet:?seed=alpha%20beta&height=123',
      );
      expect(data.seed, 'alpha beta');
      expect(data.height, 123);
      expect(data.toString(), isNot(contains('alpha beta')));
      for (final uri in [
        'monero:?seed=alpha',
        'monero_wallet:?seed=',
        'monero_wallet:?seed=alpha&height=-1',
        'monero_wallet:?seed=alpha&txid=123',
        'monero_wallet:?view_key=abcd',
      ]) {
        expect(
          () => WalletUriData.fromUriString(uri),
          throwsA(anyOf(isA<FormatException>(), isA<UnsupportedError>())),
        );
      }
    },
  );

  test('payment URI still parses percent-encoded recipient separators', () {
    final data = AddressUtils.parsePaymentUri(
      'monero:abc;def?tx_amount=1;2&recipient_name=Alice%3BBob;Carol',
      allowMultipleRecipients: true,
    );
    expect(data!.recipients.length, 2);
    expect(data.recipients.first.label, 'Alice;Bob');
  });
}
