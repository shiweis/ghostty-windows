param([Parameter(Mandatory=$true)][string]$ExePath)

# A program that keeps changing something outside the terminal's text, such as
# the title, must not stop the window from answering: each change is a message
# to the UI thread, which can arrive faster than Windows applies it. All
# messages go to windows of this test's own process, and no global input or
# focus APIs are used.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'support.ps1')
. (Join-Path $PSScriptRoot 'owned_windows.ps1')
Add-Type @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
public static class OutputFlood {
    [DllImport("user32", CharSet=CharSet.Unicode)] static extern IntPtr SendMessageTimeout(IntPtr h, uint m, IntPtr w, IntPtr l, uint flags, uint ms, out IntPtr result);
    public static bool Answers(IntPtr h, uint ms) {
        IntPtr result;
        return SendMessageTimeout(h, 0, IntPtr.Zero, IntPtr.Zero, 0, ms, out result) != IntPtr.Zero;
    }
    // Each line of output carries one control sequence.
    public static void Write(string path, string kind, int lines) {
        var text = new StringBuilder("\x1b]0;flood " + kind + "\x07");
        for (int i = 1; i <= lines; i++) {
            switch (kind) {
            case "title": text.Append("\x1b]0;flood title " + i + "\x07"); break;
            case "folder": text.Append("\x1b]7;file:///C:/flood/" + i + "\x07"); break;
            case "progress": text.Append("\x1b]9;4;1;" + i % 100 + "\x07"); break;
            case "pointer": text.Append("\x1b]22;" + (i % 2 == 0 ? "text" : "pointer") + "\x07"); break;
            }
            text.Append("line " + i + "\r\n");
        }
        File.WriteAllText(path, text.ToString(), new ASCIIEncoding());
    }
}
'@

$taskDir = Join-Path $env:TEMP ('ghostty-output-flood-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $taskDir | Out-Null
# Far more than a person notices, and far less than the freeze this guards.
$limitMs = 500
$proc = $null

function Wait-For($condition, $description, $seconds = 30) {
    $deadline = (Get-Date).AddSeconds($seconds)
    while (-not (& $condition)) {
        $proc.Refresh()
        if ($proc.HasExited) { throw "GhostWin exited while waiting for $description" }
        if ((Get-Date) -gt $deadline) { throw "Timed out: $description. Diagnostics: $taskDir" }
        Start-Sleep -Milliseconds 20
    }
}

function Start-Flood($command, $kind) {
    $arguments = '--config-default-files=false --auto-update=off --shell-integration=none --confirm-close-surface=false' +
        ' --window-width=60 --window-height=16 --command="cmd.exe /d /q /c ' + $command + '"'
    $script:proc = Start-Process -FilePath $ExePath -ArgumentList $arguments -PassThru
    [OwnedTestWindows]::Pid = $proc.Id
    Wait-For { @([OwnedTestWindows]::Find('GhosttyWindow', [IntPtr]::Zero)).Count -eq 1 } 'test window'
    $script:window = [OwnedTestWindows]::Find('GhosttyWindow', [IntPtr]::Zero)[0]
    Wait-For { [OwnedTestWindows]::Title($window) -like "flood $kind*" } "$kind output"
}

$passed = $false
try {
    foreach ($kind in 'title', 'folder', 'progress', 'pointer') {
        $file = Join-Path $taskDir "$kind.txt"
        [OutputFlood]::Write($file, $kind, 20000)
        # A loop without an end.
        Start-Flood "for /l %i in (0,0,1) do @type $file" $kind

        $longest = 0
        $answers = 0
        $watch = [Diagnostics.Stopwatch]::StartNew()
        while ($watch.ElapsedMilliseconds -lt 4000) {
            $one = [Diagnostics.Stopwatch]::StartNew()
            if (-not [OutputFlood]::Answers($window, 3000)) { throw "The window stopped answering during a flood of $kind changes" }
            $longest = [Math]::Max($longest, $one.ElapsedMilliseconds)
            $answers++
            Start-Sleep -Milliseconds 10
        }
        if ($longest -gt $limitMs) { throw "The window took $longest ms to answer during a flood of $kind changes" }

        # The output thread is waiting to report a change at this point, and
        # closing the pane waits for that thread.
        $close = [Diagnostics.Stopwatch]::StartNew()
        [OwnedTestWindows]::Post($window, 0x0010, 0, 0) # WM_CLOSE
        if (-not $proc.WaitForExit(10000)) { throw "The window did not close during a flood of $kind changes" }
        $closeMs = $close.ElapsedMilliseconds
        if ($closeMs -gt 1500) { throw "Closing took $closeMs ms during a flood of $kind changes" }
        Write-Output "PASS=flood of $kind changes: $answers answers, the longest after $longest ms; closed in $closeMs ms"
    }

    # No change is lost: the last title stays.
    Start-Flood "type $(Join-Path $taskDir 'title.txt') & ping -n 60 127.0.0.1 >nul" 'title'
    Wait-For { [OwnedTestWindows]::Title($window) -eq 'flood title 20000' } 'the last title'
    Write-Output 'PASS=the last title of a flood is shown'
    $passed = $true
} finally {
    if ($proc) {
        $proc.Refresh()
        if (-not $proc.HasExited) {
            # Only terminate the process tree created above, never other GhostWin instances.
            & taskkill.exe /PID $proc.Id /T /F 2>$null | Out-Null
        }
    }
    Complete-TestArtifacts $taskDir $passed
}
