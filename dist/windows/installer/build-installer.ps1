<#
.SYNOPSIS
Compiles ghostwin.iss with Inno Setup.

.DESCRIPTION
Looks for ISCC.exe in -Iscc, then GHOSTWIN_ISCC, then Inno Setup's usual
directories. Prints the path of the installer, or nothing when Inno Setup is
not installed and -Required is not given.
#>
param(
    # The staged portable files.
    [Parameter(Mandatory = $true)][string]$SourceDir,
    [Parameter(Mandatory = $true)][string]$Version,
    # A local Windows directory.
    [Parameter(Mandatory = $true)][string]$OutDir,
    [Parameter(Mandatory = $true)][string]$FileName,
    [string]$Iscc = '',
    [switch]$Required,
    # Extra preprocessor defines, for tests.
    [hashtable]$Define = @{}
)

$ErrorActionPreference = 'Stop'
$candidates = if ($Iscc) { @($Iscc) } elseif ($env:GHOSTWIN_ISCC) { @($env:GHOSTWIN_ISCC) } else {
    foreach ($base in ${env:ProgramFiles(x86)}, $env:ProgramFiles, "$env:LOCALAPPDATA\Programs") {
        if ($base) { Join-Path $base 'Inno Setup 6\ISCC.exe' }
    }
}
$compiler = $candidates | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
if (-not $compiler) {
    if ($Required -or $Iscc -or $env:GHOSTWIN_ISCC) { throw "Inno Setup was not found in: $($candidates -join '; ')" }
    return
}
$match = [regex]::Match($Version, '^(\d+)\.(\d+)\.(\d+)(?:[-+][0-9A-Za-z.+-]+)?$')
if (-not $match.Success) { throw "Invalid version: $Version" }
$numeric = '{0}.{1}.{2}.0' -f $match.Groups[1].Value, $match.Groups[2].Value, $match.Groups[3].Value

# The checkout may be a WSL path. Compile from a local directory.
$work = Join-Path ([System.IO.Path]::GetTempPath()) ('ghostwin-iscc-' + [guid]::NewGuid().ToString('N'))
try {
    New-Item -ItemType Directory -Path $work | Out-Null
    New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'ghostwin.iss'), (Join-Path $PSScriptRoot '..\ghostty.ico') -Destination $work
    $arguments = @(
        "/O$((Get-Item -LiteralPath $OutDir).FullName)", "/F$FileName",
        "/DAppVersion=$Version", "/DNumericVersion=$numeric",
        "/DSourceDir=$((Get-Item -LiteralPath $SourceDir).FullName)", "/DIconFile=$work\ghostty.ico"
    )
    foreach ($name in $Define.Keys) { $arguments += "/D$name=$($Define[$name])" }
    $log = & $compiler @arguments (Join-Path $work 'ghostwin.iss') 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "Inno Setup failed (exit $LASTEXITCODE): $log" }
    # ISCC.exe has no version resource; it prints the version.
    $engine = [regex]::Match($log, 'Compiler engine version: ([^\r\n]+)').Groups[1].Value
    Write-Host "Compiled $FileName.exe with $engine"
    Join-Path (Get-Item -LiteralPath $OutDir).FullName "$FileName.exe"
} finally {
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}
