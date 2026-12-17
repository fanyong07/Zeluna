[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$PayloadPath,
    [Parameter(Mandatory = $true)]
    [string]$InstallerPath,
    [string]$Version,
    [string]$Commit,
    [switch]$TestBuild,
    [string]$BuildDirectory
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$projectRoot = [System.IO.Path]::GetFullPath((Split-Path -Parent $PSScriptRoot))
$sourcePath = Join-Path $PSScriptRoot 'windows_installer\Installer.cs'
$manifestPath = Join-Path $PSScriptRoot 'windows_installer\Installer.manifest'
$iconPath = Join-Path $projectRoot 'windows\runner\resources\app_icon.ico'
$pathComparison = [System.StringComparison]::OrdinalIgnoreCase

function Resolve-ProjectPath([string]$Path, [string]$Label) {
    $candidate = if ([System.IO.Path]::IsPathRooted($Path)) {
        $Path
    }
    else {
        Join-Path $projectRoot $Path
    }
    $resolved = [System.IO.Path]::GetFullPath($candidate)
    $prefix = $projectRoot.TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
    if (-not $resolved.StartsWith($prefix, $pathComparison)) {
        throw "$Label must stay inside the repository: $Path"
    }
    return $resolved
}

function Find-ZelunaCSharpCompiler {
    $compiler = Join-Path ([Environment]::SystemDirectory) '..\Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    if ((Get-Item -LiteralPath $compiler).VersionInfo.CompanyName -eq 'Microsoft Corporation') {
        return [IO.Path]::GetFullPath($compiler)
    }
    throw 'Microsoft .NET Framework C# compiler (csc.exe) is required to build the Windows installer.'
}

if (-not (Test-Path -LiteralPath $PayloadPath -PathType Leaf)) {
    throw "Windows payload archive is missing: $PayloadPath"
}
if (-not (Test-Path -LiteralPath $sourcePath -PathType Leaf) -or
    -not (Test-Path -LiteralPath $manifestPath -PathType Leaf) -or
    -not (Test-Path -LiteralPath $iconPath -PathType Leaf)) {
    throw 'Windows installer source, manifest, or application icon is missing.'
}

