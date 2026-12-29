<#
.SYNOPSIS
  Deletes old temporary files, logs and crash dumps, only after you approve them.

.DESCRIPTION
  It scans first, then shows the full path, size and date of every file, one
  group at a time. Type YES to delete that group; anything else keeps it.
  Each file is checked again just before it is deleted.
  Deleting is OFF until AllowDelete is set in config\settings.psd1. Until then
  this shows what it would delete and stops.

.EXAMPLE
  .\Invoke-DiskCleanup.ps1 -ComputerName APP01 -AskCredential -Ticket INC0012345
.EXAMPLE
  .\Invoke-DiskCleanup.ps1 -Platform Linux -ComputerName LNX01 -UserName USER -AskSudoPassword
.EXAMPLE
  .\Invoke-DiskCleanup.ps1 -Demo
  Try the whole process on made-up files in a temporary folder on this computer.
#>
[CmdletBinding()]
param(
    [string[]]$ComputerName,
    # Clean the Windows server you are logged in to
    [switch]$ThisServer,
    [switch]$Demo,
    [ValidateSet('Windows', 'Linux')][string]$Platform = 'Windows',
    # Only some kinds of file, such as 'IIS web logs'
    [string[]]$Category,
    [switch]$AskCredential,
    [string]$UserName,
    [switch]$AskSudoPassword,
    [string]$Person,
    [string]$Ticket,
    [string]$Reason,
    # How many files are shown and approved at a time, largest first
    [ValidateRange(1, 1000)][int]$GroupSize = 100
)
$ErrorActionPreference = 'Stop'
$Root = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
Import-Module (Join-Path (Join-Path $Root 'shared') 'OpsShared.psm1') -Force
. (Join-Path $PSScriptRoot 'DiskShared.ps1')

# Off unless the setting is exactly $true. A missing setting means off.
function Test-DeleteAllowed {
    $all = Import-PowerShellDataFile -Path (Join-Path (Join-Path $Root 'config') 'settings.psd1')
    if (-not $all.ContainsKey('DiskCleanup')) { return $false }
    $mine = $all['DiskCleanup']
    $mine -is [hashtable] -and $mine['AllowDelete'] -is [bool] -and $mine['AllowDelete']
}

function Invoke-Core([string]$Name, [string]$Mode, [string[]]$Items = @()) {
    $with = @($Mode, 1, 30, $false, $Items, $DemoRoot)
    Read-Pack $(if ($ThisServer -or $Demo) { & $DiskCore @with } else { Invoke-Command -ComputerName $Name @WinLogin -ScriptBlock $DiskCore -ArgumentList $with })
}

function Get-LinuxScript([string]$File) { (Get-Content -LiteralPath (Join-Path $PSScriptRoot $File) -Raw) -replace "`r", '' }

# Both return Skipped and Files (Category, SizeBytes, Modified, Stamp, Path).
function Get-Suggestion([string]$Name) {
    if ($Platform -eq 'Windows') {
        $r = Invoke-Core $Name 'list'
        if (-not $r.Skipped -and -not $r.Admin -and -not $Demo) { throw 'this login is not an administrator on the server' }
        return @{ Skipped = $r.Skipped; Files = @($r.Candidates) }
    }
    $a = Invoke-LinuxScript -Server $Name -UserName $UserName -SudoSecret $SudoSecret -Script (Get-LinuxScript 'disk_scan.sh') -Arguments '--list' -NeedRoot
    if ($a.Code -eq 3) { return @{ Skipped = ($a.Lines -join ' '); Files = @() } }
    $files = @($a.Lines | Where-Object { $_ -like "ITEM`t*" } | ForEach-Object {
            $p = $_ -split "`t"
            [pscustomobject]@{ Category = $p[1]; Method = $p[2]; SizeBytes = [long]$p[3]; Modified = $p[4]; Stamp = $p[5]; Path = $p[6] }
        })
    if ($a.Code -ne 0 -or @($a.Lines)[-1] -ne "ITEMS`t$($files.Count)") { throw "no complete answer came back (code $($a.Code)); see any message above" }
    @{ Skipped = $null; Files = $files }
}

