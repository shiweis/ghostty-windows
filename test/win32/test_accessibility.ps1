param([Parameter(Mandatory=$true)][string]$ExePath)

# A screen reader's view of the terminal. This process is a UI Automation
# client: through the COM API that screen readers use it reads the text, the
# caret and the row rectangles of a test-owned window, and receives its
# events. It also moves the focus between split panes many times while it
# reads them, which deadlocked the window with the system's default provider.
# All input goes to validated windows of the test process as messages; no
# global input is used.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'support.ps1')
. (Join-Path $PSScriptRoot 'owned_windows.ps1')
Add-Type @'
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Threading;

// Parts of the interfaces in uiautomationclient.h. An underscore stands for
// methods that are not used, so that the others keep their place.
[ComImport, Guid("a543cc6a-f4ae-494b-8239-c814481187a8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IUiaTextRange {
    IUiaTextRange Clone();
    [return: MarshalAs(UnmanagedType.Bool)] bool Compare(IUiaTextRange range);
    int CompareEndpoints(int end, IUiaTextRange range, int targetEnd);
    void ExpandToEnclosingUnit(int unit);
    void _FindAttribute();
    IUiaTextRange FindText([MarshalAs(UnmanagedType.BStr)] string text, [MarshalAs(UnmanagedType.Bool)] bool backward, [MarshalAs(UnmanagedType.Bool)] bool ignoreCase);
    [return: MarshalAs(UnmanagedType.Struct)] object GetAttributeValue(int attribute);
    [return: MarshalAs(UnmanagedType.SafeArray, SafeArraySubType = VarEnum.VT_R8)] double[] GetBoundingRectangles();
    IUiaElement GetEnclosingElement();
    [return: MarshalAs(UnmanagedType.BStr)] string GetText(int maxLength);
    int Move(int unit, int count);
    int MoveEndpointByUnit(int end, int unit, int count);
    void MoveEndpointByRange(int end, IUiaTextRange range, int targetEnd);
}
[ComImport, Guid("ce4ae76a-e717-4c98-81ea-47371d028eb6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IUiaTextRangeArray {
    int Length { get; }
    IUiaTextRange GetElement(int index);
}
[StructLayout(LayoutKind.Sequential)] public struct UiaPoint { public int x, y; }
[ComImport, Guid("506a921a-fcc9-409f-b23b-37eb74106872"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IUiaTextPattern2 {
    IUiaTextRange RangeFromPoint(UiaPoint point);
    void _RangeFromChild();
    IUiaTextRangeArray GetSelection();
    IUiaTextRangeArray GetVisibleRanges();
    IUiaTextRange DocumentRange { get; }
    int SupportedTextSelection { get; }
    void _RangeFromAnnotation();
    IUiaTextRange GetCaretRange([MarshalAs(UnmanagedType.Bool)] out bool active);
}
[ComImport, Guid("d22108aa-8ac5-49a5-837b-37bbb3d7591e"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IUiaElement {
    void _0(); void _1(); void _2(); void _3(); void _4(); void _5(); void _6(); void _7(); void _8(); void _9();
    void _10(); void _11(); void _12();
    [return: MarshalAs(UnmanagedType.IUnknown)] object GetCurrentPattern(int pattern);
    void _14(); void _15(); void _16();
    int CurrentProcessId { get; }
    int CurrentControlType { get; }
    string CurrentLocalizedControlType { [return: MarshalAs(UnmanagedType.BStr)] get; }
    string CurrentName { [return: MarshalAs(UnmanagedType.BStr)] get; }
    void _21(); void _22();
    int CurrentHasKeyboardFocus { get; }
    int CurrentIsKeyboardFocusable { get; }
    void _25(); void _26();
    string CurrentClassName { [return: MarshalAs(UnmanagedType.BStr)] get; }
    void _28(); void _29(); void _30(); void _31(); void _32();
    IntPtr CurrentNativeWindowHandle { get; }
}
[ComImport, Guid("146c3c17-f12e-4e22-8c27-f894b9b79c69"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IUiaEventHandler { void HandleAutomationEvent(IUiaElement sender, int id); }
[ComImport, Guid("c270f6b5-5c69-4290-9745-7a7f97169468"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IUiaFocusHandler { void HandleFocusChangedEvent(IUiaElement sender); }
[ComImport, Guid("c7cb2637-e6c2-4d0c-85de-4948c02175c7"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IUiaNotificationHandler {
    void HandleNotificationEvent(IUiaElement sender, int kind, int processing, [MarshalAs(UnmanagedType.BStr)] string text, [MarshalAs(UnmanagedType.BStr)] string activity);
}
[ComImport, Guid("25f700c8-d816-4057-a9dc-3cbdee77e256"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IUia5 {
    void _0(); void _1(); void _2();
    IUiaElement ElementFromHandle(IntPtr hwnd);
    void _4(); void _5(); void _6(); void _7(); void _8(); void _9(); void _10(); void _11(); void _12(); void _13();
    void _14(); void _15(); void _16(); void _17(); void _18(); void _19(); void _20(); void _21(); void _22();
    void _23(); void _24(); void _25(); void _26(); void _27(); void _28();
    void AddAutomationEventHandler(int id, IUiaElement element, int scope, IntPtr cache, IUiaEventHandler handler);
    void _30(); void _31(); void _32(); void _33(); void _34(); void _35();
    void AddFocusChangedEventHandler(IntPtr cache, IUiaFocusHandler handler);
    void _37();
    void RemoveAllEventHandlers();
    void _39(); void _40(); void _41(); void _42(); void _43(); void _44(); void _45(); void _46(); void _47();
    void _48(); void _49(); void _50(); void _51(); void _52(); void _53(); void _54();
    void _55(); void _56(); void _57(); void _58(); void _59(); void _60(); void _61(); void _62(); void _63(); void _64();
    void AddNotificationEventHandler(IUiaElement element, int scope, IntPtr cache, IUiaNotificationHandler handler);
}

// PowerShell cannot call the interfaces above, so it gets this instead.
public class UiaRange {
    readonly IUiaTextRange range;
    public UiaRange(IUiaTextRange range) { this.range = range; }
    public UiaRange Clone() { return new UiaRange(range.Clone()); }
    public int CompareStart(UiaRange other) { return range.CompareEndpoints(0, other.range, 0); }
    public UiaRange Expand(int unit) { range.ExpandToEnclosingUnit(unit); return this; }
    public UiaRange Find(string text) {
        var found = range.FindText(text, false, true);
        return found == null ? null : new UiaRange(found);
    }
    public double[] Rectangles() { return range.GetBoundingRectangles(); }
    public string Text() { return range.GetText(-1); }
    public int Move(int unit, int count) { return range.Move(unit, count); }
    public IntPtr Window() { return range.GetEnclosingElement().CurrentNativeWindowHandle; }
}

[ClassInterface(ClassInterfaceType.None), ComVisible(true)]
public class UiaClient : IUiaEventHandler, IUiaFocusHandler, IUiaNotificationHandler {
    public const int Word = 2, Line = 3;
    [DllImport("user32")] static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);
    [DllImport("user32")] static extern uint GetDpiForWindow(IntPtr h);
    [DllImport("user32")] static extern bool ClientToScreen(IntPtr h, ref UiaPoint p);
    [DllImport("user32")] static extern bool GetClientRect(IntPtr h, out Rect r);
    [DllImport("user32", CharSet=CharSet.Unicode)] static extern IntPtr SendMessageTimeout(IntPtr h, uint m, IntPtr w, IntPtr l, uint flags, uint timeout, out IntPtr result);
    [StructLayout(LayoutKind.Sequential)] struct Rect { public int left, top, right, bottom; }

    readonly IUia5 uia = (IUia5)Activator.CreateInstance(Type.GetTypeFromCLSID(new Guid("e22ad333-b25f-460c-83d0-0581107395c9")));
    public readonly ConcurrentQueue<string> Output = new ConcurrentQueue<string>();
    public readonly ConcurrentQueue<long> Focused = new ConcurrentQueue<long>();
    public int TextChanged, CaretChanged;
    public static int ProcessId;

    IUiaElement Element(IntPtr hwnd) { return uia.ElementFromHandle(hwnd); }
    IUiaTextPattern2 Pattern(IntPtr hwnd) {
        object pattern = Element(hwnd).GetCurrentPattern(10024);
        if (pattern == null) throw new Exception("The pane has no text pattern");
        return (IUiaTextPattern2)pattern;
    }
    public int ControlType(IntPtr hwnd) { return Element(hwnd).CurrentControlType; }
    public string LocalizedControlType(IntPtr hwnd) { return Element(hwnd).CurrentLocalizedControlType; }
    public string Name(IntPtr hwnd) { return Element(hwnd).CurrentName; }
    public bool Focusable(IntPtr hwnd) { return Element(hwnd).CurrentIsKeyboardFocusable != 0; }
    public UiaRange Document(IntPtr hwnd) { return new UiaRange(Pattern(hwnd).DocumentRange); }
    public UiaRange FromPoint(IntPtr hwnd, double x, double y) {
        return new UiaRange(Pattern(hwnd).RangeFromPoint(new UiaPoint { x = (int)x, y = (int)y }));
    }
    public UiaRange Selection(IntPtr hwnd) {
        var ranges = Pattern(hwnd).GetSelection();
        if (ranges.Length != 1) throw new Exception("Expected one selected range");
        return new UiaRange(ranges.GetElement(0));
    }
    public string Read(IntPtr hwnd) { return Document(hwnd).Text(); }
    public string CaretLine(IntPtr hwnd) {
        bool active;
        return new UiaRange(Pattern(hwnd).GetCaretRange(out active)).Expand(Line).Text().TrimEnd('\n');
    }
    public bool CaretActive(IntPtr hwnd) { bool active; Pattern(hwnd).GetCaretRange(out active); return active; }
    public void Listen(IntPtr window) {
        var element = Element(window);
        uia.AddAutomationEventHandler(20015, element, 7, IntPtr.Zero, this); // subtree
        uia.AddAutomationEventHandler(20014, element, 7, IntPtr.Zero, this);
        uia.AddNotificationEventHandler(element, 7, IntPtr.Zero, this);
        uia.AddFocusChangedEventHandler(IntPtr.Zero, this);
    }
    public void Stop() { uia.RemoveAllEventHandlers(); }
    public void HandleAutomationEvent(IUiaElement sender, int id) {
        if (id == 20015) Interlocked.Increment(ref TextChanged); else Interlocked.Increment(ref CaretChanged);
    }
    public void HandleFocusChangedEvent(IUiaElement sender) {
        try { if (sender.CurrentProcessId == ProcessId) Focused.Enqueue(sender.CurrentNativeWindowHandle.ToInt64()); }
        catch (COMException) { } // The element is gone already.
    }
    public void HandleNotificationEvent(IUiaElement sender, int kind, int processing, string text, string activity) {
        if (activity == "TerminalTextOutput") Output.Enqueue(text);
    }
    public string TakeOutput() {
        string all = "", next;
        while (Output.TryDequeue(out next)) all += next;
        return all;
    }

    // Physical pixels, like the rectangles of UI Automation.
    public static void UsePhysicalPixels() { SetThreadDpiAwarenessContext(new IntPtr(-4)); }
    public static uint Dpi(IntPtr h) { return GetDpiForWindow(h); }
    public static int[] ClientArea(IntPtr h) {
        var p = new UiaPoint(); Rect r;
        if (!ClientToScreen(h, ref p) || !GetClientRect(h, out r)) throw new Exception("No client area");
        return new[] { p.x, p.y, r.right, r.bottom };
    }
    // Wait until a posted key moved the focus. Responds cannot tell: the
    // message that it sends overtakes posted ones.
    [DllImport("user32")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32")] static extern bool GetGUIThreadInfo(uint thread, ref Gui info);
    [StructLayout(LayoutKind.Sequential)] struct Gui { public uint size, flags; public IntPtr active, focus, capture, menu, move, caret; public Rect rect; }
    public static bool WaitFocus(IntPtr pane, int milliseconds) {
        uint pid, thread = GetWindowThreadProcessId(pane, out pid);
        var clock = System.Diagnostics.Stopwatch.StartNew();
        while (clock.ElapsedMilliseconds < milliseconds) {
            var info = new Gui(); info.size = (uint)Marshal.SizeOf(info);
            if (GetGUIThreadInfo(thread, ref info) && info.focus == pane) return true;
            Thread.Sleep(0);
        }
        return false;
    }
    public static bool Responds(IntPtr h) {
        IntPtr result;
        return SendMessageTimeout(h, 0, IntPtr.Zero, IntPtr.Zero, 2, 5000, out result) != IntPtr.Zero;
    }

    // Read the panes on another thread until Dispose, as a screen reader does
    // while the user works.
    public class Reader : IDisposable {
        readonly Thread thread; volatile bool stop; public int Reads; public string Failure;
        public Reader(IntPtr[] panes) {
            thread = new Thread(() => {
                try {
                    var client = new UiaClient();
                    while (!stop) foreach (var pane in panes) {
                        client.Name(pane);
                        client.CaretLine(pane);
                        client.Document(pane).Rectangles();
                        Reads++;
                    }
                } catch (Exception e) { Failure = e.ToString(); }
            });
            thread.SetApartmentState(ApartmentState.MTA);
            thread.IsBackground = true;
            thread.Start();
        }
        public void Dispose() { stop = true; if (!thread.Join(20000)) Failure = "A read did not return"; }
    }
}
'@

function Wait-For($condition, $description) {
    $deadline = (Get-Date).AddSeconds(20)
    while (-not (& $condition)) {
        $proc.Refresh()
        if ($proc.HasExited) { throw "Test process exited: $description" }
        if ((Get-Date) -gt $deadline) { throw "Timed out: $description. Diagnostics: $taskDir" }
        Start-Sleep -Milliseconds 50
    }
}
function Assert-Equal($actual, $expected, $description) {
    if ($actual -cne $expected) { throw "${description}: got [$actual], expected [$expected]" }
    Write-Output "PASS=$description"
}
function Assert-True($condition, $description) {
    if (-not $condition) { throw $description }
    Write-Output "PASS=$description"
}
function Send-Text([IntPtr]$pane, [string]$text) {
    foreach ($char in $text.ToCharArray()) { [OwnedTestWindows]::Post($pane, 0x102, [int]$char, 1) }
}
function Panes { @([OwnedTestWindows]::Find('GhosttyTerminal', $window)) }

Exit-IfSessionLocked 'The accessibility test'
$taskDir = Join-Path $env:TEMP ('ghostty-accessibility-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $taskDir | Out-Null
$script = Join-Path $taskDir 'start.cmd'
[IO.File]::WriteAllText($script, "@echo off`r`nprompt `$`$`$S`r`ntitle reader-test`r`ncls`r`necho alpha beta`r`necho.`r`necho gamma delta`r`n")
$arguments = '--config-default-files=false --auto-update=off --shell-integration=none --confirm-close-surface=false' +
    ' --window-width=60 --window-height=16 --keybind=f8=new_split:right --keybind=f7=goto_split:left --keybind=f6=goto_split:right' +
    ' --keybind=f9=new_tab --keybind=f5=close_surface --undo-timeout=1s' +
    ' --command="cmd.exe /d /q /k ' + $script + '"'
$proc = $null
$client = $null
$passed = $false
try {
    [UiaClient]::UsePhysicalPixels()
    $proc = Start-Process -FilePath $ExePath -ArgumentList $arguments -PassThru
    $procHandle = $proc.Handle
    [OwnedTestWindows]::Pid = $proc.Id
    [UiaClient]::ProcessId = $proc.Id
    Wait-For { @([OwnedTestWindows]::Find('GhosttyWindow', [IntPtr]::Zero)).Count -eq 1 } 'window'
    $window = [OwnedTestWindows]::Find('GhosttyWindow', [IntPtr]::Zero)[0]
    Wait-For { @(Panes).Count -eq 1 } 'terminal pane'
    $first = @(Panes)[0]
    $client = New-Object UiaClient

    Wait-For { $client.Read($first) -match 'gamma delta\n+\$ ' } 'program output'
    Assert-Equal $client.ControlType($first) 50030 'a pane is a document'
    Assert-Equal $client.LocalizedControlType($first) 'terminal' 'a pane is announced as a terminal'
    $name = $client.Name($first)
    Assert-True ($name -match 'reader-test|start\.cmd') "a pane has its title as its name ($name)"
    Assert-True $client.Focusable($first) 'a pane can have the focus'

    $range = $client.Document($first)
    $lines = $range.Text().Split("`n")
    Assert-Equal (($lines[0..2]) -join '|') 'alpha beta||gamma delta' 'the visible rows are the text'
    Assert-Equal $client.CaretLine($first) '$ ' 'the caret is at the prompt'
    Assert-Equal $client.Selection($first).Text() '' 'the selection is the empty caret'
    $walk = $range.Clone().Expand([UiaClient]::Line)
    Assert-Equal $walk.Text() "alpha beta`n" 'a line'
    Assert-Equal $walk.Move([UiaClient]::Line, 2) 2 'two lines down'
    Assert-Equal $walk.Expand([UiaClient]::Word).Text() 'gamma ' 'a word'
    Assert-Equal $walk.Window() $first 'a range belongs to its pane'
    Assert-Equal $range.Find('GAMMA').CompareStart($walk) 0 'text is found where it is'
    Assert-True ($null -eq $range.Find('absent')) 'absent text is not found'

    # Rectangles are in physical pixels at the scale of the monitor.
    $dpi = [UiaClient]::Dpi($first)
    $area = [UiaClient]::ClientArea($first)
    $rects = $range.Rectangles()
    $alpha = $rects[0..3]; $blank = $rects[4..7]; $gamma = $rects[8..11]
    $cell = $alpha[2] / 10
    Assert-True ($alpha[0] -ge $area[0] -and $alpha[1] -ge $area[1] -and
        $alpha[0] -lt $area[0] + $cell * 2 -and $alpha[1] -lt $area[1] + $alpha[3]) "the first row is at the top left ($dpi DPI)"
    Assert-Equal $gamma[2] ($cell * 11) 'a row is as wide as its text'
    Assert-Equal $blank[2] $cell 'a blank row has a place'
    Assert-Equal $gamma[1] ($alpha[1] + 2 * $alpha[3]) 'rows are one cell apart'
    $columns = [Math]::Floor(($area[2]) / $cell)
    Assert-True ($columns -ge 60 -and $columns -le 64) "60 columns fit the pane ($columns)"
    $hit = $client.FromPoint($first, $gamma[0] + $cell * 6.5, $gamma[1] + $gamma[3] / 2)
    Assert-Equal $hit.Expand([UiaClient]::Word).Text() "delta`n" 'a point finds the word under it'

    # Events. The first check after a client subscribes only notes the screen.
    $client.Listen($window)
    Send-Text $first ' '
    Wait-For { $client.CaretLine($first) -eq '$  ' } 'typed space'
    Start-Sleep -Milliseconds 500
    [void]$client.TakeOutput()
    $textChanged = $client.TextChanged; $caretChanged = $client.CaretChanged
    Send-Text $first 'echo new output'
    Wait-For { $client.CaretLine($first) -eq '$  echo new output' } 'typed command'
    Wait-For { $client.TextChanged -gt $textChanged -and $client.CaretChanged -gt $caretChanged } 'text and caret events'
    Start-Sleep -Milliseconds 300
    Assert-Equal $client.TakeOutput() '' 'typed text is not announced as output'
    Send-Text $first "`r"
    $announced = ''
    Wait-For { $script:announced += $client.TakeOutput(); $script:announced.Contains("new output`n") } 'output notification'
    Start-Sleep -Milliseconds 300
    $announced += $client.TakeOutput()
    Assert-Equal $announced.Replace("`$`n", '') "new output`n" 'only new output is announced'

    # Focus. The window may be in the background, where the focus of its
    # thread still moves.
    [OwnedTestWindows]::Key($first, 0x77) # F8
    Wait-For { @(Panes).Count -eq 2 } 'split'
    $second = @(Panes | Where-Object { $_ -ne $first })[0]
    Wait-For { $client.Read($second) -match 'gamma delta' } 'output of the second pane'
    Wait-For { [OwnedTestWindows]::Focus($window) -eq $second } 'focus in the second pane'
    function Expect-Focus($pane, $key, $from, $description) {
        $seen = [long]0
        while ($client.Focused.TryDequeue([ref]$seen)) { }
        [OwnedTestWindows]::Key($from, $key)
        $script:last = 0
        Wait-For {
            while ($client.Focused.TryDequeue([ref]$seen)) { $script:last = $seen }
            $script:last -eq $pane.ToInt64()
        } $description
        Write-Output "PASS=$description"
    }
    Expect-Focus $first 0x76 $second 'focus on the other pane is announced'
    Assert-True ($client.CaretActive($first) -and -not $client.CaretActive($second)) 'only the caret of the focused pane is active'
    Expect-Focus $second 0x75 $first 'focus back is announced'

    $reader = New-Object UiaClient+Reader (,[IntPtr[]]@($first, $second))
    try {
        for ($i = 0; ($i -lt 150 -or $reader.Reads -lt 300) -and -not $reader.Failure; $i++) {
            if ($i % 10 -eq 0) { Send-Text $second "echo $i`r" }
            foreach ($step in @(@($second, 0x76, $first), @($first, 0x75, $second))) {
                [OwnedTestWindows]::Key($step[0], $step[1])
                if (-not [UiaClient]::WaitFocus($step[2], 10000)) {
                    throw "The window hangs after $i focus changes. Diagnostics: $taskDir"
                }
            }
        }
    } finally { $reader.Dispose() }
    if ($reader.Failure) { throw "Reading during focus changes failed: $($reader.Failure)" }
    Assert-True ([UiaClient]::Responds($window)) "the window responds after $($i * 2) focus changes and $($reader.Reads) reads"

    # A tab, with the first one hidden but still readable.
    [OwnedTestWindows]::Key($second, 0x78) # F9
    Wait-For { @(Panes).Count -eq 1 } 'new tab'
    $third = @(Panes)[0]
    Wait-For { $client.Focused.ToArray() -contains $third.ToInt64() } 'focus in a new tab is announced'
    Write-Output 'PASS=focus in a new tab is announced'
    Send-Text $second "echo hidden`r"
    Wait-For { $client.Read($second) -match '\nhidden\n' } 'output of a hidden pane'
    Write-Output 'PASS=a hidden pane stays readable'

    # Objects of a closed pane fail, and do not take the app with them. The
    # pane lives on while the close can be undone, so they fail only after
    # undo-timeout.
    $kept = $client.Document($third)
    Wait-For { $client.Read($third) -match 'gamma delta' } 'output of the third pane'
    [OwnedTestWindows]::Key($third, 0x74) # F5
    Wait-For { @(Panes).Count -eq 2 } 'closed tab'
    Wait-For { try { [void]$kept.Text(); $false } catch { $true } } 'a range of a closed pane fails'
    Write-Output 'PASS=a range of a closed pane fails'
    Assert-True ([UiaClient]::Responds($window)) 'the window responds after closing a pane that a client reads'
    Assert-True ($client.Read($first) -match 'alpha|echo') 'the other panes stay readable'

    [OwnedTestWindows]::Post($window, 0x10, 0, 0)
    if (-not $proc.WaitForExit(15000)) { throw 'The app does not exit while a client holds its objects' }
    Assert-Equal $proc.ExitCode 0 'the app exits while a client holds its objects'
    $passed = $true
} finally {
    if ($proc) {
        $proc.Refresh()
        # Only terminate the process tree created above, never other instances.
        if (-not $proc.HasExited) { & taskkill.exe /PID $proc.Id /T /F 2>$null | Out-Null }
    }
    Complete-TestArtifacts $taskDir $passed
}
