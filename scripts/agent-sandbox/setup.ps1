# Agent sandbox setup (docs/agent-sandbox-plan.md §1-2; owner decision a, 2026-11-22).
#
# Run once by the owner, in an ELEVATED Windows PowerShell (one UAC prompt):
#   powershell -ExecutionPolicy Bypass -File scripts\agent-sandbox\setup.ps1 -DryRun   # shows every step, changes nothing
#   powershell -ExecutionPolicy Bypass -File scripts\agent-sandbox\setup.ps1           # does them
#
# What it does (and nothing else):
#   1. Creates the local user glim-agent (member of Users only), with a random
#      32-character password that nobody sees: it goes straight into the
#      OWNER's Credential Manager as Glim/AgentUserPassword (never on screen,
#      disk or a log).
#   2. Hides glim-agent from the sign-in screen.
#   3. Denies it "Log on through Remote Desktop Services" and "Access this
#      computer from the network" (secedit, by SID).
#   4. Creates C:\GlimAgent\work: only SYSTEM, Administrators, the owner
#      (full) and glim-agent (modify).
#   5. Adds a deny ACE for glim-agent on the owner's profile folder.
#   6. Denies glim-agent (only) write + delete on every folder in
#      targets.ps1's list: C:\tests, C:\glimtest, C:\c, C:\Drivers, every
#      top-level folder on a fixed/removable drive and every PATH folder
#      outside your profile that all users can write, and each drive root
#      (that folder only). The dry run prints the exact list. Your access
#      and other users' don't change. The verified list is saved in your
#      HKCU for quick-check.ps1 (Glim re-checks it before each sandbox use).
#   7. Checks glim-agent holds no powerful user right.
#   8. Windows Firewall rules. For glim-agent's SID: it may connect only to
#      the allowlisting proxy (proxy.ps1) on 127.0.0.1, nothing may connect
#      in to it (plan §2). For the whole PC (owner 2026-12-01): SMB (shared
#      folders) only on port 445 and only to private addresses.
#   9. PC-wide settings for services that connect on anyone's behalf (owner
#      2026-12-01): the WebClient service (WebDAV) off, SMB's other ports and
#      QUIC off. What was there before is kept in HKCU for remove.ps1.
#      Only if you ask (kept for later runs; off otherwise):
#      -DenyAgentCom    Windows' COM limits deny glim-agent (only it), so it
#                       can't ask BITS or Delivery Optimization to download.
#      -BlockAutoProxy  the service that fetches automatic proxy scripts gets
#                       no network, for the whole PC.
#      net-check.ps1 proves 8 and 9 by trying.
#
# Safe to run again: an existing glim-agent keeps its password (use
# -RotatePassword to make a new one), and each step checks before it acts.
# Undo: scripts\agent-sandbox\remove.ps1.

