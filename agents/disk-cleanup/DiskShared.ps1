# DiskShared.ps1 - used by Invoke-DiskScan.ps1 and Invoke-DiskCleanup.ps1.
# Do not run it by itself.

# Runs on the Windows server. Mode is one of:
#   check   connection and disk level      list    only the suggested deletions
#   scan    the full report                delete  delete the files in $Items
# Only 'delete' changes anything. It checks every file again by itself and does
# not trust the list it was given.
# DemoRoot is used only by the demo and the tests: every cleanup folder is then
# looked for inside that one folder instead of on the real drive.
$DiskCore = {
    param([string]$Mode, [int]$Top, [int]$MaxMinutes, [bool]$AnalyzeUpdates, [string[]]$Items, [string]$DemoRoot)

    $ErrorActionPreference = 'Stop'
    $hostName = [Environment]::MachineName
    $result = [ordered]@{
        Server = $hostName; Skipped = $null; System = $null; Admin = $false; Date = $null
        Volumes = @(); NotScanned = @(); Folders = @{}; Files = @{}; Incomplete = @()
        Unreadable = 0; Candidates = @(); Updates = $null
        Done = @(); FreeBefore = [long]0; FreeAfter = [long]0
    }

    # Sent back as text, because remoting flattens nested objects.
    $pack = { [Management.Automation.PSSerializer]::Serialize([pscustomobject]$result, 6) }

    # ---- Safety: database servers ----
    if ($hostName -match 'DB') {
        $result.Skipped = 'the server has "DB" in its name'
        return (& $pack)
    }
    $services = @(Get-Service | Where-Object { $_.Name -match '^(MSSQLSERVER$|MSSQL\$|OracleService)' })
    $processes = @(Get-Process | Where-Object { $_.ProcessName -match '^(sqlservr|oracle|tnslsnr)$' })
    if ($services.Count -or $processes.Count) {
        $which = if ($services.Count) { 'service ' + $services[0].Name } else { 'process ' + $processes[0].ProcessName }
        $result.Skipped = "it looks like a database server ($which)"
        return (& $pack)
    }

    $os = Get-CimInstance Win32_OperatingSystem
    $result.System = $os.Caption
    $result.Date = (Get-Date).ToString('yyyy-MM-dd HH:mm zzz')
    $identity = New-Object Security.Principal.WindowsPrincipal ([Security.Principal.WindowsIdentity]::GetCurrent())
    $result.Admin = $identity.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    try { (Get-Process -Id $PID).PriorityClass = 'BelowNormal' } catch { }
    $deadline = (Get-Date).AddMinutes($MaxMinutes)
    $reparse = [IO.FileAttributes]::ReparsePoint
    $protected = '.mdf', '.ndf', '.ldf', '.bak', '.trn', '.dbf', '.dmp'
    $state = @{ Unreadable = 0 }

    # ---- Volumes: fixed local disks only ----
    $scan = @()
    foreach ($v in @(Get-CimInstance Win32_Volume | Where-Object { $_.Name -notlike '\\?\*' } | Sort-Object Name)) {
        if ($v.DriveType -eq 4) { $result.NotScanned += "$($v.Name) (network drive)"; continue }
        if ($v.DriveType -ne 3 -or -not $v.Capacity) { continue }
        # A NAS can also appear as a normal drive letter through iSCSI.
        $bus = $null
        try {
            $part = Get-Partition | Where-Object { $_.AccessPaths -contains $v.Name } | Select-Object -First 1
            if ($part) { $bus = [string](Get-Disk -Number $part.DiskNumber).BusType }
        } catch { }
        if ($bus -eq 'iSCSI') { $result.NotScanned += "$($v.Name) (network storage, iSCSI)"; continue }
        if (-not $bus -and $v.Name -ne "$env:SystemDrive\") {
            $result.NotScanned += "$($v.Name) (could not confirm it is a local disk)"; continue
        }
        $scan += $v.Name
        $result.Volumes += [pscustomobject]@{ Name = $v.Name; Size = [long]$v.Capacity; Free = [long]$v.FreeSpace }
    }
    foreach ($d in @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=4')) {
        $result.NotScanned += "$($d.DeviceID)\ (network drive)"
    }

    if ($Mode -eq 'check') { return (& $pack) }

    # ---- Largest folders and files ----
    foreach ($root in @(if ($Mode -eq 'scan') { $scan })) {
        $sums = @{}
        $big = New-Object 'System.Collections.Generic.List[object]'
        $floor = [long]0
        $stack = New-Object 'System.Collections.Generic.Stack[object]'
        $stack.Push(@((New-Object IO.DirectoryInfo $root), @(), 0))
        while ($stack.Count) {
            if ((Get-Date) -gt $deadline) { $result.Incomplete += $root; break }
            $dir, $chain, $depth = $stack.Pop()
            try { $items = $dir.GetFileSystemInfos() } catch { $state.Unreadable++; continue }
            $here = [long]0
            foreach ($i in $items) {
                if ($i -is [IO.DirectoryInfo]) {
                    # Links, mounted volumes and cluster storage are not followed.
                    if ($i.Attributes -band $reparse) { continue }
                    $c = if ($depth -lt 3) { @($chain) + $i.FullName } else { $chain }
                    $stack.Push(@($i, $c, ($depth + 1)))
                } else {
                    try { $len = $i.Length } catch { continue }
                    $here += $len
                    if ($big.Count -lt $Top -or $len -gt $floor) {
                        $big.Add([pscustomobject]@{ Path = $i.FullName; Size = $len; Modified = $i.LastWriteTime.ToString('yyyy-MM-dd') })
                        if ($big.Count -ge $Top * 4) {
                            $keep = @($big | Sort-Object Size -Descending | Select-Object -First $Top)
                            $big.Clear(); foreach ($k in $keep) { $big.Add($k) }
                            $floor = $keep[-1].Size
                        }
                    }
                }
            }
            foreach ($c in $chain) { $sums[$c] = [long]$sums[$c] + $here }
        }
        $result.Folders[$root] = @($sums.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First $Top |
            ForEach-Object { [pscustomobject]@{ Path = $_.Key; Size = $_.Value } })
        $result.Files[$root] = @($big | Sort-Object Size -Descending | Select-Object -First $Top)
    }

    # ---- The cleanup rules: docs\cleanup-rules.txt ----
    $sys = if ($DemoRoot) { $DemoRoot } else { "$env:SystemDrive\" }
    $win = if ($DemoRoot) { Join-Path $DemoRoot 'Windows' } else { $env:SystemRoot }
    function Join-Parts([string]$Base, [string[]]$Parts) { foreach ($x in $Parts) { $Base = Join-Path $Base $x }; $Base }
    $rules = @(
        @{ Category = 'Temporary files'; Root = (Join-Parts $win 'Temp'); Days = 7; Dump = $false }
        @{ Category = 'IIS web logs'; Root = (Join-Parts $sys 'inetpub', 'logs', 'LogFiles'); Days = 15; Dump = $false }
        @{ Category = 'Windows Update downloads'; Root = (Join-Parts $win 'SoftwareDistribution', 'Download'); Days = 30; Dump = $false }
        @{ Category = 'Crash dumps'; Root = (Join-Parts $win 'MEMORY.DMP'); Days = 30; Dump = $true }
        @{ Category = 'Crash dumps'; Root = (Join-Parts $win 'Minidump'); Days = 30; Dump = $true }
    )

    # True when nothing on the way to Path is a link and it is on a local disk.
    function Test-SafePath([string]$Path) {
        $p = $Path
        while ($p) {
            if ($DemoRoot -and $p -eq $DemoRoot) { return $true }
            $item = Get-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue
            if (-not $item) { return $false }
            $parent = Split-Path -Path $p -Parent
            # A drive root is checked against the scanned volumes instead.
            if (-not $parent) { return ($scan -contains $p) }
            if ($item.Attributes -band $reparse) { return $false }
            $p = $parent
        }
        return $false
    }
    # Why a file may not be deleted, or nothing if the rule allows it.
    function Get-KeepReason($File, $Rule) {
        if ($File -isnot [IO.FileInfo] -or $File.Attributes -band $reparse) { return 'it is a link or a folder' }
        $cutoff = (Get-Date).AddDays(-$Rule.Days)
        if ($File.LastWriteTime -gt $cutoff -or $File.CreationTime -gt $cutoff) { return "it is newer than $($Rule.Days) days" }
        if (($protected -contains $File.Extension) -and -not ($Rule.Dump -and $File.Extension -eq '.dmp')) { return 'that file type is protected' }
    }
    function Find-Old($Rule) {
        if (-not (Test-SafePath $Rule.Root)) { return }
        $todo = New-Object 'System.Collections.Generic.Stack[object]'
        $todo.Push((Get-Item -LiteralPath $Rule.Root -Force))
        while ($todo.Count) {
            $d = $todo.Pop()
            try { $found = if ($d -is [IO.DirectoryInfo]) { $d.GetFileSystemInfos() } else { @($d) } }
            catch { $state.Unreadable++; continue }
            foreach ($i in $found) {
                if ($i -is [IO.DirectoryInfo]) { if (-not ($i.Attributes -band $reparse)) { $todo.Push($i) }; continue }
                if (Get-KeepReason $i $Rule) { continue }
                [pscustomobject]@{ Category = $Rule.Category; Method = 'delete'; SizeBytes = $i.Length
                    Modified = $i.LastWriteTime.ToString('yyyy-MM-dd'); Path = $i.FullName; Stamp = [string]$i.LastWriteTimeUtc.Ticks }
            }
        }
    }
    # Deletes one approved file. Returns nothing if it is gone, or why it was kept.
    function Remove-Approved([string]$Path, [long]$Size, [string]$Stamp) {
        $slash = [IO.Path]::DirectorySeparatorChar
        if ($Path -match '(^|[\\/])\.\.?([\\/]|$)' -or $Path.IndexOf(':', [Math]::Min(2, $Path.Length)) -ge 0) { return 'the path is not a plain file path' }
        $rule = $rules | Where-Object { $Path -eq $_.Root -or $Path.StartsWith($_.Root + $slash, [StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1
        if (-not $rule) { return 'it is outside the cleanup folders' }
        if (-not (Test-SafePath (Split-Path -Path $Path -Parent))) { return 'its folder is gone, is a link, or is not on a local disk' }
        $f = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
        if (-not $f) { return 'it was already gone' }
        $why = Get-KeepReason $f $rule
        if ($why) { return $why }
        if ($f.Length -ne $Size -or [string]$f.LastWriteTimeUtc.Ticks -ne $Stamp) { return 'it changed after you approved it' }
        # Opened for this agent alone, and deleted by Windows as it is closed.
        # If any program has the file open, this fails and the file stays.
        try {
            $h = New-Object IO.FileStream($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None, 4096, [IO.FileOptions]::DeleteOnClose)
            $h.Dispose()
        } catch { return 'it is in use or protected by Windows' }
        if (Test-Path -LiteralPath $Path) { return 'Windows did not delete it' }
    }
    if ($Mode -eq 'delete') {
        $drive = New-Object IO.DriveInfo ([IO.Path]::GetPathRoot($win))
        $result.FreeBefore = $drive.AvailableFreeSpace
        # One answer per file, in the same order: empty means deleted.
        $result.Done = @(foreach ($line in $Items) {
                $size, $stamp, $path = $line -split '\|', 3
                try { [string](Remove-Approved $path $size $stamp) } catch { "error: $($_.Exception.Message)" }
            })
        $result.FreeAfter = $drive.AvailableFreeSpace
        return (& $pack)
    }
    $result.Candidates = @(foreach ($r in $rules) { Find-Old $r })
    if ($AnalyzeUpdates) {
        # Analysis only; this DISM option does not remove anything.
        $result.Updates = @(& "$win\System32\Dism.exe" /Online /English /Cleanup-Image /AnalyzeComponentStore |
            Where-Object { $_ -match ' : ' -or $_ -match '^Error' })
    }
    $result.Unreadable = $state.Unreadable
    & $pack
}

function Format-Size([double]$Bytes) {
    $u = 'B', 'KB', 'MB', 'GB', 'TB', 'PB'; $i = 0
    while ($Bytes -ge 1024 -and $i -lt 5) { $Bytes /= 1024; $i++ }
    '{0:N1} {1}' -f $Bytes, $u[$i]
}

function Read-Pack([string]$Text) { [Management.Automation.PSSerializer]::Deserialize($Text) }

function Get-NameList([string[]]$ComputerName, [string]$ListFile) {
    $names = @($ComputerName) + @(if ($ListFile) { Get-Content -LiteralPath $ListFile })
    @($names | ForEach-Object { "$_" -split '[,;]' } | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $_ -notlike '#*' } | Select-Object -Unique)
}

function Get-ReportFolder { Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'ops-agents-reports' }

# Sends a script to a Linux server over ssh and returns its output lines.
# Nothing is saved on the server. The sudo password travels inside the encrypted
# connection, never on a command line. A wrong one is tried only once.
function Invoke-LinuxScript([string]$Server, [string]$UserName, [Security.SecureString]$SudoSecret, [string]$Script, [string]$Arguments, [switch]$NeedRoot) {
    $OutputEncoding = New-Object Text.UTF8Encoding $false   # no byte-order mark in front of the script
    [Console]::OutputEncoding = $OutputEncoding
    $login = if ($UserName) { "$UserName@$Server" } else { $Server }
    $run = "bash -s -- $Arguments"
    $last = if ($NeedRoot) { 'echo "root rights are needed: give the account sudo, or use -AskSudoPassword" >&2; exit 90' } else { "exec $run" }
    $remote = 'IFS= read -r P; if [ "$(id -u)" = 0 ]; then exec ' + $run + '; fi; ' +
        'if sudo -k -n true 2>/dev/null; then exec sudo -n ' + $run + '; fi; ' +
        'if [ -n "$P" ]; then printf "%s\n" "$P" | sudo -k -S -p "" true || exit 90; { printf "%s\n" "$P"; cat; } | sudo -k -S -p "" ' + $run + '; exit $?; fi; ' + $last
    # Windows PowerShell drops double quotes inside an argument unless escaped.
    if ($PSVersionTable.PSVersion.Major -lt 7) { $remote = $remote -replace '"', '\"' }
    $secret = if ($SudoSecret) { (New-Object Net.NetworkCredential '', $SudoSecret).Password } else { '' }
    $out = @(($secret + "`n" + ($Script -replace "`r", '')) | & ssh -T -o ConnectTimeout=15 -o ServerAliveInterval=15 $login $remote)
    $code = $LASTEXITCODE
    $secret = $null
    [pscustomobject]@{ Code = $code; Lines = $out }
}
