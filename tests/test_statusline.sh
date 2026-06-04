#!/usr/bin/env bash
# Tests for bin/statusline.sh — the "middle layer": it must (a) persist the
# account record like the collector AND (b) render the rw-style status line,
# both from one stdin payload, and never error.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
. "$HERE/assert.sh"
SL="$HERE/../bin/statusline.sh"

now="$(date +%s)"
fh_reset=$((now + 3661)); sd_reset=$((now + 21600))
payload="{\"workspace\":{\"current_dir\":\"/tmp\"},\"session_id\":\"t\",\"context_window\":{\"total_input_tokens\":102000,\"context_window_size\":1000000,\"used_percentage\":10},\"rate_limits\":{\"five_hour\":{\"used_percentage\":25,\"resets_at\":$fh_reset},\"seven_day\":{\"used_percentage\":53,\"resets_at\":$sd_reset}}}"

tmpd="$(mktemp -d)"
out="$(printf '%s' "$payload" | CLAUDE_USAGE_DIR="$tmpd" COLUMNS=200 bash "$SL" mw)"

# (a) persisted record for the dashboard
rec="$tmpd/mw.json"
assert_eq "persist label" "mw" "$(jq -r .label "$rec" 2>/dev/null)"
assert_eq "persist 5h pct" "25" "$(jq -r .five_hour.used_percentage "$rec" 2>/dev/null)"
assert_eq "persist 5h reset" "$fh_reset" "$(jq -r .five_hour.resets_at "$rec" 2>/dev/null)"
assert_eq "persist 7d pct" "53" "$(jq -r .seven_day.used_percentage "$rec" 2>/dev/null)"
assert_eq "persist ctx pct" "10" "$(jq -r .context_window.used_percentage "$rec" 2>/dev/null)"

# (b) rendered line uses the rw styling
assert_contains "render shows 5h" "$out" "5h"
assert_contains "render shows 25%" "$out" "25%"
assert_contains "render shows 7d" "$out" "53%"
assert_contains "render shows ctx" "$out" "ctx"
# (c) the 7d window shows the weekly reset as weekday + time (like the dashboard)
assert_matches "render shows 7d weekday+time" "$out" '· (Mon|Tue|Wed|Thu|Fri|Sat|Sun) [0-9][0-9]:[0-9][0-9]'

# (d) a STALE snapshot (window already reset: resets_at in the past) renders the
# last-known % flagged stale on the live line too — never a fabricated 0%.
st_reset=$((now - 100))
stale_payload="{\"workspace\":{\"current_dir\":\"/tmp\"},\"session_id\":\"s\",\"rate_limits\":{\"five_hour\":{\"used_percentage\":5,\"resets_at\":$st_reset},\"seven_day\":{\"used_percentage\":51,\"resets_at\":$st_reset}}}"
stale_out="$(printf '%s' "$stale_payload" | CLAUDE_USAGE_DIR="$tmpd" COLUMNS=200 bash "$SL" stalelbl)"
assert_contains "stale line shows last-known 5h %" "$stale_out" "5%"
assert_contains "stale line shows stale marker" "$stale_out" "⋯stale"
assert_not_contains "stale line does not fabricate 0%" "$stale_out" " 0%"

# (e) writer "freshest wins": a stale snapshot must not clobber a recent, fresher
# record for the same account (a 2nd session in another project window).
gated="$(mktemp -d)"
printf '{"label":"race","updated_at":%s,"five_hour":{"used_percentage":13,"resets_at":%s},"seven_day":{"used_percentage":67,"resets_at":%s},"context_window":{"used":null,"limit":null,"used_percentage":null}}\n' \
  "$now" "$((now + 3000))" "$((now + 200000))" > "$gated/race.json"
stale_race="{\"workspace\":{\"current_dir\":\"/tmp\"},\"session_id\":\"x\",\"rate_limits\":{\"five_hour\":{\"used_percentage\":32,\"resets_at\":$((now - 3000))},\"seven_day\":{\"used_percentage\":47,\"resets_at\":$((now + 200000))}}}"
printf '%s' "$stale_race" | CLAUDE_USAGE_DIR="$gated" COLUMNS=200 bash "$SL" race >/dev/null
assert_eq "stale write did NOT clobber fresh 5h pct" "13" "$(jq -r .five_hour.used_percentage "$gated/race.json" 2>/dev/null)"
assert_eq "stale write did NOT clobber fresh 5h reset" "$((now + 3000))" "$(jq -r .five_hour.resets_at "$gated/race.json" 2>/dev/null)"
fresh_race="{\"workspace\":{\"current_dir\":\"/tmp\"},\"session_id\":\"y\",\"rate_limits\":{\"five_hour\":{\"used_percentage\":15,\"resets_at\":$((now + 4000))},\"seven_day\":{\"used_percentage\":68,\"resets_at\":$((now + 200000))}}}"
printf '%s' "$fresh_race" | CLAUDE_USAGE_DIR="$gated" COLUMNS=200 bash "$SL" race >/dev/null
assert_eq "fresh write DOES update 5h pct" "15" "$(jq -r .five_hour.used_percentage "$gated/race.json" 2>/dev/null)"
rm -rf "$gated"

# never errors: garbage stdin still exits 0 and persists a null record
combined="$(printf 'not json at all' | CLAUDE_USAGE_DIR="$tmpd" COLUMNS=200 bash "$SL" junk; printf 'rc=%s' "$?")"
assert_contains "garbage stdin exits 0" "$combined" "rc=0"
assert_eq "garbage persists null pct" "null" "$(jq -r .five_hour.used_percentage "$tmpd/junk.json" 2>/dev/null)"

# label falls back to CLAUDE_CONFIG_DIR basename when no arg is given
printf '%s' "$payload" | CLAUDE_USAGE_DIR="$tmpd" CLAUDE_CONFIG_DIR="/x/.claude-rw" COLUMNS=200 bash "$SL" >/dev/null
assert_eq "label derived from config dir" "rw" "$(jq -r .label "$tmpd/rw.json" 2>/dev/null)"

# the default profile (.claude) is canonically labeled "lw" (no "default" anywhere)
printf '%s' "$payload" | CLAUDE_USAGE_DIR="$tmpd" CLAUDE_CONFIG_DIR="/x/.claude" COLUMNS=200 bash "$SL" >/dev/null
assert_eq "default profile (.claude) persists as lw" "lw" "$(jq -r .label "$tmpd/lw.json" 2>/dev/null)"

rm -rf "$tmpd"
assert_summary "statusline"