# Returns Done (one entry per file: empty means deleted), FreeBefore, FreeAfter.
function Remove-Group([string]$Name, $Files) {
    if ($Platform -eq 'Windows') {
        $r = Invoke-Core $Name 'delete' @($Files | ForEach-Object { '{0}|{1}|{2}' -f $_.SizeBytes, $_.Stamp, $_.Path })
        if ($r.Skipped) { throw "refused, because $($r.Skipped)" }
        if (@($r.Done).Count -ne $Files.Count) { throw 'no complete answer came back' }
        return @{ Done = @($r.Done); FreeBefore = $r.FreeBefore; FreeAfter = $r.FreeAfter }
    }
    $text = (@($Files | ForEach-Object { "$($_.SizeBytes)`t$($_.Stamp)`t$($_.Path)" }) -join "`n") + "`n"
    $code = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($text))
    $area = if ($Files[0].Path -match '^(/var/(tmp|log|crash)|/tmp)/') { $Matches[1] } else { throw 'unexpected folder' }
    $scan = Get-LinuxScript 'disk_scan.sh'
    $end = 'main "$@"; exit $?'
    if (-not $scan.TrimEnd().EndsWith($end)) { throw 'disk_scan.sh is not the version this script needs' }
    $script = $scan.TrimEnd().Substring(0, $scan.TrimEnd().Length - $end.Length) + (Get-LinuxScript 'disk_cleanup.sh') +
        "`nAREA='$area'`nITEMS_B64='$code'`ncleanup; exit `$?`n"
    $a = Invoke-LinuxScript -Server $Name -UserName $UserName -SudoSecret $SudoSecret -Script $script -Arguments '' -NeedRoot
    if ($a.Code -eq 3) { throw ($a.Lines -join ' ') }
    $done = @('no answer for this file') * $Files.Count
    $r = @{ FreeBefore = 0; FreeAfter = 0; Done = $done }
    foreach ($line in $a.Lines) {
        $p = $line -split "`t"
        switch ($p[0]) {
            'BEFORE' { $r.FreeBefore = [long]$p[1] }
            'AFTER' { $r.FreeAfter = [long]$p[1] }
            'GONE' { $done[[int]$p[1] - 1] = '' }
            'KEPT' { $done[[int]$p[1] - 1] = $p[2] }
        }
    }
    if ($a.Code -ne 0 -or @($a.Lines)[-1] -ne "END`t$($Files.Count)") { $r.Broken = $true }
    $r
}

function Skip-Server([string]$Name, [string]$Why) {
    Write-Host "SKIPPED: $Name $Why."
    Write-OpsLog -Run $Run -Event skipped -Server $Name -Action delete -Detail $Why
}

# Shows one group, asks, and deletes it. Returns ok, declined or failed.
function Invoke-Group([string]$Name, [string]$Kind, $Files, [string]$Part) {
    $items = @($Files | ForEach-Object { '{0,10}  {1}  {2}' -f (Format-Size $_.SizeBytes), $_.Modified, $_.Path })
    $total = Format-Size ($Files | Measure-Object SizeBytes -Sum).Sum
    Write-Host ''
    Write-Host "$Kind$($Part): these $($Files.Count) files, $total, will be deleted for good. They cannot be brought back."
    if (-not (Confirm-OpsAction -Run $Run -Server $Name -Action delete -Target $Kind -Items $items)) {
        Write-Host 'KEPT. Nothing in this group was deleted.'
        return 'declined'
    }
    $log = @{ Run = $Run; Server = $Name; Action = 'delete'; Target = $Kind }
    # If this line cannot be written, nothing is deleted.
    Write-OpsLog @log -Event action-start -Items $items
    $result = 'failed'; $before = ''; $after = ''; $gone = @()
    $detail = 'interrupted before an answer arrived; some of the approved files may be gone'
    try {
        $r = Remove-Group $Name $Files
        $kept = @()
        for ($i = 0; $i -lt $Files.Count; $i++) {
            if ($r.Done[$i]) { $kept += "$($Files[$i].Path) ($($r.Done[$i]))" } else { $gone += $items[$i] }
        }
        $before = "free $(Format-Size $r.FreeBefore)"; $after = "free $(Format-Size $r.FreeAfter)"
        Write-Host "DELETED: $($gone.Count) of $($Files.Count) files. Free space: $(Format-Size $r.FreeBefore) before, $(Format-Size $r.FreeAfter) after."
        foreach ($k in $kept) { Write-Host "  kept: $k" }
        $detail = if ($kept.Count) { "kept $($kept.Count): $($kept -join '; ')" } else { '' }
        if ($r.Broken) { $detail = "the connection ended early. $detail"; Write-Host 'FAILED: the connection ended early. Scan the server again to see what is left.' }
        else { $result = 'ok' }
    } catch {
        $detail = "$($_.Exception.Message). Some of the approved files may be gone"
        Write-Host "FAILED: $detail. Scan the server again to see what is left."
    } finally {
        # Also runs on Ctrl+C, so the history always shows how it ended.
        Write-OpsLog @log -Event action -Before $before -After $after -Result $result -Items $gone -Detail $detail
    }
    $result
}

