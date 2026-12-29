<#
GameGuard v4 - home parental control for ONE Windows user account.
Controls play hours, a daily time budget, specific apps and specific websites.
Rules live in C:\ProgramData\GameGuard\config.json (edit it with the GameGuard control panel page).

  .\GameGuard.ps1 -Install     run once, PowerShell as Administrator
  .\GameGuard.ps1 -Uninstall   remove the scheduled task and the hosts-file block
  .\GameGuard.ps1 -Status      show today's usage (Administrator)
  .\GameGuard.ps1 -SetSync "<raw url>"   pull config.json from that URL every minute ("" turns it off)

Every minute a SYSTEM scheduled task (a standard user cannot stop or edit it):
  1. Apps   - "always" apps are killed. "scheduled" apps are allowed only inside a play window,
              while the daily budget lasts; each minute one runs is counted.
  2. Sites  - "always" domains are blocked. "scheduled" domains are blocked outside play windows
              (hosts file, managed block only). Site time is not counted against the budget.
  3. Lockdown - blocks every listed app and site until switched off.
#>
param([switch]$Install, [switch]$Uninstall, [switch]$Run, [switch]$Status, [string]$SetSync)

$Dir    = Join-Path $env:ProgramData 'GameGuard'
$Cfg    = Join-Path $Dir 'config.json'
$State  = Join-Path $Dir 'state.json'
$Log    = Join-Path $Dir 'guard.log'
$Hosts  = Join-Path $env:SystemRoot 'System32\drivers\etc\hosts'
$Task   = 'GameGuard'
$HBegin = '# GAMEGUARD BEGIN'
$HEnd   = '# GAMEGUARD END'

$DefaultConfigJson = @'
{
  "childUser": "SON_USERNAME",
  "lockdown": false,
  "bonus": { "date": "", "minutes": 0 },
  "schedule": {
    "mon": { "windows": ["13:00-23:59"], "minutes": 240 },
    "tue": { "windows": ["13:00-23:59"], "minutes": 240 },
    "thu": { "windows": ["13:00-23:59"], "minutes": 240 },
    "fri": { "windows": ["13:00-23:59"], "minutes": 240 },
    "sat": { "windows": ["13:00-23:59"], "minutes": 240 },
    "sun": { "windows": ["13:00-23:59"], "minutes": 240 }
  },
  "apps": [
    { "name": "Epic Games", "match": ["epicgameslauncher", "epicwebhelper"], "paths": ["*\\Epic Games\\*"], "mode": "scheduled" },
    { "name": "Battle.net / Blizzard", "match": ["battle.net"], "paths": ["*\\Battle.net\\*", "*\\Blizzard Entertainment\\*"], "mode": "scheduled" },
    { "name": "Minecraft", "match": ["minecraftlauncher", "minecraft"], "paths": ["*\\.minecraft\\*"], "mode": "scheduled" },
    { "name": "EA / Ubisoft / GOG", "match": ["eadesktop", "origin", "ubisoftconnect", "upc", "galaxyclient"], "paths": ["*\\EA Games\\*", "*\\Ubisoft\\*", "*\\GOG Galaxy\\Games\\*"], "mode": "scheduled" },
    { "name": "Xbox app games", "match": ["xboxpcapp"], "paths": ["*\\XboxGames\\*"], "mode": "scheduled" }
  ],
  "sites": [
    { "domain": "epicgames.com", "mode": "scheduled" },
    { "domain": "fortnite.com", "mode": "scheduled" },
    { "domain": "poki.com", "mode": "scheduled" },
    { "domain": "crazygames.com", "mode": "scheduled" },
    { "domain": "miniclip.com", "mode": "scheduled" },
    { "domain": "y8.com", "mode": "scheduled" },
    { "domain": "kongregate.com", "mode": "scheduled" },
    { "domain": "itch.io", "mode": "scheduled" }
  ]
}
'@

function Write-GuardLog($msg) {
    if ((Test-Path $Log) -and ((Get-Item $Log).Length -gt 1MB)) { Move-Item $Log "$Log.old" -Force }
    Add-Content -Path $Log -Value ('{0:yyyy-MM-dd HH:mm:ss} {1}' -f (Get-Date), $msg)
}

function Update-HostsBlock([string[]]$domains) {
    $norm = @($domains | ForEach-Object { ($_ + '').Trim().ToLower() -replace '^www\.', '' } |
        Where-Object { $_ -match '^[a-z0-9][a-z0-9.-]*\.[a-z]{2,}$' } | Sort-Object -Unique)
    $raw = Get-Content -Path $Hosts -Raw -ErrorAction SilentlyContinue
    if (-not $raw) { $raw = '' }
    $pattern = '(?s)\r?\n?' + [regex]::Escape($HBegin) + '.*?' + [regex]::Escape($HEnd) + '\r?\n?'
    $clean = ([regex]::Replace($raw, $pattern, "`r`n")).TrimEnd()
    if ($norm.Count -gt 0) {
        $lines = foreach ($d in $norm) { "0.0.0.0 $d"; "0.0.0.0 www.$d" }
        $new = $clean + "`r`n" + $HBegin + "`r`n" + ($lines -join "`r`n") + "`r`n" + $HEnd + "`r`n"
    }
    else { $new = $clean + "`r`n" }
    if ($new.TrimEnd() -ne $raw.TrimEnd()) {
        Set-Content -Path $Hosts -Value $new -Encoding ASCII -NoNewline
        ipconfig /flushdns | Out-Null
        Write-GuardLog ("hosts updated: {0} domains blocked" -f $norm.Count)
    }
}

# ---------------------------------------------------------------------------------------------
# Activity log (v4): what the child's account ran, and which web pages it opened.
#   usage.log  - one line per app per minute:  yyyy-MM-dd HH:mm|app|flag   (T tracked, - other, K blocked this minute)
#   web.jsonl  - one JSON object per page visit read from Chrome / Edge / Firefox history
# Files are readable by SYSTEM and Administrators only. Nothing leaves the PC by itself.
# Private / InPrivate / Incognito windows are not stored by the browsers, so they never appear here.
# ---------------------------------------------------------------------------------------------
$UsageLog = Join-Path $Dir 'usage.log'
$WebLog   = Join-Path $Dir 'web.jsonl'
$WebState = Join-Path $Dir 'webstate.json'
$SqliteLib = if ($env:GG_SQLITE_LIB) { $env:GG_SQLITE_LIB } else { 'winsqlite3.dll' }

# Background / system processes that would otherwise show up as "apps" all day.
$NoiseApps = @('svchost','runtimebroker','sihost','ctfmon','explorer','searchhost','searchapp','searchindexer',
    'startmenuexperiencehost','shellexperiencehost','textinputhost','taskhostw','fontdrvhost','conhost',
    'backgroundtaskhost','applicationframehost','securityhealthsystray','msedgewebview2','widgets','widgetservice',
    'dllhost','smartscreen','phoneexperiencehost','lockapp','useroobebroker','systemsettings','crossdeviceservice',
    'crossdeviceresume','dwm','winlogon','csrss','wininit','services','lsass','spoolsv','audiodg','wlanext',
    'unsecapp','wmiprvse','sppsvc','msiexec','ngciso','ngcsvc','sgrmbroker','securityhealthservice','memcompression',
    'registry','system','idle','secure system','ssuhost','comppkgsrv','usocoreworker','mousocoreworker',
    'powershell','pwsh','cmd','wsl','wslhost','wslservice','vmmemwsl','vmmem','vmwp','vmcompute','hvsimgr')

function JP { $r = $args[0]; for ($i = 1; $i -lt $args.Count; $i++) { $r = Join-Path $r $args[$i] }; $r }

function Limit-Text([string]$s, [int]$n) {
    if ($null -eq $s) { return '' }
    $s = $s -replace '[\r\n\t]+', ' '
    if ($s.Length -gt $n) { return $s.Substring(0, $n) }
    return $s
}

