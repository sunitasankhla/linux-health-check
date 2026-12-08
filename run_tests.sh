#!/usr/bin/env bash
# Simple test runner: checks exit codes and output of healthcheck.sh.
# Usage: ./tests/run_tests.sh
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/healthcheck.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"; [[ -n "${BG_PID:-}" ]] && kill "$BG_PID" 2>/dev/null' EXIT

PASS=0; FAIL=0
check() {   # check <name> <expected> <actual>
    if [[ "$2" == "$3" ]]; then echo "PASS  $1"; PASS=$((PASS+1))
    else echo "FAIL  $1 (expected '$2', got '$3')"; FAIL=$((FAIL+1)); fi
}
contains() { # contains <name> <needle> <haystack>
    if grep -qF -- "$2" <<<"$3"; then echo "PASS  $1"; PASS=$((PASS+1))
    else echo "FAIL  $1 (missing '$2')"; FAIL=$((FAIL+1)); fi
}

# a long-running process we can use as a "service" that is definitely up
sleep 300 & BG_PID=$!

# Settings that must produce OK: sky-high thresholds, a running "service", resolvable name
OK_ENV=(CPU_WARN=1000 CPU_CRIT=2000 MEM_WARN=1000 MEM_CRIT=2000 DISK_WARN=1000 DISK_CRIT=2000
        SERVICES=sleep DNS_HOSTS=localhost LOG_FILE="$TMP/ok.log")

out="$(env "${OK_ENV[@]}" "$SCRIPT" 2>&1)"; code=$?
check "all healthy -> exit 0" 0 "$code"
contains "reports overall OK" "Overall status: OK" "$out"
contains "running service detected" "Service sleep is running" "$out"

# WARNING: memory warn threshold of 0 always trips, crit stays unreachable
out="$(env "${OK_ENV[@]}" MEM_WARN=0 LOG_FILE="$TMP/warn.log" "$SCRIPT" 2>&1)"; code=$?
check "memory warning -> exit 1" 1 "$code"
contains "reports WARNING" "Overall status: WARNING" "$out"

# CRITICAL: missing service
out="$(env "${OK_ENV[@]}" SERVICES=definitely_not_a_service LOG_FILE="$TMP/crit.log" "$SCRIPT" 2>&1)"; code=$?
check "missing service -> exit 2" 2 "$code"
contains "names the failed service" "definitely_not_a_service is NOT running" "$out"

# CRITICAL: unresolvable hostname
out="$(env "${OK_ENV[@]}" DNS_HOSTS=nonexistent.invalid LOG_FILE="$TMP/dns.log" "$SCRIPT" 2>&1)"; code=$?
check "bad DNS name -> exit 2" 2 "$code"
contains "names the failed host" "DNS cannot resolve nonexistent.invalid" "$out"

# quiet mode hides OK lines
out="$(env "${OK_ENV[@]}" "$SCRIPT" -q 2>&1)"
if grep -q '^\[OK' <<<"$out"; then echo "FAIL  quiet mode hides OK lines"; FAIL=$((FAIL+1))
else echo "PASS  quiet mode hides OK lines"; PASS=$((PASS+1)); fi

# logging
[[ -s "$TMP/ok.log" ]] && r=yes || r=no
check "log file written" yes "$r"

# config file is honoured
printf 'SERVICES="sleep"\nDNS_HOSTS="localhost"\nCPU_WARN=1000\nCPU_CRIT=2000\nMEM_WARN=1000\nMEM_CRIT=2000\nDISK_WARN=1000\nDISK_CRIT=2000\nLOG_FILE="%s/conf.log"\n' "$TMP" >"$TMP/test.conf"
"$SCRIPT" -c "$TMP/test.conf" >/dev/null 2>&1; check "config file -> exit 0" 0 "$?"

# bad usage
"$SCRIPT" -c "$TMP/missing.conf" >/dev/null 2>&1; check "missing config -> exit 64" 64 "$?"
"$SCRIPT" -z >/dev/null 2>&1; check "unknown option -> exit 64" 64 "$?"
"$SCRIPT" -h >/dev/null 2>&1; check "help -> exit 0" 0 "$?"

echo; echo "Passed: $PASS  Failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
