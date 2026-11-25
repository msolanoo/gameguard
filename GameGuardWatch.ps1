# GameGuard watchdog. Runs every 5 minutes under Mario's account (NOT the child's, NOT SYSTEM).
# Checks the rules in msolanoo/games config.json for strange changes (huge minutes, removed apps or sites, bad windows).
# Clean  -> remembers them as "last good" and makes sure the PC copy matches.
# Strange -> push alert (ntfy), restore last good rules to GitHub and the PC, and tell you what was wrong.
param([string]$TestFile, [switch]$DryRun)
$ErrorActionPreference = 'Stop'
$Root   = Split-Path -Parent $MyInvocation.MyCommand.Path
$Clone  = Join-Path $Root 'games'
$GoodFile = Join-Path $Root 'lastgood.json'
$SigFile = Join-Path $Root 'lastalert.txt'
$LogF   = Join-Path $Root 'watch.log'
$PcCfg  = 'C:\ProgramData\GameGuard\config.json'
$Topic  = (Get-Content (Join-Path $Root 'topic.txt') -Raw).Trim()

# Limits that count as strange. Raise them here if you really need more.
$MaxDayMinutes = 360
$MaxBonus      = 240
$MaxAppMinutes = 480

function Log([string]$m) {
    try {
        if ((Test-Path $LogF) -and (Get-Item $LogF).Length -gt 200000) { Move-Item $LogF "$LogF.old" -Force }
        Add-Content -Path $LogF -Value ((Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + ' ' + $m)
    } catch { }
}
function Notify([string]$title, [string]$msg) {
    if ($DryRun) { Log "DRY notify: $title | $msg"; return }
    try {
        Invoke-RestMethod -Uri "https://ntfy.sh/$Topic" -Method Post -Body $msg -Headers @{ Title = $title; Priority = 'high'; Tags = 'warning' } -TimeoutSec 15 | Out-Null
    } catch { Log ('notify failed: ' + $_.Exception.Message) }
}
function Read-Cfg([string]$text) { return ($text.TrimStart([char]0xFEFF) | ConvertFrom-Json) }
function Norm($o) { return ($o | ConvertTo-Json -Depth 30 -Compress) }

function Check-Config($cfg, $good) {
    $p = New-Object System.Collections.ArrayList
    if (-not $cfg.childUser) { [void]$p.Add('childUser is empty') }
    elseif ($good -and $good.childUser -and $cfg.childUser -ne $good.childUser) { [void]$p.Add("childUser changed to $($cfg.childUser)") }
    foreach ($d in 'mon','tue','wed','thu','fri','sat','sun') {
        $s = $cfg.schedule.$d
        if (-not $s) { [void]$p.Add("$d schedule is missing"); continue }
        if ([int]$s.minutes -lt 0 -or [int]$s.minutes -gt $MaxDayMinutes) { [void]$p.Add("$d daily minutes = $($s.minutes)") }
        foreach ($w in @($s.windows)) {
            if ($w -notmatch '^\d\d:\d\d-\d\d:\d\d$') { [void]$p.Add("$d window '$w' is malformed"); continue }
            $a, $b = $w -split '-'
            if ([timespan]$b -le [timespan]$a) { [void]$p.Add("$d window '$w' ends before it starts") }
        }
    }
    if ($cfg.bonus -and [int]$cfg.bonus.minutes -gt $MaxBonus) { [void]$p.Add("bonus = $($cfg.bonus.minutes) min") }
    foreach ($a in @($cfg.apps)) {
        if ($a.limit) {
            foreach ($prop in $a.limit.PSObject.Properties) {
                if ($prop.Value -ne $null -and [int]$prop.Value -gt $MaxAppMinutes) { [void]$p.Add("$($a.name) $($prop.Name) limit = $($prop.Value) min") }
            }
        }
    }
    if ($good) {
        $have = @($cfg.apps | ForEach-Object { $_.name })
        $gone = @($good.apps | ForEach-Object { $_.name } | Where-Object { $have -notcontains $_ })
        if ($gone.Count) { [void]$p.Add('apps removed: ' + ($gone -join ', ')) }
        $haveS = @($cfg.sites | ForEach-Object { $_.domain })
        $goneS = @($good.sites | ForEach-Object { $_.domain } | Where-Object { $haveS -notcontains $_ })
        if ($goneS.Count) { [void]$p.Add('sites removed: ' + ($goneS -join ', ')) }
    }
    return ,$p
}

# --- test mode: check a file against last good, no side effects ---
if ($TestFile) {
    $good = if (Test-Path $GoodFile) { Read-Cfg (Get-Content $GoodFile -Raw -Encoding UTF8) } else { $null }
    $r = Check-Config (Read-Cfg (Get-Content $TestFile -Raw -Encoding UTF8)) $good
    if ($r.Count) { "STRANGE ($($r.Count)):"; $r | ForEach-Object { " - $_" } } else { 'clean' }
    return
}

try {
    if (-not (Test-Path (Join-Path $Clone '.git'))) { git clone -q https://github.com/msolanoo/games.git $Clone 2>&1 | Out-Null }
    git -C $Clone fetch -q origin 2>&1 | Out-Null
    git -C $Clone reset -q --hard origin/main 2>&1 | Out-Null
    $repoPath = Join-Path $Clone 'config.json'
    $repoText = [IO.File]::ReadAllText($repoPath).TrimStart([char]0xFEFF)
    $who = (git -C $Clone log -1 --format='%h %an %ad' --date=format:'%m-%d %H:%M' 2>$null)

    $cfg = $null; $issues = $null
    try { $cfg = Read-Cfg $repoText } catch { $issues = @('config.json is not valid JSON') }
    $good = if (Test-Path $GoodFile) { Read-Cfg (Get-Content $GoodFile -Raw -Encoding UTF8) } else { $null }
    if (-not $issues) { $issues = Check-Config $cfg $good }

    if ($issues.Count -eq 0) {
        if (-not $good -or (Norm $good) -ne (Norm $cfg)) { [IO.File]::WriteAllText($GoodFile, $repoText, (New-Object Text.UTF8Encoding($false))); Log "new last-good ($who)" }
        # keep the PC copy equal to the repo (the guard can re-read a stale cached copy for ~5 min)
        $pc = $null; try { $pc = Read-Cfg ([IO.File]::ReadAllText($PcCfg)) } catch { }
        if (-not $pc -or (Norm $pc) -ne (Norm $cfg)) {
            [IO.File]::WriteAllText($PcCfg, $repoText, (New-Object Text.UTF8Encoding($false))); Log 'PC config re-synced from repo'
        }
        if (Test-Path $SigFile) { Remove-Item $SigFile -Force }
        return
    }

    # ---- strange change ----
    $summary = ($issues -join '; ')
    Log "STRANGE ($who): $summary"
    if (-not $good) { Notify 'GameGuard: strange rules, no backup' "Found: $summary. No last-good copy to restore." ; return }

    $restored = $false
    try {
        [IO.File]::WriteAllText($repoPath, (Get-Content $GoodFile -Raw -Encoding UTF8).TrimStart([char]0xFEFF), (New-Object Text.UTF8Encoding($false)))
        git -C $Clone -c user.name='GameGuard Watchdog' -c user.email='noreply@localhost' commit -q -am "Watchdog: restore last good rules ($summary)" 2>&1 | Out-Null
        git -C $Clone push -q 2>&1 | Out-Null
        if ($LASTEXITCODE -eq 0) { $restored = $true }
    } catch { Log ('restore to GitHub failed: ' + $_.Exception.Message) }
    $pcDone = $false
    try { [IO.File]::WriteAllText($PcCfg, (Get-Content $GoodFile -Raw -Encoding UTF8).TrimStart([char]0xFEFF), (New-Object Text.UTF8Encoding($false))); $pcDone = $true } catch { Log ('restore to PC failed: ' + $_.Exception.Message) }

    $key = (Norm $issues)
    $last = if (Test-Path $SigFile) { Get-Content $SigFile -Raw } else { '' }
    if ($last.Trim() -ne $key -or -not $restored) {
        Set-Content -Path $SigFile -Value $key
        $res = "GitHub restored: $restored. PC restored: $pcDone."
        Notify 'GameGuard: strange rule change' "Last change $who. Found: $summary. $res"
    }
} catch {
    Log ('watchdog error: ' + $_.Exception.Message)
}

