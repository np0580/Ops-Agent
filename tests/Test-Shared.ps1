# Checks shared\OpsShared.psm1 in a temporary copy. Connects to no server.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Path $PSScriptRoot -Parent
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('ops-test-' + [Guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $tmp)
$script:failed = 0
function Check([string]$Name, $Got, $Want) {
    if ($Got -eq $Want) { "ok    $Name" } else { $script:failed++; "FAIL  $Name (got '$Got', wanted '$Want')" }
}
try {
    foreach ($d in 'config', 'shared') { Copy-Item -LiteralPath (Join-Path $root $d) -Destination $tmp -Recurse }
    $me = [Net.Dns]::GetHostName()
    "@{ NeverTouch = @('$me'); DataFolder = ''; People = @('Nil', 'Dana'); GraceMinutes = 5 }" | Set-Content (Join-Path (Join-Path $tmp 'config') 'settings.psd1')
    Import-Module (Join-Path (Join-Path $tmp 'shared') 'OpsShared.psm1') -Force

    Check 'DB name refused' ([bool]((Get-OpsSkipReason 'PRODDB01') -match 'DB')) $true
    Check 'lower-case db refused' ([bool]((Get-OpsSkipReason 'lnxdb2.corp.local') -match 'DB')) $true
    Check 'IP address refused' ([bool]((Get-OpsSkipReason '10.0.0.5') -match 'IP')) $true
    Check 'odd characters refused' ([bool]((Get-OpsSkipReason 'APP01;x') -match 'valid')) $true
    Check 'never-touch list used' ([bool]((Get-OpsSkipReason $me) -match 'never-touch')) $true
    Check 'localhost allowed or listed' (-not ((Get-OpsSkipReason 'localhost') -match 'DNS')) $true

    function global:Read-Host { $global:OpsAnswer }
    $global:OpsAnswer = ''; $threw = $false; try { [void](Start-OpsRun -Agent test) } catch { $threw = $true }
    Check 'no name, no run' $threw $true
    $global:OpsAnswer = 'Stranger'; $threw = $false; try { [void](Start-OpsRun -Agent test) } catch { $threw = $true }
    Check 'unknown name, no run' $threw $true
    $global:OpsAnswer = 'nil'; $run = Start-OpsRun -Agent test -Ticket INC1 -Reason 'patch' -TargetAccount 'corp\svc'
    Check 'name taken from the prompt' $run.Person 'Nil'
    $global:OpsAnswer = 'YES'; Check 'YES approves' (Confirm-OpsAction $run APP01 'Restart' 'MyApp') $true
    $global:OpsAnswer = 'yes'; Check 'lower-case yes cancels' (Confirm-OpsAction $run APP01 'Restart' 'MyApp') $false
    $global:OpsAnswer = ''; Check 'empty answer cancels' (Confirm-OpsAction $run APP01 'Restart' 'MyApp') $false

    function Verdict($Server, $Service, $Time) { (Test-OpsPlannedAlert $Server $Service $Time).Verdict }
    $t = Get-Date
    Check 'no record' (Verdict APP01 MyApp $t) 'INVESTIGATE'
    $id = Start-OpsPlannedWork -Run $run -Server APP01 -Service MyApp -Reason 'test'
    $t = (Get-Date).AddSeconds(1)
    Check 'restart running' (Verdict APP01 MyApp $t) 'WAIT'
    Complete-OpsPlannedWork $id $true
    Check 'came back' (Verdict APP01 MyApp $t) 'EXPECTED'
    Check 'full name matches' (Verdict app01.corp.local myapp $t) 'EXPECTED'
    Check 'other service' (Verdict APP01 Other $t) 'INVESTIGATE'
    Check 'other server' (Verdict APP011 MyApp $t) 'INVESTIGATE'
    Check 'before the restart' (Verdict APP01 MyApp $t.AddMinutes(-3)) 'INVESTIGATE'
    Check 'long after the restart' (Verdict APP01 MyApp $t.AddMinutes(20)) 'INVESTIGATE'
    $threw = $false; try { Complete-OpsPlannedWork $id $true } catch { $threw = $true }
    Check 'cannot close twice' $threw $true
    Start-Sleep -Seconds 2
    $id = Start-OpsPlannedWork -Run $run -Server APP01 -Service MyApp -Reason 'second'
    Complete-OpsPlannedWork $id $false
    Check 'did not come back' (Verdict APP01 MyApp (Get-Date).AddSeconds(1)) 'INVESTIGATE'
    $id = Start-OpsPlannedWork -Run $run -Server APP02 -Service MyApp -Reason 'abandoned'
    $threw = ''; try { [void](Start-OpsPlannedWork -Run $run -Server app02.corp.local -Service myapp -Reason 'clash') } catch { $threw = "$_" }
    Check 'same restart twice at once refused' ($threw -match 'already restarting') $true
    Check 'refused restart leaves no record' @(Get-ChildItem (Join-Path (Join-Path $tmp 'data') 'planned')).Count 3
    $file = Join-Path (Join-Path (Join-Path $tmp 'data') 'planned') "$id.json"
    $w = Get-Content $file -Raw | ConvertFrom-Json
    $w.Start = [DateTime]::UtcNow.AddMinutes(-30).ToString('yyyyMMdd-HHmmss')
    $w.Deadline = [DateTime]::UtcNow.AddMinutes(-20).ToString('yyyyMMdd-HHmmss')
    $w | ConvertTo-Json | Set-Content $file
    Check 'never finished' (Verdict APP02 MyApp (Get-Date).AddMinutes(-25)) 'INVESTIGATE'

    Write-OpsLog -Run $run -Event action-start -Server APP01 -Action restart -Target MyApp -Before Running
    Write-OpsLog -Run $run -Event action -Server APP01 -Action restart -Target MyApp -Before Running -After Running -Result ok -Items 'one' -Detail "a, `"b`"`nnew line"
    Write-OpsLog -Run $run -Event skipped -Server PRODDB01 -Detail 'has DB'
    Complete-OpsRun $run ok
    $threw = $false; try { Write-OpsLog -Run $run -Event action } catch { $threw = $true }
    Check 'nothing added after the end' $threw $true
    $all = @(Get-OpsActivity -RunId $run.RunId)
    Check 'whole run traced' (($all | ForEach-Object { $_.Event }) -join ' ') 'run-start approved declined declined action-start action skipped run-end'
    Check 'numbered in order' (($all | ForEach-Object { $_.Seq }) -join '') '12345678'
    Check 'who and ticket on every line' @($all | Where-Object { $_.Person -eq 'Nil' -and $_.Ticket -eq 'INC1' -and $_.Reason -eq 'patch' -and $_.Account -and $_.TerminalServer }).Count 8
    Check 'approved items kept' ($all[1].Items -join ',') 'MyApp'
    Check 'one item is still a list' ([IO.File]::ReadAllText($run.File) -match '"Items":\["one"\]') $true
    Check 'no items is an empty list' ([IO.File]::ReadAllText($run.File) -match '"Items":\[\]') $true
    Check 'text survives' $all[5].Detail "a, `"b`"`nnew line"
    Check 'time format' ([IO.File]::ReadAllText($run.File) -match '"TimeUtc":"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ"') $true
    Check 'filter by server' @(Get-OpsActivity -Server app01.corp.local).Count 5
    Check 'filter by person' @(Get-OpsActivity -Person Dana).Count 0
    $run2 = Start-OpsRun -Agent test -Person Dana
    $open = New-Object IO.FileStream($run2.File, [IO.FileMode]::Open, [IO.FileAccess]::Write, [IO.FileShare]'ReadWrite')
    Check 'history readable while being written' @(Get-OpsActivity -Person Dana).Count 1
    $open.Dispose()
    Remove-Item -LiteralPath (Split-Path $run2.File) -Recurse -Force
    $threw = $false; try { [void](Confirm-OpsAction $run2 APP01 'Restart' 'MyApp') } catch { $threw = $true }
    Check 'no log, no approval' $threw $true

    # Versions: made from the temporary copy, never from the real package.
    Check 'no release yet' (Get-OpsPackageState).FileCheck 'not released'
    [void](New-Item -ItemType Directory -Path (Join-Path $tmp 'tools'))
    Copy-Item -LiteralPath (Join-Path (Join-Path $root 'tools') 'New-Release.ps1') -Destination (Join-Path $tmp 'tools')
    $release = Join-Path (Join-Path $tmp 'tools') 'New-Release.ps1'
    [void](& $release -Version 1.0 -By Nil)
    $first = Get-OpsPackageState
    Check 'fresh release matches' $first.FileCheck 'ok'
    Check 'version has a fingerprint' ($first.Version -match '^1\.0 [0-9a-f]{12}$') $true
    $r3 = Start-OpsRun -Agent test -Person Dana
    $e3 = @(Get-OpsActivity -RunId $r3.RunId)[0]
    Check 'version is in the log' "$($e3.Version)|$($e3.FileCheck)" "$($first.Version)|ok"
    Check 'settings used are kept' (Test-Path (Join-Path (Join-Path (Join-Path $tmp 'data') 'config-used') $e3.ConfigId)) $true
    '# note' | Add-Content (Join-Path (Join-Path $tmp 'config') 'services.csv')
    $s3 = Get-OpsPackageState
    Check 'changed settings are not a changed package' $s3.FileCheck 'ok'
    Check 'changed settings are noticed' ($s3.ConfigId -ne $first.ConfigId) $true
    'x' | Set-Content (Join-Path (Join-Path $tmp 'shared') 'extra.ps1')
    Check 'added file is noticed' (Get-OpsPackageState).FileCheck 'changed: shared\extra.ps1 (added)'
    Rename-Item (Join-Path (Join-Path $tmp 'shared') 'extra.ps1') 'extra.zip'
    '# changed' | Add-Content $release
    Check 'edited file is noticed' (Get-OpsPackageState).FileCheck 'changed: tools\new-release.ps1'
    $threw = $false; try { [void](& $release -Version 1.0 -By Nil) } catch { $threw = $true }
    Check 'a version number cannot be reused' $threw $true
    Remove-Item -LiteralPath $release
    Check 'missing file is noticed' (Get-OpsPackageState).FileCheck 'changed: tools\new-release.ps1 (missing)'
    Copy-Item -LiteralPath (Join-Path (Join-Path $root 'config') 'services.csv') -Destination (Join-Path $tmp 'config') -Force

    # Several people at once, each in their own process, in one history folder.
    $nas = Join-Path $tmp 'nas'; $wrong = Join-Path $tmp 'typo'
    [void](New-Item -ItemType Directory -Path $nas)
    $psd = Join-Path (Join-Path $tmp 'config') 'settings.psd1'
    $module = Join-Path (Join-Path $tmp 'shared') 'OpsShared.psm1'
    "@{ NeverTouch = @(); DataFolder = '$nas'; People = @(); GraceMinutes = 5 }" | Set-Content $psd
    $jobs = 1..6 | ForEach-Object {
        Start-Job -ArgumentList $module, "P$_" -ScriptBlock {
            param($Module, $Who)
            Import-Module $Module
            $r = Start-OpsRun -Agent test -Person $Who
            foreach ($i in 1..40) { Write-OpsLog -Run $r -Event action -Server APP01 -Action status -Result ok; if ($i % 10 -eq 0) { [void](Get-OpsActivity) } }
            Complete-OpsRun $r ok
        }
    }
    [void]($jobs | Wait-Job -Timeout 90)
    Check 'six people at once, no errors' @($jobs | Where-Object { $_.State -ne 'Completed' -or $_.ChildJobs[0].Error.Count }).Count 0
    $jobs | Remove-Job -Force
    Import-Module $module -Force
    Check 'six people at once, every line kept' @(Get-OpsActivity).Count (6 * 42)
    "@{ NeverTouch = @(); DataFolder = '$wrong'; People = @(); GraceMinutes = 5 }" | Set-Content $psd
    Import-Module $module -Force
    $threw = $false; try { [void](Start-OpsRun -Agent test -Person P1) } catch { $threw = $true }
    Check 'missing history folder stops the run' ($threw -and -not (Test-Path $wrong)) $true

    function Ai([string]$Block) {
        "@{ NeverTouch = @(); DataFolder = ''; People = @(); GraceMinutes = 5; $Block }" | Set-Content $psd
        Import-Module $module -Force
        $a = Get-OpsAiSetting -WarningAction SilentlyContinue
        if ($a) { "$($a.Address) $($a.Model) $($a.SignIn)" } else { 'off' }
    }
    Check 'AI missing from an older settings file' (Ai '') 'off'
    Check 'AI switched off' (Ai "Ai = @{ Enabled = `$false; Address = 'https://ai.local'; Model = 'm'; SignIn = 'None' }") 'off'
    Check 'AI switched on' (Ai "Ai = @{ Enabled = `$true; Address = 'https://ai.local/v1/'; Model = 'm'; SignIn = 'Windows' }") 'https://ai.local/v1 m Windows'
    Check 'AI text instead of true stays off' (Ai "Ai = @{ Enabled = 'false'; Address = 'https://ai.local'; Model = 'm'; SignIn = 'None' }") 'off'
    Check 'AI without https stays off' (Ai "Ai = @{ Enabled = `$true; Address = 'http://ai.local'; Model = 'm'; SignIn = 'None' }") 'off'
    Check 'AI key in the address stays off' (Ai "Ai = @{ Enabled = `$true; Address = 'https://ai.local/?key=1'; Model = 'm'; SignIn = 'None' }") 'off'
    Check 'AI key in the file stays off' (Ai "Ai = @{ Enabled = `$true; Address = 'https://ai.local'; Model = 'm'; SignIn = 'None'; Key = 'x' }") 'off'
    Check 'AI without a model stays off' (Ai "Ai = @{ Enabled = `$true; Address = 'https://ai.local' }") 'off'
    Copy-Item -LiteralPath (Join-Path (Join-Path $root 'config') 'settings.psd1') -Destination $psd -Force
    Import-Module $module -Force
    [void](Get-OpsAiSetting -WarningVariable said -WarningAction SilentlyContinue)
    Check 'the AI setting in this package has no mistake' @($said).Count 0

    $cfg = Join-Path $tmp 'config'
    function Services([string[]]$Lines) {
        @('App,Service,Platform,Servers,MaxRestartMinutes,Notes') + $Lines | Set-Content (Join-Path $cfg 'services.csv')
        try { (@(Get-OpsServiceTarget) | ForEach-Object { "$($_.Service)@$($_.Server)" }) -join ' ' } catch { 'STOPPED' }
    }
    Check 'shipped list is empty and valid' @(Get-OpsServiceTarget).Count 0
    'Group,Servers', 'WEB,APP01;APP02' | Set-Content (Join-Path $cfg 'server-groups.csv')
    Check 'one server' (Services 'Pay,PaySvc,Windows,APP09,5,') 'PaySvc@APP09'
    Check 'list and group together' (Services 'Pay,PaySvc,Windows,@WEB; APP09,5,') 'PaySvc@APP01 PaySvc@APP02 PaySvc@APP09'
    Check 'filter by service and server' @(Get-OpsServiceTarget -Service paysvc -Server app02.corp.local).Count 1
    Check 'unknown group stops' (Services 'Pay,PaySvc,Windows,@WBE,5,') 'STOPPED'
    Check 'DB server stops' (Services 'Pay,PaySvc,Windows,PAYDB1,5,') 'STOPPED'
    Check 'duplicate stops' (Services 'Pay,PaySvc,Windows,@WEB;APP01,5,') 'STOPPED'
    Check 'bad platform stops' (Services 'Pay,PaySvc,Win,APP01,5,') 'STOPPED'
    Check 'wildcard service stops' (Services 'Pay,Pay*,Windows,APP01,5,') 'STOPPED'
    Check 'missing minutes stops' (Services 'Pay,PaySvc,Windows,APP01,,') 'STOPPED'
} finally {
    Remove-Item function:global:Read-Host -ErrorAction SilentlyContinue
    Remove-Variable OpsAnswer -Scope Global -ErrorAction SilentlyContinue
    Remove-Module OpsShared -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $tmp -Recurse -Force
}
if ($script:failed) { "$($script:failed) FAILED"; exit 1 } else { 'All passed' }
