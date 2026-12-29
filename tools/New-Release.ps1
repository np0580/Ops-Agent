<#
.SYNOPSIS
  Marks the package as it is now as an approved release. Only for the person who
  looks after the package, after a change was reviewed or the scripts were signed.

.DESCRIPTION
  Runs the tests, then writes release.json with a fingerprint of every file.
  From then on every run records this version and whether a file was changed.

.EXAMPLE
  .\tools\New-Release.ps1 -Version 1.1 -By Nil
#>
param(
    [Parameter(Mandatory)][ValidatePattern('^[0-9]+(\.[0-9]+)+(-[a-z0-9]+)?$')][string]$Version,
    [Parameter(Mandatory)][string]$By
)
$ErrorActionPreference = 'Stop'
$package = Split-Path -Path $PSScriptRoot -Parent
$file = Join-Path $package 'release.json'
Import-Module (Join-Path (Join-Path $package 'shared') 'OpsShared.psm1')

if (Test-Path -LiteralPath $file) {
    $old = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json
    if ($old.Version -eq $Version) { throw "Version $Version already exists. Use a new number, so the log stays clear." }
}
$tests = Join-Path $package 'tests'
if (Test-Path -LiteralPath $tests) {
    $engine = (Get-Process -Id $PID).Path
    foreach ($t in @(Get-ChildItem -LiteralPath $tests -Filter 'Test-*.ps1')) {
        "Running $($t.Name)"
        $out = @(& $engine -NoProfile -File $t.FullName)
        if ($LASTEXITCODE) { $out | Where-Object { $_ -match '^FAIL' }; throw "$($t.Name) failed, so no release was made." }
    }
}
[ordered]@{
    Version = $Version; Released = [DateTime]::UtcNow.ToString('yyyy-MM-dd HH:mm') + ' UTC'; By = $By; Files = @(Get-OpsFileList)
} | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $file -Encoding UTF8
$state = Get-OpsPackageState
"Release $($state.Version) made. File check: $($state.FileCheck)."
'Write the version and fingerprint down outside the package, for example in the approval ticket.'
