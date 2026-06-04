#!/usr/bin/env bash
# Tests for the dashboard rendering helpers (dash_* in lib.sh) and an end-to-end
# smoke test of bin/dashboard.sh --once against a seeded data dir.
# Color is asserted in NO_COLOR mode (uc=0) so output is deterministic ANSI-free.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
. "$HERE/assert.sh"
. "$HERE/../bin/lib.sh"

# ── prof_color (per-account label color) ──
assert_contains "prof mw magenta" "$(prof_color mw)" "1;35m"
assert_contains "prof rw green" "$(prof_color rw)" "1;32m"
assert_contains "prof lw blue" "$(prof_color lw)" "1;34m"

# ── dash_age NOW UPDATED ──
assert_eq "age <=10s -> just now" "just now" "$(dash_age 1000 995)"
assert_eq "age 30s" "30s ago" "$(dash_age 1000 970)"
assert_eq "age 2m" "2m ago" "$(dash_age 1000 880)"
assert_eq "age missing -> dash" "—" "$(dash_age 1000 "")"

# ── dash_meter LABEL PCT RESET NOW USE_COLOR(0) ──
# pct is right-aligned to a fixed width (3 digits + %) so columns line up
assert_eq "meter pct + future reset" "5h ▕██░░░░▏  25% ↻ 1h1m" "$(dash_meter 5h 25 4661 1000 0)"
# A resets_at in the past means the snapshot is STALE (the window already reset, but
# Claude only refreshes rate_limits on an API response — a running/stuck session keeps
# sending the frozen, old numbers). Show the last-known % flagged stale, NEVER a
# fabricated 0%, and no countdown (the new window is unknown until a fresh response).
assert_eq "meter stale (past reset) -> last-known %, marker, no countdown" "5h ▕██░░░░▏  25% ⋯stale" "$(dash_meter 5h 25 500 1000 0)"
assert_not_contains "meter stale never fabricates 0%" "$(dash_meter 5h 25 500 1000 0)" " 0%"
assert_eq "meter no data -> dash" "5h —" "$(dash_meter 5h -1 -1 1000 0)"
assert_eq "meter pct, no reset" "7d ▕███░░░▏  53%" "$(dash_meter 7d 53 -1 1000 0)"

# ── next_weekly: roll a past weekly reset forward to the next scheduled one ──
assert_eq "next_weekly future unchanged" "5000" "$(next_weekly 5000 1000)"
assert_eq "next_weekly rolls past forward (7d steps)" "1210600" "$(next_weekly 1000 700000)"
assert_eq "next_weekly invalid -> 0" "0" "$(next_weekly 0 1000)"

# ── fmt_reset_clock: weekday + HH:MM (UTC-pinned here for determinism) ──
assert_eq "fmt_reset_clock" "Tue 22:13" "$(TZ=UTC LC_ALL=C fmt_reset_clock 1700000000)"

# ── dash_meter weekly mode (7d): countdown + weekday/time; rolls over to 0% but keeps a time ──
wk_future="$(TZ=UTC LC_ALL=C dash_meter 7d 53 1700000000 1699913600 0 1)"
assert_contains "weekly keeps pct" "$wk_future" "53%"
assert_contains "weekly shows countdown" "$wk_future" "↻ 1d0h"
assert_contains "weekly shows weekday+time" "$wk_future" "Tue 22:13"
# A past weekly reset is impossible for live data (a weekly window always resets in
# the future), so it is a definitive staleness signal -> show last-known %, flagged
# stale, with NO fabricated 0% and NO countdown/time.
wk_rolled="$(TZ=UTC LC_ALL=C dash_meter 7d 53 1700000000 1700000100 0 1)"
assert_eq "weekly stale -> last-known %, marker, no time" "7d ▕███░░░▏  53% ⋯stale" "$wk_rolled"
assert_not_contains "weekly stale: no fabricated 0%" "$wk_rolled" " 0%"
assert_not_contains "weekly stale: no countdown/clock" "$wk_rolled" "Tue 22:13"

