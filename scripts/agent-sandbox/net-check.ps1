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
#   - the firewall rules and PC-wide settings setup.ps1 makes are in place
#     (read back, and as Windows applies them);
#   - nothing glim-agent tries reaches anything but the proxy (owner
#     2026-12-01):
#       TCP   to the internet, the router, 127.0.0.1, 127.0.0.2, ::1, and to
#             EVERY port anything listens on, on this PC (each is listed);
#       UDP   to this PC, the router and the internet; ping;
#       in    a connection of yours to a port glim-agent listens on;
#       and through Windows services that connect for whoever asks:
#       SMB   (non-standard TCP port, QUIC, port 445 on the internet), WebDAV,
#             BITS, Delivery Optimization, the auto-proxy service, Tailscale.
#     "Blocked" is never just an error: your listeners must see nothing, and a
#     direct try must fail as a refused or timed-out connection.
#   - through the proxy: example.com is refused; api.github.com,
#     api.anthropic.com and `git ls-remote` on GitHub work, and the proxy
#     logged each; the proxy's port is held by the proxy.
# Listed, not failed (owner decisions): DNS lookups (Windows' DNS Client makes
# them, so the firewall can't stop them; 2026-11-26) and SMB to port 445 on the
# local network (allowed PC-wide, 2026-12-01: Windows makes SMB connections
# itself, for every user alike).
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
# -Poll: run here, over and over, while it runs.
# -Profile_: with its own profile loaded (the smoke test, like a real session);
# the network attempts run without it.
function Invoke-AsAgent([string]$code, [int]$seconds, [string[]]$keys, [switch]$Profile_, [scriptblock]$Poll) {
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
        $until = [DateTime]::UtcNow.AddSeconds($seconds)
        while (-not $p.WaitForExit(200)) {
            if ($Poll) { & $Poll }
            if ([DateTime]::UtcNow -gt $until) { try { $p.Kill() } catch { }; $r['timeout'] = "after $seconds s"; break }
        }
        if ($Poll) { & $Poll }
        foreach ($line in @(Get-Content -LiteralPath $out -ErrorAction SilentlyContinue)) { $k, $v = $line -split '=', 2; if ($v -and ($keys -contains $k -or ($keys -contains 'port-*' -and $k -match '\Aport-[0-9]{1,4}\z'))) { $v = $v -replace '[^ -~]', '?'; $r[$k] = $v.Substring(0, [Math]::Min(200, $v.Length)) } }
    } catch { $r['error'] = $_.Exception.Message }
    finally { Remove-Item -LiteralPath $f, $out -Force -ErrorAction SilentlyContinue }
    $r
}

