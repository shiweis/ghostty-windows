param(
    [string]$BuildDir = (Join-Path $PSScriptRoot '..\..\zig-out'),
    # The directory keeps its earlier name so that builds published before
    # the application was renamed are still found and removed.
    [string]$InstallRoot = (Join-Path $env:LOCALAPPDATA 'ghostty-dev'),
    [string]$DesktopDir = [Environment]::GetFolderPath('Desktop'),
    # How many of the most recently published builds to keep, this one
    # included. Older builds are removed unless a program from them still runs.
    [ValidateRange(1, 1000)]
    [int]$KeepBuilds = 3
)

# Publish only complete builds. Each payload gets its own directory so open
# terminals can continue using their executable and matching resources.
$ErrorActionPreference = 'Stop'
$BuildDir = (Get-Item -LiteralPath $BuildDir).FullName.TrimEnd('\', '/')
$InstallRoot = [System.IO.Path]::GetFullPath($InstallRoot)
if ($InstallRoot.StartsWith('\\')) {
    throw 'InstallRoot must be a local Windows path, not a WSL or network path.'
}

$requiredFiles = @(
    'bin\ghostwin.exe', 'bin\conpty.dll', 'bin\OpenConsole.exe',
    'share\terminfo\ghostty.terminfo', 'share\licenses\conpty\LICENSE.txt'
)
$resourceDirs = @('share\ghostty\themes', 'share\ghostty\shell-integration')
foreach ($relativePath in $requiredFiles) {
    if (-not (Test-Path -LiteralPath (Join-Path $BuildDir $relativePath) -PathType Leaf)) {
        throw "Incomplete build: missing $relativePath"
    }
}
foreach ($relativePath in $resourceDirs) {
    if (-not (Test-Path -LiteralPath (Join-Path $BuildDir $relativePath) -PathType Container)) {
        throw "Incomplete build: missing $relativePath"
    }
}

# Include resources in the identity: editing a theme or integration script
# must refresh the shortcut even when the executable has not changed.
$files = @(
    foreach ($relativePath in $requiredFiles) {
        Get-Item -LiteralPath (Join-Path $BuildDir $relativePath)
    }
    foreach ($relativePath in $resourceDirs) {
        Get-ChildItem -LiteralPath (Join-Path $BuildDir $relativePath) -Recurse -File -Force
    }
)
$fileHashes = @{}
$manifest = @(
    foreach ($file in ($files | Sort-Object FullName)) {
        $relativePath = $file.FullName.Substring($BuildDir.Length + 1).Replace('\', '/')
        $hash = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash
        $fileHashes[$file.FullName] = $hash
        "$relativePath`t$hash"
    }
) -join "`n"
$hasher = [System.Security.Cryptography.SHA256]::Create()
try {
    $digest = $hasher.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($manifest))
    $buildId = ([BitConverter]::ToString($digest)).Replace('-', '').ToLowerInvariant()
} finally {
    $hasher.Dispose()
}

$buildsDir = Join-Path $InstallRoot 'builds'
$buildPath = Join-Path $buildsDir $buildId
New-Item -ItemType Directory -Path $buildsDir -Force | Out-Null
if (-not (Test-Path -LiteralPath $buildPath)) {
    $stagingPath = Join-Path $buildsDir ('.staging-' + [guid]::NewGuid().ToString('N'))
    try {
        New-Item -ItemType Directory -Path $stagingPath | Out-Null
        foreach ($file in $files) {
            $relativePath = $file.FullName.Substring($BuildDir.Length + 1)
            if ($relativePath.StartsWith('bin\')) { $relativePath = $relativePath.Substring(4) }
            $destination = Join-Path $stagingPath $relativePath
            New-Item -ItemType Directory -Path (Split-Path -Parent $destination) -Force | Out-Null
            Copy-Item -LiteralPath $file.FullName -Destination $destination
            if ((Get-FileHash -LiteralPath $destination -Algorithm SHA256).Hash -ne $fileHashes[$file.FullName]) {
                throw 'Build output changed while copying. Run the installer again after the build finishes.'
            }
        }
        Rename-Item -LiteralPath $stagingPath -NewName $buildId
    } finally {
        if (Test-Path -LiteralPath $stagingPath) {
            Remove-Item -LiteralPath $stagingPath -Recurse -Force
        }
    }
}
# Publishing an existing build again makes it the most recent one. Retention
# never removes the build being published, so a failure here only affects order.
try {
    (Get-Item -LiteralPath $buildPath).LastWriteTimeUtc = [DateTime]::UtcNow
} catch {
    Write-Warning "Could not mark $buildPath as the most recent build: $($_.Exception.Message)"
}

# Publish the link last so a failed copy leaves the previous launch intact.
New-Item -ItemType Directory -Path $DesktopDir -Force | Out-Null
$shortcutPath = Join-Path $DesktopDir 'GhostWin Dev.lnk'
# The shortcut published before the application was renamed. It points at a
# build that this script will remove.
$formerShortcutPath = Join-Path $DesktopDir 'Ghostty Dev.lnk'
$temporaryLink = Join-Path $DesktopDir ('.ghostty-dev-' + [guid]::NewGuid().ToString('N') + '.lnk')
try {
    $shell = New-Object -ComObject WScript.Shell
    $shortcut = $shell.CreateShortcut($temporaryLink)
    $shortcut.TargetPath = Join-Path $buildPath 'ghostwin.exe'
    $shortcut.WorkingDirectory = [Environment]::GetFolderPath('UserProfile')
    $shortcut.IconLocation = $shortcut.TargetPath + ',0'
    $shortcut.Description = 'Latest successful local GhostWin development build'
    $shortcut.Save()
    Move-Item -LiteralPath $temporaryLink -Destination $shortcutPath -Force
    if (Test-Path -LiteralPath $formerShortcutPath) {
        Remove-Item -LiteralPath $formerShortcutPath -Force
    }
} finally {
    if (Test-Path -LiteralPath $temporaryLink) {
        Remove-Item -LiteralPath $temporaryLink -Force
    }
}

# Remove older builds only after the shortcut has moved on. Windows refuses to
# delete a running executable or a loaded library, so delete those first: a
# build that is still in use then keeps every file, including the resources
# that its running terminals load later.
$removedBuilds = 0
$removedBytes = 0
$buildsInUse = 0
try {
    $olderBuilds = @(
        Get-ChildItem -LiteralPath $buildsDir -Directory -Force |
            Where-Object { $_.Name -match '^[0-9a-f]{64}$' -and $_.Name -ne $buildId } |
            Sort-Object LastWriteTimeUtc, Name -Descending |
            Select-Object -Skip ($KeepBuilds - 1)
    )
    foreach ($build in $olderBuilds) {
        $size = (Get-ChildItem -LiteralPath $build.FullName -Recurse -File -Force |
            Measure-Object -Property Length -Sum).Sum
        $programs = @(
            Get-ChildItem -LiteralPath $build.FullName -File -Force |
                Where-Object { $_.Extension -in '.exe', '.dll' } |
                Sort-Object { $_.Name -notin 'ghostwin.exe', 'ghostty.exe' }, Name
        )
        $lastWrite = $build.LastWriteTimeUtc
        $inUse = $false
        foreach ($program in $programs) {
            try { [System.IO.File]::Delete($program.FullName) }
            catch { $inUse = $true; break }
        }
        if ($inUse) {
            # A console host can outlive its terminal. Files deleted before it
            # updated the directory time, which would make this build look new.
            try { $build.LastWriteTimeUtc = $lastWrite }
            catch { Write-Warning "Could not restore the time of $($build.FullName): $($_.Exception.Message)" }
            $buildsInUse++
            continue
        }
        try {
            Remove-Item -LiteralPath $build.FullName -Recurse -Force
            $removedBuilds++
            $removedBytes += $size
        } catch {
            Write-Warning "Could not remove the older development build $($build.FullName): $($_.Exception.Message)"
        }
    }

    # An interrupted publish leaves its staging directory behind. A recent one
    # may belong to a publish that is still copying.
    $staleStaging = [DateTime]::UtcNow.AddDays(-1)
    Get-ChildItem -LiteralPath $buildsDir -Directory -Force -Filter '.staging-*' |
        Where-Object { $_.LastWriteTimeUtc -lt $staleStaging } |
        ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force }
} catch {
    Write-Warning "Could not remove all older development builds: $($_.Exception.Message)"
}

Write-Output "Development build: $buildPath"
Write-Output "Desktop shortcut: $shortcutPath"
if ($removedBuilds -gt 0) {
    Write-Output ('Removed {0} older development build(s), {1:N0} MiB.' -f $removedBuilds, ($removedBytes / 1MB))
}
if ($buildsInUse -gt 0) {
    Write-Output "Kept $buildsInUse older development build(s) that are still in use."
}
Write-Output 'Open GhostWin Dev to use this build. Existing terminals keep running.'
