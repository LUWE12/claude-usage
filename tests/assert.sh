#!/usr/bin/env bash
# Minimal assertion harness for the claude-usage test suites.
# Each test file sources this + the unit under test, runs assertions, then calls
# assert_summary, which exits non-zero if anything failed.

: "${PASS:=0}"
: "${FAIL:=0}"

assert_eq() { # <desc> <expected> <actual>
  local desc="$1" exp="$2" act="$3"
  if [ "$exp" = "$act" ]; then
    PASS=$((PASS + 1)); printf '  ok   %s\n' "$desc"
  else
    FAIL=$((FAIL + 1))
    printf '  FAIL %s\n         expected: [%s]\n         actual:   [%s]\n' "$desc" "$exp" "$act"
  fi
}

assert_contains() { # <desc> <haystack> <needle>
  local desc="$1" hay="$2" needle="$3"
  case "$hay" in
    *"$needle"*) PASS=$((PASS + 1)); printf '  ok   %s\n' "$desc" ;;
    *) FAIL=$((FAIL + 1))
       printf '  FAIL %s\n         [%s]\n         does not contain [%s]\n' "$desc" "$hay" "$needle" ;;
  esac
}

assert_not_contains() { # <desc> <haystack> <needle>
  local desc="$1" hay="$2" needle="$3"
  case "$hay" in
    *"$needle"*) FAIL=$((FAIL + 1))
       printf '  FAIL %s\n         [%s]\n         should NOT contain [%s]\n' "$desc" "$hay" "$needle" ;;
    *) PASS=$((PASS + 1)); printf '  ok   %s\n' "$desc" ;;
  esac
}

assert_matches() { # <desc> <string> <extended-regex>
  local desc="$1" s="$2" re="$3"
  if printf '%s' "$s" | grep -qE "$re"; then
    PASS=$((PASS + 1)); printf '  ok   %s\n' "$desc"
  else
    FAIL=$((FAIL + 1)); printf '  FAIL %s\n         [%s]\n         does not match /%s/\n' "$desc" "$s" "$re"
  fi
}

assert_summary() { # <suite-name>
  printf '\n%s: %d passed, %d failed\n' "${1:-tests}" "$PASS" "$FAIL"
  [ "$FAIL" -eq 0 ]
}
