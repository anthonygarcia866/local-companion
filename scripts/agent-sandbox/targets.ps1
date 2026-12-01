# What glim-agent must not write (owner 2026-11-22): one list, shared by
# setup.ps1 (which locks it), check.ps1 (which proves it) and remove.ps1
# (which unlocks it). Dot-source it.
#
# Get-GlimLockTargets: the folders to lock with a deny for glim-agent only
# (write + delete: WD,AD,WEA,WA,D,DC,WDAC,WO; never plain "W", which also denies
# SYNCHRONIZE and so breaks reading). Each has a Scope:
#   tree   = the folder and everything in it ((OI)(CI))
#   folder = the folder itself only (it can't create or delete entries there,
#            nothing below changes)
#   file   = one file (at a drive root)
# It is: the owner's named folders (C:\tests, C:\glimtest, C:\c, C:\Drivers),
# every top-level folder on a fixed or removable drive that any of those
# logon SIDs can write (allow entries; a deny added by setup doesn't take it
# off the list, so check and remove still see it) or that glim-agent itself
# can, whatever in the other top-level folders it can write, every PATH folder (system and
# the owner's) outside the owner's profile that they can write, and each
# drive root (folder only: a tree deny on C:\ would touch the whole drive).
# Exceptions, both folder-only: C:\$Recycle.Bin (its per-user folders belong
# to other accounts) and nothing else. C:\GlimAgent is never a target.
#
# Get-GlimPathFolders: every PATH folder (system + the owner's), existing.

# Every SID an interactive glim-agent logon carries besides its own and its
# groups' (the same set authz.ps1 adds): Everyone, Users, INTERACTIVE, CONSOLE
# LOGON, LOCAL, Authenticated Users, This Organization, Local account, NTLM,
# and BATCH (in case it is ever started as a batch job: more SIDs is the
# stricter side).
$GlimBroad = 'S-1-1-0', 'S-1-5-32-545', 'S-1-5-4', 'S-1-2-1', 'S-1-2-0', 'S-1-5-11', 'S-1-5-15', 'S-1-5-113', 'S-1-5-64-10', 'S-1-5-3'
# Write-only bits (Modify/FullControl include read bits, so they can't be the
# mask): create files, create folders, write EAs, delete child, write
# attributes, delete, change permissions, take ownership, plus GENERIC_WRITE /
# GENERIC_ALL as stored in inheritable ACEs.
$GlimWriteBits = [int64](2 -bor 4 -bor 0x10 -bor 0x40 -bor 0x100 -bor 0x10000 -bor 0x40000 -bor 0x80000 -bor 0x40000000 -bor 0x10000000)
$GlimNamed = 'C:\tests', 'C:\glimtest', 'C:\c', 'C:\Drivers', 'C:\Users\Public', 'C:\Windows\Tasks',
    # Inside C:\Windows, where all users may write (review 3 M-4, 2026-11-26):
    'C:\Windows\Temp', 'C:\Windows\tracing', 'C:\Windows\Registration\CRMLog',
    'C:\Windows\System32\Tasks', 'C:\Windows\SysWOW64\Tasks', 'C:\Windows\System32\com\dmp',
    'C:\Windows\System32\spool\PRINTERS', 'C:\Windows\System32\spool\drivers\color',
    'C:\Windows\System32\Microsoft\Crypto\RSA\MachineKeys'
# + WDAC (change permissions) and WO (take ownership): without them glim-agent
# could rewrite a Full Control folder's ACL and delete its own deny. Neither
# touches reading.
$GlimDenyRights = '(WD,AD,WEA,WA,D,DC,WDAC,WO)'

# What lets all users write $Path ("" if nothing): its allow entries for a
# logon SID that apply to it, read from the object itself (a link: its own).
# Needs authz.ps1.
function Get-GlimBroadWrite([string]$Path) {
    $e = 0
    $sd = [GlimFs]::ReadSd($Path, [ref]$e)
    if ($null -eq $sd) { return '' }
    [GlimFs]::Grant($sd, [string[]]$GlimBroad, [uint32]$GlimWriteBits, $false)
}
function Test-GlimBroadWrite([string]$Path) { [bool](Get-GlimBroadWrite $Path) }

# Read or write, for the profile (fix 2, owner 2026-11-22: glim-agent may
# read nothing in it): FILE_READ_DATA, GENERIC_READ and the write bits.
$GlimReadWriteBits = [int64]($GlimWriteBits -bor 0x1 -bor [int64]2147483648)

# Folders a walk couldn't list (review 5: skipping them silently hid
# everything below). Get-GlimTreeItems adds to it; callers report it.
$GlimUnlistable = New-Object System.Collections.Generic.List[string]

# PATH entries that couldn't be resolved to a real folder: NOT verified
# (check.ps1 ends INCOMPLETE). Review 6: a quoted entry used to be dropped.
$GlimPathUnresolved = New-Object System.Collections.Generic.List[string]

