# Asks for glim-agent's Claude Code to be the owner's version, starts the update
# task (tools.ps1 registered it) and reports. Not elevated: what the Glim runbook
# runs (ps_script, remote level "phone": Face ID for a remote run). All it hands
# over is a version number; the task downloads and checks everything itself.
# Exit 0 = the copy is that version.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3
$dir = Join-Path $env:ProgramW6432 'GlimAgentTools'
$resultFile = Join-Path $dir 'update-result.json'
$mine = Join-Path $env:APPDATA 'npm\node_modules\@anthropic-ai\claude-code\bin\claude.exe'
if (-not (Test-Path -LiteralPath $mine -PathType Leaf)) { Write-Output "Your claude.exe isn't at $mine."; exit 2 }
$m = [regex]::Match([string](Get-Item -LiteralPath $mine).VersionInfo.ProductVersion, '\A([0-9]{1,5}\.[0-9]{1,5}\.[0-9]{1,5})(\.0)?\z')
if (-not $m.Success) { Write-Output "Your claude.exe has an unexpected version."; exit 2 }
$v = $m.Groups[1].Value
try {
    $svc = New-Object -ComObject Schedule.Service; $svc.Connect()
    $task = $svc.GetFolder('\Glim').GetTask('GlimAgentTools update')
} catch { Write-Output "The update task isn't installed (tools.ps1, elevated)."; exit 2 }
$k = 'HKCU:\Software\Glim\AgentSandbox'
if (-not (Test-Path $k)) { New-Item -Path $k -Force | Out-Null }
New-ItemProperty -Path $k -Name ClaudeVersion -Value $v -PropertyType String -Force | Out-Null
$before = if (Test-Path -LiteralPath $resultFile) { (Get-Item -LiteralPath $resultFile).LastWriteTimeUtc } else { [DateTime]::MinValue }
[void]$task.Run($null)
$end = (Get-Date).AddMinutes(25)
$r = $null
while ((Get-Date) -lt $end) {
    Start-Sleep -Seconds 1
    if ($task.State -eq 4 -or $task.State -eq 2) { continue }   # running, queued
    if ((Test-Path -LiteralPath $resultFile) -and (Get-Item -LiteralPath $resultFile).LastWriteTimeUtc -gt $before) { $r = [IO.File]::ReadAllText($resultFile) | ConvertFrom-Json; break }
}
if (-not $r) { Write-Output 'The update task gave no result in 25 minutes.'; exit 1 }
if (-not $r.ok) { Write-Output "Not updated: $($r.error)"; exit 1 }
Write-Output "glim-agent's Claude Code is $($r.version) (was $(if ($r.old) { $r.old } else { 'not installed' })); yours is $v."
if ($r.version -ne $v) { exit 1 }
exit 0
