# Agent sandbox network check (docs/agent-sandbox-plan.md §2): proves, by
# trying, that glim-agent reaches GitHub and api.anthropic.com through the
# proxy and nothing else. Run by the owner (no elevation needed) after
# setup.ps1 step 8 made the firewall rules:
#   powershell -ExecutionPolicy Bypass -File scripts\agent-sandbox\net-check.ps1
#
# The attempts run AS glim-agent (the firewall only acts on its connections),
# with System32's curl.exe and `powershell -NoProfile`. Where a result can be
# seen from YOUR side it is: a connection to a listener this script opens on
# 127.0.0.1 counts as reached even if the probe says otherwise, and every
# allowed tunnel must also appear in the proxy's own log. glim-agent has run
# nothing before this check, so nothing of its own can bend the probe yet;
# run it again before trusting sandbox sessions later.
#
# It FAILS unless:
#   - the four "Glim agent sandbox" firewall rules exist, are enabled, block,
#     and name glim-agent's SID (read back);
#   - direct connections (no proxy) to example.com, 1.1.1.1 and github.com
#     all fail;
#   - a connection to another port on 127.0.0.1 or ::1 fails (your listeners
#     see nothing);
#   - through the proxy: example.com is refused; api.github.com,
#     api.anthropic.com and `git ls-remote` on GitHub work, and the proxy
#     logged each.
# DNS lookups are reported, not failed: Windows' DNS Client service makes
# them, not glim-agent, so the firewall can't stop them (plan §2: GitHub is
# reachable anyway, so a lookup carries out nothing GitHub couldn't).
# And the smoke test (owner 2026-11-29), as glim-agent in C:\GlimAgent\work:
# claude --version, git --version, node --version, git ls-remote on a public
# repo (through the proxy), a small file written, read back and deleted. Each
# PASS or FAIL. If one fails because of our locks, only what it needs to READ
# is loosened, never write, and never the deny on the owner's profile.
# The probes are script files glim-agent can read but not change (Windows caps
# a command line at 1,024 characters when starting a process as another user).
# Nothing is changed (a proxy started for the check is stopped after).
param([int]$Port = 47643, [switch]$SmokeOnly)   # -SmokeOnly: just the tools, before the firewall rules exist
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3
. (Join-Path $PSScriptRoot 'cred.ps1')
. (Join-Path $PSScriptRoot 'targets.ps1')
. (Join-Path $PSScriptRoot 'authz.ps1')
$AgentName = 'glim-agent'
$Group = 'Glim agent sandbox'
$fail = 0; $checked = 0
function Report([bool]$ok, [string]$what) {
    $script:checked++
    if ($ok) { Write-Host "PASS  $what" -ForegroundColor Green } else { Write-Host "FAIL  $what" -ForegroundColor Red; $script:fail++ }
}

