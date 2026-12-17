param(
    [string]$IntegrationPath = (Join-Path $PSScriptRoot '..\..\src\shell-integration\powershell\ghostty-shell-integration.ps1')
)

# Run in a fresh powershell.exe or pwsh.exe process with -NoProfile. This test
# captures VT output in memory and never launches a GUI or injects input.
$ErrorActionPreference = 'Stop'

function Assert-True($condition, $description) {
    if (-not $condition) { throw $description }
    Write-Output "PASS=$description"
}

# Use an inert PSReadLine endpoint so the registered Enter handler itself can
# run without ever accepting input. A fresh noninteractive engine has not
# loaded the real assembly; refuse to replace it if this test was sourced.
if ('Microsoft.PowerShell.PSConsoleReadLine' -as [type]) {
    throw 'Run shell integration tests in a fresh noninteractive PowerShell process.'
}
Add-Type @'
namespace Microsoft.PowerShell {
    public static class PSConsoleReadLine {
        public static int AcceptLineCalls;
        public static void AcceptLine() { AcceptLineCalls++; }
    }
}
'@

# Capture registration without loading PSReadLine or accepting console input.
function Get-Module {
    param([string]$Name, [string]$ErrorAction)
    if ($Name -ne 'PSReadLine') { throw "Unexpected module lookup: $Name" }
    return [pscustomobject]@{ Name = 'PSReadLine' }
}
function Set-PSReadLineKeyHandler {
    param([string]$Key, [scriptblock]$ScriptBlock)
    if ($Key -ne 'Enter') { throw "Unexpected key handler: $Key" }
    $Script:enterHandler = $ScriptBlock
}
function prompt { 'ghostty-test> ' }

