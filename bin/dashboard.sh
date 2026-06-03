#!/usr/bin/env bash
# Live usage dashboard for every Claude Code account at once.
#
# Reads the per-account records that statusline.sh persists to
# $CLAUDE_USAGE_DIR/<label>.json and renders one row each, using the SAME bars
# and colors as the live status line (via lib.sh) so they look like one family.
#
#   <label>   5h ▕██░░░░▏ 25% ↻ 1h1m   │   7d ▕███░░░▏ 53% ↻ 6h0m   ⟳ just now
#
# Flags:
#   --once            render one frame and exit (default: live-refresh loop)
#   --interval N      seconds between refreshes (default 15)
#   --now EPOCH       treat this epoch as "now" (testing / countdown math)
#   --no-color        plain output (also honors the NO_COLOR env var)
# Env:
#   CLAUDE_USAGE_DIR        data dir (default: <this script>/../data)
#   CLAUDE_USAGE_ACCOUNTS   space-separated accounts to always show
#                           (default "mw rw default"); any other *.json in the
#                           data dir is auto-discovered and appended.
set -uo pipefail
export LC_ALL="${LC_ALL:-en_US.UTF-8}"

HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd 2>/dev/null)" || HERE="."
if ! . "$HERE/lib.sh" 2>/dev/null; then echo "dashboard: cannot source lib.sh" >&2; exit 1; fi

DATA_DIR="${CLAUDE_USAGE_DIR:-$HERE/../data}"
ACCOUNTS_DEFAULT="lw rw mw"
INTERVAL=15
ONCE=0
NOW_OVERRIDE=""
USE_COLOR=1
[ -n "${NO_COLOR:-}" ] && USE_COLOR=0

while [ $# -gt 0 ]; do
  case "$1" in
    --once)     ONCE=1 ;;
    --interval) shift; INTERVAL="${1:-5}" ;;
    --now)      shift; NOW_OVERRIDE="${1:-}" ;;
    --no-color) USE_COLOR=0 ;;
    *) ;;
  esac
  shift
done

now_ts() { if [ -n "$NOW_OVERRIDE" ]; then printf '%s' "$NOW_OVERRIDE"; else date +%s; fi; }

# configured accounts first, then any other <label>.json in the data dir
account_list() {
  local listed="${CLAUDE_USAGE_ACCOUNTS:-$ACCOUNTS_DEFAULT}" f base
  printf '%s\n' $listed
  for f in "$DATA_DIR"/*.json; do
    [ -e "$f" ] || continue
    base="${f##*/}"; base="${base%.json}"
    case " $listed " in *" $base "*) ;; *) printf '%s\n' "$base" ;; esac
  done
}

render() {
  local now hdr a json n=0 numseg
  now="$(now_ts)"
  if [ "$USE_COLOR" = 1 ]; then hdr="${GREY}claude usage  ·  $(date '+%a %H:%M:%S')${R}"; else hdr="claude usage"; fi
  printf '%s\n\n' "$hdr"
  while IFS= read -r a; do
    [ -z "$a" ] && continue
    n=$((n + 1))
    json="$(cat "$DATA_DIR/$a.json" 2>/dev/null)"
    if [ "$USE_COLOR" = 1 ]; then numseg="${GREY}${n}.${R}"; else numseg="${n}."; fi
    printf '  %s %s\n' "$numseg" "$(dash_row "$a" "$json" "$now" "$USE_COLOR")"
  done < <(account_list)
  if [ "$USE_COLOR" = 1 ]; then printf '\n%s\n' "${GREY}data: ${DATA_DIR}${R}"; fi
}

if [ "$ONCE" = 1 ]; then
  render
else
  # live loop: home-cursor + clear each tick (no scrollback spam), then sleep
  while :; do
    printf '\033[H\033[2J'
    render
    sleep "$INTERVAL"
  done
fi