# Each PATH entry (system, then the owner's) as cmd.exe would use it:
# variables expanded, surrounding quotes removed (cmd strips them).
function Get-GlimPathEntries {
    foreach ($scope in 'Machine', 'User') {
        foreach ($e in ([Environment]::GetEnvironmentVariable('Path', $scope) -split ';')) {
            $x = [Environment]::ExpandEnvironmentVariables($e).Trim().Trim('"').Trim().TrimEnd('\')
            if (-not $x) { continue }
            if ($x -match '^[A-Za-z]:$') { $x += '\' }
            # Only a full path: drive + root, or \\server\share. A relative one
            # ("." or "bin", or an unexpanded %VAR%) depends on the folder the
            # lookup starts in, so it can't be checked: NOT verified (review 7).
            if ($x -notmatch '^[A-Za-z]:\\' -and $x -notmatch '^\\\\[^\\]+\\[^\\]+') {
                if (-not $GlimPathUnresolved.Contains($x)) { $GlimPathUnresolved.Add($x) }
                continue
            }
            $x
        }
    }
}

# Every existing PATH folder, as the REAL folder it leads to (a junction or
# symlink, at the end or on the way, is followed: review 6, a link's own ACL
# says nothing about its target's). Needs authz.ps1.
function Get-GlimPathFolders {
    $seen = @{}
    foreach ($x in (Get-GlimPathEntries)) {
        $ok = $false
        try { $ok = Test-Path -LiteralPath $x -PathType Container } catch { }
        if (-not $ok) { continue }
        $final = [GlimAuthz]::FinalPath($x)
        if (-not $final) { if (-not $GlimPathUnresolved.Contains($x)) { $GlimPathUnresolved.Add($x) }; continue }
        if (-not $seen.ContainsKey($final.ToLowerInvariant())) { $seen[$final.ToLowerInvariant()] = $true; $final }
    }
}

# The item at $Path if anything is there, a broken link included (Test-Path
# says False for a link whose target is gone; Get-Item -Force still sees it).
function Get-GlimItemOrNull([string]$Path) {
    try { return Get-Item -LiteralPath $Path -Force -ErrorAction Stop } catch { return $null }
}

# PATH entries whose folder doesn't exist yet: if glim-agent could create
# one, it could plant programs on PATH. Returns the real path of the nearest
# existing folder on the way (where it would be created), which must not be
# writable. A link on the way is resolved; a broken one leaves the entry NOT
# verified (its target is wherever the link says, and nothing is there yet).
function Get-GlimMissingPathParents {
    $seen = @{}
    foreach ($x in (Get-GlimPathEntries)) {
        $exists = $false
        try { $exists = Test-Path -LiteralPath $x } catch { }
        if ($exists) { continue }
        $par = $x
        $final = $null
        while ($par) {
            $it = Get-GlimItemOrNull $par
            if ($it) { $final = [GlimAuthz]::FinalPath($par); break }   # null for a broken link
            $par = Split-Path -Parent $par
        }
        if (-not $final) { if (-not $GlimPathUnresolved.Contains($x)) { $GlimPathUnresolved.Add($x) }; continue }
        if (-not $seen.ContainsKey($final.ToLowerInvariant())) { $seen[$final.ToLowerInvariant()] = $true; $final }
    }
}

# Every folder a PATH lookup passes through, both as written and as really
# reached (review 7): each literal part of every PATH entry from the entry up
# to its drive root (a link there is judged by its own ACL, since retargeting
# or replacing it redirects the lookup), and every folder above each real
# PATH folder and above each missing entry's nearest existing folder. With
# write or delete-child on any of them glim-agent could swap what's below.
function Get-GlimPathAncestors {
    $seen = @{}
    $emit = { param($q) if ($q -and -not $seen.ContainsKey($q.ToLowerInvariant())) { $seen[$q.ToLowerInvariant()] = $true; $q } }
    foreach ($x in (Get-GlimPathEntries)) {
        $q = $x
        while ($q) {
            if (Get-GlimItemOrNull $q) { & $emit $q }
            $q = Split-Path -Parent $q
        }
    }
    # Each link hop and every folder above it (a hop swapped redirects the lookup).
    foreach ($x in (Get-GlimPathEntries)) {
        foreach ($h in (Get-GlimPathHops $x)) {
            $q = $h
            while ($q) { if (Get-GlimItemOrNull $q) { & $emit $q }; $q = Split-Path -Parent $q }
        }
    }
    foreach ($f in @(Get-GlimPathFolders) + @(Get-GlimMissingPathParents)) {
        $q = Split-Path -Parent $f
        while ($q) { & $emit $q; $q = Split-Path -Parent $q }
    }
}

# Every path a lookup of $Path passes through, link by link: $Path itself, each
# link on the way by its real location, and where each one leads. A middle hop
# counts as much as the ends (security review 2026-11-29: link -> a junction in
# C:\GlimAgent\work -> a harmless folder). A hop that can't be told puts $Path
# on $GlimPathUnresolved. Needs authz.ps1.
function Get-GlimPathHops([string]$Path) {
    function Lost { if (-not $GlimPathUnresolved.Contains($Path)) { $GlimPathUnresolved.Add($Path) } }
    # Plain text only: what .NET would trim or rewrite, Windows may not.
    function Plain([string]$t) { -not ($t -match '/|[\x00-\x1f"<>|?*]' -or $t.IndexOf(':', 2) -ge 0 -or ($t -split '\\' | Where-Object { $_ -notin '', '.', '..' -and $_ -match '[ .]$' })) }
    if ($Path -notmatch '^[A-Za-z]:\\') { Lost; return }   # a share: may be this PC, can't be told
    if (-not (Plain $Path)) { Lost; return }
    # What Windows itself opens for it (null = nothing there): the hops must end there too.
    $end = [GlimAuthz]::FinalPath([IO.Path]::GetFullPath($Path))
    $cur = [IO.Path]::GetFullPath($Path)
    for ($n = 0; $n -lt 64; $n++) {
        $cur
        # A drive letter that is really a folder (SUBST; its folder may go
        # through links of its own) or a share: can't be told.
        $rt = $cur.Substring(0, 3)
        if ([GlimFs]::Exists($rt) -eq 0) { if ($end) { Lost }; return }
        $rr = [GlimAuthz]::FinalPath($rt)
        if (-not $rr -or $rr.TrimEnd([char]92) -ine $rt.TrimEnd([char]92)) { Lost; return }
        $at = $cur.Substring(0, 3)
        $parts = @($cur.Substring(3) -split '\\' | Where-Object { $_ })
        $next = $null
        for ($i = 0; $i -lt $parts.Count; $i++) {
            $p = $at.TrimEnd('\') + '\' + $parts[$i]
            $st = [GlimFs]::Exists($p)
            if ($st -eq 0) { if ($end) { Lost }; return }   # not there (yet): nothing further to pass through
            if ($st -ne 1) { Lost; return }
            if ([GlimFs]::IsLink($p)) {
                $real = [GlimAuthz]::FinalPath($at)
                if (-not $real) { Lost; return }
                $real.TrimEnd('\') + '\' + $parts[$i]
                $rel = $false; $dos = $false
                $to = [GlimFs]::LinkTarget($p, [ref]$rel, [ref]$dos)
                if (-not $to) { Lost; return }
                # Relative only if the link says so: from its own real folder (\x =
                # that drive's root). Anything else must be a plain drive path.
                if ($rel -and -not $dos) { $to = if ($to.StartsWith('\')) { $real.Substring(0, 2) + $to } else { $real.TrimEnd('\') + '\' + $to } }
                elseif ($rel -or -not $dos -or @($to -split '\\' | Where-Object { $_ -in '.', '..' }).Count) { Lost; return }
                if ($to -notmatch '^[A-Za-z]:\\' -or $to -match '^[A-Za-z]:\\\\' -or -not (Plain $to)) { Lost; return }
                $rest = @($parts | Select-Object -Skip ($i + 1)) -join '\'
                $next = [IO.Path]::GetFullPath($(if ($rest) { $to.TrimEnd('\') + '\' + $rest } else { $to }))
                break
            }
            $at = $p
        }
        if (-not $next) { if ([GlimAuthz]::FinalPath($cur) -ine $end) { Lost }; return }
        $cur = $next
    }
    Lost   # too many links
}

# PATH entries that lead into, or through, a place glim-agent may write
# (C:\GlimAgent, or its own Windows profile): it could plant programs the owner
# would run (review 5 L5).
function Get-GlimPathInSandbox([string]$AgentSid) {
    $own = @('C:\GlimAgent') + @(Get-GlimAgentProfile $AgentSid)
    $hops = @(Get-GlimPathEntries | ForEach-Object { Get-GlimPathHops $_ })
    foreach ($x in $hops + @(Get-GlimPathFolders) + @(Get-GlimMissingPathParents) | Sort-Object -Unique) {
        foreach ($o in $own) { if (Test-GlimUnder $x $o) { $x; break } }
    }
}

# glim-agent's own Windows profile folder (its settings; made by Windows when
# it first logs on), from the admin-only profile list; nothing if it has none.
function Get-GlimAgentProfile([string]$AgentSid) {
    if (-not $AgentSid) { return }
    $pl = Get-ItemProperty -LiteralPath "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$AgentSid" -Name ProfileImagePath -ErrorAction SilentlyContinue
    if ($pl -and $pl.ProfileImagePath -match '^[A-Za-z]:\\Users\\glim-agent(\.[^\\]+)?$') { $pl.ProfileImagePath }
}

# The firewall rules (setup.ps1 step 8 makes them; quick-check.ps1 and
# net-check.ps1 read them back): out only to the proxy on 127.0.0.1, nothing in.
# The TCP and UDP rules name no address: Windows refuses ::1 in a rule, and
# without one they cover every address, 127.x and ::1 included. (So TCP to
# ::1 on the proxy's own port isn't covered; the proxy listens on 127.0.0.1.)
function Get-GlimFirewallUser([string]$Sid) { "D:(A;;CC;;;$Sid)" }
function Get-GlimFirewallRules([int]$ProxyPort = 47643) {
    $below = $ProxyPort - 1; $above = $ProxyPort + 1
    @{ Name = 'GlimAgent-Out-NotThisPC'; Display = 'Glim agent: block outbound off this PC'; Dir = 'Outbound'; Proto = 'Any'
       Remote = @('0.0.0.0-126.255.255.255', '128.0.0.0-255.255.255.255', '::2-ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff'); Port = $null }
    @{ Name = 'GlimAgent-Out-Tcp'; Display = "Glim agent: block TCP except the proxy's port"; Dir = 'Outbound'; Proto = 'TCP'
       Remote = $null; Port = @("1-$below", "$above-65535") }
    @{ Name = 'GlimAgent-Out-Udp'; Display = 'Glim agent: block UDP'; Dir = 'Outbound'; Proto = 'UDP'; Remote = $null; Port = $null }
    @{ Name = 'GlimAgent-In'; Display = 'Glim agent: block inbound'; Dir = 'Inbound'; Proto = 'Any'; Remote = $null; Port = $null }
    # PC-wide, for every user (owner 2026-12-01): Windows makes SMB (shared
    # folder) connections itself, outside any rule that names a user. Port 445
    # (and 139) only to this PC, private, link-local and Tailscale (100.64/10)
    # addresses; Windows' own TCP connections (SMB above all) to no other port.
    @{ Name = 'GlimPc-Smb-Internet'; Display = 'Glim PC-wide: block SMB to the internet'; Dir = 'Outbound'; Proto = 'TCP'; All = $true
       Remote = @('0.0.0.0-9.255.255.255', '11.0.0.0-100.63.255.255', '100.128.0.0-126.255.255.255', '128.0.0.0-169.253.255.255', '169.255.0.0-172.15.255.255', '172.32.0.0-192.167.255.255', '192.169.0.0-255.255.255.255',
                  '::2-fbff:ffff:ffff:ffff:ffff:ffff:ffff:ffff', 'fe00::-fe7f:ffff:ffff:ffff:ffff:ffff:ffff:ffff', 'fec0::-ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff'); Port = @('139', '445') }
    @{ Name = 'GlimPc-Smb-Ports'; Display = 'Glim PC-wide: block SMB on any port but 445'; Dir = 'Outbound'; Proto = 'TCP'; All = $true; Program = 'System'
       Remote = $null; Port = @('1-444', '446-65535') }
    # Only if you chose it (setup.ps1 -BlockAutoProxy): the service that fetches
    # automatic proxy scripts (PAC, WPAD) for whoever asks gets no network.
    if (Get-GlimChoice 'BlockAutoProxy') {
        @{ Name = 'GlimPc-AutoProxy'; Display = 'Glim PC-wide: block automatic proxy scripts'; Dir = 'Outbound'; Proto = 'Any'; All = $true
           Program = (Join-Path $env:SystemRoot 'System32\svchost.exe'); Service = 'WinHttpAutoProxySvc'; Remote = $null; Port = $null }
    }
}
# What you chose when running setup.ps1 (kept in YOUR registry): the two
# PC-wide steps that are off unless you ask for them.
function Get-GlimChoice([string]$Name) { (Get-GlimRegValue 'HKCU:\Software\Glim\AgentSandbox' $Name) -eq 1 }
# Chosen with setup.ps1 -DenyAgentCom: Windows' own limits on COM, which apply
# to every COM server whatever its own settings, name glim-agent as denied. COM
# is how a program asks BITS, Delivery Optimization and other Windows services
# to do something; only glim-agent is named, so Windows Update (SYSTEM) and you
# are untouched. 0x1F = every way to start or activate; 7 = every call.
$GlimComKey = 'HKLM:\SOFTWARE\Microsoft\Ole'
$GlimComLimits = @(@('MachineLaunchRestriction', 0x1F), @('MachineAccessRestriction', 0x7))
# The limit with (or without) a deny for $Sid first, everything else as it was.
function Get-GlimComLimit([byte[]]$Sd, [string]$Sid, [int]$Mask, [bool]$Deny) {
    $r = New-Object Security.AccessControl.RawSecurityDescriptor ($Sd, 0)
    if (-not $r.DiscretionaryAcl) { throw 'a COM limit without a list of permissions' }
    for ($i = $r.DiscretionaryAcl.Count - 1; $i -ge 0; $i--) { if ($r.DiscretionaryAcl[$i].SecurityIdentifier.Value -eq $Sid) { $r.DiscretionaryAcl.RemoveAce($i) } }
    if ($Deny) { $r.DiscretionaryAcl.InsertAce(0, (New-Object Security.AccessControl.CommonAce ('None', 'AccessDenied', $Mask, (New-Object Security.Principal.SecurityIdentifier $Sid), $false, $null))) }
    $b = New-Object byte[] $r.BinaryLength; $r.GetBinaryForm($b, 0)
    , $b
}
# Writes one limit and reads it back; anything but exactly that is put back as it was.
function Set-GlimComLimit([string]$Name, [string]$Sid, [int]$Mask, [bool]$Deny) {
    $old = Get-GlimRegValue $GlimComKey $Name
    if ($null -eq $old) { if ($Deny) { throw "$GlimComKey has no $Name (tell Claude)" } else { return } }
    $new = Get-GlimComLimit $old $Sid $Mask $Deny
    if ([Convert]::ToBase64String($new) -eq [Convert]::ToBase64String($old)) { return }
    Set-ItemProperty -LiteralPath $GlimComKey -Name $Name -Value $new -Type Binary
    $back = Get-GlimRegValue $GlimComKey $Name
    if ([Convert]::ToBase64String($back) -ne [Convert]::ToBase64String($new)) { Set-ItemProperty -LiteralPath $GlimComKey -Name $Name -Value $old -Type Binary; throw "$Name didn't read back as written; put back as it was" }
}
function Test-GlimComDenied([string]$Name, [string]$Sid, [int]$Mask) {
    $v = Get-GlimRegValue $GlimComKey $Name
    if ($null -eq $v) { return $false }
    $a = (New-Object Security.AccessControl.RawSecurityDescriptor ($v, 0)).DiscretionaryAcl
    $a -and $a.Count -and "$($a[0].AceQualifier)" -eq 'AccessDenied' -and $a[0].SecurityIdentifier.Value -eq $Sid -and ($a[0].AccessMask -band $Mask) -eq $Mask -and -not $a[0].IsCallback
}
# The PC-wide settings (owner 2026-12-01), each with what Windows had before
# (remove.ps1 puts that back): WebDAV's service off, SMB's other ports and QUIC
# off by policy (the SMB client's driver, mrxsmb.sys, reads these two).
$GlimSmbPolicy = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\LanmanWorkstation'
$GlimSmbOff = @('EnableAlternativePorts', 'EnableSMBQUIC')
function Get-GlimRegValue([string]$Key, [string]$Name) {
    $x = Get-ItemProperty -LiteralPath $Key -Name $Name -ErrorAction SilentlyContinue
    if ($null -eq $x) { return $null }
    $x.$Name
}
# WebClient's start type: 4 = disabled. $null = the service isn't on this PC.
function Get-GlimWebClientStart { Get-GlimRegValue 'HKLM:\SYSTEM\CurrentControlSet\Services\WebClient' 'Start' }
# Everything setup.ps1 steps 8 and 9 make that isn't so now (nothing = all in
# place): the rules, stored and as Windows applies them, the firewall itself,
# and the PC-wide settings. Reads only; no elevation needed.
function Get-GlimNetworkProblems([string]$Sid, [int]$ProxyPort = 47643) {
    $want = @(Get-GlimFirewallRules $ProxyPort)
    $rules = @(Get-NetFirewallRule -Group 'Glim agent sandbox' -ErrorAction SilentlyContinue)
    if ($rules.Count -ne $want.Count) { "$($rules.Count) of the $($want.Count) 'Glim agent sandbox' firewall rules" }
    foreach ($w in $want) {
        $h = @($rules | Where-Object { $_.Name -eq $w.Name })
        if ($h.Count -ne 1) { "firewall rule '$($w.Display)' is missing"; continue }
        $diff = Get-GlimFirewallDiff $h[0] $w $Sid
        if ($diff) { "firewall rule '$($w.Display)' changed: $diff" }
        # As applied: a rule can be stored and still not count (a policy that
        # ignores local rules, for one).
        $a = @(Get-NetFirewallRule -PolicyStore ActiveStore -Name $w.Name -ErrorAction SilentlyContinue)
        if ($a.Count -ne 1 -or "$($a[0].Enabled)" -ne 'True' -or "$($a[0].PrimaryStatus)" -in 'Error', 'Degraded') { "Windows isn't applying firewall rule '$($w.Display)'" }
    }
    foreach ($p in @(Get-NetFirewallProfile -PolicyStore ActiveStore)) {
        if ("$($p.Enabled)" -ne 'True') { "Windows Firewall is off for the $($p.Name) profile" }
        if ("$($p.AllowLocalFirewallRules)" -eq 'False') { "a policy makes Windows ignore this PC's own firewall rules ($($p.Name) profile)" }
    }
    $wc = Get-GlimWebClientStart
    if ($null -ne $wc) {
        if ($wc -ne 4) { "the WebClient service (WebDAV) isn't disabled" }
        $sv = Get-Service -Name WebClient -ErrorAction SilentlyContinue
        if ($sv -and "$($sv.Status)" -ne 'Stopped') { "the WebClient service (WebDAV) is $($sv.Status)" }
    }
    foreach ($n in $GlimSmbOff) { $v = Get-GlimRegValue $GlimSmbPolicy $n; if ($null -eq $v -or $v -ne 0) { "SMB policy $n isn't 0" } }
    if (Get-GlimChoice 'DenyAgentCom') { foreach ($c in $GlimComLimits) { if (-not (Test-GlimComDenied $c[0] $Sid $c[1])) { "the COM limit $($c[0]) doesn't deny glim-agent" } } }
}
# Addresses as first-last pairs, sorted: Windows may show a range as a subnet.
function Get-GlimAddressSet($List) {
    $out = foreach ($x in @($List)) {
        $t = "$x"
        if ($t -match '^(.+)-(.+)$') { $a = [Net.IPAddress]::Parse($matches[1]); $b = [Net.IPAddress]::Parse($matches[2]) }
        elseif ($t -match '^(.+)/(.+)$') {
            $a = [Net.IPAddress]::Parse($matches[1]); $by = $a.GetAddressBytes(); $mk = New-Object byte[] $by.Length
            $m2 = $matches[2]; if ($m2 -match '^\d+$') { for ($i = 0; $i -lt [int]$m2; $i++) { $mk[[Math]::Floor($i / 8)] = $mk[[Math]::Floor($i / 8)] -bor (0x80 -shr ($i % 8)) } } else { $mk = [Net.IPAddress]::Parse($m2).GetAddressBytes() }
            $lo = New-Object byte[] $by.Length; $hi = New-Object byte[] $by.Length
            for ($i = 0; $i -lt $by.Length; $i++) { $lo[$i] = $by[$i] -band $mk[$i]; $hi[$i] = $by[$i] -bor (255 -bxor $mk[$i]) }
            $a = New-Object Net.IPAddress (, $lo); $b = New-Object Net.IPAddress (, $hi)
        } else { $a = [Net.IPAddress]::Parse($t); $b = $a }
        "$a-$b"
    }
    @($out | Sort-Object) -join ','
}
# What differs between the rule and what it must be ("" = nothing).
function Get-GlimFirewallDiff($Have, $Want, [string]$Sid) {
    $af = $Have | Get-NetFirewallAddressFilter
    $pf = $Have | Get-NetFirewallPortFilter
    $sf = $Have | Get-NetFirewallSecurityFilter
    $ap = $Have | Get-NetFirewallApplicationFilter
    $sv = $Have | Get-NetFirewallServiceFilter
    $it = $Have | Get-NetFirewallInterfaceTypeFilter
    $il = $Have | Get-NetFirewallInterfaceFilter
    $all = $Want.ContainsKey('All')
    $prog = if ($Want.ContainsKey('Program')) { $Want.Program } else { 'Any' }
    $serv = if ($Want.ContainsKey('Service')) { $Want.Service } else { 'Any' }
    $bad = @()
    if ("$($Have.Enabled)" -ne 'True') { $bad += 'off' }
    if ("$($Have.Action)" -ne 'Block') { $bad += "action $($Have.Action)" }
    if ("$($Have.Direction)" -ne $Want.Dir) { $bad += "direction $($Have.Direction)" }
    if ("$($Have.Profile)" -ne 'Any') { $bad += "profile $($Have.Profile)" }
    # Exactly one entry, for it (Windows may add an owner in front); a PC-wide
    # rule names nobody.
    if ($all) { if ("$($sf.LocalUser)" -ne 'Any') { $bad += 'a user' } }
    elseif ("$($sf.LocalUser)" -notmatch ('^(O:[A-Z]{2})?(G:[A-Z]{2})?' + [regex]::Escape((Get-GlimFirewallUser $Sid)) + '$')) { $bad += 'the user' }
    if ("$($pf.Protocol)" -ne $Want.Proto) { $bad += "protocol $($pf.Protocol)" }
    $ra = @($af.RemoteAddress) -join ','
    $sameA = if (-not $Want.Remote) { $ra -eq 'Any' } else { try { (Get-GlimAddressSet $af.RemoteAddress) -eq (Get-GlimAddressSet $Want.Remote) } catch { $false } }
    if (-not $sameA) { $bad += "addresses $ra" }
    $rp = @($pf.RemotePort | Sort-Object) -join ','
    if ($rp -ne $(if ($Want.Port) { @($Want.Port | Sort-Object) -join ',' } else { 'Any' })) { $bad += "ports $rp" }
    if ("$($af.LocalAddress)" -ne 'Any' -or "$($pf.LocalPort)" -ne 'Any') { $bad += 'a local address or port' }
    if ("$($sf.RemoteUser)" -ne 'Any' -or "$($sf.RemoteMachine)" -ne 'Any' -or "$($sf.Authentication)" -ne 'NotRequired') { $bad += 'a remote user or sign-in' }
    if ("$($il.InterfaceAlias)" -ne 'Any') { $bad += "interface $($il.InterfaceAlias)" }
    if ([Environment]::ExpandEnvironmentVariables("$($ap.Program)") -ne $prog -or ("$($ap.Package)" -and "$($ap.Package)" -ne 'Any') -or "$($sv.Service)" -ne $serv -or "$($it.InterfaceType)" -ne 'Any') { $bad += 'a program, service or interface' }
    $bad -join ', '
}

# The files directly in each PATH folder (what PATH lookup runs).
function Get-GlimPathFiles {
    foreach ($f in (Get-GlimPathFolders)) {
        $errs = $null
        foreach ($c in @(Get-ChildItem -LiteralPath $f -File -Force -ErrorAction SilentlyContinue -ErrorVariable errs)) { $c.FullName }
        if ($errs) { if (-not $GlimUnlistable.Contains($f)) { $GlimUnlistable.Add($f) } }
    }
}

# $Path is $Base itself or inside it (not merely sharing a prefix:
# C:\Users\antho2 is not inside C:\Users\antho).
function Test-GlimUnder([string]$Path, [string]$Base) {
    $b = $Base.TrimEnd('\')
    $Path -ieq $b -or $Path -like "$b\*"
}

# Links (junctions, symlinks) that all users could write or retarget. They
# are never lock targets (icacls would change the link's TARGET, wherever it
# points); setup lists them and stops, to be fixed by hand.
$GlimLinkFindings = New-Object System.Collections.Generic.List[string]

# Every file and folder under $Root, walked by hand, never following a
# junction or symlink (it is yielded, so its own ACL is checked, but not
# entered). A folder it can't list goes on $GlimUnlistable.
function Get-GlimTreeItems([string]$Root) {
    $queue = New-Object System.Collections.Generic.Queue[string]
    $queue.Enqueue($Root)
    while ($queue.Count) {
        $dir = $queue.Dequeue()
        $errs = $null
        $kids = @(Get-ChildItem -LiteralPath $dir -Force -ErrorAction SilentlyContinue -ErrorVariable errs)
        if ($errs) { if (-not $GlimUnlistable.Contains($dir)) { $GlimUnlistable.Add($dir) } }
        foreach ($c in $kids) {
            $c
            if ($c.PSIsContainer -and -not ($c.Attributes -band [IO.FileAttributes]::ReparsePoint)) { $queue.Enqueue($c.FullName) }
        }
    }
}

# Items under $Root with an EXPLICIT (not inherited) allow entry that lets a
# logon SID write: Windows applies an object's explicit allows before the
# deny it inherits, so the tree's deny doesn't stop them (review 2026-11-22;
# inheritance being off is only one way to get there). Each needs its own.
# Walks $Root with the native walker (folders listed by handle, links'
# own ACLs read, never entered; the backup privilege when elevated) and
# returns @{ Path; Dir; Why } for each item whose own entry gives a logon SID
# a bit of $Mask. Folders it can't list go on $GlimUnlistable.
function Get-GlimExplicitWritable([string]$Root, [int64]$Mask = $GlimWriteBits) {
    $r = [GlimFs]::Walk($Root, 'explicit', [string[]]$GlimBroad, [uint32]$Mask, $null)
    foreach ($u in $r.Unlistable) { if (-not $GlimUnlistable.Contains($u)) { $GlimUnlistable.Add($u) } }
    # Items whose permissions couldn't be read can't be judged: reported, not skipped (review 8).
    foreach ($u in $r.Unreadable) { $x = "$u (permissions unreadable)"; if (-not $GlimUnlistable.Contains($x)) { $GlimUnlistable.Add($x) } }
    for ($i = 0; $i -lt $r.Hits.Count; $i++) { [pscustomobject]@{ Path = $r.Hits[$i]; Dir = $r.HitIsDir[$i]; Why = $r.Details[$i] } }
}

# After locking: everything in the targets (trees walked in full) that
# glim-agent can still write, and everything whose permissions couldn't be
# read (so it couldn't be verified). Needs authz.ps1. Returns @{ Writable; Unreadable }.
function Get-GlimStillWritable([string]$Sid, $Targets) {
    $writable = New-Object System.Collections.Generic.List[string]
    $unreadable = New-Object System.Collections.Generic.List[string]
    $seen = @{}
    $checker = New-Object GlimAuthz+Checker $Sid
    try {
        foreach ($t in $Targets) {
            # A target denied everything (in your profile) must not be readable either.
            $mask = if ($t.Deny -eq 'all') { $GlimRead -bor $GlimWrite } else { $GlimWrite }
            $k = $t.Path.ToLowerInvariant()
            if (-not $seen.ContainsKey($k)) {
                $seen[$k] = $true
                $e = 0
                $sd = [GlimFs]::ReadSd($t.Path, [ref]$e)
                for ($n = 0; $null -eq $sd -and [GlimFs]::Gone($e) -and $n -lt 3; $n++) { Start-Sleep -Milliseconds 50; $sd = [GlimFs]::ReadSd($t.Path, [ref]$e) }
                if ($null -eq $sd -and [GlimFs]::Gone($e)) { continue }   # deleted since the list was made: nothing there
                if ($null -eq $sd) { $unreadable.Add("$($t.Path) (error $e)") }
                elseif ($checker.Granted($sd) -band $mask) { $writable.Add($t.Path) }
            }
            if ($t.Scope -eq 'tree') {
                $r = [GlimFs]::Walk($t.Path, 'access', $null, [uint32]$mask, $checker)
                foreach ($h in $r.Hits) { if (-not $seen.ContainsKey($h.ToLowerInvariant())) { $seen[$h.ToLowerInvariant()] = $true; $writable.Add($h) } }
                foreach ($u in $r.Unreadable) { $unreadable.Add($u) }
                foreach ($u in $r.Unlistable) { $unreadable.Add("$u (not checked in full)") }
            }
        }
    } finally { $checker.Dispose() }
    foreach ($d in $GlimUnlistable) { $x = "$d (not checked in full)"; if (-not $unreadable.Contains($x)) { $unreadable.Add($x) } }
    @{ Writable = @($writable | Sort-Object -Unique); Unreadable = @($unreadable | Sort-Object -Unique) }
}

# Can only SYSTEM, Administrators or TrustedInstaller change what this security
# descriptor protects (owner + every allow entry; inherit-only ones count)?
# "" = yes, else who else can.
function Get-GlimOtherWriters([byte[]]$Sd) {
    $adm = 'S-1-5-18', 'S-1-5-32-544', 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'
    $r = New-Object Security.AccessControl.RawSecurityDescriptor ($Sd, 0)
    $bad = @()
    if (-not $r.Owner -or $adm -notcontains $r.Owner.Value) { $bad += "owner $(if ($r.Owner) { $r.Owner.Value } else { 'nobody' })" }
    if (-not $r.DiscretionaryAcl) { $bad += 'no DACL' }
    else {
        foreach ($a in $r.DiscretionaryAcl) {
            if ($a -isnot [Security.AccessControl.QualifiedAce]) { $bad += 'an entry of an unknown kind'; continue }
            if ($a.AceQualifier -ne 'AccessAllowed' -or $adm -contains $a.SecurityIdentifier.Value) { continue }
            if (([int64]$a.AccessMask -band 0x500D0156)) { $bad += ('{0}: 0x{1:X}' -f $a.SecurityIdentifier.Value, $a.AccessMask) }
        }
    }
    $bad -join '; '
}

# glim-agent's tools folder and its update task (tools.ps1): everything that
# isn't as it must be (empty = fine). Elevated: all of it; else what can be read.
function Get-GlimToolsProblems {
    $dir = Join-Path $env:ProgramW6432 'GlimAgentTools'
    $bad = New-Object System.Collections.Generic.List[string]
    if (-not [GlimFs]::IsRealDir($dir)) { $bad.Add("$dir is not a real folder"); return , $bad.ToArray() }
    $own = [string[]]@('S-1-5-18', 'S-1-5-32-544')
    $w = [GlimFs]::SameDir($dir, 'D:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1200a9;;;BU)', $own); if ($w) { $bad.Add("$dir`: $w") }
    $items = @("$dir\staging") + @(Get-ChildItem -LiteralPath $dir -Force | ForEach-Object FullName | Where-Object { $_ -ne "$dir\staging" })
    foreach ($n in 'update.ps1') { if (-not (Test-Path -LiteralPath "$dir\$n")) { $bad.Add("$dir\$n is missing") } }
    foreach ($p in $items) {
        $e = 0; $sd = [GlimFs]::ReadSd($p, [ref]$e)
        if ($null -eq $sd) { $bad.Add("$p can't be read (error $e; run elevated)"); continue }
        if ([GlimFs]::IsLink($p)) { $bad.Add("$p is a link") }
        $o = Get-GlimOtherWriters $sd; if ($o) { $bad.Add("$p can be changed by: $o") }
    }
    $tf = Join-Path $env:SystemRoot 'System32\Tasks\Glim\GlimAgentTools update'
    foreach ($p in (Split-Path $tf -Parent), $tf) {
        $e = 0; $sd = [GlimFs]::ReadSd($p, [ref]$e)
        if ($null -eq $sd) { $bad.Add("$p can't be read (error $e; run elevated)"); continue }
        $o = Get-GlimOtherWriters $sd; if ($o) { $bad.Add("$p can be changed by: $o") }
    }
    try {
        $svc = New-Object -ComObject Schedule.Service; $svc.Connect()
        $t = $svc.GetFolder('\Glim').GetTask('GlimAgentTools update')
        $rs = New-Object Security.AccessControl.RawSecurityDescriptor $t.GetSecurityDescriptor(5)   # owner, DACL
        $b = New-Object byte[] $rs.BinaryLength; $rs.GetBinaryForm($b, 0)
        $o = Get-GlimOtherWriters $b; if ($o) { $bad.Add("the update task can be changed by: $o") }
        $x = [xml]$t.Xml
        $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        if ([string]$x.Task.Principals.Principal.UserId -ne 'S-1-5-18') { $bad.Add('the update task does not run as SYSTEM') }
        $acts = @($x.Task.Actions.ChildNodes)
        if ($acts.Count -ne 1 -or $acts[0].LocalName -ne 'Exec' -or [string]$acts[0].Command -ne $ps -or [string]$acts[0].Arguments -ne "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$dir\update.ps1`"") { $bad.Add('the update task runs something else') }
    } catch { $bad.Add("the update task can't be read ($($_.Exception.Message.Trim()))") }
    , $bad.ToArray()
}

# ── Microsoft Defender's own folder (owner 2026-11-29) ──────────────────────
# With Tamper Protection on, nobody (elevated administrators included) may
# change permissions in it, so setup can't put glim-agent's deny there. They
# CAN be read, so instead of trusting that, its safety is PROVEN: glim-agent's
# real access (AuthZ) to every item in it that can be read, what it would get
# on a file or folder that inherits its permissions from each folder there
# later, and that it can't replace the folder from its parent. (Not covered:
# something Defender itself gives other permissions, or moves in; the next
# check sees it.) Only this exact folder; never a link; owner SYSTEM,
# Administrators or TrustedInstaller.
$GlimDefender = Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'Microsoft\Windows Defender'
function Test-GlimTamperProtection { try { (Get-MpComputerStatus -ErrorAction Stop).IsTamperProtected -eq $true } catch { $false } }

# @{ Exists; Tamper; Bad (what isn't safe); Unreadable (couldn't be judged);
# Items; Ok }: Ok only with Tamper Protection on and nothing bad. Unreadable
# items are neither: callers report them as NOT verified.
function Get-GlimDefenderProof([string]$Sid, [string]$Root = $GlimDefender, [switch]$AssumeTamper) {
    $bad = New-Object System.Collections.Generic.List[string]
    $unread = New-Object System.Collections.Generic.List[string]
    $items = 0
    $there = [GlimFs]::Exists($Root) -ne 0
    $tamper = if ($AssumeTamper) { $true } else { Test-GlimTamperProtection }   # -AssumeTamper: tests on scratch folders
    if ($there) {
        $chk = New-Object GlimAuthz+Checker $Sid
        try {
            if (-not [GlimFs]::IsRealDir($Root)) { $bad.Add("$Root is not a real folder") }
            foreach ($p in @((Split-Path $Root -Parent), $Root)) {
                $e = 0; $sd = [GlimFs]::ReadSd($p, [ref]$e)
                if ($null -eq $sd) { $bad.Add("$p couldn't be read (error $e): not proven"); continue }
                $g = $chk.Granted($sd) -band $GlimWrite
                if ($g) { $bad.Add(('{0}: 0x{1:X}' -f $p, $g)) }
                if ($p -eq $Root) {
                    $o = (New-Object Security.AccessControl.RawSecurityDescriptor ($sd, 0)).Owner
                    $okOwners = 'S-1-5-18', 'S-1-5-32-544', 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'
                    if (-not $AssumeTamper -and (-not $o -or $okOwners -notcontains $o.Value)) { $bad.Add("$Root is owned by $(if ($o) { $o.Value } else { 'nobody' })") }
                    $later = [GlimFs]::NewChildAccess($sd, $chk) -band $GlimWrite
                    if ($later) { $bad.Add(('{0}: new items 0x{1:X}' -f $p, $later)) }
                }
            }
            if ([GlimFs]::IsRealDir($Root)) {
                $r = [GlimFs]::Walk($Root, 'proof', $null, [uint32]$GlimWrite, $chk)
                $items = $r.Items
                for ($i = 0; $i -lt $r.Hits.Count; $i++) { $bad.Add("$($r.Hits[$i]): $($r.Details[$i])") }
                foreach ($u in $r.Unreadable) { $unread.Add($u) }
                foreach ($u in $r.Unlistable) { $unread.Add("$u (not checked in full)") }
                if ($items -eq 0 -and $unread.Count) { $bad.Add("nothing in $Root could be judged: not proven") }
            }
        } finally { $chk.Dispose() }
    }
    [pscustomobject]@{ Exists = $there; Tamper = $tamper; Bad = @($bad); Unreadable = @($unread); Items = $items
        # Tamper Protection off: then setup can lock it like any tree; did it?
        Locked = ($there -and -not $tamper -and $bad.Count -eq 0 -and [GlimFs]::HasInheritableDeny($Root, $Sid, [uint32]0xD0156) -and $(if ($there) { $lw = [GlimFs]::Walk($Root, 'nodeny', [string[]]@($Sid), [uint32]0xD0156, $null); $lw.Hits.Count + $lw.Unlistable.Count + $lw.Unreadable.Count -eq 0 } else { $false }))
        Ok = ($there -and $tamper -and $bad.Count -eq 0) }
}

function Get-GlimLockTargets([string]$OwnerProfile, [switch]$Quick, [string]$AgentSid = '') {
    $out = [ordered]@{}
    # What lets it (or all users) write $p: broad entries, or (review 5 M2)
    # glim-agent's own real access, which an entry naming it, or its owning
    # the item, gives without any broad entry. An account already deleted
    # (remove.ps1) has no access to find.
    $real = $null
    if ($AgentSid) { try { $real = New-Object GlimAuthz+Checker $AgentSid } catch { if (Get-LocalUser | Where-Object { $_.SID.Value -eq $AgentSid }) { throw } } }
    function Why-Writable([string]$p) {
        $w = Get-GlimBroadWrite $p
        if ($w -or -not $real) { return $w }
        $e = 0; $sd = [GlimFs]::ReadSd($p, [ref]$e)
        if ($null -eq $sd) { return '' }   # (unreadable: reported by the walks and by check.ps1)
        $g = $real.Granted($sd) -band $GlimWrite
        if ($g) { 'glim-agent itself: 0x{0:X}' -f $g } else { '' }
    }
    try {
    function Add-Target([string]$p, [string]$scope, [string]$why, [string]$deny = 'write') {
        $k = $p.ToLowerInvariant()
        if (Test-GlimUnder $p 'C:\GlimAgent') { return }
        if ($deny -ne 'all' -and (Test-GlimUnder $p $OwnerProfile)) { return }
        # Only a real link (junction, mount point, symlink) is diverted: icacls
        # would change its target. A cloud placeholder is locked like any folder.
        if ([GlimFs]::IsLink($p)) {
            if (-not $GlimLinkFindings.Contains($p)) { $GlimLinkFindings.Add($p) }
            return
        }
        if (-not $out.Contains($k)) { $out[$k] = [pscustomobject]@{ Path = $p; Scope = $scope; Why = $why; Deny = $deny } }
    }
    foreach ($n in $GlimNamed) {
        if (Test-Path -LiteralPath $n -PathType Container) {
            $w = Why-Writable $n
            Add-Target $n 'tree' ('on the named list' + $(if ($w) { "; writable now by $w" } else { '' }))
        }
    }
    foreach ($d in (Get-CimInstance Win32_LogicalDisk | Where-Object { $_.DriveType -in 2, 3 })) {
        $root = $d.DeviceID + '\'
        if (-not (Test-Path -LiteralPath $root)) { continue }
        $w = Why-Writable $root
        if ($w) { Add-Target $root 'folder' "drive root; writable by $w" }
        $errs = $null
        $rootKids = @(Get-ChildItem -LiteralPath $root -Force -ErrorAction SilentlyContinue -ErrorVariable errs)
        if ($errs) { if (-not $GlimUnlistable.Contains($root)) { $GlimUnlistable.Add($root) } }
        foreach ($c in @($rootKids | Where-Object { $_.PSIsContainer })) {
            $w = Why-Writable $c.FullName
            if ($w) {
                $scope = if ($c.Name -eq '$Recycle.Bin') { 'folder' } else { 'tree' }
                Add-Target $c.FullName $scope "top-level folder; writable by $w"
            }
        }
        # Files directly at the root (a folder-only deny on the root doesn't reach them).
        foreach ($f in @($rootKids | Where-Object { -not $_.PSIsContainer })) {
            $w = Why-Writable $f.FullName
            if ($w) { Add-Target $f.FullName 'file' "file at the drive root; writable by $w" }
        }
    }
    foreach ($p in (Get-GlimPathFolders)) {
        $w = Why-Writable $p
        if ($w) { Add-Target $p 'tree' "on PATH; writable by $w" }
    }
    foreach ($p in (Get-GlimMissingPathParents)) {
        $w = Why-Writable $p
        if ($w) { Add-Target $p 'folder' "parent of a PATH folder that does not exist yet; writable by $w" }
    }
    foreach ($p in (Get-GlimPathAncestors)) {
        # A literal PATH entry itself is in this set too: a tree if it's a real
        # folder all users can write (it's also a PATH folder), else 'folder'.
        # A link is diverted to $GlimLinkFindings by Add-Target.
        $w = Why-Writable $p
        if ($w) { Add-Target $p 'folder' "on the way to a PATH folder; writable by $w" }
    }
    foreach ($p in (Get-GlimPathFiles)) {
        $w = Why-Writable $p
        if ($w) { Add-Target $p 'file' "program in a PATH folder; writable by $w" }
    }
    # -Quick (quick-check.ps1): the cheap places only, where a recreated
    # folder turns up; the two deep walks below are setup's and check.ps1's.
    if ($Quick) { $out.Values; return }
    # Review 4 (H2), review 5 (M1): what glim-agent can write is FOUND, not
    # listed: every item in every top-level folder of every fixed or removable
    # drive that its real access (AuthZ, from its SID and groups) lets it
    # write. Left out: C:\GlimAgent, its own Windows profile (its settings),
    # your profile (below), and folders already locked as trees (walked in full
    # by setup and check). The topmost such folder becomes a tree target
    # (what's below it is covered), a file a file target. Plus the list setup
    # saved last time (in YOUR HKCU): an item it already locked is no longer
    # writable, so it is kept by name, not found again.
    if ($AgentSid) {
        $chk = $real
        if ($chk) {
            $skip = [string[]]@(@('C:\GlimAgent', $OwnerProfile) + @(Get-GlimAgentProfile $AgentSid) + @($out.Values | Where-Object { $_.Scope -eq 'tree' } | ForEach-Object { $_.Path }))
            $roots = @("$env:SystemRoot", "$env:ProgramFiles", "${env:ProgramFiles(x86)}", "$env:ProgramW6432") | Where-Object { $_ }
            foreach ($d in (Get-CimInstance Win32_LogicalDisk | Where-Object { $_.DriveType -in 2, 3 })) {
                $roots += @(Get-ChildItem -LiteralPath ($d.DeviceID + '\') -Directory -Force -ErrorAction SilentlyContinue | ForEach-Object FullName)
            }
            foreach ($root in @($roots | Sort-Object -Unique)) {
                if (@($skip | Where-Object { Test-GlimUnder $root $_ }).Count) { continue }
                if (-not (Test-Path -LiteralPath $root) -or [GlimFs]::IsLink($root)) { continue }   # (a link: judged by its own entry, above)
                # The root itself too (the walk starts below it).
                $e0 = 0; $sd0 = [GlimFs]::ReadSd($root, [ref]$e0)
                if ($null -eq $sd0) { $x = "$root (permissions unreadable)"; if (-not $GlimUnlistable.Contains($x)) { $GlimUnlistable.Add($x) } }
                elseif ($chk.Granted($sd0) -band $GlimWrite) { Add-Target $root 'folder' "glim-agent can write it" }
                $r = [GlimFs]::Walk($root, 'access', $null, [uint32]$GlimWrite, $chk, $skip)
                foreach ($u in $r.Unlistable) { if (-not $GlimUnlistable.Contains($u)) { $GlimUnlistable.Add($u) } }
                # Items whose permissions couldn't be read: reported (not verified), never dropped.
                foreach ($u in $r.Unreadable) { $x = "$u (permissions unreadable)"; if (-not $GlimUnlistable.Contains($x)) { $GlimUnlistable.Add($x) } }
                $hits = for ($i = 0; $i -lt $r.Hits.Count; $i++) { [pscustomobject]@{ Path = $r.Hits[$i]; Dir = $r.HitIsDir[$i] } }
                foreach ($h in @($hits | Sort-Object { $_.Path.Length })) {
                    $covered = $false
                    foreach ($t in $out.Values) { if ($t.Scope -eq 'tree' -and (Test-GlimUnder $h.Path $t.Path)) { $covered = $true; break } }
                    if (-not $covered) { Add-Target $h.Path $(if ($h.Dir) { 'tree' } else { 'file' }) "inside $root; glim-agent can write it" }
                }
            }
        }
        $sv = Get-ItemProperty -Path 'HKCU:\Software\Glim\AgentSandbox' -Name Targets -ErrorAction SilentlyContinue
        if ($sv) {
            foreach ($line in @($sv.Targets)) {
                $sc, $dn, $pp = $line -split '\|', 3
                if ($pp -and (Test-Path -LiteralPath $pp)) { Add-Target $pp $sc 'locked by an earlier run' $dn }
            }
        }
    }
    # Inside every tree: files and folders whose own (explicit) entry lets all
    # users write: the tree's inherited deny doesn't beat it, so each gets its own.
    foreach ($t in @($out.Values | Where-Object { $_.Scope -eq 'tree' })) {
        foreach ($sub in (Get-GlimExplicitWritable $t.Path)) {
            $scope = if ($sub.Dir) { 'tree' } else { 'file' }
            Add-Target $sub.Path $scope "inside $($t.Path); its own entry lets write: $($sub.Why)"
        }
    }
    # Your profile (fix 2, owner 2026-11-22): every file or folder in it whose
    # own entry lets all users read or write escapes the profile's inherited
    # deny, so it gets its own deny of everything for glim-agent.
    foreach ($sub in (Get-GlimExplicitWritable $OwnerProfile $GlimReadWriteBits)) {
        $scope = if ($sub.Dir) { 'tree' } else { 'file' }
        Add-Target $sub.Path $scope "in your profile; its own entry lets all users in: $($sub.Why)" 'all'
    }
    $out.Values
    } finally { if ($real) { $real.Dispose() } }
}
