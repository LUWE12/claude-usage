# claude-usage

Track Claude Code rate-limit usage across multiple accounts without typing
`/usage` in each one.

Claude Code pipes a JSON payload to the configured **statusLine** command on
every render — and that payload (`.rate_limits.{five_hour,seven_day}.{used_percentage,resets_at}`)
is the *only* programmatic source of the official usage %/reset that `/usage`
shows. There's no `claude usage` CLI and nothing persisted on disk.

So this toolkit uses one "middle layer" status-line script that does **both**
jobs from that single payload: it renders the status line *and* saves the
numbers to disk, where a dashboard can read every account at once.

## Pieces

- **`bin/lib.sh`** — shared helpers. The bars/colors/formatters
  (`int`/`sevcol`/`human`/`fmt_dur`/`bar`/`bar_plain`) are ported verbatim from
  the rw-profile status line, so the live line and the dashboard look identical.
  Also holds `write_record` (atomic per-account JSON) and the `dash_*` renderers.
- **`bin/statusline.sh [label]`** — the middle layer. Wire it as a profile's
  `statusLine` command. It renders the rw-style line **and** persists
  `data/<label>.json`. `label` defaults to the `$CLAUDE_CONFIG_DIR` basename
  (`.claude` → `lw`, `.claude-mw` → `mw`, `.claude-rw` → `rw`).
- **`bin/dashboard.sh`** — reads `data/*.json` and renders one row per account.

## Dashboard

```sh
bin/dashboard.sh              # live, refreshes every 15s (run it in a tmux pane)
bin/dashboard.sh --once       # render one frame and exit
bin/dashboard.sh --interval 10
bin/dashboard.sh --no-color   # or set NO_COLOR=1
```

```
claude usage  ·  Wed 01:53:13

  1. lw       5h ▕░░░░░░▏   5% ↻ 3h16m   │  7d ▕█░░░░░▏   9% ↻ 4d12h  · Sun 15:02    ⟳ just now
  2. rw       5h ▕░░░░░░▏   5% ⋯stale    │  7d ▕███░░░▏  51% ⋯stale                  ⟳ just now
  3. mw       5h ▕██████▏ 100% ↻ 3h56m   │  7d ▕██░░░░▏  38% ↻ 4d20h  · Sun 22:59    ⟳ just now
```

Percentages are right-aligned to a fixed width so the `↻` reset and `·` weekday/time
columns line up across rows. The 7d weekday/time also shows on the live status line.

A window whose reset is in the **future** shows its `%` plus a countdown (7d also
appends the absolute weekday + time, e.g. `↻ 6d22h · Wed 09:00`).

**Stale data (`⋯stale`).** Claude only refreshes `rate_limits` on an API response, so a
running-but-stuck session (or one sitting idle) keeps reporting a *frozen* snapshot whose
`resets_at` has already passed. Rather than fabricate a misleading `0%`, a window with a
past reset shows its **last-known %** flagged `⋯stale`, with no countdown (the new window
is unknown until a fresh response refreshes it). A **7d** reset in the past is proof of
staleness on its own — a live weekly window always resets in the future (rw above).

**Freshest wins.** Two sessions on the *same* account (e.g. two project windows) both
write the same `data/<label>.json`. The collector won't let a stale snapshot — one whose
5h window has already reset — clobber a recently-written record that still holds a live,
future-reset window, so the dashboard tracks the freshest reading instead of flickering
between the two.

Env: `CLAUDE_USAGE_DIR` (data dir, default `<repo>/data`),
`CLAUDE_USAGE_ACCOUNTS` (accounts to always list, default `"lw rw mw"`;
any other `*.json` in the data dir is auto-discovered).

## Wiring an account

In `<CLAUDE_CONFIG_DIR>/settings.json`:

```json
"statusLine": {
  "type": "command",
  "command": "/Users/lukaswerner/dev/scripts/claude-usage/bin/statusline.sh mw",
  "refreshInterval": 10
}
```

`refreshInterval` lets the line (and the persisted reset countdown) update while
the session is idle.

## Profile gotchas (non-default `CLAUDE_CONFIG_DIR`)

The `remember` plugin hardcodes `~/.claude/projects/` for session transcripts, so
under `.claude-rw`/`.claude-mw` its autonomous saves silently no-op. After plugin
install/update, patch `<config-dir>/plugins/cache/claude-plugins-official/remember/*/`:
replace `$HOME/.claude/projects` with `${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects`
in `scripts/{post-tool-hook,save-session,session-start-hook}.sh`, and honor
`os.environ.get("CLAUDE_CONFIG_DIR")` in `pipeline/extract.py`. Symptom when
reverted: no `.remember/today-*.md`, stale `.remember/tmp/last-save.json`.

## Limitation

A record is written only while a session is **open** for that account (that's
the only time Claude Code renders the status line). The dashboard shows the
last-known numbers per account; an account with no recent session reads as
`—`. There is no way to fetch usage for a fully idle account short of replaying
an authenticated API request and reading its `anthropic-ratelimit-unified-*`
response headers.

## Tests

```sh
for t in lib dashboard statusline; do bash tests/test_$t.sh; done
```
