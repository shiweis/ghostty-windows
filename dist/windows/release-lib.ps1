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
    # False when every changed path is documentation, a test or an image.
    # Such a change cannot alter the published tip build. Workflow files
    # count as relevant: they hold the build's flags and the Zig version.
    param([string[]]$Paths = @())
    foreach ($path in $Paths) {
        if (-not $path) { continue }
        $normal = $path.Replace('\', '/')
        if ($normal -like '*.md') { continue }
        if ($normal -match '^(docs|test|images)/') { continue }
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
