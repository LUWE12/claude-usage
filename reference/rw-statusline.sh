#!/usr/bin/env bash
# Claude Code status line for the `rw` profile.
#
# Wired in <CLAUDE_CONFIG_DIR>/settings.json:
#   "statusLine": { "type": "command", "command": ".../statusline.sh", "refreshInterval": 60 }
#
# Layout (a leading blank row for spacing, then one line if it fits, else two):
#   wide:   <dir> on  <branch> [<git status>]   rw   ctx ▕██░░░░▏ 102k/1M │ 5h … │ 7d …
#   narrow: <dir> on  <branch> [<git status>]   rw
#           ctx ▕██░░░░▏ 102k/1M │ 5h ▕██░░░░▏ 25% ↻3h │ 7d ▕███░░░▏ 53% ↻6h
#
#   directory / branch / git status  -> mirrors ~/.config/starship.toml (cyan / purple / yellow)
#   rw   -> Claude profile shortname       (lw=default / rw / mw; colored per profile)
#   ctx  -> context-window fill            (.context_window: total_input_tokens / context_window_size)
#   5h   -> rolling 5-hour usage + reset   (.rate_limits.five_hour)
#   7d   -> rolling 7-day  usage + reset   (.rate_limits.seven_day)
#   Bars are severity-colored: green <50%, yellow 50–80%, red ≥80%.
#
# WIDTH: uses Claude's native COLUMNS (set v2.1.153+). Heads-up: the 60s
# refreshInterval tick can be rendered by a terminal-less bg-spare daemon with a
# stale COLUMNS; if a 1-vs-2-line flip ever appears every 60s at narrow widths,
# that is why (a width cache — caching a tty render's COLUMNS for the daemon to
# reuse — would fix it).
#
# GIT CACHE: branch + working-tree status are cached to a per-session tmp file
# for CACHE_TTL seconds, so rapid re-renders skip the working-tree scan; idle 60s
# ticks still refresh it (TTL kept < refreshInterval). Keyed by session_id (stable
# per session) + uid, reused only while the cached dir matches the current one.
#
# Safe as a status line: always exits 0, always prints output (one row, or two
# rows when wrapped), never errors on missing/malformed input, a missing git
# repo, or absent context/rate-limit data.

set -uo pipefail
# Force a UTF-8 ctype so ${#str} counts display columns (codepoints), not bytes.
export LC_ALL="${LC_ALL:-en_US.UTF-8}"

# Seconds to cache git output (branch/status) — bounds how stale git info can get,
# and lets sub-TTL refresh ticks reuse it so a short refreshInterval stays cheap
# (every run still re-reads $COLUMNS live, so resizes still adapt on each tick).
CACHE_TTL=5

# ── palette ──────────────────────────────────────────────────────────────────
C_DIR=$'\033[1;36m'; C_GIT=$'\033[1;35m'; C_STAT=$'\033[1;33m'; GREY=$'\033[90m'; R=$'\033[0m'
BRANCH_GLYPH=$' '     #  + space, per [git_branch] symbol

# ── helpers ──────────────────────────────────────────────────────────────────
int() { local v; v="$(printf '%.0f' "${1:-0}" 2>/dev/null)"; [ -z "$v" ] && v=0; printf '%s' "$v"; }
sevcol() { local p; p="$(int "${1:-0}")"
  if   [ "$p" -ge 80 ]; then printf '\033[1;31m'
  elif [ "$p" -ge 50 ]; then printf '\033[1;33m'
  else                       printf '\033[1;32m'; fi; }
human() { local n; n="$(int "${1:-0}")"
  if   [ "$n" -ge 1000000 ]; then printf '%s.%sM' "$((n/1000000))" "$(((n%1000000)/100000))"
  elif [ "$n" -ge 1000 ];    then printf '%sk' "$((n/1000))"
  else                            printf '%s' "$n"; fi; }