# ---- new-program alerts ----
# The first time a program the guard has never seen runs on the child's account, send its name to the
# parent's phone (ntfy). On only when alert-topic.txt and known-programs.txt exist. Alerts, never blocks.
function Send-NewProgramAlerts($procs, $c) {
    $topicFile = Join-Path $Dir 'alert-topic.txt'
    $knownFile = Join-Path $Dir 'known-programs.txt'
    if (-not (Test-Path $topicFile) -or -not (Test-Path $knownFile)) { return }
    $known = @{}; foreach ($n in Get-Content $knownFile) { $known[$n.ToLower()] = $true }
    $names = @(); $lines = @()
    foreach ($p in $procs) {
        $name = [string]$p.ProcessName
        if (-not $name -or $known[$name.ToLower()] -or $names -contains $name) { continue }
        if ($name -in $NoiseApps -or $name -match 'crash' -or ($p.Path -and $p.Path -like "$env:windir\*")) { continue }
        # Windows sometimes withholds a system program's path; skip it if System32 has a program of that name.
        if (-not $p.Path -and (Test-Path -LiteralPath "$env:windir\System32\$name.exe")) { continue }
        $byName = $false; $byPath = $null
        foreach ($app in @($c.apps)) {
            if (@($app.match) -contains $name.ToLower()) { $byName = $true; break }
            if ($p.Path) { foreach ($pat in @($app.paths)) { if ($p.Path -like $pat) { $byPath = $app.name; break } } }
            if ($byPath) { break }
        }
        if ($byName) { continue }
        $names += $name
        if (-not $byPath) {
            $desc = ''; try { if ($p.Path) { $desc = [string][Diagnostics.FileVersionInfo]::GetVersionInfo($p.Path).FileDescription } } catch { }
            Add-NewProgram $name $desc
        }
        $lines += $name + $(if ($byPath) { " (covered by $byPath)" } else { ' (NOT in your rules)' })
    }
    if (-not $names.Count) { return }
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $topic = (Get-Content $topicFile -Raw).Trim()
    Invoke-RestMethod -Method Post -Uri "https://ntfy.sh/$topic" -Headers @{ Title = 'GameGuard: new program' } -Body ($lines -join "`n") -TimeoutSec 10 | Out-Null
    Add-Content -Path $knownFile -Value $names     # only after the alert went out, so a failed send is retried
    Write-GuardLog ('new program alert: ' + ($lines -join '; '))
}

# The panel's "new programs" list. Kept in new-programs.json and published to a second ntfy topic
# (<topic>-list, not the one the phone follows) when it changes and every 6 hours, because ntfy
# keeps messages only about 12 hours.
function Read-NewPrograms {
    $f = Join-Path $Dir 'new-programs.json'
    if (Test-Path $f) { foreach ($e in (Get-Content $f -Raw | ConvertFrom-Json)) { if ($e.n) { $e } } }
}
function Add-NewProgram([string]$name, [string]$desc) {
    $list = @(Read-NewPrograms | Where-Object { $_.n -ne $name })
    $list += [pscustomobject]@{ n = $name; d = (Limit-Text $desc 60); t = (Get-Date).ToString('yyyy-MM-dd') }
    $list = @($list | Select-Object -Last 25)
    ConvertTo-Json -InputObject $list -Compress | Set-Content -Path (Join-Path $Dir 'new-programs.json') -Encoding UTF8
}
function Publish-NewPrograms($c) {
    $topicFile = Join-Path $Dir 'alert-topic.txt'
    if (-not (Test-Path $topicFile)) { return }
    $have = @($c.apps | ForEach-Object { $_.match })
    $open = @(Read-NewPrograms | Where-Object { $have -notcontains $_.n.ToLower() })
    $body = '{"programs":' + $(if ($open.Count) { ConvertTo-Json -InputObject $open -Compress } else { '[]' }) + '}'
    $sentFile = Join-Path $Dir 'new-programs-sent.txt'
    if ((Test-Path $sentFile) -and ((Get-Content $sentFile -Raw).Trim() -eq $body) -and (Get-Item $sentFile).LastWriteTime -gt (Get-Date).AddHours(-6)) { return }
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $topic = (Get-Content $topicFile -Raw).Trim()
    Invoke-RestMethod -Method Post -Uri "https://ntfy.sh/$topic-list" -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 10 | Out-Null
    Set-Content -Path $sentFile -Value $body -Encoding UTF8
}

# Today's time used and left, published to <alert topic>-status for the panel. Sent when the numbers
# change (at most every 7 minutes, to stay inside ntfy's daily limit), at once after a rules change,
# and every 30 minutes as a heartbeat.
function Publish-Status($st, [int]$budget, $appLimit, [int]$extra, [int]$extraWeb, $windows, [bool]$lock) {
    $topicFile = Join-Path $Dir 'alert-topic.txt'
    if (-not (Test-Path $topicFile)) { return }
    $report = [ordered]@{
        date = [string]$st.date; lockdown = $lock; windows = @($windows | Where-Object { $_ })
        gaming = @{ used = [int]$st.used; limit = $budget }
        apps = @(foreach ($n in @($appLimit.Keys | Sort-Object)) { @{ name = $n; used = [int]$st.apps.$n; limit = [int]$appLimit[$n] } })
        extra = @{ gaming = @{ added = $extra; used = [int]$st.extraUsed }; browser = @{ added = $extraWeb; used = [int]$st.extraWebUsed } }
    }
    $body = $report | ConvertTo-Json -Depth 5 -Compress
    $sentFile = Join-Path $Dir 'status-sent.txt'
    if (Test-Path $sentFile) {
        $last = (Get-Item $sentFile).LastWriteTime
        $age = ((Get-Date) - $last).TotalMinutes
        $rulesChanged = (Get-Item $Cfg).LastWriteTime -gt $last
        $same = (Get-Content $sentFile -Raw).Trim() -eq $body
        if (-not $rulesChanged -and $age -lt 30 -and ($same -or $age -lt 7)) { return }
    }
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $topic = (Get-Content $topicFile -Raw).Trim()
    Invoke-RestMethod -Method Post -Uri "https://ntfy.sh/$topic-status" -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 10 | Out-Null
    Set-Content -Path $sentFile -Value $body -Encoding UTF8
}

