#!/usr/bin/env bash
# Shared helpers for the claude-usage toolkit (statusline.sh + dashboard.sh).
#
# The pure rendering helpers (int / sevcol / human / fmt_dur / barfill / bar /
# bar_plain, plus the GREY/R palette) are ported VERBATIM from the rw-profile
# statusline so the live status line and the dashboard render identically.
# write_record + the dash_* helpers are the new "collector + dashboard" half.
#
# This file only defines functions/vars — sourcing it has no side effects.

# ── palette (bar / dash_meter rely on GREY + R) ──────────────────────────────
GREY=$'\033[90m'; R=$'\033[0m'

# ── pure render helpers (verbatim from the rw statusline) ────────────────────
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

# ── account label from a CLAUDE_CONFIG_DIR (.claude -> lw, .claude-mw -> mw) ──
usage_label_from_dir() {
  local d="${1:-}"; d="${d%/}"; local b="${d##*/}"
  case "$b" in
    ""|.claude) printf 'lw' ;;
    .claude-*)  printf '%s' "${b#.claude-}" ;;
    *)          printf 'lw' ;;
  esac
}

# ── persistence: one JSON record per account, written atomically ─────────────
_num_or_null() { case "${1:-}" in ""|-1) printf 'null' ;; *) printf '%s' "$(int "$1")" ;; esac; }

# atomic_write FILE CONTENT -> write CONTENT (+ newline) to FILE via temp + mv,
# creating the parent dir. Returns 1 on failure without emitting noise. Shared by
# write_record and statusline.sh so the persist path is identical.
atomic_write() {
  local f="$1" content="$2" d tmp
  d="$(dirname "$f")"; mkdir -p "$d" 2>/dev/null || true
  tmp="$d/.$(basename "$f").$$.tmp"
  if printf '%s\n' "$content" >"$tmp" 2>/dev/null; then
    mv -f "$tmp" "$f" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
  else
    rm -f "$tmp" 2>/dev/null; return 1
  fi
}

# write_record DATADIR LABEL NOW FH_PCT FH_RESET SD_PCT SD_RESET [CTX_USED CTX_LIMIT CTX_PCT]
# Writes DATADIR/LABEL.json atomically (temp + mv). -1 / empty numeric fields
# become JSON null so the dashboard can render them as "no data". Returns 1 on
# any failure (missing jq, bad write) without emitting noise.
write_record() {
  local dd="$1" label="$2" now="$3" fhp="$4" fhr="$5" sdp="$6" sdr="$7" cu="${8:-}" cl="${9:-}" cp="${10:-}"
  command -v jq >/dev/null 2>&1 || return 1
  local json
  json="$(jq -cn \
    --arg     label "$label" \
    --argjson now   "$(int "$now")" \
    --argjson fhp   "$(_num_or_null "$fhp")" \
    --argjson fhr   "$(_num_or_null "$fhr")" \
    --argjson sdp   "$(_num_or_null "$sdp")" \
    --argjson sdr   "$(_num_or_null "$sdr")" \
    --argjson cu    "$(_num_or_null "$cu")" \
    --argjson cl    "$(_num_or_null "$cl")" \
    --argjson cp    "$(_num_or_null "$cp")" \
    '{label:$label, updated_at:$now,
      five_hour:{used_percentage:$fhp, resets_at:$fhr},
      seven_day:{used_percentage:$sdp, resets_at:$sdr},
      context_window:{used:$cu, limit:$cl, used_percentage:$cp}}' 2>/dev/null)"
  [ -z "$json" ] && return 1
  atomic_write "$dd/$label.json" "$json"
}

# should_persist EXISTING_JSON INCOMING_5H_RESET NOW [STALE_TTL=90] -> exit 0 (write) / 1 (skip).
# Guards data/<label>.json against a stale snapshot clobbering a fresher one when two
# sessions share an account (both write the same file). Skip the write ONLY when the
# existing record is still being actively maintained (updated within STALE_TTL) AND
# reflects a LATER 5h window than the incoming snapshot. A null/absent incoming reset
# (e.g. a payload with no rate_limits, or malformed input) counts as oldest, so it can
# never overwrite real data. Existing record missing/old/unparseable -> always write.
should_persist() {
  local ej="${1:-}" inc now ttl eupd ereset age
  inc="$(int "${2:-0}")"; now="$(int "${3:-0}")"; ttl="$(int "${4:-90}")"
  [ -n "$ej" ] || return 0
  command -v jq >/dev/null 2>&1 || return 0
  IFS=$'\t' read -r eupd ereset < <(printf '%s' "$ej" | jq -r '[.updated_at//-1, .five_hour.resets_at//-1] | @tsv' 2>/dev/null)
  eupd="$(int "$eupd")"; ereset="$(int "$ereset")"
  age=$(( now - eupd )); [ "$age" -lt 0 ] && age=0
  [ "$eupd" -gt 0 ] && [ "$age" -le "$ttl" ] && [ "$ereset" -gt "$inc" ] && return 1
  return 0
}

