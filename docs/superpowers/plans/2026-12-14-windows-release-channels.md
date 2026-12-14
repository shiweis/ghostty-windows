# Windows Release Channels Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** CI builds and publishes every Windows release: a rolling `tip` pre-release from each green `main`, and a draft stable release from each `win-vX.Y.Z` tag.

**Architecture:** Pure PowerShell helpers (`release-lib.ps1`) derive versions, compare them, read the changelog and decide whether a change matters to tip users. `package.ps1` turns a build prefix into the ZIP, `SHA256SUMS.txt` and `update.json` in three stages. `windows-ci.yml` packages in its `release` job and gains a `publish-tip` job; a new `windows-release.yml` reuses those jobs on a tag and creates a draft release.

**Tech Stack:** PowerShell 5.1 and 7, GitHub Actions, `gh` CLI, Zig 0.17.1, bash, Python `unittest`.

**Spec:** `docs/superpowers/specs/2026-12-14-windows-distribution-design.md` (phase 1: sections 1 and 2, and the phase 1 rows of Testing and Files changed).

---

## Scope notes

- This plan is phase 1 only. The installer, signing, the installing updater and the listings have their own plans.
- The spec has the `release` job upload the staged files as a second artifact. Nothing reads that artifact until signing exists, so phase 3 adds it. `package.ps1` already has the stages it needs.
- The spec leaves the README to phase 5. This plan adds one paragraph that links the tip build, because that link starts working when this plan merges.
- Tip builds do not announce newer tip builds until the updater is rewritten (phase 4). The current check compares against the latest stable release only.

## Before you start

- Work on a branch named `ci/release-channels`. Do not commit to `main`.
- Zig must be 0.17.1. On this machine that is `/snap/bin/zig`; the `zig` on `PATH` is older. Prefix builds with `ZIG=/snap/bin/zig`.
- Run one heavy job at a time on this machine. Wrap every `build.sh`, `build-desktop.sh` and Windows test run in `flock /tmp/claude-1000/ghostty-build.lock <command>`.
- A fresh git worktree fails its first build with a `zig-pkg` "hash mismatch". Work in the main checkout, or copy `zig-pkg/` from it.
- From WSL, `powershell.exe` is Windows PowerShell 5.1 and `pwsh.exe` is PowerShell 7. Every PowerShell test must pass under both.
- Commit messages are one plain sentence in the imperative, with no trailers.

## File structure

| File                                                                     | Responsibility                                                                                                |
| ------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------------------- |
| `dist/windows/release-lib.ps1` (new)                                     | Pure functions: tip version, version comparison, channel, changelog section, tip relevance, tip release notes |
| `test/win32/test_release_scripts.ps1` (new)                              | Tests for `release-lib.ps1`                                                                                   |
| `dist/windows/package.ps1` (new)                                         | Stage the portable layout, write the ZIP, write `SHA256SUMS.txt` and `update.json`                            |
| `dist/windows/README.txt.in` (new)                                       | Template for the `README.txt` inside the ZIP                                                                  |
| `test/win32/test_package.ps1`                                            | Also checks what `package.ps1` produces from a real build                                                     |
| `dist/windows/package.sh`                                                | Build, then call `package.ps1`; keeps its release and candidate guards                                        |
| `test/win32/test_package.py`                                             | Tests the wrapper's guards and the arguments it passes                                                        |
| `src/build/Config.zig`, `src/build_config.zig`, `src/cli/version.zig`    | `upstream` line in `ghostty +version`                                                                         |
| `src/apprt/win32/App.zig`                                                | Test that pins the version ordering the channels rely on                                                      |
| `.github/workflows/windows-ci.yml`                                       | Tip version, packaging, artifact, `publish-tip`, reusable                                                     |
| `.github/workflows/windows-release.yml` (new)                            | Tag validation, CI, draft release                                                                             |
| `DEVELOPMENT.md`, `AGENTS.md`, `README.md`, `CHANGELOG.md`, `.gitignore` | Release policy, procedure and ignore rules                                                                    |

---

### Task 1: Release helper functions

**Files:**

- Create: `dist/windows/release-lib.ps1`
- Create: `test/win32/test_release_scripts.ps1`

- [ ] **Step 1: Write the failing test**

Create `test/win32/test_release_scripts.ps1`:

```powershell
# No GUI, network or build: exercise the pure helpers the release workflows use.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\..\dist\windows\release-lib.ps1')

function Assert-Equal($Expected, $Actual, [string]$Message) {
    if ($Expected -cne $Actual) { throw "$Message`: expected '$Expected', got '$Actual'" }
}

function Assert-Throws([scriptblock]$Script, [string]$Pattern, [string]$Message) {
    $thrown = $null
    try { & $Script | Out-Null } catch { $thrown = "$_" }
    if ($null -eq $thrown -or $thrown -notmatch $Pattern) {
        throw "$Message`: expected an error matching '$Pattern', got '$thrown'"
    }
}

# Tip versions come from `git describe --tags --long`.
Assert-Equal '1.4.1-tip.49+51f30742d' (Get-TipVersion 'win-v1.4.0-49-g51f30742d') 'tip version'
Assert-Equal '1.5.1-tip.0+abcdef012' (Get-TipVersion 'win-v1.5.0-0-gabcdef012') 'tip version on the tagged commit'
Assert-Equal '1.9.10-tip.120+0123456' (Get-TipVersion "win-v1.9.9-120-g0123456`n") 'tip version with a newline'
Assert-Throws { Get-TipVersion 'win-v1.4.0' } 'Unexpected git describe' 'describe without --long'
Assert-Throws { Get-TipVersion 'v1.4.0-3-gabc1234' } 'Unexpected git describe' 'upstream tag'

# Semantic-version precedence for stable and tip versions.
Assert-Equal -1 (Compare-ReleaseVersion '1.4.1-tip.9+aaa' '1.4.1-tip.10+bbb') 'tip builds order by number'
Assert-Equal -1 (Compare-ReleaseVersion '1.4.1-tip.49+aaa' '1.4.1') 'tip precedes the patch release'
Assert-Equal -1 (Compare-ReleaseVersion '1.4.1-tip.49+aaa' '1.5.0') 'tip precedes the minor release'
Assert-Equal 1 (Compare-ReleaseVersion '1.5.1-tip.1+aaa' '1.5.0') 'tip after a release is newer'
Assert-Equal 0 (Compare-ReleaseVersion '1.4.1-tip.49+aaa' '1.4.1-tip.49+bbb') 'build metadata is ignored'
Assert-Equal 1 (Compare-ReleaseVersion '1.10.0' '1.9.0') 'numbers compare as numbers'
Assert-Equal 0 (Compare-ReleaseVersion '1.4.0' '1.4.0') 'equal versions'
Assert-Throws { Compare-ReleaseVersion '1.4.1-main+abc' '1.4.0' } 'Not a release version' 'development version'

Assert-Equal 'stable' (Get-ReleaseChannel '1.5.0') 'stable channel'
Assert-Equal 'tip' (Get-ReleaseChannel '1.4.1-tip.3+abc') 'tip channel'
Assert-Equal 'tip' (Get-ReleaseChannel '1.4.1-main+abc') 'development builds are pre-releases'

$changelog = Join-Path ([System.IO.Path]::GetTempPath()) ('ghostty-changelog-' + [guid]::NewGuid().ToString('N') + '.md')
try {
    $text = "# Changelog`n`n## Unreleased`n`n### Windows Fixes`n`n- One fix.`n`n" +
        "## win-v1.4.0 $([char]0x2014) 2026-11-24`n`nRelease text.`n`n- An item.`n`n## win-v1.3.0 $([char]0x2014) 2026-09-01`n`nOlder.`n"
    [System.IO.File]::WriteAllText($changelog, $text, (New-Object System.Text.UTF8Encoding $false))
    Assert-Equal "### Windows Fixes`n`n- One fix." (Get-ChangelogSection -Path $changelog -Heading 'Unreleased') 'unreleased section'
    Assert-Equal "Release text.`n`n- An item." (Get-ChangelogSection -Path $changelog -Heading 'win-v1.4.0') 'release section'
    Assert-Equal 'Older.' (Get-ChangelogSection -Path $changelog -Heading 'win-v1.3.0') 'last section'
    Assert-Throws { Get-ChangelogSection -Path $changelog -Heading 'win-v1.5.0' } 'no section' 'missing section'
    Assert-Throws { Get-ChangelogSection -Path $changelog -Heading 'win-v1.4' } 'no section' 'a prefix is not a match'
} finally {
    if (Test-Path -LiteralPath $changelog) { Remove-Item -LiteralPath $changelog -Force }
}

