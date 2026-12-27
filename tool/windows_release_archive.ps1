function New-ZelunaWindowsReleaseArchive(
    [string]$ProjectRoot,
    [string]$ReleaseSource,
    [string]$StagingDirectory,
    [string]$ArchivePath,
    [string]$Version,
    [string]$Commit,
    [string]$CiRunId
) {
    $projectRootFull = [System.IO.Path]::GetFullPath($ProjectRoot)
    $rootPrefix = $projectRootFull.TrimEnd('\', '/') +
        [System.IO.Path]::DirectorySeparatorChar
    foreach ($path in @($ReleaseSource, $StagingDirectory, $ArchivePath)) {
        $resolved = [System.IO.Path]::GetFullPath($path)
        if (-not $resolved.StartsWith(
            $rootPrefix,
            [System.StringComparison]::OrdinalIgnoreCase
        )) {
            throw 'Windows archive paths must stay inside the project.'
        }
    }
    if (-not (Test-Path -LiteralPath (Join-Path $ReleaseSource 'Zeluna.exe'))) {
        throw "Windows Release output is missing: $ReleaseSource"
    }
    if (Test-Path -LiteralPath $ArchivePath) {
        throw "Refusing to overwrite immutable Windows archive: $ArchivePath"
    }
    if (Test-Path -LiteralPath $StagingDirectory) {
        throw "Staging directory already exists: $StagingDirectory"
    }
    foreach ($required in @('Zeluna.exe','flutter_windows.dll','jsf.dll','libwinpthread-1.dll',
            'data\licenses\winpthreads\COPYING','data\app.so','data\icudtl.dat','data\flutter_assets\AssetManifest.bin')) {
        if (!(Test-Path -LiteralPath (Join-Path $ReleaseSource $required) -PathType Leaf)) {
            throw "Missing Windows runtime file: $required"
        }
    }
    if ((Get-Item -LiteralPath "$ReleaseSource\Zeluna.exe").VersionInfo.ProductVersion -cne $Version) {
        throw 'Zeluna.exe version does not match pubspec.yaml.'
    }
    New-Item -ItemType Directory -Path $StagingDirectory | Out-Null

    try {
        Get-ChildItem -LiteralPath $ReleaseSource -Force |
            Where-Object { $_.Name -in @('Zeluna.exe','data','native_assets.json') -or
                (!$_.PSIsContainer -and $_.Extension -eq '.dll') } |
            ForEach-Object {
                if ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Linked payload rejected.' }
                if ($_.PSIsContainer) {
                    foreach ($child in (Get-ChildItem -LiteralPath $_.FullName -Recurse -Force)) {
                        if (($child.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
                            $child.Name -match '\.WebView2$|^userdata$|\.hive$') { throw 'Unsafe payload entry.' }
                    }
                }
                $_
            } |
            Copy-Item -Destination $StagingDirectory -Recurse -Force

        foreach ($noticeName in @('LICENSE', 'THIRD_PARTY_NOTICES.md')) {
            $noticeSource = Join-Path $projectRootFull $noticeName
            if (-not (Test-Path -LiteralPath $noticeSource -PathType Leaf)) {
                throw "Required release notice is missing: $noticeName"
            }
            Copy-Item -LiteralPath $noticeSource -Destination $StagingDirectory
        }

        $metadata = [ordered]@{
            schema = 'zeluna-windows-package-v1'
            product = 'Zeluna'
            version = $Version
            commit = $Commit
            ci_run_id = $CiRunId
            built_utc = [DateTime]::UtcNow.ToString('o')
        }
        $metadataPath = Join-Path $StagingDirectory 'Zeluna-release-metadata.json'
        [System.IO.File]::WriteAllText(
            $metadataPath,
            (($metadata | ConvertTo-Json -Depth 3) + [Environment]::NewLine),
            [System.Text.UTF8Encoding]::new($false)
        )

        Compress-Archive -Path (Join-Path $StagingDirectory '*') `
            -DestinationPath $ArchivePath -CompressionLevel Optimal
    }
    finally {
        if (Test-Path -LiteralPath $StagingDirectory) {
            Remove-Item -LiteralPath $StagingDirectory -Recurse -Force
        }
    }
}

function Read-ZelunaWindowsInstallerReceipt(
    [string]$InstallerPath,
    [string]$ReceiptPath,
    [string]$ExpectedCommit,
    [string]$ExpectedVersion
) {
    if (-not (Test-Path -LiteralPath $InstallerPath -PathType Leaf)) {
        throw "Windows installer is missing: $InstallerPath"
    }
    if (-not (Test-Path -LiteralPath $ReceiptPath -PathType Leaf)) {
        throw "Windows installer build receipt is missing: $ReceiptPath"
    }
    try {
        $receipt = Get-Content -LiteralPath $ReceiptPath -Raw | ConvertFrom-Json
    }
    catch {
        throw 'Windows installer build receipt is not valid JSON.'
    }
    if ($receipt.schema -ne 'zeluna.windows-installer-build.v1' -or
        $receipt.build_mode -ne 'release' -or
        [string]$receipt.target_platform -ne 'windows-x64' -or
        [string]$receipt.version -ne $ExpectedVersion -or
        [string]$receipt.git_sha -ne $ExpectedCommit -or
        [string]$receipt.architecture -ne 'x64' -or
        [string]$receipt.compiler -ne 'Microsoft .NET Framework C# compiler' -or
        [string]$receipt.install_scope -ne 'per-user' -or
        [string]$receipt.rollback -ne 'automatic-on-failure-and-last-known-good') {
        throw 'Windows installer build receipt provenance does not match the release.'
    }
    $info = Get-Item -LiteralPath $InstallerPath
    $hash = (Get-FileHash -LiteralPath $InstallerPath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ([int64]$receipt.bytes -ne $info.Length -or [string]$receipt.sha256 -ne $hash) {
        throw 'Windows installer build receipt bytes or hash do not match the installer.'
    }
    if ([string]$receipt.payload_sha256 -notmatch '^[0-9a-fA-F]{64}$' -or
        [string]$receipt.source_sha256 -notmatch '^[0-9a-fA-F]{64}$' -or
        [string]$receipt.compiler_version -notmatch '\S') {
        throw 'Windows installer build receipt is missing compiler or payload provenance.'
    }
    if ((Get-Item -LiteralPath $InstallerPath).VersionInfo.ProductVersion -cne $ExpectedVersion -or
        $receipt.source_sha256 -ne (Get-FileHash "$PSScriptRoot\windows_installer\Installer.cs").Hash.ToLowerInvariant()) {
        throw 'Installer binary version or installer source mismatch.'
    }
    return $receipt
}

function Assert-ZelunaWindowsPair($Files, $Version, $Commit, $RunId) {
    $base = 'Zeluna-v' + $Version.Split('+')[0] + '-Windows'
    $exe = @($Files | Where-Object Name -CEQ "$base.exe")
    $zip = @($Files | Where-Object Name -CEQ "$base.zip")
    if ($exe.Count -ne 1 -or $zip.Count -ne 1 -or
        @($Files | Where-Object Extension -In '.exe','.zip').Count -ne 2) {
        throw 'Expected one matching Windows EXE and one compatibility ZIP.'
    }
    $path = $exe[0].FullName
    $receipt = Read-ZelunaWindowsInstallerReceipt $path "$path.build.json" $Commit $Version
    if ($receipt.payload_name -cne $zip[0].Name -or
        $receipt.payload_sha256 -ne (Get-FileHash -LiteralPath $zip[0].FullName).Hash) {
        throw 'Installer payload differs from the compatibility ZIP.'
    }
    foreach ($item in @($exe[0], $zip[0])) {
        if ($item.Length -le 0 -or $item.Length -gt 512MB) { throw 'Invalid Windows update size.' }
    }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $archive = [IO.Compression.ZipFile]::OpenRead($zip[0].FullName)
    try {
        $names = @($archive.Entries | ForEach-Object { $_.FullName.Replace('\','/') })
        foreach ($name in @('Zeluna.exe','flutter_windows.dll','jsf.dll','libwinpthread-1.dll',
                'data/licenses/winpthreads/COPYING','data/app.so','data/icudtl.dat',
                'data/flutter_assets/AssetManifest.bin','LICENSE','THIRD_PARTY_NOTICES.md','Zeluna-release-metadata.json')) {
            if (@($names -ceq $name).Count -ne 1) { throw "Missing or duplicate ZIP entry: $name" }
        }
        $reader = [IO.StreamReader]::new($archive.GetEntry('Zeluna-release-metadata.json').Open())
        try { $meta = $reader.ReadToEnd() | ConvertFrom-Json } finally { $reader.Dispose() }
        if ($meta.version -cne $Version -or $meta.commit -cne $Commit -or $meta.ci_run_id -ne $RunId -or
            $meta.product -cne 'Zeluna' -or $meta.schema -cne 'zeluna-windows-package-v1') {
            throw 'Windows ZIP provenance mismatch.'
        }
    } finally { $archive.Dispose() }
}
