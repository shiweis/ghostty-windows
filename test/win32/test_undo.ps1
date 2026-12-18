param([Parameter(Mandatory = $true)][string]$ExePath)

# All input is posted to HWNDs owned by the process started by this test.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'support.ps1')
# Undo gives the keyboard focus back to the restored pane.
Exit-IfSessionLocked 'undo'
. (Join-Path $PSScriptRoot 'owned_windows.ps1')

$F1 = 0x70; $F2 = 0x71; $F3 = 0x72; $F6 = 0x75; $F7 = 0x76; $F8 = 0x77; $F9 = 0x78

function Wait-For($condition, $description) {
    $deadline = (Get-Date).AddSeconds(20)
    while (-not (& $condition)) {
        if ($proc.HasExited -or (Get-Date) -gt $deadline) { throw "Failed waiting for $description. Logs in $taskDir" }
        Start-Sleep -Milliseconds 50
    }
}
function Windows { [OwnedTestWindows]::Find('GhosttyWindow', [IntPtr]::Zero) }
function Panes($window) { [OwnedTestWindows]::Find('GhosttyTerminal', $window) }
function Running($id) { $null -ne (Get-Process -Id $id -ErrorAction SilentlyContinue) }
# The process ID of the child that the newest pane of $window started.
function New-Child($window, $count) {
    Wait-For {
        $script:title = [OwnedTestWindows]::Title($window)
        $script:title -match '^ready-(\d+)' -and -not $seen.ContainsKey($matches[1]) -and
            @(Get-ChildItem -LiteralPath $taskDir -Filter 'child-*').Count -eq $count
    } "child $count"
    $id = [regex]::Match($script:title, '^ready-(\d+)').Groups[1].Value
    $seen[$id] = $true
    return [int]$id
}
# Proves that the selected pane of $window shows the output of the process
# $id: the process answers a request by changing its title.
function Assert-Answers($window, $id, $what) {
    $script:pings++
    [IO.File]::WriteAllText((Join-Path $taskDir "ping-$id"), "$script:pings")
    Wait-For { [OwnedTestWindows]::Title($window) -like "pong$script:pings-$id*" } "$what answering from process $id"
}
# The panes of $window that are shown must be exactly $expected.
function Wait-Panes($window, $expected, $what) {
    Wait-For {
        $shown = @(Panes $window)
        $shown.Count -eq @($expected).Count -and @($expected | Where-Object { $shown -notcontains $_ }).Count -eq 0
    } $what
}

$childScript = @'
$root = '__TASK__'
$esc = [string][char]27
$bel = [string][char]7
function Emit($value) { [Console]::Write($esc + ']2;' + $value + $bel) }
Emit ('ready-' + $PID)
[IO.File]::WriteAllText((Join-Path $root ('child-' + $PID)), '')
$ping = Join-Path $root ('ping-' + $PID)
while (-not (Test-Path -LiteralPath (Join-Path $root 'exit'))) {
    if (Test-Path -LiteralPath $ping) {
        $request = [IO.File]::ReadAllText($ping)
        Remove-Item -LiteralPath $ping
        Emit ('pong' + $request + '-' + $PID)
    }
    Start-Sleep -Milliseconds 50
}
'@

