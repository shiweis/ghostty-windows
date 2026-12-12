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

Pass -TimeoutSeconds to bound a run that may hang. At the limit the script
ends the test executable and every process it started, removes the
directory and exits with status 124. Do not bound the run with an outer
`timeout` instead: that ends PowerShell but not the tests, which keep
running, and their directory stays behind. Stopping the script with Ctrl+C
also ends the tests before the directory is removed.

Each run first removes ghostty-unit-* directories in %TEMP% that are more
than a day old, such as those of runs that were killed or kept.

Arguments that are not parameters of this script go to the test executable.
For example, --shard=0/4 runs every fourth test, starting with the first.

.EXAMPLE
From WSL, after building the application and then the test executable:

    powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$(wslpath -w test/win32/run_unit_tests.ps1)"

.EXAMPLE
Stop a run that has not finished after 15 minutes:

    powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$(wslpath -w test/win32/run_unit_tests.ps1)" -TimeoutSeconds 900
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
    # Ends the tests and exits with 124 after this many seconds. 0 waits
    # until they finish.
    [ValidateRange(0, [int]::MaxValue)]
    [int]$TimeoutSeconds = 0,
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
# EXPERIMENT (ci/unit-test-timing): stage without the bundled ConPTY so the
# tests fall back to the inbox console host, as under `zig build test`.
if ($env:GHOSTTY_EXPERIMENT_NO_CONPTY) { $runtimeFiles = @() }
$fixtures = @('src\terminal\snapshot\testdata', 'src\font\sprite\testdata', 'src\font\testdata')
foreach ($name in $runtimeFiles) {
    if (-not (Test-Path -LiteralPath (Join-Path $RuntimeDir $name) -PathType Leaf)) {
        [Console]::Error.WriteLine("Missing $name in $RuntimeDir. Build the application first, or pass -RuntimeDir.")
        exit 2
    }
}

# Quote an argument for the command line of the test executable.
function ConvertTo-CommandLineArgument([string]$value) {
    if ($value.Length -gt 0 -and $value -notmatch '[\s"]') { return $value }
    # Double the backslashes that precede a quote or the closing quote.
    $value = [regex]::Replace($value, '(\\*)"', '$1$1\"')
    $value = [regex]::Replace($value, '(\\+)$', '$1$1')
    return '"' + $value + '"'
}

# End the test executable and the processes it started, if it still runs.
function Stop-TestProcess {
    if ($null -eq $process -or $process.HasExited) { return }
    $taskkill = New-Object System.Diagnostics.ProcessStartInfo
    $taskkill.FileName = Join-Path $env:SystemRoot 'System32\taskkill.exe'
    $taskkill.Arguments = '/PID ' + $process.Id + ' /T /F'
    $taskkill.UseShellExecute = $false
    $taskkill.CreateNoWindow = $true
    $taskkill.RedirectStandardOutput = $true
    $taskkill.RedirectStandardError = $true
    try {
        $killer = [System.Diagnostics.Process]::Start($taskkill)
        $null = $killer.StandardOutput.ReadToEnd() + $killer.StandardError.ReadToEnd()
        $killer.WaitForExit()
    } catch {
        Write-Warning "taskkill failed: $($_.Exception.Message)"
    }
    if (-not $process.WaitForExit(5000)) {
        try { $process.Kill() } catch { }
        Write-Warning "The test process $($process.Id) may still be running."
    }
}

$tempDir = [System.IO.Path]::GetTempPath()
# Remove the directories of runs that were killed or kept. A day is long
# enough that no concurrent run still uses one.
$staleBefore = [DateTime]::UtcNow.AddDays(-1)
try {
    Get-ChildItem -LiteralPath $tempDir -Directory -Filter 'ghostty-unit-*' -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^ghostty-unit-[0-9a-f]{32}$' -and $_.LastWriteTimeUtc -lt $staleBefore } |
        ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue }
} catch {
    Write-Warning "Could not remove old staging directories: $($_.Exception.Message)"
}

$stage = Join-Path $tempDir ('ghostty-unit-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $stage | Out-Null
Write-Host "Staging directory: $stage"
$exitCode = 1
$process = $null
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

    # Start the tests directly, sharing this console, so that the script
    # keeps a handle with which it can end them.
    $start = New-Object System.Diagnostics.ProcessStartInfo
    $start.FileName = $stagedExe
    $start.Arguments = (@($TestArgs | ForEach-Object { ConvertTo-CommandLineArgument $_ }) -join ' ')
    $start.WorkingDirectory = $stage
    $start.UseShellExecute = $false
    $process = [System.Diagnostics.Process]::Start($start)
    $deadline = if ($TimeoutSeconds -gt 0) { [DateTime]::UtcNow.AddSeconds($TimeoutSeconds) } else { [DateTime]::MaxValue }
    # Wait in short steps so that Ctrl+C can interrupt the script.
    while (-not $process.WaitForExit(200)) {
        if ([DateTime]::UtcNow -ge $deadline) { break }
    }
    if ($process.HasExited) {
        $process.WaitForExit()
        $exitCode = $process.ExitCode
    } else {
        [Console]::Error.WriteLine("The tests did not finish within $TimeoutSeconds seconds. Stopping them.")
        Stop-TestProcess
        $exitCode = 124
    }
} finally {
    # An interrupted script, for example by Ctrl+C, gets here while the
    # tests still run.
    Stop-TestProcess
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
