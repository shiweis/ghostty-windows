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
    'Download `ghostty-windows-x64-tip.zip`, extract it and run `ghostty.exe`.',
    'Check a download with `gh attestation verify <file> -R owner/repo`.'
) -join "`n"
Assert-Equal $expectedPlain $plain 'tip release notes without changelog text'

Write-Output "PowerShell $($PSVersionTable.PSVersion) release script checks passed."
