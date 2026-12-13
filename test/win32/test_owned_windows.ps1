# Run with -NoProfile under Windows PowerShell 5.1 and under PowerShell 7:
# owned_windows.ps1 has to compile and work in both. The test's own window is
# a plain system control, shown off screen without activation; no input is
# sent and the focus does not move.
$ErrorActionPreference = 'Stop'

function Assert-True($condition, [string]$description) {
    if (-not $condition) { throw $description }
    Write-Output "PASS=$description"
}

function Wait-Until([scriptblock]$condition, [int]$seconds = 10) {
    $deadline = (Get-Date).AddSeconds($seconds)
    while (-not (& $condition)) {
        if ((Get-Date) -gt $deadline) { return $false }
        Start-Sleep -Milliseconds 50
    }
    return $true
}

. (Join-Path $PSScriptRoot 'owned_windows.ps1')

Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class OwnedWindowsTestNative {
    [DllImport("user32")] public static extern IntPtr GetDesktopWindow();
    [DllImport("user32", CharSet=CharSet.Unicode)] public static extern IntPtr CreateWindowExW(uint exStyle, string type, string title, uint style, int x, int y, int width, int height, IntPtr parent, IntPtr menu, IntPtr instance, IntPtr param);
    [DllImport("user32")] public static extern bool ShowWindow(IntPtr h, int command);
    [DllImport("user32")] public static extern bool UpdateWindow(IntPtr h);
    [DllImport("user32")] public static extern bool DestroyWindow(IntPtr h);
    [DllImport("user32")] public static extern uint GetSysColor(int index);
}
'@

[OwnedTestWindows]::Pid = [uint32]$PID

# WS_POPUP | SS_WHITERECT: a rectangle in the system window color.
# WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE keeps it off the taskbar and unfocused.
$title = 'owned-windows-test'
$window = [OwnedWindowsTestNative]::CreateWindowExW(0x08000080, 'STATIC', $title, [uint32]2147483654, -32000, -32000, 120, 80,
    [IntPtr]::Zero, [IntPtr]::Zero, [IntPtr]::Zero, [IntPtr]::Zero)
if ($window -eq [IntPtr]::Zero) { throw 'Could not create the test window.' }
try {
    $null = [OwnedWindowsTestNative]::ShowWindow($window, 4) # SW_SHOWNOACTIVATE
    $null = [OwnedWindowsTestNative]::UpdateWindow($window)

    Assert-True (@([OwnedTestWindows]::Find('Static', [IntPtr]::Zero)) -contains $window) 'a visible window of this process is found by class'
    Assert-True (@([OwnedTestWindows]::Find('GhosttyNoSuchClass', [IntPtr]::Zero)).Count -eq 0) 'no window is found for a class this process lacks'
    Assert-True ([OwnedTestWindows]::Title($window) -eq $title) 'the title of an owned window is read'
    Assert-True ([OwnedTestWindows]::ControlText($window) -eq $title) 'the text of an owned control is read'
    [OwnedTestWindows]::Post($window, 0, 0, 0) # WM_NULL
    Assert-True $true 'a message is posted to an owned window'

    # The first capture of a window just shown can come back black, so wait
    # for the color as the window tests do.
    $color = [OwnedWindowsTestNative]::GetSysColor(5) # COLOR_WINDOW
    Assert-True (Wait-Until { [OwnedTestWindows]::HasColor($window, $color) }) 'the color of an owned window is matched'
    Assert-True (-not [OwnedTestWindows]::HasColor($window, ($color -bxor 0x808080))) 'another color is not matched'

    # The desktop window belongs to another process: nothing is read from
    # it and nothing is posted to it.
    $foreign = [OwnedWindowsTestNative]::GetDesktopWindow()
    Assert-True ([OwnedTestWindows]::Title($foreign) -eq '') "another process's title is not read"
    Assert-True ([OwnedTestWindows]::ControlText($foreign) -eq '') "another process's control text is not read"
    Assert-True (@([OwnedTestWindows]::Find('Static', $foreign)).Count -eq 0) "another process's children are not searched"
    Assert-True ([OwnedTestWindows]::Focus($foreign) -eq [IntPtr]::Zero) "another process's focus is not reported"
    Assert-True (-not [OwnedTestWindows]::HasColor($foreign, $color)) "another process's window is not captured"
    $refused = $false
    try { [OwnedTestWindows]::Post($foreign, 0, 0, 0) } catch { $refused = $true }
    Assert-True $refused "a message is not posted to another process's window"
} finally {
    $null = [OwnedWindowsTestNative]::DestroyWindow($window)
}
Write-Output 'PASS=owned_windows.ps1'