fmt_dur() { local s; s="$(int "${1:-0}")"
  [ "$s" -le 0 ] && { printf 'now'; return; }
  local d=$((s/86400)) h=$(((s%86400)/3600)) m=$(((s%3600)/60))
  if   [ "$d" -gt 0 ]; then printf '%dd%dh' "$d" "$h"
  elif [ "$h" -gt 0 ]; then printf '%dh%dm' "$h" "$m"
  else                      printf '%dm' "$m"; fi; }
barfill() { local pct width; pct="$(int "${1:-0}")"; width="${2:-6}"
  [ "$pct" -lt 0 ] && pct=0; [ "$pct" -gt 100 ] && pct=100
  printf '%s' "$(( (pct*width + 50)/100 ))"; }
bar() { local width="${2:-6}" filled i s; filled="$(barfill "$1" "$width")"; s="$(sevcol "$1")"; i=0
  while [ "$i" -lt "$width" ]; do
    [ "$i" -eq "$filled" ] && s="${s}${GREY}"
    if [ "$i" -lt "$filled" ]; then s="${s}█"; else s="${s}░"; fi; i=$((i+1)); done
  printf '%s▕%s%s%s▏%s' "$GREY" "$R" "$s" "$GREY" "$R"; }
bar_plain() { local width="${2:-6}" filled i s="▕"; filled="$(barfill "$1" "$width")"; i=0
  while [ "$i" -lt "$width" ]; do
    if [ "$i" -lt "$filled" ]; then s="${s}█"; else s="${s}░"; fi; i=$((i+1)); done
  printf '%s▏' "$s"; }
sl_cache_fresh() { # $1=cache file -> success if it exists and is younger than CACHE_TTL
  local f="$1" mtime age
  [ -f "$f" ] || return 1
  mtime="$(stat -f %m "$f" 2>/dev/null || stat -c %Y "$f" 2>/dev/null || printf 0)"
  age=$(( now - mtime ))
  [ "$age" -ge 0 ] && [ "$age" -le "$CACHE_TTL" ]
}

