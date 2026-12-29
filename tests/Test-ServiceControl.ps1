# Checks the service control agent against made-up servers. Connects to nothing.
# Run it after changing anything in agents\service-control\.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Path $PSScriptRoot -Parent
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('ops-test-' + [Guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $tmp)
$script:failed = 0
function Check([string]$Name, $Got, $Want) {
    if ($Got -eq $Want) { "ok    $Name" } else { $script:failed++; "FAIL  $Name (got '$Got', wanted '$Want')" }
}
$fakes = 'Read-Host', 'Get-Service', 'Get-CimInstance', 'Get-Process', 'Invoke-Command', 'Start-Sleep', 'Get-Date', 'ssh'
try {
    foreach ($d in 'config', 'shared', 'agents') { Copy-Item -LiteralPath (Join-Path $root $d) -Destination $tmp -Recurse }
    $config = Join-Path $tmp 'config'
    "@{ NeverTouch = @(); DataFolder = ''; People = @(); GraceMinutes = 5 }" | Set-Content (Join-Path $config 'settings.psd1')
    'Group,Servers', 'WEB,APP01;APP02;APP03', 'TERMINAL,TS01;TS02' | Set-Content (Join-Path $config 'server-groups.csv')
    'App,Service,Platform,Servers,MaxRestartMinutes,Notes', 'Portal,MyApp,Windows,@WEB,2,', 'Portal,MyHelper,Windows,APP01,2,',
    'Orders,orders,Linux,LNX01,2,', 'Bad,WinRM,Windows,APP01,2,', 'Desk,TsApp,Windows,TS01.corp.local,2,', 'Portal,OnlyTwo,Windows,APP02,2,' | Set-Content (Join-Path $config 'services.csv')
    # The made-up servers are not in DNS, so the copy skips that one lookup.
    $module = Join-Path (Join-Path $tmp 'shared') 'OpsShared.psm1'
    (Get-Content $module -Raw).Replace('[Net.Dns]::GetHostEntry($Server).HostName', '$Server') | Set-Content $module
    $agent = Join-Path (Join-Path (Join-Path $tmp 'agents') 'service-control') 'Invoke-ServiceControl.ps1'

    # ---- Made-up Windows servers. Time only moves when something waits.
    $global:Fake = @{ Now = [DateTime]'2026-01-01'; Pid = 100; Answers = @(); Reached = @(); Mode = ''; Services = @(); Ssh = @(); SshCode = 0; SshInput = '' }
    function global:Get-Date { $Fake.Now }
    function global:Start-Sleep([int]$Seconds) {
        $Fake.Now = $Fake.Now.AddSeconds($Seconds)
        if ($Fake.Mode -eq 'crash-loop') { foreach ($s in $Fake.Services) { $s.Id = $Fake.Pid++ } }
        if ($Fake.Mode -eq 'dies-later' -and $Fake.Started) { $Fake.Services[0].Status = 'Stopped' }
    }
    function global:Read-Host { $a, $Fake.Answers = $Fake.Answers; $a }
    function global:Get-Service { $Fake.Services }
    function global:Get-CimInstance { $Fake.Services | ForEach-Object { [pscustomobject]@{ Name = $_.Name; ProcessId = $_.Id } } }
    function global:Get-Process { [pscustomobject]@{ StartTime = $Fake.Now } }
    function global:Invoke-Command([string]$ComputerName, $Credential, $ScriptBlock, $ArgumentList) {
        $Fake.Reached += "$ComputerName/$($ArgumentList[0])"
        if ($Fake.Mode -eq 'unreachable') { throw 'WinRM cannot connect' }
        if ($Fake.Mode -eq 'lost' -and $ArgumentList[0] -eq 'act') { throw 'connection closed' }
        & $ScriptBlock @ArgumentList
    }
    function New-FakeService([string]$Name, [string]$Status = 'Running', $Dependents = @(), [string]$StartType = 'Automatic') {
        $s = [pscustomobject]@{ Name = $Name; DisplayName = "$Name Service"; Status = $Status; StartType = $StartType; DependentServices = $Dependents; Id = $Fake.Pid++ }
        $s | Add-Member ScriptMethod Stop { $Fake.Order += "stop $($this.Name)"; if ($Fake.Mode -ne 'will-not-stop') { $this.Status = 'Stopped' } else { $this.Status = 'StopPending' } }
        $s | Add-Member ScriptMethod Start { $Fake.Order += "start $($this.Name)"; $Fake.Started = $true; if ($Fake.Mode -eq 'will-not-start') { throw 'Cannot start service' }; $this.Status = 'Running'; $this.Id = $Fake.Pid++ }
        $s
    }
    function Set-Fake([string]$Mode = '', $Services = @(New-FakeService MyApp), $Answers = @('YES')) {
        $Fake.Mode = $Mode; $Fake.Services = @($Services); $Fake.Answers = @($Answers); $Fake.Reached = @(); $Fake.Order = @(); $Fake.Started = $false
        Remove-Item -LiteralPath (Join-Path $tmp 'data') -Recurse -Force -ErrorAction SilentlyContinue
    }
    function Invoke-Agent([hashtable]$With) {
        if (-not $With.ContainsKey('Person')) { $With.Person = 'Tester' }
        if ($With.Action -notin 'List', 'Status' -and -not $With.ContainsKey('Reason')) { $With.Reason = 'test' }
        $global:LASTEXITCODE = 0
        try { $script:out = (& $agent @With 6>&1 | Out-String) } catch { $script:out = "THREW: $_"; $global:LASTEXITCODE = 9 }
        $script:code = $LASTEXITCODE
        $script:log = @(Get-ChildItem (Join-Path $tmp 'data') -Filter *.jsonl -Recurse -ErrorAction SilentlyContinue | Get-Content | ConvertFrom-Json)
        $script:events = @($script:log | ForEach-Object { $_.Event }) -join ' '
        $script:plans = @(Get-ChildItem (Join-Path (Join-Path $tmp 'data') 'planned') -ErrorAction SilentlyContinue | ForEach-Object { Get-Content $_.FullName -Raw | ConvertFrom-Json })
    }
    $restart = { @{ Action = 'Restart'; Service = 'MyApp'; Server = 'APP01' } }

    Set-Fake; Invoke-Agent (& $restart)
    Check 'restart works' $code 0
    Check 'restart order' ($Fake.Order -join ', ') 'stop MyApp, start MyApp'
    Check 'restart is logged' $events 'run-start approved action-start action run-end'
    Check 'restart is a healthy planned record' ($plans.Count -eq 1 -and $plans[0].Healthy -and $plans[0].End -ne '') $true

    Set-Fake -Answers 'yes'; Invoke-Agent (& $restart)
    Check 'lower-case yes changes nothing' ($Fake.Order.Count + $plans.Count) 0
    Check 'refusal is logged' $events 'run-start declined run-end'

    Set-Fake 'will-not-start'; Invoke-Agent (& $restart)
    Check 'failed start is reported' ($code -eq 1 -and $out -match 'NOT CONFIRMED') $true
    Check 'failed start is not healthy' $plans[0].Healthy $false
    Set-Fake 'will-not-stop'; Invoke-Agent (& $restart)
    Check 'hanging stop is reported, no start tried' ("$code " + ($Fake.Order -join ', ')) '1 stop MyApp'
    Set-Fake 'crash-loop'; Invoke-Agent (& $restart)
    Check 'crash loop is not healthy' ("$code " + $plans[0].Healthy) '1 False'
    Set-Fake 'dies-later'; Invoke-Agent (& $restart)
    Check 'dying after the start is not healthy' ("$code " + $plans[0].Healthy) '1 False'
    Set-Fake 'lost'; Invoke-Agent (& $restart)
    Check 'lost connection is not healthy' ("$code " + $plans[0].Healthy + ' ' + $log[3].After) '1 False unknown'
    Set-Fake 'unreachable'; Invoke-Agent (& $restart)
    Check 'unreachable: nothing approved or planned' "$code $($plans.Count) $events" '1 0 run-start action run-end'

    $helper = New-FakeService MyHelper; Set-Fake -Services (New-FakeService MyApp Running @($helper)), $helper; Invoke-Agent (& $restart)
    Check 'dependent service handled in order' ($Fake.Order -join ', ') 'stop MyHelper, stop MyApp, start MyApp, start MyHelper'
    Check 'dependent service gets a record' (@($plans | ForEach-Object { $_.Service } | Sort-Object) -join ' ') 'MyApp MyHelper'
    function Set-Colleague([string]$Service) {
        $dir = Join-Path (Join-Path $tmp 'data') 'planned'; [void](New-Item -ItemType Directory -Path $dir -Force)
        $u = [DateTime]::UtcNow; $f = 'yyyyMMdd-HHmmss'
        @{ Id = '1-a'; Server = 'APP01'; Service = $Service; Reason = 'x'; Person = 'Colleague'; RunId = 'r'; Start = $u.ToString($f)
            Deadline = $u.AddMinutes(5).ToString($f); End = ''; Healthy = $false } | ConvertTo-Json | Set-Content (Join-Path $dir '1-a.json')
    }
    Set-Fake; Set-Colleague MyApp; Invoke-Agent (& $restart)
    Check 'colleague restarting it: refused' "$code $($Fake.Order.Count) $events" '1 0 run-start approved skipped run-end'
    Check 'the refusal names them, with no alarm' ($out -match 'Colleague is already' -and $out -notmatch 'CHECK THE SERVER') $true
    Check 'log says it did not run' ($log[2].Detail -match 'did not run') $true
    $helper = New-FakeService MyHelper; Set-Fake -Services (New-FakeService MyApp Running @($helper)), $helper; Set-Colleague MyHelper; Invoke-Agent (& $restart)
    Check 'colleague restarting a dependent: refused, own record closed' "$code $($Fake.Order.Count) $(@($plans | Where-Object { -not $_.End }).Person)" '1 0 Colleague'
    $other = New-FakeService Unlisted; Set-Fake -Services (New-FakeService MyApp Running @($other)), $other; Invoke-Agent (& $restart)
    Check 'unlisted dependent blocks it' "$code $($Fake.Order.Count) $events" '1 0 run-start skipped run-end'
    Set-Fake -Services (New-FakeService MyApp Running @() 'Disabled'); Invoke-Agent (& $restart)
    Check 'disabled service is not stopped' "$code $($Fake.Order.Count)" '1 0'
    Set-Fake -Services (New-FakeService MyApp), (New-FakeService MSSQLSERVER); Invoke-Agent (& $restart)
    Check 'hidden database server is left alone' "$code $($Fake.Order.Count)" '1 0'

    Set-Fake; Invoke-Agent @{ Action = 'Stop'; Service = 'MyApp'; Server = 'APP01' }
    Check 'stop works, with no planned record' "$code $($plans.Count) $($Fake.Order)" '0 0 stop MyApp'
    Invoke-Agent @{ Action = 'Stop'; Service = 'MyApp'; Server = 'APP01' }
    Check 'stopping twice does nothing' "$code $($Fake.Order.Count)" '0 1'
    Set-Fake -Services (New-FakeService MyApp Stopped); Invoke-Agent @{ Action = 'Start'; Service = 'MyApp'; Server = 'APP01' }
    Check 'start works' "$code $($Fake.Order)" '0 start MyApp'

    Set-Fake; Invoke-Agent @{ Action = 'Restart'; Service = 'MyApp' }
    Check 'several servers need -AllServers' ($out -match 'AllServers' -and -not $Fake.Reached.Count) $true
    Set-Fake -Answers 'YES', 'YES', 'YES'; Invoke-Agent @{ Action = 'Restart'; Service = 'MyApp'; AllServers = $true }
    Check 'all servers, one approval each' "$code $(@($log | Where-Object Event -EQ approved).Count) $($Fake.Order.Count)" '0 3 6'
    Set-Fake -Answers 'YES', 'no', 'YES'; Invoke-Agent @{ Action = 'Restart'; Service = 'MyApp'; AllServers = $true }
    Check 'stops at the first no' ("$code " + ($out -match 'Not touched: MyApp on APP03') + " $($Fake.Order.Count)") '1 True 2'
    Set-Fake; Invoke-Agent @{ Action = 'Restart'; Service = 'Unknown'; Server = 'APP01' }
    Check 'unlisted service refused' ($code -eq 9 -and -not $Fake.Reached.Count) $true
    Set-Fake; Invoke-Agent @{ Action = 'Restart'; Service = 'WinRM'; Server = 'APP01' }
    Check 'WinRM refused' ($code -eq 9 -and -not $Fake.Reached.Count) $true
    Set-Fake; Invoke-Agent @{ Action = 'Status'; Service = 'MyApp'; Server = 'PRODDB1'; Platform = 'Windows' }
    Check 'DB server not contacted for status' "$code $($Fake.Reached.Count) $events" '1 0 run-start skipped run-end'
    Set-Fake; Invoke-Agent @{ Action = 'Status'; Service = 'MyApp' }
    Check 'status of every listed server' ("$code " + ($Fake.Reached -join ' ')) '0 APP01/inspect APP02/inspect APP03/inspect'

    foreach ($a in 'Start', 'Stop', 'Restart') {
        foreach ($m in $false, $true) {
            Set-Fake; Invoke-Agent @{ Action = $a; Service = 'TsApp'; Server = 'TS01.corp.local'; Manual = $m }
            Check "terminal server: $a refused, manual $m" ("$code $($Fake.Reached.Count) " + ($out -match 'terminal server')) '9 0 True'
        }
    }
    Set-Fake -Services (New-FakeService TsApp); Invoke-Agent @{ Action = 'Status'; Service = 'TsApp' }
    Check 'terminal server: status allowed' $code 0
    Set-Fake -Services (New-FakeService OnlyTwo); Invoke-Agent @{ Action = 'Restart'; Service = 'OnlyTwo' }
    Check 'service on one server of a group' "$code $($Fake.Reached -join ' ')" '0 APP02/inspect APP02/act'
    Set-Fake; Invoke-Agent @{ Action = 'Restart'; Service = 'OnlyTwo'; Server = 'APP01' }
    Check 'same service refused on the others' "$code $($Fake.Reached.Count)" '9 0'

    Set-Fake -Answers 'YES', 'RUNNING'; Invoke-Agent @{ Action = 'Restart'; Service = 'MyApp'; Server = 'APP01'; Manual = $true }
    Check 'manual restart is recorded, nothing contacted' "$code $($plans[0].Healthy) $($Fake.Reached.Count)" '0 True 0'
    Set-Fake -Answers 'YES', ''; Invoke-Agent @{ Action = 'Restart'; Service = 'MyApp'; Server = 'APP01'; Manual = $true }
    Check 'manual restart not confirmed' "$code $($plans[0].Healthy)" '1 False'

    # ---- A made-up ssh. The Linux script itself is not run here.
    function global:ssh {
        $Fake.SshInput = @($input) -join "`n"; $Fake.Order += $args[-1]
        $global:LASTEXITCODE = $Fake.SshCode
        if ($Fake.SshCode) { return }
        'Welcome banner'; 'OPS|name|orders.service'; 'OPS|state|active/running'; 'OPS|startup|enabled'
        if ($args[-1] -match ' act ') { 'OPS|result|ok' }
    }
    $linux = { @{ Action = 'Restart'; Service = 'orders'; Server = 'LNX01'; UserName = 'ops' } }
    Set-Fake; Invoke-Agent (& $linux)
    Check 'Linux restart' "$code $($plans[0].Healthy) $($Fake.Order[1])" "0 True bash -s -- act restart 'orders' 2 ''"
    Check 'account is logged' $log[0].TargetAccount 'ops'
    Set-Fake -Answers (ConvertTo-SecureString 'S3cret pw' -AsPlainText -Force), 'YES'
    $w = & $linux; $w.AskSudoPassword = $true; Invoke-Agent $w
    Check 'sudo password is sent last, on standard input' ($Fake.SshInput -match '(?s)main "\$@"; exit \$\?\r?\nS3cret pw$') $true
    $everything = @(Get-ChildItem (Join-Path $tmp 'data') -File -Recurse | Get-Content -Raw) -join ''
    Check 'sudo password is nowhere else' (($everything + $out + $Fake.Order) -match 'S3cret') $false
    $Fake.SshCode = 255; Set-Fake; Invoke-Agent (& $linux)
    Check 'ssh failure changes nothing' "$code $($plans.Count)" '1 0'
} finally {
    foreach ($f in $fakes) { Remove-Item "function:global:$f" -ErrorAction SilentlyContinue }
    Remove-Variable Fake -Scope Global -ErrorAction SilentlyContinue
    Remove-Module OpsShared -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $tmp -Recurse -Force
}
if ($script:failed) { "$($script:failed) FAILED"; exit 1 } else { 'All passed' }
