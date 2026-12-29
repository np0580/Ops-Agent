# OpsShared.psm1 - the parts every agent uses. Nothing here connects to a server.
Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'

$Root = (Get-Item -LiteralPath (Split-Path -Path $PSScriptRoot -Parent)).FullName   # a plain path, also on a NAS
$Settings = Import-PowerShellDataFile -Path (Join-Path (Join-Path $Root 'config') 'settings.psd1')
$TimeFormat = 'yyyyMMdd-HHmmss'   # always UTC

function Get-DataFolder([string]$Child) {
    $base = if ($Settings.DataFolder) { $Settings.DataFolder } else { Join-Path $Root 'data' }
    # A folder set by hand is never created here, so a typing error or a NAS
    # that is down cannot start a second, separate history.
    if ($Settings.DataFolder -and -not (Test-Path -LiteralPath $base)) {
        throw "The history folder $base (DataFolder in settings.psd1) cannot be reached. Nothing was changed."
    }
    $path = if ($Child) { Join-Path $base $Child } else { $base }
    if (-not (Test-Path -LiteralPath $path)) { [void](New-Item -ItemType Directory -Path $path -Force) }
    $path
}

function Invoke-WithRetry([scriptblock]$Do) {
    # A virus scanner or a short network drop can block a file for a moment.
    for ($try = 1; ; $try++) {
        try { return (& $Do) } catch {
            if ($try -ge 5) { throw }
            Start-Sleep -Milliseconds (300 * $try)
        }
    }
}

function Read-SharedText([string]$Path) {
    # Lets an agent on another computer keep writing to the file meanwhile.
    $stream = New-Object IO.FileStream($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]'ReadWrite, Delete')
    $reader = New-Object IO.StreamReader($stream, [Text.Encoding]::UTF8)
    try { $reader.ReadToEnd() } finally { $reader.Dispose() }
}

function Test-SameServer([string]$A, [string]$B) {
    # APP01 matches APP01.corp.local, but two different full names never match.
    if ($A -eq $B) { return $true }
    if ($A.Contains('.') -and $B.Contains('.')) { return $false }
    ($A -split '\.')[0] -eq ($B -split '\.')[0]
}

function Get-OpsSkipReason {
    <# Returns why a server must be skipped, or nothing if it is allowed.
       Call it before every connection. #>
    param([Parameter(Mandatory)][string]$Server)
    if ($Server -match 'DB') { return 'has "DB" in its name' }
    if ($Server -match '^[0-9.]+$' -or $Server -match ':') { return 'is an IP address; use the server name so the "DB" rule can be checked' }
    if ($Server -notmatch '^[A-Za-z0-9][A-Za-z0-9.-]*$') { return 'is not a valid server name' }
    try { $real = [Net.Dns]::GetHostEntry($Server).HostName } catch { return 'was not found in DNS' }
    if ($real -match 'DB') { return "is another name for $real, which has ""DB"" in its name" }
    foreach ($n in $Settings.NeverTouch) {
        if ((Test-SameServer $Server $n) -or (Test-SameServer $real $n)) { return 'is on the never-touch list in settings.psd1' }
    }
}

# ---- Which version is this? ----------------------------------------------------

function Get-ListId([string[]]$Lines) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $bytes = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Lines -join "`n")) } finally { $sha.Dispose() }
    (-join ($bytes | ForEach-Object { $_.ToString('x2') })).Substring(0, 12)
}

