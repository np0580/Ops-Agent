# DemoFiles.ps1 - made-up files for the demo and the tests.

function New-DemoFolder {
    $top = Join-Path ([IO.Path]::GetTempPath()) ('ops-disk-demo-' + [Guid]::NewGuid().ToString('N'))
    # Folder, name, KB, days old
    $files = @(
        @('Windows/Temp', 'setup-old.tmp', 3000, 20), @('Windows/Temp', 'today.tmp', 200, 0), @('Windows/Temp/install', 'package.cab', 900, 45),
        @('Windows/Temp', 'customer.bak', 500, 200),
        @('inetpub/logs/LogFiles/W3SVC1', 'u_ex_old1.log', 1500, 40), @('inetpub/logs/LogFiles/W3SVC1', 'u_ex_old2.log', 1200, 16),
        @('inetpub/logs/LogFiles/W3SVC1', 'u_ex_recent.log', 800, 3),
        @('Windows/Minidump', 'crash.dmp', 256, 60), @('Data/App', 'orders.dat', 700, 300)
    )
    foreach ($f in $files) {
        $dir = $top
        foreach ($x in ($f[0] -split '/')) { $dir = Join-Path $dir $x }
        [void][IO.Directory]::CreateDirectory($dir)
        $path = Join-Path $dir $f[1]
        [IO.File]::WriteAllBytes($path, (New-Object byte[] ($f[2] * 1KB)))
        $when = (Get-Date).AddDays(-$f[3]).AddMinutes(-5)
        [IO.File]::SetCreationTime($path, $when)
        [IO.File]::SetLastWriteTime($path, $when)
    }
    (Get-Item -LiteralPath $top).FullName
}

function Show-DemoFolder([string]$Path) {
    foreach ($f in @(Get-ChildItem -LiteralPath $Path -Recurse -File | Sort-Object FullName)) {
        Write-Host ('  {0,10}  {1}  {2}' -f (Format-Size $f.Length), $f.LastWriteTime.ToString('yyyy-MM-dd'), $f.FullName.Substring($Path.Length + 1))
    }
}

function Remove-DemoFolder([string]$Path) {
    if ((Split-Path $Path -Leaf) -match '^ops-disk-demo-[0-9a-f]{32}$') { Remove-Item -LiteralPath $Path -Recurse -Force }
}
