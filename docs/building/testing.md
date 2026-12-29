# Testing the build setup

For build steps, see the [overview](../building.md).

## Configuration tests

After configuring an app and running `flutter pub get`, check template and mode
selection without compiling native libraries:

```sh
dart scripts/tests/native_build_config_test.dart
dart scripts/tests/build_input_test.dart
```

These tests exercise all three apps, both modes, persistent WSL settings, Linux
builds, and Windows output locations, using stubbed native tools. Separate
tests cover prerequisite failures, Xcode setup, Windows tool discovery, and the
secp256k1 build helper. A small Windows CI job runs the PowerShell prebuild
regression tests. Actual native Windows-to-WSL builds are tested in dnix's CI;
these app tests don't run WSL.

## Linux release packaging tests

These standalone regression tests cover the
[release bundle helper](linux.md#prepare-a-release-bundle) and AppImage
assembly, including metadata, checksum failures and gzip compression. Install
their native tools first:

```sh
sudo apt-get install appstream binutils build-essential desktop-file-utils \
  patchelf python3 squashfs-tools
```

Then run:

```sh
python3 -m unittest discover -s scripts/linux/tests -p 'test_*.py' -v
```

## Grin integration tests

The unit tests in `test/wallets/grin` use fakes and need no native code.
Those that build a Grin wallet add Grin to the coin list through
`AppConfig.coinsOverride`, so they run in every app config.

`integration_test/grin/grin_test_chain_test.dart` drives `GrinWallet` against
the real `grin-ffi` library on its in-process test chain. It covers mining,
Slatepack S1/S2/S3, invoices, cancellation, reposting, payment proofs,
mnemonic restore with a scan, and wallet deletion. It needs an app config that
builds `grin-ffi`, and adds Grin to the coin list as the unit tests do. Run it
through the wrapper:

```sh
bash scripts/grin_e2e_test.sh          # host desktop
bash scripts/grin_e2e_test.sh linux    # explicit device
```

The wrapper temporarily enables `grin_native`'s `test_utils` build, restores
the generated pubspec files when it exits, and removes the test-enabled Grin
library from the application build directory. If the process is killed before
cleanup, configure the app again and delete its build output before producing
a distributable build.

After a normal release build, verify that it contains only the 37 production
exports and no `grin_test_` exports:

```sh
bash scripts/grin_symbol_gate.sh build/linux/x64/release/bundle
```

## Zcash integration tests

The unit tests in `test/wallets/zcash_*_test.dart` use fakes in place of a node.

`integration_test/zcash/zcash_regtest_test.dart` drives `ZcashWallet`, with
the app's own `zcash-ffi` library, against a private regtest chain. It starts
a `zebrad` and a `lightwalletd` on free local ports, in a temporary directory,
and stops them when it ends. It covers a new wallet, receiving, a send with a
memo from broadcast to confirmation, spending received funds, a restore from
the recovery phrase and birthday, a payment to a Sapling address, and moving
Sapling and transparent funds to Ironwood. A second test starts a chain of
its own, where NU6.3 activates after thirteen coinbases mature, funds
thirteen Orchard notes below it, and migrates them to Ironwood as ZIP 318
plans it: a preparation inside Orchard merges the notes, a second splits the
note the first made, and a transfer from a note of exactly its amount and
fee follows at its block. Each is built at a sync and
sent by a broadcast of its own after it. The test spends what moved, checks
the transfer in a wallet restored from the phrase, and stops the rest of the
migration. It takes several hundred blocks. Run it through the wrapper, on a
Linux host with an app configured with `ZCASH` enabled:

```sh
bash scripts/zcash_e2e_test.sh          # host desktop
bash scripts/zcash_e2e_test.sh linux    # explicit device
```

The suite does not run on macOS: the debug app runs in the app sandbox
(`com.apple.security.app-sandbox` in `macos/Runner/DebugProfile.entitlements`),
which does not let it start `zebrad` ("Operation not permitted"). Turning the
sandbox off for the run may work around that, but it is untested.

The wrapper takes the two executables from `ZEBRAD_BIN` and
`LIGHTWALLETD_BIN`, or from `PATH`. The suite is tested with zebrad 7.0.0 and
lightwalletd 0.6.1. The Linux app links the JsonCPP and libsecret that
`build_app.sh` builds, so a checkout configured another way needs
`scripts/linux/build_secure_storage_deps.sh` run once. A Linux host without a
display needs `xvfb-run -a` in front of the command.

The Sapling payment needs the Sapling proving parameters. The wallets download
them (about 52 MB) as the app does, unless `SAPLING_PARAMS_DIR` names a
directory that holds `sapling-spend.params` and `sapling-output.params`.

## Xelis integration tests

Run these on a configured desktop target (`windows`, `linux`, or `macos`) with
the app's native plugin dependencies:

```sh
flutter test integration_test/xelis/xelis_adapter_test.dart -d windows
flutter test integration_test/xelis/xelis_restore_test.dart -d windows
flutter test integration_test/xelis/xelis_swb_test.dart -d windows
```

The transfer test starts a temporary devnet node using a host `xelis_daemon`
1.25 executable:

```sh
flutter test integration_test/xelis/xelis_local_transfer_test.dart -d windows \
  --dart-define=XELIS_LOCAL_DAEMON=/absolute/path/to/xelis_daemon
```

Missing `XELIS_LOCAL_DAEMON` or an invalid path fails the test.

## Checking Tor routing

To test Tor usage, run Stack Wallet from Android Studio. Click the Flutter
DevTools icon in the Run tab, next to the Hot Reload and Hot Restart buttons,
and open the Network tab. Connections through Tor show as
`GET InternetAddress('127.0.0.1', IPv4) 101 ws`. Connections outside Tor show
the destination address directly. Some Tor requests may also show the
destination address directly, so check their headers, for example
`{localPort: 59940, remoteAddress: 127.0.0.1, remotePort: 6725}`; `localPort`
should match your Tor port.