function Get-OpsFileList {
    <# Path and fingerprint of every file in the package or, with -Config, of the
       settings. Settings are kept apart because your team changes them. #>
    param([switch]$Config)
    $base = $Root.TrimEnd('\', '/')
    $list = foreach ($f in @(Get-ChildItem -LiteralPath $base -Recurse -File)) {
        $path = $f.FullName.Substring($base.Length + 1).Replace('/', '\').ToLowerInvariant()
        if ($path -match '^data\\|^release\.json$|\.zip$|(^|\\)(thumbs\.db|desktop\.ini)$') { continue }
        if ($path -match '^config\\.+\\') { continue }   # forms to fill in, not used by any agent
        if (($path -match '^config\\') -ne [bool]$Config) { continue }
        [pscustomobject]@{ Path = $path; Hash = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash }
    }
    $sorted = New-Object 'System.Collections.Generic.SortedDictionary[string,string]' ([StringComparer]::Ordinal)
    foreach ($l in @($list)) { if ($l) { $sorted[$l.Path] = $l.Hash } }
    foreach ($k in $sorted.Keys) { [pscustomobject]@{ Path = $k; Hash = $sorted[$k] } }
}

function Get-OpsPackageState {
    <# Compares the package with release.json, which tools\New-Release.ps1 makes.
       FileCheck is ok, "changed: ..." or "not released". #>
    $state = [pscustomobject]@{
        Version = ''; Released = ''; By = ''; FileCheck = 'not released'
        ConfigId = Get-ListId @(Get-OpsFileList -Config | ForEach-Object { "$($_.Path) $($_.Hash)" })
    }
    $file = Join-Path $Root 'release.json'
    if (-not (Test-Path -LiteralPath $file)) { return $state }
    try {
        $release = Read-SharedText $file | ConvertFrom-Json
        $wanted = @{}; foreach ($w in @($release.Files)) { $wanted[$w.Path] = $w.Hash }
        $state.Version = '{0} {1}' -f $release.Version, (Get-ListId @($release.Files | ForEach-Object { "$($_.Path) $($_.Hash)" }))
        $state.Released = "$($release.Released)"; $state.By = "$($release.By)"
    } catch { $state.FileCheck = 'changed: release.json cannot be read'; return $state }
    $diff = @(foreach ($h in @(Get-OpsFileList)) {
        if (-not $wanted.ContainsKey($h.Path)) { "$($h.Path) (added)" } elseif ($wanted[$h.Path] -ne $h.Hash) { $h.Path }
        $wanted.Remove($h.Path)
    }) + @($wanted.Keys | Sort-Object | ForEach-Object { "$_ (missing)" })
    $more = if ($diff.Count -gt 10) { ", and $($diff.Count - 10) more" }
    $state.FileCheck = if ($diff.Count) { 'changed: ' + (@($diff | Select-Object -First 10) -join ', ') + $more } else { 'ok' }
    $state
}

function Save-ConfigCopy([string]$Id) {
    # Keeps each set of settings that was ever used, so a run can be explained later.
    $folder = Join-Path (Get-DataFolder 'config-used') $Id
    if (Test-Path -LiteralPath $folder) { return }
    [void](New-Item -ItemType Directory -Path $folder -Force)
    foreach ($f in @(Get-ChildItem -LiteralPath (Join-Path $Root 'config') -File)) { Copy-Item -LiteralPath $f.FullName -Destination $folder -Force }
}

# ---- Runs and the activity log --------------------------------------------------
# The format is described in docs\activity-log.txt. Other tools read it, so only
# add fields; never rename or remove one.

function Start-OpsRun {
    <# Begin a run. Every agent calls this first and passes the result on as -Run.
       Several people may share one login, so it asks who is really running it. #>
    param(
        [Parameter(Mandatory)][string]$Agent,
        [string]$Person,
        [string]$Ticket = '',
        [string]$Reason = '',
        [string]$TargetAccount = '',
        [string]$Detail = ''
    )
    if (-not $Person) { $Person = Read-Host 'Your own name (recorded in the activity log)' }
    $Person = "$Person".Trim()
    if (-not $Person) { throw 'A name is needed before an agent can run.' }
    if (@($Settings.People).Count) {
        $known = @($Settings.People | Where-Object { $_ -eq $Person })
        if (-not $known.Count) { throw "'$Person' is not in the People list in settings.psd1." }
        $Person = $known[0]
    }
    $package = Get-OpsPackageState
    if ($package.FileCheck -like 'changed:*') { Write-Warning "This package differs from the approved release. $($package.FileCheck). This is recorded." }
    $now = [DateTime]::UtcNow
    $id = '{0}-{1}' -f $now.ToString($TimeFormat), [Guid]::NewGuid().ToString('N').Substring(0, 6)
    $run = [pscustomobject]@{
        RunId = $id; Agent = $Agent; Person = $Person; Ticket = $Ticket; Reason = $Reason; TargetAccount = $TargetAccount
        Account = '{0}\{1}' -f [Environment]::UserDomainName, [Environment]::UserName
        TerminalServer = [Environment]::MachineName; ClientName = "$env:CLIENTNAME"
        File = Join-Path (Get-DataFolder (Join-Path 'activity' $now.ToString('yyyy-MM'))) "$id.jsonl"
        Version = $package.Version; FileCheck = $package.FileCheck; ConfigId = $package.ConfigId
        Seq = 0; Closed = $false
    }
    Write-OpsLog -Run $run -Event 'run-start' -Detail $Detail
    try { Save-ConfigCopy $run.ConfigId } catch { Write-Warning "The settings used could not be copied to the history: $($_.Exception.Message)" }
    $run
}

function Write-OpsLog {
    <# Add one line to the run's file. Throws if it cannot be written, so that
       nothing is changed on a server without a record. #>
    param(
        [Parameter(Mandatory)]$Run,
        [Parameter(Mandatory)][ValidateSet('run-start', 'skipped', 'approved', 'declined', 'action-start', 'action', 'run-end')][string]$Event,
        [string]$Server = '',
        [string]$Action = '',
        [string]$Target = '',
        [string]$Before = '',
        [string]$After = '',
        [ValidateSet('', 'ok', 'failed')][string]$Result = '',
        [string[]]$Items = @(),
        [string]$Detail = ''
    )
    if ($Run.Closed) { throw "Run $($Run.RunId) has already ended." }
    $line = [ordered]@{
        V = 1; RunId = $Run.RunId; Seq = $Run.Seq + 1
        TimeUtc = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
        Event = $Event; Agent = $Run.Agent; Person = $Run.Person; Account = $Run.Account
        TerminalServer = $Run.TerminalServer; ClientName = $Run.ClientName
        TargetAccount = $Run.TargetAccount; Ticket = $Run.Ticket; Reason = $Run.Reason
        Server = $Server; Action = $Action; Target = $Target
        Before = $Before; After = $After; Result = $Result; Items = @($Items); Detail = $Detail
        Version = $Run.Version; FileCheck = $Run.FileCheck; ConfigId = $Run.ConfigId
    } | ConvertTo-Json -Compress
    # Plain values, because the retry runs in its own scope.
    $file = $Run.File; $text = $line + "`n"; $utf8 = New-Object Text.UTF8Encoding $false
    Invoke-WithRetry { [IO.File]::AppendAllText($file, $text, $utf8) }
    $Run.Seq++
}

function Complete-OpsRun {
    <# End the run. A run with no run-end line was interrupted. #>
    param(
        [Parameter(Mandatory)]$Run,
        [Parameter(Mandatory)][ValidateSet('ok', 'failed')][string]$Result,
        [string]$Detail = ''
    )
    Write-OpsLog -Run $Run -Event 'run-end' -Result $Result -Detail $Detail
    $Run.Closed = $true
}

function Confirm-OpsAction {
    <# Shows exactly what will happen, records the answer with the full list, and
       returns $true only if YES is typed. #>
    param(
        [Parameter(Mandatory)]$Run,
        [Parameter(Mandatory)][string]$Server,
        [Parameter(Mandatory)][string]$Action,
        [Parameter(Mandatory)][string[]]$Items,
        [string]$Target = ''
    )
    Write-Host ''
    Write-Host "$Action on $Server"
    foreach ($i in $Items) { Write-Host "  $i" }
    $yes = (Read-Host 'Type YES to go ahead, anything else to cancel') -ceq 'YES'
    $answer = if ($yes) { 'approved' } else { 'declined' }
    Write-OpsLog -Run $Run -Event $answer -Server $Server -Action $Action -Target $Target -Items $Items
    $yes
}

function Get-OpsActivity {
    <# Trace back what was done, oldest first. All filters are optional.
       Example: Get-OpsActivity -Server APP01 -Days 7 | Format-Table #>
    param([string]$Server, [string]$Person, [string]$Agent, [string]$RunId, [ValidateRange(1, 3650)][int]$Days = 30)
    $since = [DateTime]::UtcNow.AddDays(-$Days).ToString('yyyy-MM-ddTHH:mm:ssZ')
    $rows = foreach ($f in @(Get-ChildItem -LiteralPath (Get-DataFolder 'activity') -Filter '*.jsonl' -Recurse)) {
        $n = 0
        foreach ($text in ((Read-SharedText $f.FullName) -split "`n")) {
            $n++
            if (-not $text.Trim()) { continue }
            try { $e = $text | ConvertFrom-Json } catch { Write-Warning "$($f.Name) line $n could not be read."; continue }
            # PowerShell 7 turns the time into a date; 5.1 leaves it as text.
            if ($e.TimeUtc -is [DateTime]) { $e.TimeUtc = $e.TimeUtc.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }
            if ($e.TimeUtc -lt $since) { continue }
            if ($Server -and -not ($e.Server -and (Test-SameServer $e.Server $Server))) { continue }
            if ($Person -and $e.Person -ne $Person) { continue }
            if ($Agent -and $e.Agent -ne $Agent) { continue }
            if ($RunId -and $e.RunId -ne $RunId) { continue }
            $e
        }
    }
    @($rows) | Where-Object { $_ } | Sort-Object TimeUtc, RunId, Seq
}

# ---- AI model (optional) -------------------------------------------------------

function Get-OpsAiSetting {
    <# Returns Address, Model and SignIn if an AI model is set up, or nothing.
       Nothing means: carry on by the normal rules. A mistake in the setting only
       gives a warning, because no agent may depend on the AI.
       The AI may explain or summarise. It must never approve, choose or run an
       action, and its text must never be used as a command. See docs\ai-model.txt. #>
    [CmdletBinding()] param()
    if (-not $Settings.ContainsKey('Ai')) { return }
    $ai = $Settings['Ai']
    if ($ai -isnot [hashtable] -or $ai['Enabled'] -isnot [bool]) { Write-Warning 'AI is off: Ai in settings.psd1 needs Enabled = $true or $false.'; return }
    if (-not $ai['Enabled']) { return }
    $uri = $null
    $problem = if (@($ai.Keys | Where-Object { @('Enabled', 'Address', 'Model', 'SignIn') -notcontains $_ }).Count) { 'only Enabled, Address, Model and SignIn are allowed, and never a key or password' }
        elseif (-not [Uri]::TryCreate("$($ai['Address'])", [UriKind]::Absolute, [ref]$uri) -or $uri.Scheme -ne 'https') { 'Address must start with https://' }
        elseif ($uri.UserInfo -or $uri.Query -or $uri.Fragment) { 'Address must not contain a login, a key or anything after a ?' }
        elseif (-not "$($ai['Model'])".Trim()) { 'Model is empty' }
        elseif (@('None', 'Windows', 'AskKey') -notcontains $ai['SignIn']) { 'SignIn must be None, Windows or AskKey' }
    if ($problem) { Write-Warning "AI is off: $problem (Ai in settings.psd1)."; return }
    [pscustomobject]@{ Address = $uri.AbsoluteUri.TrimEnd('/'); Model = "$($ai['Model'])".Trim(); SignIn = $ai['SignIn'] }
}

# ---- Services -----------------------------------------------------------------

function Get-OpsServiceTarget {
    <# Reads services.csv and server-groups.csv and returns one row per service
       per server. Any mistake in the files stops it, so a typing error can never
       widen what may be restarted. #>
    param([string]$App, [string]$Service, [string]$Server)
    $config = Join-Path $Root 'config'
    $groups = @{}
    foreach ($g in @(Import-Csv -LiteralPath (Join-Path $config 'server-groups.csv'))) {
        $name = "$($g.Group)".Trim()
        if (-not $name) { throw 'server-groups.csv has a row without a group name.' }
        if (-not "$($g.Servers)".Trim()) { throw "server-groups.csv: the group $name has no servers. Fill it in or delete the row." }
        if ($groups.ContainsKey($name)) { throw "server-groups.csv lists the group $name twice." }
        $groups[$name] = @($g.Servers -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    }
    $seen = @{}
    $rows = foreach ($s in @(Import-Csv -LiteralPath (Join-Path $config 'services.csv'))) {
        $svc = "$($s.Service)".Trim()
        if ($svc -notmatch '^[A-Za-z0-9_][A-Za-z0-9_.@$ -]*$') { throw "services.csv: '$svc' is not a valid service name." }
        if (@('Windows', 'Linux') -notcontains $s.Platform) { throw "services.csv: $svc needs Windows or Linux as its platform." }
        $minutes = 0
        if (-not [int]::TryParse($s.MaxRestartMinutes, [ref]$minutes) -or $minutes -lt 1 -or $minutes -gt 240) { throw "services.csv: $svc needs MaxRestartMinutes from 1 to 240." }
        $names = @(foreach ($n in @($s.Servers -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
            if ($n.StartsWith('@')) {
                if (-not $groups.ContainsKey($n.Substring(1))) { throw "services.csv: $svc uses the group $n, which is not in server-groups.csv." }
                $groups[$n.Substring(1)]
            } else { $n }
        })
        if (-not $names.Count) { throw "services.csv: $svc has no servers." }
        foreach ($n in $names) {
            if ($n -match 'DB') { throw "services.csv: $svc lists $n, which has ""DB"" in its name." }
            if ($n -notmatch '^[A-Za-z0-9][A-Za-z0-9.-]*$') { throw "services.csv: '$n' is not a valid server name." }
            $key = "$svc|$n"
            if ($seen.ContainsKey($key)) { throw "services.csv: $svc is listed twice for $n." }
            $seen[$key] = 1
            [pscustomobject]@{ App = "$($s.App)".Trim(); Service = $svc; Platform = $s.Platform; Server = $n; MaxRestartMinutes = $minutes; Notes = $s.Notes }
        }
    }
    @($rows) | Where-Object { $_ -and (-not $App -or $_.App -eq $App) -and (-not $Service -or $_.Service -eq $Service) -and
        (-not $Server -or (Test-SameServer $_.Server $Server)) }
}

# ---- Planned restarts ---------------------------------------------------------

function Start-OpsPlannedWork {
    <# Record a restart BEFORE it starts. Returns an id for Complete-OpsPlannedWork.
       Throws if someone else is restarting the same service right now. #>
    param(
        [Parameter(Mandatory)]$Run,
        [Parameter(Mandatory)][string]$Server,
        [Parameter(Mandatory)][string]$Service,
        [Parameter(Mandatory)][string]$Reason,
        [ValidateRange(1, 240)][int]$Minutes = 10
    )
    $now = [DateTime]::UtcNow
    $id = '{0}-{1}' -f $now.ToString($TimeFormat), [Guid]::NewGuid().ToString('N').Substring(0, 6)
    $file = Join-Path (Get-DataFolder 'planned') "$id.json"
    $json = [pscustomobject]@{
        Id = $id; Server = $Server; Service = $Service; Reason = $Reason; Person = $Run.Person; RunId = $Run.RunId
        Start = $now.ToString($TimeFormat); Deadline = $now.AddMinutes($Minutes).ToString($TimeFormat)
        End = ''; Healthy = $false
    } | ConvertTo-Json
    Invoke-WithRetry { Set-Content -LiteralPath $file -Value $json -Encoding UTF8 }
    # Written first and checked second, so two people starting together both see
    # each other. Both may then be refused, which is safe; they agree and retry.
    $limit = $now.ToString($TimeFormat)
    foreach ($f in @(Get-ChildItem -LiteralPath (Get-DataFolder 'planned') -Filter '*.json')) {
        if ($f.FullName -eq $file -or $f.LastWriteTimeUtc -lt $now.AddDays(-1)) { continue }
        try { $w = Read-SharedText $f.FullName | ConvertFrom-Json } catch { continue }
        if (-not $w -or $w.End -or $w.Deadline -lt $limit -or $w.Service -ne $Service -or -not (Test-SameServer $w.Server $Server)) { continue }
        Remove-Item -LiteralPath $file   # only the record made a moment ago
        throw "$($w.Person) is already restarting $Service on $Server. Talk to them, or wait until that restart is finished."
    }
    $id
}

function Complete-OpsPlannedWork {
    <# Close the record. Healthy must come from a real check that the service is
       running again, never from the restart command having finished. #>
    param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][bool]$Healthy)
    if ($Id -notmatch '^[0-9a-f-]+$') { throw 'That is not a planned-work id.' }
    $file = Join-Path (Get-DataFolder 'planned') "$Id.json"
    $w = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json
    if ($w.End) { throw "Planned work $Id is already closed." }
    $w.End = [DateTime]::UtcNow.ToString($TimeFormat)
    $w.Healthy = $Healthy
    $json = $w | ConvertTo-Json
    Invoke-WithRetry { Set-Content -LiteralPath $file -Value $json -Encoding UTF8 }
}

function Test-OpsPlannedAlert {
    <# Was this alert caused by a planned restart?
       Verdict is EXPECTED, WAIT (restart still running) or INVESTIGATE.
       Anything uncertain is INVESTIGATE.
       AlertTime is when the problem started, not when the ticket was opened. #>
    param(
        [Parameter(Mandatory)][string]$Server,
        [Parameter(Mandatory)][string]$Service,
        [Parameter(Mandatory)][DateTime]$AlertTime
    )
    $at = $AlertTime.ToUniversalTime()
    $now = [DateTime]::UtcNow
    $parse = { param($s) [DateTime]::ParseExact($s, $TimeFormat, [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]'AssumeUniversal, AdjustToUniversal') }
    $verdict = 'INVESTIGATE'; $why = 'no planned restart of this service covers that time'
    foreach ($f in @(Get-ChildItem -LiteralPath (Get-DataFolder 'planned') -Filter '*.json' | Sort-Object Name)) {
        try {
            $w = Get-Content -LiteralPath $f.FullName -Raw | ConvertFrom-Json
            if (-not (Test-SameServer $w.Server $Server) -or $w.Service -ne $Service) { continue }
            $start = & $parse $w.Start
            $deadline = & $parse $w.Deadline
            $end = if ($w.End) { & $parse $w.End } else { $null }
        } catch { Write-Warning "Could not read $($f.Name), so it was ignored."; continue }
        if ($at -lt $start) { continue }
        $who = "planned by $($w.Person): $($w.Reason)"
        if ($end) {
            if ($at -gt $end.AddMinutes($Settings.GraceMinutes)) { continue }
            if ($w.Healthy) { $verdict = 'EXPECTED'; $why = "$who. The service was confirmed running again." }
            else { $verdict = 'INVESTIGATE'; $why = "$who. The service did NOT come back." }
        } elseif ($now -le $deadline) { $verdict = 'WAIT'; $why = "$who. Still in progress." }
        else { $verdict = 'INVESTIGATE'; $why = "$who. It passed its time limit and was never confirmed finished." }
    }
    [pscustomobject]@{ Verdict = $verdict; Reason = $why }
}

Export-ModuleMember -Function *-Ops*