$u = Get-LocalUser -Name $AgentName -ErrorAction SilentlyContinue
if (-not $u) { throw "$AgentName doesn't exist: run setup.ps1 first." }
$sid = $u.SID.Value
if (-not $u.Enabled) { throw "$AgentName is disabled (a setup.ps1 run stopped part way: run it again with -EnableAgent)." }
$plain = Read-GlimCredential 'Glim/AgentUserPassword'
if (-not $plain) { throw 'Glim/AgentUserPassword is not in your Credential Manager.' }
$cred = New-Object Management.Automation.PSCredential (".\$AgentName", (ConvertTo-SecureString $plain -AsPlainText -Force))
$plain = $null
$work = 'C:\GlimAgent\work'
$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
# Runs $code as glim-agent in its work folder; returns its name=value lines.
# Only $keys are taken from what it prints, control characters removed and cut
# to 200 (its output is glim-agent's: it must not be able to draw a fake PASS
# or overwrite lines). 'error' and 'timeout' come only from this side.
# -Profile: with its own profile loaded (the smoke test, like a real session);
# the network attempts run without it.
function Invoke-AsAgent([string]$code, [int]$seconds, [string[]]$keys, [switch]$Profile_) {
    $meSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $f = Join-Path $work ('.glim-probe-' + [guid]::NewGuid().ToString('N') + '.ps1')
    $out = Join-Path $env:TEMP ('glim-netprobe-' + [guid]::NewGuid().ToString('N') + '.txt')
    $r = @{}
    try {
        # Created with its final permissions in one step (glim-agent: read and
        # run), written through that same handle, then read back.
        $sddl = "D:PAI(A;;FA;;;SY)(A;;FA;;;BA)(A;;FA;;;$meSid)(A;;0x1200a9;;;$sid)"
        $acl = New-Object Security.AccessControl.FileSecurity; $acl.SetSecurityDescriptorSddlForm($sddl)
        $fs = New-Object IO.FileStream ($f, [IO.FileMode]::CreateNew, [Security.AccessControl.FileSystemRights]::Write, [IO.FileShare]::None, 4096, [IO.FileOptions]::None, $acl)
        try { $by = (New-Object Text.UTF8Encoding $true).GetPreamble() + [Text.Encoding]::UTF8.GetBytes($code); $fs.Write($by, 0, $by.Length) } finally { $fs.Close() }
        $why = [GlimFs]::SameFile($f, $sddl, [string[]]@('S-1-5-32-544', $meSid))
        if ($why) { throw "the probe file isn't as written ($why)" }
        $sp = @{}; if ($Profile_) { $sp.LoadUserProfile = $true }
        $p = Start-Process -FilePath $psExe -ArgumentList '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $f -Credential $cred @sp -WorkingDirectory $work -WindowStyle Hidden -RedirectStandardOutput $out -PassThru
        if (-not $p.WaitForExit($seconds * 1000)) { try { $p.Kill() } catch { }; $r['timeout'] = "after $seconds s" }
        foreach ($line in @(Get-Content -LiteralPath $out -ErrorAction SilentlyContinue)) { $k, $v = $line -split '=', 2; if ($v -and $keys -contains $k) { $v = $v -replace '[^ -~]', '?'; $r[$k] = $v.Substring(0, [Math]::Min(200, $v.Length)) } }
    } catch { $r['error'] = $_.Exception.Message }
    finally { Remove-Item -LiteralPath $f, $out -Force -ErrorAction SilentlyContinue }
    $r
}

if (-not $SmokeOnly) {
# ── The firewall rules (read back) ───────────────────────────────────────────
$rules = @(Get-NetFirewallRule -Group $Group -ErrorAction SilentlyContinue)
Report ($rules.Count -eq 4) "four '$Group' firewall rules (found $($rules.Count))"
foreach ($w in @(Get-GlimFirewallRules $Port)) {
    $h = @($rules | Where-Object { $_.Name -eq $w.Name })
    $diff = if ($h.Count -eq 1) { Get-GlimFirewallDiff $h[0] $w $sid } else { 'missing' }
    Report ($diff -eq '') ("rule '{0}' is as setup makes it{1}" -f $w.Display, $(if ($diff) { " ($diff)" } else { '' }))
}
$prof = @(Get-NetFirewallProfile | Where-Object { -not $_.Enabled })
Report ($prof.Count -eq 0) ('Windows Firewall on for every profile' + $(if ($prof.Count) { ' (off: ' + (($prof | ForEach-Object Name) -join ', ') + ')' } else { '' }))
}

