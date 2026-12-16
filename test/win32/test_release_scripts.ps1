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
Assert-Equal 1 (Compare-ReleaseVersion '1.4.1' '1.4.1-tip.49+aaa') 'the patch release follows its tip builds'
Assert-Equal 1 (Compare-ReleaseVersion '1.4.1-tip.10+aaa' '1.4.1-tip.9+bbb') 'a higher tip number is newer'
Assert-Throws { Compare-ReleaseVersion '1.4.1-main+abc' '1.4.0' } 'Not a release version' 'development version'

Assert-Equal 'stable' (Get-ReleaseChannel '1.5.0') 'stable channel'
Assert-Equal 'tip' (Get-ReleaseChannel '1.4.1-tip.3+abc') 'tip channel'
Assert-Equal 'tip' (Get-ReleaseChannel '1.4.1-tip.3') 'tip channel without a commit'
Assert-Equal 'dev' (Get-ReleaseChannel '1.4.1-main+abc') 'a development build is neither tip nor stable'
Assert-Equal 'dev' (Get-ReleaseChannel '1.5.0-rc.1+abc') 'a release candidate is a development build'
Assert-Equal 'dev' (Get-ReleaseChannel '1.4.1-tip.x+abc') 'a tip version needs a number'
Assert-Equal 'stable' (Get-ReleaseChannel '1.5.0+abc') 'stable channel with build metadata'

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
$quiet = @('README.md', 'docs/a/b.md', 'test/win32/x.ps1', 'images/x.png', 'docs\x.txt')
Assert-Equal $false (Test-TipRelevantChange $quiet) 'documentation, tests and images'
Assert-Equal $true (Test-TipRelevantChange @('.github/workflows/windows-ci.yml')) 'workflow change'
$site = @('site/content/index.md', 'site/build.mjs', 'site\wrangler.jsonc', '.github/workflows/site.yml')
Assert-Equal $false (Test-TipRelevantChange $site) 'project site and its workflow'
Assert-Equal $true (Test-TipRelevantChange @('site/build.mjs', 'src/main.zig')) 'site and source change'
Assert-Equal $true (Test-TipRelevantChange @('website/index.html', 'sites/x')) 'a path that only starts like the site'
Assert-Equal $true (Test-TipRelevantChange @('README.md', 'src/main.zig')) 'source change'
Assert-Equal $true (Test-TipRelevantChange @('dist/windows/package.ps1')) 'packaging change'
Assert-Equal $false (Test-TipRelevantChange @()) 'no change'

$notes = New-TipReleaseNotes -Version '1.4.1-tip.49+51f30742d' -Commit ('5' * 40) -Repository 'owner/repo' `
    -StableTag 'win-v1.4.0' -Unreleased '- One fix.'
foreach ($expected in '1.4.1-tip.49+51f30742d', "https://github.com/owner/repo/compare/win-v1.4.0...$('5' * 40)", '- One fix.', 'not signed') {
    if (-not $notes.Contains($expected)) { throw "Tip release notes do not contain '$expected'." }
}

$plain = New-TipReleaseNotes -Version '1.4.1-tip.2+abcdef012' -Commit ('a' * 40) -Repository 'owner/repo' -StableTag 'win-v1.4.0'
$expectedPlain = @(
    'Pre-release build of `main`, replaced by every change that passes CI. It is not signed.',
    '',
    '- Version: `1.4.1-tip.2+abcdef012`',
    "- Commit: [aaaaaaaaa](https://github.com/owner/repo/commit/$('a' * 40))",
    "- Changes since win-v1.4.0: [compare](https://github.com/owner/repo/compare/win-v1.4.0...$('a' * 40))",
    '',
    'Run `ghostwin-x64-tip-setup.exe` to install, or extract `ghostwin-x64-tip.zip` and run `ghostwin.exe`.',
    'Check a download with `gh attestation verify <file> -R owner/repo`.'
) -join "`n"
Assert-Equal $expectedPlain $plain 'tip release notes without changelog text'

