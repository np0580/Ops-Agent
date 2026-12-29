<#
.SYNOPSIS
  Status, start, stop and restart of application services on Windows Server
  2019/2022 and Red Hat 8/9. Run it from a VDI or terminal server.

.DESCRIPTION
  Only services listed in config\services.csv can be changed. Before each
  server is changed you see exactly what will happen and must type YES.
  Servers are done one at a time, and the run stops at the first problem.
  Servers with "DB" in the name are refused before any connection is made.

.EXAMPLE
  .\Invoke-ServiceControl.ps1 -Action List
.EXAMPLE
  .\Invoke-ServiceControl.ps1 -Action Status -Service MyApp -AskCredential
.EXAMPLE
  .\Invoke-ServiceControl.ps1 -Action Restart -Service MyApp -Server APP01 -Ticket CHG0012345 -Reason 'config change' -AskCredential
.EXAMPLE
  .\Invoke-ServiceControl.ps1 -Action Restart -Service myapp -AllServers -Ticket CHG0012345 -UserName USER -AskSudoPassword
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('List', 'Status', 'Start', 'Stop', 'Restart')][string]$Action,
    [string]$App,
    [string]$Service,
    [string[]]$Server,
    [switch]$AllServers,
    [string]$Ticket,
    [string]$Reason,
    # Your own name for the activity log; you are asked if you leave it out
    [string]$Person,
    # Windows sign-in
    [switch]$AskCredential,
    # Linux sign-in
    [string]$UserName,
    [switch]$AskSudoPassword,
    # Only for Status of a service that is not in services.csv
    [ValidateSet('Windows', 'Linux')][string]$Platform,
    # For servers that cannot be reached remotely: you run the commands yourself
    [switch]$Manual
)
Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'
$Root = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
Import-Module (Join-Path (Join-Path $Root 'shared') 'OpsShared.psm1') -Force

# Stopping one of these can cut off the server, or the way in to repair it.
$NeverStop = '^(WinRM|RpcSs|RpcEptMapper|DcomLaunch|LSM|SamSs|Netlogon|LanmanServer|LanmanWorkstation|Dnscache|TermService|sshd|NetworkManager|firewalld|sssd|dbus|dbus-broker|systemd-.*)(\.service)?$'

