<#
.SYNOPSIS
  Read-only disk space report for Windows Server 2019/2022 and Red Hat 8/9.

.DESCRIPTION
  Never deletes, moves or changes a file on the server it scans.
  Servers with "DB" in the name are refused before any connection is made.

.EXAMPLE
  .\Invoke-DiskScan.ps1 -ComputerName APP01,APP02 -AskCredential -CheckOnly
  Can the servers be reached, and how full is each disk?
.EXAMPLE
  .\Invoke-DiskScan.ps1 -ComputerName APP01 -AskCredential
.EXAMPLE
  .\Invoke-DiskScan.ps1 -Platform Linux -ComputerName LNX01 -UserName USER -AskSudoPassword
#>
[CmdletBinding()]
param(
    [string[]]$ComputerName,
    # A text file with one server name per line
    [string]$ListFile,
    # Scan the Windows server you are logged in to
    [switch]$ThisServer,
    [ValidateSet('Windows', 'Linux')][string]$Platform = 'Windows',
    [switch]$CheckOnly,
    [switch]$AskCredential,
    [string]$UserName,
    [switch]$AskSudoPassword,
    # Your own name for the activity log; you are asked if you leave it out
    [string]$Person,
    [string]$Ticket,
    # Where reports are saved. Default: ops-agents-reports in your Documents
    [string]$OutDir,
    [ValidateRange(1, 100)][int]$Top = 15,
    [ValidateRange(1, 600)][int]$MaxMinutes = 30,
    [ValidateRange(1, 100)][int]$WarnAt = 85,
    [switch]$AnalyzeUpdates
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path (Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'shared') 'OpsShared.psm1') -Force
. (Join-Path $PSScriptRoot 'DiskShared.ps1')

# Rounded up, so a disk is never shown as emptier than it is.
function Get-UsedPercent($v) { [int][Math]::Ceiling(100 * ($v.Size - $v.Free) / $v.Size) }

function Format-Report($r) {
    'DISK SPACE REPORT (read-only, nothing was changed)'
    "Server: $($r.Server)   System: $($r.System)   Date: $($r.Date)"
    if (-not $r.Admin) { 'WARNING: not running as administrator, so this report is incomplete.' }
    ''; 'DISK USAGE'
    foreach ($v in $r.Volumes) {
        $pct = Get-UsedPercent $v
        $flag = if ($pct -ge $WarnAt) { "  <-- WARNING: $WarnAt% or more" }
        '{0,-20} size {1,10}   free {2,10}   used {3,3}%{4}' -f $v.Name, (Format-Size $v.Size), (Format-Size $v.Free), $pct, $flag
    }
    foreach ($n in ($r.NotScanned | Select-Object -Unique)) { "Not scanned: $n" }
    ''; 'WHAT IS USING THE SPACE'
    foreach ($v in $r.Volumes) {
        $v.Name
        '  Largest folders (up to 3 levels deep; a folder includes the ones inside it)'
        foreach ($f in $r.Folders[$v.Name]) { '    {0,10}  {1}' -f (Format-Size $f.Size), $f.Path }
        '  Largest files'
        foreach ($f in $r.Files[$v.Name]) { '    {0,10}  {1}  {2}' -f (Format-Size $f.Size), $f.Modified, $f.Path }
        if ($r.Incomplete -contains $v.Name) { '  INCOMPLETE: stopped at the time limit. Use -MaxMinutes to allow more.' }
    }
    '  Note: C:\Windows\WinSxS looks larger than it is, because many of its files are shared with Windows itself.'
    if ($r.Unreadable) { "  $($r.Unreadable) folders could not be read, so sizes may be low." }
    ''; 'SUGGESTED DELETIONS (nothing is deleted without approval)'
    $all = @($r.Candidates)
    if (-not $all.Count) { '  Nothing on this server matches the cleanup rules.' }
    foreach ($g in ($all | Group-Object Category)) {
        '  {0,-25} {1,10} in {2} files' -f $g.Name, (Format-Size ($g.Group | Measure-Object SizeBytes -Sum).Sum), $g.Count
        foreach ($f in ($g.Group | Sort-Object SizeBytes -Descending | Select-Object -First 5)) {
            '      {0,10}  {1}  {2}' -f (Format-Size $f.SizeBytes), $f.Modified, $f.Path
        }
        if ($g.Count -gt 5) { "      ... and $($g.Count - 5) more, all named in the CSV list" }
    }
    if ($all.Count) {
        '  TOTAL that could be freed: about {0} in {1} files' -f (Format-Size ($all | Measure-Object SizeBytes -Sum).Sum), $all.Count
        '  To delete any of these, run Invoke-DiskCleanup.ps1. It shows them again and asks first.'
    }
    if ($r.Updates) {
        ''; 'WINDOWS UPDATE COMPONENTS (analysis only)'
        foreach ($l in $r.Updates) { "  $l" }
    }
}

function Save-Result([string]$Server, [string[]]$Report, [string[]]$Csv) {
    foreach ($line in $Report) { Write-Host $line }
    if (-not $OutDir) { return }
    if (-not (Test-Path -LiteralPath $OutDir)) { [void](New-Item -ItemType Directory -Path $OutDir -Force) }
    $base = Join-Path $OutDir ('{0}_{1}' -f $Server, (Get-Date -Format 'yyyyMMdd-HHmmss'))
    $Report | Set-Content -LiteralPath "$base.txt" -Encoding UTF8
    $Csv | Set-Content -LiteralPath "$base.csv" -Encoding UTF8
    Write-Host ''; Write-Host "Saved: $base.txt"; Write-Host "Full file list: $base.csv"
}

