# Helpers for the Windows release workflows. Dot-source this file; loading
# it has no side effects, and only the two Set- functions write a file. It
# runs under Windows PowerShell 5.1 and PowerShell 7, on Windows and on the
# Linux runners, so it stays ASCII.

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
    # The channel a package belongs to. build_config.release_channel calls
    # every pre-release build tip; here only a published tip version is, so
    # that the manifest of a development build cannot pass for a tip one.
    param([Parameter(Mandatory = $true)][string]$Version)
    if ($Version -match '^\d+\.\d+\.\d+(\+|$)') { return 'stable' }
    if ($Version -match '^\d+\.\d+\.\d+-tip\.\d+(\+|$)') { return 'tip' }
    return 'dev'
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
    # False when every changed path is documentation, a test, an image or
    # part of the project site. Such a change cannot alter the published tip
    # build. Workflow files count as relevant: they hold the build's flags
    # and the Zig version. The site's own workflow builds no binary.
    param([string[]]$Paths = @())
    foreach ($path in $Paths) {
        if (-not $path) { continue }
        $normal = $path.Replace('\', '/')
        if ($normal -like '*.md') { continue }
        if ($normal -match '^(docs|test|images|site)/') { continue }
        if ($normal -eq '.github/workflows/site.yml') { continue }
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
        'Run `ghostwin-x64-tip-setup.exe` to install, or extract `ghostwin-x64-tip.zip` and run `ghostwin.exe`.',
        "Check a download with ``gh attestation verify <file> -R $Repository``."
    )
    if ($Unreleased) {
        $lines += @('', '## Changes since the last stable release', '', $Unreleased)
    }
    $lines -join "`n"
}

function Get-NextReleaseVersion {
    # The version that follows the last stable tag: a patch, or a minor or
    # major for the first release on a new upstream release line.
    param(
        [Parameter(Mandatory = $true)][string]$LastTag,
        [Parameter(Mandatory = $true)][ValidateSet('patch', 'minor', 'major')][string]$Bump
    )
    $match = [regex]::Match($LastTag.Trim(), '^win-v([0-9]+)\.([0-9]+)\.([0-9]+)$')
    if (-not $match.Success) { throw "Not a release tag: $LastTag" }
    $major = [long]$match.Groups[1].Value
    $minor = [long]$match.Groups[2].Value
    $patch = [long]$match.Groups[3].Value
    switch ($Bump) {
        'major' { return '{0}.0.0' -f ($major + 1) }
        'minor' { return '{0}.{1}.0' -f $major, ($minor + 1) }
        default { return '{0}.{1}.{2}' -f $major, $minor, ($patch + 1) }
    }
}

function Test-ChangelogEntries {
    # True when a changelog section, as Get-ChangelogSection returns it,
    # lists at least one entry. Headings alone are nothing to release.
    param([string]$Section = '')
    return [bool]($Section -match '(?m)^[ \t]*[-*] ')
}

function Set-ChangelogRelease {
    # Turn the `## Unreleased` section of CHANGELOG.md into the section of a
    # release, and leave an empty `## Unreleased` above it. The file is
    # written only when every check has passed.
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Tag,
        [Parameter(Mandatory = $true)][string]$Date
    )
    if ($Tag -cnotmatch '^win-v[0-9]+\.[0-9]+\.[0-9]+$') { throw "Not a release tag: $Tag" }
    if ($Date -cnotmatch '^[0-9]{4}-[0-9]{2}-[0-9]{2}$') { throw "The release date must be YYYY-MM-DD, not $Date" }
    $full = (Get-Item -LiteralPath $Path).FullName
    $text = [System.IO.File]::ReadAllText($full)
    if ($text -match ('(?m)^## ' + [regex]::Escape($Tag) + '(\s|$)')) { throw "CHANGELOG already has a section for $Tag" }
    # Exactly this heading, once: with anything else the text below would go
    # to the wrong place. The group holds the carriage return of a CRLF
    # file, so the new lines end the way the others do.
    $headings = [regex]::Matches($text, '(?m)^## Unreleased[ \t]*(\r?)$')
    if ($headings.Count -ne 1) {
        throw "CHANGELOG needs exactly one plain '## Unreleased' heading, found $($headings.Count)"
    }
    if (-not (Test-ChangelogEntries (Get-ChangelogSection -Path $full -Heading 'Unreleased'))) {
        throw 'CHANGELOG has nothing under Unreleased'
    }
    $heading = $headings[0]
    $return = $heading.Groups[1].Value
    $eol = $return + "`n"
    $release = "## Unreleased$eol$eol## $Tag $([char]0x2014) $Date$return"
    $text = $text.Substring(0, $heading.Index) + $release + $text.Substring($heading.Index + $heading.Length)
    [System.IO.File]::WriteAllText($full, $text, (New-Object System.Text.UTF8Encoding $false))
}

function Set-ResourceVersion {
    # Write a release version into the four fallback values of ghostty.rc.
    # The build passes the real version in; these values serve the resource
    # file when it is compiled without the build.
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Version
    )
    if ($Version -cnotmatch '^[0-9]+\.[0-9]+\.[0-9]+$') { throw "Not a release version: $Version" }
    $commas = $Version.Replace('.', ',') + ',0'
    $dots = "$Version.0"
    $fields = [ordered]@{
        'FILEVERSION'      = @('(?m)^(FILEVERSION[ \t]+)[0-9]+,[0-9]+,[0-9]+,[0-9]+', ('${1}' + $commas))
        'PRODUCTVERSION'   = @('(?m)^(PRODUCTVERSION[ \t]+)[0-9]+,[0-9]+,[0-9]+,[0-9]+', ('${1}' + $commas))
        '"FileVersion"'    = @('(VALUE "FileVersion",[ \t]+")[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(")', ('${1}' + $dots + '${2}'))
        '"ProductVersion"' = @('(VALUE "ProductVersion",[ \t]+")[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(")', ('${1}' + $dots + '${2}'))
    }
    $full = (Get-Item -LiteralPath $Path).FullName
    $text = [System.IO.File]::ReadAllText($full)
    foreach ($name in $fields.Keys) {
        $pattern = [regex]$fields[$name][0]
        $count = $pattern.Matches($text).Count
        if ($count -ne 1) { throw "Expected one fallback $name value in $Path, found $count" }
        $text = $pattern.Replace($text, $fields[$name][1])
    }
    [System.IO.File]::WriteAllText($full, $text, (New-Object System.Text.UTF8Encoding $false))
}
