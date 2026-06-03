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
  2. rw       5h ▕░░░░░░▏   0%           │  7d ▕░░░░░░▏   0% ↻ 6d22h  · Wed 00:59    ⟳ just now
  3. mw       5h ▕██████▏ 100% ↻ 3h56m   │  7d ▕██░░░░▏  38% ↻ 4d20h  · Sun 22:59    ⟳ just now
```

Percentages are right-aligned to a fixed width so the `↻` reset and `·` weekday/time
columns line up across rows. The 7d weekday/time also shows on the live status line.

The two windows reset differently. **5h** is anchored to your first message, so once it
rolls over (an idle session, like rw above) it shows `0%` with no countdown — there's no
next reset until you send a message. **7d** resets on a fixed weekly cadence, so a stale
reset is rolled forward to the next one and always shown as a countdown **plus** the
absolute weekday + time (local), e.g. `↻ 6d22h · Wed 09:00`.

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