# ── visible-width padding (so dashboard columns line up under colored bars) ──
# Strip ESC[…m color sequences in pure bash (no sed), so ${#…} measures display
# columns rather than ANSI bytes.
_strip_ansi() {
  local s="${1:-}" out="" esc=$'\033'
  while [ -n "$s" ] && [ "$s" != "${s#*${esc}[}" ]; do
    out="${out}${s%%${esc}[*}"   # text before the next ESC[
    s="${s#*${esc}[}"            # drop through ESC[
    s="${s#*m}"                  # drop the sequence body up to its 'm'
  done
  printf '%s%s' "$out" "$s"
}

# pad_visible STR WIDTH -> STR right-padded with spaces to WIDTH *visible* columns
# (ANSI color codes don't count). No-op if STR is already at least that wide.
pad_visible() {
  local s="${1:-}" w="${2:-0}" plain n
  plain="$(_strip_ansi "$s")"; n=$(( w - ${#plain} ))
  if [ "$n" -le 0 ]; then printf '%s' "$s"; else printf '%s%*s' "$s" "$n" ""; fi
}

# ── dashboard rendering (shares the bars/colors above for a consistent look) ──

# prof_color LABEL -> ANSI color for the account name (mirrors the rw statusline's
# per-profile palette; the default profile is blue here, not "lw").
prof_color() { case "${1:-}" in
  lw)         printf '\033[1;34m' ;;   # blue (default / personal profile)
  rw)         printf '\033[1;32m' ;;   # green
  mw)         printf '\033[1;35m' ;;   # magenta
  *)          printf '\033[1;37m' ;;   # white (any other profile)
esac; }

# dash_age NOW UPDATED -> "just now" | "42s ago" | "5m ago" | "2h3m ago" | "—"
dash_age() {
  local now upd age; now="$(int "${1:-0}")"; upd="${2:-}"
  case "$upd" in ""|null) printf '—'; return ;; esac
  upd="$(int "$upd")"; [ "$upd" -le 0 ] && { printf '—'; return; }
  age=$(( now - upd )); [ "$age" -lt 0 ] && age=0
  if   [ "$age" -le 10 ]; then printf 'just now'
  elif [ "$age" -lt 60 ]; then printf '%ds ago' "$age"
  else                         printf '%s ago' "$(fmt_dur "$age")"; fi
}

# next_weekly RESET NOW -> next scheduled weekly reset >= NOW. The weekly window
# resets on a fixed 7-day cadence, so a stale RESET in the past is rolled forward
# in whole-week steps (preserving weekday + time of day). Future/invalid -> as-is.
next_weekly() {
  local r n; r="$(int "${1:-0}")"; n="$(int "${2:-0}")"
  if [ "$r" -gt 0 ] && [ "$r" -le "$n" ]; then
    local weeks=$(( (n - r) / 604800 + 1 )); r=$(( r + weeks * 604800 ))
  fi
  printf '%s' "$r"
}

# fmt_reset_clock EPOCH -> "Wed 09:00" in local time (weekday + HH:MM); "" if invalid.
fmt_reset_clock() {
  local e; e="$(int "${1:-0}")"; [ "$e" -gt 0 ] || { printf ''; return; }
  date -r "$e" '+%a %H:%M' 2>/dev/null || date -d "@$e" '+%a %H:%M' 2>/dev/null || printf ''
}