# Tip users are not prompted for changes that cannot reach them.
$quiet = @('README.md', 'docs/a/b.md', 'test/win32/x.ps1', '.github/workflows/windows-ci.yml', 'images/x.png', 'docs\x.txt')
Assert-Equal $false (Test-TipRelevantChange $quiet) 'documentation, tests and CI'
Assert-Equal $true (Test-TipRelevantChange @('README.md', 'src/main.zig')) 'source change'
Assert-Equal $true (Test-TipRelevantChange @('dist/windows/package.ps1')) 'packaging change'
Assert-Equal $false (Test-TipRelevantChange @()) 'no change'

$notes = New-TipReleaseNotes -Version '1.4.1-tip.49+51f30742d' -Commit ('5' * 40) -Repository 'owner/repo' `
    -StableTag 'win-v1.4.0' -Unreleased '- One fix.'
foreach ($expected in '1.4.1-tip.49+51f30742d', "https://github.com/owner/repo/compare/win-v1.4.0...$('5' * 40)", '- One fix.', 'not signed') {
    if (-not $notes.Contains($expected)) { throw "Tip release notes do not contain '$expected'." }
}

Write-Output "PowerShell $($PSVersionTable.PSVersion) release script checks passed."
```

- [ ] **Step 2: Run the test to verify it fails**

Run: `powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File test/win32/test_release_scripts.ps1`

Expected: FAIL. The error names `release-lib.ps1` as not recognized or not found.

- [ ] **Step 3: Write the implementation**

Create `dist/windows/release-lib.ps1`:

```powershell
# Pure helpers for the Windows release workflows. Dot-source this file; it
# has no side effects. It runs under Windows PowerShell 5.1 and PowerShell 7,
# on Windows and on the Linux runners.

function Get-TipVersion {
    # Turn `git describe --tags --long --match 'win-v[0-9]*'` output into the
    # tip version: the patch after the last stable tag, the number of commits
    # since that tag, and the commit.
    param([Parameter(Mandatory = $true)][string]$Describe)
    $match = [regex]::Match($Describe.Trim(), '^win-v(\d+)\.(\d+)\.(\d+)-(\d+)-g([0-9a-f]{7,40})$')
    if (-not $match.Success) { throw "Unexpected git describe output: $Describe" }
    $patch = [int]$match.Groups[3].Value + 1
    '{0}.{1}.{2}-tip.{3}+{4}' -f $match.Groups[1].Value, $match.Groups[2].Value, $patch,
        $match.Groups[4].Value, $match.Groups[5].Value
}

function ConvertTo-ReleaseVersion {
    # Parse X.Y.Z or X.Y.Z-tip.N. Build metadata does not take part in
    # precedence and is dropped.
    param([Parameter(Mandatory = $true)][string]$Version)
    $match = [regex]::Match($Version, '^(\d+)\.(\d+)\.(\d+)(?:-tip\.(\d+))?(?:\+[0-9A-Za-z.-]+)?$')
    if (-not $match.Success) { throw "Not a release version: $Version" }
    $tip = if ($match.Groups[4].Success) { [long]$match.Groups[4].Value } else { $null }
    [pscustomobject]@{
        Core = @([long]$match.Groups[1].Value, [long]$match.Groups[2].Value, [long]$match.Groups[3].Value)
        Tip  = $tip
    }
}

function Compare-ReleaseVersion {
    # Semantic-version precedence for the two forms above: -1, 0 or 1.
    param(
        [Parameter(Mandatory = $true)][string]$Left,
        [Parameter(Mandatory = $true)][string]$Right
    )
    $a = ConvertTo-ReleaseVersion $Left
    $b = ConvertTo-ReleaseVersion $Right
    for ($i = 0; $i -lt 3; $i++) {
        if ($a.Core[$i] -lt $b.Core[$i]) { return -1 }
        if ($a.Core[$i] -gt $b.Core[$i]) { return 1 }
    }
    # A pre-release precedes the release with the same numbers.
    if ($null -ne $a.Tip -and $null -eq $b.Tip) { return -1 }
    if ($null -eq $a.Tip -and $null -ne $b.Tip) { return 1 }
    if ($null -eq $a.Tip) { return 0 }
    if ($a.Tip -lt $b.Tip) { return -1 }
    if ($a.Tip -gt $b.Tip) { return 1 }
    return 0
}

function Get-ReleaseChannel {
    # Matches build_config.release_channel: any pre-release part means tip.
    param([Parameter(Mandatory = $true)][string]$Version)
    if ($Version -match '^\d+\.\d+\.\d+-') { 'tip' } else { 'stable' }
}

function Get-ChangelogSection {
    # Return the body of one `## ` section of CHANGELOG.md without its
    # heading. $Heading is `Unreleased` or a tag such as `win-v1.5.0`; a
    # release heading continues with a dash and the date.
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Heading
    )
    $lines = [System.IO.File]::ReadAllLines((Get-Item -LiteralPath $Path).FullName)
    $pattern = '^## ' + [regex]::Escape($Heading) + '(\s|$)'
    $start = -1
    for ($i = 0; $i -lt $lines.Length; $i++) {
        if ($lines[$i] -match $pattern) { $start = $i + 1; break }
    }
    if ($start -lt 0) { throw "CHANGELOG has no section for $Heading" }
    $end = $lines.Length
    for ($i = $start; $i -lt $lines.Length; $i++) {
        if ($lines[$i] -match '^## ') { $end = $i; break }
    }
    $body = if ($end -gt $start) { $lines[$start..($end - 1)] } else { @() }
    ($body -join "`n").Trim()
}

