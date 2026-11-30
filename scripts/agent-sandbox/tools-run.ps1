# Starts the task that updates glim-agent's copy of Claude Code (tools.ps1
# registered it) and reports how it went. Not elevated: what the Glim runbook
# runs (ps_script, remote level "phone": Face ID on every remote run). It can
# only start that fixed task. Exit 0 = the copy is the same file as the owner's.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3
$dir = Join-Path $env:ProgramW6432 'GlimAgentTools'
$resultFile = Join-Path $dir 'update-result.json'
$mine = Join-Path $env:APPDATA 'npm\node_modules\@anthropic-ai\claude-code\bin\claude.exe'
try {
    $svc = New-Object -ComObject Schedule.Service; $svc.Connect()
    $task = $svc.GetFolder('\Glim').GetTask('GlimAgentTools update')
} catch { Write-Output "The update task isn't installed (tools.ps1, elevated)."; exit 2 }
$before = if (Test-Path -LiteralPath $resultFile) { (Get-Item -LiteralPath $resultFile).LastWriteTimeUtc } else { [DateTime]::MinValue }
[void]$task.Run($null)
$end = (Get-Date).AddMinutes(5)
$r = $null
while ((Get-Date) -lt $end) {
    Start-Sleep -Milliseconds 500
    if ($task.State -eq 4 -or $task.State -eq 2) { continue }   # running, queued
    if ((Test-Path -LiteralPath $resultFile) -and (Get-Item -LiteralPath $resultFile).LastWriteTimeUtc -gt $before) { $r = [IO.File]::ReadAllText($resultFile) | ConvertFrom-Json; break }
}
if (-not $r) { Write-Output 'The update task gave no result in 5 minutes.'; exit 1 }
if (-not $r.ok) { Write-Output "Not updated: $($r.error)"; exit 1 }
$same = (Get-FileHash -LiteralPath $mine -Algorithm SHA256).Hash -eq $r.sha256
Write-Output "glim-agent's Claude Code is $($r.version)$(if ($same) { ', the same file as yours' } else { ', but yours changed meanwhile: run again' })."
if (-not $same) { exit 1 }
exit 0