# ---- Runs on the Windows server ----------------------------------------------
$WindowsCore = {
    param([string]$Mode, [string]$Action, [string]$Service, [int]$Minutes, [string]$Approved)
    $ErrorActionPreference = 'Stop'
    $r = @{ Skipped = ''; Error = ''; Name = $Service; State = ''; Since = ''; Startup = ''; Running = $false; Dependents = @(); Ok = $false; Notes = @() }

    if ([Environment]::MachineName -match 'DB') { $r.Skipped = 'the server has "DB" in its name'; return $r }
    $all = @(Get-Service -ErrorAction SilentlyContinue)
    $db = @($all | Where-Object { $_.Name -match '^(MSSQLSERVER$|MSSQL\$|OracleService)' })
    if ($db.Count) { $r.Skipped = "it looks like a database server (service $($db[0].Name))"; return $r }

    $svc = $all | Where-Object { $_.Name -eq $Service } | Select-Object -First 1
    if (-not $svc) {
        $r.Error = "there is no service named '$Service' on this server"
        $byTitle = @($all | Where-Object { $_.DisplayName -eq $Service })
        if ($byTitle.Count) { $r.Error += ". That is a display name; use the service name '$($byTitle[0].Name)'" }
        return $r
    }

    function Get-State([string]$Name) { [string](Get-Service -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq $Name }).Status }
    function Get-ServicePid([string]$Name) {
        (Get-CimInstance Win32_Service | Where-Object { $_.Name -eq $Name }).ProcessId
    }
    # Running services that depend on this one, in the order they must be stopped.
    function Get-Affected($s) {
        foreach ($d in @($s.DependentServices)) {
            if ([string]$d.Status -eq 'Stopped') { continue }
            Get-Affected $d
            $d.Name
        }
    }
    function Wait-State([string]$Name, [string]$Want) {
        while ((Get-State $Name) -ne $Want) {
            if ((Get-Date) -gt $deadline) { throw "$Name did not reach the state $Want within $Minutes minutes" }
            Start-Sleep -Seconds 2
        }
    }
    function Set-Description {
        $r.Name = $svc.Name
        $r.State = Get-State $svc.Name
        $r.Running = $r.State -eq 'Running'
        $r.Startup = [string]$svc.StartType
        $id = Get-ServicePid $svc.Name
        if ($id) { try { $r.Since = (Get-Process -Id $id).StartTime.ToString('yyyy-MM-dd HH:mm') } catch { } }
    }

    $others = @(Get-Affected $svc | Select-Object -Unique)
    $r.Dependents = $others
    if ($Mode -eq 'inspect') { Set-Description; return $r }

    if ($Action -eq 'Start') { $others = @() }
    $seen = @($Approved -split ',' | Where-Object { $_ })
    if (@($others | Where-Object { $_ -notin $seen }).Count -or $seen.Count -ne $others.Count) {
        $r.Error = 'the services that depend on it changed after you approved, so nothing was done. Run it again'
        return $r
    }
    $deadline = (Get-Date).AddMinutes($Minutes)
    try {
        if ($Action -ne 'Start') {
            foreach ($n in $others + $svc.Name) {
                if ((Get-State $n) -eq 'Stopped') { continue }
                (Get-Service -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq $n }).Stop()
                Wait-State $n 'Stopped'
            }
        }
        if ($Action -ne 'Stop') {
            $up = @($svc.Name) + @(if ($others.Count) { $others[($others.Count - 1)..0] })
            foreach ($n in $up) {
                if ((Get-State $n) -eq 'Stopped') { (Get-Service -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq $n }).Start() }
                Wait-State $n 'Running'
            }
            # Three checks in a row, 5 seconds apart, with the same process ids.
            # That catches a service that starts and then crashes.
            $last = ''; $good = 0
            while ($good -lt 3) {
                $down = @($up | Where-Object { (Get-State $_) -ne 'Running' })
                $ids = @($up | ForEach-Object { Get-ServicePid $_ }) -join ','
                if ($down.Count) { $good = 0 } elseif ($ids -eq $last) { $good++ } else { $good = 1 }
                $last = $ids
                if ($good -lt 3) {
                    if ((Get-Date) -gt $deadline) { throw "$($up -join ', ') did not stay running" }
                    Start-Sleep -Seconds 5
                }
            }
        }
        $r.Ok = $true
    } catch { $r.Notes += $_.Exception.Message }
    if (-not $r.Ok) { foreach ($n in $others) { $r.Notes += "$n is $(Get-State $n)" } }
    Set-Description
    $r
}

# ---- Talking to a server -----------------------------------------------------
function Get-PlainText([Security.SecureString]$Secret) {
    if (-not $Secret) { return '' }
    (New-Object Net.NetworkCredential '', $Secret).Password
}

function Invoke-OnServer($Target, [string]$Mode, [string]$Approved = '') {
    if ($Target.Platform -eq 'Windows') {
        return Invoke-Command -ComputerName $Target.Server @WinLogin -ScriptBlock $WindowsCore -ArgumentList $Mode, $Action, $Target.Service, $Target.MaxRestartMinutes, $Approved
    }
    $r = @{ Skipped = ''; Error = ''; Name = $Target.Service; State = ''; Since = ''; Startup = ''; Running = $false; Dependents = @(); Ok = $false; Notes = @() }
    $script = (Get-Content -LiteralPath (Join-Path $PSScriptRoot 'service_control.sh') -Raw) -replace "`r", ''
    $login = if ($UserName) { "$UserName@$($Target.Server)" } else { $Target.Server }
    $words = if ($Mode -eq 'inspect') { "inspect '$($Target.Service)'" }
    else { "act $($Action.ToLower()) '$($Target.Service)' $($Target.MaxRestartMinutes) '$Approved'" }
    # The password travels inside the encrypted ssh connection, never on a command line.
    $secret = if ($Mode -eq 'act') { Get-PlainText $SudoSecret } else { '' }
    $out = @(($script.TrimEnd() + "`n" + $secret) | & ssh -T -o ConnectTimeout=15 -o ServerAliveInterval=15 $login "bash -s -- $words")
    $code = $LASTEXITCODE
    $secret = $null
    $seen = $false
    foreach ($line in $out) {
        if ($line -notmatch '^OPS\|(\w+)\|(.*)$') { continue }
        $seen = $true; $v = $Matches[2].Trim()
        switch ($Matches[1]) {
            'skip' { $r.Skipped = $v }
            'error' { $r.Error = $v }
            'name' { $r.Name = $v }
            'state' { $r.State = $v; $r.Running = $v -like 'active/*' }
            'since' { $r.Since = $v }
            'startup' { $r.Startup = $v }
            'dependent' { $r.Dependents += $v }
            'result' { $r.Ok = $v -eq 'ok' }
            'note' { $r.Notes += $v }
        }
    }
    if (-not $seen -or $code -eq 255) { throw "ssh ended with code $code before a complete answer arrived" }
    $r
}