function Test-TipRelevantChange {
    # False when every changed path is documentation, a test, an image or CI
    # configuration. Such a change cannot alter the published tip build.
    param([string[]]$Paths = @())
    foreach ($path in $Paths) {
        if (-not $path) { continue }
        $normal = $path.Replace('\', '/')
        if ($normal -like '*.md') { continue }
        if ($normal -match '^(docs|test|images|\.github)/') { continue }
        return $true
    }
    return $false
}

function New-TipReleaseNotes {
    # The body of the rolling `tip` release.
    param(
        [Parameter(Mandatory = $true)][string]$Version,
        [Parameter(Mandatory = $true)][string]$Commit,
        [Parameter(Mandatory = $true)][string]$Repository,
        [Parameter(Mandatory = $true)][string]$StableTag,
        [string]$Unreleased = ''
    )
    $short = $Commit.Substring(0, 9)
    $lines = @(
        'Pre-release build of `main`, replaced by every change that passes CI. It is not signed.',
        '',
        "- Version: ``$Version``",
        "- Commit: [$short](https://github.com/$Repository/commit/$Commit)",
        "- Changes since ${StableTag}: [compare](https://github.com/$Repository/compare/${StableTag}...$Commit)",
        '',
        'Download `ghostty-windows-x64-tip.zip`, extract it and run `ghostty.exe`.',
        "Check a download with ``gh attestation verify <file> -R $Repository``."
    )
    if ($Unreleased) {
        $lines += @('', '## Changes since the last stable release', '', $Unreleased)
    }
    $lines -join "`n"
}
```

- [ ] **Step 4: Run the test under both engines**

Run:

```bash
powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File test/win32/test_release_scripts.ps1
pwsh.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File test/win32/test_release_scripts.ps1
```

Expected: each prints `PowerShell <version> release script checks passed.` and exits 0.

- [ ] **Step 5: Commit**

```bash
git add dist/windows/release-lib.ps1 test/win32/test_release_scripts.ps1
git commit -m "Add the version, changelog and tip helpers for release workflows"
```

---

### Task 2: Native packaging script

**Files:**

- Create: `dist/windows/package.ps1`
- Create: `dist/windows/README.txt.in`
- Modify: `test/win32/test_package.ps1`

- [ ] **Step 1: Make sure a Windows build exists**

Run: `ls zig-out/bin/ghostty.exe zig-out/bin/conpty.dll zig-out/share/terminfo/ghostty.terminfo`

If any is missing, build and refresh the desktop shortcut:

```bash
ZIG=/snap/bin/zig flock /tmp/claude-1000/ghostty-build.lock bash dist/windows/build-desktop.sh
```

Expected: the three files exist.

- [ ] **Step 2: Write the failing test**

In `test/win32/test_package.ps1`, insert this block immediately before the line that starts with `Write-Output "PowerShell $($PSVersionTable.PSVersion) package validation checks passed`:

```powershell
    # Package the real build and check what would be published.
    . (Join-Path $PSScriptRoot '..\..\dist\windows\release-lib.ps1')
    $package = Join-Path $PSScriptRoot '..\..\dist\windows\package.ps1'
    $commit = 'a' * 40
    $published = '2026-01-02T03:04:05Z'
    $out = Join-Path $testRoot 'out'
    $packaged = & $package -BuildDir $BuildDir -OutDir $out -AssetVersion 'tip' -Commit $commit -PublishedAt $published
    if ($packaged -cne $version) { throw "package.ps1 reported '$packaged', expected $version." }

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zipPath = Join-Path $out 'ghostty-windows-x64-tip.zip'
    $archive = [System.IO.Compression.ZipFile]::OpenRead($zipPath)
    try {
        $entries = @($archive.Entries | ForEach-Object { $_.FullName })
        $reader = New-Object System.IO.StreamReader ($archive.GetEntry('ghostty/README.txt').Open())
        try { $readme = $reader.ReadToEnd() } finally { $reader.Dispose() }
    } finally { $archive.Dispose() }
    foreach ($entry in $entries) {
        # Some extractors treat a backslash as part of a file name.
        if ($entry.Contains('\') -or -not $entry.StartsWith('ghostty/')) { throw "Bad ZIP entry name: $entry" }
    }
    foreach ($expected in 'ghostty.exe', 'conpty.dll', 'OpenConsole.exe', 'LICENSE', 'README.txt',
        'share/terminfo/ghostty.terminfo', 'share/licenses/conpty/LICENSE.txt',
        'share/ghostty/shell-integration/powershell/ghostty-shell-integration.ps1') {
        if ($entries -cnotcontains "ghostty/$expected") { throw "ZIP is missing $expected" }
    }
    if (-not ($entries | Where-Object { $_.StartsWith('ghostty/share/ghostty/themes/') })) { throw 'ZIP has no themes.' }
    if (-not $readme.Contains($version)) { throw 'README.txt does not name the version.' }

    $channel = Get-ReleaseChannel $version
    $tag = if ($channel -eq 'tip') { 'tip' } else { "win-v$version" }
    $zipHash = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
    $raw = [System.IO.File]::ReadAllText((Join-Path $out 'update.json'))
    # PowerShell 7 turns date strings into dates when it parses JSON.
    if ($raw -notmatch '"published_at":\s*"2026-01-02T03:04:05Z"') { throw 'update.json has the wrong published_at.' }
    $manifest = $raw | ConvertFrom-Json
    $releases = 'https://github.com/shiweis/ghostty-windows/releases'
    $fields = [ordered]@{
        schema = '1'; channel = $channel; version = $version; commit = $commit
        notes_url = "$releases/tag/$tag"
    }
    foreach ($key in $fields.Keys) {
        if ("$($manifest.$key)" -cne $fields[$key]) {
            throw "update.json $key is '$($manifest.$key)', expected '$($fields[$key])'."
        }
    }
    if ($manifest.assets.zip.url -cne "$releases/download/$tag/ghostty-windows-x64-tip.zip" -or
        $manifest.assets.zip.sha256 -cne $zipHash -or
        $manifest.assets.zip.size -ne (Get-Item -LiteralPath $zipPath).Length) {
        throw 'update.json does not describe the ZIP.'
    }
    if ($manifest.assets.PSObject.Properties.Name -contains 'installer') { throw 'update.json lists an installer.' }
    $sums = [System.IO.File]::ReadAllText((Join-Path $out 'SHA256SUMS.txt'))
    if ($sums -cne "$zipHash  ghostty-windows-x64-tip.zip`n") { throw 'SHA256SUMS.txt does not match the ZIP.' }

    # The release workflow runs the stages one at a time, with signing between them.
    $work = Join-Path $testRoot 'work'
    $stagedOut = Join-Path $testRoot 'staged-out'
    foreach ($step in 'stage', 'pack', 'manifest') {
        & $package -BuildDir $BuildDir -OutDir $stagedOut -WorkDir $work -Stage $step -Commit $commit | Out-Null
    }
    $stagedZip = Join-Path $stagedOut "ghostty-windows-x64-$version.zip"
    $stagedManifest = [System.IO.File]::ReadAllText((Join-Path $stagedOut 'update.json')) | ConvertFrom-Json
    if ($stagedManifest.assets.zip.sha256 -cne (Get-FileHash -LiteralPath $stagedZip -Algorithm SHA256).Hash.ToLowerInvariant()) {
        throw 'Staged packaging wrote a manifest that does not match its ZIP.'
    }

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
```

- [ ] **Step 3: Run the test to verify it fails**

Run: `powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File test/win32/test_package.ps1`

Expected: FAIL, with an error that `package.ps1` is not recognized.

- [ ] **Step 4: Create the README template**

The text already exists as a heredoc in `package.sh`. Extract it:

```bash
sed -n '/^cat > "\$STAGE_DIR\/README.txt" << READMEEOF$/,/^READMEEOF$/p' dist/windows/package.sh \
  | sed '1d;$d' | sed 's/\$VERSION/@VERSION@/; s/\\\\/\\/g' > dist/windows/README.txt.in
head -6 dist/windows/README.txt.in
```

Expected output:

```
Ghostty for Windows — @VERSION@
https://github.com/shiweis/ghostty-windows

QUICK START
  1. Run ghostty.exe
  2. Config file: %LOCALAPPDATA%\ghostty\config.ghostty
```

- [ ] **Step 5: Write the packaging script**

Create `dist/windows/package.ps1`:

```powershell
<#
.SYNOPSIS
Turns a Windows build into the files a release publishes.

.DESCRIPTION
Three stages, run in order:

  stage     check the build with verify-build.ps1 and copy the files to ship
            into <WorkDir>\ghostty in the portable layout
  pack      write ghostty-windows-x64-<AssetVersion>.zip from the staged files
  manifest  write SHA256SUMS.txt and update.json from the final files

Without -Stage all three run. They are separate so that a release workflow
can sign the staged executable before `pack`, and hash only final files.
Prints the executable's version.
#>
param(
    [string]$BuildDir = '',
    [Parameter(Mandatory = $true)][string]$OutDir,
    [ValidateSet('all', 'stage', 'pack', 'manifest')][string]$Stage = 'all',
    # Holds the staged files between stages. The default is a temporary
    # directory that is removed afterwards, so it only suits -Stage all.
    [string]$WorkDir = '',
    # Name part of the published files: a version, or `tip`. Defaults to the
    # executable's version.
    [string]$AssetVersion = '',
    [string]$ExpectedVersion = '',
    [string]$Commit = '',
    [string]$Tag = '',
    [string]$Repository = 'shiweis/ghostty-windows',
    [string]$PublishedAt = ''
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'release-lib.ps1')
$verify = Join-Path $PSScriptRoot 'verify-build.ps1'
$utf8 = New-Object System.Text.UTF8Encoding $false

$ownsWorkDir = -not $WorkDir
if ($ownsWorkDir) {
    if ($Stage -ne 'all') { throw '-WorkDir is required when running a single stage.' }
    # Always local: the checkout may be a WSL path, where archives cannot be written.
    $WorkDir = Join-Path ([System.IO.Path]::GetTempPath()) ('ghostty-package-' + [guid]::NewGuid().ToString('N'))
}
New-Item -ItemType Directory -Force -Path $WorkDir, $OutDir | Out-Null
$WorkDir = (Get-Item -LiteralPath $WorkDir).FullName
$OutDir = (Get-Item -LiteralPath $OutDir).FullName
$stageDir = Join-Path $WorkDir 'ghostty'

function Invoke-Stage {
    if (-not $BuildDir) { throw '-BuildDir is required for the stage step.' }
    $build = (Get-Item -LiteralPath $BuildDir).FullName
    $verifyArgs = @{ BuildDir = $build }
    if ($ExpectedVersion) { $verifyArgs.ExpectedVersion = $ExpectedVersion }
    $staged = & $verify @verifyArgs

    if (Test-Path -LiteralPath $stageDir) { Remove-Item -LiteralPath $stageDir -Recurse -Force }
    New-Item -ItemType Directory -Path $stageDir | Out-Null
    # Keep the matching console runtime pair beside the executable.
    foreach ($name in 'ghostty.exe', 'conpty.dll', 'OpenConsole.exe') {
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
            $entry = 'ghostty/' + $file.FullName.Substring($prefix.Length).Replace('\', '/')
            [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile(
                $archive, $file.FullName, $entry, [System.IO.Compression.CompressionLevel]::Optimal) | Out-Null
        }
    } finally { $archive.Dispose() }
    Copy-Item -LiteralPath $zipPath -Destination (Join-Path $OutDir $zipName) -Force
}

function Invoke-Manifest {
    if ($Commit -notmatch '^[0-9a-f]{40}$') { throw "-Commit must be a full commit hash for the manifest step, not '$Commit'." }
    $channel = Get-ReleaseChannel $version
    $releaseTag = if ($Tag) { $Tag } elseif ($channel -eq 'tip') { 'tip' } else { "win-v$version" }
    $published = if ($PublishedAt) { $PublishedAt } else {
        [DateTime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
    }
    $releases = "https://github.com/$Repository/releases"
    $zip = Get-Item -LiteralPath (Join-Path $OutDir $zipName)
    $zipHash = (Get-FileHash -LiteralPath $zip.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    $manifest = [ordered]@{
        schema       = 1
        channel      = $channel
        version      = $version
        commit       = $Commit
        published_at = $published
        notes_url    = "$releases/tag/$releaseTag"
        assets       = [ordered]@{
            zip = [ordered]@{ url = "$releases/download/$releaseTag/$zipName"; sha256 = $zipHash; size = $zip.Length }
        }
    }
    [System.IO.File]::WriteAllText((Join-Path $OutDir 'update.json'), (($manifest | ConvertTo-Json -Depth 5) + "`n"), $utf8)
    # Two spaces: the format `sha256sum --check` reads.
    [System.IO.File]::WriteAllText((Join-Path $OutDir 'SHA256SUMS.txt'), "$zipHash  $zipName`n", $utf8)
}

$version = $null
try {
    if ($Stage -in 'all', 'stage') { $version = Invoke-Stage }
    if ($Stage -ne 'stage') {
        if (-not $version) { $version = Get-StagedVersion }
        if ($ExpectedVersion -and $version -cne $ExpectedVersion) {
            throw "Staged version $version does not match expected version $ExpectedVersion."
        }
        $zipName = 'ghostty-windows-x64-{0}.zip' -f $(if ($AssetVersion) { $AssetVersion } else { $version })
        if ($Stage -in 'all', 'pack') { Invoke-Pack }
        if ($Stage -in 'all', 'manifest') { Invoke-Manifest }
    }
    Write-Output $version
} finally {
    if ($ownsWorkDir -and (Test-Path -LiteralPath $WorkDir)) { Remove-Item -LiteralPath $WorkDir -Recurse -Force }
}
```

- [ ] **Step 6: Run the test under both engines**

Run:

```bash
powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File test/win32/test_package.ps1
pwsh.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File test/win32/test_package.ps1
```

Expected: each prints `PowerShell <version> package validation checks passed (<version>).` and exits 0.

- [ ] **Step 7: Commit**

```bash
git add dist/windows/package.ps1 dist/windows/README.txt.in test/win32/test_package.ps1
git commit -m "Package the Windows build natively with a release manifest"
```

---

### Task 3: Make `package.sh` a wrapper

**Files:**

- Modify: `dist/windows/package.sh` (everything from the line `# Validate the built binary rather than guessing its version from nearby tags.` to the end)
- Modify: `test/win32/test_package.py`
- Modify: `.gitignore`

- [ ] **Step 1: Update the tests first**

In `test/win32/test_package.py`:

Replace

```python
        for name in ("package.sh", "verify-build.ps1"):
```

with

```python
        for name in ("package.sh", "package.ps1"):
```

Replace the whole block from `# Bypass only compilation and the Windows verifier.` through the `self.env = dict(...)` statement (it ends with `PACKAGE_TEST_VERSION="1.4.0-dev+abc1234")`) with:

```python
        # Bypass compilation and package.ps1. test_package.ps1 exercises that
        # script with a real build; this tests the wrapper's guards and the
        # arguments it passes, on Linux CI.
        self.commands = Path(self.temp.name) / "commands"
        self.commands.mkdir()
        self.log = Path(self.temp.name) / "powershell-arguments"
        for name, contents in {
            "bash": "#!/bin/sh\nexit 0\n",
            # Stand-in for package.ps1: record the arguments, leave a file
            # where the ZIP goes and report the version.
            "powershell.exe": (
                "#!/bin/sh\n"
                'printf "%s\\n" "$@" > "$PACKAGE_TEST_LOG"\n'
                'if [ -n "$PACKAGE_TEST_VERSION" ]; then\n'
                '    : > "$PACKAGE_TEST_OUT/ghostty-windows-x64-$PACKAGE_TEST_VERSION.zip"\n'
                "fi\n"
                'printf "%s\\n" "$PACKAGE_TEST_VERSION"\n'
            ),
            "wslpath": '#!/bin/sh\nprintf "%s\\n" "$2"\n',
        }.items():
            path = self.commands / name
            path.write_text(contents)
            path.chmod(0o755)
        self.env = dict(os.environ, PATH=str(self.commands) + os.pathsep + os.environ["PATH"],
                        PACKAGE_TEST_VERSION="1.4.0-dev+abc1234",
                        PACKAGE_TEST_LOG=str(self.log), PACKAGE_TEST_OUT=str(self.scripts))
```

Replace the whole `test_development_zip_contains_complete_portable_layout` method with:

```python
    def logged_argument(self, name):
        arguments = self.log.read_text().splitlines()
        return arguments[arguments.index(name) + 1]

    def test_development_package_passes_the_build_and_commit(self):
        result = self.package()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.logged_argument("-File"), str(self.scripts / "package.ps1"))
        self.assertEqual(self.logged_argument("-BuildDir"), str(self.payload))
        self.assertEqual(self.logged_argument("-OutDir"), str(self.scripts))
        self.assertEqual(self.logged_argument("-Commit"), self.git("rev-parse", "HEAD").stdout.strip())
        self.assertNotIn("-ExpectedVersion", self.log.read_text().splitlines())
        self.assertIn("ghostty-windows-x64-1.4.0-dev+abc1234.zip", result.stdout)
        self.assertFalse((self.scripts / "_stage").exists())

    def test_candidate_expects_the_version_with_the_commit(self):
        short = self.git("rev-parse", "--short", "HEAD").stdout.strip()
        self.env["PACKAGE_TEST_VERSION"] = f"1.5.0-rc.1+{short}"
        result = self.package("--candidate", "1.5.0-rc.1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.logged_argument("-ExpectedVersion"), f"1.5.0-rc.1+{short}")
```

In `test_release_rejects_wrong_binary_version_and_packages_matching_version`, add this line after `self.assertTrue((self.scripts / "ghostty-windows-x64-1.4.0.zip").is_file())`:

```python
        self.assertEqual(self.logged_argument("-ExpectedVersion"), "1.4.0")
```

Remove the now unused `import sys` and `import zipfile`, and delete the `if not shutil.which("zip"):` block if any of it remains.

- [ ] **Step 2: Run the tests to verify they fail**

Run: `python3 test/win32/test_package.py`

Expected: FAIL. `test_development_package_passes_the_build_and_commit` fails because `-File` names `verify-build.ps1`.

- [ ] **Step 3: Rewrite the end of `package.sh`**

Delete everything from the line `# Validate the built binary rather than guessing its version from nearby tags.` to the end of the file, and put this in its place:

```bash
# package.ps1 checks the executable, stages the portable layout and writes
# the ZIP, SHA256SUMS.txt and update.json beside this script. It prints the
# executable's version, so nothing here guesses it from nearby tags.
PACKAGE_ARGS=(
    -BuildDir "$(windows_path "$REPO_DIR/zig-out")"
    -OutDir "$(windows_path "$SCRIPT_DIR")"
    -Commit "$(git rev-parse HEAD)"
)
if [ -n "$RELEASE_VERSION" ]; then PACKAGE_ARGS+=(-ExpectedVersion "$RELEASE_VERSION"); fi
if [ -n "$CANDIDATE_VERSION" ]; then PACKAGE_ARGS+=(-ExpectedVersion "$CANDIDATE_VERSION"); fi
VERSION="$(powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass \
    -File "$(windows_path "$SCRIPT_DIR/package.ps1")" "${PACKAGE_ARGS[@]}" | tr -d '\r' | tail -n 1)"
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.+-]+)?$ ]]; then
    echo 'ERROR: Packaging did not return a semantic executable version.' >&2
    exit 1
fi
if [ "$RELEASE" = true ] && [ "$VERSION" != "$RELEASE_VERSION" ]; then
    echo "ERROR: Executable version $VERSION does not match release tag $RELEASE_TAG." >&2
    exit 1
fi
if [ -n "$CANDIDATE_VERSION" ] && [ "$VERSION" != "$CANDIDATE_VERSION" ]; then
    echo "ERROR: Executable version $VERSION does not match requested candidate $CANDIDATE_VERSION." >&2
    exit 1
fi

ZIP_NAME="ghostty-windows-x64-${VERSION}.zip"
if [ ! -f "$SCRIPT_DIR/$ZIP_NAME" ]; then
    echo 'ERROR: Failed to create ZIP' >&2
    exit 1
fi
echo "Version: $VERSION"
echo "Package created: dist/windows/$ZIP_NAME ($(du -h "$SCRIPT_DIR/$ZIP_NAME" | cut -f1))"
```

Then change the header comment's output line from

```bash
# Output: dist/windows/ghostty-windows-x64-<version>.zip
```

to

```bash
# Output: dist/windows/ghostty-windows-x64-<version>.zip, with SHA256SUMS.txt
# and update.json beside it. Published releases are built by CI; this is for
# local builds and release candidates.
```

- [ ] **Step 4: Ignore the new local outputs**

In `.gitignore`, after the line `dist/windows/ghostty-windows-x64-*.zip`, add:

```
dist/windows/SHA256SUMS.txt
dist/windows/update.json
```

- [ ] **Step 5: Run the tests to verify they pass**

Run: `python3 test/win32/test_package.py`

Expected: `OK`, 7 tests.

- [ ] **Step 6: Run the real wrapper once**

Run: `ZIG=/snap/bin/zig flock /tmp/claude-1000/ghostty-build.lock bash dist/windows/package.sh`

Expected: the last line is `Package created: dist/windows/ghostty-windows-x64-<version>.zip (<size>)`, and `git status --short` lists no untracked file under `dist/windows/`.

Then refresh the desktop shortcut, because `package.sh` rebuilt the app:

```bash
powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$(wslpath -w dist/windows/install-dev.ps1)" -BuildDir "$(wslpath -w zig-out)"
```

- [ ] **Step 7: Commit**

```bash
git add dist/windows/package.sh test/win32/test_package.py .gitignore
git commit -m "Have package.sh build and hand packaging to package.ps1"
```

---

### Task 4: `upstream` line in `+version` and the ordering test

**Files:**

- Modify: `src/build/Config.zig` (field near line 40, `init` after the `config.version` block, `addOptions` near line 850)
- Modify: `src/build_config.zig:17-18`
- Modify: `src/cli/version.zig:40`
- Modify: `src/apprt/win32/App.zig` (tests near line 3565)
- Modify: `test/win32/test_package.ps1`

- [ ] **Step 1: Write the failing test**

In `test/win32/test_package.ps1`, add this directly after the `$stagedManifest` check that Task 2 added (after the `throw 'Staged packaging wrote a manifest that does not match its ZIP.'` block closes):

```powershell
    # The fork has its own version numbers, so the build names its upstream base.
    $about = (& (Join-Path $work 'ghostty\ghostty.exe') --version) -join "`n"
    if ($about -notmatch '(?m)^  - upstream: \d+\.\d+\.\d+') { throw 'ghostty --version does not name the upstream version.' }
```

- [ ] **Step 2: Run it to verify it fails**

Run: `powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File test/win32/test_package.ps1`

Expected: FAIL with `ghostty --version does not name the upstream version.`

- [ ] **Step 3: Carry the upstream version through the build**

In `src/build/Config.zig`, add a field after the `lib_version` field (line 41):

```zig
/// The application version from build.zig.zon or the VERSION file. That
/// file follows upstream, so in the Windows fork, which has its own version
/// numbers, it names the upstream version the build is based on.
base_version: []const u8 = "",
```

In `init`, directly after the statement that assigns `config.version` (it ends with `};` just before the `// libghostty-vt properties` comment), add:

```zig
    config.base_version = versions.app_file orelse versions.app;
```

In `addOptions`, directly after the `app_version_string` option, add:

```zig
    step.addOption([]const u8, "app_base_version", self.base_version);
```

In `src/build_config.zig`, after `pub const version_string = options.app_version_string;`, add:

```zig

/// The application version that build.zig.zon declares. See
/// `base_version` in build/Config.zig.
pub const base_version: []const u8 = options.app_base_version;
```

In `src/cli/version.zig`, after the line that prints `  - channel:`, add:

```zig
    if (comptime build_config.app_runtime == .win32) {
        try stdout.print("  - upstream: {s}\n", .{build_config.base_version});
    }
```

- [ ] **Step 4: Add the ordering test**

In `src/apprt/win32/App.zig`, before `test "update check off skips startup before accessing application state"`, add:

```zig
test "update versions order tip builds by number and before the next stable" {
    // The release channels rely on this: a tip build is X.Y.(Z+1)-tip.N.
    const parse = std.SemanticVersion.parse;
    const tip9 = try parse("1.4.1-tip.9+aaaaaaaaa");
    const tip10 = try parse("1.4.1-tip.10+bbbbbbbbb");
    try std.testing.expectEqual(std.math.Order.lt, tip9.order(tip10));
    try std.testing.expectEqual(std.math.Order.gt, tip9.order(try parse("1.4.0")));
    try std.testing.expectEqual(std.math.Order.gt, (try parse("1.4.1")).order(tip10));
    try std.testing.expectEqual(std.math.Order.gt, (try parse("1.5.0")).order(tip10));
    try std.testing.expectEqual(std.math.Order.gt, (try parse("1.5.1-tip.1+ccccccccc")).order(try parse("1.5.0")));
}
```

This test pins standard-library behaviour and passes as soon as it compiles.

- [ ] **Step 5: Format and build the app**

Run:

```bash
/snap/bin/zig fmt --check --exclude zig-pkg .
ZIG=/snap/bin/zig flock /tmp/claude-1000/ghostty-build.lock bash dist/windows/build-desktop.sh
```

Expected: `zig fmt` prints nothing; the build ends by publishing the Ghostty Dev build.

- [ ] **Step 6: Run the package test to verify it passes**

Run:

```bash
powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File test/win32/test_package.ps1
pwsh.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File test/win32/test_package.ps1
```

Expected: both print `package validation checks passed`.

- [ ] **Step 7: Run the ordering test**

Run:

```bash
ZIG=/snap/bin/zig flock /tmp/claude-1000/ghostty-build.lock bash dist/windows/build.sh test-build -Demit-test-exe=true -Dapp-runtime=win32 -Dtarget=x86_64-windows-gnu "-Dtest-filter=update versions order"
flock /tmp/claude-1000/ghostty-build.lock powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File test/win32/run_unit_tests.ps1 -TimeoutSeconds 300
```

Expected: the run reports 1 test passed and exits 0. Do not wrap the second command in a WSL `timeout`.

- [ ] **Step 8: Check that the other runtimes still compile**

`Config.zig` is shared with the macOS and Linux builds.

Run: `ZIG=/snap/bin/zig flock /tmp/claude-1000/ghostty-build.lock bash dist/windows/build.sh -Dapp-runtime=none`

Expected: exit 0.

- [ ] **Step 9: Commit**

```bash
git add src/build/Config.zig src/build_config.zig src/cli/version.zig src/apprt/win32/App.zig test/win32/test_package.ps1
git commit -m "Name the upstream version in +version and pin tip version ordering"
```

---

### Task 5: Package and publish tip in Windows CI

**Files:**

- Modify: `.github/workflows/windows-ci.yml`

The snippets in this task are shown without the indentation they have in the
file. A step goes under its job's `steps:` at six spaces, like the steps
around it. The `publish-tip` job goes under `jobs:` at two spaces, after a
blank line, like the other jobs.

- [ ] **Step 1: Update the header, triggers, permissions and concurrency**

In the header comment, replace the job list and the paragraph after it with:

```yaml
# The jobs run at the same time, except that `test` waits for `build` and
# `publish-tip` waits for all of them:
#
#   build        Linux    cross-compiles the unit tests and the Debug app
#   test         Windows  runs the unit tests that `build` uploaded
#   release      Windows  builds the stripped release natively, checks it
#                         and packages it
#   scripts      Windows  tests the PowerShell and cache maintenance scripts
#   fmt          Linux    zig fmt and the platform-independent script tests
#   publish-tip  Linux    on main, publishes the package as the `tip` release
#
# The release build compiles on Windows, which keeps dist/windows/build.ps1
# and a Windows-hosted build covered. windows-release.yml runs the same jobs
# on a release tag.
```

Replace the `on:` and `concurrency:` blocks with:

```yaml
on:
  # Run after merges land on main...
  push:
    branches: [main]
  # ...and on every pull request targeting the repo.
  pull_request: {}
  # Allow manual runs from the Actions tab. On main, a manual run publishes
  # the tip build even if only documentation changed.
  workflow_dispatch: {}
  # windows-release.yml runs these jobs on a release tag.
  workflow_call: {}

# Jobs only read the repository, except publish-tip.
permissions:
  contents: read

# Only keep the latest run per ref. A superseded run is cancelled, except on
# main: that run publishes the tip build, so it finishes and the newest
# waiting run starts after it.
concurrency:
  group: ${{ github.workflow }}-${{ github.ref }}
  cancel-in-progress: ${{ github.ref != 'refs/heads/main' }}
```

- [ ] **Step 2: Version, package and upload in the `release` job**

In the `release` job, replace the `Checkout` step with:

```yaml
- name: Checkout
  uses: actions/checkout@de0fac2e4500dabe0009e67214ff5f5447ce83dd # v6.0.2
  with:
    # The tip version counts the commits since the last win-v tag.
    fetch-depth: 0
```

Replace the `Build stripped release` step with:

```yaml
# A release tag gives the build its version, as it does locally. A
# build of main is a tip build: X.Y.(Z+1)-tip.N+commit, from the last
# win-v tag and the commits since. Anything else keeps its development
# version and is packaged as `dev`.
- name: Choose version
  id: version
  shell: pwsh
  run: |
    . .\dist\windows\release-lib.ps1
    $buildArgs = ''
    $asset = 'dev'
    # The version the executable must report; empty for a development build.
    $expected = ''
    if ($env:GITHUB_REF -like 'refs/tags/win-v*') {
      $expected = $env:GITHUB_REF_NAME.Substring('win-v'.Length)
      $asset = $expected
    } elseif ($env:GITHUB_REF -eq 'refs/heads/main') {
      $describe = git describe --tags --long --abbrev=9 --match 'win-v[0-9]*'
      if ($LASTEXITCODE -ne 0) { throw 'git describe found no win-v tag.' }
      $expected = Get-TipVersion $describe
      $buildArgs = "-Dversion-string=$expected"
      $asset = 'tip'
    }
    Write-Host "Build arguments: '$buildArgs'; asset version: $asset; expected version: '$expected'"
    "build-args=$buildArgs" >> $env:GITHUB_OUTPUT
    "asset=$asset" >> $env:GITHUB_OUTPUT
    "expected=$expected" >> $env:GITHUB_OUTPUT

- name: Build stripped release
  run: .\dist\windows\build.ps1 -Dapp-runtime=win32 -Dtarget=x86_64-windows-gnu -Doptimize=fast ${{ steps.version.outputs.build-args }}
```

After the `Verify portable payload and version resources (5.1 and 7)` step, add:

```yaml
- name: Package
  shell: pwsh
  run: |
    .\dist\windows\package.ps1 -BuildDir zig-out -OutDir package `
      -AssetVersion '${{ steps.version.outputs.asset }}' `
      -ExpectedVersion '${{ steps.version.outputs.expected }}' -Commit $env:GITHUB_SHA
    Get-Content package\update.json

# publish-tip and windows-release.yml publish these files. A pull
# request's package is kept a few days for anyone who wants to try it.
- name: Upload package
  uses: actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9 # v7.0.2
  with:
    name: windows-package
    path: package/
    if-no-files-found: error
    retention-days: ${{ github.event_name == 'pull_request' && 5 || 30 }}
```

- [ ] **Step 3: Test the release helpers in the `scripts` job**

In the `scripts` job, before the `Test cache maintenance helpers` step, add:

```yaml
- name: Test release scripts (5.1 and 7)
  shell: pwsh
  run: |
    foreach ($engine in @("powershell.exe", "pwsh.exe")) {
      & $engine -NoProfile -NonInteractive -ExecutionPolicy Bypass -File test/win32/test_release_scripts.ps1
      if ($LASTEXITCODE -ne 0) {
        throw "Release script tests failed under $engine"
      }
    }
```

- [ ] **Step 4: Add the `publish-tip` job**

Append to the end of the file:

```yaml
publish-tip:
  name: Publish tip
  needs: [build, test, release, scripts, fmt]
  # Not on a release tag: there github.ref is the tag.
  if: ${{ github.ref == 'refs/heads/main' && (github.event_name == 'push' || github.event_name == 'workflow_dispatch') }}
  runs-on: ubuntu-latest
  timeout-minutes: 15
  permissions:
    contents: write
    id-token: write
    attestations: write
  # One publish at a time, never interrupted halfway.
  concurrency:
    group: publish-tip
    cancel-in-progress: false
  env:
    GH_TOKEN: ${{ github.token }}
    GH_REPO: ${{ github.repository }}
  steps:
    - name: Checkout
      uses: actions/checkout@de0fac2e4500dabe0009e67214ff5f5447ce83dd # v6.0.2
      with:
        # For the changed files and the last stable tag.
        fetch-depth: 0

    - name: Download package
      uses: actions/download-artifact@9000827ccba6bdab643e8b6fd33ac0654aef8333 # v8.0.2
      with:
        name: windows-package
        path: package

    # Skip a build that is not newer than the published one, since runs can
    # finish out of order, and a push that changed only documentation,
    # tests or images, so tip users are not prompted for nothing. A missing or
    # unreadable published manifest always publishes.
    - name: Decide whether to publish
      id: decide
      shell: pwsh
      run: |
        . ./dist/windows/release-lib.ps1
        $new = Get-Content package/update.json -Raw | ConvertFrom-Json
        if ($new.channel -cne 'tip') { throw "Not a tip build: $($new.version)" }
        $publish = $true
        gh release download tip --pattern update.json --dir published 2>$null
        if ($LASTEXITCODE -eq 0) {
          $old = Get-Content published/update.json -Raw | ConvertFrom-Json
          if ((Compare-ReleaseVersion $new.version $old.version) -le 0) {
            Write-Host "Published tip $($old.version) is not older than $($new.version)."
            $publish = $false
          } elseif ($env:GITHUB_EVENT_NAME -eq 'push') {
            $changed = git diff --name-only $old.commit $env:GITHUB_SHA
            if ($LASTEXITCODE -eq 0 -and -not (Test-TipRelevantChange @($changed))) {
              Write-Host "Only documentation, tests or images changed since $($old.commit)."
              $publish = $false
            }
          }
        }
        $global:LASTEXITCODE = 0
        "publish=$("$publish".ToLowerInvariant())" >> $env:GITHUB_OUTPUT
        "version=$($new.version)" >> $env:GITHUB_OUTPUT

    - name: Attest
      if: ${{ steps.decide.outputs.publish == 'true' }}
      uses: actions/attest@1e69f48acb82d1966a394da916b4c1698aa569d6 # v4.2.2
      with:
        subject-path: package/*
        create-storage-record: false

    # Clients read update.json. It is removed first and uploaded last, so
    # it never describes files that are not there; while it is missing,
    # clients see no update.
    - name: Publish
      if: ${{ steps.decide.outputs.publish == 'true' }}
      shell: pwsh
      run: |
        . ./dist/windows/release-lib.ps1
        function Invoke-Gh {
          gh @args
          if ($LASTEXITCODE -ne 0) { throw "gh $($args -join ' ') failed" }
        }
        $version = '${{ steps.decide.outputs.version }}'
        $stable = git describe --tags --abbrev=0 --match 'win-v[0-9]*'
        $unreleased = Get-ChangelogSection -Path CHANGELOG.md -Heading Unreleased
        New-TipReleaseNotes -Version $version -Commit $env:GITHUB_SHA -Repository $env:GITHUB_REPOSITORY `
          -StableTag $stable -Unreleased $unreleased | Set-Content notes.md

        gh release view tip *> $null
        if ($LASTEXITCODE -ne 0) {
          Invoke-Gh release create tip --prerelease --latest=false --target $env:GITHUB_SHA `
            --title 'Ghostty for Windows tip' --notes 'Publishing.'
        }
        gh release delete-asset tip update.json --yes *> $null
        git tag --force tip $env:GITHUB_SHA
        git push --force origin refs/tags/tip
        if ($LASTEXITCODE -ne 0) { throw 'Could not move the tip tag.' }
        Invoke-Gh release upload tip (Get-Item package/*.zip).FullName package/SHA256SUMS.txt --clobber
        Invoke-Gh release edit tip --prerelease --latest=false --title "Ghostty for Windows tip ($version)" --notes-file notes.md
        Invoke-Gh release upload tip package/update.json --clobber
```

- [ ] **Step 5: Check that the workflow parses**

Run:

```bash
python3 -c "import yaml; w = yaml.safe_load(open('.github/workflows/windows-ci.yml')); print(sorted(w['jobs'])); print(w['jobs']['publish-tip']['needs'])"
```

Expected:

```
['build', 'fmt', 'publish-tip', 'release', 'scripts', 'test']
['build', 'test', 'release', 'scripts', 'fmt']
```

- [ ] **Step 6: Commit**

```bash
git add .github/workflows/windows-ci.yml
git commit -m "Package every Windows CI build and publish main as the tip release"
```

---

### Task 6: Stable release workflow

**Files:**

- Create: `.github/workflows/windows-release.yml`

- [ ] **Step 1: Write the workflow**

Create `.github/workflows/windows-release.yml`:

```yaml
# Stable releases of the Windows port.
#
# Pushing an annotated win-vX.Y.Z tag checks the tag and its CHANGELOG
# section, runs Windows CI on it, and creates a draft GitHub release from
# the package that CI built. A maintainer reads the draft and publishes it.
# Until then no client sees the release: `releases/latest` skips drafts.
#
# The release policy is in DEVELOPMENT.md under "Releases".
name: Windows Release

on:
  push:
    tags: ["win-v*"]

permissions:
  contents: read

# Not the group windows-ci.yml computes when it is called from here.
concurrency:
  group: windows-release-${{ github.ref }}
  cancel-in-progress: false

jobs:
  validate:
    name: Validate tag
    runs-on: ubuntu-latest
    timeout-minutes: 5
    steps:
      - name: Checkout
        uses: actions/checkout@de0fac2e4500dabe0009e67214ff5f5447ce83dd # v6.0.2
        with:
          fetch-depth: 0

      - name: Check tag and changelog
        shell: pwsh
        run: |
          . ./dist/windows/release-lib.ps1
          $tag = $env:GITHUB_REF_NAME
          if ($tag -notmatch '^win-v\d+\.\d+\.\d+$') { throw "Release tags are win-vX.Y.Z, not $tag" }
          # The checkout can leave the pushed tag pointing straight at its
          # commit. Fetch the tag object itself before checking its type.
          git fetch --force origin "refs/tags/${tag}:refs/tags/${tag}"
          if ($LASTEXITCODE -ne 0) { throw "Could not fetch $tag" }
          if ((git cat-file -t $tag) -cne 'tag') { throw "$tag is not an annotated tag" }
          if (-not (Get-ChangelogSection -Path CHANGELOG.md -Heading $tag)) {
            throw "The CHANGELOG section for $tag is empty"
          }

  ci:
    name: CI
    needs: validate
    uses: ./.github/workflows/windows-ci.yml
    # windows-ci.yml's publish-tip job asks for these. It does not run on a
    # tag, but a called workflow may not ask for more than its caller grants.
    # Every other job there is limited to reading by that file.
    permissions:
      contents: write
      id-token: write
      attestations: write

  publish:
    name: Draft release
    needs: ci
    runs-on: ubuntu-latest
    timeout-minutes: 15
    permissions:
      contents: write
      id-token: write
      attestations: write
    env:
      GH_TOKEN: ${{ github.token }}
      GH_REPO: ${{ github.repository }}
    steps:
      - name: Checkout
        uses: actions/checkout@de0fac2e4500dabe0009e67214ff5f5447ce83dd # v6.0.2

      - name: Download package
        uses: actions/download-artifact@9000827ccba6bdab643e8b6fd33ac0654aef8333 # v8.0.2
        with:
          name: windows-package
          path: package

      - name: Check package
        shell: pwsh
        run: |
          $version = $env:GITHUB_REF_NAME.Substring('win-v'.Length)
          $manifest = Get-Content package/update.json -Raw | ConvertFrom-Json
          if ($manifest.version -cne $version -or $manifest.channel -cne 'stable') {
            throw "The package is $($manifest.channel) $($manifest.version), not stable $version"
          }
          if (-not (Test-Path "package/ghostty-windows-x64-$version.zip")) {
            throw "The package has no ghostty-windows-x64-$version.zip"
          }

      - name: Attest
        uses: actions/attest@1e69f48acb82d1966a394da916b4c1698aa569d6 # v4.2.2
        with:
          subject-path: package/*
          create-storage-record: false

      - name: Create draft release
        shell: pwsh
        run: |
          . ./dist/windows/release-lib.ps1
          $tag = $env:GITHUB_REF_NAME
          $version = $tag.Substring('win-v'.Length)
          Get-ChangelogSection -Path CHANGELOG.md -Heading $tag | Set-Content notes.md
          gh release create $tag --draft --verify-tag --title "Ghostty for Windows $version" `
            --notes-file notes.md (Get-ChildItem package -File).FullName
          if ($LASTEXITCODE -ne 0) { throw 'Could not create the draft release.' }
```

- [ ] **Step 2: Check that the workflow parses**

Run:

```bash
python3 -c "import yaml; w = yaml.safe_load(open('.github/workflows/windows-release.yml')); print(sorted(w['jobs'])); print(w['jobs']['ci']['uses'])"
```

Expected:

```
['ci', 'publish', 'validate']
./.github/workflows/windows-ci.yml
```

- [ ] **Step 3: Commit**

```bash
git add .github/workflows/windows-release.yml
git commit -m "Create a draft release from CI when a win-v tag is pushed"
```

---

### Task 7: Release policy and procedure in the docs

**Files:**

- Modify: `DEVELOPMENT.md` (end of `### Portable packaging`, new `## Releases` before `## Architecture`)
- Modify: `AGENTS.md` (last two bullets of `### Windows Resources and Packaging`)
- Modify: `README.md` (`## Download and install`)
- Modify: `CHANGELOG.md` (`## Unreleased`)

- [ ] **Step 1: DEVELOPMENT.md**

In `### Portable packaging`, replace the paragraph that starts `Once the parity gate is satisfied, check out the clean annotated release tag` with:

```markdown
`bash dist/windows/package.sh --release` packages a clean checkout of an
annotated release tag and checks the tag, executable version, and
numeric/string PE versions. Published releases do not come from it: CI builds
them (see [Releases](#releases)). Both development and release packaging
reject incomplete resources and validate the portable layout.
```

Replace the sentence `The ZIP is written to `dist/windows/ghostty-windows-x64-<version>.zip`.` with:

```markdown
The ZIP is written to `dist/windows/ghostty-windows-x64-<version>.zip`, with
`SHA256SUMS.txt` and `update.json` beside it. `package.sh` builds and then
calls `dist/windows/package.ps1`, the script CI runs.
```

Replace the last sentence of that section (`Publishing a release uses an annotated `win-vX.Y.Z` tag; see [the release workflow](AGENTS.md#windows-resources-and-packaging).`) with:

```markdown
Publishing is described under [Releases](#releases).
```

Insert this section before `## Architecture`:

````markdown
## Releases

CI builds and publishes every release. Nothing is built or attached by hand.

### Channels

| Channel | Published when                                | GitHub release                     |
| ------- | --------------------------------------------- | ---------------------------------- |
| tip     | Windows CI passes on a push to `main`         | One rolling pre-release, tag `tip` |
| stable  | A maintainer pushes an annotated `win-vX.Y.Z` | One release per tag                |

A tip publish is skipped when a push changes only documentation, tests or
images. Running the Windows CI workflow by hand on `main` publishes
regardless. Do not move the `tip` tag or edit that release by hand.

### Version numbers

Stable versions are the fork's own semantic versions and do not mirror
upstream:

- **Minor:** the release contains an upstream merge or a new user-visible
  feature.
- **Patch:** fixes only.
- **Major:** reserved for a change that breaks existing configuration.

Tip versions are derived: `X.Y.(Z+1)-tip.N+<commit>`, where `X.Y.Z` is the
newest `win-v` tag reachable from the commit and `N` is the number of commits
since it. Every tip build is therefore older than the next stable release and
newer than the last one. `ghostty +version` prints the upstream version the
build is based on.

### When to release

Tag a commit on `main` when all of these hold:

1. Its tip build, or an earlier tip build that differs from it only by fixes,
   tests and documentation, has been published for at least 7 days. A new
   feature or an upstream merge restarts the 7 days; a fix does not.
2. No open issue is labelled `priority: P0` or `priority: P1`.
3. Windows CI passed on the commit.
4. `CHANGELOG.md` has a `## win-vX.Y.Z — YYYY-MM-DD` section for it.

Aim for one stable release a month, and skip a month with no user-visible
change.

### Procedure

1. Rename `## Unreleased` in `CHANGELOG.md` to `## win-vX.Y.Z — YYYY-MM-DD`,
   add a new empty `## Unreleased` above it, and update the version fields in
   `dist/windows/ghostty.rc`. Commit and push to `main`.
2. Tag that commit and push the tag:

   ```bash
   git tag -a win-vX.Y.Z -m "Ghostty for Windows X.Y.Z"
   git push origin win-vX.Y.Z
   ```

3. The Windows Release workflow checks the tag and the changelog section,
   runs Windows CI on the tag and creates a draft release with the ZIP,
   `SHA256SUMS.txt` and `update.json`.
4. Read the draft and publish it. Until then no user sees it.

### Hotfixes

Fix a serious bug in stable on `main` first. If `main` then meets the rules
above apart from the 7 days for that fix, tag `main`. Otherwise create
`release/X.Y` from the stable tag, cherry-pick the fix, add the changelog
section, tag the branch, and merge the tag back into `main` so that tip
versions move past it. Delete the branch after the merge.

### Checking a download

```bash
gh attestation verify ghostty-windows-x64-X.Y.Z.zip -R shiweis/ghostty-windows
```
````

- [ ] **Step 2: AGENTS.md**

In `### Windows Resources and Packaging`, replace the first bullet (`- Create the portable release ZIP with `bash dist/windows/package.sh`.`) with:

```markdown
- Create a local portable ZIP with `bash dist/windows/package.sh`. It builds
  and then runs `dist/windows/package.ps1`, the script CI uses. Published
  files come from CI, never from a local build.
```

Replace the last bullet (it starts `- For a release, update `CHANGELOG.md` and all numeric/string version fields`) with:

```markdown
- For a release, follow "Releases" in `DEVELOPMENT.md`: update `CHANGELOG.md`
  and all numeric/string version fields in `dist/windows/ghostty.rc`, commit,
  then create and push the annotated `win-vX.Y.Z` tag. The Windows Release
  workflow tests the tag and creates a draft GitHub release. Publishing the
  draft is a maintainer operation.
- Every push to `main` that passes Windows CI is published as the rolling
  `tip` pre-release. Do not move the `tip` tag or edit that release by hand.
```

- [ ] **Step 3: README.md**

In `## Download and install`, after the paragraph that starts `**Requirements:**`, add:

```markdown
**Tip builds:** every change on `main` that passes CI is published as a
pre-release,
[`ghostty-windows-x64-tip.zip`](https://github.com/shiweis/ghostty-windows/releases/download/tip/ghostty-windows-x64-tip.zip)
([details](https://github.com/shiweis/ghostty-windows/releases/tag/tip)). A
tip build has the newest fixes and has had less testing. It does not announce
newer tip builds yet, so download it again to update.
```

- [ ] **Step 4: CHANGELOG.md**

Under `## Unreleased`, in the `### Testing and Development` subsection, add at the top of its list:

```markdown
- Build and publish releases in CI. Every change on `main` that passes
  Windows CI is published as the rolling `tip` pre-release, and pushing a
  `win-vX.Y.Z` tag creates a draft release for a maintainer to publish. Each
  release carries `SHA256SUMS.txt`, an `update.json` manifest and a build
  provenance attestation.
- Write ZIP entry names with forward slashes on every packaging host.
- Print the upstream Ghostty version a build is based on in `ghostty +version`.
```

- [ ] **Step 5: Format and check**

Run: `npx --yes prettier@3 --check DEVELOPMENT.md AGENTS.md README.md CHANGELOG.md`

Expected: `All matched files use Prettier code style!` If it lists a file, run the same command with `-w` instead of `--check` and read the diff before continuing.

- [ ] **Step 6: Commit**

```bash
git add DEVELOPMENT.md AGENTS.md README.md CHANGELOG.md
git commit -m "Document the tip and stable channels and the release procedure"
```

---

### Task 8: Verify in CI and after the merge

Nothing here can run locally: publishing only happens on `main` and on tags.

- [ ] **Step 1: Run every local check once more**

Run:

```bash
/snap/bin/zig fmt --check --exclude zig-pkg .
python3 test/win32/test_package.py
powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File test/win32/test_release_scripts.ps1
pwsh.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File test/win32/test_release_scripts.ps1
powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File test/win32/test_package.ps1
pwsh.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File test/win32/test_package.ps1
```

Expected: every command exits 0.

- [ ] **Step 2: Open a pull request**

Ask the maintainer before pushing. Then push `ci/release-channels` and open a pull request whose description says what users gain (downloadable tip builds, CI-built releases) and what was tested.

- [ ] **Step 3: Check the pull request's CI run**

Expected in the run:

- `scripts` has a passing `Test release scripts (5.1 and 7)` step.
- `release` logs `asset version: dev`, prints `update.json`, and uploads the `windows-package` artifact with `ghostty-windows-x64-dev.zip`, `SHA256SUMS.txt` and `update.json`.
- `publish-tip` is skipped.

Download the artifact, extract the inner ZIP on Windows and start `ghostty.exe` once.

- [ ] **Step 4: After the merge, check the first tip publish**

The maintainer merges. On the `main` run, expect `release` to log `Version string: '1.4.1-tip.<N>+<commit>'` and `publish-tip` to succeed. Then:

```bash
gh release view tip -R shiweis/ghostty-windows --json isPrerelease,name,assets --jq '{isPrerelease, name, assets: [.assets[].name]}'
curl -sL https://github.com/shiweis/ghostty-windows/releases/download/tip/update.json
gh api repos/shiweis/ghostty-windows/releases/latest --jq .tag_name
```

Expected: `isPrerelease` is `true` and the assets are `SHA256SUMS.txt`, `ghostty-windows-x64-tip.zip` and `update.json`; the manifest has `"channel": "tip"` and the version from the log; the latest release is still `win-v1.4.0`.

Download the ZIP and run `gh attestation verify ghostty-windows-x64-tip.zip -R shiweis/ghostty-windows`. Expected: `Verification succeeded!`

Watch the second tip publish too, since it is the first that moves an existing `tip` tag. If `git push --force origin refs/tags/tip` is refused with a message about the `workflows` permission, the job token may not move a tag across commits that change workflow files; the published tip is untouched in that case, because the tag moves before anything else. The fix is a token with workflow permission for that push (a GitHub App token or a fine-grained personal access token stored as a secret).

- [ ] **Step 5: At the next stable release, check the draft**

The first `win-vX.Y.Z` tag pushed after this merges is the first run of `windows-release.yml`. Expect a draft release with the changelog section as its notes and three assets, and `update.json` with `"channel": "stable"`. If the workflow fails, the tag can be deleted and pushed again after the fix; nothing is public until the draft is published.

---

## Changes made during execution

Code review of the finished tasks changed these points. The code in the
repository is authoritative where it differs from the listings above.

- **Task 1:** a change under `.github/` now counts as relevant to tip users,
  because workflow files hold the build's flags and the Zig version. The
  listing of `Test-TipRelevantChange` and its test above still show the
  earlier rule. The test also covers two more orderings and the exact notes
  text.
- **Tasks 1 and 2:** `Get-ReleaseChannel` returns `dev` for a version that
  is neither `X.Y.Z` nor `X.Y.Z-tip.N`, and such a package's `update.json`
  names a `dev` release, so a pull request or local package cannot pass for
  a tip build.
- **Task 2:** `package.ps1` checks `-Commit` before writing anything, rejects
  a version-shaped `-AssetVersion` that differs from the executable's
  version, and no longer lets cleanup hide an error. Its test changes a
  staged file between `stage` and `pack`, and checks the `-Tag` override,
  the default timestamp and the terminfo entries.
- **Task 3:** the stub `powershell.exe` in `test_package.py` prints a line
  of other output and CRLF line ends, as Windows PowerShell does, and can
  fail; the stub `bash` records the build arguments. The tests now fail when
  the wrapper stops trimming that output.
- **Task 4:** the `upstream` check pipes the executable's output through
  `Out-String`, because PowerShell does not wait for a GUI-subsystem program
  whose output is only assigned, and reports a failed run separately.
- **Task 5:** the listings above pass the tip version to `build.ps1` on a
  bare command line, where PowerShell splits `-Dversion-string=1.4.1-tip...`
  at the first dot. The workflow passes it as an array element instead. It
  also passes `-ExpectedVersion` for tag and tip builds, hands step outputs
  to scripts through environment variables, fetches full history only where
  the version needs it, waits for `core-tests`, publishes when the published
  manifest cannot be read, and moves the `tip` tag before it creates the
  release or removes `update.json`. The repository inherited a `tip` tag
  from upstream, so the first publish moves that tag from an upstream commit
  to `main`.
- **Task 6:** the tag check is case-sensitive and ASCII-only, and a rerun
  refreshes an existing draft and refuses to touch a published release.
- **Task 7:** the documentation says that a maintainer publishes the stable
  draft, when a tip publish is skipped, and that the attestation is checked
  with `gh attestation verify` rather than shipped as a file.
