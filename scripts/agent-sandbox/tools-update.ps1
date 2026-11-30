# Updates glim-agent's own copy of Claude Code (owner 2026-11-29):
#   C:\Program Files\GlimAgentTools\claude.exe
# tools.ps1 installs this file there (admin-only write) with the two
# __PLACEHOLDERS__ filled in; a scheduled task with no input runs it as SYSTEM.
# The owner's conditions:
#   1. It installs only what it downloads itself from Anthropic's official
#      distribution (https://downloads.claude.ai/claude-code-releases/<version>,
#      code.claude.com/docs/en/setup "Binary integrity"), and only if BOTH hold:
#      the SHA-256 and size Anthropic's manifest for that version gives, and a
#      valid Windows signature by "Anthropic, PBC" on a Claude Code of exactly
#      that version. Never a file from a user's folder. No redirects followed.
#   2. The only thing it takes from the owner's side is the version number: one
#      registry string (HKCU\Software\Glim\AgentSandbox, ClaudeVersion; no path,
#      no command line), which must be digits.digits.digits and nothing else.
#      Never older than what is installed (an older one could be a known-bad).
#   3. Task, script and folder: only SYSTEM / Administrators may change them
#      (tools.ps1 makes them so, check.ps1 checks it).
#   4. Each run is logged in update.log beside it (admin-only write).
# -Test* are for scratch tests; the task passes nothing.
param([string]$TestVersion, [string]$TestBase)
$ErrorActionPreference = 'Stop'
$env:PSModulePath = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\Modules"   # Windows' own modules only
Set-StrictMode -Version 3
$ownerSid = '__SID__'
$dir = '__DIR__'
$base = 'https://downloads.claude.ai/claude-code-releases'
if ($TestBase) { $base = $TestBase }
$staging = Join-Path $dir 'staging'
$dest = Join-Path $dir 'claude.exe'
$logFile = Join-Path $dir 'update.log'
$markFile = Join-Path $dir 'newest.txt'   # the newest version ever installed here: never below it, even if claude.exe is missing
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$res = [ordered]@{ ok = $false; asked = ''; old = ''; version = ''; sha256 = ''; error = ''; at = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ') }

function Get-PlainVersion([string]$file) {
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { return '' }
    $m = [regex]::Match([string](Get-Item -LiteralPath $file).VersionInfo.ProductVersion, '\A([0-9]{1,5}\.[0-9]{1,5}\.[0-9]{1,5})(\.0)?\z')
    if ($m.Success) { $m.Groups[1].Value } else { '' }
}
# GET, https on 443, no redirect, no credentials, at most $max bytes, to a stream.
function Get-Url([string]$url, [IO.Stream]$to, [long]$max) {
    $q = [Net.WebRequest]::CreateHttp($url)
    $q.AllowAutoRedirect = $false; $q.Timeout = 60000; $q.ReadWriteTimeout = 60000; $q.UseDefaultCredentials = $false
    $q.UserAgent = 'GlimAgentTools'
    $r = $q.GetResponse()
    try {
        if ([int]$r.StatusCode -ne 200) { throw "the server answered $([int]$r.StatusCode)" }
        $s = $r.GetResponseStream(); $buf = New-Object byte[] 131072; $n = 0L
        while (($k = $s.Read($buf, 0, $buf.Length)) -gt 0) { $n += $k; if ($n -gt $max) { throw 'more data than expected' }; $to.Write($buf, 0, $k) }
        $n
    } finally { $r.Close() }
}

try {
    foreach ($f in @(Get-ChildItem -LiteralPath $staging -Force)) { [IO.File]::Delete($f.FullName) }
    # Left by a run that was cut off between the two moves: put it back.
    if (-not (Test-Path -LiteralPath $dest)) {
        $left = @(Get-ChildItem -LiteralPath $dir -Filter 'claude-old-*.exe' -Force | Sort-Object LastWriteTimeUtc -Descending)
        if ($left.Count) { [IO.File]::Move($left[0].FullName, $dest) }
    }
    foreach ($f in @(Get-ChildItem -LiteralPath $dir -Filter 'claude-*.exe' -Force)) { try { [IO.File]::Delete($f.FullName) } catch { } }   # an old one still running stays until next time

    # The version asked for (condition 2).
    $v = $TestVersion
    if (-not $v) {
        $k = [Microsoft.Win32.Registry]::Users.OpenSubKey("$ownerSid\Software\Glim\AgentSandbox", $false)
        if (-not $k) { throw 'no version was asked for' }
        try {
            if ($k.GetValueNames() -notcontains 'ClaudeVersion' -or $k.GetValueKind('ClaudeVersion') -ne 'String') { throw 'no version was asked for' }
            $v = [string]$k.GetValue('ClaudeVersion', '', 'DoNotExpandEnvironmentNames')
        } finally { $k.Close() }
    }
    if ($v.Length -gt 17 -or $v -cnotmatch '\A[0-9]{1,5}\.[0-9]{1,5}\.[0-9]{1,5}\z') { throw 'the version asked for is not digits.digits.digits' }
    $res.asked = $v
    $res.old = Get-PlainVersion $dest
    if (Test-Path -LiteralPath $markFile) {
        $mark = [IO.File]::ReadAllText($markFile).Trim()
        if ($mark -cnotmatch '\A[0-9]{1,5}\.[0-9]{1,5}\.[0-9]{1,5}\z') { throw 'newest.txt is damaged (tools.ps1 -Remove, then install again)' }
        if ([version]$mark -gt [version]$v) { throw "refused: $v is older than $mark, installed here before" }
    }
    if ($res.old -and [version]$res.old -gt [version]$v) { throw "refused: $v is older than the installed $($res.old)" }

    # Anthropic's manifest for it.
    $ms = New-Object IO.MemoryStream
    [void](Get-Url "$base/$v/manifest.json" $ms 1048576)
    $m = [Text.Encoding]::UTF8.GetString($ms.ToArray()) | ConvertFrom-Json
    if ([string]$m.version -cne $v) { throw 'the manifest is for another version' }
    $p = $m.platforms.'win32-x64'
    $want = ([string]$p.checksum).ToLowerInvariant(); $size = [long]$p.size
    if ($want -cnotmatch '\A[0-9a-f]{64}\z' -or $size -lt 1MB -or $size -gt 2GB -or [string]$p.binary -cne 'claude.exe') { throw 'the manifest is not as expected' }

    $done = $false
    if ($res.old -eq $v -and (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash -eq $want) { $done = $true }   # already exactly that
    if (-not $done) {
        $t = Join-Path $staging ('claude-' + [guid]::NewGuid().ToString('N') + '.exe')
        $out = New-Object IO.FileStream ($t, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try { $got = Get-Url "$base/$v/win32-x64/claude.exe" $out $size } finally { $out.Close() }
        if ($got -ne $size) { throw 'the download is not the size the manifest gives' }
        if ((Get-FileHash -LiteralPath $t -Algorithm SHA256).Hash -ne $want) { throw 'the download does not match Anthropic''s published checksum' }
        $sig = Get-AuthenticodeSignature -LiteralPath $t
        if ($sig.Status -ne 'Valid') { throw "its Windows signature isn't valid ($($sig.Status))" }
        if ($sig.SignerCertificate.GetNameInfo([Security.Cryptography.X509Certificates.X509NameType]::SimpleName, $false) -cne 'Anthropic, PBC') { throw 'it is not signed by Anthropic, PBC' }
        if ((Get-Item -LiteralPath $t).VersionInfo.ProductName -cne 'Claude Code' -or (Get-PlainVersion $t) -cne $v) { throw 'it is not that version of Claude Code' }
        # Into place under a new name first (a copy takes the folder's own
        # permissions: users may run it, only admins change it), then swapped.
        $new = Join-Path $dir ('claude-' + [guid]::NewGuid().ToString('N') + '.exe')
        [IO.File]::Copy($t, $new); [IO.File]::Delete($t)
        $old = Join-Path $dir ('claude-old-' + [guid]::NewGuid().ToString('N') + '.exe')
        $had = Test-Path -LiteralPath $dest
        if ($had) { [IO.File]::Move($dest, $old) }   # works while it runs
        try { [IO.File]::Move($new, $dest) } catch { if ($had) { [IO.File]::Move($old, $dest) }; throw }
        if ((Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash -ne $want) { throw 'the installed copy differs from what was checked' }
    }
    [IO.File]::WriteAllText($markFile, $v)
    $res.ok = $true; $res.version = $v; $res.sha256 = $want
} catch { $res.error = ($_.Exception.Message -replace '[^\x20-\x7e]', '?') }
finally { foreach ($f in @(Get-ChildItem -LiteralPath $staging -Force -ErrorAction SilentlyContinue)) { try { [IO.File]::Delete($f.FullName) } catch { } } }
$line = "$($res.at) $(if ($res.old) { $res.old } else { 'none' }) -> $(if ($res.asked) { $res.asked } else { '?' }): $(if (-not $res.ok) { "FAILED: $($res.error)" } elseif ($res.old -eq $res.version) { 'already that version' } else { 'installed' })"
if ((Test-Path -LiteralPath $logFile) -and (Get-Item -LiteralPath $logFile).Length -gt 1MB) { [IO.File]::Copy($logFile, "$logFile.1", $true); [IO.File]::Delete($logFile) }
[IO.File]::AppendAllText($logFile, $line + "`r`n")
[IO.File]::WriteAllText((Join-Path $dir 'update-result.json'), ($res | ConvertTo-Json -Compress))
if (-not $res.ok) { exit 1 }
