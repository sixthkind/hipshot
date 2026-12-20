#!/bin/bash
# Run one smoke test of the debug build under a hard time limit.
#   ./scripts/smoke.sh <name> [seconds]     e.g. ./scripts/smoke.sh mode-toggle
# <name> is the part after --smoke- (large, mode-toggle, quick-close, separate-sizes,
# defaults, idle-newchat, overlay-hidden, ...). Builds first if needed (swift build is
# incremental). Prints the FAIL lines and the PASS/FAIL summary, the elapsed time, and
# exits non-zero on failure or timeout. The tests open the real panel on screen, share
# one display, and must run one at a time.
set -uo pipefail
cd "$(dirname "$0")/.."   # repo root

name="${1:?usage: scripts/smoke.sh <name> [seconds]}"
limit="${2:-60}"

swift build 2>&1 | grep -E "error|warning: |Build complete" | tail -5
[ -x .build/debug/HipShot ] || { echo "no debug build"; exit 1; }

out=$(mktemp -t hipshot-smoke)
start=$(date +%s)
# perl's alarm is the time limit (macOS has no `timeout`); exec keeps the pid.
perl -e 'alarm shift; exec @ARGV' "$limit" .build/debug/HipShot "--smoke-$name" >"$out" 2>&1
code=$?
elapsed=$(( $(date +%s) - start ))

grep -E "^FAIL|^TIMEOUT|^skip" "$out" | grep -v "^FAIL:" | cut -c1-160
grep -E "^PASS$|^ALL PASS|^FAIL:|^[0-9]+ FAILED" "$out" | cut -c1-200
echo "ok lines: $(grep -c '^ok' "$out")   time: ${elapsed}s   exit: $code"
if [ "$code" = 142 ] || [ "$code" = 14 ]; then echo "TIMEOUT after ${limit}s"; fi
rm -f "$out"
exit "$code"
