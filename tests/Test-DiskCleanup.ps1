# Checks the disk agent on made-up files in a temporary folder. Connects to
# nothing. Run it after changing anything in agents\disk-cleanup\ or shared\.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Path $PSScriptRoot -Parent
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('ops-test-' + [Guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $tmp)
$script:failed = 0
function Check([string]$Name, $Got, $Want) {
    if ("$Got" -ceq "$Want") { "ok    $Name" } else { $script:failed++; "FAIL  $Name (got '$Got', wanted '$Want')" }
}
$fakes = 'Read-Host', 'Get-Service', 'Get-CimInstance', 'Get-Partition', 'Get-Disk', 'Invoke-Command'
$demo = $null
try {
    foreach ($d in 'config', 'shared', 'agents') { Copy-Item -LiteralPath (Join-Path $root $d) -Destination $tmp -Recurse }
    $psd = Join-Path (Join-Path $tmp 'config') 'settings.psd1'
    $base = "NeverTouch = @(); DataFolder = ''; People = @(); GraceMinutes = 5"
    "@{ $base }" | Set-Content $psd
    # The made-up servers are not in DNS, so the copy skips that one lookup.
    $module = Join-Path (Join-Path $tmp 'shared') 'OpsShared.psm1'
    (Get-Content $module -Raw).Replace('[Net.Dns]::GetHostEntry($Server).HostName', '$Server') | Set-Content $module
    Import-Module $module -Force
    $here = Join-Path (Join-Path $tmp 'agents') 'disk-cleanup'
    . (Join-Path $here 'DiskShared.ps1')
    . (Join-Path $here 'DemoFiles.ps1')

    # ---- A made-up computer
    $global:Fake = @{ Sql = $false; Answers = @(); Reached = 0; Root = ''; Before = $null }
    function global:Read-Host { $a = @($Fake.Answers); if ($a.Count) { $Fake.Answers = @($a | Select-Object -Skip 1); $a[0] } else { '' } }
    function global:Get-Service { if ($Fake.Sql) { [pscustomobject]@{ Name = 'MSSQL$APP' } }; [pscustomobject]@{ Name = 'Spooler' } }
    function global:Get-CimInstance($Class, $Filter) {
        if ($Class -eq 'Win32_OperatingSystem') { [pscustomobject]@{ Caption = 'Made-up server' } }
        if ($Class -eq 'Win32_Volume') { [pscustomobject]@{ Name = 'N:\'; DriveType = 3; Capacity = 1TB; FreeSpace = 1GB } }
    }
    function global:Get-Partition { [pscustomobject]@{ AccessPaths = @('N:\'); DiskNumber = 2 } }
    function global:Get-Disk($Number) { [pscustomobject]@{ BusType = 'iSCSI' } }
    if ($PSVersionTable.PSEdition -eq 'Core' -and -not $IsWindows) {
        # Windows sign-in rights do not exist here, so that one check is skipped.
        $f = Join-Path $here 'DiskShared.ps1'
        $t = (Get-Content $f -Raw) -replace '(?m)^    \$identity = .*$', '' -replace '\$identity\.IsInRole\(.*\)', '$true'
        $t | Set-Content $f
        . $f
    }
    function Core([string]$Mode, [string[]]$Items = @()) { Read-Pack (& $DiskCore $Mode 5 5 $false $Items $demo) }
    function Line($c) { '{0}|{1}|{2}' -f $c.SizeBytes, $c.Stamp, $c.Path }
    function Leaves { (@(Get-ChildItem -LiteralPath $demo -Recurse -File | ForEach-Object { $_.Name }) | Sort-Object) -join ' ' }

    # ---- What is suggested
    $demo = New-DemoFolder
    $all = Leaves
    $r = Core 'list'
    Check 'only old files of the right kinds' ((@($r.Candidates | ForEach-Object { Split-Path $_.Path -Leaf }) | Sort-Object) -join ' ') 'crash.dmp package.cab setup-old.tmp u_ex_old1.log u_ex_old2.log'
    Check 'NAS drive through iSCSI left out' "$($r.NotScanned)" 'N:\ (network storage, iSCSI)'
    Check 'listing deletes nothing' (Leaves) $all
    $Fake.Sql = $true
    Check 'database server refused for listing' ([bool](Core 'list').Skipped) $true
    $old = @($r.Candidates | Where-Object { $_.Path -like '*setup-old.tmp' })[0]
    $x = Core 'delete' (Line $old)
    Check 'database server refused for deleting' "$([bool]$x.Skipped) $(Test-Path $old.Path)" 'True True'
    $Fake.Sql = $false

    # ---- Every file is checked again before it is deleted
    function Try-Delete([string]$Text) { "$((Core 'delete' $Text).Done[0])" }
    function Item([string[]]$Parts) {
        $p = $demo; foreach ($q in $Parts) { $p = Join-Path $p $q }
        $f = Get-Item -LiteralPath $p; '{0}|{1}|{2}' -f $f.Length, $f.LastWriteTimeUtc.Ticks, $f.FullName
    }
    Check 'file outside the folders kept' (Try-Delete (Item 'Data', 'App', 'orders.dat')) 'it is outside the cleanup folders'
    Check 'protected type kept' (Try-Delete (Item 'Windows', 'Temp', 'customer.bak')) 'that file type is protected'
    Check 'recent file kept' (Try-Delete (Item 'Windows', 'Temp', 'today.tmp')) 'it is newer than 7 days'
    Check 'recent log kept' (Try-Delete (Item 'inetpub', 'logs', 'LogFiles', 'W3SVC1', 'u_ex_recent.log')) 'it is newer than 15 days'
    $up = (Line $old) -replace 'setup-old\.tmp$', ('..' + [IO.Path]::DirectorySeparatorChar + 'Minidump' + [IO.Path]::DirectorySeparatorChar + 'crash.dmp')
    Check 'path with .. kept' (Try-Delete $up) 'the path is not a plain file path'
    Check 'folder kept' ([bool](Try-Delete "0|0|$(Join-Path (Join-Path (Join-Path $demo 'Windows') 'Temp') 'install')")) $true
    Check 'changed size kept' (Try-Delete ((Line $old) -replace '^\d+', '1')) 'it changed after you approved it'
    $open = New-Object IO.FileStream($old.Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    Check 'file in use kept' (Try-Delete (Line $old)) 'it is in use or protected by Windows'
    $open.Dispose()
    $made = $false
    $temp = Join-Path (Join-Path $demo 'Windows') 'Temp'
    $kind = if ($env:OS -eq 'Windows_NT') { 'Junction' } else { 'SymbolicLink' }
    try { [void](New-Item -ItemType $kind -Path (Join-Path $temp 'link') -Value (Join-Path (Join-Path $demo 'Data') 'App')); $made = $true } catch { }
    if ($made) {
        Check 'link not followed when listing' @((Core 'list').Candidates).Count 5
        $f = Get-Item -LiteralPath (Join-Path (Join-Path (Join-Path $demo 'Data') 'App') 'orders.dat')
        Check 'link not followed when deleting' (Try-Delete ('{0}|{1}|{2}' -f $f.Length, $f.LastWriteTimeUtc.Ticks, (Join-Path (Join-Path $temp 'link') 'orders.dat'))) 'its folder is gone, is a link, or is not on a local disk'
        [IO.Directory]::Delete((Join-Path $temp 'link'))
    } else { 'skip  links could not be made here' }
    Check 'nothing deleted so far' (Leaves) $all
    Check 'approved file deleted' "$(Try-Delete (Line $old))|$(Test-Path $old.Path)" '|False'
    Check 'already gone' (Try-Delete (Line $old)) 'it was already gone'
    Remove-DemoFolder $demo; $demo = $null

    # ---- The whole agent. exit would end this test, so the copies return instead.
    foreach ($n in 'Invoke-DiskCleanup.ps1', 'Invoke-DiskScan.ps1') {
        $f = Join-Path $here $n
        (Get-Content $f -Raw) -replace '(?m)^exit .*$', '' | Set-Content $f
    }
    $clean = Join-Path $here 'Invoke-DiskCleanup.ps1'
    # A made-up remote server: the real server code, on a made-up folder.
    function global:Invoke-Command($ComputerName, $ScriptBlock, $ArgumentList) {
        $Fake.Reached++
        $ArgumentList[5] = $Fake.Root
        & $ScriptBlock @ArgumentList
    }
    function Go([string[]]$Answers, [hashtable]$With) {
        $Fake.Answers = $Answers; $Fake.Reached = 0
        $text = (& $clean -Person Tester @With 6>&1 | Out-String)
        $id = [regex]::Match($text, 'run (\S+)\.').Groups[1].Value
        [pscustomobject]@{ Text = $text; Log = @(Get-OpsActivity -RunId $id) }
    }
    $demo = New-DemoFolder; $Fake.Root = $demo; $all = Leaves
    $g = Go @('YES', 'YES', 'YES') @{ ComputerName = 'APP01' }
    Check 'off by default: nothing deleted' "$(Leaves)|$($g.Text -match 'PREVIEW ONLY: 5 files')" "$all|True"
    foreach ($bad in "'true'", '1', '$false') {
        "@{ $base; DiskCleanup = @{ AllowDelete = $bad } }" | Set-Content $psd
        [void](Go @('YES', 'YES', 'YES') @{ ComputerName = 'APP01'; Ticket = 'INC1' })
        Check "AllowDelete = $bad stays off" (Leaves) $all
    }
    "@{ $base; DiskCleanup = @{ AllowDelete = `$true } }" | Set-Content $psd
    $g = Go @('YES') @{ ComputerName = 'PRODDB1'; Ticket = 'INC1' }
    Check 'DB name refused before connecting' "$($Fake.Reached) $(($g.Log.Event) -join ' ')" '0 run-start skipped run-end'
    $g = Go @('yes', '', 'no') @{ ComputerName = 'APP01'; Ticket = 'INC1' }
    Check 'anything but YES keeps everything' "$(Leaves)|$(($g.Log.Event) -join ' ')" "$all|run-start action declined declined declined run-end"
    $g = Go @('YES', 'no', 'no') @{ ComputerName = 'APP01'; Ticket = 'INC1' }
    Check 'only the approved group deleted' (Leaves) 'crash.dmp customer.bak orders.dat today.tmp u_ex_old1.log u_ex_old2.log u_ex_recent.log'
    Check 'history in the right order' (($g.Log.Event) -join ' ') 'run-start action approved action-start action declined declined run-end'
    $del = @($g.Log | Where-Object { $_.Event -eq 'action' -and $_.Action -eq 'delete' })[0]
    Check 'history names the deleted files' "$(@($del.Items).Count) $($del.Items -join ' ' -match 'setup-old.tmp') $($del.Result)" '2 True ok'
    Check 'full path shown before asking' ($g.Text -match [regex]::Escape((Join-Path $temp.Replace((Split-Path $temp -Parent | Split-Path -Parent), $demo) 'setup-old.tmp'))) $true
    $g = Go @('YES', 'no') @{ ComputerName = 'APP01'; Ticket = 'INC1'; Category = 'IIS web logs'; GroupSize = 1 }
    Check 'one part at a time, largest first' (Leaves) 'crash.dmp customer.bak orders.dat today.tmp u_ex_old2.log u_ex_recent.log'
    Remove-DemoFolder $demo; $demo = $null

    # ---- The demo
    "@{ $base }" | Set-Content $psd
    $was = @(Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Filter 'ops-disk-demo-*').Count
    $g = Go @('YES', 'YES', 'YES') @{ Demo = $true }
    $left = $g.Text.Substring($g.Text.IndexOf('LEFT AFTER THE DEMO'))
    Check 'demo deletes old files only' "$($left -match 'orders.dat') $($left -match 'customer.bak') $($left -match 'today.tmp') $($left -match 'setup-old.tmp') $($left -match 'u_ex_old1')" 'True True True False False'
    Check 'demo cleans up after itself' @(Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Filter 'ops-disk-demo-*').Count $was
    Check 'demo is marked in the history' $g.Log[0].Detail 'DEMO on made-up files'

    # ---- The scanner
    $demo = New-DemoFolder; $Fake.Root = $demo; $Fake.Answers = @()
    $out = Join-Path $tmp 'reports'
    $text = (& (Join-Path $here 'Invoke-DiskScan.ps1') -ComputerName APP01, SALESDB -Person Tester -OutDir $out 6>&1 | Out-String)
    Check 'scan saves a report and a list' "$(@(Get-ChildItem $out -Filter *.txt).Count) $(@(Import-Csv (Get-ChildItem $out -Filter *.csv).FullName).Count)" '1 5'
    Check 'scan skips the DB server' ($text -match 'SKIPPED: SALESDB') $true
    Check 'scan recorded' ((@(Get-OpsActivity | Where-Object { $_.RunId -eq (Get-OpsActivity -Server SALESDB | Select-Object -Last 1).RunId }).Event) -join ' ') 'run-start action skipped run-end'

    foreach ($n in 'disk_scan.sh', 'disk_cleanup.sh') { if ((Get-Content (Join-Path $here $n) -Raw) -match '[^\x00-\x7F]') { Check "$n has plain text only" $false $true } }
} finally {
    foreach ($n in $fakes) { Remove-Item "function:global:$n" -ErrorAction SilentlyContinue }
    Remove-Variable Fake -Scope Global -ErrorAction SilentlyContinue
    Remove-Module OpsShared -ErrorAction SilentlyContinue
    if ($demo) { Remove-Item -LiteralPath $demo -Recurse -Force }
    Remove-Item -LiteralPath $tmp -Recurse -Force
}
if ($script:failed) { "$($script:failed) FAILED"; exit 1 } else { 'All passed' }
