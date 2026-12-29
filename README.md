# GameGuard

[![CI](https://github.com/msolanoo/gameguard/actions/workflows/ci.yml/badge.svg)](https://github.com/msolanoo/gameguard/actions/workflows/ci.yml)

Parental control for gaming time on a Windows PC, built from a PowerShell script and a free Google Apps Script panel.

## Why

Parents who want some control over gaming time often find that the options are either expensive or easy to bypass. GameGuard aims to give that control at no license cost, with enforcement that a standard (non-admin) child account cannot simply close.

The goals:

- **Discipline:** clear play hours and a daily time budget that apply the same way every day.
- **Flexibility:** different rules per weekday, extra minutes when earned, and instant lockdown when needed.
- **Peace of mind:** the rules enforce themselves, so parents don't have to watch the clock or argue about it.

![The GameGuard parent panel](docs/panel.png)

## What it does

| Feature | Behavior |
|---|---|
| Play windows | Games run only during the hours set for each day. |
| Daily budget | A shared number of minutes for games, counted only while one is running. |
| Per-app limits | An app can have its own daily minutes. It then ignores the play windows and the shared budget. |
| Always blocked | Listed apps and sites never open. |
| Website blocking | Scheduled sites are blocked outside play windows. |
| Extra time | Adds minutes for today only, with separate amounts for gaming and browsers. Does not override lockdown or "always" apps. |
| Lockdown | Blocks every listed app and site until switched off. |
| Warnings | The child gets a pop-up 10, 5 and 1 minute before time ends. |
| New-program alerts | Optional phone notification when an unknown program runs. |
| Activity log | Records apps used and web pages visited on the child's account. |
| Steps gate (optional) | No scheduled game time until a daily step goal is reached. |

## How it works

```
Parent (phone or PC)
   |  GameGuard Panel (Apps Script web app, parent's Google account only)
   v
gameguard-config.json in the parent's Google Drive
   |  the PC downloads it every minute
   v
C:\ProgramData\GameGuard\config.json  -->  GameGuard.ps1 (runs as SYSTEM, every minute)
```

Each minute the script:

1. Pulls the latest rules. If the download fails, it keeps using the last copy.
2. Updates the blocked sites in the Windows `hosts` file.
3. Closes any listed app that isn't allowed right now.
4. Counts the time used and shows warnings.
5. Logs activity and sends new-program alerts.

A small helper in the child's session reports which window is in front, so apps marked `activeOnly` (such as web browsers) only use up time while in use.

## Requirements

- Windows 10 or 11.
- A parent **administrator** account.
- A separate **standard** account for the child. This is essential: an administrator can remove GameGuard.
- A Google account for the parent.

## Setup

### 1. Deploy the panel

1. Go to [script.google.com](https://script.google.com) and create a new project.
2. Paste in `apps-script/Code.gs`.
3. Add an HTML file named `index` and paste in `apps-script/index.html`.
4. Deploy as a **web app**: *Execute as* **Me**, *Who has access* **Only myself**.
5. Open the web app and approve the Drive permission.
6. Enter the child's Windows username, set the schedule, apps and sites, and press **Save to PC**.
7. Copy the link shown under **Rules file**.

After changing the script later, deploy a **new version**.

### 2. Install on the child's PC

Sign in as the administrator, download `GameGuard.ps1`, open **PowerShell as Administrator** in that folder and run:

```powershell
Unblock-File .\GameGuard.ps1
powershell -ExecutionPolicy Bypass -File .\GameGuard.ps1 -Install
powershell -ExecutionPolicy Bypass -File .\GameGuard.ps1 -SetSync "<link from step 7>"
```

Installing creates a scheduled task, restricts `C:\ProgramData\GameGuard` to administrators, and turns off DNS-over-HTTPS in Edge, Chrome and Firefox so site blocking works.

### 3. Verify

Wait a minute or two, then run:

```powershell
powershell -ExecutionPolicy Bypass -File C:\ProgramData\GameGuard\GameGuard.ps1 -Status
```

Then sign in as the child and try a blocked app.

### 4. Optional: phone alerts

1. Install the [ntfy](https://ntfy.sh) app and subscribe to a long, random channel name.
2. On the PC, as administrator, put that name in `C:\ProgramData\GameGuard\alert-topic.txt` and create an empty `known-programs.txt` in the same folder. Expect one initial alert listing what is already running.
3. In the panel, press **Load new programs** and save the same channel name.

Delete `alert-topic.txt` to turn alerts off.

### Uninstall

```powershell
powershell -ExecutionPolicy Bypass -File C:\ProgramData\GameGuard\GameGuard.ps1 -Uninstall
```

This removes the task and site blocks. Files and logs stay in the folder, and the browser DNS settings stay off.

## Rules file

| Key | Meaning |
|---|---|
| `childUser` | Child's Windows username. |
| `lockdown` | `true` blocks every listed app and site. |
| `bonus` | `{date, minutes, browser}`: extra gaming and browser time for one day. |
| `schedule` | Per weekday: `{minutes, windows[]}`, for example `"17:00-18:30"`. |
| `apps[]` | `name`, `match` (process names), `paths` (patterns), `mode` (`scheduled` or `always`), `activeOnly`, `limit {weekday, weekend}`. |
| `sites[]` | `{domain, mode}`. |
| `steps` | Optional: `{goal, topic, waive}`. Your phone posts the step count to the ntfy `topic`. Set it by editing the JSON. |

## Privacy and security

- Anyone with the rules link can **read** the rules. Only you can change them. Keep the link off the child's account.
- Anyone who knows an ntfy channel name can read and post to it. Use a long, random one.
- Logs hold the child's activity and stay on the PC. Don't share or commit them.
- Tell your child what is monitored. Clear rules work better than secret ones.

## Limitations

- Works on one Windows account on one PC. Phones, consoles and other computers aren't covered.
- Private or incognito browsing is not logged.
- Site blocking uses the `hosts` file, so a VPN or proxy can get around it. Block those apps if needed.
- A new or renamed game is only blocked if it matches a listed name or folder. New-program alerts help catch these.

## Files

| File | Purpose |
|---|---|
| `GameGuard.ps1` | Enforcement and installer. |
| `apps-script/` | The parent's control panel. |
| `fgreport.ps1` | Foreground-window helper (the installed script writes its own copy). |
| `summarize.py` | Turns the logs into per-day summaries. |
| `panel/` | Earlier version of the panel, kept for reference. |

## Development

Run the checks locally (the same ones run on every push):

```powershell
python -m unittest discover -s tests -v
powershell -ExecutionPolicy Bypass -File tests\check_scripts.ps1
node tests/check_panel.js
```

## Security

See [SECURITY.md](SECURITY.md).

## License

[MIT](LICENSE)

## Usage report

The guard publishes today's time used and left to `<alert topic>-status` on ntfy.sh, and the panel shows it under
"His PC today". Anyone who knows the alert topic can read it, so keep the topic private.

