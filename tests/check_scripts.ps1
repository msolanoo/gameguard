# Fails if any PowerShell script in the repository does not parse.
$failed = $false
foreach ($file in Get-ChildItem -Path (Split-Path $PSScriptRoot) -Filter *.ps1 -Recurse) {
    $errors = $null
    [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$errors) | Out-Null
    if ($errors) { $failed = $true; $errors | ForEach-Object { Write-Host "$($file.Name): $_" } }
    else { Write-Host "OK $($file.Name)" }
}
if ($failed) { exit 1 }
