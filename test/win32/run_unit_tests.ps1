<#
.SYNOPSIS
Runs the Windows unit-test executable from a temporary local directory.

.DESCRIPTION
The unit tests need three things that a build output directory or a WSL
checkout does not provide:

- a local Windows working directory, because file-loading security tests
  reject UNC paths
- the ConPTY runtime beside the executable
- the snapshot and font reference fixtures

This script copies all of them into a new directory under %TEMP%, runs the
tests there, and then removes the directory, even when the tests fail. Pass
-Keep to leave the directory for inspection; remove it yourself afterwards.

Arguments that are not parameters of this script go to the test executable.
For example, --shard=0/4 runs every fourth test, starting with the first.

.EXAMPLE
From WSL, after building the application and then the test executable:

    powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$(wslpath -w test/win32/run_unit_tests.ps1)"
#>
[CmdletBinding(PositionalBinding = $false)]
param(
    # Defaults to zig-out\bin\ghostty-test.exe in this checkout.
    [string]$TestExe,
    # Holds conpty.dll and OpenConsole.exe, which an application build installs
    # in zig-out\bin.
    [string]$RuntimeDir,
    # The checkout that holds the reference fixtures; defaults to this one.
    [string]$RepoDir,
    [switch]$Keep,
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$TestArgs = @()
)

$ErrorActionPreference = 'Stop'
# Windows PowerShell 5.1 leaves $PSScriptRoot empty in the parameter defaults
# of an advanced script, so resolve the defaults here.
$checkout = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
if (-not $RepoDir) { $RepoDir = $checkout }
if (-not $TestExe) { $TestExe = Join-Path $checkout 'zig-out\bin\ghostty-test.exe' }
if (-not $RuntimeDir) { $RuntimeDir = Join-Path $checkout 'zig-out\bin' }
if (-not (Test-Path -LiteralPath $TestExe -PathType Leaf)) {
    [Console]::Error.WriteLine("Missing $TestExe. Build it with test-build -Demit-test-exe=true, or pass -TestExe.")
    exit 2
}
$TestExe = (Get-Item -LiteralPath $TestExe).FullName
$RepoDir = (Get-Item -LiteralPath $RepoDir).FullName
$runtimeFiles = @('conpty.dll', 'OpenConsole.exe')
$fixtures = @('src\terminal\snapshot\testdata', 'src\font\sprite\testdata', 'src\font\testdata')
foreach ($name in $runtimeFiles) {
    if (-not (Test-Path -LiteralPath (Join-Path $RuntimeDir $name) -PathType Leaf)) {
        [Console]::Error.WriteLine("Missing $name in $RuntimeDir. Build the application first, or pass -RuntimeDir.")
        exit 2
    }
}

$stage = Join-Path ([System.IO.Path]::GetTempPath()) ('ghostty-unit-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $stage | Out-Null
Write-Host "Staging directory: $stage"
$exitCode = 1
try {
    # The staged name keeps the extension, so a test can substitute a batch file.
    $stagedExe = Join-Path $stage ('ghostty-unit' + [System.IO.Path]::GetExtension($TestExe))
    Copy-Item -LiteralPath $TestExe -Destination $stagedExe
    # Failure traces need the program database to name source files and lines.
    $programDatabase = [System.IO.Path]::ChangeExtension($TestExe, '.pdb')
    if (Test-Path -LiteralPath $programDatabase -PathType Leaf) {
        Copy-Item -LiteralPath $programDatabase -Destination $stage
    }
    foreach ($name in $runtimeFiles) {
        Copy-Item -LiteralPath (Join-Path $RuntimeDir $name) -Destination $stage
    }
    foreach ($fixture in $fixtures) {
        $destination = Join-Path $stage $fixture
        New-Item -ItemType Directory -Path (Split-Path -Parent $destination) -Force | Out-Null
        Copy-Item -LiteralPath (Join-Path $RepoDir $fixture) -Destination $destination -Recurse
    }

    Push-Location -LiteralPath $stage
    try {
        & $stagedExe @TestArgs
        $exitCode = $LASTEXITCODE
    } finally {
        Pop-Location
    }
} finally {
    if ($Keep) {
        Write-Host "Kept the staging directory: $stage"
    } else {
        # Antivirus scanning can hold a file for a moment after the tests exit.
        for ($attempt = 1; Test-Path -LiteralPath $stage; $attempt++) {
            try {
                Remove-Item -LiteralPath $stage -Recurse -Force
            } catch {
                if ($attempt -ge 10) {
                    Write-Warning "Could not remove the staging directory ${stage}: $($_.Exception.Message)"
                    break
                }
                Start-Sleep -Milliseconds 500
            }
        }
    }
}
exit $exitCode