# ── column alignment: fixed-width pct -> the ↻ lines up regardless of pct value ──
m_lo="$(dash_meter 5h 5 4661 1000 0)"; m_hi="$(dash_meter 5h 100 4661 1000 0)"
pre_lo="${m_lo%%↻*}"; pre_hi="${m_hi%%↻*}"
assert_eq "5h ↻ column aligns (pct padded)" "${#pre_lo}" "${#pre_hi}"
# ── 7d: fixed-width pct + countdown -> the · date column lines up too ──
d_lo="$(TZ=UTC LC_ALL=C dash_meter 7d 5 4661 1000 0 1)"        # short pct + 1h1m
d_hi="$(TZ=UTC LC_ALL=C dash_meter 7d 100 605740 1000 0 1)"    # wide pct + 6d23h
pre_dlo="${d_lo%%·*}"; pre_dhi="${d_hi%%·*}"
assert_eq "7d · column aligns (pct+countdown padded)" "${#pre_dlo}" "${#pre_dhi}"

# ── dash_row LABEL JSON NOW USE_COLOR(0) ──
json='{"label":"mw","updated_at":1000,"five_hour":{"used_percentage":25,"resets_at":4661},"seven_day":{"used_percentage":53,"resets_at":8200}}'
row="$(dash_row mw "$json" 1000 0)"
assert_contains "row has label" "$row" "mw"
assert_contains "row 5h meter" "$row" "5h ▕██░░░░▏  25% ↻ 1h1m"
assert_contains "row 7d meter" "$row" "7d ▕███░░░▏  53% ↻ 2h0m"
assert_contains "row age" "$row" "⟳ just now"
# missing record -> dashes, but the account still appears
empty_row="$(dash_row lw "" 1000 0)"
assert_contains "empty row label" "$empty_row" "lw"
assert_contains "empty row 5h dash" "$empty_row" "5h —"
assert_contains "empty row age dash" "$empty_row" "⟳ —"

# ── end-to-end: dashboard.sh --once reads data/<label>.json ──
tmpd="$(mktemp -d)"
write_record "$tmpd" mw 1000 25 4661 53 8200 102000 1000000 10
out="$(CLAUDE_USAGE_DIR="$tmpd" CLAUDE_USAGE_ACCOUNTS="mw" bash "$HERE/../bin/dashboard.sh" --once --no-color --now 1000)"
assert_contains "dashboard renders mw 5h" "$out" "5h ▕██░░░░▏  25%"
assert_contains "dashboard renders mw 7d" "$out" "7d ▕███░░░▏  53%"
assert_contains "dashboard lists account" "$out" "mw"
# an unconfigured account with a data file still shows up (auto-discovered)
write_record "$tmpd" surprise 1000 42 4661 10 8200 "" "" ""
out2="$(CLAUDE_USAGE_DIR="$tmpd" CLAUDE_USAGE_ACCOUNTS="mw" bash "$HERE/../bin/dashboard.sh" --once --no-color --now 1000)"
assert_contains "dashboard auto-discovers extra data file" "$out2" "surprise"
rm -rf "$tmpd"

# ── default order is 1. lw  2. rw  3. mw, with numbered rows ──
tmpd2="$(mktemp -d)"
write_record "$tmpd2" mw      1000 17 4661 41 8200 "" "" ""
write_record "$tmpd2" rw      1000 63 4661 88 8200 "" "" ""
write_record "$tmpd2" lw 1000 5  4661 9  8200 "" "" ""
ord="$(CLAUDE_USAGE_DIR="$tmpd2" bash "$HERE/../bin/dashboard.sh" --once --no-color --now 1000)"
seq="$(printf '%s\n' "$ord" | grep -oE '(lw|rw|mw)' | tr '\n' ' ')"
assert_eq "order is lw rw mw" "lw rw mw " "$seq"
assert_contains "row numbered 1." "$ord" "1. "
assert_contains "row numbered 2." "$ord" "2. "
assert_contains "row numbered 3." "$ord" "3. "
assert_contains "lw row present" "$ord" "lw"
rm -rf "$tmpd2"

assert_summary "dashboard"
