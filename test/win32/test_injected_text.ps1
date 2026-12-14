param([Parameter(Mandatory=$true)][string]$ExePath)

# Text that arrives as WM_CHAR must reach the terminal program: the character
# of a SendInput Unicode packet (VK_PACKET) and a character posted on its own.
# All messages target a validated child HWND belonging to this test; no global
# input or focus APIs are used. Posted messages cannot carry the character
# that real SendInput stores for TranslateMessage, so each packet's WM_CHAR
# is posted here. The app's own translation of a posted packet yields NUL,
# which must not reach the program.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'support.ps1')
Add-Type @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public class InjectedTextTest {
    public const uint WM_KEYDOWN = 0x0100, WM_KEYUP = 0x0101, WM_CHAR = 0x0102;
    public static int ProcessId;
    public delegate bool EnumProc(IntPtr h, IntPtr data);
    [DllImport("user32.dll")] static extern bool EnumChildWindows(IntPtr parent, EnumProc callback, IntPtr data);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern int GetClassName(IntPtr h, StringBuilder text, int count);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern int GetWindowText(IntPtr h, StringBuilder text, int count);
    [DllImport("user32.dll", CharSet=CharSet.Unicode, SetLastError=true)] static extern bool PostMessage(IntPtr h, uint message, IntPtr w, IntPtr l);
    public static IntPtr Check(IntPtr h) {
        uint pid;
        if (h == IntPtr.Zero || GetWindowThreadProcessId(h, out pid) == 0 || pid != ProcessId)
            throw new Exception("Refusing a window not owned by this test process");
        return h;
    }
    public static IntPtr Terminal(IntPtr parent) {
        IntPtr terminal = IntPtr.Zero;
        EnumProc callback = delegate(IntPtr h, IntPtr data) {
            uint pid; GetWindowThreadProcessId(h, out pid);
            var name = new StringBuilder(128); GetClassName(h, name, name.Capacity);
            if (pid == ProcessId && name.ToString() == "GhosttyTerminal") terminal = h;
            return true;
        };
        EnumChildWindows(Check(parent), callback, IntPtr.Zero);
        return terminal;
    }
    public static string Title(IntPtr h) {
        var text = new StringBuilder(256); GetWindowText(Check(h), text, text.Capacity);
        return text.ToString();
    }
    public static void Post(IntPtr terminal, uint message, long w, long l) {
        var name = new StringBuilder(128); GetClassName(Check(terminal), name, name.Capacity);
        if (name.ToString() != "GhosttyTerminal") throw new Exception("Expected the test terminal HWND");
        if (!PostMessage(terminal, message, new IntPtr(w), new IntPtr(l)))
            throw new Exception("Could not post to the test terminal");
    }
}
'@

$taskDir = Join-Path $env:TEMP ('ghostty-injected-text-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $taskDir | Out-Null
$logPath = Join-Path $taskDir 'keys.log'
$title = 'injected-text-' + [guid]::NewGuid().ToString('N')

# The stand-in program logs the UTF-16 code unit of every key it reads.
$childScript = @'
$log = '__LOG__'
[IO.File]::WriteAllText($log, '')
[Console]::Write([char]27 + ']2;__TITLE__' + [char]7)
[Console]::Out.Flush()
$deadline = (Get-Date).AddMinutes(2)
while ((Get-Date) -lt $deadline) {
    if (-not [Console]::KeyAvailable) { Start-Sleep -Milliseconds 20; continue }
    $key = [Console]::ReadKey($true)
    [IO.File]::AppendAllText($log, ('{0:X4}' -f [int]$key.KeyChar) + [Environment]::NewLine)
}
'@
$childScript = $childScript.Replace('__LOG__', $logPath.Replace("'", "''")).Replace('__TITLE__', $title)
$encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($childScript))
$arguments = '--config-default-files=false --auto-update=off --shell-integration=none --keybind=f9=toggle_readonly' +
    ' --command="powershell.exe -NoLogo -NoProfile -EncodedCommand ' + $encoded + '"'
$proc = $null

function Wait-For($condition, $description) {
    $deadline = (Get-Date).AddSeconds(30)
    while (-not (& $condition)) {
        $proc.Refresh()
        if ($proc.HasExited) { throw "Ghostty exited while waiting for $description" }
        if ((Get-Date) -gt $deadline) { throw "Timed out: $description. Diagnostics: $taskDir" }
        Start-Sleep -Milliseconds 100
    }
}