# dash_meter LABEL PCT RESET NOW [USE_COLOR=1] [WEEKLY=0] -> e.g.
#   5h: "5h ▕██░░░░▏ 25% ↻ 1h1m"        7d: "7d ▕███░░░▏ 53% ↻ 4d15h · Wed 09:00"
# A resets_at in the FUTURE renders pct + countdown (7d also appends the absolute
# weekday/time). A resets_at in the PAST means the snapshot is STALE: Claude only
# refreshes rate_limits on an API response, so a running/stuck (or recently closed)
# session keeps reporting the frozen, already-expired window. We then show the
# LAST-KNOWN % flagged "⋯stale" — never a fabricated 0% — and drop the countdown (the
# new window is unknown until a fresh response). A missing pct renders "—".
dash_meter() {
  local lbl="$1" pct="${2:-}" reset="${3:-}" now="$4" uc="${5:-1}" weekly="${6:-0}" rs="" clock="" delta stale=0 out cd
  case "$reset" in ""|null|-1) reset="" ;; esac
  if [ -n "$reset" ] && [ "$(int "$reset")" -gt 0 ] 2>/dev/null; then
    if [ "$(int "$reset")" -le "$(int "$now")" ]; then
      stale=1                                            # window already reset -> frozen/old snapshot, not a real 0%
    else
      delta=$(( $(int "$reset") - $(int "$now") )); [ "$delta" -gt 0 ] && rs="$(fmt_dur "$delta")"
      [ "$weekly" = 1 ] && clock="$(fmt_reset_clock "$reset")"
    fi
  fi
  # Fixed-width fields so dashboard columns line up: pct right-aligned to 3 digits,
  # and (for the weekly window, where a date follows) the countdown padded to 6.
  cd="$rs"; [ "$weekly" = 1 ] && [ -n "$rs" ] && cd="$(printf '%-6s' "$rs")"
  case "$pct" in
    ""|null|-1)
      if [ "$uc" = 1 ]; then out="${GREY}${lbl}${R} ${GREY}—${R}"; else out="${lbl} —"; fi ;;
    *)
      if [ "$(int "$pct")" -ge 0 ] 2>/dev/null; then
        local pctf; pctf="$(printf '%3d' "$(int "$pct")")%"
        if [ "$uc" = 1 ]; then
          out="${GREY}${lbl}${R} $(bar "$pct" 6) $(sevcol "$pct")${pctf}${R}"
          if [ "$stale" = 1 ]; then out="${out} ${GREY}⋯stale${R}"
          else
            [ -n "$rs" ]    && out="${out} ${GREY}↻ ${cd}${R}"
            [ -n "$clock" ] && out="${out} ${GREY}· ${clock}${R}"
          fi
        else
          out="${lbl} $(bar_plain "$pct" 6) ${pctf}"
          if [ "$stale" = 1 ]; then out="${out} ⋯stale"
          else
            [ -n "$rs" ]    && out="${out} ↻ ${cd}"
            [ -n "$clock" ] && out="${out} · ${clock}"
          fi
        fi
      elif [ "$uc" = 1 ]; then out="${GREY}${lbl}${R} ${GREY}—${R}"
      else out="${lbl} —"; fi ;;
  esac
  printf '%s' "$out"
}

# dash_row LABEL JSON NOW [USE_COLOR=1] -> one full dashboard line for an account.
# JSON may be empty (missing record) -> meters render as "—".
dash_row() {
  local label="$1" json="${2:-}" now="$3" uc="${4:-1}"
  local upd=-1 fhp=-1 fhr=-1 sdp=-1 sdr=-1
  if [ -n "$json" ] && command -v jq >/dev/null 2>&1; then
    IFS=$'\t' read -r upd fhp fhr sdp sdr < <(printf '%s' "$json" | jq -r \
      '[.updated_at//-1, .five_hour.used_percentage//-1, .five_hour.resets_at//-1, .seven_day.used_percentage//-1, .seven_day.resets_at//-1] | @tsv' 2>/dev/null)
  fi
  local lblseg div agg m5 m7 age
  # pad each meter to a fixed visible width so the divider + 7d + age columns
  # line up across rows. 7d is weekly (rolls a stale reset forward) and carries an
  # absolute weekday/time, so it gets a wider column than 5h.
  m5="$(pad_visible "$(dash_meter 5h "$fhp" "$fhr" "$now" "$uc")" 25)"
  m7="$(pad_visible "$(dash_meter 7d "$sdp" "$sdr" "$now" "$uc" 1)" 38)"
  age="$(dash_age "$now" "$upd")"
  if [ "$uc" = 1 ]; then
    lblseg="$(prof_color "$label")$(printf '%-7s' "$label")${R}"; div="${GREY}│${R}"; agg="${GREY}⟳ ${age}${R}"
  else
    lblseg="$(printf '%-7s' "$label")"; div="│"; agg="⟳ ${age}"
  fi
  printf '%s  %s  %s  %s   %s' "$lblseg" "$m5" "$div" "$m7" "$agg"
}