$originalOutput = [Console]::Out
$originalFeatures = $env:GHOSTTY_SHELL_FEATURES
$originalExitCode = $global:LASTEXITCODE
$capture = New-Object System.IO.StringWriter
$Script:enterHandler = $null
try {
    [Console]::SetOut($capture)
    # This is the actual value produced by setupFeatures with blinking enabled.
    $env:GHOSTTY_SHELL_FEATURES = 'cursor:blink,path,ssh-env,ssh-terminfo,sudo,title'
    . $IntegrationPath

    $firstPrompt = prompt
    $firstOutput = $capture.ToString()
    $capture.GetStringBuilder().Clear() | Out-Null

    $global:LASTEXITCODE = 37
    $secondPrompt = prompt
    $secondOutput = $capture.ToString()
    $preservedExitCode = $global:LASTEXITCODE
    $capture.GetStringBuilder().Clear() | Out-Null

    & $Script:enterHandler
    $blinkEnterOutput = $capture.ToString()
    $capture.GetStringBuilder().Clear() | Out-Null

    # setupFeatures uses :steady when cursor-style-blink is false.
    $GhosttyFeatures = 'cursor:steady,path,ssh-env,ssh-terminfo,sudo,title' -split ','
    $null = prompt
    $steadyOutput = $capture.ToString()
    $capture.GetStringBuilder().Clear() | Out-Null
    & $Script:enterHandler
    $steadyEnterOutput = $capture.ToString()
    $capture.GetStringBuilder().Clear() | Out-Null

    $GhosttyFeatures = @('cursor')
    $null = prompt
    $legacyOutput = $capture.ToString()
    $capture.GetStringBuilder().Clear() | Out-Null

    $GhosttyFeatures = @()
    $Script:__ghostty_prompt_state = 'initial'
    $null = prompt
    $minimalOutput = $capture.ToString()
    $capture.GetStringBuilder().Clear() | Out-Null
    & $Script:enterHandler
    $minimalEnterOutput = $capture.ToString()
    $capture.GetStringBuilder().Clear() | Out-Null

    # PSDrive names can contain terminal controls that Windows rejects in
    # ordinary filenames. Exercise a real provider location, keeping the VT
    # output captured so the test never touches the desktop clipboard.
    $unicodeName = [string][char]0x6d4b + [char]0x8bd5
    $driveName = 'ghostty-' + $unicodeName + '-' + [guid]::NewGuid().ToString('N') +
        [char]7 + [char]27 + ']52;c;SGVsbG8=' + [char]7 + [char]0x7f + [char]0x9b
    # DEL and C1 controls are valid Windows filename characters. Cover the
    # title's leaf as well as the drive-qualified working directory.
    $directoryName = 'ghostty shell #100%-' + [guid]::NewGuid().ToString('N') + '-' +
        $unicodeName + [char]0x7f + [char]0x9b
    $hostileRoot = Join-Path $env:TEMP $directoryName
    $originalLocation = Get-Location
    try {
        New-Item -ItemType Directory -Path $hostileRoot | Out-Null
        New-PSDrive -Name $driveName -PSProvider FileSystem -Root $hostileRoot | Out-Null
        Set-Location -LiteralPath ($driveName + ':\')
        $hostileCwd = [Uri]::EscapeDataString(((Get-Location).ProviderPath -replace '\\', '/' -replace '\p{Cc}', '')).Replace('%2F', '/').Replace('%3A', ':')
        $hostileLeaf = $directoryName -replace '\p{Cc}', ''
        $GhosttyFeatures = @('title')
        $Script:__ghostty_prompt_state = 'initial'
        $null = prompt
        $hostileOutput = $capture.ToString()
    } finally {
        Set-Location -LiteralPath $originalLocation.Path
        Remove-PSDrive -Name $driveName -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $hostileRoot -ErrorAction SilentlyContinue
    }
} finally {
    [Console]::SetOut($originalOutput)
    $capture.Dispose()
    $env:GHOSTTY_SHELL_FEATURES = $originalFeatures
    $global:LASTEXITCODE = $originalExitCode
}

$esc = [string][char]27
$bel = [string][char]7
$cwd = [Uri]::EscapeDataString(((Get-Location).ProviderPath -replace '\\', '/')).Replace('%2F', '/').Replace('%3A', ':')
$hostname = [System.Net.Dns]::GetHostName()
$leaf = Split-Path -Leaf (Get-Location)
Assert-True ($firstPrompt -eq 'ghostty-test> ' -and $secondPrompt -eq $firstPrompt) 'original prompt text is preserved'
Assert-True ($firstOutput.StartsWith($esc + ']133;A' + $bel)) 'first prompt starts with a real ESC semantic marker'
Assert-True ($firstOutput.Contains($esc + '[5 q') -and -not $firstOutput.Contains($esc + '[6 q')) 'generated blinking cursor feature emits DECSCUSR 5'
Assert-True ($steadyOutput.Contains($esc + '[6 q') -and -not $steadyOutput.Contains($esc + '[5 q')) 'generated steady cursor feature emits DECSCUSR 6'
Assert-True ($blinkEnterOutput -eq ($esc + ']133;C' + $bel + $esc + '[0 q')) 'blinking cursor restores the default before command execution'
Assert-True ($steadyEnterOutput -eq ($esc + ']133;C' + $bel + $esc + '[0 q')) 'steady cursor restores the default before command execution'
Assert-True ($legacyOutput.Contains($esc + '[5 q')) 'legacy bare cursor feature retains blinking-bar behavior'
Assert-True ($firstOutput.Contains($esc + "]7;file://$hostname/$cwd" + $bel)) 'working directory sequence uses a real ESC'
Assert-True ($firstOutput.Contains($esc + "]2;$leaf" + $bel)) 'title sequence uses a real ESC'
Assert-True ($firstOutput.EndsWith($esc + ']133;B' + $bel)) 'prompt end uses a real ESC'
Assert-True ($secondOutput.StartsWith($esc + ']133;D;0' + $bel)) 'subsequent prompt reports command completion'
Assert-True ($preservedExitCode -eq 37) 'LASTEXITCODE is preserved'
Assert-True (-not $minimalOutput.Contains($esc + '[5 q') -and -not $minimalOutput.Contains($esc + '[6 q') -and -not $minimalOutput.Contains($esc + ']2;')) 'optional cursor and title features can be disabled'
Assert-True ($minimalEnterOutput -eq ($esc + ']133;C' + $bel)) 'disabled cursor feature emits no command-start cursor control'
Assert-True ([Microsoft.PowerShell.PSConsoleReadLine]::AcceptLineCalls -eq 3) 'registered Enter handler reaches the inert PSReadLine endpoint'
Assert-True ($null -ne $Script:enterHandler) 'Enter handler is registered without accepting input'
Assert-True (-not $hostileOutput.Contains($esc + ']52;')) 'provider location cannot inject OSC clipboard commands'
Assert-True ($hostileOutput.Contains($esc + "]7;file://$hostname/$hostileCwd" + $bel)) 'provider directory reports strip C0 and C1 controls'
Assert-True ($hostileOutput.Contains($esc + "]2;$hostileLeaf" + $bel)) 'directory titles strip DEL and C1 controls'
Assert-True ($hostileOutput.Contains($unicodeName)) 'directory reports preserve Unicode names'

# Compile a native argv recorder before the app build. Comparing its direct
# and wrapped invocations also checks each engine's native argument passing.
$scratch = Join-Path $env:TEMP ('ghostty shell features ' + [guid]::NewGuid().ToString('N'))
$originalPath = $env:PATH
$originalBin = $env:GHOSTTY_BIN_DIR
$originalBinName = $env:GHOSTTY_BIN_NAME
$originalRecord = $env:GHOSTTY_TEST_SSH_RECORD
$originalResources = $env:GHOSTTY_RESOURCES_DIR
try {
    New-Item -ItemType Directory -Path $scratch | Out-Null
    $source = Join-Path $scratch 'Arguments.cs'
    $probe = Join-Path $scratch 'ghostwin.exe'
    $reference = Join-Path $scratch 'ssh-reference.exe'
    [IO.File]::WriteAllText($source, @'
using System;
using System.IO;
using System.Text;
class Arguments {
    static int Main(string[] args) {
        var path = Environment.GetEnvironmentVariable("GHOSTTY_TEST_SSH_RECORD");
        File.WriteAllLines(path, Array.ConvertAll(args, a =>
            Convert.ToBase64String(Encoding.UTF8.GetBytes(a))));
        File.WriteAllText(path + ".policy",
            Environment.GetEnvironmentVariable("PSExecutionPolicyPreference") ?? "none");
        if (Array.IndexOf(args, "read-stdin") >= 0)
            Console.WriteLine(Console.ReadLine());
        return 37;
    }
}
'@)
    $csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe'
    & $csc /nologo /target:winexe "/out:$probe" $source
    if ($LASTEXITCODE -ne 0) { throw 'Compiling the GUI-subsystem application stand-in failed.' }
    & $csc /nologo /target:exe "/out:$reference" $source
    if ($LASTEXITCODE -ne 0) { throw 'Compiling the native argument recorder failed.' }
    $env:GHOSTTY_BIN_DIR = $scratch
    # The application exports its own executable name; the wrapper must not
    # assume upstream's.
    $env:GHOSTTY_BIN_NAME = 'ghostwin'
    $env:GHOSTTY_TEST_SSH_RECORD = Join-Path $scratch 'argv'
    $nativeArgs = @('-o', 'UserKnownHostsFile=C:\known hosts', 'test-host',
        'echo "remote command"', 'path with spaces\', 'a\"b', '|&$', [string][char]0x6d4b, '')
    & $reference @nativeArgs
    $nativeRecord = [IO.File]::ReadAllLines($env:GHOSTTY_TEST_SSH_RECORD)

    foreach ($features in 'title', 'ssh-env', 'ssh-terminfo,path', 'ssh-env,ssh-terminfo,path') {
        & {
            $env:PATH = $originalPath
            $env:GHOSTTY_SHELL_FEATURES = $features
            function ssh { 'original ssh' }
            . $IntegrationPath
            . $IntegrationPath
            if ($GhosttyFeatures -contains 'path') {
                Assert-True ($env:PATH -ceq ($originalPath + ';' + $scratch)) "$features appends the binary directory once"
                $env:PATH = $originalPath + ';' + $scratch.ToUpperInvariant() + '\'
                $equivalent = $env:PATH
                . $IntegrationPath
                Assert-True ($env:PATH -ceq $equivalent) "$features recognizes an equivalent Windows PATH entry"
            } else {
                Assert-True ($env:PATH -ceq $originalPath) "$features leaves PATH alone"
            }

            if ($features -eq 'title') {
                Assert-True ((ssh) -eq 'original ssh') 'disabling both SSH features preserves existing ssh resolution'
                return
            }
            ssh @nativeArgs
            $sshSucceeded = $?
            Assert-True (-not $sshSucceeded) "$features preserves the native SSH failure status"
            Assert-True ($LASTEXITCODE -eq 37) "$features preserves the native SSH exit status"
            $options = @('+ssh')
            if ($GhosttyFeatures -notcontains 'ssh-env') { $options += '--forward-env=false' }
            if ($GhosttyFeatures -notcontains 'ssh-terminfo') { $options += '--terminfo=false' }
            $options += '--'
            $expected = @($options | ForEach-Object { [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($_)) })
            $actual = [IO.File]::ReadAllLines($env:GHOSTTY_TEST_SSH_RECORD)
            Assert-True (($actual -join '|') -ceq (($expected + $nativeRecord) -join '|')) "$features forwards native SSH arguments and the matching feature flags"
            Assert-True (('through stdin' | ssh read-stdin) -ceq 'through stdin') "$features preserves pipeline input"
        }
    }

    # The same under each policy of a session that did not ask for one.
    # Restricted is the default of Windows PowerShell and runs no script file,
    # so load the integration the way setupPowershell does.
    $engine = (Get-Process -Id $PID).Path
    $powershellDir = Split-Path -Parent (Resolve-Path -LiteralPath $IntegrationPath).ProviderPath
    $resources = Join-Path $scratch 'resources'
    $installed = Join-Path $resources 'shell-integration\powershell'
    New-Item -ItemType Directory -Path $installed | Out-Null
    Copy-Item -Path (Join-Path $powershellDir '*.ps1') -Destination $installed
    $env:GHOSTTY_RESOURCES_DIR = $resources
    $env:GHOSTTY_SHELL_FEATURES = 'ssh-env,ssh-terminfo'
    $child = @'
$ProgressPreference = 'SilentlyContinue'
# What a profile may have set, and names that are the user's own.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$sshPolicy = $groupPolicy = $sshScript = $path = $policy = 'mine'
$nativeArgs = @('-o', 'UserKnownHostsFile=C:\known hosts', 'test-host',
    'echo "remote command"', 'path with spaces\', 'a\"b', '|&$', [string][char]0x6d4b, '')
. ([scriptblock]::Create((Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $env:GHOSTTY_RESOURCES_DIR 'shell-integration\powershell\ghostty-shell-integration.ps1'))))
"prompt=$([bool](Test-Path Function:\__ghostty_original_prompt))"
# Never reach for the real ssh.
if (-not (Test-Path Alias:ssh)) { 'no ssh wrapper'; exit 1 }
ssh @nativeArgs
"succeeded=$?"
"code=$LASTEXITCODE"
"stdin=$('through stdin' | ssh read-stdin)"
"variables=$sshPolicy,$groupPolicy,$sshScript,$path,$policy"
'@
    function Invoke-PolicySession([string]$Policy) {
        Remove-Item -LiteralPath $env:GHOSTTY_TEST_SSH_RECORD -ErrorAction SilentlyContinue
        # The last call in the session is the one with standard input.
        $text = $child.Replace('"stdin=', 'Copy-Item -LiteralPath $env:GHOSTTY_TEST_SSH_RECORD "$env:GHOSTTY_TEST_SSH_RECORD.first"' + "`n" + '"stdin=')
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($text))
        # Calling an engine from itself would exchange objects, not text.
        $start = New-Object System.Diagnostics.ProcessStartInfo
        $start.FileName = $engine
        $start.Arguments = "-NoProfile -NonInteractive -OutputFormat Text -EncodedCommand $encoded"
        $start.EnvironmentVariables.Remove('PSExecutionPolicyPreference')
        if ($Policy) { $start.Arguments = "-ExecutionPolicy $Policy " + $start.Arguments }
        $start.UseShellExecute = $false
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        $process = [System.Diagnostics.Process]::Start($start)
        $errors = $process.StandardError.ReadToEndAsync()
        $text = $process.StandardOutput.ReadToEnd().Trim() -replace '\r?\n', '|'
        $process.WaitForExit()
        $process.Dispose()
        if ($errors.Result) { $text += ' errors: ' + $errors.Result }
        return $text
    }
    $expected = @('+ssh', '--' | ForEach-Object { [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($_)) })
    foreach ($case in @(
            @{ Policy = 'Restricted'; Succeeded = $true },
            @{ Policy = 'RemoteSigned'; Succeeded = $false },
            @{ Policy = 'RemoteSigned'; Succeeded = $true; Network = $true },
            @{ Policy = 'Unrestricted'; Succeeded = $true; Network = $true },
            @{ Policy = '' },
            @{ Policy = 'RemoteSigned'; Succeeded = $true; Marked = $true })) {
        $name = if ($case.Policy) { $case.Policy } else { 'The policy of this computer' }
        $env:GHOSTTY_RESOURCES_DIR = $resources
        if ($case.Network) {
            # A host name with dots makes a file remote without any mark.
            $name += ' with files on the network'
            $env:GHOSTTY_RESOURCES_DIR = '\\127.0.0.1\' + $resources.Replace(':', '$')
            if (-not (Test-Path -LiteralPath $env:GHOSTTY_RESOURCES_DIR)) {
                Write-Output "SKIP=$name (no administrative share)"
                continue
            }
        }
        if ($case.Marked) {
            # What Explorer puts on files it extracts from a downloaded ZIP.
            $name += ' with downloaded files'
            Get-ChildItem -LiteralPath $installed | ForEach-Object {
                Set-Content -LiteralPath $_.FullName -Stream Zone.Identifier -Value "[ZoneTransfer]`r`nZoneId=3"
            }
        }
        # A function cannot report a failure through $?; the script file can.
        $want = "prompt=True|succeeded=$($case.Succeeded)|code=37|stdin=through stdin|variables=mine,mine,mine,mine,mine"
        $got = Invoke-PolicySession $case.Policy
        if (-not $case.Policy) { $got = $got -replace 'succeeded=(True|False)', 'succeeded=' }
        if ($got -cne $want) { Write-Output "wanted [$want]"; Write-Output "got    [$got]" }
        Assert-True ($got -ceq $want) "$name loads the integration and runs ssh through it"
        $actual = [IO.File]::ReadAllLines("$env:GHOSTTY_TEST_SSH_RECORD.first")
        Assert-True (($actual -join '|') -ceq (($expected + $nativeRecord) -join '|')) "$name forwards native SSH arguments"
        Remove-Item -LiteralPath "$env:GHOSTTY_TEST_SSH_RECORD.first"
        $want = if ($case.Policy) { $case.Policy } else { 'none' }
        Assert-True ([IO.File]::ReadAllText("$env:GHOSTTY_TEST_SSH_RECORD.policy") -ceq $want) "$name gives ssh the policy variable of the session"
    }

    # A build that does not export the name is upstream's, whose executable
    # is ghostty.exe.
    Move-Item -LiteralPath $probe -Destination (Join-Path $scratch 'ghostty.exe')
    Remove-Item Env:GHOSTTY_BIN_NAME
    & {
        $env:PATH = $originalPath
        $env:GHOSTTY_SHELL_FEATURES = 'ssh-env'
        . $IntegrationPath
        ssh @nativeArgs
        Assert-True ($LASTEXITCODE -eq 37) 'the SSH wrapper falls back to ghostty.exe when no executable name is exported'
    }
} finally {
    $env:PATH = $originalPath
    $env:GHOSTTY_BIN_DIR = $originalBin
    $env:GHOSTTY_BIN_NAME = $originalBinName
    $env:GHOSTTY_SHELL_FEATURES = $originalFeatures
    $env:GHOSTTY_TEST_SSH_RECORD = $originalRecord
    $env:GHOSTTY_RESOURCES_DIR = $originalResources
    $global:LASTEXITCODE = $originalExitCode
    if (Test-Path -LiteralPath $scratch) { Remove-Item -LiteralPath $scratch -Recurse -Force }
}
Write-Output "PowerShell $($PSVersionTable.PSVersion) shell integration checks passed"
