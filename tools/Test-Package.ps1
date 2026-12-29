<#
.SYNOPSIS
  For a reviewer: shows which version this is and whether any file was changed.
  Reads only.
#>
$ErrorActionPreference = 'Stop'
$package = Split-Path -Path $PSScriptRoot -Parent
Import-Module (Join-Path (Join-Path $package 'shared') 'OpsShared.psm1')
$state = Get-OpsPackageState
"Version:     $($state.Version)"
"Released:    $($state.Released) by $($state.By)"
"Settings:    $($state.ConfigId)"
"File check:  $($state.FileCheck)"
''
if ($state.FileCheck -eq 'ok') {
    'Compare the version and fingerprint above with the ones in the approval ticket.'
    exit 0
}
'NOT THE APPROVED PACKAGE. Do not use it until the difference is explained.'
exit 1
