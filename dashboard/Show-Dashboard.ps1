<# Show-Dashboard.ps1 - builds the activity dashboard and opens it in the browser.
   Reads the activity log only. Connects to no server and changes no log.

     .\Show-Dashboard.ps1              last 90 days
     .\Show-Dashboard.ps1 -Days 365    a longer history
     .\Show-Dashboard.ps1 -Sample      made-up data, to see how it looks
     .\Show-Dashboard.ps1 -OutFile D:\Reports\activity.html -NoOpen
#>
param(
    [ValidateRange(1, 3650)][int]$Days = 90,
    [string]$OutFile,
    [switch]$Sample,
    [switch]$NoOpen
)
Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'
$root = Split-Path -Path $PSScriptRoot -Parent
$settings = Import-PowerShellDataFile -Path (Join-Path (Join-Path $root 'config') 'settings.psd1')
$culture = [Globalization.CultureInfo]::InvariantCulture

function Read-Shared([string]$Path) {
    # Also works while an agent is still writing to the file.
    $stream = New-Object IO.FileStream($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]'ReadWrite, Delete')
    $reader = New-Object IO.StreamReader($stream, [Text.Encoding]::UTF8)
    try { $reader.ReadToEnd() } finally { $reader.Dispose() }
}

$activity = New-Object Text.StringBuilder
$planned = New-Object Text.StringBuilder
$failed = 0
$now = [DateTime]::UtcNow
if ($Sample) {
    $text = Read-Shared (Join-Path $PSScriptRoot 'sample-activity.jsonl')
    [void]$activity.Append($text)
    [void]$planned.Append((Read-Shared (Join-Path $PSScriptRoot 'sample-planned.jsonl')))
    # Show the sample as it looked on its own last day, so it never looks empty.
    $last = [regex]::Matches($text, '"TimeUtc":"([^"]+)"') | ForEach-Object { $_.Groups[1].Value } | Sort-Object | Select-Object -Last 1
    $now = [DateTime]::Parse($last, $culture, [Globalization.DateTimeStyles]'AdjustToUniversal, AssumeUniversal').AddMinutes(4)
} else {
    $data = if ($settings.DataFolder) { $settings.DataFolder } else { Join-Path $root 'data' }
    if ($settings.DataFolder -and -not (Test-Path -LiteralPath $data)) { throw "The data folder $data in settings.psd1 cannot be reached." }
    $since = $now.AddDays(-$Days).ToString('yyyyMMdd', $culture)
    foreach ($kind in 'activity', 'planned') {
        $folder = Join-Path $data $kind
        if (-not (Test-Path -LiteralPath $folder)) { continue }
        $filter = if ($kind -eq 'activity') { '*.jsonl' } else { '*.json' }
        foreach ($f in @(Get-ChildItem -LiteralPath $folder -Filter $filter -Recurse -File)) {
            # File names start with the UTC date, so old ones need not be opened.
            if ($f.Name -match '^\d{8}' -and $f.Name.Substring(0, 8) -lt $since) { continue }
            try { $text = Read-Shared $f.FullName } catch { $failed++; Write-Warning "$($f.Name) could not be opened."; continue }
            if ($kind -eq 'activity') { [void]$activity.Append($text).Append("`n") }
            else { [void]$planned.Append(($text -replace '\s*[\r\n]+\s*', ' ')).Append("`n") }
        }
    }
}

# Server types for the map and the filter. A mistake in this file only affects those.
$groupFile = if ($Sample) { Join-Path $PSScriptRoot 'sample-server-groups.csv' } else { Join-Path (Join-Path $root 'config') 'server-groups.csv' }
$groups = @()
try {
    $groups = @(Import-Csv -LiteralPath $groupFile | Where-Object { "$($_.Group)".Trim() -and "$($_.Servers)".Trim() } |
        ForEach-Object { [pscustomobject]@{ name = $_.Group.Trim(); servers = $_.Servers } })
} catch { Write-Warning "server-groups.csv could not be read, so servers are shown without a type. $_" }

# Whether an AI model is set up. The page only says so; nothing is sent anywhere.
$ai = $null
if (-not $Sample) {
    try {
        Import-Module (Join-Path (Join-Path $root 'shared') 'OpsShared.psm1')
        if (Get-Command Get-OpsAiSetting -ErrorAction SilentlyContinue) { $ai = Get-OpsAiSetting }
    } catch { Write-Warning "The AI setting could not be read, so it is treated as off. $_" }
}

$info = [ordered]@{
    now = $now.ToString('yyyy-MM-ddTHH:mm:ssZ', $culture); sample = [bool]$Sample; graceMinutes = [int]$settings.GraceMinutes; groups = $groups; ai = [bool]$ai
    note = if ($failed) { "$failed log file(s) could not be opened, so this page is incomplete." } elseif ($Sample) { '' } else { "Covers the last $Days days." }
} | ConvertTo-Json -Compress -Depth 4

# Log text must never be read as HTML, so every < becomes its JSON escape.
$page = Read-Shared (Join-Path $PSScriptRoot 'dashboard-template.html')
$parts = @{ '@@INFO@@' = $info; '@@PLANNED@@' = $planned.ToString(); '@@ACTIVITY@@' = $activity.ToString() }
$page = [regex]::Replace($page, '@@(INFO|PLANNED|ACTIVITY)@@', [Text.RegularExpressions.MatchEvaluator] { param($m) $parts[$m.Value].Replace('<', '\u003c') })

# Each person gets their own copy, so two people never overwrite each other's.
if (-not $OutFile) { $OutFile = Join-Path ([IO.Path]::GetTempPath()) 'ops-agent-activity.html' }
$OutFile = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutFile)
[IO.File]::WriteAllText($OutFile, $page, (New-Object Text.UTF8Encoding $false))
"Dashboard written to $OutFile"
if (-not $NoOpen) {
    # Internet Explorer, the default on older Windows Server, cannot show this page.
    $browser = foreach ($base in ${env:ProgramFiles(x86)}, $env:ProgramFiles) {
        foreach ($exe in 'Microsoft\Edge\Application\msedge.exe', 'Google\Chrome\Application\chrome.exe') {
            if ($base -and (Test-Path -LiteralPath (Join-Path $base $exe))) { Join-Path $base $exe }
        }
    }
    if ($browser) { Start-Process -FilePath @($browser)[0] -ArgumentList ('"{0}"' -f $OutFile) }
    else { 'Edge and Chrome were not found. If the page stays empty, copy the file to a computer that has one of them.'; Invoke-Item -LiteralPath $OutFile }
}
