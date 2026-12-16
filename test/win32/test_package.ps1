param(
    [string]$BuildDir = (Join-Path $PSScriptRoot '..\..\zig-out'),
    # Fail when Inno Setup is missing instead of checking the ZIP alone.
    [switch]$RequireInstaller
)

# No GUI or global input: exercise payload and executable/PE version validation.
$ErrorActionPreference = 'Stop'
$verify = Join-Path $PSScriptRoot '..\..\dist\windows\verify-build.ps1'
$BuildDir = (Get-Item -LiteralPath $BuildDir).FullName
$version = & $verify -BuildDir $BuildDir
if (-not $version) { throw 'Build validation returned no version.' }
# Upstream uses a colon between each theme and variant name. Windows build
# hosts and cross builds must produce the same loadable filenames.
foreach ($theme in 'Analog Heartbeat Phosphor', 'Neon Raincheck After Hours', 'Paper Crane Midnight Ink') {
    $path = Join-Path $BuildDir "share\ghostty\themes\$theme"
    if (-not (Select-String -LiteralPath $path -Pattern '^palette = 0=' -Quiet)) {
        throw "Bundled theme has no palette: $theme"
    }
}
$testRoot = Join-Path $env:TEMP ('ghostty-package-test-' + [guid]::NewGuid().ToString('N'))
try {
    New-Item -ItemType Directory -Path $testRoot | Out-Null
    $files = @(
        'bin\ghostwin.exe', 'bin\conpty.dll', 'bin\OpenConsole.exe',
        'share\terminfo\ghostty.terminfo', 'share\licenses\conpty\LICENSE.txt',
        'share\ghostty\shell-integration\powershell\ghostty-shell-integration.ps1',
        'share\ghostty\shell-integration\powershell\ghostty-ssh.ps1',
        'share\ghostty\shell-integration\powershell\ssh.ps1'
    )
    foreach ($relative in $files) {
        $destination = Join-Path $testRoot $relative
        New-Item -ItemType Directory -Path (Split-Path -Parent $destination) -Force | Out-Null
        Copy-Item -LiteralPath (Join-Path $BuildDir $relative) -Destination $destination
    }
    $themes = Join-Path $testRoot 'share\ghostty\themes'
    New-Item -ItemType Directory -Path $themes | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $themes 'Fixture Theme'), 'background = #123456')
    if ((& $verify -BuildDir $testRoot -ExpectedVersion $version) -cne $version) {
        throw 'Complete build failed verification.'
    }

    foreach ($relative in $files) {
        $path = Join-Path $testRoot $relative
        $saved = Join-Path $testRoot 'saved-file'
        Move-Item -LiteralPath $path -Destination $saved
        try {
            $rejected = $false
            try { & $verify -BuildDir $testRoot | Out-Null }
            catch { $rejected = $_ -match 'Incomplete Windows payload' }
            if (-not $rejected) { throw "Missing $relative was not rejected." }
        } finally { Move-Item -LiteralPath $saved -Destination $path }
    }
    Remove-Item -LiteralPath (Join-Path $themes 'Fixture Theme')
    $rejected = $false
    try { & $verify -BuildDir $testRoot | Out-Null }
    catch { $rejected = $_ -match 'missing or empty' }
    if (-not $rejected) { throw 'An empty themes directory was not rejected.' }
    [System.IO.File]::WriteAllText((Join-Path $themes 'Fixture Theme'), 'background = #123456')

    $rejected = $false
    try { & $verify -BuildDir $testRoot -ExpectedVersion '0.0.0-unexpected' | Out-Null }
    catch { $rejected = $_ -match 'does not match expected version' }
    if (-not $rejected) { throw 'Mismatched executable version was not rejected.' }

    $script = Join-Path $testRoot 'share\ghostty\shell-integration\zsh\.zshenv'
    New-Item -ItemType Directory -Path (Split-Path -Parent $script) -Force | Out-Null
    [System.IO.File]::WriteAllText($script, "true`r`n")
    $rejected = $false
    try { & $verify -BuildDir $testRoot | Out-Null }
    catch { $rejected = $_ -match 'Windows line endings: zsh' }
    if (-not $rejected) { throw 'A shell integration file with CRLF line endings was not rejected.' }
    [System.IO.File]::WriteAllText($script, "true`n")

    # Flatten bin/ exactly as the ZIP does and validate the portable payload.
    Get-ChildItem -LiteralPath (Join-Path $testRoot 'bin') -File | Move-Item -Destination $testRoot
    Remove-Item -LiteralPath (Join-Path $testRoot 'bin')
    [System.IO.File]::WriteAllText((Join-Path $testRoot 'README.txt'), 'fixture readme')
    [System.IO.File]::WriteAllText((Join-Path $testRoot 'LICENSE'), 'fixture license')
    if ((& $verify -BuildDir $testRoot -Portable -ExpectedVersion $version) -cne $version) {
        throw 'Portable layout failed verification.'
    }
    # Package the real build and check what would be published.
    . (Join-Path $PSScriptRoot '..\..\dist\windows\release-lib.ps1')
    $package = Join-Path $PSScriptRoot '..\..\dist\windows\package.ps1'
    $commit = 'a' * 40
    $published = '2026-01-02T03:04:05Z'
    $out = Join-Path $testRoot 'out'
    $packaged = & $package -BuildDir $BuildDir -OutDir $out -AssetVersion 'tip' -Commit $commit -PublishedAt $published `
        -RequireInstaller:$RequireInstaller
    if ($packaged -cne $version) { throw "package.ps1 reported '$packaged', expected $version." }

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zipPath = Join-Path $out 'ghostwin-x64-tip.zip'
    $archive = [System.IO.Compression.ZipFile]::OpenRead($zipPath)
    try {
        $entries = @($archive.Entries | ForEach-Object { $_.FullName })
        $reader = New-Object System.IO.StreamReader ($archive.GetEntry('ghostwin/README.txt').Open())
        try { $readme = $reader.ReadToEnd() } finally { $reader.Dispose() }
    } finally { $archive.Dispose() }
    foreach ($entry in $entries) {
        # Some extractors treat a backslash as part of a file name.
        if ($entry.Contains('\') -or -not $entry.StartsWith('ghostwin/')) { throw "Bad ZIP entry name: $entry" }
    }
    foreach ($expected in 'ghostwin.exe', 'conpty.dll', 'OpenConsole.exe', 'LICENSE', 'README.txt',
        'share/terminfo/ghostty.terminfo', 'share/licenses/conpty/LICENSE.txt',
        'share/ghostty/shell-integration/powershell/ghostty-shell-integration.ps1') {
        if ($entries -cnotcontains "ghostwin/$expected") { throw "ZIP is missing $expected" }
    }
    if (-not ($entries | Where-Object { $_.StartsWith('ghostwin/share/ghostty/themes/') })) { throw 'ZIP has no themes.' }
    $terminfo = @($entries | Where-Object { $_.StartsWith('ghostwin/share/terminfo/') })
    if ($terminfo.Count -ne 1 -or $terminfo[0] -cne 'ghostwin/share/terminfo/ghostty.terminfo') {
        throw 'ZIP has terminfo entries other than the source file.'
    }
    if (-not $readme.Contains($version)) { throw 'README.txt does not name the version.' }

    $channel = Get-ReleaseChannel $version
    $tag = if ($channel -eq 'stable') { "win-v$version" } else { $channel }
    $zipHash = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
    $raw = [System.IO.File]::ReadAllText((Join-Path $out 'update.json'))
    # PowerShell 7 turns date strings into dates when it parses JSON.
    if ($raw -notmatch '"published_at":\s*"2026-01-02T03:04:05Z"') { throw 'update.json has the wrong published_at.' }
    $manifest = $raw | ConvertFrom-Json
    $releases = 'https://github.com/shiweis/ghostwin/releases'
    $fields = [ordered]@{
        schema = '1'; channel = $channel; version = $version; commit = $commit
        notes_url = "$releases/tag/$tag"
    }
    foreach ($key in $fields.Keys) {
        if ("$($manifest.$key)" -cne $fields[$key]) {
            throw "update.json $key is '$($manifest.$key)', expected '$($fields[$key])'."
        }
    }
    if ($manifest.assets.zip.url -cne "$releases/download/$tag/ghostwin-x64-tip.zip" -or
        $manifest.assets.zip.sha256 -cne $zipHash -or
        $manifest.assets.zip.size -ne (Get-Item -LiteralPath $zipPath).Length) {
        throw 'update.json does not describe the ZIP.'
    }
    $setupPath = Join-Path $out 'ghostwin-x64-tip-setup.exe'
    $hasInstaller = Test-Path -LiteralPath $setupPath -PathType Leaf
    if ($RequireInstaller -and -not $hasInstaller) { throw 'No installer was packaged.' }
    $expectedSums = "$zipHash  ghostwin-x64-tip.zip`n"
    if ($hasInstaller) {
        $setupHash = (Get-FileHash -LiteralPath $setupPath -Algorithm SHA256).Hash.ToLowerInvariant()
        $expectedSums += "$setupHash  ghostwin-x64-tip-setup.exe`n"
        if ($manifest.assets.installer.url -cne "$releases/download/$tag/ghostwin-x64-tip-setup.exe" -or
            $manifest.assets.installer.sha256 -cne $setupHash -or
            $manifest.assets.installer.size -ne (Get-Item -LiteralPath $setupPath).Length) {
            throw 'update.json does not describe the installer.'
        }
        $product = (Get-Item -LiteralPath $setupPath).VersionInfo.ProductVersion.Trim()
        if ($product -cne $version) { throw "The installer's version is '$product', expected $version." }
    } elseif ($manifest.assets.PSObject.Properties.Name -contains 'installer') {
        throw 'update.json lists an installer that was not built.'
    }
    $sums = [System.IO.File]::ReadAllText((Join-Path $out 'SHA256SUMS.txt'))
    if ($sums -cne $expectedSums) { throw 'SHA256SUMS.txt does not match the files.' }

    # The release workflow runs the stages one at a time, with signing between them.
    $work = Join-Path $testRoot 'work'
    $stagedOut = Join-Path $testRoot 'staged-out'
    & $package -BuildDir $BuildDir -OutDir $stagedOut -WorkDir $work -Stage stage -Commit $commit | Out-Null
    # Stand in for signing: `pack` must take the staged files as it finds them.
    [System.IO.File]::AppendAllText((Join-Path $work 'ghostwin\README.txt'), "`nchanged after staging`n")
    foreach ($step in 'pack', 'manifest') {
        & $package -OutDir $stagedOut -WorkDir $work -Stage $step -Commit $commit | Out-Null
    }
    $stagedZip = Join-Path $stagedOut "ghostwin-x64-$version.zip"
    $stagedRaw = [System.IO.File]::ReadAllText((Join-Path $stagedOut 'update.json'))
    $stagedManifest = $stagedRaw | ConvertFrom-Json
    if ($stagedManifest.assets.zip.sha256 -cne (Get-FileHash -LiteralPath $stagedZip -Algorithm SHA256).Hash.ToLowerInvariant()) {
        throw 'Staged packaging wrote a manifest that does not match its ZIP.'
    }
    if ($stagedRaw -notmatch '"published_at":\s*"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ"') {
        throw 'The default published_at is not a UTC timestamp.'
    }
    $archive = [System.IO.Compression.ZipFile]::OpenRead($stagedZip)
    try {
        $reader = New-Object System.IO.StreamReader ($archive.GetEntry('ghostwin/README.txt').Open())
        try { $stagedReadme = $reader.ReadToEnd() } finally { $reader.Dispose() }
    } finally { $archive.Dispose() }
    if (-not $stagedReadme.Contains('changed after staging')) { throw 'pack did not use the staged files as they were.' }

    # An installer left by an earlier run must not be listed as this one's.
    $stale = Join-Path $stagedOut "ghostwin-x64-$version-setup.exe"
    [System.IO.File]::WriteAllText($stale, 'stale')
    & $package -OutDir $stagedOut -WorkDir $work -Stage pack -Commit $commit | Out-Null
    if ((Test-Path -LiteralPath $stale) -and (Get-Item -LiteralPath $stale).Length -lt 1MB) { throw 'pack kept a stale installer.' }

    & $package -OutDir $stagedOut -WorkDir $work -Stage manifest -Commit $commit -Tag 'win-v9.9.9' | Out-Null
    $tagged = [System.IO.File]::ReadAllText((Join-Path $stagedOut 'update.json')) | ConvertFrom-Json
    if ($tagged.notes_url -cne "$releases/tag/win-v9.9.9" -or
        $tagged.assets.zip.url -cne "$releases/download/win-v9.9.9/ghostwin-x64-$version.zip") {
        throw 'update.json does not use the given tag.'
    }
    # The fork has its own version numbers, so the build names its upstream base.
    # The executable is a GUI program, so PowerShell waits for it only when its output is piped.
    $about = & (Join-Path $work 'ghostwin\ghostwin.exe') --version | Out-String
    if ($LASTEXITCODE -ne 0 -or -not $about.Trim()) { throw "The packaged ghostwin --version failed (exit $LASTEXITCODE)." }
    if ($about -notmatch '(?m)^  - upstream: \d+\.\d+\.\d+') { throw 'ghostwin --version does not name the upstream version.' }
    # The application reports its own name, not upstream's.
    if ($about -notmatch '(?m)^GhostWin \S') { throw 'ghostwin --version does not report the product name.' }

    $rejected = $false
    try { & $package -BuildDir $BuildDir -OutDir $stagedOut -Stage pack -Commit $commit | Out-Null }
    catch { $rejected = $_ -match '-WorkDir is required' }
    if (-not $rejected) { throw 'A single stage without -WorkDir was not rejected.' }

    $rejectedOut = Join-Path $testRoot 'rejected-out'
    $rejected = $false
    try { & $package -BuildDir $BuildDir -OutDir $rejectedOut -Commit $commit -ExpectedVersion '0.0.0-unexpected' | Out-Null }
    catch { $rejected = $_ -match 'does not match expected version' }
    if (-not $rejected -or (Test-Path (Join-Path $rejectedOut '*.zip'))) {
        throw 'A mismatched version was packaged.'
    }

    $rejected = $false
    try { & $package -BuildDir $BuildDir -OutDir $rejectedOut -AssetVersion '0.0.1' -Commit $commit | Out-Null }
    catch { $rejected = $_ -match 'names a version other than' }
    if (-not $rejected -or (Test-Path (Join-Path $rejectedOut '*.zip'))) {
        throw 'A mismatched -AssetVersion was packaged.'
    }

    $rejected = $false
    try { & $package -BuildDir $BuildDir -OutDir $rejectedOut | Out-Null }
    catch { $rejected = $_ -match '-Commit must be' }
    if (-not $rejected -or (Test-Path (Join-Path $rejectedOut '*.zip'))) {
        throw 'Packaging without -Commit was not rejected up front.'
    }
    Write-Output "PowerShell $($PSVersionTable.PSVersion) package validation checks passed ($version)."
} finally {
    if (Test-Path -LiteralPath $testRoot) { Remove-Item -LiteralPath $testRoot -Recurse -Force }
}