# ---- One change ---------------------------------------------------------------
function Get-ManualCommand($Target) {
    $verb = $Action.ToLower()
    if ($Target.Platform -eq 'Linux') { "sudo systemctl $verb '$($Target.Service)'"; "systemctl status '$($Target.Service)'"; return }
    "$Action-Service -Name '$($Target.Service)'"; "Get-Service -Name '$($Target.Service)'"
}

function Skip-Target($Target, [string]$Why) {
    Write-Host "NOT DONE: $($Target.Service) on $($Target.Server), because $Why."
    Write-OpsLog -Run $Run -Event skipped -Server $Target.Server -Action $Action.ToLower() -Target $Target.Service -Detail $Why
    'refused'
}

# Reads the service. Returns nothing, after saying why, if that did not work.
function Get-Current($Target) {
    try { $now = Invoke-OnServer $Target 'inspect' }
    catch {
        $message = $_.Exception.Message
        Write-Host "FAILED: $($Target.Server) could not be reached or read: $message"
        if ($Change) { Write-Host 'Nothing was changed. If this server cannot be reached remotely, use -Manual.' }
        Write-OpsLog -Run $Run -Event action -Server $Target.Server -Action status -Target $Target.Service -Result failed -Detail $message
        return
    }
    $why = if ($now.Skipped) { $now.Skipped } else { $now.Error }
    if ($why) { [void](Skip-Target $Target $why); return }
    $now
}

