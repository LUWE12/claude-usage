#!/usr/bin/env bash
# Tests for bin/lib.sh — the shared helpers (ported verbatim from the rw
# statusline) plus the new persistence helper write_record.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
. "$HERE/assert.sh"
. "$HERE/../bin/lib.sh"

# ── int ──
assert_eq "int rounds float (printf %.0f)" "13" "$(int 12.7)"
assert_eq "int empty -> 0" "0" "$(int "")"
assert_eq "int garbage -> 0" "0" "$(int abc)"

# ── sevcol (severity ANSI: green <50, yellow 50-79, red >=80) ──
assert_contains "sevcol 90 red" "$(sevcol 90)" "1;31m"
assert_contains "sevcol 60 yellow" "$(sevcol 60)" "1;33m"
assert_contains "sevcol 10 green" "$(sevcol 10)" "1;32m"

# ── human ──
assert_eq "human 1.5M" "1.5M" "$(human 1500000)"
assert_eq "human 15k" "15k" "$(human 15000)"
assert_eq "human 999" "999" "$(human 999)"

# ── fmt_dur ──
assert_eq "fmt_dur 0 -> now" "now" "$(fmt_dur 0)"
assert_eq "fmt_dur 90 -> 1m" "1m" "$(fmt_dur 90)"
assert_eq "fmt_dur 3700 -> 1h1m" "1h1m" "$(fmt_dur 3700)"
assert_eq "fmt_dur 90000 -> 1d1h" "1d1h" "$(fmt_dur 90000)"

# ── barfill (rounds (pct*width+50)/100) ──
assert_eq "barfill 25/6 -> 2" "2" "$(barfill 25 6)"
assert_eq "barfill 0/6 -> 0" "0" "$(barfill 0 6)"
assert_eq "barfill 100/6 -> 6" "6" "$(barfill 100 6)"
assert_eq "barfill 50/6 -> 3" "3" "$(barfill 50 6)"

# ── bar_plain ──
assert_eq "bar_plain 50/6" "▕███░░░▏" "$(bar_plain 50 6)"
assert_eq "bar_plain 0/6" "▕░░░░░░▏" "$(bar_plain 0 6)"
assert_eq "bar_plain 100/6" "▕██████▏" "$(bar_plain 100 6)"

# ── usage_label_from_dir ──
assert_eq "label .claude -> lw" "lw" "$(usage_label_from_dir /home/x/.claude)"
assert_eq "label .claude-mw -> mw" "mw" "$(usage_label_from_dir /home/x/.claude-mw)"
assert_eq "label trailing slash" "mw" "$(usage_label_from_dir /home/x/.claude-mw/)"
assert_eq "label empty -> lw" "lw" "$(usage_label_from_dir "")"

# ── write_record (atomic JSON record per account) ──
tmpd="$(mktemp -d)"
write_record "$tmpd" mw 1000 25 5000 53 9000 102000 1000000 10
rec="$(cat "$tmpd/mw.json")"
assert_eq "wr label" "mw" "$(printf '%s' "$rec" | jq -r .label)"
assert_eq "wr updated_at" "1000" "$(printf '%s' "$rec" | jq -r .updated_at)"
assert_eq "wr five_hour pct" "25" "$(printf '%s' "$rec" | jq -r .five_hour.used_percentage)"
assert_eq "wr five_hour reset" "5000" "$(printf '%s' "$rec" | jq -r .five_hour.resets_at)"
assert_eq "wr seven_day pct" "53" "$(printf '%s' "$rec" | jq -r .seven_day.used_percentage)"
assert_eq "wr seven_day reset" "9000" "$(printf '%s' "$rec" | jq -r .seven_day.resets_at)"
assert_eq "wr ctx pct" "10" "$(printf '%s' "$rec" | jq -r .context_window.used_percentage)"
# -1 / empty numeric fields persist as JSON null (so the dashboard shows "no data")
write_record "$tmpd" rw 2000 -1 -1 -1 -1 "" "" ""
rec2="$(cat "$tmpd/rw.json")"
assert_eq "wr null pct" "null" "$(printf '%s' "$rec2" | jq -r .five_hour.used_percentage)"
assert_eq "wr null reset" "null" "$(printf '%s' "$rec2" | jq -r .five_hour.resets_at)"
assert_eq "wr null still records label" "rw" "$(printf '%s' "$rec2" | jq -r .label)"
rm -rf "$tmpd"

# ── atomic_write (temp + mv; creates parent dirs; no temp left behind) ──
awd="$(mktemp -d)"
atomic_write "$awd/r.json" '{"a":1}'
assert_eq "atomic_write writes content" '{"a":1}' "$(cat "$awd/r.json")"
atomic_write "$awd/r.json" '{"a":2}'
assert_eq "atomic_write overwrites" '{"a":2}' "$(cat "$awd/r.json")"
atomic_write "$awd/sub/dir/r.json" 'hello'
assert_eq "atomic_write creates parent dirs" 'hello' "$(cat "$awd/sub/dir/r.json")"
assert_eq "atomic_write leaves no .tmp" "" "$(ls -a "$awd" | grep '\.tmp$' || true)"
rm -rf "$awd"

# ── _strip_ansi / pad_visible (dashboard column alignment) ──
esc=$'\033'
assert_eq "strip_ansi removes color" "ab" "$(_strip_ansi "${esc}[90mab${esc}[0m")"
assert_eq "strip_ansi plain passthrough" "hello" "$(_strip_ansi hello)"
assert_eq "pad_visible plain to width" "ab   " "$(pad_visible ab 5)"
assert_eq "pad_visible no-op when too long" "abcdef" "$(pad_visible abcdef 4)"
assert_eq "pad_visible counts visible width, not ANSI bytes" "${esc}[90mab${esc}[0m   " "$(pad_visible "${esc}[90mab${esc}[0m" 5)"

# ── should_persist: "freshest wins" write gate ──
# A 2nd session on the SAME account writes the same data/<label>.json. A session
# whose 5h window already reset (stale snapshot) must not clobber a recent record
# that still has a live (future-reset) window. should_persist EXISTING_JSON
# INCOMING_5H_RESET NOW [STALE_TTL] -> exit 0 (write) / 1 (skip).
sp_now=1000000
fresh_existing="{\"updated_at\":$((sp_now-5)),\"five_hour\":{\"resets_at\":$((sp_now+3000))}}"
old_existing="{\"updated_at\":$((sp_now-5)),\"five_hour\":{\"resets_at\":$((sp_now-3000))}}"
unmaintained="{\"updated_at\":$((sp_now-1000)),\"five_hour\":{\"resets_at\":$((sp_now+3000))}}"
should_persist "" "$((sp_now+1))" "$sp_now" 90;            assert_eq "persist when no existing record" "0" "$?"
should_persist "$fresh_existing" "$((sp_now-3000))" "$sp_now" 90; assert_eq "skip: existing recent + fresher (later reset)" "1" "$?"
should_persist "$old_existing" "$((sp_now+3000))" "$sp_now" 90;   assert_eq "persist: incoming fresher than existing" "0" "$?"
should_persist "$fresh_existing" "$((sp_now+3000))" "$sp_now" 90; assert_eq "persist: equal reset -> last-writer-wins" "0" "$?"
should_persist "$unmaintained" "$((sp_now-3000))" "$sp_now" 90;   assert_eq "persist: existing fresher but unmaintained (stale updated_at)" "0" "$?"
should_persist "$fresh_existing" "-1" "$sp_now" 90;       assert_eq "skip: incoming has no rate_limits, existing recent+real" "1" "$?"

assert_summary "lib"