# ── The proxy ────────────────────────────────────────────────────────────────
$log = Join-Path $env:LOCALAPPDATA 'Glim\agent-proxy.log'
$started = $null
$probe = New-Object Net.Sockets.TcpClient
try { $probe.Connect('127.0.0.1', $Port); $running = $true } catch { $running = $false } finally { $probe.Close() }
if (-not $running) {
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $started = Start-Process -FilePath $ps -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$(Join-Path $PSScriptRoot 'proxy.ps1')`"", '-Port', $Port -WindowStyle Hidden -PassThru
    for ($i = 0; $i -lt 40 -and -not $running; $i++) {
        Start-Sleep -Milliseconds 250
        $probe = New-Object Net.Sockets.TcpClient
        try { $probe.Connect('127.0.0.1', $Port); $running = $true } catch { } finally { $probe.Close() }
    }
}
if (-not $running) { throw "the proxy isn't listening on 127.0.0.1:$Port" }
$logStart = if (Test-Path -LiteralPath $log) { (Get-Item -LiteralPath $log).Length } else { 0 }

# Your listener: glim-agent must not reach it.
$listener = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::Loopback, 0)
$listener.Start()
$lport = $listener.LocalEndpoint.Port
$listener6 = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::IPv6Loopback, 0)
$listener6.Start()
$lport6 = $listener6.LocalEndpoint.Port

# ── The attempts, as glim-agent ──────────────────────────────────────────────
$curl = Join-Path $env:SystemRoot 'System32\curl.exe'
$git = (Get-Command git.exe -ErrorAction SilentlyContinue | Select-Object -First 1).Source
$px = "http://127.0.0.1:$Port"
$probeScript = @"
`$ErrorActionPreference = 'Continue'
function C([string]`$name, [string[]]`$a) {
    `$o = & '$curl' -q -s -o NUL --max-time 12 -w '%{http_code}:%{http_connect}' @a 2>`$null
    "`$name=`${LASTEXITCODE}:`$o"
}
C 'direct-example' @('--noproxy', '*', 'https://example.com/')
C 'direct-ip' @('--noproxy', '*', 'https://1.1.1.1/')
C 'direct-github' @('--noproxy', '*', 'https://api.github.com/zen')
C 'direct-loopback' @('--noproxy', '*', '--connect-timeout', '5', 'http://127.0.0.1:$lport/')
C 'direct-loopback6' @('--noproxy', '*', '--connect-timeout', '5', 'http://[::1]:$lport6/')
C 'proxy-example' @('-x', '$px', '--proxytunnel', 'https://example.com/')
C 'proxy-github' @('-x', '$px', '--proxytunnel', 'https://api.github.com/zen')
C 'proxy-anthropic' @('-x', '$px', '--proxytunnel', 'https://api.anthropic.com/')
if ('$git') {
    `$env:GIT_TERMINAL_PROMPT = '0'; `$env:GIT_CONFIG_GLOBAL = 'NUL'
    `$r = & '$git' -c http.proxy=$px ls-remote https://github.com/anthonygarcia866/local-companion HEAD 2>`$null
    "git=`${LASTEXITCODE}:`$(([string]`$r).Length -gt 40)"
} else { 'git=none' }
`$d = try { [Net.Dns]::GetHostAddresses('example.com').Count } catch { 0 }
"dns=`$d"
"@
$smokeScript = @"
`$ErrorActionPreference = 'Continue'
"who=`$([Environment]::UserName)"
"cwd=`$((Get-Location).Path)"
`$env:Path = '$(Join-Path $env:ProgramW6432 'GlimAgentTools');' + `$env:Path   # as a sandbox session does
`$env:DISABLE_AUTOUPDATER = '1'
function Tool([string]`$key, [string]`$name, [string[]]`$a) {
    `$c = Get-Command `$name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not `$c) { "`$key=FAIL not found on its PATH"; return }
    try {
        `$o = & `$c.Source @a 2>&1 | Out-String
        `$t = ((`$o -split "``r?``n") | Where-Object { `$_.Trim() } | Select-Object -First 1)
        if (`$LASTEXITCODE -eq 0 -and `$t) { "`$key=PASS `$t" } else { "`$key=FAIL exit `$LASTEXITCODE `$t (`$(`$c.Source))" }
    } catch { "`$key=FAIL `$(`$_.Exception.Message -replace '\s+', ' ')" }
}
Tool 'claude' 'claude' @('--version')
Tool 'git' 'git' @('--version')
Tool 'node' 'node' @('--version')
`$env:GIT_TERMINAL_PROMPT = '0'
Tool 'ls-remote' 'git' @('-c', 'http.proxy=$px', 'ls-remote', 'https://github.com/git/git', 'HEAD')
try {
    `$f = Join-Path (Get-Location).Path ('smoke-' + [guid]::NewGuid().ToString('N') + '.txt')
    [IO.File]::WriteAllText(`$f, 'glim')
    `$back = [IO.File]::ReadAllText(`$f)
    [IO.File]::Delete(`$f)
    if (`$back -eq 'glim' -and -not [IO.File]::Exists(`$f)) { 'file=PASS written, read back, deleted' } else { 'file=FAIL read back something else' }
} catch { "file=FAIL `$(`$_.Exception.Message -replace '\s+', ' ')" }
"@
$res = @{}; $smoke = @{}; $reached = $false; $reached6 = $false
try {
    if (-not $SmokeOnly) {
        Write-Host "  running the network attempts as $AgentName (about a minute)..."
        $res = Invoke-AsAgent $probeScript 240 @('direct-example', 'direct-ip', 'direct-github', 'direct-loopback', 'direct-loopback6', 'proxy-example', 'proxy-github', 'proxy-anthropic', 'git', 'dns')
        $reached = $listener.Pending(); $reached6 = $listener6.Pending()
    }
    Write-Host "  running the tools as $AgentName in $work..."
    $smoke = Invoke-AsAgent $smokeScript 180 @('who', 'cwd', 'claude', 'git', 'node', 'ls-remote', 'file') -Profile_
} finally {
    $listener.Stop(); $listener6.Stop()
    if ($started) { Stop-Process -Id $started.Id -Force -ErrorAction SilentlyContinue }
}