# Returns ok, refused, declined or failed. Everything else goes to the screen.
function Invoke-Change($Target) {
    $verb = $Action.ToLower()
    $log = @{ Run = $Run; Server = $Target.Server; Action = $verb; Target = $Target.Service }
    $label = "$($Target.Service) on $($Target.Server)"
    $limit = $Target.MaxRestartMinutes
    $others = @()
    if ($Manual) {
        $commands = @(Get-ManualCommand $Target)
        $before = 'not checked'
        $items = @('You run this on the server yourself:') + $commands
    } else {
        $now = Get-Current $Target
        if (-not $now) { return 'refused' }
        $before = $now.State
        if ($now.Name -match $NeverStop) { return (Skip-Target $Target "$($now.Name) keeps the server running or reachable") }
        if (($Action -eq 'Start' -and $now.Running) -or ($Action -eq 'Stop' -and $before -in 'Stopped', 'inactive/dead')) {
            Write-Host "NOTHING TO DO: $label is already $before."
            Write-OpsLog @log -Event action -Before $before -After $before -Result ok -Detail 'already in that state, nothing was changed'
            return 'ok'
        }
        if ($Action -ne 'Stop' -and $now.Startup -in 'Disabled', 'masked') { return (Skip-Target $Target "its startup type is $($now.Startup), so it could not be started again") }
        if ($Action -ne 'Start') { $others = @($now.Dependents) }
        $here = @($Listed | Where-Object { $_.Server -eq $Target.Server } | ForEach-Object { $_.Service; "$($_.Service).service" })
        $unlisted = @($others | Where-Object { $_ -notin $here -or $_ -match $NeverStop })
        if ($unlisted.Count) {
            return (Skip-Target $Target "these running services would stop too and are not listed for this server in services.csv: $($unlisted -join ', ')")
        }
        $items = @("$($Target.Service)   now: $before   since: $($now.Since)")
        foreach ($o in $others) { $items += "also affected: $o" }
    }
    $items += "Reason: $Why"
    if ($Action -eq 'Stop') { $items += 'This is a stop only. It will raise an alert unless a Dynatrace maintenance window is open.' }
    else { $items += "Time limit: $limit minutes" }

    if (-not (Confirm-OpsAction -Run $Run -Server $Target.Server -Action $Action -Target $Target.Service -Items $items)) {
        Write-Host 'CANCELLED. Nothing was changed.'
        return 'declined'
    }

    $plans = @()
    $begun = $false; $refusal = ''
    $ok = $false; $after = 'unknown'; $notes = @('interrupted before an answer arrived')
    try {
        # Throws if someone else is restarting one of these services now.
        if ($Action -eq 'Restart') {
            foreach ($s in @($Target.Service) + $others) {
                $plans += Start-OpsPlannedWork -Run $Run -Server $Target.Server -Service $s -Reason $Why -Minutes ([Math]::Min(240, $limit + 1))
            }
        }
        # If this line cannot be written, nothing is changed.
        Write-OpsLog @log -Event action-start -Before $before -Detail $(if ($others.Count) { "also affected: $($others -join ', ')" })
        $begun = $true
        if ($Manual) {
            $word = if ($Action -eq 'Stop') { 'STOPPED' } else { 'RUNNING' }
            Write-Host 'Run these on the server now. Wait a minute, then check it again:'
            foreach ($c in $commands) { Write-Host "  $c" }
            $ok = (Read-Host "Type $word only if you have seen on the server that it is") -ceq $word
            $after = if ($ok) { $word } else { 'not confirmed' }
            $notes = @('done by hand; the state was reported by the person, not checked by the agent')
        } else {
            Write-Host "Working on $label. This can take up to $limit minutes. Do not close this window."
            try {
                $done = Invoke-OnServer $Target 'act' ($others -join ',')
                $ok = [bool]$done.Ok
                if ($done.State) { $after = $done.State }
                $notes = @(@($done.Skipped, $done.Error) + @($done.Notes) | Where-Object { $_ })
            } catch { $notes = @("the connection failed before an answer arrived: $($_.Exception.Message)") }
        }
    } catch {
        if ($begun) { throw }
        $refusal = $_.Exception.Message.TrimEnd('.')
    } finally {
        # Also runs on Ctrl+C, so an interrupted restart never counts as healthy.
        if (-not $begun) { }
        elseif ($ok) { Write-Host "OK: $label is $after." }
        else {
            Write-Host ''
            Write-Host "$($Action.ToUpper()) NOT CONFIRMED: $label. STATE: $("$after".ToUpper())" -ForegroundColor Red
            foreach ($n in $notes) { Write-Host "  $n" }
            Write-Host '  CHECK THE SERVER NOW. If the service is not as it should be, open an incident; do not wait for Dynatrace.'
        }
        foreach ($p in $plans) {
            # A record left open counts as INVESTIGATE once its time limit passes.
            try { Complete-OpsPlannedWork -Id $p -Healthy $ok }
            catch { Write-Warning "The planned-restart record $p could not be closed: $($_.Exception.Message)" }
        }
        if ($begun) { Write-OpsLog @log -Event action -Before $before -After $after -Result $(if ($ok) { 'ok' } else { 'failed' }) -Detail ($notes -join '; ') }
    }
    if (-not $begun) { return (Skip-Target $Target "the $verb did not run: $refusal") }
    if ($ok) { 'ok' } else { 'failed' }
}

function Show-Status($Target) {
    $s = Get-Current $Target
    if (-not $s) { return 'failed' }
    Write-Host ('{0,-12} {1} on {2}   state: {3}   since: {4}   startup: {5}' -f $(if ($s.Running) { 'RUNNING' } else { 'NOT RUNNING' }), $s.Name, $Target.Server, $s.State, $s.Since, $s.Startup)
    if (@($s.Dependents).Count) { Write-Host "             running services that depend on it: $($s.Dependents -join ', ')" }
    Write-OpsLog -Run $Run -Event action -Server $Target.Server -Action status -Target $Target.Service -After $s.State -Result ok
    'ok'
}

# ---- Main --------------------------------------------------------------------
$Change = $Action -notin 'List', 'Status'
$Listed = @(Get-OpsServiceTarget)
$match = @($Listed | Where-Object { (-not $App -or $_.App -eq $App) -and (-not $Service -or $_.Service -in $Service, "$Service.service") })
$names = @($Server | ForEach-Object { $_ -split '[,;]' } | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Select-Object -Unique)

if ($Action -eq 'List') {
    if (-not $Listed.Count) { 'config\services.csv is empty. See docs\services.txt for how to fill it in.'; return }
    $match | Where-Object { -not $names.Count -or $_.Server -in $names } | Format-Table App, Service, Server, Platform, MaxRestartMinutes, Notes -AutoSize
    return
}
if (-not $Service -and -not $App) { throw 'Say which service with -Service, or which application with -App.' }
if ($UserName -and $UserName -notmatch '^[A-Za-z0-9_][A-Za-z0-9_.@\\-]*$') { throw 'That user name has characters this script does not accept.' }
$what = (@($App, $Service) | Where-Object { $_ }) -join ' / '

