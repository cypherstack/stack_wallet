# Verifying Monero accounts

Configure Stack Wallet using the same published Flutter SDK, generated interfaces, native assets and test configuration as CI. The native host must be able to load the packaged Monero library. On Linux add the directory containing `monero_libwallet2_api_c.so` and the directory containing `libsecp256k1.so` to `LD_LIBRARY_PATH`. Run `bash scripts/tests/monero_accounts.sh` for deterministic offline checks. The normal [wallet creation runner](wallet_creation_integration_tests.md) also checks account selection and receiving after reopening a disposable Monero wallet.

Frozen outputs stay in the local wallet cache and coin control database. Seeds and encrypted backups do not preserve these flags. After restoring, check each account in coin control and freeze the desired outputs again before sending. If a rescan loses a native flag while coin control still marks that output as frozen, spending in that account stops until you explicitly unfreeze it.

## Disposable stagenet fixture

Use a fresh wallet and valueless coins only. Run a synchronized stagenet daemon behind loopback port 39881. Use a separate authenticated wallet RPC on loopback as the reference. Never send it a real seed. Keep the fixture on private storage outside the checkout with owner-only permissions. Do not share native logs or command traces. The launcher limits its output to aggregate test results and atomic amounts.

1. Use wallet RPC to create accounts 1 and 2 and issue addresses up to minor 3 in each of accounts 0, 1 and 2. Record a height just before funding. Fund only account 1 at minors 2 and 3, for example two incoming transfers of 0.1 sXMR each.
2. Set `STACK_STAGE_FIXTURE` to the path of a JSON object with the following fields. Refresh the reference and regenerate the balances before each invocation. Wait for confirmed transactions and actual unlocks before spending.

| Field | Value |
| --- | --- |
| height | Integer restore height |
| mnemonic, viewKey | Disposable recovery words and private view key strings |
| addresses | Nested array of address strings from get_address ordered by major and then minor, starting at zero |
| balances, available | Three decimal strings in atomic units from get_accounts for balance and unlocked_balance |
| returnAddress | Verified stagenet return destination for disposable surplus |
| external | Address of another disposable stagenet wallet for the mixed payment |

3. Run `bash scripts/tests/monero_accounts.sh check` and repeat with `view`, `rescan` and `backup`. Check reads the account ledger, rotates addresses and reopens the native file. View checks incoming history and refuses spending. A view key alone cannot reconstruct all outgoing activity. Backup imports into a new wallet ID, checks an unused hidden account, compares the issued address and reconciles every history row at a common height. Run it with the broadcast variable unset. For Polyseed use a separate disposable 16-word wallet and a fixture generated from that wallet.
4. Only for deliberate broadcasts, supply `STACK_STAGE_BROADCAST=disposable-stagenet` for **one command at a time**. The action `transfer` spends one selected output of account 1 to pay 0.03 sXMR into account 2. The action `mixed` pays 0.005 and 0.006 to two account 2 subaddresses and 0.01 to the external wallet. Confirm each action independently at the recipient. Refresh the fixture and rerun `check` after each confirmation. A timeout may occur after submission. Check the reference and pool before deciding whether to retry.
5. After all outputs unlock, `return2` and `return1` each sweep one named account to the return destination. Return external wallet surplus separately. Confirm the resulting zero balances, stop only temporary services and retire the disposable data securely.

## App recovery check

Use the [creation test setup](wallet_creation_integration_tests.md) with a fresh desktop directory in the app sandbox or an empty, dedicated mobile test installation. Keep the fixture outside the test directory and readable only by the test user. The app test needs only `mnemonic`, `height` and `balances`. Use a synced local stagenet node and wait for all payments to confirm. A wallet restored while a payment is in the pool may see its incoming credits before wallet2 reconstructs the outgoing debit. Recheck confirmed balances at the same height before spending.

The following example runs the macOS app. Set `STAGE_DATA` to the absolute path of the disposable fixture inside the sandbox. Set `WALLET_TEST_ROOT` to a separate, empty, absolute path in that sandbox. The shell filter keeps recovery material out of terminal output. Leave shell tracing off.

```sh
set -o pipefail
umask 077
flutter test --no-pub --no-uninstall --reporter expanded -d macos \
  integration_test/wallet_creation/stage_app_test.dart \
  --dart-define=IS_INTEGRATION_TEST=true --dart-define=TEST_STAGE_APP=true \
  --dart-define=WALLET_TEST_PLATFORM=macos --dart-define=STAGE_PORT=38081 \
  --dart-define=STAGE_DATA="$STAGE_DATA" \
  --dart-define=WALLET_TEST_ROOT="$WALLET_TEST_ROOT" 2>&1 | \
  awk '/^WALLET_CREATION_STAGE words=[0-9]+ total=[0-9]+ secondary=[0-9]+$/ ||
       /^[0-9]+:[0-9]+ \+[0-9]+: All tests passed!$/'
```

For 25 words the test enters the height. Use `--dart-define=STAGE_BY_DATE=true` for a second run with today's date on a recently funded fixture. Polyseed uses the embedded birthday. The test checks each account and the wallet total, then selects account 1 and verifies the receiving address through the app.

On a dedicated Android emulator use its device ID, `WALLET_TEST_PLATFORM=android`, `WALLET_TEST_DISPOSABLE_DEVICE=true` and a unique `WALLET_TEST_RUN_ID`. Put the fixture in private app storage, set `STAGE_DATA` to the device path and reverse the loopback node port on that emulator. Remove the mapping and retire the test installation afterward. Never reset an existing user installation. For Stack Duo, configure a separate checkout and change the creation tests' package imports to `package:stackduo/` in that checkout.

## Recovery and rollback

The encrypted backup carries versioned account labels, visibility and issued address indexes inside wallet metadata. The wallet file and a fresh scan establish ownership and spendability. A seed cannot recover unused labels and may miss large gaps. The Accounts dialog can register a known range and rescan. Check the original wallet before assuming recovery is complete. Keep a pre-upgrade backup and the current wallet file. Older clients can show only the primary balance. Reconcile all accounts in a compatible client before reverting.
