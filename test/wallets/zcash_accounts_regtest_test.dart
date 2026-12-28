// Run the account scenario on the Flutter native test host. It uses the
// configured wallet library and starts private loopback nodes on free ports.
// Supply TEST_ZCASH_ACCOUNTS=true, ZEBRAD_BIN and LIGHTWALLETD_BIN with
// --dart-define. No external Zcash network or personal wallet is accessed.
import 'package:flutter_test/flutter_test.dart';

import '../../integration_test/zcash/zcash_regtest_test.dart' as fixture;

void main() {
  if (const bool.fromEnvironment('TEST_ZCASH_ACCOUNTS')) {
    fixture.main(accountsOnly: true);
  } else {
    test(
      'Zcash account regtest',
      () {},
      skip: 'Requires private regtest binaries',
    );
  }
}
