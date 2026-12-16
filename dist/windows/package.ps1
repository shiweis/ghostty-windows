<#
.SYNOPSIS
Turns a Windows build into the files a release publishes.

.DESCRIPTION
Three stages, run in order:

  stage     check the build with verify-build.ps1 and copy the files to ship
            into <WorkDir>\ghostwin in the portable layout
  pack      write ghostwin-x64-<AssetVersion>.zip and, with Inno Setup
            installed, ghostwin-x64-<AssetVersion>-setup.exe from the
            staged files
  manifest  write SHA256SUMS.txt and update.json from the final files

Without -Stage all three run. They are separate so that a release workflow
can sign the staged executable before `pack`, and hash only final files.
Prints the executable's version.
#>
param(
    [string]$BuildDir = '',
    [Parameter(Mandatory = $true)][string]$OutDir,
    [ValidateSet('all', 'stage', 'pack', 'manifest')][string]$Stage = 'all',
    # Holds the staged files between stages; use a local Windows directory.
    # The default is a temporary directory that is removed afterwards, so it
    # only suits -Stage all.
    [string]$WorkDir = '',
    # Name part of the published files: a version, or `tip`. Defaults to the
    # executable's version.
    [string]$AssetVersion = '',
    [string]$ExpectedVersion = '',
    [string]$Commit = '',
    [string]$Tag = '',
    [string]$Repository = 'shiweis/ghostwin',
    [string]$PublishedAt = '',
    # Fail when Inno Setup is not installed. Without it, `pack` then writes
    # only the ZIP.
    [switch]$RequireInstaller
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'release-lib.ps1')
$verify = Join-Path $PSScriptRoot 'verify-build.ps1'
$utf8 = New-Object System.Text.UTF8Encoding $false

# Checked before anything is written, so a run cannot leave a ZIP without its manifest.
if (($Stage -in 'all', 'manifest') -and ($Commit -cnotmatch '^[0-9a-f]{40}$')) {
    throw "-Commit must be a full lower-case commit hash for the manifest step, not '$Commit'."
}

$ownsWorkDir = -not $WorkDir
if ($ownsWorkDir) {
    if ($Stage -ne 'all') { throw '-WorkDir is required when running a single stage.' }
    # A local directory: the checkout may be a WSL path, and the archive is
    # written here before it is copied to -OutDir.
    $WorkDir = Join-Path ([System.IO.Path]::GetTempPath()) ('ghostty-package-' + [guid]::NewGuid().ToString('N'))
}
New-Item -ItemType Directory -Force -Path $WorkDir, $OutDir | Out-Null
$WorkDir = (Get-Item -LiteralPath $WorkDir).FullName
$OutDir = (Get-Item -LiteralPath $OutDir).FullName
$stageDir = Join-Path $WorkDir 'ghostwin'

function Invoke-Stage {
    if (-not $BuildDir) { throw '-BuildDir is required for the stage step.' }
    $build = (Get-Item -LiteralPath $BuildDir).FullName
    $verifyArgs = @{ BuildDir = $build }
    if ($ExpectedVersion) { $verifyArgs.ExpectedVersion = $ExpectedVersion }
    $staged = & $verify @verifyArgs

    if (Test-Path -LiteralPath $stageDir) { Remove-Item -LiteralPath $stageDir -Recurse -Force }
    New-Item -ItemType Directory -Path $stageDir | Out-Null
    # Keep the matching console runtime pair beside the executable.
    foreach ($name in 'ghostwin.exe', 'conpty.dll', 'OpenConsole.exe') {
        Copy-Item -LiteralPath (Join-Path $build "bin\$name") -Destination $stageDir
    }
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot '..\..\LICENSE') -Destination $stageDir
    $share = Join-Path $stageDir 'share'
    foreach ($relative in 'ghostty\themes', 'ghostty\shell-integration', 'licenses\conpty') {
        $destination = Join-Path $share $relative
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $destination) | Out-Null
        Copy-Item -LiteralPath (Join-Path $build "share\$relative") -Destination $destination -Recurse
    }
    # Only the terminfo source ships. It is the resource-directory sentinel;
    # the compiled tree has links that ZIP tools on Windows cannot store.
    $terminfo = Join-Path $share 'terminfo'
    New-Item -ItemType Directory -Force -Path $terminfo | Out-Null
    Copy-Item -LiteralPath (Join-Path $build 'share\terminfo\ghostty.terminfo') -Destination $terminfo
    $template = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot 'README.txt.in'), $utf8)
    [System.IO.File]::WriteAllText((Join-Path $stageDir 'README.txt'), $template.Replace('@VERSION@', $staged), $utf8)

    # Check the flattened layout as well as the build prefix.
    & $verify -BuildDir $stageDir -Portable -ExpectedVersion $staged | Out-Null
    $staged
}

