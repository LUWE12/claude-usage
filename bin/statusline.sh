#!/usr/bin/env bash
# Claude Code status line + usage collector — the "middle layer".
#
# Renders EXACTLY like the rw-profile statusline (the bars/colors/layout are
# shared via lib.sh, which holds those helpers verbatim), and ADDITIONALLY
# persists the rate-limit + context numbers to $CLAUDE_USAGE_DIR/<label>.json
# so dashboard.sh can show every account at once. One stdin payload, both jobs.
#
# Wire it in <CLAUDE_CONFIG_DIR>/settings.json:
#   "statusLine": { "type": "command",
#                   "command": ".../bin/statusline.sh <label>",
#                   "refreshInterval": 10 }
# <label> (optional) overrides the persisted account name; without it the name
# is derived from $CLAUDE_CONFIG_DIR (.claude -> default, .claude-mw -> mw, …).
#
# Layout (a leading blank row for spacing, then one line if it fits, else two):
#   wide:   <dir> on  <branch> [<git status>]   mw   ctx ▕██░░░░▏ 102k/1M │ 5h … │ 7d …
#   directory / branch / git status  -> mirrors ~/.config/starship.toml
#   ctx -> context window  ·  5h -> rolling 5-hour usage  ·  7d -> rolling 7-day
#   Bars are severity-colored: green <50%, yellow 50–80%, red ≥80%.
#
# Safe as a status line: always exits 0, always prints output, never errors on
# missing/malformed input, a missing git repo, or absent context/rate-limit data.

set -uo pipefail
# Force a UTF-8 ctype so ${#str} counts display columns (codepoints), not bytes.
export LC_ALL="${LC_ALL:-en_US.UTF-8}"

LABEL_ARG="${1:-}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd 2>/dev/null)" || SCRIPT_DIR="."
# lib.sh provides the renderer's helpers (int/sevcol/human/fmt_dur/bar/…) plus
# write_record. Without it, emit a minimal line rather than a wall of errors.
if ! . "$SCRIPT_DIR/lib.sh" 2>/dev/null; then
  printf '\342\200\213\n%s\n' "${LABEL_ARG:-cc}  (statusline: lib.sh missing)"; exit 0
fi
DATA_DIR="${CLAUDE_USAGE_DIR:-$SCRIPT_DIR/../data}"

# Seconds to cache git output (branch/status) — bounds how stale git info can get
# and lets sub-TTL refresh ticks reuse it so a short refreshInterval stays cheap.
CACHE_TTL=5

# ── palette (GREY + R come from lib.sh) ──────────────────────────────────────
C_DIR=$'\033[1;36m'; C_GIT=$'\033[1;35m'; C_STAT=$'\033[1;33m'
BRANCH_GLYPH=$' '     #  + space, per [git_branch] symbol

sl_cache_fresh() { # $1=cache file -> success if it exists and is younger than CACHE_TTL
  local f="$1" mtime age
  [ -f "$f" ] || return 1
  mtime="$(stat -f %m "$f" 2>/dev/null || stat -c %Y "$f" 2>/dev/null || printf 0)"
  age=$(( now - mtime ))
  [ "$age" -ge 0 ] && [ "$age" -le "$CACHE_TTL" ]
}