# The first run keeps closed panes long enough to restore them, the second
# lets them expire.
foreach ($timeout in @('60s', '1s')) {
    $seen = @{}
    $pings = 0
    $taskDir = Join-Path $env:TEMP ('ghostty-undo-' + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $taskDir -Force
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($childScript.Replace('__TASK__', $taskDir.Replace("'", "''"))))
    $arguments = '--config-default-files=false --auto-update=off --shell-integration=none --confirm-close-surface=false' +
        ' --undo-timeout=' + $timeout +
        ' --keybind=f1=new_window --keybind=f2=new_tab --keybind=f3=new_split:right --keybind=f6=close_window' +
        ' --keybind=f7=redo --keybind=f8=close_surface --keybind=f9=undo' +
        ' --command="powershell.exe -NoLogo -NoProfile -EncodedCommand ' + $encoded + '"'
    $proc = $null
    $passed = $false
    try {
        $proc = Start-Process -FilePath $ExePath -ArgumentList $arguments -PassThru -RedirectStandardError (Join-Path $taskDir 'stderr.log')
        $procHandle = $proc.Handle # Keep the exit status available in Windows PowerShell 5.1.
        [OwnedTestWindows]::Pid = $proc.Id
        Wait-For { @(Windows).Count -eq 1 } 'initial window'
        $first = @(Windows)[0]
        $one = New-Child $first 1
        $tab1 = @(Panes $first)[0]

        [OwnedTestWindows]::Key($tab1, $F2)
        $two = New-Child $first 2
        Wait-For { @(Panes $first).Count -eq 1 -and @(Panes $first)[0] -ne $tab1 } 'the pane of the second tab'
        $tab2 = @(Panes $first)[0]

        if ($timeout -eq '1s') {
            [OwnedTestWindows]::Key($tab2, $F8)
            Wait-Panes $first @($tab1) 'the closed tab leaving'
            Wait-For { -not [OwnedTestWindows]::Exists($tab2) -and -not (Running $two) } 'the closed tab ending after undo-timeout'
            Write-Output 'PASS=a closed tab and its process end once undo-timeout has passed'

            [OwnedTestWindows]::Key($tab1, $F1)
            Wait-For { @(Windows).Count -eq 2 } 'second window'
            $second = @(Windows | Where-Object { $_ -ne $first })[0]
            $three = New-Child $second 3
            [OwnedTestWindows]::Key(@(Panes $second)[0], $F6)
            Wait-For { -not [OwnedTestWindows]::Exists($second) -and -not (Running $three) } 'the closed window ending after undo-timeout'
            if (-not (Running $one)) { throw 'The open window lost its process.' }
            Write-Output 'PASS=a closed window and its process end once undo-timeout has passed'

            # Closing the last window quits, so nothing is kept for undo.
            [OwnedTestWindows]::Key($tab1, $F6)
            if (-not $proc.WaitForExit(20000)) { throw "Closing the last window did not quit. Logs in $taskDir" }
            if ($proc.ExitCode -ne 0) { throw "Quit exited with code $($proc.ExitCode). Logs in $taskDir" }
            Write-Output 'PASS=closing the last window quits at once'
            $passed = $true
            continue
        }

        # A closed tab.
        [OwnedTestWindows]::Key($tab2, $F8)
        Wait-Panes $first @($tab1) 'the closed tab leaving'
        Start-Sleep -Milliseconds 500
        if (-not [OwnedTestWindows]::Exists($tab2) -or -not (Running $two)) { throw 'The closed tab did not keep its pane and its process.' }
        [OwnedTestWindows]::Key($tab1, $F9)
        Wait-Panes $first @($tab2) 'undo showing the closed tab'
        Assert-Answers $first $two 'the restored tab'
        Write-Output 'PASS=undo restores a closed tab with its pane window and its running process'
        [OwnedTestWindows]::Key($tab2, $F7)
        Wait-Panes $first @($tab1) 'redo closing the tab again'
        if (-not (Running $two)) { throw 'Redo ended the process of the tab.' }
        [OwnedTestWindows]::Key($tab1, $F9)
        Wait-Panes $first @($tab2) 'undo showing the tab after a redo'
        Assert-Answers $first $two 'the tab restored a second time'
        Write-Output 'PASS=redo closes the tab again and a second undo restores it'

        # A closed split.
        [OwnedTestWindows]::Key($tab2, $F3)
        $three = New-Child $first 3
        Wait-For { @(Panes $first).Count -eq 2 } 'the split'
        $split = @(Panes $first | Where-Object { $_ -ne $tab2 })[0]
        [OwnedTestWindows]::Key($split, $F8)
        Wait-Panes $first @($tab2) 'the closed split leaving'
        Start-Sleep -Milliseconds 500
        if (-not [OwnedTestWindows]::Exists($split) -or -not (Running $three)) { throw 'The closed split did not keep its pane and its process.' }
        [OwnedTestWindows]::Key($tab2, $F9)
        Wait-Panes $first @($tab2, $split) 'undo showing the closed split'
        Assert-Answers $first $three 'the restored split'
        Write-Output 'PASS=undo restores a closed split with its pane window and its running process'

        # A new split, undone and redone.
        [OwnedTestWindows]::Key($split, $F9)
        Wait-Panes $first @($tab2) 'undo removing the new split'
        if (-not (Running $three)) { throw 'Undoing a new split ended its process.' }
        [OwnedTestWindows]::Key($tab2, $F7)
        Wait-Panes $first @($tab2, $split) 'redo showing the split'
        Assert-Answers $first $three 'the split after a redo'
        Write-Output 'PASS=undo removes a new split and redo brings it back'

        # A closed window.
        [OwnedTestWindows]::Key($split, $F1)
        Wait-For { @(Windows).Count -eq 2 } 'second window'
        $second = @(Windows | Where-Object { $_ -ne $first })[0]
        $four = New-Child $second 4
        $secondPane = @(Panes $second)[0]
        [OwnedTestWindows]::Key($secondPane, $F6)
        Wait-For { @(Windows).Count -eq 1 } 'the closed window leaving'
        Start-Sleep -Milliseconds 500
        if (-not [OwnedTestWindows]::Exists($second) -or -not (Running $four)) { throw 'The closed window did not keep its window and its process.' }
        [OwnedTestWindows]::Key($split, $F9)
        Wait-For { @(Windows) -contains $second } 'undo showing the closed window'
        Wait-Panes $second @($secondPane) 'the pane of the restored window'
        Assert-Answers $second $four 'the restored window'
        Write-Output 'PASS=undo restores a closed window with its running process'
        [OwnedTestWindows]::Key($secondPane, $F7)
        Wait-For { @(Windows).Count -eq 1 } 'redo closing the window again'
        [OwnedTestWindows]::Key($split, $F9)
        Wait-For { @(Windows) -contains $second } 'undo showing the window after a redo'
        Assert-Answers $second $four 'the window restored a second time'
        Write-Output 'PASS=redo closes the window again and a second undo restores it'

        # The programs end: every pane closes and GhostWin quits, although
        # undo steps still hold panes.
        if (@(Get-Process -Id @($one, $two, $three, $four)).Count -ne 4) { throw 'A process was lost.' }
        [IO.File]::WriteAllText((Join-Path $taskDir 'exit'), '')
        if (-not $proc.WaitForExit(20000)) { throw "Quit timed out. Logs in $taskDir" }
        if ($proc.ExitCode -ne 0) { throw "Quit exited with code $($proc.ExitCode). Logs in $taskDir" }
        Write-Output 'PASS=GhostWin quits cleanly while undo steps hold panes'
        $passed = $true
    } finally {
        [IO.File]::WriteAllText((Join-Path $taskDir 'exit'), '')
        if ($proc -and -not $proc.WaitForExit(5000)) {
            & "$env:SystemRoot\System32\taskkill.exe" /PID $proc.Id /T /F | Out-Null
        }
        Complete-TestArtifacts $taskDir $passed
    }
}