$payload = Resolve-ProjectPath $PayloadPath 'PayloadPath'
$installer = Resolve-ProjectPath $InstallerPath 'InstallerPath'
$buildRoot = if ([string]::IsNullOrWhiteSpace($BuildDirectory)) {
    Join-Path $projectRoot 'build\windows-installer'
}
else {
    Resolve-ProjectPath $BuildDirectory 'BuildDirectory'
}
if ($TestBuild -and !$installer.StartsWith("$projectRoot\build\", $pathComparison)) {
    throw 'Test installers must stay under build/.'
}
if ((Test-Path -LiteralPath $installer) -or (Test-Path -LiteralPath "$installer.build.json")) {
    throw "Refusing to overwrite immutable Windows installer: $installer"
}
New-Item -ItemType Directory -Path $buildRoot -Force | Out-Null
New-Item -ItemType Directory -Path (Split-Path -Parent $installer) -Force | Out-Null

$payloadHash = (Get-FileHash -LiteralPath $payload -Algorithm SHA256).Hash.ToLowerInvariant()
$resolvedVersion = $Version.Trim()
$resolvedCommit = if ([string]::IsNullOrWhiteSpace($Commit)) {
    (& git -C $projectRoot rev-parse HEAD 2>$null).Trim()
}
else {
    $Commit.Trim()
}
if ($resolvedVersion -notmatch '^[0-9]+\.[0-9]+\.[0-9]+\+[0-9]+$') {
    throw "Invalid Windows installer version: $resolvedVersion"
}
if ($resolvedCommit -notmatch '^[0-9a-fA-F]{40}$') {
    throw "Invalid Windows installer Git SHA: $resolvedCommit"
}

$metadataPath = Join-Path $buildRoot ('installer-metadata-' + [Guid]::NewGuid().ToString('N') + '.json')
$metadata = [ordered]@{
    schema = 'zeluna-windows-installer-metadata-v1'
    product = 'Zeluna'
    version = $resolvedVersion
    commit = $resolvedCommit
    payload_name = [System.IO.Path]::GetFileName($payload)
    payload_sha256 = $payloadHash
    architecture = 'x64'
    install_scope = 'per-user'
    data_policy = 'user-data-outside-install-root'
    rollback = 'automatic-on-failure-and-last-known-good'
}
[System.IO.File]::WriteAllText(
    $metadataPath,
    (($metadata | ConvertTo-Json -Depth 4) + [Environment]::NewLine),
    [System.Text.UTF8Encoding]::new($false)
)

$compiler = Find-ZelunaCSharpCompiler
$compilerVersion = (Get-Item -LiteralPath $compiler).VersionInfo.FileVersion
$assemblyInfo = "$metadataPath.cs"
$fileVersion = $resolvedVersion.Replace('+','.')
[IO.File]::WriteAllText($assemblyInfo, @"
using System.Reflection;
[assembly: AssemblyTitle("Zeluna Installer")]
[assembly: AssemblyProduct("Zeluna")]
[assembly: AssemblyFileVersion("$fileVersion")]
[assembly: AssemblyInformationalVersion("$resolvedVersion")]
"@)
$compiled = "$metadataPath.exe"
$arguments = @(
    '/codepage:65001',
    '/warnaserror+',
    '/nologo',
    '/target:winexe',
    '/platform:x64',
    '/optimize+',
    '/debug-',
    '/warn:4',
    '/utf8output',
    "/out:$compiled",
    "/win32icon:$iconPath",
    "/win32manifest:$manifestPath",
    "/reference:$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\System.dll",
    "/reference:$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\System.Core.dll",
    "/reference:$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\System.Drawing.dll",
    "/reference:$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\System.IO.Compression.dll",
    "/reference:$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\System.IO.Compression.FileSystem.dll",
    "/reference:$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\System.Web.Extensions.dll",
    "/reference:$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\System.Windows.Forms.dll",
    "/resource:$payload,ZelunaPayload",
    "/resource:$metadataPath,ZelunaInstallerMetadata",
    $assemblyInfo,
    $sourcePath
)
if ($TestBuild) { $arguments = @('/define:INSTALLER_TEST') + $arguments }
& $compiler @arguments
if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $compiled -PathType Leaf)) {
    throw "Windows installer compilation failed with exit code $LASTEXITCODE."
}

$probe = Start-Process -FilePath $compiled -ArgumentList '/test-verify' -PassThru -WindowStyle Hidden -Wait
if ($probe.ExitCode -ne 0) { throw 'Installer rejected its embedded ZIP or package metadata.' }
[IO.File]::Move($compiled, $installer)
$installerHash = (Get-FileHash -LiteralPath $installer -Algorithm SHA256).Hash.ToLowerInvariant()
$sourceHash = (Get-FileHash -LiteralPath $sourcePath -Algorithm SHA256).Hash.ToLowerInvariant()
$receiptPath = "$installer.build.json"
$receipt = [ordered]@{
    schema = 'zeluna.windows-installer-build.v1'
    build_mode = if ($TestBuild) { 'test' } else { 'release' }
    version = $resolvedVersion
    git_sha = $resolvedCommit
    target_platform = 'windows-x64'
    bytes = (Get-Item -LiteralPath $installer).Length
    sha256 = $installerHash
    payload_name = [System.IO.Path]::GetFileName($payload)
    payload_sha256 = $payloadHash
    source_sha256 = $sourceHash
    compiler = 'Microsoft .NET Framework C# compiler'
    compiler_version = $compilerVersion
    architecture = 'x64'
    install_scope = 'per-user'
    rollback = 'automatic-on-failure-and-last-known-good'
}
[IO.File]::WriteAllText(
    "$metadataPath.receipt",
    (($receipt | ConvertTo-Json -Depth 5) + [Environment]::NewLine),
    [System.Text.UTF8Encoding]::new($false)
)

[IO.File]::Move("$metadataPath.receipt", $receiptPath)
Write-Output "Windows installer: $installer"
Write-Output "Installer compiler: $compilerVersion"
Write-Output "Installer SHA-256: $installerHash"
Write-Output "Installer receipt: $receiptPath"
