[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$projectRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$testRoot = [System.IO.Path]::GetFullPath(
    (Join-Path $projectRoot ('build\windows-package-test-{0}' -f [Guid]::NewGuid().ToString('N')))
)
$buildPrefix = [System.IO.Path]::GetFullPath((Join-Path $projectRoot 'build')).TrimEnd('\', '/') +
    [System.IO.Path]::DirectorySeparatorChar
if (-not $testRoot.StartsWith($buildPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
    throw 'Windows package test directory escaped build/.'
}

$head = (& git -C $projectRoot rev-parse HEAD).Trim()
$versionLine = Select-String -LiteralPath (Join-Path $projectRoot 'pubspec.yaml') `
    -Pattern '^version:\s*(\S+)\s*$' | Select-Object -First 1
if ($null -eq $versionLine) {
    throw 'Unable to read the version from pubspec.yaml.'
}
$version = $versionLine.Matches[0].Groups[1].Value
$publicVersion = ($version -split '\+', 2)[0]

try {
    New-Item -ItemType Directory -Path $testRoot | Out-Null
    $archive = Join-Path $testRoot "Zeluna-v$publicVersion-Windows.zip"
    . (Join-Path $projectRoot 'tool\windows_release_archive.ps1')
    New-ZelunaWindowsReleaseArchive `
        -ProjectRoot $projectRoot `
        -ReleaseSource (Join-Path $projectRoot 'build\windows\x64\runner\Release') `
        -StagingDirectory (Join-Path $testRoot 'staging') `
        -ArchivePath $archive `
        -Version $version `
        -Commit $head `
        -CiRunId 'windows-package-content-test'

    $expanded = Join-Path $testRoot 'expanded'
    Expand-Archive -LiteralPath $archive -DestinationPath $expanded
    foreach ($relative in @(
        'Zeluna.exe',
        'flutter_windows.dll',
        'jsf.dll',
        'libwinpthread-1.dll',
        'data\licenses\winpthreads\COPYING',
        'data\app.so',
        'LICENSE',
        'THIRD_PARTY_NOTICES.md',
        'Zeluna-release-metadata.json'
    )) {
        if (-not (Test-Path -LiteralPath (Join-Path $expanded $relative) -PathType Leaf)) {
            throw "Windows release package is missing: $relative"
        }
    }
    if (@(Get-ChildItem -LiteralPath $expanded -Recurse -Force -Directory -Filter '*.WebView2').Count -gt 0) {
        throw 'Windows release package must not embed mutable WebView2 user data.'
    }
    $metadata = Get-Content -LiteralPath (
        Join-Path $expanded 'Zeluna-release-metadata.json'
    ) -Raw | ConvertFrom-Json
    if ($metadata.version -ne $version -or $metadata.commit -ne $head) {
        throw 'Windows release metadata does not match version and HEAD.'
    }
    $installer = Join-Path $testRoot "Zeluna-v$publicVersion-Windows.exe"
    & (Join-Path $projectRoot 'tool\build_windows_installer.ps1') `
        -PayloadPath $archive `
        -InstallerPath $installer `
        -Version $version `
        -Commit $head `
        -BuildDirectory (Join-Path $testRoot 'installer-build')
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $installer -PathType Leaf)) {
        throw 'Windows installer build failed.'
    }
    . (Join-Path $projectRoot 'tool\windows_release_archive.ps1')
    $receipt = Read-ZelunaWindowsInstallerReceipt `
        $installer `
        "$installer.build.json" `
        $head `
        $version
    if ($receipt.target_platform -ne 'windows-x64' -or $receipt.architecture -ne 'x64') {
        throw 'Windows installer receipt is missing x64 provenance.'
    }
    $pair = @(Get-Item -LiteralPath $archive,$installer)
    Assert-ZelunaWindowsPair $pair $version $head 'windows-package-content-test'
    foreach ($bad in @('other-run','missing-zip')) {
        try {
            if ($bad -eq 'other-run') { Assert-ZelunaWindowsPair $pair $version $head $bad }
            else { Assert-ZelunaWindowsPair @($pair[1]) $version $head 'windows-package-content-test' }
            throw 'Invalid pair was accepted.'
        } catch {
            if ($_.Exception.Message -notmatch 'provenance mismatch|compatibility ZIP') { throw }
        }
    }
    # Exercise the same no-argument launch used by Explorer and the updater.
    $ui = Start-Process -FilePath $installer -PassThru
    try {
        for ($i = 0; $i -lt 150 -and !$ui.HasExited; $i++) {
            $ui.Refresh()
            if ($ui.MainWindowTitle -eq 'Zeluna 安装器') { break }
            Start-Sleep -Milliseconds 200
        }
        if ($ui.HasExited -or $ui.MainWindowTitle -ne 'Zeluna 安装器') { throw 'Installer UI missing.' }
    } finally {
        if (!$ui.HasExited) { $null = $ui.CloseMainWindow() }
    }
    if (!$ui.WaitForExit(10000) -or $ui.ExitCode -ne 0) { throw 'Installer cancel failed.' }
    $testExe = Join-Path $testRoot 'isolated-test.exe'
    & "$projectRoot\tool\build_windows_installer.ps1" -PayloadPath $archive -InstallerPath $testExe -Version $version -Commit $head -TestBuild
    $target = Join-Path $testRoot 'installed'
    foreach ($pass in 1,2) {
        $run = Start-Process -FilePath $testExe -ArgumentList "/test-install `"$target`"" -PassThru -Wait -WindowStyle Hidden
        if ($run.ExitCode -ne 0) { throw "Flutter payload installation failed on pass $pass." }
        foreach ($file in Get-ChildItem -LiteralPath $expanded -File -Recurse) {
            $installed = Join-Path $target $file.FullName.Substring($expanded.Length + 1)
            if ((Get-FileHash -LiteralPath $installed).Hash -ne (Get-FileHash -LiteralPath $file.FullName).Hash) {
                throw "Installed payload mismatch: $installed"
            }
        }
    }
    Write-Output 'Windows release package content checks passed.'
}
finally {
    Write-Output "Isolated package directory: $testRoot"
}
