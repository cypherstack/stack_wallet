#!/usr/bin/env bash
# Run from a configured Stack Wallet checkout. No live network by default.
set -euo pipefail
cd "$(dirname "$0")/../.."
umask 077
args=(--no-pub --reporter expanded)
case "${1:-offline}" in
  offline)
    args+=(--dart-define=TEST_NATIVE_MONERO=true
      test/wallets/{account_activity,account_session,account_metadata_race}_test.dart
      test/wallets/{monero_stagenet_native,monero_accounts_backup,monero_scan_progress}_test.dart
      test/wallets/monero_accounts_{payment,swb_restore}_test.dart
      test/wallets/crypto_currency/monero_stagenet_test.dart
      test/pages/wallet_view/{external_wallet_accounts,wallet_accounts}_test.dart
      test/pages/address_book_views/{coin_select_sheet,new_contact_address_entry_form}_test.dart)
    ;;
  check|view|rescan|backup|transfer|mixed|return1|return2)
    export STACK_STAGE_ACTION="$1"
    test -r "${STACK_STAGE_FIXTURE:?Set a private fixture file outside the checkout}"
    args+=(--dart-define=TEST_MONERO_ACCOUNTS_LIVE=true test/wallets/monero_accounts_live_test.dart)
    ;;
  *) echo 'Read docs/monero_accounts.md for supported actions' >&2; exit 2 ;;
esac
# wallet2 diagnostics may include private recovery information. Only forward
# fixed-format test counts and the numeric evidence explicitly emitted here.
flutter test "${args[@]}" 2>&1 | LC_ALL=C awk '
  /^STAGE (rows|sent|debit|backup height)=[a-z0-9 =-]+$/ { print }
  /^[0-9]+:[0-9]+ \+[0-9]+: All tests passed!$/ { print; ok=1 }
  END { if (!ok) {print "Account test failed. Inspect locally with a disposable fixture."; exit 1} }
'