# ── read Claude's session payload (one jq pass) ──────────────────────────────
input="$(cat 2>/dev/null)"
dir=""; ctxused=-1; ctxlimit=-1; ctxpct=-1
fh_pct=-1; fh_reset=-1; sd_pct=-1; sd_reset=-1; sid=""
if command -v jq >/dev/null 2>&1; then
  IFS=$'\t' read -r dir ctxused ctxlimit ctxpct fh_pct fh_reset sd_pct sd_reset sid \
    < <(printf '%s' "$input" | jq -r '
      [ (.workspace.current_dir // .cwd // ""),
        (.context_window.total_input_tokens    // -1),
        (.context_window.context_window_size   // -1),
        (.context_window.used_percentage        // -1),
        (.rate_limits.five_hour.used_percentage  // -1),
        (.rate_limits.five_hour.resets_at        // -1),
        (.rate_limits.seven_day.used_percentage  // -1),
        (.rate_limits.seven_day.resets_at        // -1),
        (.session_id                             // "")
      ] | @tsv' 2>/dev/null)
fi
[ -z "$dir" ] && dir="$PWD"
now="$(date +%s)"
# Per-session, per-uid git cache (session_id is stable per session, unlike $$).
sl_cache="${TMPDIR:-/tmp}/cc-sl-git-${sid:-default}-${UID:-0}"

# ── terminal width (native: Claude sets COLUMNS, v2.1.153+) ──────────────────
cols="$(int "${COLUMNS:-0}")"

# ── directory + git (mirrors starship; cached to skip working-tree scans) ────
# A fresh, same-dir cache lets rapid re-renders reuse branch/status without the
# git working-tree scan. Idle 60s ticks still refresh it (TTL < refreshInterval).
# Cache read/write is best-effort and never blocks rendering.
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
# rate_limits only refresh on an API response, so a resets_at still in the past
# means the window rolled over with no usage since -> show 0% and no countdown
# (matches /usage). The 60s refresh makes this self-correct at reset time without
# needing to send a message.
usage_seg() { local lbl="$1" pct="$2" reset="$3" p c rs="" delta
  if [ -n "$reset" ] && [ "$(int "$reset")" -gt 0 ] 2>/dev/null; then
    delta=$(( $(int "$reset") - now ))
    if [ "$delta" -le 0 ]; then pct=0; else rs="$(fmt_dur "$delta")"; fi
  fi
  if [ -n "$pct" ] && [ "$pct" != "-1" ] && [ "$(int "$pct")" -ge 0 ] 2>/dev/null; then
    p="${lbl} $(bar_plain "$pct" 6) $(int "$pct")%"
    c="${GREY}${lbl}${R} $(bar "$pct" 6) $(sevcol "$pct")$(int "$pct")%${R}"
    if [ -n "$rs" ]; then p="${p} ↻ ${rs}"; c="${c} ${GREY}↻ ${rs}${R}"; fi
  else p="${lbl} —"; c="${GREY}${lbl}${R} ${GREY}—${R}"; fi
  printf '%s\x1f%s' "$p" "$c"; }
IFS=$'\x1f' read -r fh_plain fh_seg < <(usage_seg 5h "$fh_pct" "$fh_reset")
IFS=$'\x1f' read -r sd_plain sd_seg < <(usage_seg 7d "$sd_pct" "$sd_reset")

# ── profile tag (lw / rw / mw …) ─────────────────────────────────────────────
# Which Claude profile this session is running as, so multiple instances are
# tellable apart. Prefer the active $CLAUDE_CONFIG_DIR, else this script's own
# directory. Basename mapping mirrors ~/.claude-usage/bin/lib.sh, but the default
# profile (.claude) shows as "lw". Per-profile colors are tunable just below.
if [ -n "${CLAUDE_CONFIG_DIR:-}" ]; then prof_dir="$CLAUDE_CONFIG_DIR"
else prof_src="${BASH_SOURCE:-$0}"; prof_dir="${prof_src%/*}"; fi
prof_base="${prof_dir%/}"; prof_base="${prof_base##*/}"
case "$prof_base" in
  .claude)   prof="lw" ;;
  .claude-*) prof="${prof_base#.claude-}" ;;
  *)         prof="lw" ;;
esac
case "$prof" in
  lw) C_PROF=$'\033[1;34m' ;;   # blue
  rw) C_PROF=$'\033[1;32m' ;;   # green
  mw) C_PROF=$'\033[1;35m' ;;   # magenta
  *)  C_PROF=$'\033[1;37m' ;;   # white (any other profile)
esac
prof_seg="${C_PROF}${prof}${R}"; prof_plain="$prof"
# Fold the tag into the identity segment so it rides line 1 with dir/branch and
# never drops to the meters row when the line wraps.
dgseg="${dgseg}   ${prof_seg}"; dgplain="${dgplain}   ${prof_plain}"

# ── assemble: one line if it fits the native $COLUMNS width, else wrap ──
# $COLUMNS is read live (not cached): if it fits we print one line; otherwise
# identity on row 1, meters on row 2. See the header for the bg-spare daemon's
# stale-COLUMNS caveat.
DIV="${GREY}│${R}"
budget=$((cols - 1))
metersw=$(( ${#ctx_plain} + 5 + ${#fh_plain} + 5 + ${#sd_plain} ))   # "ctx  │  5h  │  7d"
onelinew=$(( ${#dgplain} + 3 + metersw ))                            # + "   " before ctx

# Leading gap row (U+200B — survives the renderer's empty-line trimming) so the
# status line isn't flush against the prompt/CLI text above it.
printf '\342\200\213\n'

if [ "$cols" -le 0 ] || [ "$onelinew" -le "$budget" ]; then
  # fits on one line -> show everything
  printf '%s   %s  %s  %s  %s  %s\n' "$dgseg" "$ctx_seg" "$DIV" "$fh_seg" "$DIV" "$sd_seg"
else
  # too narrow -> identity on line 1, meters on line 2 (nothing hidden).
  # Drop from the right on line 2 only if even the meters overflow a tiny width.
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