function Get-StagedVersion {
    if (-not (Test-Path -LiteralPath $stageDir -PathType Container)) {
        throw "Nothing is staged in $WorkDir. Run the stage step first."
    }
    & $verify -BuildDir $stageDir -Portable
}

function Invoke-Pack {
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zipPath = Join-Path $WorkDir $zipName
    if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath -Force }
    $prefix = $stageDir.TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
    $archive = [System.IO.Compression.ZipFile]::Open($zipPath, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($file in Get-ChildItem -LiteralPath $stageDir -Recurse -File -Force | Sort-Object FullName) {
            # ZIP entry names use forward slashes. Compress-Archive on Windows
            # PowerShell 5.1 writes backslashes, which some extractors keep
            # as part of the file name.
            $entry = 'ghostwin/' + $file.FullName.Substring($prefix.Length).Replace('\', '/')
            [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile(
                $archive, $file.FullName, $entry, [System.IO.Compression.CompressionLevel]::Optimal) | Out-Null
        }
    } finally { $archive.Dispose() }
    Copy-Item -LiteralPath $zipPath -Destination (Join-Path $OutDir $zipName) -Force

    $setupPath = Join-Path $OutDir "$setupName.exe"
    if (Test-Path -LiteralPath $setupPath) { Remove-Item -LiteralPath $setupPath -Force }
    $setup = & (Join-Path $PSScriptRoot 'installer\build-installer.ps1') -SourceDir $stageDir -Version $version `
        -OutDir (Join-Path $WorkDir 'setup') -FileName $setupName -Required:$RequireInstaller
    if ($setup) { Copy-Item -LiteralPath $setup -Destination $setupPath }
    else { Write-Warning 'Inno Setup was not found; only the ZIP was packaged.' }
}

function Invoke-Manifest {
    $channel = Get-ReleaseChannel $version
    # A development package is never published; its manifest names a `dev`
    # release that does not exist rather than point at real ones.
    $releaseTag = if ($Tag) { $Tag } elseif ($channel -eq 'stable') { "win-v$version" } else { $channel }
    $published = if ($PublishedAt) { $PublishedAt } else {
        [DateTime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
    }
    $releases = "https://github.com/$Repository/releases"
    $assets = [ordered]@{}
    $sums = ''
    foreach ($entry in @('zip', $zipName), @('installer', "$setupName.exe")) {
        $path = Join-Path $OutDir $entry[1]
        if ($entry[0] -eq 'installer' -and -not (Test-Path -LiteralPath $path)) { continue }
        $file = Get-Item -LiteralPath $path
        $hash = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
        $assets[$entry[0]] = [ordered]@{ url = "$releases/download/$releaseTag/$($entry[1])"; sha256 = $hash; size = $file.Length }
        # Two spaces: the format `sha256sum --check` reads.
        $sums += "$hash  $($entry[1])`n"
    }
    $manifest = [ordered]@{
        schema       = 1
        channel      = $channel
        version      = $version
        commit       = $Commit
        published_at = $published
        notes_url    = "$releases/tag/$releaseTag"
        assets       = $assets
    }
    [System.IO.File]::WriteAllText((Join-Path $OutDir 'update.json'), (($manifest | ConvertTo-Json -Depth 5) + "`n"), $utf8)
    [System.IO.File]::WriteAllText((Join-Path $OutDir 'SHA256SUMS.txt'), $sums, $utf8)
}

$version = $null
try {
    if ($Stage -in 'all', 'stage') { $version = Invoke-Stage }
    if ($Stage -ne 'stage') {
        if (-not $version) { $version = Get-StagedVersion }
        if ($ExpectedVersion -and $version -cne $ExpectedVersion) {
            throw "Staged version $version does not match expected version $ExpectedVersion."
        }
        # `tip` and `dev` are names. Anything that looks like a version must
        # be the executable's, or the file name and update.json would disagree.
        if ($AssetVersion -match '^\d+\.\d+\.\d+' -and $AssetVersion -cne $version) {
            throw "-AssetVersion $AssetVersion names a version other than the executable's, $version."
        }
        $baseName = 'ghostwin-x64-{0}' -f $(if ($AssetVersion) { $AssetVersion } else { $version })
        $zipName = "$baseName.zip"
        $setupName = "$baseName-setup"
        if ($Stage -in 'all', 'pack') { Invoke-Pack }
        if ($Stage -in 'all', 'manifest') { Invoke-Manifest }
    }
    Write-Output $version
} finally {
    if ($ownsWorkDir -and (Test-Path -LiteralPath $WorkDir)) {
        Remove-Item -LiteralPath $WorkDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
