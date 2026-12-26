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

## Data flow (since 2026-12-26)

```
Apps Script web app (apps-script/, "Only myself") --> gameguard-config.json in the parent's Google Drive
        |
        v  (PC pulls the Drive download link from sync.txt every minute)
C:\ProgramData\GameGuard\config.json  --> GameGuard.ps1
```

Drive is the source of truth; the PC copy is a synced cache. Anyone with the link can read the file,
so keep the link off the child's account. To deploy the panel, paste `Code.gs` and `index.html` into a
script.google.com project and deploy as a web app (after any change: new version).

The earlier GitHub source (`msolanoo/games`) and the watchdog are retired. `panel/` is historical.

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

## New-program alerts

The first time a program not in `known-programs.txt` runs on the child's account, the guard sends its
name to the parent's phone through ntfy (topic in `alert-topic.txt`). Both files live only in
`C:\ProgramData\GameGuard\`. Delete `alert-topic.txt` to turn alerts off. Alerts never block anything.

