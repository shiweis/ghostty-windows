param(
    [string]$RunnerPath = (Join-Path $PSScriptRoot 'run_unit_tests.ps1')
)

# Run with -NoProfile under Windows PowerShell 5.1 or PowerShell 7. Batch
# files stand in for the test executable; no window opens and no input is sent.
$ErrorActionPreference = 'Stop'

function Assert-True($condition, [string]$description) {
    if (-not $condition) { throw $description }
    Write-Output "PASS=$description"
}

function Write-Fixture([string]$path, [string]$content) {
    [System.IO.Directory]::CreateDirectory((Split-Path -Parent $path)) | Out-Null
    [System.IO.File]::WriteAllText($path, $content)
}

# Run the script in a new process of this engine, as a WSL caller does.
# $tempDir, when given, replaces %TEMP% for that process.
function Invoke-Runner([string[]]$arguments, [string]$tempDir) {
    # Windows PowerShell 5.1 turns redirected native stderr into errors.
    $ErrorActionPreference = 'Continue'
    $engine = (Get-Process -Id $PID).Path
    $savedTmp, $savedTemp = $env:TMP, $env:TEMP
    if ($tempDir) { $env:TMP, $env:TEMP = $tempDir, $tempDir }
    try {
        $output = & $engine -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $RunnerPath @arguments 2>&1 |
            ForEach-Object { "$_" }
        $exitCode = $LASTEXITCODE
    } finally {
        $env:TMP, $env:TEMP = $savedTmp, $savedTemp
    }
    [pscustomobject]@{ ExitCode = $exitCode; Output = @($output) }
}

function Wait-Until([scriptblock]$condition, [int]$seconds = 10) {
    $deadline = (Get-Date).AddSeconds($seconds)
    while (-not (& $condition)) {
        if ((Get-Date) -gt $deadline) { return $false }
        Start-Sleep -Milliseconds 100
    }
    return $true
}

# The processes of the slow stand-in: its cmd.exe, whose command line names
# the staging directory, and ping, whose packet size is the given marker.
function Get-StandInProcesses([string]$stage, [int]$marker) {
    @(Get-CimInstance Win32_Process | Where-Object {
        $_.CommandLine -and ($_.CommandLine.Contains($stage) -or $_.CommandLine -match "-l $marker ")
    })
}

function Get-StagePath($result, [string]$prefix) {
    $line = $result.Output | Where-Object { $_.StartsWith($prefix) } | Select-Object -First 1
    if ($null -eq $line) { throw "No '$prefix' line in: $($result.Output -join ' / ')" }
    $line.Substring($prefix.Length)
}