function Read-Keys {
    # The stand-in may be appending while this reads.
    try {
        $stream = New-Object IO.FileStream($logPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    } catch {
        return @()
    }
    try {
        $reader = New-Object IO.StreamReader($stream)
        return @($reader.ReadToEnd() -split "\r?\n" | Where-Object { $_ })
    } finally {
        $stream.Dispose()
    }
}

$passed = $false
try {
    $proc = Start-Process -FilePath $ExePath -ArgumentList $arguments -PassThru
    [InjectedTextTest]::ProcessId = $proc.Id
    Wait-For { $proc.Refresh(); $proc.MainWindowHandle -ne [IntPtr]::Zero } 'test window'
    $window = [InjectedTextTest]::Check($proc.MainWindowHandle)
    $terminal = [IntPtr]::Zero
    Wait-For { $script:terminal = [InjectedTextTest]::Terminal($window); $script:terminal -ne [IntPtr]::Zero } 'owned terminal child'
    # The title proves the stand-in is running and its output is parsed.
    Wait-For { [InjectedTextTest]::Title($window) -eq $title } 'stand-in program startup'

    $expected = New-Object System.Collections.Generic.List[string]
    function Send-Key([int]$virtualKey, [int]$scanCode) {
        [InjectedTextTest]::Post($terminal, [InjectedTextTest]::WM_KEYDOWN, $virtualKey, ($scanCode -shl 16) -bor 1)
        [InjectedTextTest]::Post($terminal, [InjectedTextTest]::WM_KEYUP, $virtualKey, 0xC0000000L -bor ($scanCode -shl 16) -bor 1)
    }
    function Send-Char([int]$codeUnit) {
        [InjectedTextTest]::Post($terminal, [InjectedTextTest]::WM_CHAR, $codeUnit, 1)
    }
    # What SendInput with KEYEVENTF_UNICODE delivers for one UTF-16 code unit.
    function Send-Packet([int]$codeUnit) {
        [InjectedTextTest]::Post($terminal, [InjectedTextTest]::WM_KEYDOWN, 0xE7, 1)
        if ($codeUnit -ne 0) { Send-Char $codeUnit }
        [InjectedTextTest]::Post($terminal, [InjectedTextTest]::WM_KEYUP, 0xE7, 0xC0000001L)
    }
    function Assert-Received($description) {
        $deadline = (Get-Date).AddSeconds(10)
        while (@(Read-Keys).Count -lt $expected.Count -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 50 }
        # Give a duplicate or stray character time to arrive.
        Start-Sleep -Milliseconds 400
        $actual = @(Read-Keys) -join ' '
        $wanted = $expected -join ' '
        if ($actual -ne $wanted) { throw "${description}: the program received [$actual], expected [$wanted]" }
        Write-Output "PASS=$description"
    }

    Send-Key 0x20 0x39
    $expected.Add('0020')
    Assert-Received 'ordinary key is delivered once'

    Send-Packet 0x4E2D
    $expected.Add('4E2D')
    Assert-Received 'Unicode packet character reaches the program'

    Send-Packet 0xD83D
    Send-Packet 0xDE00
    $expected.Add('D83D'); $expected.Add('DE00')
    Assert-Received 'character above U+FFFF arrives as a surrogate pair'

    Send-Char 0x7A
    $expected.Add('007A')
    Assert-Received 'character posted without a key reaches the program'

    # A posted packet without its WM_CHAR translates to NUL.
    Send-Packet 0
    Send-Char 0x6B
    $expected.Add('006B')
    Assert-Received 'packet without a character adds nothing'

    Send-Key 0x78 0x43 # F9: read-only on
    Send-Packet 0x4E2D
    Send-Char 0x79
    Send-Key 0x78 0x43 # F9: read-only off
    Send-Char 0x71
    $expected.Add('0071')
    Assert-Received 'read-only mode blocks injected text'
    $passed = $true
} finally {
    if ($proc) {
        $proc.Refresh()
        if (-not $proc.HasExited) {
            # Only terminate the process tree created above, never other Ghostty instances.
            & taskkill.exe /PID $proc.Id /T /F 2>$null | Out-Null
        }
    }
    # A failure keeps the key log for diagnosis.
    Complete-TestArtifacts $taskDir $passed
}
