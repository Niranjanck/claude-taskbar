#!/bin/bash
# Runs every test against the scripts in this repo. Each test uses a temporary HOME,
# except the check that the installed, running panel passes the peer check.
set -u
REPO="$(cd "$(dirname "$0")/.." && pwd)"
fail=0
for t in test_hook test_agents test_channel test_live_card test_security test_hash_parity test_statusline test_usage_poller; do
  echo "== $t"
  out=$(python3 "$REPO/tests/$t.py" "$REPO" 2>&1)
  echo "$out" | grep -v "^PASS"
  echo "$out" | grep -q "SOME FAILED\|^FAIL\|Traceback" && fail=1
done
echo "== test_bitbucket"
out=$(bash "$REPO/tests/test_bitbucket.sh" "$REPO" 2>&1)
echo "$out" | grep -v "^PASS"
echo "$out" | grep -q "SOME FAILED\|^FAIL\|Traceback\|error:" && fail=1
echo "$out" | grep -q "^ALL PASSED" || fail=1
[ $fail = 0 ] && echo "All tests passed." || { echo "Some tests failed."; exit 1; }
