# GameGuard

Home parental control for one Windows user account (child account `child` on PC `ChildPC`).
Enforces play windows, a daily minute budget, and app/site blocking.

**Keep this repo private.** It documents how enforcement works.

## Files

| File | Purpose |
|---|---|
| `GameGuard.ps1` | Enforcement. Installs a SYSTEM scheduled task that runs every minute (kills apps, manages a hosts-file block, counts usage, pulls config). |
| `fgreport.ps1` | Foreground-window helper; writes `fg\fg.json` so `activeOnly` apps only count while in front. |
| `panel/panel.html` | Snapshot of the GameGuard Panel artifact (https://claude.ai/artifact/ANiVzts2TBN6hv5ohZDWwm): a form that edits rules and exports `config.json` (Copy JSON / Download). It does not push to GitHub itself; the live copy is the artifact. |
| `summarize.py` | Turns `usage.log` + `web.jsonl` into per-day `d-YYYY-MM-DD.json` summaries for the report artifact. |

Install / manage (elevated PowerShell): `.\GameGuard.ps1 -Install | -Uninstall | -Status | -SetSync "<raw url>"`.

## Data flow

```
control panel --commits--> public repo msolanoo/games (config.json only)
        |
        v  (PC pulls raw URL from sync.txt every minute)
C:\ProgramData\GameGuard\config.json  --> GameGuard.ps1 --> usage.log, web.jsonl, state.json, guard.log
        |
        v  summarize.py usage.log web.jsonl OUTDIR
report artifact (docs d-YYYY-MM-DD, meta, today)
```

The public `msolanoo/games` repo holds **only** `config.json`; the PC's `sync.txt` points at its raw URL.
So the repo copy is the source of truth for rules; the PC copy is a synced cache.

## config.json schema

- `childUser`: account name.
- `lockdown`: bool, blocks every listed app and site.
- `bonus`: `{date, minutes}` extra minutes for a date.
- `schedule`: per weekday `{minutes, windows[]}` (windows like 1:00-12:30).
- `apps[]`: `name`, `match` (process names), `paths` (globs), `mode` (`scheduled`/`always`), `activeOnly`, `limit {weekday, weekend}`.
- `sites[]`: `{domain, mode}`.

Read with `utf-8-sig`; the PC copy may have a BOM.

## Runtime data (not in repo)

`C:\ProgramData\GameGuard\`: `usage.log`, `web.jsonl`, `state.json`, `webstate.json`, `guard.log`, `config.json`, `sync.txt`. Logs contain the child's activity; do not commit them.

## TODO

- Panel exports JSON only; the 'Update GameGuard rules from panel' commits to `games` are made outside the panel. Decide whether to automate that.
- Unattended report refresh (PC push of logs, or connect the folder to the Claude app).

## Watchdog

`GameGuardWatch.ps1` runs every 5 minutes as a scheduled task under the parent's Windows account (not the child's). It checks `msolanoo/games` config.json for strange changes (huge minutes, removed apps/sites, bad windows). If found it sends an ntfy push, restores the last good rules to GitHub and the PC. The ntfy topic lives in `topic.txt` next to the script and is not in this repo.
