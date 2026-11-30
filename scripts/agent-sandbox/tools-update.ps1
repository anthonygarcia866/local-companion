# Updates glim-agent's own copy of Claude Code (owner 2026-11-29):
#   C:\Program Files\GlimAgentTools\claude.exe
# to the version the owner has. tools.ps1 installs this file there (admin-only
# write) with the two __PLACEHOLDERS__ filled in, and a scheduled task runs it
# as SYSTEM: a Glim runbook (level "phone") may START the task, nothing more.
# It takes no input, so starting it can only ever do this one thing:
#   copy the owner's claude.exe to an admin-only staging folder, check THAT
#   copy (Windows says its signature is valid and Anthropic's), then put it in
#   place. The owner's file can be changed by anything running as the owner, so
#   nothing is taken from it but the bytes that pass that check.
# SYSTEM, not "highest privileges as the owner": an elevated PowerShell in the
# owner's account would load what the owner's own environment variables name,
# which anything running as the owner could set. No network.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3
$src = '__SRC__'
$dir = '__DIR__'
$staging = Join-Path $dir 'staging'
$dest = Join-Path $dir 'claude.exe'
$resultFile = Join-Path $dir 'update-result.json'
$res = @{ ok = $false; version = ''; sha256 = ''; error = ''; at = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ') }
try {
    foreach ($f in @(Get-ChildItem -LiteralPath $staging -Force)) { [IO.File]::Delete($f.FullName) }
    foreach ($f in @(Get-ChildItem -LiteralPath $dir -Filter 'claude-*.exe' -Force)) { try { [IO.File]::Delete($f.FullName) } catch { } }   # an old one still running stays until next time
    $at = [IO.File]::GetAttributes($src)
    if ($at -band ([IO.FileAttributes]::ReparsePoint -bor [IO.FileAttributes]::Directory)) { throw 'the source is not a plain file' }
    $t = Join-Path $staging ('claude-' + [guid]::NewGuid().ToString('N') + '.exe')
    $in = New-Object IO.FileStream ($src, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    try {
        if ($in.Length -lt 1MB -or $in.Length -gt 1GB) { throw 'the source has an unexpected size' }
        $out = New-Object IO.FileStream ($t, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try { $in.CopyTo($out) } finally { $out.Close() }
    } finally { $in.Close() }
    $sig = Get-AuthenticodeSignature -LiteralPath $t
    if ($sig.Status -ne 'Valid') { throw "its signature isn't valid ($($sig.Status))" }
    $name = $sig.SignerCertificate.GetNameInfo([Security.Cryptography.X509Certificates.X509NameType]::SimpleName, $false)
    if ($name -cne 'Anthropic, PBC') { throw 'it is not signed by Anthropic, PBC' }
    $vi = (Get-Item -LiteralPath $t).VersionInfo
    if ($vi.ProductName -ne 'Claude Code') { throw 'it is not Claude Code' }
    $sha = (Get-FileHash -LiteralPath $t -Algorithm SHA256).Hash
    # Into place under a new name first (a copy takes the folder's own
    # permissions: everyone may run it, only admins change it), then swapped.
    $new = Join-Path $dir ('claude-' + [guid]::NewGuid().ToString('N') + '.exe')
    [IO.File]::Copy($t, $new)
    [IO.File]::Delete($t)
    if (Test-Path -LiteralPath $dest) { [IO.File]::Move($dest, (Join-Path $dir ('claude-old-' + [guid]::NewGuid().ToString('N') + '.exe'))) }   # works while it is running
    [IO.File]::Move($new, $dest)
    if ((Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash -ne $sha) { throw 'the copy differs from what was checked' }
    $res.ok = $true; $res.version = $vi.ProductVersion; $res.sha256 = $sha
} catch { $res.error = ($_.Exception.Message -replace '[^\x20-\x7e]', '?') }
[IO.File]::WriteAllText($resultFile, ($res | ConvertTo-Json -Compress))
if (-not $res.ok) { exit 1 }
