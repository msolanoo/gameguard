$out = 'C:\ProgramData\GameGuard\fg\fg.json'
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