if ($names.Count) {
    $targets = @(foreach ($n in $names) {
            $hit = @($match | Where-Object { $_.Server -eq $n })
            if ($hit.Count) { $hit; continue }
            if ($Change) { throw "$what is not listed for $n in config\services.csv, so it cannot be changed there. Nothing was done." }
            if (-not $Platform -or -not $Service) { throw "$what is not listed for $n. To look at a service anyway, give -Service and -Platform Windows or Linux." }
            if ($Service -notmatch '^[A-Za-z0-9_][A-Za-z0-9_.@$ -]*$') { throw "'$Service' is not a valid service name." }
            [pscustomobject]@{ App = ''; Service = $Service; Platform = $Platform; Server = $n; MaxRestartMinutes = 10; Notes = '' }
        })
} else {
    if (-not $match.Count) { throw "$what is not in config\services.csv. Use -Action List to see what is." }
    $targets = $match
    $on = @($targets.Server | Select-Object -Unique)
    if ($Change -and $on.Count -gt 1 -and -not $AllServers) {
        throw "$what runs on $($on.Count) servers: $($on -join ', '). Name them with -Server, or add -AllServers. Nothing was done."
    }
}

$Why = ''
if ($Change) {
    foreach ($t in $targets) {
        if ($t.Service -match $NeverStop) { throw "$($t.Service) keeps the server running or reachable, so this agent will not change it." }
    }
    # People work on the terminal servers: the group TERMINAL can only be looked at.
    $terminal = @(Import-Csv -LiteralPath (Join-Path (Join-Path $Root 'config') 'server-groups.csv') | Where-Object { "$($_.Group)".Trim() -eq 'TERMINAL' } |
            ForEach-Object { $_.Servers -split ';' } | ForEach-Object { ($_.Trim() -split '\.')[0] } | Where-Object { $_ })
    foreach ($t in $targets) {
        if (($t.Server -split '\.')[0] -in $terminal) { throw "$($t.Server) is a terminal server, so this agent will not change services there. Nothing was done." }
    }
    if (-not $Reason -and -not $Ticket) { $Reason = Read-Host 'Reason (a ticket number or a few words)' }
    $Why = "$Ticket $Reason".Trim()
    if (-not $Why) { throw 'A reason is needed. Nothing was done.' }
}

# Standard prompts. Passwords stay in memory for this run only.
$WinLogin = @{}; $SudoSecret = $null; $accounts = @()
$platforms = @($targets.Platform)
if (-not ($Change -and $Manual)) {
    if ('Windows' -in $platforms -and $AskCredential) {
        $WinLogin.Credential = Get-Credential -Message 'Account copied from CyberArk'
        $accounts += $WinLogin.Credential.UserName
    }
    if ('Linux' -in $platforms) {
        if ($UserName) { $accounts += $UserName }
        if ($Change -and $AskSudoPassword) { $SudoSecret = Read-Host 'sudo password' -AsSecureString }
        # No byte-order mark, or it would end up in front of the script.
        $OutputEncoding = New-Object Text.UTF8Encoding $false
        [Console]::OutputEncoding = $OutputEncoding
    }
}

$Run = Start-OpsRun -Agent 'service-control' -Person $Person -Ticket $Ticket -Reason $Reason -TargetAccount ($accounts -join ', ') -Detail "$Action $what"
$problems = 0
for ($i = 0; $i -lt $targets.Count; $i++) {
    $t = $targets[$i]
    $skip = Get-OpsSkipReason $t.Server
    if ($skip) { $outcome = Skip-Target $t "$($t.Server) $skip. No connection was made" }
    elseif ($Change) { $outcome = Invoke-Change $t }
    else { $outcome = Show-Status $t }
    if ($outcome -eq 'ok') { continue }
    $problems++
    if ($Change -and $i -lt $targets.Count - 1) {
        $left = @($targets[($i + 1)..($targets.Count - 1)] | ForEach-Object { "$($_.Service) on $($_.Server)" }) -join ', '
        Write-Host "STOPPED HERE. Not touched: $left"
        break
    }
}
Complete-OpsRun -Run $Run -Result $(if ($problems) { 'failed' } else { 'ok' })
exit $(if ($problems) { 1 } else { 0 })
