<#
.SYNOPSIS
Writes the winget and Scoop manifests of a stable release.

.DESCRIPTION
Fills the templates beside this script from the release's update.json:

  <OutDir>\winget\shiweis.GhostWin*.yaml   for microsoft/winget-pkgs
  <OutDir>\scoop\ghostwin.json             for a Scoop bucket

The package names are permanent: users and the package managers find GhostWin
by them.
#>
param(
    [Parameter(Mandatory = $true)][string]$UpdateJson,
    [Parameter(Mandatory = $true)][string]$OutDir
)

$ErrorActionPreference = 'Stop'
$utf8 = New-Object System.Text.UTF8Encoding $false

# ConvertFrom-Json of PowerShell 7 turns the time into a DateTime, and one of
# 5.1 does not, so the date is read from the text.
$text = [System.IO.File]::ReadAllText((Get-Item -LiteralPath $UpdateJson).FullName, $utf8)
$release = $text | ConvertFrom-Json
if ($release.schema -ne 1) { throw "Unknown update.json schema $($release.schema)" }
if ($release.channel -cne 'stable') { throw "Only stable releases are listed, not $($release.channel) $($release.version)." }
if (-not $release.assets.installer -or -not $release.assets.zip) { throw "Version $($release.version) has no installer or no ZIP." }
if ($text -notmatch '"published_at":\s*"(\d{4}-\d{2}-\d{2})T') { throw 'update.json has no publication date.' }

$values = @{
    VERSION          = $release.version
    DATE             = $Matches[1]
    NOTES_URL        = $release.notes_url
    INSTALLER_URL    = $release.assets.installer.url
    INSTALLER_SHA256 = $release.assets.installer.sha256.ToUpperInvariant()
    ZIP_URL          = $release.assets.zip.url
    ZIP_SHA256       = $release.assets.zip.sha256
}
foreach ($template in Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.in') {
    $content = [System.IO.File]::ReadAllText($template.FullName, $utf8)
    foreach ($name in $values.Keys) { $content = $content.Replace("@$name@", $values[$name]) }
    if ($content -cmatch '@[A-Z0-9_]+@') { throw "$($template.Name) has an unknown field $($Matches[0])" }
    $directory = Join-Path $OutDir $(if ($template.Name -like '*.yaml.in') { 'winget' } else { 'scoop' })
    New-Item -ItemType Directory -Force -Path $directory | Out-Null
    $path = Join-Path (Get-Item -LiteralPath $directory).FullName $template.BaseName
    [System.IO.File]::WriteAllText($path, $content, $utf8)
}