# Returns ok, skipped or failed.
function Invoke-Server([string]$Name) {
    $why = if ($Demo) { $null } else { Get-OpsSkipReason $Name }
    if ($why) { Skip-Server $Name "$why. No connection was made"; return 'skipped' }
    Write-Host "Looking for files on $Name..."
    try { $found = Get-Suggestion $Name }
    catch {
        Write-Host "FAILED: $Name could not be scanned: $($_.Exception.Message)"
        Write-OpsLog -Run $Run -Event action -Server $Name -Action scan -Result failed -Detail $_.Exception.Message
        return 'failed'
    }
    if ($found.Skipped) { Skip-Server $Name "was not touched: $($found.Skipped)"; return 'skipped' }
    $files = @($found.Files | Where-Object { $_.Method -eq 'delete' -and (-not $Category -or $_.Category -in $Category) })
    Write-OpsLog -Run $Run -Event action -Server $Name -Action scan -Result ok -Detail "$($files.Count) files match the cleanup rules"
    foreach ($g in @($found.Files | Where-Object { $_.Method -ne 'delete' } | Group-Object Method)) {
        Write-Host "BY HAND: about $(Format-Size ($g.Group | Measure-Object SizeBytes -Sum).Sum) can be freed on the server with: sudo $($g.Name)"
    }
    if (-not $files.Count) { Write-Host 'Nothing to delete.'; return 'ok' }

    if (-not $Allowed) {
        foreach ($f in ($files | Sort-Object Category, @{ e = 'SizeBytes'; Descending = $true })) { Write-Host ('  {0,10}  {1}  {2,-24}  {3}' -f (Format-Size $f.SizeBytes), $f.Modified, $f.Category, $f.Path) }
        Write-Host "PREVIEW ONLY: $($files.Count) files, $(Format-Size ($files | Measure-Object SizeBytes -Sum).Sum). Nothing was deleted, because AllowDelete is off in config\settings.psd1."
        return 'ok'
    }
    # The kind that frees most comes first. On Linux /tmp and /var/tmp are separate groups, so each has its own free space.
    $kinds = @($files | Group-Object { $_.Category + '|' + $(if ($_.Path -match '^(/var/tmp|/tmp)/') { $Matches[1] }) } |
            Sort-Object { ($_.Group | Measure-Object SizeBytes -Sum).Sum } -Descending)
    foreach ($k in $kinds) {
        $kind = $k.Group[0].Category
        $sorted = @($k.Group | Sort-Object SizeBytes -Descending)
        $parts = [int][Math]::Ceiling($sorted.Count / $GroupSize)
        for ($i = 0; $i -lt $parts; $i++) {
            $some = @($sorted | Select-Object -Skip ($i * $GroupSize) -First $GroupSize)
            $did = Invoke-Group $Name $kind $some $(if ($parts -gt 1) { ", part $($i + 1) of $parts" })
            if ($did -eq 'failed') { return 'failed' }
            if ($did -eq 'declined') { break }   # on to the next kind of file
        }
    }
    'ok'
}

# ---- Main --------------------------------------------------------------------
$names = @(Get-NameList $ComputerName '')
$DemoRoot = ''
if (@([bool]$names.Count, [bool]$ThisServer, [bool]$Demo | Where-Object { $_ }).Count -ne 1) { throw 'Use one of -ComputerName, -ThisServer or -Demo.' }
if (($ThisServer -or $Demo) -and $Platform -eq 'Linux') { throw '-ThisServer and -Demo are for Windows. For Linux, use -ComputerName.' }
if ($ThisServer -or $Demo) { $names = @([Environment]::MachineName) }
if ($UserName -and $UserName -notmatch '^[A-Za-z0-9_][A-Za-z0-9_.@\\-]*$') { throw 'That user name has characters this script does not accept.' }

$WinLogin = @{}; $SudoSecret = $null; $account = $UserName
if ($Platform -eq 'Windows' -and $AskCredential -and -not $Demo) {
    $WinLogin.Credential = Get-Credential -Message 'Account copied from CyberArk'
    $account = $WinLogin.Credential.UserName
}
if ($Platform -eq 'Linux' -and $AskSudoPassword) { $SudoSecret = Read-Host 'sudo password' -AsSecureString }

$Allowed = $Demo -or (Test-DeleteAllowed)
if ($Allowed -and -not $Demo -and -not $Reason -and -not $Ticket) { $Reason = Read-Host 'Reason (a ticket number or a few words)' }
$note = if ($Demo) { 'DEMO on made-up files' } elseif ($Allowed) { 'cleanup' } else { 'preview, deleting is off' }
$Run = Start-OpsRun -Agent 'disk-cleanup' -Person $Person -Ticket $Ticket -Reason $Reason -TargetAccount $account -Detail $note
$bad = 0
try {
    if ($Demo) {
        . (Join-Path $PSScriptRoot 'DemoFiles.ps1')
        $DemoRoot = New-DemoFolder
        Write-Host "DEMO: made-up files in $DemoRoot. Nothing else on this computer can be touched."
        Show-DemoFolder $DemoRoot
    }
    foreach ($n in $names) {
        if ((Invoke-Server $n) -ne 'failed') { continue }
        $bad++
        if ($Allowed -and $n -ne $names[-1]) { Write-Host 'STOPPED HERE. The remaining servers were not touched.'; break }
    }
    if ($Demo) {
        Write-Host ''; Write-Host 'LEFT AFTER THE DEMO:'
        Show-DemoFolder $DemoRoot
    }
} finally {
    if ($DemoRoot) { Remove-DemoFolder $DemoRoot }
}
Complete-OpsRun -Run $Run -Result $(if ($bad) { 'failed' } else { 'ok' })
Write-Host "Recorded as run $($Run.RunId)."
exit $(if ($bad) { 1 } else { 0 })
