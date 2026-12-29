[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$projectRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$testRoot = [System.IO.Path]::GetFullPath(
    (Join-Path $projectRoot ('build\windows-installer-test-{0}' -f [Guid]::NewGuid().ToString('N')))
)
$buildPrefix = [System.IO.Path]::GetFullPath((Join-Path $projectRoot 'build')).TrimEnd('\', '/') +
    [System.IO.Path]::DirectorySeparatorChar
if (-not $testRoot.StartsWith($buildPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
    throw 'Windows installer test directory escaped build/.'
}

function Write-Payload(
    [string]$Root,
    [string]$Version,
    [string]$Commit,
    [string]$ExecutableText
) {
    New-Item -ItemType Directory -Path (Join-Path $Root 'data') -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $Root 'Zeluna.exe'), $ExecutableText)
    [System.IO.File]::WriteAllText((Join-Path $Root 'flutter_windows.dll'), 'flutter fixture')
    [System.IO.File]::WriteAllText((Join-Path $Root 'data\app.so'), 'app fixture')
    $metadata = [ordered]@{
        schema = 'zeluna-windows-package-v1'
        product = 'Zeluna'
        version = $Version
        commit = $Commit
        ci_run_id = 'windows-installer-test'
        built_utc = [DateTime]::UtcNow.ToString('o')
    }
    [System.IO.File]::WriteAllText(
        (Join-Path $Root 'Zeluna-release-metadata.json'),
        (($metadata | ConvertTo-Json -Depth 4) + [Environment]::NewLine),
        [System.Text.UTF8Encoding]::new($false)
    )
}

function New-PayloadArchive([string]$Root, [string]$Path) {
    Compress-Archive -Path (Join-Path $Root '*') -DestinationPath $Path -CompressionLevel Optimal
}

function Invoke-Installer([string]$Path, [string[]]$Arguments, [string]$WorkingDirectory = $testRoot) {
    $quoted = foreach ($arg in $Arguments) { '"{0}"' -f $arg }
    $process = Start-Process -FilePath $Path -ArgumentList $quoted -WorkingDirectory $WorkingDirectory -WindowStyle Hidden -PassThru -Wait
    return $process.ExitCode
}

try {
    New-Item -ItemType Directory -Path $testRoot | Out-Null
    $head = (& git -C $projectRoot rev-parse HEAD).Trim()
    $versionOne = '9.8.7+100'
    $versionTwo = '9.8.8+101'

    $payloadOneRoot = Join-Path $testRoot 'payload-one'
    $payloadOne = Join-Path $testRoot 'payload-one.zip'
    Write-Payload $payloadOneRoot $versionOne $head 'version-one'
    New-PayloadArchive $payloadOneRoot $payloadOne
    $installerOne = Join-Path $testRoot 'Zeluna-v9.8.7-Windows.exe'
    & (Join-Path $projectRoot 'tool\build_windows_installer.ps1') `
        -TestBuild -PayloadPath $payloadOne `
        -InstallerPath $installerOne `
        -Version $versionOne `
        -Commit $head `
        -BuildDirectory (Join-Path $testRoot 'compiler-one')
    if ($LASTEXITCODE -ne 0) { throw 'First installer build failed.' }
    if ((Invoke-Installer $installerOne @('/test-verify')) -ne 0) {
        throw 'First installer embedded-payload verification failed.'
    }

    $target = Join-Path $testRoot 'Zeluna 测试'
    # The wait-pid contract is parsed before any UI is shown and must reject
    # non-positive or non-numeric values without touching the host install.
    foreach ($badPid in @('0', 'not-a-pid', "$PID")) {
        if ((Invoke-Installer $installerOne @('/test-install', $target, '/wait-pid', $badPid)) -ne 1 -or
            (Test-Path -LiteralPath $target)) {
            throw 'Invalid or unrelated wait-pid was accepted.'
        }
    }
    # A pre-created empty directory is a common first-install choice and must
    # not leave a rollback directory with no marker after activation.
    New-Item -ItemType Directory -Path $target | Out-Null
    if ((Invoke-Installer $installerOne @('/test-install', $target) -WorkingDirectory $target) -ne 0) {
        throw 'Isolated first install failed.'
    }
    if (@(Get-ChildItem -LiteralPath $testRoot -Directory -Filter 'Zeluna 测试.rollback-*').Count -ne 0) {
        throw 'First install in an empty directory left an orphan rollback directory.'
    }
    if (-not (Test-Path -LiteralPath (Join-Path $target 'Zeluna-installation.json') -PathType Leaf)) {
        throw 'First install marker is missing.'
    }

    $webViewData = Join-Path $target 'Zeluna.exe.WebView2\Default'
    New-Item -ItemType Directory -Path $webViewData -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $webViewData 'History'), 'user-data-sentinel')

    $payloadTwoRoot = Join-Path $testRoot 'payload-two'
    $payloadTwo = Join-Path $testRoot 'payload-two.zip'
    Write-Payload $payloadTwoRoot $versionTwo $head 'version-two'
    New-PayloadArchive $payloadTwoRoot $payloadTwo
    $installerTwo = Join-Path $testRoot 'Zeluna-v9.8.8-Windows.exe'
    & (Join-Path $projectRoot 'tool\build_windows_installer.ps1') `
        -TestBuild -PayloadPath $payloadTwo `
        -InstallerPath $installerTwo `
        -Version $versionTwo `
        -Commit $head `
        -BuildDirectory (Join-Path $testRoot 'compiler-two')
    if ($LASTEXITCODE -ne 0) { throw 'Second installer build failed.' }
    # A real external lock must still stop activation without losing data.
    $previousDirectory = [Environment]::CurrentDirectory
    try {
        [Environment]::CurrentDirectory = $target
        if ((Invoke-Installer $installerTwo @('/test-install', $target)) -ne 1 -or
            (Get-Content "$target\Zeluna.exe" -Raw) -ne 'version-one' -or
            (Get-Content "$webViewData\History" -Raw) -ne 'user-data-sentinel') {
            throw 'External directory lock did not preserve the original installation.'
        }
    }
    finally {
        [Environment]::CurrentDirectory = $previousDirectory
    }
    if ((Invoke-Installer $installerTwo @('/test-failure', $target)) -ne 1 -or
        (Get-Content "$target\Zeluna.exe" -Raw) -ne 'version-one' -or
        (Get-Content "$webViewData\History" -Raw) -ne 'user-data-sentinel') {
        throw 'Failure during activation did not restore original files and data.'
    }
    # Older clients started by a shortcut pass their own install directory
    # to the installer as its working directory, even after the client exits.
    if ((Invoke-Installer $installerTwo @('/test-install', $target) -WorkingDirectory $target) -ne 0) {
        throw 'Upgrade from the installed application working directory failed.'
    }
    if ((Get-Content -LiteralPath (Join-Path $target 'Zeluna.exe') -Raw) -ne 'version-two') {
        throw 'Upgrade did not replace the program files.'
    }
    if ((Get-Content -LiteralPath (Join-Path $target 'Zeluna.exe.WebView2\Default\History') -Raw) -ne 'user-data-sentinel') {
        throw 'Upgrade did not preserve WebView2 user data.'
    }
    if (@(Get-ChildItem -LiteralPath $testRoot -Directory -Filter 'Zeluna 测试.rollback-*').Count -ne 1) {
        throw 'Upgrade did not retain exactly one last-known-good rollback directory.'
    }

    [IO.File]::WriteAllText("$webViewData\History", 'latest-data')
    if ((Invoke-Installer $installerTwo @('/test-rollback', $target) -WorkingDirectory $webViewData) -ne 0) {
        throw 'Rollback from a subdirectory of the installation failed.'
    }
    if ((Get-Content -LiteralPath (Join-Path $target 'Zeluna.exe') -Raw) -ne 'version-one') {
        throw 'Rollback did not restore the last known-good program.'
    }
    if ((Get-Content -LiteralPath (Join-Path $target 'Zeluna.exe.WebView2\Default\History') -Raw) -ne 'latest-data') {
        throw 'Rollback did not preserve WebView2 user data.'
    }
    if (@(Get-ChildItem -LiteralPath $testRoot -Directory -Filter 'Zeluna 测试.rollback-*').Count -ne 0 -or
        @(Get-ChildItem -LiteralPath $testRoot -Directory -Filter 'Zeluna 测试.replaced-*').Count -ne 0) {
        throw 'Rollback did not clean obsolete sibling directories.'
    }

    if ((Get-Content "$target\Zeluna-installation.json" -Raw | ConvertFrom-Json).version -ne $versionOne) {
        throw 'Rollback marker has the wrong version.'
    }

    # Keep an actual Zeluna.exe alive briefly during handoff. Even after the
    # PID exits, setup must release its own inherited working directory.
    $running = Join-Path $testRoot 'exiting client'
    Expand-Archive -LiteralPath $payloadOne -DestinationPath $running
    $clientSource = Join-Path $testRoot 'ExitingClient.cs'
    [IO.File]::WriteAllText($clientSource, 'class Client { static void Main() { System.Threading.Thread.Sleep(2000); } }')
    $compiler = Join-Path ([Environment]::SystemDirectory) '..\Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    & $compiler /nologo /target:winexe /platform:x64 "/out:$running\Zeluna.exe" $clientSource
    if ($LASTEXITCODE -ne 0) { throw 'Could not build the exiting client fixture.' }
    $client = Start-Process -FilePath "$running\Zeluna.exe" -WorkingDirectory $running -WindowStyle Hidden -PassThru
    $handoff = Invoke-Installer $installerTwo @('/test-install', $running, '/wait-pid', "$($client.Id)") -WorkingDirectory $running
    if ($handoff -ne 0 -or !$client.HasExited -or $client.ExitCode -ne 0 -or
        (Get-Content -LiteralPath "$running\Zeluna.exe" -Raw) -ne 'version-two') {
        throw 'Failed to wait for the old client and activate its replacement.'
    }

    $legacy = Join-Path $testRoot 'legacy'
    Expand-Archive $payloadOne $legacy
    if ((Invoke-Installer $installerTwo @('/test-install', $legacy)) -ne 0 -or
        (Invoke-Installer $installerOne @('/test-install', $legacy)) -eq 0 -or
        (Invoke-Installer $installerTwo @('/test-rollback', $legacy)) -ne 0 -or
        (Get-Content "$legacy\Zeluna.exe" -Raw) -ne 'version-one') {
        throw 'Legacy ZIP upgrade, downgrade rejection or rollback failed.'
    }
    $unsafe = Join-Path $testRoot 'unsafe'
    New-Item -ItemType Directory -Path $unsafe | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $unsafe 'important.txt'), 'keep')
    $unsafeCode = Invoke-Installer $installerOne @('/test-install', $unsafe)
    if ($unsafeCode -eq 0) { throw 'Installer accepted an unrecognized existing directory.' }
    if ((Get-Content -LiteralPath (Join-Path $unsafe 'important.txt') -Raw) -ne 'keep') {
        throw 'Installer modified an unsafe existing directory.'
    }

    Write-Output 'Windows installer build, inherited working directory, external lock, upgrade, user-data preservation, rollback, and safety checks passed.'
}
finally {
    Write-Output "Isolated test directory: $testRoot"
}
