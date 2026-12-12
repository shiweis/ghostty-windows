param(
    [string]$RunnerPath = (Join-Path $PSScriptRoot 'run_unit_tests.ps1')
)

# Run with -NoProfile under Windows PowerShell 5.1 or PowerShell 7. A batch
# file stands in for the test executable; no window opens and no input is sent.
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
function Invoke-Runner([string[]]$arguments) {
    # Windows PowerShell 5.1 turns redirected native stderr into errors.
    $ErrorActionPreference = 'Continue'
    $engine = (Get-Process -Id $PID).Path
    $output = & $engine -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $RunnerPath @arguments 2>&1 |
        ForEach-Object { "$_" }
    [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = @($output) }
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
try {
    Write-Fixture (Join-Path $repo 'src\terminal\snapshot\testdata\screen.txt') 'snapshot'
    Write-Fixture (Join-Path $repo 'src\font\sprite\testdata\sprite.png') 'sprite'
    Write-Fixture (Join-Path $repo 'src\font\testdata\font.ttf') 'font'
    Write-Fixture (Join-Path $runtime 'conpty.dll') 'console library'
    Write-Fixture (Join-Path $runtime 'OpenConsole.exe') 'console host'
    Write-Fixture ([System.IO.Path]::ChangeExtension($fakeTests, '.pdb')) 'program database'
    [System.IO.Directory]::CreateDirectory($emptyRuntime) | Out-Null
    # The stand-in checks its staged neighbors, records where it ran and with
    # which arguments, and exits with a status the runner must pass on.
    Write-Fixture $fakeTests (@(
        '@echo off',
        'for %%f in (conpty.dll OpenConsole.exe ghostty-test.pdb src\terminal\snapshot\testdata\screen.txt src\font\sprite\testdata\sprite.png src\font\testdata\font.ttf) do if not exist %%f exit /b 9',
        '> "%~1" echo %CD%',
        '>> "%~1" echo %*',
        'exit /b 7'
    ) -join "`r`n")

    $result = Invoke-Runner @('-TestExe', $fakeTests, '-RuntimeDir', $runtime, '-RepoDir', $repo, $record, '--shard=3/7')
    Assert-True ($result.ExitCode -eq 7) "the runner returns the test status (got $($result.ExitCode))"
    $stage = Get-StagePath $result 'Staging directory: '
    $lines = [System.IO.File]::ReadAllLines($record)
    Assert-True ($lines[0] -eq $stage) 'tests run inside the staging directory with the runtime, program database and fixtures'
    Assert-True ($lines[0].StartsWith([System.IO.Path]::GetTempPath()) -and -not $lines[0].StartsWith('\\')) 'the staging directory is a local temporary directory'
    Assert-True ($lines[1].Contains('--shard=3/7')) 'arguments for the tests reach the test executable'
    Assert-True (-not (Test-Path -LiteralPath $stage)) 'the staging directory is removed after the tests finish'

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