# ── read Claude's payload + build the dashboard record in ONE jq pass ────────
# The single jq prints two lines: the TSV we render from, and the JSON record we
# persist (rate-limit/ctx fields become null when absent). One jq, not two — and
# no per-field bash subshells on the hot path.
input="$(cat 2>/dev/null)"
now="$(date +%s)"
label="${LABEL_ARG:-$(usage_label_from_dir "${CLAUDE_CONFIG_DIR:-}")}"
dir=""; ctxused=-1; ctxlimit=-1; ctxpct=-1
fh_pct=-1; fh_reset=-1; sd_pct=-1; sd_reset=-1; sid=""; record=""
if command -v jq >/dev/null 2>&1; then
  { IFS=$'\t' read -r dir ctxused ctxlimit ctxpct fh_pct fh_reset sd_pct sd_reset sid
    IFS= read -r record
  } < <(printf '%s' "$input" | jq -r --arg label "$label" --argjson now "$now" '
      ( [ (.workspace.current_dir // .cwd // ""),
          (.context_window.total_input_tokens   // -1),
          (.context_window.context_window_size  // -1),
          (.context_window.used_percentage       // -1),
          (.rate_limits.five_hour.used_percentage // -1),
          (.rate_limits.five_hour.resets_at       // -1),
          (.rate_limits.seven_day.used_percentage // -1),
          (.rate_limits.seven_day.resets_at       // -1),
          (.session_id                            // "")
        ] | @tsv ),
      ( { label: $label, updated_at: $now,
          five_hour:      { used_percentage: (.rate_limits.five_hour.used_percentage  // null),
                            resets_at:       (.rate_limits.five_hour.resets_at         // null) },
          seven_day:      { used_percentage: (.rate_limits.seven_day.used_percentage // null),
                            resets_at:       (.rate_limits.seven_day.resets_at        // null) },
          context_window: { used:            (.context_window.total_input_tokens   // null),
                            limit:           (.context_window.context_window_size  // null),
                            used_percentage: (.context_window.used_percentage       // null) }
        } | tojson )
    ' 2>/dev/null)
fi
[ -z "$dir" ] && dir="$PWD"

# ── persist for the dashboard (best-effort; a failed write never breaks the line) ──
# "freshest wins": when two sessions share an account (both write this file), a stale
# snapshot (5h window already reset) must not clobber a recent, fresher record. A
# malformed/empty payload (fh_reset=-1) counts as oldest, so it can't wipe good data.
existing_json="$(cat "$DATA_DIR/$label.json" 2>/dev/null || true)"
if should_persist "$existing_json" "$fh_reset" "$now"; then
  if [ -n "$record" ]; then
    atomic_write "$DATA_DIR/$label.json" "$record" >/dev/null 2>&1 || true
  else
    # malformed/empty payload -> record an all-null row so the dashboard shows "—"
    write_record "$DATA_DIR" "$label" "$now" -1 -1 -1 -1 >/dev/null 2>&1 || true
  fi
fi

# Per-session, per-uid git cache (session_id is stable per session, unlike $$).
sl_cache="${TMPDIR:-/tmp}/cc-sl-git-${sid:-default}-${UID:-0}"

# ── terminal width (native: Claude sets COLUMNS, v2.1.153+) ──────────────────
cols="$(int "${COLUMNS:-0}")"

# ── directory + git (mirrors starship; cached to skip working-tree scans) ────
disp=""; branch=""; st=""; hit=0
if sl_cache_fresh "$sl_cache"; then
  c_dir=""; c_disp=""; c_branch=""; c_st=""
  { IFS= read -r c_dir; IFS= read -r c_disp; IFS= read -r c_branch; IFS= read -r c_st
  } < "$sl_cache" 2>/dev/null || true
  if [ "$c_dir" = "$dir" ] && [ -n "$c_disp" ]; then
    disp="$c_disp"; branch="$c_branch"; st="$c_st"; hit=1
  fi
fi
if [ "$hit" -ne 1 ]; then
  cd "$dir" 2>/dev/null || true
  physdir="$(pwd -P 2>/dev/null)"; [ -z "$physdir" ] && physdir="$dir"
  gitroot="$(git --no-optional-locks rev-parse --show-toplevel 2>/dev/null)"
  if [ -n "$gitroot" ]; then
    rel="${physdir#"$gitroot"}"; rel="${rel#/}"
    if [ -n "$rel" ]; then disp="$(basename "$gitroot")/$rel"; else disp="$(basename "$gitroot")"; fi
  else
    case "$physdir" in
      "$HOME")   disp="~" ;;
      "$HOME"/*) disp="~/${physdir#"$HOME"/}" ;;
      *)         disp="$physdir" ;;
    esac
  fi
  disp="$(printf '%s' "$disp" | awk -F/ '{s=(NF>3)?NF-2:1; o=""; for(i=s;i<=NF;i++) o=o (i>s?"/":"") $i; print o}')"

  branch="$(git --no-optional-locks branch --show-current 2>/dev/null)"
  [ -z "$branch" ] && branch="$(git --no-optional-locks rev-parse --short HEAD 2>/dev/null)"

  st=""
  if [ -n "$branch" ]; then
    raw="$(git --no-optional-locks status --porcelain=v1 --branch 2>/dev/null)"
    header="$(printf '%s\n' "$raw" | head -n 1)"
    ahead=0; behind=0
    [[ "$header" =~ ahead\ ([0-9]+) ]]  && ahead="${BASH_REMATCH[1]}"
    [[ "$header" =~ behind\ ([0-9]+) ]] && behind="${BASH_REMATCH[1]}"
    flags="$(printf '%s\n' "$raw" | awk '
      NR>1 || $0 !~ /^## / {
        x=substr($0,1,1); y=substr($0,2,1);
        if (x=="?" && y=="?") { u=1; next }
        if (index("MADRC", x) > 0) g=1;
        if (y=="M") m=1;
        if (y=="D") d=1;
      } END { printf "%d%d%d%d", g+0, m+0, u+0, d+0 }')"
    [ "${flags:3:1}" = "1" ] && st="${st}✘"
    [ "${flags:1:1}" = "1" ] && st="${st}!"
    [ "${flags:0:1}" = "1" ] && st="${st}+"
    [ "${flags:2:1}" = "1" ] && st="${st}?"
    [ "$ahead"  -gt 0 ] 2>/dev/null && st="${st}⇡${ahead}"
    [ "$behind" -gt 0 ] 2>/dev/null && st="${st}⇣${behind}"
  fi
  # refresh the cache atomically; a failed write must never break the line
  sl_tmp="${sl_cache}.$$"
  if printf '%s\n%s\n%s\n%s\n' "$dir" "$disp" "$branch" "$st" > "$sl_tmp" 2>/dev/null; then
    mv -f "$sl_tmp" "$sl_cache" 2>/dev/null || rm -f "$sl_tmp" 2>/dev/null || true
  fi
fi
dgseg="${C_DIR}${disp}${R}"; dgplain="${disp}"
if [ -n "$branch" ]; then
  dgseg="${dgseg} on ${C_GIT}${BRANCH_GLYPH}${branch}${R}"; dgplain="${dgplain} on ${BRANCH_GLYPH}${branch}"
  if [ -n "$st" ]; then dgseg="${dgseg} ${C_STAT}[${st}]${R}"; dgplain="${dgplain} [${st}]"; fi
fi

# ── context window ───────────────────────────────────────────────────────────
if [ -n "$ctxlimit" ] && [ "$ctxlimit" != "-1" ] && [ "$(int "$ctxlimit")" -gt 0 ] 2>/dev/null; then
  ctxused="$(int "$ctxused")"; ctxlimit="$(int "$ctxlimit")"
  if [ -z "$ctxpct" ] || [ "$ctxpct" = "-1" ]; then ctxpct=$(( ctxused*100/ctxlimit )); else ctxpct="$(int "$ctxpct")"; fi
  if   [ $((ctxlimit % 1000000)) -eq 0 ]; then limlbl="$((ctxlimit/1000000))M"
  elif [ $((ctxlimit % 1000)) -eq 0 ];    then limlbl="$((ctxlimit/1000))k"
  else                                          limlbl="$(human "$ctxlimit")"; fi
  ctx_seg="${GREY}ctx${R} $(bar "$ctxpct" 6) ${GREY}$(human "$ctxused")/${limlbl}${R}"
  ctx_plain="ctx $(bar_plain "$ctxpct" 6) $(human "$ctxused")/${limlbl}"
else
  ctx_seg="${GREY}ctx${R} ${GREY}—${R}"; ctx_plain="ctx —"
fi

# ── usage meters (each returns "plain<US>colored") ───────────────────────────
# rate_limits only refresh on an API response. A resets_at in the FUTURE renders
# pct + countdown (7d also appends the absolute weekday/time). A resets_at in the
# PAST means the snapshot is STALE (a running/stuck session keeps reporting the
# frozen, already-expired window) -> show the last-known % flagged "⋯stale", never a
# fabricated 0%, and drop the countdown. Mirrors dash_meter in lib.sh so the live
# line and the dashboard render identically.
usage_seg() { local lbl="$1" pct="$2" reset="$3" weekly="${4:-0}" p c rs="" clock="" delta stale=0
  if [ -n "$reset" ] && [ "$(int "$reset")" -gt 0 ] 2>/dev/null; then
    if [ "$(int "$reset")" -le "$now" ]; then
      stale=1
    else
      delta=$(( $(int "$reset") - now )); [ "$delta" -gt 0 ] && rs="$(fmt_dur "$delta")"
      [ "$weekly" = 1 ] && clock="$(fmt_reset_clock "$reset")"
    fi
  fi
  if [ -n "$pct" ] && [ "$pct" != "-1" ] && [ "$(int "$pct")" -ge 0 ] 2>/dev/null; then
    p="${lbl} $(bar_plain "$pct" 6) $(int "$pct")%"
    c="${GREY}${lbl}${R} $(bar "$pct" 6) $(sevcol "$pct")$(int "$pct")%${R}"
    if [ "$stale" = 1 ]; then
      p="${p} ⋯stale"; c="${c} ${GREY}⋯stale${R}"
    else
      if [ -n "$rs" ];    then p="${p} ↻ ${rs}";   c="${c} ${GREY}↻ ${rs}${R}"; fi
      if [ -n "$clock" ]; then p="${p} · ${clock}"; c="${c} ${GREY}· ${clock}${R}"; fi
    fi
  else p="${lbl} —"; c="${GREY}${lbl}${R} ${GREY}—${R}"; fi
  printf '%s\x1f%s' "$p" "$c"; }
IFS=$'\x1f' read -r fh_plain fh_seg < <(usage_seg 5h "$fh_pct" "$fh_reset")
IFS=$'\x1f' read -r sd_plain sd_seg < <(usage_seg 7d "$sd_pct" "$sd_reset" 1)

# ── profile tag (lw / rw / mw …) ─────────────────────────────────────────────
# Reuse the label computed up top; same per-profile palette as the dashboard (lib.sh).
prof="$label"; prof_col="$(prof_color "$prof")"
prof_seg="${prof_col}${prof}${R}"; prof_plain="$prof"
# Fold the tag into the identity segment so it rides line 1 with dir/branch and
# never drops to the meters row when the line wraps.
dgseg="${dgseg}   ${prof_seg}"; dgplain="${dgplain}   ${prof_plain}"

# ── assemble: one line if it fits the native $COLUMNS width, else wrap ──
DIV="${GREY}│${R}"
budget=$((cols - 1))
metersw=$(( ${#ctx_plain} + 5 + ${#fh_plain} + 5 + ${#sd_plain} ))   # "ctx  │  5h  │  7d"
onelinew=$(( ${#dgplain} + 3 + metersw ))                            # + "   " before ctx

# Leading gap row (U+200B — survives the renderer's empty-line trimming) so the
# status line isn't flush against the prompt/CLI text above it.
printf '\342\200\213\n'

if [ "$cols" -le 0 ] || [ "$onelinew" -le "$budget" ]; then
  printf '%s   %s  %s  %s  %s  %s\n' "$dgseg" "$ctx_seg" "$DIV" "$fh_seg" "$DIV" "$sd_seg"
else
  printf '%s\n' "$dgseg"
  out2="$ctx_seg"; w2="${#ctx_plain}"; stop2=0
  add2() { # $1=sep_width $2=sep_colored $3=plain $4=colored
    [ "$stop2" -eq 1 ] && return
    if [ $(( w2 + $1 + ${#3} )) -le "$budget" ]; then out2="${out2}${2}${4}"; w2=$(( w2 + $1 + ${#3} ))
    else stop2=1; fi
  }
  add2 5 "  ${DIV}  " "$fh_plain" "$fh_seg"
  add2 5 "  ${DIV}  " "$sd_plain" "$sd_seg"
  printf '%s\n' "$out2"
fi
exit 0