$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('ghostty-unit-stage-test-' + [guid]::NewGuid().ToString('N'))
$repo = Join-Path $testRoot 'repo'
$runtime = Join-Path $testRoot 'runtime'
$emptyRuntime = Join-Path $testRoot 'no runtime'
$record = Join-Path $testRoot 'record.txt'
$fakeTests = Join-Path $testRoot 'bin\ghostty-test.cmd'
$slowTests = Join-Path $testRoot 'bin\ghostty-slow.cmd'
$sweepTemp = Join-Path $testRoot 'temp'
try {
    Write-Fixture (Join-Path $repo 'src\terminal\snapshot\testdata\screen.txt') 'snapshot'
    Write-Fixture (Join-Path $repo 'src\font\sprite\testdata\sprite.png') 'sprite'
    Write-Fixture (Join-Path $repo 'src\font\testdata\font.ttf') 'font'
    Write-Fixture (Join-Path $repo 'test\fuzz-libghostty\corpus\stream-cmin\input') 'corpus'
    Write-Fixture (Join-Path $runtime 'conpty.dll') 'console library'
    Write-Fixture (Join-Path $runtime 'OpenConsole.exe') 'console host'
    Write-Fixture ([System.IO.Path]::ChangeExtension($fakeTests, '.pdb')) 'program database'
    [System.IO.Directory]::CreateDirectory($emptyRuntime) | Out-Null
    # The stand-in checks its staged neighbors, records where it ran and with
    # which arguments, and exits with a status the runner must pass on.
    Write-Fixture $fakeTests (@(
        '@echo off',
        'for %%f in (conpty.dll OpenConsole.exe ghostty-test.pdb src\terminal\snapshot\testdata\screen.txt src\font\sprite\testdata\sprite.png src\font\testdata\font.ttf test\fuzz-libghostty\corpus\stream-cmin\input) do if not exist %%f exit /b 9',
        '> "%~1" echo %CD%',
        '>> "%~1" echo %*',
        '>> "%~1" echo [%~2]',
        'exit /b 7'
    ) -join "`r`n")
    # The slow stand-in records where it runs, then waits in ping for about
    # 90 seconds, which bounds a stray process if a check below fails.
    Write-Fixture $slowTests (@(
        '@echo off',
        '> "%~1" echo %CD%',
        'ping -n 90 -l %2 127.0.0.1 > nul',
        'exit /b 0'
    ) -join "`r`n")

    $result = Invoke-Runner @('-TestExe', $fakeTests, '-RuntimeDir', $runtime, '-RepoDir', $repo, $record, 'two words', '--shard=3/7')
    Assert-True ($result.ExitCode -eq 7) "the runner returns the test status (got $($result.ExitCode))"
    $stage = Get-StagePath $result 'Staging directory: '
    $lines = [System.IO.File]::ReadAllLines($record)
    Assert-True ($lines[0] -eq $stage) 'tests run inside the staging directory with the runtime, program database and fixtures'
    Assert-True ($lines[0].StartsWith([System.IO.Path]::GetTempPath()) -and -not $lines[0].StartsWith('\\')) 'the staging directory is a local temporary directory'
    Assert-True ($lines[1].Contains('--shard=3/7') -and $lines[2] -eq '[two words]') 'arguments for the tests reach the test executable'
    Assert-True (-not (Test-Path -LiteralPath $stage)) 'the staging directory is removed after the tests finish'

    # A run that outlives -TimeoutSeconds is ended with everything it started.
    [System.IO.File]::Delete($record)
    $marker = Get-Random -Minimum 1000 -Maximum 65000
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $result = Invoke-Runner @('-TestExe', $slowTests, '-RuntimeDir', $runtime, '-RepoDir', $repo, '-TimeoutSeconds', '3', $record, "$marker")
    $watch.Stop()
    $stage = Get-StagePath $result 'Staging directory: '
    Assert-True ($result.ExitCode -eq 124 -and $watch.Elapsed.TotalSeconds -lt 60) "a run past -TimeoutSeconds exits early with 124 (got $($result.ExitCode) after $([int]$watch.Elapsed.TotalSeconds) s)"
    Assert-True ((Test-Path -LiteralPath $record) -and [System.IO.File]::ReadAllLines($record)[0] -eq $stage) 'the slow stand-in was running at the time limit'
    Assert-True (($result.Output -join ' ').Contains('did not finish within 3 seconds')) 'the time limit is reported'
    Assert-True (Wait-Until { @(Get-StandInProcesses $stage $marker).Count -eq 0 }) 'the time limit ends the tests and the processes they started'
    Assert-True (-not (Test-Path -LiteralPath $stage)) 'the time limit removes the staging directory'

    # Stopping the runner, as Ctrl+C does, ends the tests before it removes
    # the staging directory. This runs the script in this process.
    [System.IO.File]::Delete($record)
    $marker = Get-Random -Minimum 1000 -Maximum 65000
    $runner = [powershell]::Create()
    try {
        $null = $runner.AddCommand($RunnerPath).AddParameter('TestExe', $slowTests).AddParameter('RuntimeDir', $runtime).
            AddParameter('RepoDir', $repo).AddArgument($record).AddArgument("$marker")
        $null = $runner.BeginInvoke()
        Assert-True (Wait-Until { Test-Path -LiteralPath $record } 30) 'the slow stand-in starts under the runner'
        $stage = [System.IO.File]::ReadAllLines($record)[0]
        Assert-True (Wait-Until { @(Get-StandInProcesses $stage $marker).Count -ge 2 }) 'the slow stand-in and its ping are running'
        $runner.Stop()
    } finally {
        $runner.Dispose()
    }
    Assert-True (Wait-Until { @(Get-StandInProcesses $stage $marker).Count -eq 0 }) 'stopping the runner ends the tests and the processes they started'
    Assert-True (-not (Test-Path -LiteralPath $stage)) 'stopping the runner removes the staging directory'

    # Each run removes staging directories that are more than a day old.
    $oldStage = Join-Path $sweepTemp ('ghostty-unit-' + [guid]::NewGuid().ToString('N'))
    $recentStage = Join-Path $sweepTemp ('ghostty-unit-' + [guid]::NewGuid().ToString('N'))
    $oldOther = Join-Path $sweepTemp 'ghostty-unit-notes'
    foreach ($directory in @($oldStage, $recentStage, $oldOther)) {
        Write-Fixture (Join-Path $directory 'ghostty-unit.exe') 'left behind'
    }
    foreach ($directory in @($oldStage, $oldOther)) {
        [System.IO.Directory]::SetLastWriteTimeUtc($directory, [DateTime]::UtcNow.AddDays(-2))
    }
    $result = Invoke-Runner @('-TestExe', $fakeTests, '-RuntimeDir', $runtime, '-RepoDir', $repo, $record) $sweepTemp
    $stage = Get-StagePath $result 'Staging directory: '
    Assert-True ($result.ExitCode -eq 7 -and $stage.StartsWith($sweepTemp)) 'the sweep check runs with its own temporary directory'
    Assert-True (-not (Test-Path -LiteralPath $oldStage)) 'a staging directory more than a day old is removed'
    Assert-True ((Test-Path -LiteralPath $recentStage) -and (Test-Path -LiteralPath $oldOther)) 'recent staging directories and other names are kept'

    $result = Invoke-Runner @('-TestExe', $fakeTests, '-RuntimeDir', $runtime, '-RepoDir', $repo, '-Keep', $record)
    $kept = Get-StagePath $result 'Kept the staging directory: '
    Assert-True ($result.ExitCode -eq 7 -and (Test-Path -LiteralPath (Join-Path $kept 'conpty.dll'))) 'Keep leaves the staging directory for inspection'
    Remove-Item -LiteralPath $kept -Recurse -Force

    $result = Invoke-Runner @('-TestExe', $fakeTests, '-RuntimeDir', $emptyRuntime, '-RepoDir', $repo, $record)
    Assert-True ($result.ExitCode -eq 2 -and ($result.Output -join ' ').Contains('Build the application first')) 'a missing console runtime fails with guidance'
    Assert-True (-not ($result.Output | Where-Object { $_.StartsWith('Staging directory: ') })) 'a missing console runtime creates no staging directory'
    Write-Output "PowerShell $($PSVersionTable.PSVersion) unit-test staging checks passed"
} finally {
    if (Test-Path -LiteralPath $testRoot) { Remove-Item -LiteralPath $testRoot -Recurse -Force }
}