function Skip-Server([string]$Name, [string]$Why) {
    Write-Host "SKIPPED: $Name $Why."
    Write-OpsLog -Run $Run -Event skipped -Server $Name -Action $Verb -Detail $Why
}

function Invoke-WindowsScan([string]$Name) {
    $mode = if ($CheckOnly) { 'check' } else { 'scan' }
    $with = @($mode, $Top, $MaxMinutes, [bool]$AnalyzeUpdates, @(), '')
    $r = Read-Pack $(if ($ThisServer) { & $DiskCore @with } else { Invoke-Command -ComputerName $Name @WinLogin -ScriptBlock $DiskCore -ArgumentList $with })
    if ($r.Skipped) { Skip-Server $Name "was not scanned, because $($r.Skipped)"; return }
    $levels = @(foreach ($v in $r.Volumes) { '{0} is {1}% full' -f $v.Name, (Get-UsedPercent $v) })
    if ($CheckOnly) {
        Write-Host "OK: $($r.Server), $($r.System), administrator: $($r.Admin)"
        foreach ($v in $r.Volumes) {
            $pct = Get-UsedPercent $v
            Write-Host ('  {0}{1} is {2}% full' -f $(if ($pct -ge $WarnAt) { 'WARNING: ' }), $v.Name, $pct)
        }
    } else {
        $csv = @($r.Candidates | Select-Object @{ n = 'Server'; e = { $r.Server } }, Category, Method, SizeBytes, Modified, Path | ConvertTo-Csv -NoTypeInformation)
        if (-not @($r.Candidates).Count) { $csv = @('"Server","Category","Method","SizeBytes","Modified","Path"') }
        Save-Result $r.Server @(Format-Report $r) $csv
    }
    Write-OpsLog -Run $Run -Event action -Server $Name -Action $Verb -Result ok -After ($levels -join ', ')
}

function Invoke-LinuxScan([string]$Name) {
    $words = "--warn-at $WarnAt" + $(if ($CheckOnly) { ' --check' } else { " --emit-csv --top $Top --max-minutes $MaxMinutes" })
    $a = Invoke-LinuxScript -Server $Name -UserName $UserName -SudoSecret $SudoSecret -Script (Get-Content -LiteralPath (Join-Path $PSScriptRoot 'disk_scan.sh') -Raw) -Arguments $words
    $out = @($a.Lines)
    if ($a.Code -eq 3) { Skip-Server $Name "was not scanned: $($out -join ' ')"; return }
    if ($a.Code -ne 0) { throw "ssh or the scan ended with code $($a.Code); see any message above" }
    if ($CheckOnly) { foreach ($line in $out) { Write-Host $line } }
    else {
        $cut = [array]::IndexOf($out, '=====CSV=====')
        if ($cut -lt 1 -or $cut -ge $out.Count - 1) { throw 'the report that came back is unfinished' }
        Save-Result $Name $out[0..($cut - 1)] $out[($cut + 1)..($out.Count - 1)]
    }
    $levels = @(if ($CheckOnly) { $out | Where-Object { $_ -match '% full$' } | ForEach-Object { $_.Trim() } })
    Write-OpsLog -Run $Run -Event action -Server $Name -Action $Verb -Result ok -After ($levels -join ', ')
}

# ---- Main ----
$names = @(Get-NameList $ComputerName $ListFile)
if ($ThisServer) {
    if ($names.Count -or $Platform -eq 'Linux') { throw '-ThisServer is for the Windows server you are logged in to, without a server name.' }
    $names = @([Environment]::MachineName)
}
elseif (-not $OutDir) { $OutDir = Get-ReportFolder }
if (-not $names.Count) { throw 'Say which server with -ComputerName or -ListFile, or use -ThisServer.' }
if ($UserName -and $UserName -notmatch '^[A-Za-z0-9_][A-Za-z0-9_.@\\-]*$') { throw 'That user name has characters this script does not accept.' }

# Standard prompts. Passwords stay in memory for this run only.
$WinLogin = @{}; $SudoSecret = $null; $account = $UserName
if ($Platform -eq 'Windows' -and $AskCredential) {
    $WinLogin.Credential = Get-Credential -Message 'Account copied from CyberArk'
    $account = $WinLogin.Credential.UserName
}
if ($Platform -eq 'Linux' -and $AskSudoPassword) { $SudoSecret = Read-Host 'sudo password' -AsSecureString }

$Verb = if ($CheckOnly) { 'check' } else { 'scan' }
$Run = Start-OpsRun -Agent 'disk-cleanup' -Person $Person -Ticket $Ticket -TargetAccount $account -Detail "$Verb, read-only"
$bad = 0
foreach ($n in $names) {
    $why = Get-OpsSkipReason $n
    if ($why) { Skip-Server $n "$why. No connection was made"; continue }
    try { if ($Platform -eq 'Linux') { Invoke-LinuxScan $n } else { Invoke-WindowsScan $n } }
    catch {
        $bad++
        Write-Host "FAILED: $n could not be scanned: $($_.Exception.Message)"
        Write-OpsLog -Run $Run -Event action -Server $n -Action $Verb -Result failed -Detail $_.Exception.Message
    }
}
Complete-OpsRun -Run $Run -Result $(if ($bad) { 'failed' } else { 'ok' })
exit $(if ($bad) { 1 } else { 0 })