# ---- foreground reporter ----
# The guard runs as SYSTEM and cannot see the child's windows. A tiny helper runs inside the child's own
# session and writes which program is in front (last ~60 s) to fg\fg.json. Apps with "activeOnly": true
# (browsers, which stay running in the background) only use up their minutes while they are in front.
$FgDir  = Join-Path $Dir 'fg'
$FgData = 'C:\Users\Public\ggfg'   # where the child's helper writes (the child can always write here)
$FgFile = Join-Path $FgData 'fg.json'
$FgHelper = Join-Path $FgData 'fgreport.ps1'   # in the public folder: the child can read and write there
$FgTask = 'GameGuardFG'
$FgSrc = @'
$out = '__OUT__'
$errLog = Join-Path (Split-Path $out) 'helper.log'
function HLog($m) { try { if (-not (Test-Path $errLog) -or (Get-Item $errLog).Length -lt 20000) { [IO.File]::AppendAllText($errLog, ((Get-Date).ToString('s') + ' ' + $m + "`r`n")) } } catch { } }
$mtx = New-Object System.Threading.Mutex($false, 'Local\GameGuardFG')
if (-not $mtx.WaitOne(0)) { exit }
try {
    Add-Type -Namespace GG -Name Fg -MemberDefinition '[DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow(); [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint p);'
} catch { HLog ('Add-Type failed: ' + $_.Exception.Message); exit }
HLog ('helper started as ' + [Environment]::UserName)
$recent = New-Object System.Collections.ArrayList
while ($true) {
    try {
        $h = [GG.Fg]::GetForegroundWindow(); $fp = [uint32]0
        [void][GG.Fg]::GetWindowThreadProcessId($h, [ref]$fp)
        $n = ''
        if ($fp -gt 0) { try { $n = (Get-Process -Id $fp -ErrorAction Stop).ProcessName.ToLower() } catch { $n = '' } }
        [void]$recent.Add($n)
        while ($recent.Count -gt 7) { $recent.RemoveAt(0) }
        $json = (@{ t = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss'); recent = @($recent) } | ConvertTo-Json -Compress)
        [IO.File]::WriteAllText($out, $json)
    } catch { HLog ('loop: ' + $_.Exception.Message) }
    Start-Sleep -Seconds 10
}
'@

# Popup to the child's desktop via WTSSendMessage (msg.exe does not exist on Windows Home). Non-blocking.
$MsgCs = @'
using System;
using System.Runtime.InteropServices;
public static class GGMsg {
    [StructLayout(LayoutKind.Sequential)]
    struct WTS_SESSION_INFO { public int SessionId; public IntPtr pWinStationName; public int State; }
    [DllImport("wtsapi32.dll", SetLastError = true)] static extern bool WTSEnumerateSessions(IntPtr h, int r, int v, out IntPtr pp, out int count);
    [DllImport("wtsapi32.dll")] static extern void WTSFreeMemory(IntPtr p);
    [DllImport("wtsapi32.dll", SetLastError = true)] static extern bool WTSQuerySessionInformation(IntPtr h, int sid, int cls, out IntPtr buf, out int len);
    [DllImport("wtsapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern bool WTSSendMessage(IntPtr h, int sid, string title, int tl, string msg, int ml, int style, int timeout, out int resp, bool wait);
    public static string Show(string user, string title, string text) {
        string u = user; int bs = u.LastIndexOf('\\'); if (bs >= 0) u = u.Substring(bs + 1);
        IntPtr pp; int cnt;
        if (!WTSEnumerateSessions(IntPtr.Zero, 0, 1, out pp, out cnt)) return "enum failed " + Marshal.GetLastWin32Error();
        int sid = -1; int sz = Marshal.SizeOf(typeof(WTS_SESSION_INFO));
        for (int i = 0; i < cnt; i++) {
            WTS_SESSION_INFO si = (WTS_SESSION_INFO)Marshal.PtrToStructure(new IntPtr(pp.ToInt64() + (long)i * sz), typeof(WTS_SESSION_INFO));
            IntPtr b; int l; string name = "";
            if (WTSQuerySessionInformation(IntPtr.Zero, si.SessionId, 5, out b, out l)) { name = Marshal.PtrToStringAnsi(b); WTSFreeMemory(b); }
            if (name != null && name.Equals(u, StringComparison.OrdinalIgnoreCase) && si.State == 0) sid = si.SessionId;
        }
        WTSFreeMemory(pp);
        if (sid < 0) return "no active session for " + u;
        int resp;
        bool ok = WTSSendMessage(IntPtr.Zero, sid, title, title.Length * 2, text, text.Length * 2, 0x40 | 0x40000 | 0x10000, 0, out resp, false);
        if (!ok) return "WTSSendMessage failed " + Marshal.GetLastWin32Error();
        return "ok";
    }
}
'@
function Show-ChildMsg([string]$user, [string]$text) {
    try {
        if (-not ('GGMsg' -as [type])) { Add-Type -TypeDefinition $MsgCs -ErrorAction Stop }
        $r = [GGMsg]::Show($user, 'GameGuard', $text)
        if ($r -ne 'ok') { Write-GuardLog ('popup: ' + $r) }
    } catch { try { Write-GuardLog ('popup failed: ' + $_.Exception.Message) } catch { } }
}

# Starts the helper directly inside the child's logged-in desktop session (guard runs as SYSTEM), so it does not depend on Task Scheduler.
$FgLaunchCs = @'
using System;
using System.Runtime.InteropServices;
public static class GGLaunch {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct STARTUPINFO { public int cb; public string lpReserved; public string lpDesktop; public string lpTitle; public int dwX; public int dwY; public int dwXSize; public int dwYSize; public int dwXCountChars; public int dwYCountChars; public int dwFillAttribute; public int dwFlags; public short wShowWindow; public short cbReserved2; public IntPtr lpReserved2; public IntPtr hStdInput; public IntPtr hStdOutput; public IntPtr hStdError; }
    [StructLayout(LayoutKind.Sequential)]
    struct PROCESS_INFORMATION { public IntPtr hProcess; public IntPtr hThread; public int dwProcessId; public int dwThreadId; }
    [StructLayout(LayoutKind.Sequential)]
    struct WTS_SESSION_INFO { public int SessionId; public IntPtr pWinStationName; public int State; }
    [DllImport("wtsapi32.dll", SetLastError = true)] static extern bool WTSEnumerateSessions(IntPtr h, int r, int v, out IntPtr pp, out int count);
    [DllImport("wtsapi32.dll")] static extern void WTSFreeMemory(IntPtr p);
    [DllImport("wtsapi32.dll", SetLastError = true)] static extern bool WTSQuerySessionInformation(IntPtr h, int sid, int cls, out IntPtr buf, out int len);
    [DllImport("wtsapi32.dll", SetLastError = true)] static extern bool WTSQueryUserToken(int sid, out IntPtr tok);
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern bool CreateProcessAsUser(IntPtr tok, string app, string cmd, IntPtr pa, IntPtr ta, bool inh, uint flags, IntPtr env, string cwd, ref STARTUPINFO si, out PROCESS_INFORMATION pi);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    [DllImport("userenv.dll", SetLastError = true)] static extern bool CreateEnvironmentBlock(out IntPtr env, IntPtr tok, bool inh);
    [DllImport("userenv.dll")] static extern bool DestroyEnvironmentBlock(IntPtr env);
    public static string Run(string user, string cmd) {
        string u = user; int bs = u.LastIndexOf('\\'); if (bs >= 0) u = u.Substring(bs + 1);
        IntPtr pp; int cnt;
        if (!WTSEnumerateSessions(IntPtr.Zero, 0, 1, out pp, out cnt)) return "enum failed " + Marshal.GetLastWin32Error();
        int sid = -1; int sz = Marshal.SizeOf(typeof(WTS_SESSION_INFO)); string seen = "";
        for (int i = 0; i < cnt; i++) {
            WTS_SESSION_INFO si = (WTS_SESSION_INFO)Marshal.PtrToStructure(new IntPtr(pp.ToInt64() + (long)i * sz), typeof(WTS_SESSION_INFO));
            IntPtr b; int l; string name = "";
            if (WTSQuerySessionInformation(IntPtr.Zero, si.SessionId, 5, out b, out l)) { name = Marshal.PtrToStringAnsi(b); WTSFreeMemory(b); }
            seen += si.SessionId + ":" + name + ":" + si.State + " ";
            if (name != null && name.Equals(u, StringComparison.OrdinalIgnoreCase) && si.State == 0) sid = si.SessionId;
        }
        WTSFreeMemory(pp);
        if (sid < 0) return "no active session for " + u + " [" + seen.Trim() + "]";
        IntPtr tok;
        if (!WTSQueryUserToken(sid, out tok)) return "token failed " + Marshal.GetLastWin32Error();
        IntPtr env = IntPtr.Zero;
        CreateEnvironmentBlock(out env, tok, false);
        STARTUPINFO s = new STARTUPINFO(); s.cb = Marshal.SizeOf(typeof(STARTUPINFO)); s.lpDesktop = "winsta0\\default";
        PROCESS_INFORMATION pi;
        bool ok = CreateProcessAsUser(tok, null, cmd, IntPtr.Zero, IntPtr.Zero, false, 0x400u | 0x08000000u, env, null, ref s, out pi);
        int e = Marshal.GetLastWin32Error();
        if (env != IntPtr.Zero) DestroyEnvironmentBlock(env);
        CloseHandle(tok);
        if (!ok) return "CreateProcessAsUser failed " + e;
        CloseHandle(pi.hProcess); CloseHandle(pi.hThread);
        return "started pid " + pi.dwProcessId + " in session " + sid;
    }
}
'@

# Compiled helper (no PowerShell needed in the child's session): reports the program in front every 10 s.
$FgExeCs = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
public static class GGFg {
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint p);
    public static void Main(string[] a) {
        bool created;
        Mutex m = new Mutex(true, "Local\\GameGuardFG2", out created);
        if (!created) return;
        string dir = a[0]; string f = Path.Combine(dir, "fg.json"); string log = Path.Combine(dir, "helper.log");
        List<string> recent = new List<string>();
        string tlog = Path.Combine(Path.GetTempPath(), "ggfg.log");
        try { File.AppendAllText(tlog, DateTime.Now.ToString("s") + " start dir=" + dir + " user=" + Environment.UserName + "\r\n"); } catch { }
        try { File.AppendAllText(log, DateTime.Now.ToString("s") + " exe helper started as " + Environment.UserName + "\r\n"); } catch (Exception e0) { try { File.AppendAllText(tlog, "log write failed: " + e0.Message + "\r\n"); } catch { } }
        while (true) {
            try {
                IntPtr h = GetForegroundWindow(); uint pid = 0; GetWindowThreadProcessId(h, out pid);
                string n = "";
                if (pid > 0) { try { n = Process.GetProcessById((int)pid).ProcessName.ToLower(); } catch { } }
                recent.Add(n); while (recent.Count > 7) recent.RemoveAt(0);
                List<string> q = new List<string>();
                foreach (string x in recent) q.Add("\"" + x.Replace("\\", "\\\\").Replace("\"", "\\\"") + "\"");
                File.WriteAllText(f, "{\"t\":\"" + DateTime.Now.ToString("yyyy-MM-ddTHH:mm:ss") + "\",\"recent\":[" + string.Join(",", q.ToArray()) + "]}");
            } catch (Exception e) { try { if (!File.Exists(tlog) || new FileInfo(tlog).Length < 20000) File.AppendAllText(tlog, DateTime.Now.ToString("s") + " loop: " + e.Message + "\r\n"); } catch { } }
            Thread.Sleep(10000);
        }
    }
}
'@

function Start-FgHelperInSession($c) {
    if (-not ('GGLaunch' -as [type])) { Add-Type -TypeDefinition $FgLaunchCs -ErrorAction Stop }
    $exe = Join-Path $FgDir 'gghelper2.exe'
    Get-Process -Name gghelper1,gghelper2 -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue   # a stuck copy would hold the mutex
    if ($false -and -not (Test-Path $exe)) {
        Add-Type -TypeDefinition $FgExeCs -OutputAssembly $exe -OutputType WindowsApplication -ErrorAction Stop
        & icacls.exe $exe /inheritance:r /grant 'SYSTEM:(F)' 'Administrators:(F)' ("{0}:(RX)" -f $c.childUser) 2>&1 | Out-Null
    }
    if (-not (Test-Path $FgData)) {
        New-Item -ItemType Directory -Path $FgData -Force | Out-Null
        & icacls.exe $FgData /grant '*S-1-5-32-545:(OI)(CI)M' 2>&1 | Out-Null
    }
    if (-not (Test-Path $FgHelper)) { Ensure-FgHelper $c }
    $psx = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    return [GGLaunch]::Run([string]$c.childUser, ('"{0}" -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "{1}"' -f $psx, $FgHelper))
}

function Ensure-FgHelper($c) {
    $src = $FgSrc.Replace('__OUT__', $FgFile)
    if (-not (Test-Path $FgDir)) {
        New-Item -ItemType Directory -Path $FgDir -Force | Out-Null
        & icacls.exe $FgDir /grant ("{0}:(OI)(CI)M" -f $c.childUser) | Out-Null
    }
    $cur = if (Test-Path $FgHelper) { (Get-Content $FgHelper -Raw) } else { '' }
    if ($cur.TrimEnd() -ne $src.TrimEnd()) {
        if (-not (Test-Path $FgData)) {
            New-Item -ItemType Directory -Path $FgData -Force | Out-Null
            & icacls.exe $FgData /grant '*S-1-5-32-545:(OI)(CI)M' 2>&1 | Out-Null
        }
        Set-Content -Path $FgHelper -Value $src -Encoding ASCII
    }
    $tryFile = Join-Path $Dir 'fgtry.txt'
    $recent = $false
    if (Test-Path $tryFile) { try { $recent = ([datetime](Get-Content $tryFile -Raw)) -gt (Get-Date).AddHours(-6) } catch { } }
    if (-not $recent -and -not (Get-ScheduledTask -TaskName $FgTask -ErrorAction SilentlyContinue)) {
        Set-Content -Path $tryFile -Value (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss')
        $act = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ('-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}"' -f $FgHelper)
        $trg = New-ScheduledTaskTrigger -AtLogOn -User $c.childUser
        $pr  = New-ScheduledTaskPrincipal -UserId $c.childUser -LogonType Interactive -RunLevel Limited
        $set = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
        Register-ScheduledTask -TaskName $FgTask -Action $act -Trigger $trg -Principal $pr -Settings $set -Force | Out-Null
        Write-GuardLog 'foreground helper task registered'
        Start-ScheduledTask -TaskName $FgTask -ErrorAction SilentlyContinue
    }
}

# ---- steps gate ----
# config.steps = { goal: 5000, topic: "<ntfy topic>", waive: "YYYY-MM-DD" }. The phone posts today's step count to
# https://ntfy.sh/<topic>; the guard polls it (at most every 2 min) and caches the result in steps.json.
# Below the goal the day's base minutes are 0 (parent bonus minutes still apply). waive = today's date opens it.
function Get-Steps($c, [datetime]$now) {
    $f = Join-Path $Dir 'steps.json'
    $today = $now.ToString('yyyy-MM-dd')
    $cur = $null
    if (Test-Path $f) { try { $cur = Get-Content $f -Raw | ConvertFrom-Json } catch { } }
    $cached = if ($cur -and $cur.date -eq $today) { [int]$cur.steps } else { 0 }
    $due = $true
    if ($cur -and $cur.polled) { try { $due = ([datetime]$cur.polled) -lt $now.AddMinutes(-2) } catch { } }
    if (-not $due -or -not $c.steps.topic) { return $cached }
    $best = $null; $ok = $false
    try {
        $since = ([DateTimeOffset]$now.Date).ToUnixTimeSeconds()
        $resp = Invoke-WebRequest -Uri ('https://ntfy.sh/{0}/json?poll=1&since={1}' -f $c.steps.topic, $since) -UseBasicParsing -TimeoutSec 15
        $ok = $true
        foreach ($line in ($resp.Content -split "`n")) {
            if (-not $line.Trim()) { continue }
            try { $m = $line | ConvertFrom-Json } catch { continue }
            if ($m.event -ne 'message') { continue }
            if ((([string]$m.message) -replace '[,\s]', '') -match '(\d+)') {
                $n = [int]$Matches[1]
                if ($null -eq $best -or $n -gt $best) { $best = $n }
            }
        }
    } catch { Write-GuardLog ('steps poll failed: ' + $_.Exception.Message) }
    $val = if ($ok) { if ($null -ne $best) { $best } else { 0 } } else { $cached }
    try { (@{ date = $today; steps = $val; polled = $now.ToString('yyyy-MM-ddTHH:mm:ss') } | ConvertTo-Json -Compress) | Set-Content -Path $f } catch { }
    return $val
}

# Returns the program names seen in front during the last ~minute, or $null if the helper is not reporting.
function Get-FgNames([datetime]$now) {
    try {
        $fg = Get-Content $FgFile -Raw -ErrorAction Stop | ConvertFrom-Json
        if (([datetime]$fg.t) -gt $now.AddSeconds(-90)) { return @($fg.recent) }
    } catch { }
    return $null
}

function Write-UsageLog($procs, $c, [datetime]$now, $killedIds, $counted) {
    if (Test-Path $UsageLog) { if ((Get-Item $UsageLog).Length -gt 12MB) { Move-Item $UsageLog "$UsageLog.old" -Force } }
    $names = @{}
    foreach ($p in $procs) {
        $n = [string]$p.ProcessName
        if (-not $n) { continue }
        if ($n.ToLower() -in 'wallpaper32', 'wallpaper64', 'webwallpaper32', 'ui32', 'wallpaperservice32') { continue }
        $tracked = $false; $label = $n; $ao = $false; $aoName = ''
        foreach ($app in @($c.apps)) {
            $hit = @($app.match) -contains $n.ToLower()
            if (-not $hit -and $p.Path) { foreach ($pat in @($app.paths)) { if ($p.Path -like $pat) { $hit = $true; break } } }
            if ($hit) { $tracked = $true; $label = [string]$app.name; $ao = [bool]$app.activeOnly; $aoName = [string]$app.name; break }
        }
        if (-not $tracked) {
            if ($NoiseApps -contains $n.ToLower()) { continue }
            if ($p.Path -and $env:SystemRoot -and $p.Path.StartsWith($env:SystemRoot, [StringComparison]::OrdinalIgnoreCase)) { continue }
        }
        $label = $label -replace '\|', '/'
        $f = if ($killedIds -contains $p.Id) { 'K' } elseif ($tracked) { if ($ao -and -not ($counted -and $counted.ContainsKey($aoName))) { '-' } else { 'T' } } else { '-' }
        if (-not $names.ContainsKey($label) -or $f -eq 'K') { $names[$label] = $f }
        elseif ($names[$label] -eq '-' -and $f -eq 'T') { $names[$label] = 'T' }
    }
    if ($names.Count -eq 0) { return }
    $stamp = $now.ToString('yyyy-MM-dd HH:mm')
    $lines = foreach ($k in $names.Keys) { '{0}|{1}|{2}' -f $stamp, $k, $names[$k] }
    Add-Content -Path $UsageLog -Value $lines -Encoding UTF8
}

$GGSqliteSrc = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
public static class GGSqlite {
    [DllImport("__LIB__", CallingConvention = CallingConvention.Cdecl)] static extern int sqlite3_open_v2(byte[] filename, out IntPtr db, int flags, IntPtr vfs);
    [DllImport("__LIB__", CallingConvention = CallingConvention.Cdecl)] static extern int sqlite3_prepare_v2(IntPtr db, byte[] sql, int nbytes, out IntPtr stmt, IntPtr tail);
    [DllImport("__LIB__", CallingConvention = CallingConvention.Cdecl)] static extern int sqlite3_step(IntPtr stmt);
    [DllImport("__LIB__", CallingConvention = CallingConvention.Cdecl)] static extern int sqlite3_column_count(IntPtr stmt);
    [DllImport("__LIB__", CallingConvention = CallingConvention.Cdecl)] static extern IntPtr sqlite3_column_text(IntPtr stmt, int col);
    [DllImport("__LIB__", CallingConvention = CallingConvention.Cdecl)] static extern int sqlite3_column_bytes(IntPtr stmt, int col);
    [DllImport("__LIB__", CallingConvention = CallingConvention.Cdecl)] static extern int sqlite3_finalize(IntPtr stmt);
    [DllImport("__LIB__", CallingConvention = CallingConvention.Cdecl)] static extern int sqlite3_close(IntPtr db);
    [DllImport("__LIB__", CallingConvention = CallingConvention.Cdecl)] static extern IntPtr sqlite3_errmsg(IntPtr db);
    static byte[] Z(string s) { byte[] b = Encoding.UTF8.GetBytes(s); byte[] r = new byte[b.Length + 1]; Array.Copy(b, r, b.Length); return r; }
    static string Msg(IntPtr db) { IntPtr p = sqlite3_errmsg(db); return p == IntPtr.Zero ? "" : Marshal.PtrToStringAnsi(p); }
    static string Txt(IntPtr st, int col) {
        IntPtr p = sqlite3_column_text(st, col);
        if (p == IntPtr.Zero) return "";
        int n = sqlite3_column_bytes(st, col);
        byte[] b = new byte[n];
        Marshal.Copy(p, b, 0, n);
        return Encoding.UTF8.GetString(b);
    }
    public static List<string[]> Query(string path, string sql) {
        IntPtr db;
        int rc = sqlite3_open_v2(Z(path), out db, 2, IntPtr.Zero);
        if (rc != 0) { string m = Msg(db); sqlite3_close(db); throw new Exception("open failed " + rc + " " + m); }
        try {
            IntPtr st;
            rc = sqlite3_prepare_v2(db, Z(sql), -1, out st, IntPtr.Zero);
            if (rc != 0) throw new Exception("prepare failed " + rc + " " + Msg(db));
            try {
                List<string[]> rows = new List<string[]>();
                int cols = sqlite3_column_count(st);
                while ((rc = sqlite3_step(st)) == 100) {
                    string[] r = new string[cols];
                    for (int i = 0; i < cols; i++) r[i] = Txt(st, i);
                    rows.Add(r);
                }
                if (rc != 101) throw new Exception("step failed " + rc + " " + Msg(db));
                return rows;
            } finally { sqlite3_finalize(st); }
        } finally { sqlite3_close(db); }
    }
}
'@

function Get-ChildProfileDir([string]$user) {
    $dir = $null
    if (-not $env:GG_USERS_ROOT) {
        try {
            $sid = ([System.Security.Principal.NTAccount]$user).Translate([System.Security.Principal.SecurityIdentifier]).Value
            $prof = Get-CimInstance -ClassName Win32_UserProfile -Filter ("SID='{0}'" -f $sid) -ErrorAction Stop
            if ($prof -and $prof.LocalPath) { $dir = $prof.LocalPath }
        } catch { }
    }
    if (-not $dir) { $root = if ($env:GG_USERS_ROOT) { $env:GG_USERS_ROOT } else { 'C:\Users' }; $dir = Join-Path $root $user }
    if (Test-Path -LiteralPath $dir) { return $dir }
    return $null
}

function Get-HistorySources([string]$profDir) {
    $out = @()
    foreach ($b in @(@('chrome', 'Google', 'Chrome'), @('edge', 'Microsoft', 'Edge'))) {
        $ud = JP $profDir 'AppData' 'Local' $b[1] $b[2] 'User Data'
        if (Test-Path -LiteralPath $ud) {
            foreach ($d in @(Get-ChildItem -LiteralPath $ud -Directory -ErrorAction SilentlyContinue)) {
                if ($d.Name -match '^(Default|Profile \d+)$') {
                    $f = JP $d.FullName 'History'
                    if (Test-Path -LiteralPath $f) { $out += [pscustomobject]@{ Browser = $b[0]; Kind = 'chromium'; Path = $f; Key = ($b[0] + ':' + $d.Name) } }
                }
            }
        }
    }
    $ff = JP $profDir 'AppData' 'Roaming' 'Mozilla' 'Firefox' 'Profiles'
    if (Test-Path -LiteralPath $ff) {
        foreach ($d in @(Get-ChildItem -LiteralPath $ff -Directory -ErrorAction SilentlyContinue)) {
            $f = JP $d.FullName 'places.sqlite'
            if (Test-Path -LiteralPath $f) { $out += [pscustomobject]@{ Browser = 'firefox'; Kind = 'firefox'; Path = $f; Key = ('firefox:' + $d.Name) } }
        }
    }
    return $out
}

function Invoke-WebHarvest($c, [datetime]$now) {
    $ws = @{}
    if (Test-Path $WebState) {
        try { $o = (Get-Content $WebState -Raw) | ConvertFrom-Json; foreach ($pp in $o.PSObject.Properties) { $ws[$pp.Name] = [string]$pp.Value } } catch { }
    }
    if ($ws.ContainsKey('_last')) {
        try { if (($now.Ticks - [int64]$ws['_last']) -lt (5 * 60 * 10000000)) { return } } catch { }
    }
    $profDir = Get-ChildProfileDir ([string]$c.childUser)
    if (-not $profDir) { return }
    $sources = @(Get-HistorySources $profDir)
    $ws['_last'] = [string]$now.Ticks
    if ($sources.Count -eq 0) { ($ws | ConvertTo-Json -Compress) | Set-Content -Path $WebState; return }

    if (-not ([System.Management.Automation.PSTypeName]'GGSqlite').Type) {
        try { Add-Type -TypeDefinition ($GGSqliteSrc.Replace('__LIB__', $SqliteLib)) -Language CSharp -ErrorAction Stop }
        catch { Write-GuardLog ('web log: sqlite helper unavailable: ' + $_.Exception.Message); return }
    }
    if (Test-Path $WebLog) { if ((Get-Item $WebLog).Length -gt 20MB) { Move-Item $WebLog "$WebLog.old" -Force } }

    $tmpDir = JP $Dir 'tmp'
    New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null
    $utc = [DateTimeKind]::Utc
    $chromeSince = [int64](($now.AddDays(-7).ToUniversalTime() - [datetime]::SpecifyKind([datetime]'1601-01-01', $utc)).Ticks / 10)
    $ffSince = ([int64]([DateTimeOffset]$now.AddDays(-7)).ToUnixTimeMilliseconds()) * 1000
    $lines = New-Object System.Collections.ArrayList

    foreach ($s in $sources) {
        $tmp = $null
        try {
            $since = if ($ws.ContainsKey($s.Key)) { [int64]$ws[$s.Key] } elseif ($s.Kind -eq 'chromium') { $chromeSince } else { $ffSince }
            $tmp = JP $tmpDir ('h_' + $s.Browser + '.db')
            Remove-Item -Path ($tmp + '*') -Force -ErrorAction SilentlyContinue
            Copy-Item -LiteralPath $s.Path -Destination $tmp -Force -ErrorAction Stop
            if ($s.Kind -eq 'firefox') {
                foreach ($sfx in '-wal', '-shm') { if (Test-Path -LiteralPath ($s.Path + $sfx)) { Copy-Item -LiteralPath ($s.Path + $sfx) -Destination ($tmp + $sfx) -Force -ErrorAction SilentlyContinue } }
            }
            if ($s.Kind -eq 'chromium') {
                $sql = 'SELECT v.visit_time, u.url, u.title, v.visit_duration FROM visits v JOIN urls u ON u.id = v.url WHERE v.visit_time > ' + $since + ' AND (v.transition & 255) NOT IN (3, 4) ORDER BY v.visit_time ASC LIMIT 5000'
            } else {
                $sql = 'SELECT h.visit_date, p.url, p.title, 0 FROM moz_historyvisits h JOIN moz_places p ON p.id = h.place_id WHERE h.visit_date > ' + $since + ' AND h.visit_type NOT IN (4, 8) ORDER BY h.visit_date ASC LIMIT 5000'
            }
            $rows = [GGSqlite]::Query($tmp, $sql)
            $max = $since
            foreach ($r in $rows) {
                $vt = [int64]$r[0]
                if ($vt -gt $max) { $max = $vt }
                if ($r[1] -notmatch '^https?://') { continue }
                if ($s.Kind -eq 'chromium') { $when = [datetime]::FromFileTimeUtc($vt * 10).ToLocalTime(); $dur = [int]([int64]$r[3] / 1000000) }
                else { $when = ([DateTimeOffset]::FromUnixTimeMilliseconds([int64]($vt / 1000))).LocalDateTime; $dur = 0 }
                $rec = [ordered]@{ t = $when.ToString('yyyy-MM-ddTHH:mm:ss'); b = $s.Browser; u = (Limit-Text $r[1] 600); ti = (Limit-Text $r[2] 200); d = $dur }
                [void]$lines.Add(($rec | ConvertTo-Json -Compress))
            }
            if ($lines.Count -gt 0) { Add-Content -Path $WebLog -Value $lines -Encoding UTF8; Write-GuardLog ('web log: {0} page visits from {1}' -f $lines.Count, $s.Key); $lines.Clear() }
            $ws[$s.Key] = [string]$max
        }
        catch { Write-GuardLog ('web log: could not read {0}: {1}' -f $s.Key, $_.Exception.Message) }
        finally { if ($tmp) { Remove-Item -Path ($tmp + '*') -Force -ErrorAction SilentlyContinue } }
    }
    ($ws | ConvertTo-Json -Compress) | Set-Content -Path $WebState
}

if ($Install) {
    New-Item -ItemType Directory -Force -Path $Dir | Out-Null
    Copy-Item -Path $PSCommandPath -Destination (Join-Path $Dir 'GameGuard.ps1') -Force
    $needDefault = -not (Test-Path $Cfg)
    if (-not $needDefault -and -not ((Get-Content $Cfg -Raw) -match '"schedule"')) {
        Move-Item $Cfg "$Cfg.old" -Force      # config from the v1 script: keep a backup, start fresh
        $needDefault = $true
    }
    if ($needDefault) { Set-Content -Path $Cfg -Value $DefaultConfigJson -Encoding UTF8 }

    # Only SYSTEM and Administrators can read or change the script, config and state.
    icacls $Dir /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null

    # Turn off DNS-over-HTTPS in browsers, otherwise they bypass the hosts-file site blocking.
    foreach ($k in 'HKLM:\SOFTWARE\Policies\Microsoft\Edge', 'HKLM:\SOFTWARE\Policies\Google\Chrome') {
        New-Item -Path $k -Force | Out-Null
        Set-ItemProperty -Path $k -Name 'DnsOverHttpsMode' -Value 'off' -Type String
    }
    $ff = 'HKLM:\SOFTWARE\Policies\Mozilla\Firefox\DNSOverHTTPS'
    New-Item -Path $ff -Force | Out-Null
    Set-ItemProperty -Path $ff -Name 'Enabled' -Value 0 -Type DWord
    Set-ItemProperty -Path $ff -Name 'Locked' -Value 1 -Type DWord

    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Run' -f (Join-Path $Dir 'GameGuard.ps1'))
    $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes 1) -RepetitionDuration (New-TimeSpan -Days 3650)
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 2)
    Register-ScheduledTask -TaskName $Task -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null

    Write-Host "Installed. Replace $Cfg with the file from the control panel (or edit childUser in it)." -ForegroundColor Green
    exit
}

if ($Uninstall) {
    Unregister-ScheduledTask -TaskName $Task -Confirm:$false -ErrorAction SilentlyContinue
    Update-HostsBlock @()
    Write-Host "Task and hosts block removed. Files remain in $Dir" -ForegroundColor Yellow
    exit
}

if ($Status) {
    if (Test-Path $State) { Get-Content $State -Raw } else { Write-Host 'No usage recorded yet.' }
    if (Test-Path $Log) { Write-Host '--- last 15 log lines ---'; Get-Content $Log -Tail 15 }
    exit
}

if ($PSBoundParameters.ContainsKey('SetSync')) {
    Set-Content -Path (Join-Path $Dir 'sync.txt') -Value $SetSync.Trim()
    if ($SetSync.Trim()) { Write-Host 'Sync URL saved. The PC will pull config.json every minute.' -ForegroundColor Green }
    else { Write-Host 'Sync turned off.' -ForegroundColor Yellow }
    exit
}

if ($Run) {
    # ---- pull rules from the sync URL, if one is set ----
    $SyncFile = Join-Path $Dir 'sync.txt'
    if (Test-Path $SyncFile) {
        $url = (Get-Content $SyncFile -Raw).Trim()
        if ($url) {
            try {
                [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
                $sep = if ($url.Contains('?')) { '&' } else { '?' }
                $resp = Invoke-WebRequest -Uri ($url + $sep + 'cb=' + [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) -UseBasicParsing -TimeoutSec 15
                $text = $(if ($resp.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($resp.Content) } else { [string]$resp.Content }).TrimStart([char]0xFEFF)
                $remote = $text | ConvertFrom-Json
                if ($remote.childUser -and $remote.schedule) {     # ignore anything that is not a valid config
                    $new = $remote | ConvertTo-Json -Depth 10 -Compress
                    $cur = try { Get-Content $Cfg -Raw | ConvertFrom-Json | ConvertTo-Json -Depth 10 -Compress } catch { '' }
                    if ($new -ne $cur) {
                        Set-Content -Path $Cfg -Value $text -Encoding UTF8
                        Write-GuardLog 'config updated from sync URL'
                    }
                }
            }
            catch { Write-GuardLog ('sync failed: ' + $_.Exception.Message) }
        }
    }
    if (-not (Test-Path $Cfg)) { exit }
    try { $c = Get-Content $Cfg -Raw | ConvertFrom-Json } catch { Write-GuardLog 'config.json is not valid JSON'; exit }
    if (-not $c.childUser -or $c.childUser -eq 'SON_USERNAME') { Write-GuardLog 'childUser not set in config.json'; exit }

    $now = Get-Date
    $today = $now.ToString('yyyy-MM-dd')
    $day = $now.DayOfWeek.ToString().Substring(0, 3).ToLower()
    $sch = $c.schedule.$day
    $windows = @($sch.windows)
    $budget = [int]$sch.minutes
    $stepGoal = 0; $stepsToday = 0; $gate = 'off'
    if ($c.steps -and $c.steps.goal -and [int]$c.steps.goal -gt 0) {
        $stepGoal = [int]$c.steps.goal
        try { $stepsToday = [int](Get-Steps $c $now) } catch { $stepsToday = 0 }
        if ($c.steps.waive -eq $today) { $gate = 'waived' }
        elseif ($stepsToday -ge $stepGoal) { $gate = 'open' }
        else { $gate = 'closed'; $budget = 0 }
    }
    # Extra time: minutes added for today only. Used only when the normal rules would block, and overrides them.
    # Two pools: gaming (bonus.minutes) and browsers (bonus.browser). A file without bonus.browser shares one amount.
    $extra = 0; $extraWeb = 0
    if ($c.bonus -and $c.bonus.date -eq $today) {
        $extra = [int]$c.bonus.minutes
        $extraWeb = if ($null -ne $c.bonus.browser) { [int]$c.bonus.browser } else { $extra }
    }
    $lock = [bool]$c.lockdown

    $inWindow = $false
    foreach ($w in $windows) {
        $a, $b = $w -split '-'
        if ($now.TimeOfDay -ge [timespan]$a -and $now.TimeOfDay -lt [timespan]$b) { $inWindow = $true }
    }

    $st = if (Test-Path $State) { try { Get-Content $State -Raw | ConvertFrom-Json } catch { $null } } else { $null }
    if (-not $st -or $st.date -ne $today) { $st = [pscustomobject]@{ date = $today; used = 0; budget = $budget } }
    $st.budget = $budget
    # A run can take over a minute, and Windows then skips the next one. Charge the real time since the
    # last run. A gap over 4 minutes means the PC was asleep or off, so only 1 minute is charged.
    $tick = 1
    if ($st.lastRun) { $gap = ($now - [datetime]$st.lastRun).TotalMinutes; if ($gap -gt 1 -and $gap -le 4) { $tick = [int][Math]::Round($gap) } }
    $st | Add-Member -NotePropertyName lastRun -NotePropertyValue $now.ToString('s') -Force
    # true when this run passed the 10, 5 or 1 minute warning point
    $warn = { param($left) @(10, 5, 1 | Where-Object { $left -gt 0 -and $left -le $_ -and ($left + $tick) -gt $_ }).Count -gt 0 }
    if (-not $st.PSObject.Properties['extraUsed']) { $st | Add-Member -NotePropertyName extraUsed -NotePropertyValue 0 }
    if ([int]$st.extraUsed -gt $extra) { $st.extraUsed = $extra }    # extra time was cleared
    $hasExtra = (-not $lock) -and ([int]$st.extraUsed -lt $extra)
    if (-not $st.PSObject.Properties['extraWebUsed']) { $st | Add-Member -NotePropertyName extraWebUsed -NotePropertyValue 0 }
    if ([int]$st.extraWebUsed -gt $extraWeb) { $st.extraWebUsed = $extraWeb }
    $hasExtraWeb = (-not $lock) -and ([int]$st.extraWebUsed -lt $extraWeb)
    $st | Add-Member -NotePropertyName steps -NotePropertyValue $stepsToday -Force
    $st | Add-Member -NotePropertyName stepGoal -NotePropertyValue $stepGoal -Force
    $st | Add-Member -NotePropertyName gate -NotePropertyValue $gate -Force
    if ($gate -eq 'closed' -and $now.Minute % 30 -eq 0) { Write-GuardLog ('steps gate closed: {0} of {1} steps' -f $stepsToday, $stepGoal) }
    $playAllowed = (-not $lock) -and $inWindow -and ($st.used -lt $budget)

    # ---- per-app limits ----
    # An app may carry "limits": { "weekday": 30, "weekend": 60, "mon": 45, "default": 0 }.
    # Most specific key wins (day, then weekday/weekend, then default). If one applies today, the app
    # gets its own daily minutes, ignoring play windows and the shared budget. No match = old behaviour.
    $isWeekday = $day -in 'mon', 'tue', 'wed', 'thu', 'fri'
    if (-not $st.PSObject.Properties['apps']) { $st | Add-Member -NotePropertyName apps -NotePropertyValue ([pscustomobject]@{}) }
    $appLimit = @{}; $appAllowed = @{}
    foreach ($app in @($c.apps)) {
        # The panel writes "limit"; older configs use "limits". Accept both.
        $lm = if ($app.limits) { $app.limits } elseif ($app.limit) { $app.limit } else { $null }
        if (-not $lm) { continue }
        $lim = $null
        foreach ($k in $day, $(if ($isWeekday) { 'weekday' } else { 'weekend' }), 'default') {
            if ($null -ne $lm.$k) { $lim = [int]$lm.$k; break }
        }
        if ($null -eq $lim) { continue }
        if (-not $st.apps.PSObject.Properties[$app.name]) { $st.apps | Add-Member -NotePropertyName $app.name -NotePropertyValue 0 }
        $appLimit[$app.name] = $lim
        $appAllowed[$app.name] = (-not $lock) -and ([int]$st.apps.($app.name) -lt $lim)
    }

    # ---- websites ----
    # A site with "follows": "<app name>" is blocked exactly when that app's limit is used up.
    $blocked = @(foreach ($s in @($c.sites)) {
            if ($s.follows -and $appLimit.ContainsKey($s.follows)) { if (-not $appAllowed[$s.follows] -and -not $hasExtra) { $s.domain } }
            elseif ($lock -or $s.mode -eq 'always' -or (-not $inWindow -and -not $hasExtra)) { $s.domain }
        })
    Update-HostsBlock $blocked

    # ---- apps ----
    $procs = Get-Process -IncludeUserName -ErrorAction SilentlyContinue |
        Where-Object { $_.UserName -like "*\$($c.childUser)" }
    $needFg = @(@($c.apps) | Where-Object { $_.activeOnly -and $_.mode -ne 'always' }).Count -gt 0
    $fgNames = $null
    if ($needFg) {
        try { Ensure-FgHelper $c } catch { Write-GuardLog ('foreground helper setup failed: ' + $_.Exception.Message) }
        $fgNames = Get-FgNames $now
        if ($null -eq $fgNames) {
            # Helper not reporting (stopped, or child not logged in): restart it. Browser minutes are not counted meanwhile.
            try { Start-ScheduledTask -TaskName $FgTask -ErrorAction SilentlyContinue } catch { }
            $lf = Join-Path $Dir 'fglaunch.txt'
            $due = $true
            if (Test-Path $lf) { try { $due = ([datetime](Get-Content $lf -Raw)) -lt $now.AddMinutes(-3) } catch { } }
            if ($due) {
                Set-Content -Path $lf -Value $now.ToString('yyyy-MM-ddTHH:mm:ss')
                & icacls.exe $FgDir /grant ("{0}:(OI)(CI)M" -f $c.childUser) 2>&1 | Out-Null
                $icRc = $LASTEXITCODE
                try { $r = Start-FgHelperInSession $c } catch { $r = 'launch error: ' + $_.Exception.Message }
                if ($true) { Write-GuardLog ('foreground helper launch: ' + $r + ' (icacls rc ' + $icRc + ')') }
                try {
                    $dg = (Get-ChildItem -Path $FgData -ErrorAction Stop | ForEach-Object { $_.Name + ' ' + $_.Length + ' ' + $_.LastWriteTime.ToString('HH:mm:ss') }) -join '; '
                    $hl = ''
                    $hp = Join-Path $FgData 'helper.log'
                    if (Test-Path $hp) { $hl = ((Get-Content $hp -Tail 3) -join ' | ') }
                    $fgc = ''
                    if (Test-Path $FgFile) { $fgc = (Get-Content $FgFile -Raw -ErrorAction SilentlyContinue) }
                    $tl = ''
                    $tp = Join-Path ('C:\Users\' + ([string]$c.childUser).Split('\')[-1]) 'AppData\Local\Temp\ggfg.log'
                    if (Test-Path $tp) { $tl = ((Get-Content $tp -Tail 4) -join ' | ') } else { $tl = 'no temp log at ' + $tp }
                    Write-GuardLog ('fg temp: ' + $tl)
                    try {
                        $lmf = Join-Path $FgData 'lm.txt'
                        if (-not (Test-Path $lmf)) {
                            $cmdl2 = 'cmd.exe /c powershell.exe -NoProfile -Command $ExecutionContext.SessionState.LanguageMode > C:\Users\Public\ggfg\lm.txt 2>&1 & powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\ProgramData\GameGuard\fg\fgreport.ps1 > C:\Users\Public\ggfg\ps_out.txt 2>&1'
                            Write-GuardLog ('fg ps test: ' + [GGLaunch]::Run([string]$c.childUser, $cmdl2))
                        } else {
                            $po = Join-Path $FgData 'ps_out.txt'
                            Write-GuardLog ('fg ps result: lm=[' + ((Get-Content $lmf -ErrorAction SilentlyContinue) -join ' ') + '] out=[' + $(if (Test-Path $po) { ((Get-Content $po -TotalCount 8) -join ' | ') } else { 'none' }) + ']')
                        }
                    } catch { Write-GuardLog ('fg ps test failed: ' + $_.Exception.Message) }
                    try {
                        $wf = Join-Path $FgData 'who.txt'
                        if (-not (Test-Path $wf)) {
                            $cmdl = 'cmd.exe /c "whoami > C:\Users\Public\ggfg\who.txt & set > C:\Users\Public\ggfg\env.txt"'
                            $rr = [GGLaunch]::Run([string]$c.childUser, $cmdl)
                            Write-GuardLog ('fg cmd test: ' + $rr)
                        } else {
                            $ef = Join-Path $FgData 'env.txt'
                            $envs = ''
                            if (Test-Path $ef) { $envs = ((Get-Content $ef | Where-Object { $_ -match '^(TEMP|TMP|USERNAME|USERPROFILE)=' }) -join ' ; ') }
                            Write-GuardLog ('fg cmd result: who=' + ((Get-Content $wf) -join '') + ' env=' + $envs)
                        }
                    } catch { Write-GuardLog ('fg cmd test failed: ' + $_.Exception.Message) }
                    try {
                        $users = (Get-ChildItem 'C:\Users' -Directory -ErrorAction SilentlyContinue | ForEach-Object { $_.Name + $(if (Test-Path (Join-Path $_.FullName 'AppData\Local\Temp\ggfg.log')) { '(HAS-LOG)' } else { '' }) }) -join ','
                        $gp = Get-Process -Name gghelper2 -IncludeUserName -ErrorAction SilentlyContinue | Select-Object -First 1
                        $pd = if ($gp) { 'pid ' + $gp.Id + ' user ' + $gp.UserName + ' sess ' + $gp.SessionId + ' resp ' + $gp.Responding + ' cpu ' + $gp.TotalProcessorTime + ' start ' + $gp.StartTime.ToString('HH:mm:ss') } else { 'no process' }
                        $ev = ''
                        try { $ev = (Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'Application Error'; StartTime = (Get-Date).AddMinutes(-6) } -MaxEvents 2 -ErrorAction Stop | ForEach-Object { ($_.Message -replace '\s+', ' ').Substring(0, 160) }) -join ' || ' } catch { $ev = 'no app-error events' }
                        $al = ''
                        try { $al = (Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-AppLocker/EXE and DLL'; StartTime = (Get-Date).AddMinutes(-6) } -MaxEvents 2 -ErrorAction Stop | ForEach-Object { ($_.Message -replace '\s+', ' ').Substring(0, 160) }) -join ' || ' } catch { $al = 'no applocker events' }
                        Write-GuardLog ('fg diag2: users=[' + $users + '] proc=[' + $pd + '] apperr=[' + $ev + '] applocker=[' + $al + ']')
                    } catch { Write-GuardLog ('fg diag2 failed: ' + $_.Exception.Message) }
                    Write-GuardLog ('fg diag: dir=[' + $dg + '] helperlog=[' + $hl + '] fg=[' + $fgc + '] helperprocs=' + @(Get-Process -Name gghelper2 -ErrorAction SilentlyContinue).Count)
                } catch { Write-GuardLog ('fg diag failed: ' + $_.Exception.Message) }
            }
            if ($procs -and $now.Minute % 30 -eq 0) { Write-GuardLog 'foreground helper not reporting; activeOnly apps not counted' }
        }
    }
    $kill = @(); $scheduledRunning = $false; $limitedRunning = @{}; $usingExtra = $false; $usingExtraWeb = $false
    foreach ($p in $procs) {
        if ($p.ProcessName -in 'wallpaper32', 'wallpaper64', 'webwallpaper32', 'ui32', 'wallpaperservice32') { continue }  # Wallpaper Engine lives under steamapps; never kill it
        foreach ($app in @($c.apps)) {
            $hit = @($app.match) -contains $p.ProcessName.ToLower()
            if (-not $hit -and $p.Path) { foreach ($pat in @($app.paths)) { if ($p.Path -like $pat) { $hit = $true; break } } }
            if ($hit) {
                $isWeb = @($app.match | Where-Object { 'chrome', 'msedge', 'firefox' -contains $_ }).Count -gt 0
                $has = if ($isWeb) { $hasExtraWeb } else { $hasExtra }
                if ($app.mode -eq 'always') { $kill += $p }
                elseif ($appLimit.ContainsKey($app.name)) {
                    if ($appAllowed[$app.name]) {
                        if (-not $app.activeOnly) { $limitedRunning[$app.name] = $true }
                        elseif ($fgNames -and (@($app.match) | Where-Object { $fgNames -contains $_ })) { $limitedRunning[$app.name] = $true }
                    }
                    elseif ($has) {
                        if (-not $app.activeOnly -or ($fgNames -and (@($app.match) | Where-Object { $fgNames -contains $_ }))) { if ($isWeb) { $usingExtraWeb = $true } else { $usingExtra = $true } }
                    }
                    else { $kill += $p }
                }
                elseif (-not $playAllowed) { if (-not $has) { $kill += $p } elseif ($isWeb) { $usingExtraWeb = $true } else { $usingExtra = $true } }
                else { $scheduledRunning = $true }
                break
            }
        }
    }

    foreach ($n in $limitedRunning.Keys) {
        $st.apps.$n = [Math]::Min($appLimit[$n], [int]$st.apps.$n + $tick)
        $left = $appLimit[$n] - $st.apps.$n
        $more = if ($n -match 'browser') { $hasExtraWeb } else { $hasExtra }
        if (-not $more -and (& $warn $left)) {
            Show-ChildMsg ([string]$c.childUser) "$n time ends in $left minute(s)."
        }
    }

    if ($scheduledRunning) {
        $st.used = [Math]::Min($budget, [int]$st.used + $tick)
        $left = $budget - $st.used
        if (-not $hasExtra -and (& $warn $left)) {
            Show-ChildMsg ([string]$c.childUser) "Game time ends in $left minute(s). Save your game."
        }
    }
    if ($usingExtra) {
        $st.extraUsed = [Math]::Min($extra, [int]$st.extraUsed + $tick)
        $left = $extra - $st.extraUsed
        if (& $warn $left) { Show-ChildMsg ([string]$c.childUser) "Extra game time ends in $left minute(s)." }
    }
    if ($usingExtraWeb) {
        $st.extraWebUsed = [Math]::Min($extraWeb, [int]$st.extraWebUsed + $tick)
        $left = $extraWeb - $st.extraWebUsed
        if (& $warn $left) { Show-ChildMsg ([string]$c.childUser) "Extra browser time ends in $left minute(s)." }
    }
    $st | ConvertTo-Json -Depth 5 | Set-Content -Path $State

    # one-shot popup: put text in popup.txt and the next run shows it to the child, then deletes the file
    $pf = Join-Path (Split-Path $State) 'popup.txt'
    if (Test-Path $pf) {
        try {
            $txt = (Get-Content -Path $pf -Raw).Trim()
            Remove-Item -Path $pf -Force
            if ($txt) { Show-ChildMsg ([string]$c.childUser) $txt }
        } catch { }
    }

    foreach ($p in $kill) {
        Write-GuardLog ("Killed {0} (lockdown={1} inWindow={2} used={3}/{4})" -f $p.ProcessName, $lock, $inWindow, $st.used, $budget)
        Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
    }

    # ---- activity log (never allowed to affect blocking) ----
    $killedIds = @($kill | ForEach-Object { if ($_.P) { $_.P.Id } else { $_.Id } })
    try { Write-UsageLog $procs $c $now $killedIds $limitedRunning } catch { Write-GuardLog ('usage log failed: ' + $_.Exception.Message) }
    try { Send-NewProgramAlerts $procs $c } catch { Write-GuardLog ('new program alert failed: ' + $_.Exception.Message) }
    try { Publish-Status $st $budget $appLimit $extra $extraWeb $windows $lock } catch { Write-GuardLog ('status report failed: ' + $_.Exception.Message) }
    try { Publish-NewPrograms $c } catch { Write-GuardLog ('new program list failed: ' + $_.Exception.Message) }
    try { Invoke-WebHarvest $c $now } catch { Write-GuardLog ('web log failed: ' + $_.Exception.Message) }
    exit
}

Write-Host 'Use -Install, -Uninstall, -Status or (internally) -Run.'
