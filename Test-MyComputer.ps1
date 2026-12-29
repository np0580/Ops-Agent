<#
.SYNOPSIS
  Checks whether this VDI or terminal server can run the ops agents.
  Changes nothing: it makes and removes one small test file in the history
  folder, and tries the same in the package folder to see if it is protected.

.EXAMPLE
  .\Test-MyComputer.ps1
.EXAMPLE
  .\Test-MyComputer.ps1 -Server APP01,LNX01
  Also checks whether this computer can reach those servers. No login is used.
#>
param([string[]]$Server)

$script:Missing = 0
function Show([string]$Status, [string]$What, [string]$Do) {
    if ($Status -eq 'MISSING') { $script:Missing++ }
    '{0,-8} {1}' -f $Status, $What
    if ($Do) { '         -> ' + $Do }
}

"Computer: $env:COMPUTERNAME   Login: $env:USERDOMAIN\$env:USERNAME   PowerShell: $($PSVersionTable.PSVersion)"
"Package:  $PSScriptRoot"
''
# First, because in a locked-down session the later checks cannot run.
$mode = $ExecutionContext.SessionState.LanguageMode
if ("$mode" -ne 'FullLanguage') {
    Show 'MISSING' "PowerShell is locked down on this computer ($mode)." 'Ask your security team to approve this package, for example by signing it. Do not work around it.'
    ''; 'NOT READY'
    exit 1
}
Show 'OK' "Scripts may run here (policy: $(Get-ExecutionPolicy))."

if ($PSVersionTable.PSVersion -ge [version]'5.1') { Show 'OK' 'The PowerShell version is new enough.' }
else { Show 'MISSING' 'PowerShell 5.1 or newer is needed.' 'Ask your VDI team for Windows PowerShell 5.1.' }

# ---- Package ----
$loaded = $false
try {
    $settings = Import-PowerShellDataFile -Path (Join-Path (Join-Path $PSScriptRoot 'config') 'settings.psd1') -ErrorAction Stop
    Import-Module (Join-Path (Join-Path $PSScriptRoot 'shared') 'OpsShared.psm1') -Force -ErrorAction Stop
    $loaded = $true
    Show 'OK' 'The shared file and the settings load.'
} catch { Show 'MISSING' "The package does not load: $($_.Exception.Message)" 'Send this line to the person who looks after the package.' }

function Test-CanWrite([string]$Folder) {
    $file = Join-Path $Folder ('check-' + [Guid]::NewGuid().ToString('N') + '.tmp')
    try { [IO.File]::WriteAllText($file, 'one'); [IO.File]::AppendAllText($file, 'two') } catch { return $false }
    try { [IO.File]::Delete($file) } catch { Write-Warning "Could not remove the test file $file" }
    $true
}

if ($loaded) {
    $state = Get-OpsPackageState
    if ($state.FileCheck -eq 'ok') { Show 'OK' "The files match the approved release $($state.Version)." }
    else { Show 'WARNING' "The files do not match an approved release ($($state.FileCheck))." 'Tell the person who looks after the package before you use it.' }
    if ($settings.DataFolder) {
        if (Test-CanWrite $PSScriptRoot) { Show 'WARNING' 'You can change the files in the package folder.' 'Fine for the person who looks after it. For everyone else it should be read-only.' }
        else { Show 'OK' 'The package folder is read-only for you.' }
        if (-not (Test-Path -LiteralPath $settings.DataFolder)) { Show 'MISSING' "The history folder $($settings.DataFolder) cannot be reached." 'Check that you can open it in File Explorer, then ask for access.' }
        elseif (Test-CanWrite $settings.DataFolder) { Show 'OK' "You can write to the history folder $($settings.DataFolder)." }
        else { Show 'MISSING' "You cannot write to the history folder $($settings.DataFolder)." 'Ask for the rights in SETUP.txt, step 1. Agents refuse to run without a record.' }
    } else { Show 'WARNING' 'No shared history folder is set, so what you do is not visible to the team.' 'Set DataFolder in config\settings.psd1.' }

    try {
        $count = @(Get-OpsServiceTarget).Count
        if ($count) { Show 'OK' "The service list is valid ($count entries)." }
        else { Show 'WARNING' 'The service list is empty, so no service can be restarted yet.' 'Fill in config\services.csv.' }
    } catch { Show 'MISSING' "The service list has a mistake: $($_.Exception.Message)" 'Correct it in config\.' }
}

# ---- Programs ----
if (Get-Command ssh -CommandType Application -ErrorAction SilentlyContinue) { Show 'OK' 'ssh is installed, for Linux servers.' }
else { Show 'WARNING' 'ssh is not installed, so Linux servers cannot be reached from here.' 'Ask your VDI team for the Windows feature "OpenSSH Client".' }

$places = @("$env:ProgramFiles", "${env:ProgramFiles(x86)}", "$env:LOCALAPPDATA") | Where-Object { $_ }
$browser = @(foreach ($p in $places) { foreach ($b in 'Microsoft\Edge\Application\msedge.exe', 'Google\Chrome\Application\chrome.exe') { Join-Path $p $b } }) |
    Where-Object { Test-Path -LiteralPath $_ }
if ($browser) { Show 'OK' 'Edge or Chrome is installed, for the dashboard.' }
else { Show 'WARNING' 'Edge and Chrome were not found, so the dashboard will not open here.' 'Ask your VDI team for one of them.' }

# ---- Servers ----
function Test-Port([string]$Name, [int]$Port) {
    $client = New-Object Net.Sockets.TcpClient
    try { $client.ConnectAsync($Name, $Port).Wait(5000) -and $client.Connected } catch { $false } finally { $client.Dispose() }
}
if ($loaded) {
    foreach ($s in @($Server | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
        $why = Get-OpsSkipReason $s
        if ($why) { Show 'SKIPPED' "$s $why. No connection was made."; continue }
        $ways = @(if (Test-Port $s 5985) { 'PowerShell remoting (Windows)' }; if (Test-Port $s 22) { 'ssh (Linux)' })
        if ($ways.Count) { Show 'OK' "$s answers on $($ways -join ' and '). Your login was not tested." }
        else { Show 'WARNING' "$s does not answer on port 5985 or 22." 'Remoting may be off, or a firewall blocks this computer.' }
    }
}

''
if ($script:Missing) { "NOT READY: fix the $($script:Missing) line(s) marked MISSING."; exit 1 }
'READY. Lines marked WARNING limit what you can do.'
exit 0
