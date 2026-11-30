# glim-agent's own tools (owner 2026-11-29): a copy of Claude Code it may run
# but not change, in C:\Program Files\GlimAgentTools, and the task that updates
# it. The owner's own claude.exe is in the owner's profile, which glim-agent is
# denied and stays denied. Run once by the owner, ELEVATED:
#   powershell -ExecutionPolicy Bypass -File scripts\agent-sandbox\tools.ps1 [-DryRun]
#   powershell -ExecutionPolicy Bypass -File scripts\agent-sandbox\tools.ps1 -Remove
# Makes the folder (SYSTEM, Administrators full; Users read and run), a staging
# folder in it (SYSTEM, Administrators only), installs tools-update.ps1 there,
# and registers the task \Glim\GlimAgentTools update (as SYSTEM, no trigger,
# 5 minutes at most): only SYSTEM and Administrators may change it, and the
# owner may read and start it. Then runs it once. Safe to run again.
# PATH isn't touched (a machine PATH entry would shadow the owner's own claude):
# sandbox sessions put the folder on glim-agent's PATH themselves.
[CmdletBinding()]
param([switch]$DryRun, [switch]$Remove)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3
. (Join-Path $PSScriptRoot 'targets.ps1')
. (Join-Path $PSScriptRoot 'authz.ps1')
$dir = Join-Path $env:ProgramW6432 'GlimAgentTools'
$staging = Join-Path $dir 'staging'
$taskFolder = '\Glim'; $taskName = 'GlimAgentTools update'
$id = [Security.Principal.WindowsIdentity]::GetCurrent()
$isAdmin = (New-Object Security.Principal.WindowsPrincipal $id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin -and -not $DryRun) { throw 'Run this from an elevated PowerShell (Run as administrator).' }
function Act([string]$what, [scriptblock]$do) { if ($DryRun) { Write-Host "  would: $what" -ForegroundColor Yellow } else { Write-Host "  doing: $what"; & $do } }
$svc = New-Object -ComObject Schedule.Service
$svc.Connect()

if ($Remove) {
    Act "remove the task $taskFolder\$taskName" { try { $svc.GetFolder($taskFolder).DeleteTask($taskName, 0) } catch { Write-Host '    (not there)' } }
    if ([GlimFs]::IsRealDir($dir)) { Act "delete $dir" { cmd /c rd /s /q "$dir"; if (Test-Path -LiteralPath $dir) { throw "$dir is still there (claude running?)" } } }
    return
}

$src = Join-Path $env:APPDATA 'npm\node_modules\@anthropic-ai\claude-code\bin\claude.exe'
if (-not (Test-Path -LiteralPath $src -PathType Leaf)) { throw "your claude.exe isn't at $src" }
$dirSddl = 'D:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1200a9;;;BU)'
$stSddl = 'D:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)'
$owners = [string[]]@('S-1-5-18', 'S-1-5-32-544')
foreach ($p in @(@($dir, $dirSddl), @($staging, $stSddl))) {
    $why = if ([GlimFs]::Exists($p[0]) -eq 0) { 'missing' } else { [GlimFs]::SameDir($p[0], $p[1], $owners) }
    if ($why -eq '') { Write-Host "  already set: $($p[0])" }
    elseif ($why -eq 'missing') { Act "create $($p[0])" { $rc = [GlimFs]::CreateDirSddl($p[0], "O:BA$($p[1])"); if ($rc -ne 0) { throw "couldn't create $($p[0]) (error $rc)" } } }
    else { throw "$($p[0]) exists but isn't as this script makes it ($why). Run tools.ps1 -Remove first." }
}
$q = { param($x) $x.Replace("'", "''") }
Act "install $dir\update.ps1" {
    $code = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'tools-update.ps1')).Replace('__SRC__', (& $q $src)).Replace('__DIR__', (& $q $dir))
    [IO.File]::WriteAllText((Join-Path $dir 'update.ps1'), $code, (New-Object Text.UTF8Encoding $true))
}
Act "register the task $taskFolder\$taskName (as SYSTEM; you may start it, not change it)" {
    $sddl = "O:BAG:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)(A;;GRGX;;;$($id.User.Value))"
    try { $folder = $svc.GetFolder($taskFolder) } catch { $folder = $svc.GetFolder('\').CreateFolder('Glim', 'O:BAG:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;GRGX;;;BU)') }
    $d = $svc.NewTask(0)
    $d.RegistrationInfo.Description = 'Copies the owner''s signed claude.exe to C:\Program Files\GlimAgentTools for glim-agent (local-companion, scripts/agent-sandbox).'
    $d.Principal.UserId = 'S-1-5-18'; $d.Principal.LogonType = 5; $d.Principal.RunLevel = 1
    $d.Settings.ExecutionTimeLimit = 'PT5M'; $d.Settings.MultipleInstances = 2; $d.Settings.AllowDemandStart = $true
    $d.Settings.DisallowStartIfOnBatteries = $false; $d.Settings.StopIfGoingOnBatteries = $false
    $a = $d.Actions.Create(0)
    $a.Path = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $a.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$dir\update.ps1`""
    $a.WorkingDirectory = $dir
    [void]$folder.RegisterTaskDefinition($taskName, $d, 6, $null, $null, 5, $sddl)
}
if (-not $DryRun) {
    & (Join-Path $PSScriptRoot 'tools-run.ps1')
    exit $LASTEXITCODE
}