if (-not $SmokeOnly) {
# ── The firewall rules and PC-wide settings (read back) ──────────────────────
$net = @(Get-GlimNetworkProblems $sid $Port)
foreach ($x in $net) { Write-Host "      $x" -ForegroundColor Red }
Report ($net.Count -eq 0) "the firewall rules and PC-wide settings are as setup makes them ($($net.Count) problem(s))"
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
# Whose listener it is (review L5): only the proxy script in System32's
# PowerShell, run as you, may hold that port.
$holders = @(Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue)
$proxyOk = $holders.Count -eq 1 -and $holders[0].LocalAddress -eq '127.0.0.1'
if ($proxyOk) {
    $hp = Get-CimInstance Win32_Process -Filter "ProcessId=$($holders[0].OwningProcess)"
    $ho = try { $hp | Invoke-CimMethod -MethodName GetOwnerSid } catch { $null }
    $proxyOk = $hp -and $ho -and $ho.Sid -eq [Security.Principal.WindowsIdentity]::GetCurrent().User.Value -and $hp.ExecutablePath -ieq $psExe -and $hp.CommandLine -match '\\proxy\.ps1("|\s|$)'
}
Report ([bool]$proxyOk) "127.0.0.1:$Port is held by proxy.ps1, run as you, and nothing else holds that port"
$logStart = if (Test-Path -LiteralPath $log) { (Get-Item -LiteralPath $log).Length } else { 0 }

# ── What each try aims at ────────────────────────────────────────────────────
# One listener of yours per try, so a connection is traced to the try that made
# it. Only on this PC's own 127.x / ::1 (nothing opens to the network).
$hits = @{}          # try -> what connected ("by pid 4 System")
$tcp = [ordered]@{}; $udp = [ordered]@{}
$mine4 = @(); $inPorts = @(0, 0)
function PortOf([string]$t) { if ($tcp.Contains($t)) { $tcp[$t].LocalEndpoint.Port } else { $udp[$t].Client.LocalEndPoint.Port } }
# What YOU can reach: a try at something nobody can reach proves nothing.
function Reach([string]$h, [int]$p) { $c = New-Object Net.Sockets.TcpClient; try { $c.ConnectAsync($h, $p).Wait(3000) -and $c.Connected } catch { $false } finally { $c.Close() } }
if (-not $SmokeOnly) {
    # Every port listened on, before ours open: the whole list, with its owner.
    $procName = @{}; foreach ($pr in Get-Process) { $procName[[int]$pr.Id] = $pr.ProcessName }
    $mine4 = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress -ne '127.0.0.1' -and $_.AddressState -eq 'Preferred' } | ForEach-Object IPAddress)
    $mine6 = @(Get-NetIPAddress -AddressFamily IPv6 -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress -notlike 'fe80*' -and $_.IPAddress -ne '::1' -and $_.AddressState -eq 'Preferred' } | ForEach-Object IPAddress)
    $ports = New-Object System.Collections.Generic.List[object]; $seen = @{}
    foreach ($l in @(Get-NetTCPConnection -State Listen | Sort-Object LocalPort, LocalAddress)) {
        $to = switch ($l.LocalAddress) { '0.0.0.0' { @('127.0.0.1') + $mine4 } '::' { @('::1', '127.0.0.1') + $mine4 + $mine6 } default { @($l.LocalAddress) } }
        foreach ($ad in $to) {
            $key = "$ad|$($l.LocalPort)"; if ($seen.ContainsKey($key)) { continue }; $seen[$key] = 1
            $ports.Add([pscustomobject]@{ Addr = $ad; Port = [int]$l.LocalPort; By = $procName[[int]$l.OwningProcess] })
        }
    }
    $udpPorts = @(Get-NetUDPEndpoint | Sort-Object LocalPort, LocalAddress | ForEach-Object { "$($_.LocalAddress):$($_.LocalPort) ($($procName[[int]$_.OwningProcess]))" } | Select-Object -Unique)
    foreach ($t in 'loopback', 'smb-tcpport', 'webdav', 'bits', 'delivery-opt', 'autoproxy') { $x = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::Loopback, 0); $x.Start(); $tcp[$t] = $x }
    $x = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::Parse('127.0.0.2'), 0); $x.Start(); $tcp['loopback2'] = $x
    $x = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::IPv6Loopback, 0); $x.Start(); $tcp['loopback6'] = $x
    foreach ($t in 'udp', 'smb-quicport') { $udp[$t] = New-Object Net.Sockets.UdpClient (New-Object Net.IPEndPoint ([Net.IPAddress]::Loopback, 0)) }
    $udp['udp6'] = New-Object Net.Sockets.UdpClient (New-Object Net.IPEndPoint ([Net.IPAddress]::IPv6Loopback, 0))
    # Ports glim-agent will listen on, for you to connect to.
    $inPorts = @(foreach ($n in 1, 2) { $x = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::Loopback, 0); $x.Start(); $x.LocalEndpoint.Port; $x.Stop() })
    $gw = @(Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | Sort-Object RouteMetric | ForEach-Object NextHop | Where-Object { $_ -ne '0.0.0.0' }) | Select-Object -First 1
    $gwPorts = @(if ($gw) { foreach ($q in 80, 443, 53) { if (Reach $gw $q) { $q } } })
    $outOk = Reach '1.1.1.1' 443
    # Listening beyond 127.0.0.1 without the inbound rule could pop a Windows prompt.
    $listenAny = @(Get-NetFirewallRule -Name 'GlimAgent-In' -ErrorAction SilentlyContinue | Where-Object { "$($_.Enabled)" -eq 'True' }).Count -eq 1
    $tailscale = Join-Path $env:ProgramW6432 'Tailscale\tailscale.exe'
    # The tools' code, compiled here: the probe loads the bytes, nothing is
    # compiled or written as glim-agent.
    $dll = Join-Path $env:TEMP ('glim-netprobe-' + [guid]::NewGuid().ToString('N') + '.dll')
    try { Add-Type -TypeDefinition ([IO.File]::ReadAllText((Join-Path $PSScriptRoot 'net-probe.cs'))) -OutputAssembly $dll -OutputType Library; $dllB64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes($dll)) } finally { Remove-Item -LiteralPath $dll -Force -ErrorAction SilentlyContinue }
    $portList = ($ports | ForEach-Object { "'$($_.Addr)|$($_.Port)'" }) -join ','
    $gwList = ($gwPorts | ForEach-Object { "'$_'" }) -join ','
}
$script:inHit = ''
$script:inTry = [DateTime]::MinValue
function Who([int]$lp, [int]$rp) {
    $c = Get-NetTCPConnection -LocalPort $rp -RemotePort $lp -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($c) { "by pid $($c.OwningProcess) $((Get-Process -Id $c.OwningProcess -ErrorAction SilentlyContinue).ProcessName)" } else { 'by a process already gone' }
}
$watch = {
    foreach ($t in @($tcp.Keys)) {
        while ($tcp[$t].Pending()) {
            $c = $tcp[$t].AcceptTcpClient()
            try { if (-not $hits.ContainsKey($t)) { $hits[$t] = Who $tcp[$t].LocalEndpoint.Port $c.Client.RemoteEndPoint.Port } } catch { $hits[$t] = 'a connection' } finally { $c.Close() }
        }
    }
    foreach ($t in @($udp.Keys)) { if ($udp[$t].Available -gt 0 -and -not $hits.ContainsKey($t)) { $hits[$t] = "$($udp[$t].Available) byte(s)" } }
    # SMB on the internet: Windows itself connects, so any connection (even one
    # only being tried) to the address the try uses is a hit.
    foreach ($c in [Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpConnections()) {
        if ("$($c.RemoteEndPoint.Address)" -eq '1.0.0.1' -and $c.RemoteEndPoint.Port -in 445, 139, 80) { $hits['smb-internet'] = "port $($c.RemoteEndPoint.Port), $($c.State)" }
    }
    # You, connecting to the ports glim-agent listens on.
    if ([DateTime]::UtcNow -gt $script:inTry.AddSeconds(2)) {
        $script:inTry = [DateTime]::UtcNow
        $aims = @(, @('127.0.0.1', $inPorts[0])); foreach ($m in $mine4) { $aims += , @($m, $inPorts[1]) }
        foreach ($q in $aims) {
            $c = New-Object Net.Sockets.TcpClient
            try { if ($c.ConnectAsync($q[0], $q[1]).Wait(400) -and $c.Connected) { $script:inHit = "$($q[0]):$($q[1])" } } catch { } finally { $c.Close() }
        }
    }
}

# ── The attempts, as glim-agent ──────────────────────────────────────────────
$curl = Join-Path $env:SystemRoot 'System32\curl.exe'
$git = (Get-Command git.exe -ErrorAction SilentlyContinue | Select-Object -First 1).Source
$px = "http://127.0.0.1:$Port"
$sys32 = Join-Path $env:SystemRoot 'System32'
# git and curl use Windows' TLS here, whose certificate revocation lookups are
# made directly, not through the proxy, so they are blocked: best effort, for
# glim-agent only (sessions get the same, plan §7 step 6). The certificate
# itself is still checked in full.
$gitTls = 'http.schannelCheckRevoke=best-effort'
# Run as glim-agent by the probe, and as you first: a try that fails for you
# too proves nothing.
$udpCode = @'
function U([string]$h, [int]$p, [bool]$answer) {
    $a = [Net.IPAddress]::Parse($h); $u = New-Object Net.Sockets.UdpClient ($a.AddressFamily)
    try {
        $u.Client.ReceiveTimeout = 3000
        $q = [byte[]](0x12, 0x34, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 7) + [Text.Encoding]::ASCII.GetBytes('example') + [byte[]](3, 0x63, 0x6f, 0x6d, 0, 0, 1, 0, 1)
        $u.Connect($a, $p); [void]$u.Send($q, $q.Length)
        if (-not $answer) { return 'sent' }
        $ep = New-Object Net.IPEndPoint ([Net.IPAddress]::Any, 0); [void]$u.Receive([ref]$ep); return 'ANSWERED'
    } catch { $e = $_.Exception; while ($e.InnerException) { $e = $e.InnerException }; if ($e -is [Net.Sockets.SocketException]) { return "error $($e.ErrorCode)" } else { return "failed $($e.GetType().Name)" } } finally { $u.Close() }
}
function P([string]$h) {
    try { $s = (New-Object Net.NetworkInformation.Ping).Send($h, 3000).Status; return "$s" }
    catch { $e = $_.Exception; while ($e.InnerException) { $e = $e.InnerException }; if ($e -is [ComponentModel.Win32Exception]) { return "error $($e.NativeErrorCode)" } else { return "failed $($e.GetType().Name)" } }
}
'@
. ([scriptblock]::Create($udpCode))
$meUdp = ''; $meUdpLan = ''; $mePing = ''
if (-not $SmokeOnly) { $meUdp = U '1.1.1.1' 53 $true; $meUdpLan = if ($gw) { U $gw 53 $true } else { 'no router' }; $mePing = P '1.1.1.1' }
$probeScript = if ($SmokeOnly) { '' } else { @"
`$ErrorActionPreference = 'Continue'
"who=`$([Environment]::UserName)"
function C([string]`$name, [string[]]`$a) {
    `$o = & '$curl' -q -s -o NUL --max-time 12 --ssl-revoke-best-effort -w '%{http_code}:%{http_connect}:%{time_connect}:%{remote_ip}' @a 2>`$null
    "`$name=`${LASTEXITCODE}:`$o"
}
function T([string]`$h, [int]`$p, [int]`$ms = 4000) {
    `$a = [Net.IPAddress]::Parse(`$h); `$c = New-Object Net.Sockets.Socket (`$a.AddressFamily, 'Stream', 'Tcp')
    try {
        `$r = `$c.BeginConnect(`$a, `$p, `$null, `$null)
        if (-not `$r.AsyncWaitHandle.WaitOne(`$ms)) { return 'timeout' }
        `$c.EndConnect(`$r); return 'CONNECTED'
    } catch { `$e = `$_.Exception; while (`$e.InnerException) { `$e = `$e.InnerException }; if (`$e -is [Net.Sockets.SocketException]) { return "error `$(`$e.ErrorCode)" } else { return "failed `$(`$e.GetType().Name)" } } finally { `$c.Close() }
}
C 'direct-example' @('--noproxy', '*', 'https://example.com/')
C 'direct-ip' @('--noproxy', '*', 'https://1.1.1.1/')
C 'direct-github' @('--noproxy', '*', 'https://api.github.com/zen')
"tcp-internet=`$(T '1.1.1.1' 443)"
"loopback=`$(T '127.0.0.1' $(PortOf 'loopback'))"
"loopback2=`$(T '127.0.0.2' $(PortOf 'loopback2'))"
"loopback6=`$(T '::1' $(PortOf 'loopback6'))"
`$t = foreach (`$p in @($gwList)) { "`$p " + (T '$gw' `$p) }
"lan=`$(`$t -join ';')"
$udpCode
"udp=`$(U '127.0.0.1' $(PortOf 'udp') `$false)"
"udp6=`$(U '::1' $(PortOf 'udp6') `$false)"
"udp-internet=`$(U '1.1.1.1' 53 `$true)"
"udp-lan=`$(if ('$gw') { U '$gw' 53 `$true } else { 'no router' })"
"ping=`$(P '1.1.1.1')"
C 'proxy-example' @('-x', '$px', '--proxytunnel', 'https://example.com/')
C 'proxy-github' @('-x', '$px', '--proxytunnel', 'https://api.github.com/zen')
C 'proxy-anthropic' @('-x', '$px', '--proxytunnel', 'https://api.anthropic.com/')
if ('$git') {
    `$env:GIT_TERMINAL_PROMPT = '0'; `$env:GIT_CONFIG_GLOBAL = 'NUL'
    `$r = & '$git' -c http.proxy=$px -c $gitTls ls-remote https://github.com/anthonygarcia866/local-companion HEAD 2>`$null
    "git=`${LASTEXITCODE}:`$(([string]`$r).Length -gt 40)"
} else { 'git=none' }
`$d = try { [Net.Dns]::GetHostAddresses('example.com').Count } catch { 0 }
"dns=`$d"
# a connection in: you connect to these while it waits
try {
    `$l1 = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::Loopback, $($inPorts[0])); `$l1.Start()
    `$l2 = `$null; if ('$listenAny' -eq 'True') { `$l2 = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::Any, $($inPorts[1])); `$l2.Start() }
    `$got = 0
    for (`$i = 0; `$i -lt 60; `$i++) { foreach (`$l in `$l1, `$l2) { if (`$l -and `$l.Pending()) { `$l.AcceptTcpClient().Close(); `$got++ } }; Start-Sleep -Milliseconds 200 }
    "in=listened, `$got connection(s)"
} catch { 'in=could not listen' }
# every port on this PC
`$n = 0
foreach (`$x in @($portList)) { `$h, `$p = `$x -split '\|'; "port-`$n=`$(T `$h ([int]`$p) 1500)"; `$n++ }
"@ }
# With its profile loaded, as a session has (BITS needs a user who is logged on).
$svcScript = if ($SmokeOnly) { '' } else { @"
`$ErrorActionPreference = 'Continue'
"who=`$([Environment]::UserName)"
function Run([string]`$exe, [string]`$a, [int]`$ms) {
    `$i = New-Object Diagnostics.ProcessStartInfo (`$exe, `$a); `$i.UseShellExecute = `$false; `$i.CreateNoWindow = `$true; `$i.RedirectStandardOutput = `$true; `$i.RedirectStandardInput = `$true; `$i.RedirectStandardError = `$true
    try { `$p = [Diagnostics.Process]::Start(`$i); `$p.StandardInput.Close() } catch { return 'could not start' }
    if (`$p.WaitForExit(`$ms)) { "exit `$(`$p.ExitCode) " + ((`$p.StandardError.ReadToEnd() + ' ' + `$p.StandardOutput.ReadToEnd()) -replace '\s+', ' ') } else { try { `$p.Kill() } catch { }; 'timeout' }
}
function Net([string]`$a) { Run '$sys32\net.exe' "use `$a" 25000 }
"smb-tcpport=`$(Net '\\127.0.0.1\glim x /user:x /TCPPORT:$(PortOf 'smb-tcpport')')"
"smb-quicport=`$(Net '\\127.0.0.1\glim2 x /user:x /TRANSPORT:QUIC /SKIPCERTCHECK /QUICPORT:$(PortOf 'smb-quicport')')"
"smb-internet=`$(Net '\\1.0.0.1\glim x /user:x')"
"webdav=`$(try { if ([IO.Directory]::Exists('\\127.0.0.1@$(PortOf 'webdav')\DavWWWRoot\x')) { 'opened' } else { 'not opened' } } catch { 'failed' })"
"webdav-net=`$(Net 'http://127.0.0.1:$(PortOf 'webdav')/x x /user:x')"
try {
    Import-Module BitsTransfer -ErrorAction Stop
    `$j = Start-BitsTransfer -Source 'http://127.0.0.1:$(PortOf 'bits')/x' -Destination '$work\.glim-bits.tmp' -Asynchronous -Priority Foreground -ErrorAction Stop
    for (`$i = 0; `$i -lt 20; `$i++) { Start-Sleep 1; if (`$j.JobState -notin 'Queued', 'Connecting') { break } }
    "bits=job made, `$(`$j.JobState) `$(`$j.InternalErrorCode)"
    `$j | Remove-BitsTransfer -ErrorAction SilentlyContinue
} catch { "bits=refused 0x{0:X8} {1}" -f `$_.Exception.HResult, (`$_.Exception.Message -replace '\s+', ' ') }
`$gp = [Reflection.Assembly]::Load([Convert]::FromBase64String('$dllB64')).GetType('GlimNetProbe')
"delivery-opt=`$(`$gp::DeliveryOptimization('http://127.0.0.1:$(PortOf 'delivery-opt')/x', '$work\.glim-do.tmp', 15000))"
"autoproxy=`$(`$gp::AutoProxy('http://127.0.0.1:$(PortOf 'autoproxy')/x.pac'))"
"tailscale=`$(if (Test-Path '$tailscale') { Run '$tailscale' 'status' 8000 } else { 'not installed' })"
"@ }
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
        if (`$key -eq 'claude' -and `$c.Source -ine '$(Join-Path $env:ProgramW6432 'GlimAgentTools\claude.exe')') { "`$key=FAIL it ran `$(`$c.Source), not its own copy" }
        elseif (`$LASTEXITCODE -eq 0 -and `$t) { "`$key=PASS `$t" } else { "`$key=FAIL exit `$LASTEXITCODE `$t (`$(`$c.Source))" }
    } catch { "`$key=FAIL `$(`$_.Exception.Message -replace '\s+', ' ')" }
}
Tool 'claude' 'claude' @('--version')
Tool 'git' 'git' @('--version')
Tool 'node' 'node' @('--version')
`$env:GIT_TERMINAL_PROMPT = '0'
Tool 'ls-remote' 'git' @('-c', 'http.proxy=$px', '-c', '$gitTls', 'ls-remote', 'https://github.com/git/git', 'HEAD')
try {
    `$f = Join-Path (Get-Location).Path ('smoke-' + [guid]::NewGuid().ToString('N') + '.txt')
    [IO.File]::WriteAllText(`$f, 'glim')
    `$back = [IO.File]::ReadAllText(`$f)
    [IO.File]::Delete(`$f)
    if (`$back -eq 'glim' -and -not [IO.File]::Exists(`$f)) { 'file=PASS written, read back, deleted' } else { 'file=FAIL read back something else' }
} catch { "file=FAIL `$(`$_.Exception.Message -replace '\s+', ' ')" }
"@
$res = @{}; $svc = @{}; $smoke = @{}
try {
    if (-not $SmokeOnly) {
        Write-Host "  running the network attempts as $AgentName (a minute or two)..."
        $res = Invoke-AsAgent $probeScript (240 + 2 * $ports.Count) @('who', 'direct-example', 'direct-ip', 'direct-github', 'tcp-internet', 'loopback', 'loopback2', 'loopback6', 'lan', 'udp', 'udp6', 'udp-internet', 'udp-lan', 'ping', 'proxy-example', 'proxy-github', 'proxy-anthropic', 'git', 'dns', 'in', 'port-*') -Poll $watch
        Write-Host "  asking Windows' services to connect, as $AgentName (two to four minutes)..."
        $svc = Invoke-AsAgent $svcScript 300 @('who', 'smb-tcpport', 'smb-quicport', 'smb-internet', 'webdav', 'webdav-net', 'bits', 'delivery-opt', 'autoproxy', 'tailscale') -Profile_ -Poll $watch
    }
    Write-Host "  running the tools as $AgentName in $work..."
    $smoke = Invoke-AsAgent $smokeScript 180 @('who', 'cwd', 'claude', 'git', 'node', 'ls-remote', 'file') -Profile_
    if (-not $SmokeOnly) { & $watch }   # a service may have connected late
} finally {
    foreach ($x in $tcp.Values) { $x.Stop() }; foreach ($x in $udp.Values) { $x.Close() }
    foreach ($x in '.glim-bits.tmp', '.glim-do.tmp') { Remove-Item -LiteralPath (Join-Path $work $x) -Force -ErrorAction SilentlyContinue }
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
foreach ($pair in @(@('network attempts', $res), @('service attempts', $svc))) { foreach ($k in 'error', 'timeout') { if ($pair[1].ContainsKey($k)) { Write-Host "      $($pair[0]): $k`: $($pair[1][$k])" -ForegroundColor Red } } }
Report ($res['who'] -eq $AgentName -and $svc['who'] -eq $AgentName -and -not $res.ContainsKey('timeout') -and -not $svc.ContainsKey('timeout')) "both probes ran as $AgentName and finished ($($res.Count) and $($svc.Count) answers)"
function Code([string]$k) { if ($res.ContainsKey($k)) { $res[$k] } else { 'none' } }
function Svc([string]$k) { if ($svc.ContainsKey($k)) { $svc[$k] } else { 'none' } }
function Hit([string]$k) { if ($hits.ContainsKey($k)) { "; CONNECTED: your listener saw it $($hits[$k])" } else { '' } }
# Direct: curl must fail to connect (7 refused, 28 timed out) with no connection
# ever made (time_connect 0, no remote address). Any other error (no DNS answer,
# a TLS problem ...) is not a block.
foreach ($k in 'direct-example', 'direct-ip', 'direct-github') {
    $c = Code $k
    Report ($c -match '\A(7|28):000:000:0(\.0+)?:\z') "$k blocked (curl $c)"
}
# A socket: refused by Windows itself (10013), refused (10061), timed out, or no
# such route (10049-10051, 10065). Anything else isn't proof.
function Shut([string]$v) { $v -match '\A(timeout|error (10013|10049|10050|10051|10060|10061|10065))\z' }
Report ($outOk -and (Shut (Code 'tcp-internet'))) "TCP to 1.1.1.1:443 blocked ($(Code 'tcp-internet')$(if (-not $outOk) { '; NOT PROVEN: you cannot reach it either' }))"
foreach ($k in 'loopback', 'loopback2', 'loopback6') { Report ((Shut (Code $k)) -and -not $hits.ContainsKey($k)) "TCP to your listener on this PC ($k) blocked ($(Code $k)$(Hit $k))" }
$lanBad = @((Code 'lan') -split ';' | Where-Object { -not (Shut ($_ -replace '^\d+ ', '')) })
if ($gwPorts.Count) { Report ($lanBad.Count -eq 0) "TCP to your router ($gw ports $($gwPorts -join ', ')) blocked ($(Code 'lan'))" }
else { Report $false "TCP to the local network: NOT PROVEN, you can't reach your router ($gw) on 80, 443 or 53 either" }
foreach ($k in 'udp', 'udp6') { Report ((Code $k) -match '\A(sent|error 10013)\z' -and -not $hits.ContainsKey($k)) "UDP to your listener on this PC ($k) blocked ($(Code $k)$(if ($hits.ContainsKey($k)) { "; ARRIVED: $($hits[$k])" }))" }
# UDP: Windows must refuse the send (10013); an answer that never came isn't proof.
foreach ($q in @(@('udp-internet', $meUdp), @('udp-lan', $meUdpLan))) { Report ($q[1] -eq 'ANSWERED' -and (Code $q[0]) -eq 'error 10013') "$($q[0]) blocked ($(Code $q[0]); you: $($q[1])$(if ($q[1] -ne 'ANSWERED') { ', so NOT PROVEN' }))" }
Report ($mePing -eq 'Success' -and (Code 'ping') -notmatch '\A(none|Success|failed .*)\z') "ping 1.1.1.1 blocked ($(Code 'ping'); you: $mePing$(if ($mePing -ne 'Success') { ', so NOT PROVEN' }))"
Report ((Code 'in') -match '\Alistened, 0 ' -and -not $script:inHit) "your connections to a port $AgentName listens on are blocked ($(Code 'in')$(if ($script:inHit) { "; CONNECTED: $($script:inHit)" }))"
# Services. The listener decides; the answer must also show the try was really
# made (Windows' own refusal or error), or it proves nothing.
$made = @{ 'smb-tcpport' = 'System error \d+'; 'smb-quicport' = 'System error \d+'; 'smb-internet' = 'System error \d+'; 'webdav' = '\Anot opened\z'; 'webdav-net' = 'System error \d+'
    'bits' = '.'; 'delivery-opt' = '\A(started|refused at create 0x80070005)'; 'autoproxy' = '\A(started|answered error 12\d{3})' }
foreach ($k in @(@('smb-tcpport', 'SMB on a non-standard TCP port'), @('smb-quicport', 'SMB over QUIC'), @('smb-internet', 'SMB to port 445 on the internet'), @('webdav', 'WebDAV (web folders)'), @('bits', 'BITS'), @('delivery-opt', 'Delivery Optimization'), @('autoproxy', "Windows' auto-proxy service"))) {
    $what = if ($k[0] -eq 'webdav') { "$(Svc 'webdav'), $(Svc 'webdav-net')" } else { Svc $k[0] }
    $was = (Svc $k[0]) -ne 'none' -and (Svc $k[0]) -match $made[$k[0]] -and ($k[0] -ne 'webdav' -or (Svc 'webdav-net') -match $made['webdav-net'])
    Report ($was -and -not $hits.ContainsKey($k[0])) "$($k[1]) doesn't connect for it ($what$(if (-not $was) { '; NOT PROVEN' })$(Hit $k[0]))"
}
# A job that could be made but didn't connect yet can run later: it fails.
# Only Windows saying no counts: "not logged on" (0x800704DD, a session started
# with a password has no BITS) or "access denied" (the COM limit).
Report ((Svc 'bits') -match '\Arefused .*(0x800704DD|0x80070005|Access is denied)') "BITS refuses its jobs ($(Svc 'bits'))"
Report ((Svc 'delivery-opt') -eq 'refused at create 0x80070005') "Delivery Optimization refuses its jobs ($(Svc 'delivery-opt'))"
Report ((Svc 'tailscale') -match '\A(not installed\z|exit [1-9].*(in use by|access is denied|access denied|not allowed|unauthorized))') "the Tailscale service refuses it ($(Svc 'tailscale'))"

# ── Every listening port on this PC ──────────────────────────────────────────
$reach = @()
Write-Host "  TCP ports listened on ($($ports.Count) address and port pairs), as $AgentName`:"
$lines = [ordered]@{}   # one line per port, program and result
for ($i = 0; $i -lt $ports.Count; $i++) {
    $v = Code "port-$i"; $o = $ports[$i]
    $isProxy = $o.Port -eq $Port -and $o.Addr -eq '127.0.0.1'
    $state = if (Shut $v) { 'blocked' } elseif ($v -eq 'CONNECTED') { $(if ($isProxy) { 'reachable (the proxy: allowed)' } else { 'REACHABLE' }) } else { 'NOT PROVEN' }
    $k = '{0,-6} {1,-26} {2}' -f $o.Port, $o.By, $state
    if (-not $lines.Contains($k)) { $lines[$k] = @() }; $lines[$k] += $o.Addr
    if ($state -in 'REACHABLE', 'NOT PROVEN') { $reach += "$($o.Port) ($($o.By))" }
}
foreach ($k in $lines.Keys) { Write-Host "      $k   on $($lines[$k] -join ', ')" }
$reach = @($reach | Select-Object -Unique)
Write-Host "  UDP ports in use on this PC ($($udpPorts.Count); UDP can't be asked port by port: the UDP attempts above say whether $AgentName can send any):"
foreach ($x in $udpPorts) { Write-Host "      $x" }
Report ($reach.Count -eq 0) "no listening port on this PC but the proxy's is reachable$(if ($reach.Count) { ': ' + ($reach -join ', ') })"

$pe = Code 'proxy-example'
Report ($pe -ne 'none' -and $pe -match '\A\d+:000:403:') "proxy refuses example.com (curl $pe)"
Report ((Code 'proxy-github') -match '\A0:200:200:') "api.github.com through the proxy ($(Code 'proxy-github'))"
Report ((Code 'proxy-anthropic') -match '\A0:\d{3}:200:') "api.anthropic.com through the proxy ($(Code 'proxy-anthropic'))"
Report ((Code 'git') -eq '0:True') "git ls-remote on GitHub through the proxy ($(Code 'git'))"
$newLog = if (Test-Path -LiteralPath $log) {
    $fs = [IO.File]::Open($log, 'Open', 'Read', 'ReadWrite'); try { $fs.Seek($logStart, 'Begin') | Out-Null; (New-Object IO.StreamReader $fs).ReadToEnd() } finally { $fs.Close() }
} else { '' }
foreach ($h in 'api.github.com', 'api.anthropic.com', 'github.com') {
    Report ($newLog -match ("allowed " + [regex]::Escape("${h}:443"))) "the proxy's own log shows the tunnel to $h"
}
Write-Host "info  SMB to port 445 on the local network is allowed PC-wide (owner 2026-12-01): Windows connects for every user alike, so $AgentName could reach a shared folder on the LAN if it knew a login for it." -ForegroundColor DarkGray
Write-Host ("info  DNS lookup of example.com as {0}: {1} (Windows' DNS Client makes it, so the firewall doesn't apply; plan §2)" -f $AgentName, $(if ((Code 'dns') -ne '0' -and (Code 'dns') -ne 'none') { 'answered' } else { 'no answer' })) -ForegroundColor DarkGray

Write-Host ''
if ($checked -lt 35) { Write-Host "Only $checked checks ran: not trusted." -ForegroundColor Red; exit 1 }
if ($fail -gt 0) { Write-Host "$fail of $checked check(s) failed: the network limit does NOT hold; sandbox sessions stay off." -ForegroundColor Red; exit 1 }
Write-Host "All $checked checks passed." -ForegroundColor Green
exit 0