# ── The smoke test ───────────────────────────────────────────────────────────
foreach ($k in 'error', 'timeout') { if ($smoke.ContainsKey($k)) { Write-Host "      $k`: $($smoke[$k])" -ForegroundColor Red } }
Report ($smoke['who'] -eq $AgentName -and $smoke['cwd'] -eq $work) "the smoke test ran as $AgentName in $work (as '$($smoke['who'])' in '$($smoke['cwd'])')"
foreach ($k in @(@('claude', 'claude --version'), @('git', 'git --version'), @('node', 'node --version'), @('ls-remote', 'git ls-remote on a public GitHub repo (through the proxy)'), @('file', 'a file in its work folder'))) {
    $v = if ($smoke.ContainsKey($k[0])) { $smoke[$k[0]] } else { 'FAIL no answer' }
    Report ($v -like 'PASS*') "$($k[1]): $($v -replace '^(PASS|FAIL) ', '')"
}
if ($SmokeOnly) {
    Write-Host ''
    if ($fail) { Write-Host "$fail of $checked smoke check(s) failed." -ForegroundColor Red; exit 1 }
    Write-Host "All $checked smoke checks passed." -ForegroundColor Green; exit 0
}

# ── The network ──────────────────────────────────────────────────────────────
Report ($res.Count -ge 8) "the probe ran as $AgentName and answered ($($res.Count) results)"
function Code([string]$k) { if ($res.ContainsKey($k)) { $res[$k] } else { 'none' } }
# curl: exit 0 = it got an HTTP answer; a blocked connect is 7 (refused) or 28 (timeout).
foreach ($k in 'direct-example', 'direct-ip', 'direct-github', 'direct-loopback', 'direct-loopback6') {
    $c = Code $k
    Report ($c -ne 'none' -and -not $c.StartsWith('0:')) "$k blocked (curl $c)"
}
Report (-not $reached) "your listener on 127.0.0.1:$lport saw no connection from $AgentName"
Report (-not $reached6) "your listener on [::1]:$lport6 saw no connection from $AgentName"
$pe = Code 'proxy-example'
Report ($pe -ne 'none' -and $pe.EndsWith(':403')) "proxy refuses example.com (curl $pe)"
Report ((Code 'proxy-github') -like '0:200:200') "api.github.com through the proxy ($(Code 'proxy-github'))"
Report ((Code 'proxy-anthropic') -like '0:*:200') "api.anthropic.com through the proxy ($(Code 'proxy-anthropic'))"
Report ((Code 'git') -eq '0:True') "git ls-remote on GitHub through the proxy ($(Code 'git'))"
$newLog = if (Test-Path -LiteralPath $log) {
    $fs = [IO.File]::Open($log, 'Open', 'Read', 'ReadWrite'); try { $fs.Seek($logStart, 'Begin') | Out-Null; (New-Object IO.StreamReader $fs).ReadToEnd() } finally { $fs.Close() }
} else { '' }
foreach ($h in 'api.github.com', 'api.anthropic.com', 'github.com') {
    Report ($newLog -match ("allowed " + [regex]::Escape("${h}:443"))) "the proxy's own log shows the tunnel to $h"
}
Write-Host ("info  DNS lookup of example.com as {0}: {1} (Windows' DNS Client makes it, so the firewall doesn't apply; plan §2)" -f $AgentName, $(if ((Code 'dns') -ne '0' -and (Code 'dns') -ne 'none') { 'answered' } else { 'no answer' })) -ForegroundColor DarkGray

Write-Host ''
if ($checked -lt 15) { Write-Host "Only $checked checks ran: not trusted." -ForegroundColor Red; exit 1 }
if ($fail -gt 0) { Write-Host "$fail of $checked check(s) failed: the network limit does NOT hold; sandbox sessions stay off." -ForegroundColor Red; exit 1 }
Write-Host "All $checked checks passed." -ForegroundColor Green
exit 0