# Promoting a tip build: the next version, the changelog section and the
# version resource are written by the Windows Promote workflow.
Assert-Equal '1.4.1' (Get-NextReleaseVersion -LastTag 'win-v1.4.0' -Bump patch) 'next patch version'
Assert-Equal '1.5.0' (Get-NextReleaseVersion -LastTag 'win-v1.4.3' -Bump minor) 'next minor version'
Assert-Equal '2.0.0' (Get-NextReleaseVersion -LastTag 'win-v1.4.3' -Bump major) 'next major version'
Assert-Equal '1.9.10' (Get-NextReleaseVersion -LastTag "win-v1.9.9`n" -Bump patch) 'numbers step as numbers'
Assert-Throws { Get-NextReleaseVersion -LastTag 'v1.4.0' -Bump patch } 'Not a release tag' 'upstream tag as the last release'
Assert-Throws { Get-NextReleaseVersion -LastTag 'win-v1.4.0' -Bump huge } 'huge' 'unknown version step'

$dash = [char]0x2014
$utf8 = New-Object System.Text.UTF8Encoding $false
$promote = Join-Path ([System.IO.Path]::GetTempPath()) ('ghostty-promote-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $promote | Out-Null
try {
    $log = Join-Path $promote 'CHANGELOG.md'
    $before = "# Changelog`n`nIntro.`n`n## Unreleased`n`n### Windows Fixes`n`n- One fix.`n`n" +
        "## win-v1.4.0 $dash 2026-11-24`n`nOlder.`n"
    [System.IO.File]::WriteAllText($log, $before, $utf8)
    Set-ChangelogRelease -Path $log -Tag 'win-v1.4.1' -Date '2026-12-20'
    $after = "# Changelog`n`nIntro.`n`n## Unreleased`n`n## win-v1.4.1 $dash 2026-12-20`n`n### Windows Fixes`n`n- One fix.`n`n" +
        "## win-v1.4.0 $dash 2026-11-24`n`nOlder.`n"
    Assert-Equal $after ([System.IO.File]::ReadAllText($log)) 'the unreleased section becomes the release section'
    Assert-Equal "### Windows Fixes`n`n- One fix." (Get-ChangelogSection -Path $log -Heading 'win-v1.4.1') 'the release section is found by its tag'
    Assert-Equal '' (Get-ChangelogSection -Path $log -Heading 'Unreleased') 'a new empty unreleased section'
    $bytes = [System.IO.File]::ReadAllBytes($log)
    if ($bytes[0] -eq 0xEF -or ($bytes -contains 13)) { throw 'The changelog gained a byte order mark or carriage returns.' }

    # Nothing to release, a release that exists, and a bad date leave the file alone.
    Assert-Throws { Set-ChangelogRelease -Path $log -Tag 'win-v1.4.2' -Date '2026-12-21' } 'nothing under' 'empty unreleased section'
    [System.IO.File]::WriteAllText($log, $before, $utf8)
    Assert-Throws { Set-ChangelogRelease -Path $log -Tag 'win-v1.4.0' -Date '2026-12-21' } 'already has' 'existing release section'
    Assert-Throws { Set-ChangelogRelease -Path $log -Tag 'win-v1.4.1' -Date '21 Dec' } 'YYYY-MM-DD' 'malformed date'
    Assert-Throws { Set-ChangelogRelease -Path $log -Tag 'tip' -Date '2026-12-21' } 'Not a release tag' 'malformed tag'
    Assert-Equal $before ([System.IO.File]::ReadAllText($log)) 'a refused release leaves the changelog unchanged'

    # A heading the rewrite would not find stops it before anything is written.
    foreach ($odd in '## Unreleased (since win-v1.4.0)', '## unreleased', '## Pending') {
        $oddText = $before.Replace('## Unreleased', $odd)
        [System.IO.File]::WriteAllText($log, $oddText, $utf8)
        Assert-Throws { Set-ChangelogRelease -Path $log -Tag 'win-v1.4.1' -Date '2026-12-20' } 'Unreleased' "heading '$odd'"
        Assert-Equal $oddText ([System.IO.File]::ReadAllText($log)) "heading '$odd' leaves the changelog unchanged"
    }
    $twice = $before + "`n## Unreleased`n`n- Again.`n"
    [System.IO.File]::WriteAllText($log, $twice, $utf8)
    Assert-Throws { Set-ChangelogRelease -Path $log -Tag 'win-v1.4.1' -Date '2026-12-20' } 'exactly one' 'two unreleased headings'
    Assert-Equal $twice ([System.IO.File]::ReadAllText($log)) 'two unreleased headings leave the changelog unchanged'

    # Headings without an entry are nothing to release.
    $bare = $before.Replace("- One fix.`n`n", '')
    [System.IO.File]::WriteAllText($log, $bare, $utf8)
    Assert-Throws { Set-ChangelogRelease -Path $log -Tag 'win-v1.4.1' -Date '2026-12-20' } 'nothing under' 'an unreleased section with headings only'
    Assert-Equal $false (Test-ChangelogEntries "### Windows Fixes`n`nSome prose.") 'a section without a list has no entries'
    Assert-Equal $false (Test-ChangelogEntries '') 'an empty section has no entries'
    Assert-Equal $true (Test-ChangelogEntries "### Windows Fixes`n`n- One fix.") 'a section with a list item has entries'

    [System.IO.File]::WriteAllText($log, $before.Replace("`n", "`r`n"), $utf8)
    Set-ChangelogRelease -Path $log -Tag 'win-v1.4.1' -Date '2026-12-20'
    Assert-Equal $after.Replace("`n", "`r`n") ([System.IO.File]::ReadAllText($log)) 'CRLF line ends are kept'

    # The real resource file: only its four fallback version values change.
    $rc = Join-Path $promote 'ghostty.rc'
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot '..\..\dist\windows\ghostty.rc') -Destination $rc
    $original = [System.IO.File]::ReadAllText($rc)
    Set-ResourceVersion -Path $rc -Version '12.34.5'
    $changed = [System.IO.File]::ReadAllText($rc)
    foreach ($expected in 'FILEVERSION    12,34,5,0', 'PRODUCTVERSION 12,34,5,0',
        'VALUE "FileVersion",      "12.34.5.0"', 'VALUE "ProductVersion",   "12.34.5.0"') {
        if (-not $changed.Contains($expected)) { throw "The resource file is missing: $expected" }
    }
    $originalLines = $original -split "`n"
    $changedLines = $changed -split "`n"
    Assert-Equal $originalLines.Length $changedLines.Length 'the resource file keeps its line count'
    $different = @(0..($originalLines.Length - 1) | Where-Object { $originalLines[$_] -cne $changedLines[$_] })
    Assert-Equal 4 $different.Length 'only the four version lines change'
    $rcBytes = [System.IO.File]::ReadAllBytes($rc)
    if ($rcBytes[0] -eq 0xEF) { throw 'The resource file gained a byte order mark.' }
    if (-not $changed.Contains("GhostWin $dash application resources")) { throw 'The resource file lost its non-ASCII text.' }
    Set-ResourceVersion -Path $rc -Version '12.34.5'
    Assert-Equal $changed ([System.IO.File]::ReadAllText($rc)) 'setting the same version again changes nothing'
    Assert-Throws { Set-ResourceVersion -Path $rc -Version '1.5' } 'Not a release version' 'malformed resource version'
    Assert-Throws { Set-ResourceVersion -Path $rc -Version '1.5.0-tip.1' } 'Not a release version' 'pre-release resource version'
    [System.IO.File]::WriteAllText($rc, "FILEVERSION 1,4,0,0`n", $utf8)
    Assert-Throws { Set-ResourceVersion -Path $rc -Version '1.5.0' } 'PRODUCTVERSION' 'a resource file without the expected fields'
} finally {
    if (Test-Path -LiteralPath $promote) { Remove-Item -LiteralPath $promote -Recurse -Force }
}

Write-Output "PowerShell $($PSVersionTable.PSVersion) release script checks passed."