[CmdletBinding()]
param(
    [switch]$DryRun,
    [switch]$RotatePassword,
    [int]$ProxyPort = 47643,
    [switch]$DenyAgentCom,
    [switch]$BlockAutoProxy,
    [switch]$EnableAgent   # enable glim-agent at the end even if it was disabled before this run
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3

$AgentName = 'glim-agent'
$Root = 'C:\GlimAgent'
$Work = Join-Path $Root 'work'
$CredTarget = 'Glim/AgentUserPassword'

. (Join-Path $PSScriptRoot 'cred.ps1')
. (Join-Path $PSScriptRoot 'targets.ps1')
. (Join-Path $PSScriptRoot 'authz.ps1')

function Step([string]$what) { Write-Host ("- " + $what) }
function Act([string]$what, [scriptblock]$do) {
    if ($DryRun) { Write-Host ("  would: " + $what) -ForegroundColor Yellow }
    else { Write-Host ("  doing: " + $what); & $do }
}

$id = [Security.Principal.WindowsIdentity]::GetCurrent()
$isAdmin = (New-Object Security.Principal.WindowsPrincipal $id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin -and -not $DryRun) { throw 'Run this from an elevated PowerShell (Run as administrator).' }
$Owner = $id.Name                       # DOMAIN\user of the person running it
$OwnerProfile = $env:USERPROFILE
if ($Owner -match '\\(SYSTEM|glim-agent)$') { throw "Run this as yourself, not as $Owner." }
Write-Host "Owner: $Owner  Profile: $OwnerProfile  DryRun: $DryRun"

# ── 1. The user ──────────────────────────────────────────────────────────────
Step "1. Local user $AgentName"
$user = Get-LocalUser -Name $AgentName -ErrorAction SilentlyContinue
function New-AgentPassword {
    # 32 characters from a 64-symbol alphabet (256 mod 64 = 0: no bias), from
    # the OS's CSPRNG; drawn again until it has upper, lower, digit and symbol,
    # so Windows' complexity policy (if on) never refuses it.
    $alphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789!#%+=?@'.ToCharArray()
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    while ($true) {
        $bytes = New-Object byte[] 32
        $rng.GetBytes($bytes)
        $s = -join ($bytes | ForEach-Object { $alphabet[$_ % $alphabet.Length] })
        if ($s -cmatch '[A-Z]' -and $s -cmatch '[a-z]' -and $s -match '[0-9]' -and $s -match '[!#%+=?@]') { return $s }
    }
}
if (-not $user) {
    Act "create $AgentName (Users only), random password into your Credential Manager as $CredTarget" {
        $plain = New-AgentPassword
        $pw = ConvertTo-SecureString $plain -AsPlainText -Force
        # Saved first: if creating the user fails, a stale entry is harmless;
        # the other way round would leave a user whose password nobody knows.
        Write-GlimCredential -Target $CredTarget -Secret $plain
        $plain = $null
        New-LocalUser -Name $AgentName -Password $pw -PasswordNeverExpires -UserMayNotChangePassword -AccountNeverExpires -Description 'Glim agent sandbox' | Out-Null
    }
} elseif ($RotatePassword) {
    Act "new random password for $AgentName, saved over $CredTarget" {
        $plain = New-AgentPassword
        Set-LocalUser -Name $AgentName -Password (ConvertTo-SecureString $plain -AsPlainText -Force)
        Write-GlimCredential -Target $CredTarget -Secret $plain
        $plain = $null
    }
} else {
    Write-Host "  exists (password kept)"
    if (-not (Test-GlimCredential -Target $CredTarget)) { Write-Warning "  $CredTarget is missing from your Credential Manager: run again with -RotatePassword" }
}

# A member of Users (New-LocalUser adds it to no group at all, and without
# Users it can't log on locally: found on the owner's first run), and in no
# other local group (Administrators, Backup Operators, Remote Desktop Users,
# Hyper-V Administrators, Remote Management Users ...).
# By the user's own group list (ADSI), which doesn't trip over orphaned SIDs
# in a group the way Get-LocalGroupMember does.
if ($user -or -not $DryRun) {
    $u = Get-LocalUser -Name $AgentName -ErrorAction SilentlyContinue
    if ($u) {
        $adsiUser = [ADSI]"WinNT://$env:COMPUTERNAME/$AgentName,user"
        $inUsers = $false
        foreach ($g in @($adsiUser.Groups())) {
            $gs0 = (New-Object Security.Principal.SecurityIdentifier ($g.GetType().InvokeMember('objectSid', 'GetProperty', $null, $g, $null)), 0).Value
            if ($gs0 -eq 'S-1-5-32-545') { $inUsers = $true }
        }
        if (-not $inUsers) {
            $usersName = (New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-545').Translate([Security.Principal.NTAccount]).Value.Split('\')[-1]
            Act "add $AgentName to $usersName" { ([ADSI]"WinNT://$env:COMPUTERNAME/$usersName,group").Add($adsiUser.Path) }
        }
        foreach ($g in @($adsiUser.Groups())) {
            $gName = $g.GetType().InvokeMember('Name', 'GetProperty', $null, $g, $null)
            $gSid = (New-Object Security.Principal.SecurityIdentifier ($g.GetType().InvokeMember('objectSid', 'GetProperty', $null, $g, $null)), 0).Value
            if ($gSid -ne 'S-1-5-32-545') {
                Act "remove $AgentName from $gName ($gSid)" { ([ADSI]"WinNT://$env:COMPUTERNAME/$gName,group").Remove($adsiUser.Path) }
            }
        }
    }
}

# glim-agent's SID, kept in YOUR registry (only you can write it) as soon as
# the user exists, so remove.ps1 can clean up even if setup stops part way.
$u0 = Get-LocalUser -Name $AgentName -ErrorAction SilentlyContinue
if ($u0) {
    $k0 = 'HKCU:\Software\Glim\AgentSandbox'
    $saved0 = Get-ItemProperty -Path $k0 -Name Sid -ErrorAction SilentlyContinue
    if (-not $saved0 -or $saved0.Sid -ne $u0.SID.Value) {
        Act "remember $AgentName's SID in $k0" {
            if (-not (Test-Path $k0)) { New-Item -Path $k0 -Force | Out-Null }
            New-ItemProperty -Path $k0 -Name Sid -Value $u0.SID.Value -PropertyType String -Force | Out-Null
        }
    }
}

# ── 1b. glim-agent stopped while its sandbox is (re)built ───────────────────
# Review 3 (H-2): Windows checks access when a handle is OPENED, so a handle a
# glim-agent process opened before this run (WRITE_DAC on an all-users Full
# Control folder, say) would still work after every lock below. So: account
# disabled, every process it runs stopped and none left, BEFORE anything is
# built or locked; re-enabled at the very end, only if everything passed. If
# setup stops part way, glim-agent stays disabled (safe; run setup again).
$agentStopped = $false
$wasEnabled = $false
$ub = Get-LocalUser -Name $AgentName -ErrorAction SilentlyContinue
if ($ub) {
    # An account that is disabled when setup starts stays disabled (you may
    # have meant it) unless you say -EnableAgent: needed after a run that
    # stopped part way, which leaves it disabled.
    $wasEnabled = [bool]$ub.Enabled -or $EnableAgent
    if (-not $wasEnabled) { Write-Host "  note: $AgentName is disabled and will stay so; if an earlier setup run stopped part way, run this with -EnableAgent instead" -ForegroundColor Yellow }
    Step "1b. Stop $AgentName while its sandbox is built (enabled again at the end, only if everything passes)"
    Act "disable $AgentName and stop every process it runs" {
        Disable-LocalUser -Name $AgentName
        # Two independent ways, so a process whose owner can't be read isn't
        # silently missed (security review 2026-11-26): its owner (GetOwner),
        # and membership in any of glim-agent's logon sessions.
        $its = {
            $ids = New-Object System.Collections.Generic.HashSet[uint32]
            foreach ($p in @(Get-CimInstance Win32_Process)) {
                $o = try { $p | Invoke-CimMethod -MethodName GetOwner } catch { $null }
                if ($o -and $o.User -eq $AgentName -and $o.Domain -eq $env:COMPUTERNAME) { [void]$ids.Add($p.ProcessId) }
            }
            $acct = Get-CimInstance Win32_UserAccount -Filter "LocalAccount=True AND Name='$AgentName'"
            if ($acct) {
                foreach ($ls in @(Get-CimAssociatedInstance -InputObject $acct -ResultClassName Win32_LogonSession -ErrorAction SilentlyContinue)) {
                    foreach ($p in @(Get-CimAssociatedInstance -InputObject $ls -ResultClassName Win32_Process -ErrorAction SilentlyContinue)) { [void]$ids.Add($p.ProcessId) }
                }
            }
            @(Get-CimInstance Win32_Process | Where-Object { $ids.Contains([uint32]$_.ProcessId) })
        }
        foreach ($p in (& $its)) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue }
        Start-Sleep -Milliseconds 500
        $left = @(& $its)
        if ($left.Count) { throw "$($left.Count) $AgentName process(es) wouldn't stop ($((($left | ForEach-Object Name) -join ', '))). Restart Windows, then run setup.ps1 again." }
        # Review 4 (H1): a process can hide its token from both lookups above
        # and refuse to be stopped, but it keeps its logon session alive, and
        # LSA lists logon sessions without touching any process. Any session
        # of glim-agent's left (a few seconds' grace for Windows to close the
        # ones just ended) = something of its may still hold handles.
        $sidB = $ub.SID.Value
        $n = -1
        for ($i = 0; $i -lt 10; $i++) { $n = [GlimLsa]::SessionsFor($sidB); if ($n -eq 0) { break }; Start-Sleep -Seconds 1 }
        if ($n -ne 0) { throw $(if ($n -lt 0) { "couldn't ask Windows for $AgentName's logon sessions; run setup.ps1 again" } else { "$AgentName still has $n logon session(s) after its processes were stopped (something of its may still be running). Restart Windows, then run setup.ps1 again." }) }
        $script:agentStopped = $true
    }
}

# ── 2. Hidden from the sign-in screen ────────────────────────────────────────
Step '2. Hidden from the sign-in screen'
$ul = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon\SpecialAccounts\UserList'
$cur = (Get-ItemProperty -Path $ul -Name $AgentName -ErrorAction SilentlyContinue)
if (-not $cur -or $cur.$AgentName -ne 0) {
    Act "set $ul\$AgentName = 0" {
        if (-not (Test-Path $ul)) { New-Item -Path $ul -Force | Out-Null }
        New-ItemProperty -Path $ul -Name $AgentName -Value 0 -PropertyType DWord -Force | Out-Null
    }
} else { Write-Host '  already hidden' }

# ── 3. Logon rights ──────────────────────────────────────────────────────────
Step '3. Deny Remote Desktop logon and network logon'
$agentUser = Get-LocalUser -Name $AgentName -ErrorAction SilentlyContinue
$agentSid = if ($agentUser) { $agentUser.SID.Value } else { $null }
if (-not $agentSid) { Write-Host '  (after step 1 creates the user)' }
elseif (-not $isAdmin) { Write-Host '  (not elevated: secedit can only read the rights elevated; skipped in this dry run)' -ForegroundColor Yellow }
else {
    $tmp = Join-Path $env:TEMP ('glim-secedit-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmp | Out-Null
    try {
        secedit /export /cfg "$tmp\cur.inf" /areas USER_RIGHTS /quiet | Out-Null
        if (-not (Test-Path -LiteralPath "$tmp\cur.inf")) { throw "secedit /export wrote nothing (exit $LASTEXITCODE)" }
        $lines = Get-Content "$tmp\cur.inf"
        $need = @()
        foreach ($right in 'SeDenyRemoteInteractiveLogonRight', 'SeDenyNetworkLogonRight') {
            $line = $lines | Where-Object { $_ -match "^$right\s*=" }
            $held = if ($line) { @((($line -split '=', 2)[1]) -split ',' | ForEach-Object { $_.Trim() }) } else { @() }
            if ($held -notcontains "*$agentSid" -and $held -notcontains $AgentName -and $held -notcontains "$env:COMPUTERNAME\$AgentName") {
                $existing = if ($line) { ($line -split '=', 2)[1].Trim() } else { '' }
                $value = if ($existing) { "$existing,*$agentSid" } else { "*$agentSid" }
                $need += "$right = $value"
            }
        }
        if ($need.Count -eq 0) { Write-Host '  already denied' }
        else {
            Act ("secedit: " + (($need | ForEach-Object { ($_ -split ' = ')[0] }) -join ', ')) {
                @('[Unicode]', 'Unicode=yes', '[Version]', 'signature="$CHICAGO$"', 'Revision=1', '[Privilege Rights]') + $need | Set-Content -Path "$tmp\new.inf" -Encoding Unicode
                secedit /configure /db "$tmp\new.sdb" /cfg "$tmp\new.inf" /areas USER_RIGHTS /quiet | Out-Null
                if ($LASTEXITCODE -ne 0) { throw "secedit failed ($LASTEXITCODE)" }
            }
        }
    } finally { Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue }
}

# ── 4. The workspace ─────────────────────────────────────────────────────────
Step "4. $Work (SYSTEM, Administrators, you: full; ${AgentName}: modify inside it, nothing more on it or $Root)"
# Review 2026-11-26 (HIGH-A): icacls is never run on an existing $Root: it
# re-stamps everything inside from the folder's ACL, so a hard link glim-agent
# planted there would hand it Modify on the linked file. Both folders are
# created in one step with their final permissions (CreateDirSddl). On them
# glim-agent gets only what it needs to reach and fill $Work: list/traverse
# $Root; list/traverse + add files and folders on $Work, but no delete,
# rename or permission change of either; Modify on what's INSIDE $Work
# (inherit-only). $Work also holds $Keep, a file glim-agent can read but not
# delete, so $Work is never empty and can't be turned into a junction (review
# 3 M-3: an empty folder can, with just add-file rights). $Root holds nothing
# but $Work (review 3 L-6). Re-runs only read all three back; anything else
# stops setup.
$Keep = Join-Path $Work '.glim-keep'
if (-not $agentSid) { Write-Host '  (after step 1 creates the user)' }
else {
    $me = $id.User.Value
    $rootSddl = "D:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;FA;;;$me)(A;;0x1200a9;;;$agentSid)"
    $workSddl = "D:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;FA;;;$me)(A;;0x1200af;;;$agentSid)(A;OICIIO;0x1301bf;;;$agentSid)"
    $keepSddl = "D:PAI(A;;FA;;;SY)(A;;FA;;;BA)(A;;FA;;;$me)(A;;0x120089;;;$agentSid)"
    $owners = [string[]]@('S-1-5-18', 'S-1-5-32-544', $me)
    function New-Keep {
        # Created by this elevated run (owner: Administrators), then given its
        # own protected DACL through the non-propagating writer.
        $fs = [IO.File]::Open($Keep, 'CreateNew', 'Write', 'None'); $fs.Close()
        $rc = [GlimFs]::SetDaclSddl($Keep, $keepSddl); if ($rc -ne 0) { throw "couldn't set $Keep's permissions (error $rc)" }
    }
    $rootWhy = if (Test-Path -LiteralPath $Root) { [GlimFs]::SameDir($Root, $rootSddl, $owners) } else { 'missing' }
    $workWhy = if (Test-Path -LiteralPath $Work) { [GlimFs]::SameDir($Work, $workSddl, $owners) } else { 'missing' }
    if ($rootWhy -eq '' -and $workWhy -eq '') {
        if (Test-Path -LiteralPath $Keep) { Write-Host '  already set' }
        else { Act "add $Keep (keeps $Work from ever being empty)" { New-Keep } }   # setups before review 3
    }
    elseif ($rootWhy -eq 'missing') {
        Act "create $Root and $Work with their permissions" {
            $rc = [GlimFs]::CreateDirSddl($Root, $rootSddl); if ($rc -ne 0) { throw "couldn't create $Root (error $rc)" }
            $rc = [GlimFs]::CreateDirSddl($Work, $workSddl); if ($rc -ne 0) { throw "couldn't create $Work (error $rc)" }
            New-Keep
        }
    } else {
        # An older setup's layout (glim-agent had Modify on $Root itself) is
        # rebuilt only while there is nothing in it but an empty, real $Work
        # (then no item exists for a permission change to reach), and only
        # after step 1b stopped glim-agent: no process of its is left, and no
        # handle to $Root is open anywhere (review 3 H-1: a handle held from
        # before could turn the emptied $Root into a junction mid-rebuild).
        $kids = @(Get-ChildItem -LiteralPath $Root -Force -ErrorAction Stop)
        $emptyWork = $kids.Count -eq 0 -or ($kids.Count -eq 1 -and $kids[0].Name -eq 'work' -and [GlimFs]::IsRealDir($Work) -and
            @(Get-ChildItem -LiteralPath $Work -Force -ErrorAction Stop).Count -eq 0)
        $rootReal = [GlimFs]::IsRealDir($Root) -and ([GlimFs]::SameDir($Root, $rootSddl, $owners) -notmatch '^(owner is|it is a link|not a folder|can''t read)')
        if (-not ($emptyWork -and $rootReal)) {
            throw "$Root isn't as setup makes it ($Root`: $(if ($rootWhy) { $rootWhy } else { 'ok' }); $Work`: $(if ($workWhy) { $workWhy } else { 'ok' })) and isn't empty. Run remove.ps1 (it also deletes $AgentName), then setup.ps1 again; tell Claude if this keeps happening."
        }
        Act "rebuild $Root and $Work (empty) with their permissions" {
            if (-not $agentStopped) { throw "$AgentName wasn't stopped first (step 1b); not rebuilding $Root" }
            if (-not [GlimFs]::NoOtherHandles($Root) -or ((Test-Path -LiteralPath $Work) -and -not [GlimFs]::NoOtherHandles($Work))) {
                throw "something still has $Root or $Work open; restart Windows, then run setup.ps1 again"
            }
            if (Test-Path -LiteralPath $Work) { [IO.Directory]::Delete($Work, $false) }   # an empty folder only
            $rc = [GlimFs]::SetDaclSddl($Root, $rootSddl); if ($rc -ne 0) { throw "couldn't set $Root's permissions (error $rc)" }
            if (-not [GlimFs]::IsRealDir($Root)) { throw "$Root changed during the rebuild" }
            $rc = [GlimFs]::CreateDirSddl($Work, $workSddl); if ($rc -ne 0) { throw "couldn't create $Work (error $rc)" }
            New-Keep
        }
    }
    if (-not $DryRun) {
        $rootWhy = [GlimFs]::SameDir($Root, $rootSddl, $owners); $workWhy = [GlimFs]::SameDir($Work, $workSddl, $owners)
        $keepWhy = [GlimFs]::SameFile($Keep, $keepSddl, $owners)
        $others = @(Get-ChildItem -LiteralPath $Root -Force | Where-Object { $_.Name -ne 'work' })
        if ($rootWhy -or $workWhy -or $keepWhy -or $others.Count) {
            throw "after step 4: $Root $rootWhy; $Work $workWhy; $Keep $keepWhy; $(if ($others.Count) { "$Root also holds: " + (($others | ForEach-Object Name) -join ', ') })"
        }
    }
}

# ── 5. Your profile ──────────────────────────────────────────────────────────
Step "5. Deny $AgentName on $OwnerProfile"
$hasDeny = $false
if ($agentSid) {
    $hasDeny = [bool]((Get-Acl $OwnerProfile).Access | Where-Object { $_.AccessControlType -eq 'Deny' -and $(try { $_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value -eq $agentSid } catch { $false }) })
}
if ($hasDeny) { Write-Host '  already denied' }
else {
    # icacls re-stamps the whole profile (review 3 L-5): only while nothing in
    # it lets all users write (a hard link planted there would be re-stamped).
    if (-not $DryRun) {
        $bw = @(Get-GlimExplicitWritable $OwnerProfile)
        if ($bw.Count) { throw "$($bw.Count) item(s) in your profile let all users write (e.g. $($bw[0].Path)); tell Claude before setup puts its deny on your profile." }
    }
    Act "icacls $OwnerProfile /deny ${AgentName}:(OI)(CI)F" {
        # icacls puts the deny on the folder and propagates it to every child
        # that inherits (it can take a while on a big profile). A file or
        # folder with inheritance turned off doesn't get it: check.ps1 computes
        # glim-agent's access to the actual login files to catch that.
        icacls $OwnerProfile /deny "${AgentName}:(OI)(CI)F" | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "icacls $OwnerProfile failed ($LASTEXITCODE)" }
    }
}

# ── 6. Lock what everyone can write (owner 2026-11-22) ──────────────────────
Step "6. Deny $AgentName write + delete $GlimDenyRights on these folders (nobody else's access changes)"
$targets = @(Get-GlimLockTargets -OwnerProfile $OwnerProfile -AgentSid $agentSid)
$inBox = @(Get-GlimPathInSandbox $agentSid)
if ($inBox.Count) {
    $inBox | ForEach-Object { Write-Host "  PATH entry where $AgentName may write: $_" -ForegroundColor Red }
    if (-not $DryRun) { throw "$($inBox.Count) PATH entry(s) lead into a folder $AgentName may write (it could plant programs you would run). Take them off PATH, then run setup.ps1 again." }
}
foreach ($x in $GlimPathUnresolved) { Write-Warning "  PATH entry that doesn't resolve to a real folder (NOT verified): $x" }
if ($GlimUnlistable.Count) {
    Write-Warning ("  $($GlimUnlistable.Count) item(s) couldn't be listed or read while finding what to lock, so anything below or in them isn't on the list (check.ps1 stays INCOMPLETE until they're readable; run elevated). E.g. " + (($GlimUnlistable | Select-Object -First 5) -join '; '))
}
if ($GlimLinkFindings.Count) {
    $GlimLinkFindings | ForEach-Object { Write-Host "  LINK all users could change (not locked automatically: icacls would change its target): $_" -ForegroundColor Red }
    if (-not $DryRun) { throw "$($GlimLinkFindings.Count) link(s) all users could change. Tell Claude the list; they need fixing by hand before setup can finish." }
}
$lockFailed = New-Object System.Collections.Generic.List[string]
function Add-LockFailed([string]$x) { if (-not $lockFailed.Contains($x)) { $lockFailed.Add($x) } }
# AddDeny, but an item that isn't there any more (Windows error 2 or 3) is
# tried again and then let go: deleted since it was found, so there is nothing
# to lock (owner 2026-11-29). Returns -9 for that; the caller goes again, and the
# walks that follow check what's there then.
function Lock-Item([string]$p, [uint32]$need, [bool]$inherit) {
    $rc = 0
    for ($n = 0; $n -lt 3; $n++) {
        $rc = [GlimFs]::AddDeny($p, $agentSid, $need, $inherit)
        if (-not [GlimFs]::Gone($rc)) { return $rc }
        Start-Sleep -Milliseconds 100
    }
    if ([GlimFs]::Exists($p) -eq 0) { return -9 }
    $rc
}
function Get-LockWhy([int]$rc) {
    switch ($rc) {
        -3 { 'a null DACL (everyone allowed): never changed' }
        default { "Windows error $rc" }
    }
}
foreach ($t in $targets) {
    $need = if ($t.Deny -eq 'all') { 0x1F01FF } else { 0xD0156 }
    $isTree = $t.Scope -eq 'tree'
    $label = "{0}  [{1}; deny {2}]  ({3})" -f $t.Path, $t.Scope, $(if ($t.Deny -eq 'all') { 'everything' } else { 'write+delete' }), $t.Why
    if ($agentSid -and [GlimFs]::HasDeny($t.Path, $agentSid, [uint32]$need, $isTree)) { Write-Host "  already locked: $label"; continue }
    Act "lock $label" {
        # Not icacls (review 2026-11-26, H1): it goes through the Windows layer
        # that re-stamps every item below from its parent, which a hard link
        # planted in an all-users folder turns into "Users: Modify" on the
        # linked file, wherever it is. AddDeny writes this one object's DACL
        # only (owner and flags unchanged, nothing passed down); the walk below
        # then gives each item inside that glim-agent can still write its own.
        $sidNow = (Get-LocalUser -Name $AgentName).SID.Value
        if ($sidNow -ne $agentSid) { throw "$AgentName's SID changed during the run; run setup.ps1 again" }
        $rc = Lock-Item $t.Path ([uint32]$need) $isTree
        if ($rc -eq -9) { Write-Host "    gone since the list was made: $($t.Path)" }
        elseif ($rc -ne 0 -or -not [GlimFs]::HasDeny($t.Path, $sidNow, [uint32]$need, $isTree)) {
            Add-LockFailed "$($t.Path) ($(Get-LockWhy $rc))"
            Write-Host "    NOT LOCKED: $($t.Path) ($(Get-LockWhy $rc)); carrying on with the rest" -ForegroundColor Red
        }
    }
}
if ($targets.Count -eq 0) { Write-Host '  nothing to lock' }
# Every run, by result: every target, trees walked in full, glim-agent's real
# access computed on this side (AuthZ). Each item it can still write gets its
# own deny, then everything is walked again (review M3/L1: an item a past run
# missed is found again, never hidden behind an "already locked" root).
$uNow = Get-LocalUser -Name $AgentName -ErrorAction SilentlyContinue   # StrictMode: never .SID on a missing user
if ($uNow) { $agentSid = $uNow.SID.Value }
if ($DryRun) { Write-Host '  (then: every folder inside without an inheritable deny, and every item still writable by it, gets its own deny; then all is walked again)' }
elseif ($agentSid) {
    # Review M-a: every real folder in a tree must pass a deny on to what is
    # created in it later (a service's new file would otherwise be writable).
    Write-Host '  checking: every folder in the locked trees passes the deny on...'
    $nd = 0
    $lockWhy = @{}   # why a lock was refused; only the last pass below decides (review L7)
    $defSkipped = 0
    $def = Get-GlimDefenderProof -Sid $agentSid
    # Repeated while a folder found was gone when its turn came (it may have
    # been renamed): the last pass must find nothing gone, or it's reported.
    for ($np = 0; $np -lt 3; $np++) {
    $gone = @()
    foreach ($t in $targets) {
        if ($t.Scope -ne 'tree') { continue }
        $need = if ($t.Deny -eq 'all') { 0x1F01FF } else { 0xD0156 }
        $r = [GlimFs]::Walk($t.Path, 'nodeny', [string[]]@($agentSid), [uint32]$need, $null)
        # Folders that kept changing: not done, so another pass (review L-3).
        # (Ones that can't be read at all: the access walk below reports them.)
        $gone += @($r.Unfinished)
        foreach ($h in $r.Hits) {
            # Microsoft Defender's folder: Tamper Protection refuses any change,
            # so it is proven safe instead (below, again after the last walk).
            if ($def.Ok -and (Test-GlimUnder $h $GlimDefender)) { $defSkipped++; continue }
            $rc = Lock-Item $h ([uint32]$need) $true
            if ($rc -eq 0) { $nd++ } elseif ($rc -eq -9) { $gone += $h } else { $lockWhy[$h] = Get-LockWhy $rc }
        }
    }
    if (-not $gone.Count) { break }
    }
    # Not a verdict (review L7): the pass at the end locks and checks them again.
    if ($gone.Count) { Write-Host "  $($gone.Count) folder(s) kept changing while they were locked (e.g. $($gone[0])); checked again at the end" }
    if ($nd) { Write-Host "  gave $nd folder(s) inside an inheritable deny" }
    Write-Host '  checking: walking every locked tree (about a minute)...'
    $v = Get-GlimStillWritable -Sid $agentSid -Targets $targets
    if ($v.Writable.Count) {
        Write-Host "  $($v.Writable.Count) item(s) inside are still writable by it: giving each its own deny"
        foreach ($p in $v.Writable) {
            # The target it's in decides the deny (the longest path that holds it).
            $own = $null
            foreach ($t in $targets) {
                $b = $t.Path.TrimEnd('\')
                if ($p -ieq $b -or $p.StartsWith("$b\", [StringComparison]::OrdinalIgnoreCase)) { if (-not $own -or $b.Length -gt $own.Path.TrimEnd('\').Length) { $own = $t } }
            }
            $need = if ($own -and $own.Deny -eq 'all') { 0x1F01FF } else { 0xD0156 }
            # The item's own attributes, a link never followed (review LOW).
            $isDir = [GlimFs]::IsRealDir($p)   # read literally, never a link (review 3 L-7)
            $rc = Lock-Item $p ([uint32]$need) $isDir
            if ($rc -ne 0 -and $rc -ne -9) { Add-LockFailed "$p ($(Get-LockWhy $rc))" }
        }
        Write-Host '  verifying: walking every locked tree again...'
        $v = Get-GlimStillWritable -Sid $agentSid -Targets $targets
    }
    # The Defender folder's proof, taken last: what counts is what's there now.
    if ($def.Exists) {
        $def = Get-GlimDefenderProof -Sid $agentSid
        if ($def.Ok) { Write-Host "  protected by Windows Defender: $GlimDefender ($defSkipped folder(s) inside it can't take a deny; Tamper Protection is on; $($def.Items) item(s) judged$(if ($def.Unreadable.Count) { ", not counting $($def.Unreadable.Count) that couldn't be read" }): $AgentName can't write any of them, nor what inherits its permissions there later)" }
        elseif ($def.Bad.Count) { $def.Bad | Select-Object -First 20 | ForEach-Object { Add-LockFailed "$_ (in Windows Defender's folder)" } }
        elseif ($defSkipped) { Add-LockFailed "$GlimDefender (Tamper Protection went off during this run: run setup.ps1 again)" }
        if ($def.Unreadable.Count) { Write-Warning "  $($def.Unreadable.Count) item(s) in $GlimDefender couldn't be read, so they are NOT proven (check.ps1 stays INCOMPLETE), e.g. $(($def.Unreadable | Select-Object -First 3) -join '; ')" }
    }
    # Last: a target deleted and made again during the run (a file saved by
    # replacing it) has no deny of its own, and a folder that appeared in a tree
    # after the lock pass may pass none on (review L-1). Services do this all the
    # time, so it is locked and checked again, up to 3 times; what is still
    # without one then is a failure (review 3 M-1, I-5).
    $late = 0
    for ($np = 0; $np -le 3; $np++) {
        $open = New-Object System.Collections.Generic.List[object]   # what has no deny: Path, Need, Tree
        $unfin = New-Object System.Collections.Generic.List[string]
        foreach ($t in $targets) {
            $need = if ($t.Deny -eq 'all') { 0x1F01FF } else { 0xD0156 }
            $isTree = $t.Scope -eq 'tree'
            if ([GlimFs]::Exists($t.Path) -ne 0 -and -not [GlimFs]::HasDeny($t.Path, $agentSid, [uint32]$need, $isTree)) { $open.Add([pscustomobject]@{ Path = $t.Path; Need = $need; Tree = $isTree }) }
            if ($isTree) {
                $fw = [GlimFs]::Walk($t.Path, 'nodeny', [string[]]@($agentSid), [uint32]$need, $null)
                foreach ($u in $fw.Unfinished) { $unfin.Add($u) }
                foreach ($h in $fw.Hits) {
                    if ($def.Ok -and (Test-GlimUnder $h $GlimDefender)) { continue }
                    if ([GlimFs]::Exists($h) -ne 0) { $open.Add([pscustomobject]@{ Path = $h; Need = $need; Tree = $true }) }
                }
            }
        }
        if (-not $open.Count -and -not $unfin.Count) { break }
        if ($np -eq 3) {
            foreach ($o in $open) { if (-not ($lockFailed | Where-Object { $_.StartsWith("$($o.Path) (") })) { Add-LockFailed "$($o.Path) (no deny on it, or none its new items would get, at the end of the run$(if ($lockWhy.ContainsKey($o.Path)) { ": $($lockWhy[$o.Path])" }))" } }
            foreach ($u in $unfin) { Add-LockFailed "$u (last lock check not finished)" }
            break
        }
        foreach ($o in $open) {
            $rc = Lock-Item $o.Path ([uint32]$o.Need) $o.Tree
            if ($rc -eq 0) { $late++ } elseif ($rc -ne -9) { $lockWhy[$o.Path] = Get-LockWhy $rc }
        }
        Start-Sleep -Milliseconds 500
    }
    if ($late) {
        Write-Host "  locked $late item(s) that appeared during the run; verifying once more..."
        $v = Get-GlimStillWritable -Sid $agentSid -Targets $targets
    }
    if ($lockFailed.Count) { $lockFailed | ForEach-Object { Write-Host "  NOT LOCKED: $_" -ForegroundColor Red } }
    if ($v.Unreadable.Count) { Write-Warning ("  $($v.Unreadable.Count) item(s) couldn't be read or listed (NOT verified), e.g. " + (($v.Unreadable | Select-Object -First 5) -join '; ')) }
    if ($v.Writable.Count) {
        $v.Writable | Select-Object -First 50 | ForEach-Object { Write-Host "  STILL WRITABLE: $_" -ForegroundColor Red }
        throw "$($v.Writable.Count) item(s) are still writable by $AgentName after locking. No sandbox session until they're fixed (tell Claude the list; setup is safe to run again)."
    }
    if ($v.Unreadable.Count) { Write-Host "  checked: nothing readable in the locked folders is writable by it, but $($v.Unreadable.Count) item(s) were NOT verified (see above; check.ps1 will end INCOMPLETE until they are)" -ForegroundColor Yellow }
    else { Write-Host '  verified: nothing in the locked folders is writable by it' }
}
if ($lockFailed.Count) {
    throw "$($lockFailed.Count) item(s) couldn't be locked (listed above). Setup isn't finished; tell Claude the list (setup is safe to run again)."
}
# The verified list, in YOUR registry (only you can write it), for
# quick-check.ps1: it re-checks these (plus a fresh look at the cheap places)
# before every sandbox session, at each lease and daily (owner 2026-11-26).
if ($agentSid -and $targets.Count) {
    Act 'save the lock list for quick-check.ps1 in HKCU:\Software\Glim\AgentSandbox' {
        $k = 'HKCU:\Software\Glim\AgentSandbox'
        if (-not (Test-Path $k)) { New-Item -Path $k -Force | Out-Null }
        $lines = [string[]]@($targets | ForEach-Object { "$($_.Scope)|$($_.Deny)|$($_.Path)" })
        New-ItemProperty -Path $k -Name Targets -Value $lines -PropertyType MultiString -Force | Out-Null
        # The targets and the items directly inside the trees that THIS run
        # verified elevated and that SYSTEM, TrustedInstaller or Administrators
        # own: the only ones quick-check.ps1 (not elevated) may list as "not
        # verified here" when Windows won't show it their permissions. Anything
        # else it can't read fails (security review 2026-11-26: a folder
        # glim-agent owned could otherwise deny you reading it and pass).
        # glim-agent can't take ownership of these (its deny includes WO).
        $sysOwners = @('S-1-5-18', 'S-1-5-32-544', 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464')
        $sysOwned = New-Object System.Collections.Generic.List[string]
        $cands = @($targets | ForEach-Object { $_.Path }) + @($targets | Where-Object { $_.Scope -eq 'tree' } | ForEach-Object { @(Get-ChildItem -LiteralPath $_.Path -Force -ErrorAction SilentlyContinue | ForEach-Object FullName) })
        foreach ($c in $cands) {
            $e = 0; $sd = [GlimFs]::ReadSd($c, [ref]$e)
            if ($null -eq $sd) { continue }
            $o = (New-Object Security.AccessControl.RawSecurityDescriptor ($sd, 0)).Owner
            if ($o -and $sysOwners -contains $o.Value -and -not [GlimFs]::IsLink($c)) { $sysOwned.Add($c) }
        }
        New-ItemProperty -Path $k -Name SystemOwned -Value ([string[]]$sysOwned) -PropertyType MultiString -Force | Out-Null
    }
}

# ── 7. No powerful user rights (read back, elevated) ─────────────────────────
Step "7. $AgentName holds no user right beyond the harmless allowlist"
if ($agentSid -and $isAdmin) {
    $gs = @(foreach ($g in @(([ADSI]"WinNT://$env:COMPUTERNAME/$AgentName,user").Groups())) { (New-Object Security.Principal.SecurityIdentifier ($g.GetType().InvokeMember('objectSid', 'GetProperty', $null, $g, $null)), 0).Value })
    $pow = @(Get-GlimPowerfulRights -Sid $agentSid -GroupSids $gs)
    if ($pow.Count) { throw ("$AgentName holds: " + ($pow -join ', ') + ". Remove them in secpol.msc (Local Policies > User Rights Assignment), then run setup.ps1 again. No sandbox session until then.") }
    else { Write-Host '  none' }
} else { Write-Host '  (checked after step 1 creates the user, in an elevated run)' }

# ── 8. Network: the proxy only (plan §2) ────────────────────────────────────
# Windows Firewall rules that match glim-agent's SID (-LocalUser), whatever
# program it runs: it may connect to 127.0.0.1 on the proxy's port and
# nowhere else, and nothing may connect in to it. The proxy (proxy.ps1, run
# as you) checks the host name. net-check.ps1 proves all of it by trying.
Step "8. Firewall: $AgentName may reach only the proxy on 127.0.0.1:$ProxyPort; SMB only on port 445 to private addresses (PC-wide)"
if ($BlockAutoProxy) {
    Act 'remember -BlockAutoProxy' {
        if (-not (Test-Path 'HKCU:\Software\Glim\AgentSandbox')) { New-Item -Path 'HKCU:\Software\Glim\AgentSandbox' -Force | Out-Null }
        New-ItemProperty -Path 'HKCU:\Software\Glim\AgentSandbox' -Name BlockAutoProxy -Value 1 -PropertyType DWord -Force | Out-Null
    }
}
$fwGroup = 'Glim agent sandbox'
if (-not $agentSid) { Write-Host '  (after step 1 creates the user)' }
else {
    $fwWant = @(Get-GlimFirewallRules $ProxyPort)
    $lu = Get-GlimFirewallUser $agentSid
    foreach ($w in $fwWant) {
        $have = Get-NetFirewallRule -Name $w.Name -ErrorAction SilentlyContinue
        if ($have -and (Get-GlimFirewallDiff $have $w $agentSid) -eq '') { Write-Host "  already set: $($w.Display)"; continue }
        Act "firewall rule: $($w.Display)" {
            if ($have) { Remove-NetFirewallRule -Name $w.Name }
            $p = @{ Name = $w.Name; DisplayName = $w.Display; Group = $fwGroup; Direction = $w.Dir; Action = 'Block'; Protocol = $w.Proto; Profile = 'Any'; Enabled = 'True' }
            if (-not $w.ContainsKey('All')) { $p.LocalUser = $lu }
            if ($w.ContainsKey('Program')) { $p.Program = $w.Program }
            if ($w.ContainsKey('Service')) { $p.Service = $w.Service }
            if ($w.Remote) { $p.RemoteAddress = $w.Remote }
            if ($w.Port) { $p.RemotePort = $w.Port }
            New-NetFirewallRule @p | Out-Null
        }
    }
    # Nothing else in the group (an older or planted rule would show up here).
    $extra = @(Get-NetFirewallRule -Group $fwGroup -ErrorAction SilentlyContinue | Where-Object { $fwWant.Name -notcontains $_.Name })
    foreach ($x in $extra) { Act "remove unexpected rule $($x.Name) from '$fwGroup'" { Remove-NetFirewallRule -Name $x.Name } }
}

# ── 9. PC-wide: services that connect for whoever asks (owner 2026-12-01) ───
# What was there before goes to HKCU first, once, so remove.ps1 can undo it.
# By hand: Set-Service WebClient -StartupType Manual; delete the two values in
# $GlimSmbPolicy (docs/agent-sandbox-plan.md §2 "Undo").
Step '9. PC-wide: WebDAV off, SMB on other ports and over QUIC off'
$k9 = 'HKCU:\Software\Glim\AgentSandbox'
function Keep-Before([string]$name, $value, [string]$type) {
    if ($null -ne (Get-GlimRegValue $k9 $name)) { return }
    if (-not (Test-Path $k9)) { New-Item -Path $k9 -Force | Out-Null }
    New-ItemProperty -Path $k9 -Name $name -Value $value -PropertyType $type -Force | Out-Null
}
$wc = Get-GlimWebClientStart
if ($null -eq $wc) { Write-Host '  no WebClient service on this PC' }
else {
    if ($wc -eq 4) { Write-Host '  already set: WebClient disabled' }
    else { Act 'disable the WebClient service (WebDAV, web folders)' { Keep-Before 'BeforeWebClientStart' $wc 'DWord'; Set-Service -Name WebClient -StartupType Disabled } }
    $sv = Get-Service -Name WebClient -ErrorAction SilentlyContinue
    if ($sv -and "$($sv.Status)" -ne 'Stopped') {
        Act 'stop the WebClient service' { try { Stop-Service -Name WebClient -Force -ErrorAction Stop } catch { Write-Warning "  it wouldn't stop ($($_.Exception.Message)): restart Windows before net-check.ps1" } }
    }
}
foreach ($n in $GlimSmbOff) {
    $v = Get-GlimRegValue $GlimSmbPolicy $n
    if ($null -ne $v -and $v -eq 0) { Write-Host "  already set: SMB policy $n = 0"; continue }
    Act "SMB policy $n = 0 (takes effect at the latest when Windows restarts)" {
        Keep-Before "Before$n" $(if ($null -eq $v) { 'absent' } else { "$v" }) 'String'
        if (-not (Test-Path $GlimSmbPolicy)) { New-Item -Path $GlimSmbPolicy -Force | Out-Null }
        New-ItemProperty -Path $GlimSmbPolicy -Name $n -Value 0 -PropertyType DWord -Force | Out-Null
    }
}
if ($DenyAgentCom -or (Get-GlimChoice 'DenyAgentCom')) {
    if (-not $agentSid) { Write-Host '  (the COM limits: after step 1 creates the user)' }
    else {
        foreach ($c in $GlimComLimits) {
            if (Test-GlimComDenied $c[0] $agentSid $c[1]) { Write-Host "  already set: COM limit $($c[0]) denies $AgentName"; continue }
            Act "COM limit $($c[0]): deny $AgentName (nobody else's access changes)" { Set-GlimComLimit $c[0] $agentSid $c[1] $true }
        }
        Act 'remember -DenyAgentCom' {
            if (-not (Test-Path $k9)) { New-Item -Path $k9 -Force | Out-Null }
            New-ItemProperty -Path $k9 -Name DenyAgentCom -Value 1 -PropertyType DWord -Force | Out-Null
        }
    }
} else { Write-Host '  COM limits: unchanged (not chosen; -DenyAgentCom)' }
# Read back: anything not so stops here, with glim-agent still disabled.
if (-not $DryRun -and $agentSid) {
    $np9 = @(Get-GlimNetworkProblems $agentSid $ProxyPort | Where-Object { $_ -notmatch 'WebClient service \(WebDAV\) is ' })
    if ($np9.Count) { $np9 | ForEach-Object { Write-Host "  NOT SET: $_" -ForegroundColor Red }; throw "$($np9.Count) part(s) of the network limit aren't in place (listed above). Tell Claude the list; setup is safe to run again." }
}

Write-Host ''
# Everything passed: glim-agent may run again (step 1b stopped it).
if (-not $DryRun -and $agentStopped -and $wasEnabled) { Act "enable $AgentName again" { Enable-LocalUser -Name $AgentName } }
elseif (-not $DryRun -and $agentStopped) { Write-Host "  $AgentName stays disabled (it was disabled before this run; enable it with: setup.ps1 -EnableAgent)" }
if ($DryRun) { Write-Host 'Dry run: nothing was changed.' -ForegroundColor Yellow }
else { Write-Host 'Done. Next: scripts\agent-sandbox\check.ps1, then scripts\agent-sandbox\net-check.ps1 (that one not elevated).' -ForegroundColor Green }
