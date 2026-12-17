//! Win32 API type definitions and extern function declarations.
//! These supplement what is available in std.os.windows.

const std = @import("std");

// Re-export commonly used types from std
pub const HWND = std.os.windows.HWND;
pub const HINSTANCE = std.os.windows.HINSTANCE;
pub const HDC = *opaque {};
pub const HGLRC = *opaque {};
pub const HMENU = *opaque {};
pub const HICON = *opaque {};
pub const HCURSOR = *opaque {};
pub const HBRUSH = *opaque {};

pub const POINT = extern struct {
    x: i32,
    y: i32,
};

pub const RECT = extern struct {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,
};

pub const MSG = extern struct {
    hwnd: ?HWND,
    message: u32,
    wParam: usize,
    lParam: isize,
    time: u32,
    pt: POINT,
};

pub const WNDCLASSEXW = extern struct {
    cbSize: u32,
    style: u32,
    lpfnWndProc: *const fn (HWND, u32, usize, isize) callconv(.winapi) isize,
    cbClsExtra: i32,
    cbWndExtra: i32,
    hInstance: ?HINSTANCE,
    hIcon: ?HICON,
    hCursor: ?HCURSOR,
    hbrBackground: ?HBRUSH,
    lpszMenuName: ?[*:0]const u16,
    lpszClassName: [*:0]const u16,
    hIconSm: ?HICON,
};

pub const PIXELFORMATDESCRIPTOR = extern struct {
    nSize: u16,
    nVersion: u16,
    dwFlags: u32,
    iPixelType: u8,
    cColorBits: u8,
    cRedBits: u8,
    cRedShift: u8,
    cGreenBits: u8,
    cGreenShift: u8,
    cBlueBits: u8,
    cBlueShift: u8,
    cAlphaBits: u8,
    cAlphaShift: u8,
    cAccumBits: u8,
    cAccumRedBits: u8,
    cAccumGreenBits: u8,
    cAccumBlueBits: u8,
    cAccumAlphaBits: u8,
    cDepthBits: u8,
    cStencilBits: u8,
    cAuxBuffers: u8,
    iLayerType: u8,
    bReserved: u8,
    dwLayerMask: u32,
    dwVisibleMask: u32,
    dwDamageMask: u32,
};

// Window class styles
pub const CS_HREDRAW: u32 = 0x0002;
pub const CS_VREDRAW: u32 = 0x0001;
pub const CS_OWNDC: u32 = 0x0020;
pub const CS_DBLCLKS: u32 = 0x0008;

// Window styles
pub const WS_OVERLAPPEDWINDOW: u32 = 0x00CF0000;
pub const WS_POPUP: u32 = 0x80000000;
pub const WS_CLIPCHILDREN: u32 = 0x02000000;
pub const WS_THICKFRAME: u32 = 0x00040000;
pub const WS_CAPTION: u32 = 0x00C00000;

// Extended window styles
pub const WS_EX_LAYERED: u32 = 0x00080000;
pub const WS_EX_TOOLWINDOW: u32 = 0x00000080;
pub const WS_EX_NOREDIRECTIONBITMAP: u32 = 0x00200000;
pub const LWA_ALPHA: u32 = 0x00000002;

// Window long indices
pub const GWL_STYLE: i32 = -16;
pub const GWL_EXSTYLE: i32 = -20;

// SetWindowPos flags
pub const SWP_NOSIZE: u32 = 0x0001;
pub const SWP_NOMOVE: u32 = 0x0002;
pub const SWP_NOZORDER: u32 = 0x0004;
pub const SWP_NOOWNERZORDER: u32 = 0x0200;
pub const SWP_FRAMECHANGED: u32 = 0x0020;
pub const SWP_HIDEWINDOW: u32 = 0x0080;

// MonitorFromWindow flags
pub const MONITOR_DEFAULTTONEAREST: u32 = 0x00000002;

pub const HMONITOR = *opaque {};

pub const MONITORINFO = extern struct {
    cbSize: u32,
    rcMonitor: RECT,
    rcWork: RECT,
    dwFlags: u32,
};

// Window messages
pub const WM_USER: u32 = 0x0400;
pub const WM_APP: u32 = 0x8000;
pub const WM_QUIT: u32 = 0x0012;
pub const WM_CLOSE: u32 = 0x0010;
pub const WM_DESTROY: u32 = 0x0002;
pub const PM_REMOVE: u32 = 0x0001;
pub const PM_NOREMOVE: u32 = 0x0000;
pub const WM_SIZE: u32 = 0x0005;
// WM_SIZE wParam values.
pub const SIZE_RESTORED: usize = 0;
pub const SIZE_MINIMIZED: usize = 1;
pub const SIZE_MAXIMIZED: usize = 2;
pub const WM_MOVE: u32 = 0x0003;
pub const WM_WINDOWPOSCHANGED: u32 = 0x0047;
pub const WM_SETFOCUS: u32 = 0x0007;
pub const WM_KILLFOCUS: u32 = 0x0008;
pub const WM_GETOBJECT: u32 = 0x003D;
/// MSAA object IDs queried via WM_GETOBJECT lparam. OBJID_CLIENT is the
/// main one — returning 0 (not -4 as some docs suggest) before reaching
/// DefWindowProc skips the oleacc default proxy that otherwise causes
/// re-entrant focus / IME deadlocks under our multi-HWND split layout.
pub const OBJID_CLIENT: i32 = -4;
/// The object ID with which UI Automation asks for a provider.
pub const UiaRootObjectId: i32 = -25;

/// The object ID in the LPARAM of a WM_GETOBJECT. Only its low 32 bits
/// count: the sender may not have extended the sign.
pub fn objectId(lparam: isize) i32 {
    return @truncate(lparam);
}

test "the object ID of WM_GETOBJECT ignores the upper half of the LPARAM" {
    try std.testing.expectEqual(OBJID_CLIENT, objectId(-4));
    try std.testing.expectEqual(OBJID_CLIENT, objectId(0xFFFFFFFC));
    try std.testing.expectEqual(UiaRootObjectId, objectId(0xFFFFFFE7));
}
pub const WM_DWMCOMPOSITIONCHANGED: u32 = 0x031E;
pub const WM_ERASEBKGND: u32 = 0x0014;
pub const WM_PAINT: u32 = 0x000F;
pub const WM_NCHITTEST: u32 = 0x0084;
pub const WM_TIMER: u32 = 0x0113;
pub const WM_ENTERSIZEMOVE: u32 = 0x0231;
pub const WM_EXITSIZEMOVE: u32 = 0x0232;
pub const WM_KEYDOWN: u32 = 0x0100;
pub const WM_KEYUP: u32 = 0x0101;
pub const WM_CHAR: u32 = 0x0102;
pub const WM_DEADCHAR: u32 = 0x0103;
pub const WM_SYSKEYDOWN: u32 = 0x0104;
pub const WM_SYSKEYUP: u32 = 0x0105;
pub const WM_SYSCHAR: u32 = 0x0106;
pub const WM_SYSDEADCHAR: u32 = 0x0107;
pub const WM_MOUSEMOVE: u32 = 0x0200;
pub const WM_LBUTTONDOWN: u32 = 0x0201;
pub const WM_LBUTTONUP: u32 = 0x0202;
pub const WM_LBUTTONDBLCLK: u32 = 0x0203;
pub const WM_RBUTTONDOWN: u32 = 0x0204;
pub const WM_RBUTTONUP: u32 = 0x0205;
pub const WM_MBUTTONDOWN: u32 = 0x0207;
pub const WM_MBUTTONUP: u32 = 0x0208;
pub const WM_XBUTTONDOWN: u32 = 0x020B;
pub const WM_XBUTTONUP: u32 = 0x020C;
// GET_XBUTTON_WPARAM(wParam) high word values.
pub const XBUTTON1: usize = 0x0001; // "Back"
pub const XBUTTON2: usize = 0x0002; // "Forward"
pub const WM_MOUSEWHEEL: u32 = 0x020A;
pub const WM_MOUSEHWHEEL: u32 = 0x020E;
pub const WM_SETCURSOR: u32 = 0x0020;
pub const WM_CANCELMODE: u32 = 0x001F;
pub const WM_CAPTURECHANGED: u32 = 0x0215;
pub const WM_DPICHANGED: u32 = 0x02E0;

// WM_SETCURSOR hit-test values
pub const HTCLIENT: u16 = 1;
pub const HTTRANSPARENT: i16 = -1;

// IME messages
pub const WM_IME_STARTCOMPOSITION: u32 = 0x010D;
pub const WM_IME_ENDCOMPOSITION: u32 = 0x010E;
pub const WM_IME_COMPOSITION: u32 = 0x010F;
pub const WM_IME_SETCONTEXT: u32 = 0x0281;
// WM_IME_SETCONTEXT lparam bit: show the default composition window.
pub const ISC_SHOWUICOMPOSITIONWINDOW: isize = 0x80000000;

// IME composition string flags
pub const GCS_COMPSTR: u32 = 0x0008;
pub const GCS_RESULTSTR: u32 = 0x0800;

// IME composition form styles
pub const CFS_POINT: u32 = 0x0002;

// Virtual key codes
pub const VK_PROCESSKEY: u16 = 0xE5;
pub const VK_PACKET: u16 = 0xE7;
pub const VK_BACK: u16 = 0x08;
pub const VK_TAB: u16 = 0x09;
pub const VK_RETURN: u16 = 0x0D;
pub const VK_SHIFT: u16 = 0x10;
pub const VK_CONTROL: u16 = 0x11;
pub const VK_MENU: u16 = 0x12; // Alt key
pub const VK_PAUSE: u16 = 0x13;
pub const VK_CAPITAL: u16 = 0x14; // Caps Lock
pub const VK_ESCAPE: u16 = 0x1B;
pub const VK_SPACE: u16 = 0x20;
pub const VK_PRIOR: u16 = 0x21; // Page Up
pub const VK_NEXT: u16 = 0x22; // Page Down
pub const VK_END: u16 = 0x23;
pub const VK_HOME: u16 = 0x24;
pub const VK_LEFT: u16 = 0x25;
pub const VK_UP: u16 = 0x26;
pub const VK_RIGHT: u16 = 0x27;
pub const VK_DOWN: u16 = 0x28;
pub const VK_INSERT: u16 = 0x2D;
pub const VK_DELETE: u16 = 0x2E;
// 0-9 keys are 0x30-0x39 (same as ASCII)
// A-Z keys are 0x41-0x5A (same as ASCII uppercase)
pub const VK_LWIN: u16 = 0x5B;
pub const VK_RWIN: u16 = 0x5C;
pub const VK_APPS: u16 = 0x5D; // Context menu key
pub const VK_NUMPAD0: u16 = 0x60;
pub const VK_NUMPAD1: u16 = 0x61;
pub const VK_NUMPAD2: u16 = 0x62;
pub const VK_NUMPAD3: u16 = 0x63;
pub const VK_NUMPAD4: u16 = 0x64;
pub const VK_NUMPAD5: u16 = 0x65;
pub const VK_NUMPAD6: u16 = 0x66;
pub const VK_NUMPAD7: u16 = 0x67;
pub const VK_NUMPAD8: u16 = 0x68;
pub const VK_NUMPAD9: u16 = 0x69;
pub const VK_MULTIPLY: u16 = 0x6A;
pub const VK_ADD: u16 = 0x6B;
pub const VK_SEPARATOR: u16 = 0x6C;
pub const VK_SUBTRACT: u16 = 0x6D;
pub const VK_DECIMAL: u16 = 0x6E;
pub const VK_DIVIDE: u16 = 0x6F;
pub const VK_F1: u16 = 0x70;
pub const VK_F2: u16 = 0x71;
pub const VK_F3: u16 = 0x72;
pub const VK_F4: u16 = 0x73;
pub const VK_F5: u16 = 0x74;
pub const VK_F6: u16 = 0x75;
pub const VK_F7: u16 = 0x76;
pub const VK_F8: u16 = 0x77;
pub const VK_F9: u16 = 0x78;
pub const VK_F10: u16 = 0x79;
pub const VK_F11: u16 = 0x7A;
pub const VK_F12: u16 = 0x7B;
pub const VK_F13: u16 = 0x7C;
pub const VK_F14: u16 = 0x7D;
pub const VK_F15: u16 = 0x7E;
pub const VK_F16: u16 = 0x7F;
pub const VK_F17: u16 = 0x80;
pub const VK_F18: u16 = 0x81;
pub const VK_F19: u16 = 0x82;
pub const VK_F20: u16 = 0x83;
pub const VK_F21: u16 = 0x84;
pub const VK_F22: u16 = 0x85;
pub const VK_F23: u16 = 0x86;
pub const VK_F24: u16 = 0x87;
pub const VK_NUMLOCK: u16 = 0x90;
pub const VK_SCROLL: u16 = 0x91;
pub const VK_LSHIFT: u16 = 0xA0;
pub const VK_RSHIFT: u16 = 0xA1;
pub const VK_LCONTROL: u16 = 0xA2;
pub const VK_RCONTROL: u16 = 0xA3;
pub const VK_LMENU: u16 = 0xA4;
pub const VK_RMENU: u16 = 0xA5;
pub const VK_OEM_1: u16 = 0xBA; // ';:' on US
pub const VK_OEM_PLUS: u16 = 0xBB; // '=+' on US
pub const VK_OEM_COMMA: u16 = 0xBC; // ',<' on US
pub const VK_OEM_MINUS: u16 = 0xBD; // '-_' on US
pub const VK_OEM_PERIOD: u16 = 0xBE; // '.>' on US
pub const VK_OEM_2: u16 = 0xBF; // '/?' on US
pub const VK_OEM_3: u16 = 0xC0; // '`~' on US
pub const VK_OEM_4: u16 = 0xDB; // '[{' on US
pub const VK_OEM_5: u16 = 0xDC; // '\|' on US
pub const VK_OEM_6: u16 = 0xDD; // ']}' on US
pub const VK_OEM_7: u16 = 0xDE; // ''"' on US

// WHEEL_DELTA for mouse wheel normalization
pub const WHEEL_DELTA: i16 = 120;

// Show window commands
pub const SW_HIDE: i32 = 0;
pub const SW_SHOW: i32 = 5;
pub const SW_MAXIMIZE: i32 = 3;
pub const SW_RESTORE: i32 = 9;

// Font weight constants
pub const FW_NORMAL: i32 = 400;

// Character set constants
pub const DEFAULT_CHARSET: u32 = 1;

// Window long pointer indices
pub const GWLP_HWNDPARENT: i32 = -8;
pub const GWLP_USERDATA: i32 = -21;

// HWND_MESSAGE for message-only windows
pub const HWND_MESSAGE: ?HWND = @ptrFromInt(@as(usize, @bitCast(@as(isize, -3))));

// Pixel format descriptor flags
pub const PFD_DRAW_TO_WINDOW: u32 = 0x00000004;
pub const PFD_SUPPORT_OPENGL: u32 = 0x00000020;
pub const PFD_DOUBLEBUFFER: u32 = 0x00000001;
pub const PFD_TYPE_RGBA: u8 = 0;

// CreateWindowEx defaults
pub const CW_USEDEFAULT: i32 = @bitCast(@as(u32, 0x80000000));

// Standard icon IDs (MAKEINTRESOURCE values)
pub const IDI_APPLICATION: usize = 32512;

/// Resource ID of the application icon (matches ID_ICON_GHOSTTY in
/// dist/windows/ghostty.rc).
pub const IDI_GHOSTTY: usize = 1;

pub extern "user32" fn LoadIconW(
    hInstance: ?HINSTANCE,
    lpIconName: usize,
) callconv(.winapi) ?HICON;

// Standard cursor IDs (MAKEINTRESOURCE values)
pub const IDC_ARROW: usize = 32512;
pub const IDC_IBEAM: usize = 32513;
pub const IDC_WAIT: usize = 32514;
pub const IDC_CROSS: usize = 32515;
pub const IDC_SIZEALL: usize = 32646;
pub const IDC_SIZENWSE: usize = 32642;
pub const IDC_SIZENESW: usize = 32643;
pub const IDC_SIZEWE: usize = 32644;
pub const IDC_SIZENS: usize = 32645;
pub const IDC_NO: usize = 32648;
pub const IDC_HAND: usize = 32649;
pub const IDC_APPSTARTING: usize = 32650;

// -----------------------------------------------------------------------
// Win32 API extern declarations
// -----------------------------------------------------------------------

pub extern "user32" fn RegisterClassExW(
    *const WNDCLASSEXW,
) callconv(.winapi) u16;

pub extern "user32" fn UnregisterClassW(
    lpClassName: [*:0]const u16,
    hInstance: ?HINSTANCE,
) callconv(.winapi) i32;

pub extern "user32" fn CreateWindowExW(
    dwExStyle: u32,
    lpClassName: [*:0]const u16,
    lpWindowName: [*:0]const u16,
    dwStyle: u32,
    x: i32,
    y: i32,
    nWidth: i32,
    nHeight: i32,
    hWndParent: ?HWND,
    hMenu: ?HMENU,
    hInstance: ?HINSTANCE,
    lpParam: ?*anyopaque,
) callconv(.winapi) ?HWND;

pub extern "user32" fn ShowWindow(
    hWnd: HWND,
    nCmdShow: i32,
) callconv(.winapi) i32;

pub extern "user32" fn UpdateWindow(
    hWnd: HWND,
) callconv(.winapi) i32;

pub extern "user32" fn GetMessageW(
    lpMsg: *MSG,
    hWnd: ?HWND,
    wMsgFilterMin: u32,
    wMsgFilterMax: u32,
) callconv(.winapi) i32;

pub extern "user32" fn PeekMessageW(
    lpMsg: *MSG,
    hWnd: ?HWND,
    wMsgFilterMin: u32,
    wMsgFilterMax: u32,
    wRemoveMsg: u32,
) callconv(.winapi) i32;

pub extern "user32" fn TranslateMessage(
    lpMsg: *const MSG,
) callconv(.winapi) i32;

pub extern "user32" fn DispatchMessageW(
    lpMsg: *const MSG,
) callconv(.winapi) isize;

pub extern "user32" fn PostMessageW(
    hWnd: HWND,
    Msg: u32,
    wParam: usize,
    lParam: isize,
) callconv(.winapi) i32;

pub extern "user32" fn DestroyWindow(
    hWnd: HWND,
) callconv(.winapi) i32;

pub extern "user32" fn DefWindowProcW(
    hWnd: HWND,
    Msg: u32,
    wParam: usize,
    lParam: isize,
) callconv(.winapi) isize;

pub extern "user32" fn PostQuitMessage(
    nExitCode: i32,
) callconv(.winapi) void;

pub extern "user32" fn GetClientRect(
    hWnd: HWND,
    lpRect: *RECT,
) callconv(.winapi) i32;

pub extern "user32" fn GetDC(
    hWnd: ?HWND,
) callconv(.winapi) ?HDC;

pub extern "user32" fn ReleaseDC(
    hWnd: ?HWND,
    hDC: HDC,
) callconv(.winapi) i32;

pub extern "user32" fn SetWindowLongPtrW(
    hWnd: HWND,
    nIndex: i32,
    dwNewLong: isize,
) callconv(.winapi) isize;

pub extern "user32" fn GetWindowLongPtrW(
    hWnd: HWND,
    nIndex: i32,
) callconv(.winapi) isize;

// Safe only for 16-bit GCW_* indices (e.g. GCW_ATOM). For pointer-sized
// GCLP_* indices use GetClassLongPtrW.
pub extern "user32" fn GetClassLongW(
    hWnd: HWND,
    nIndex: i32,
) callconv(.winapi) u32;

pub const GCW_ATOM: i32 = -32;

pub const GetCursorPos_ = struct {
    extern "user32" fn GetCursorPos(
        lpPoint: *POINT,
    ) callconv(.winapi) i32;
}.GetCursorPos;

pub extern "user32" fn ScreenToClient(
    hWnd: HWND,
    lpPoint: *POINT,
) callconv(.winapi) i32;

pub extern "user32" fn ClientToScreen(
    hWnd: HWND,
    lpPoint: *POINT,
) callconv(.winapi) i32;

pub extern "user32" fn GetParent(
    hWnd: HWND,
) callconv(.winapi) ?HWND;

pub extern "user32" fn SetParent(
    hWndChild: HWND,
    hWndNewParent: ?HWND,
) callconv(.winapi) ?HWND;

pub extern "user32" fn AdjustWindowRectEx(
    lpRect: *RECT,
    dwStyle: u32,
    bMenu: i32,
    dwExStyle: u32,
) callconv(.winapi) i32;

pub extern "user32" fn GetDpiForWindow(
    hWnd: HWND,
) callconv(.winapi) u32;

pub extern "user32" fn GetCapture() callconv(.winapi) ?HWND;
pub extern "user32" fn WindowFromPoint(point: POINT) callconv(.winapi) ?HWND;

pub const MDT_EFFECTIVE_DPI = 0;
pub extern "shcore" fn GetDpiForMonitor(
    monitor: HMONITOR,
    dpi_type: c_int,
    dpi_x: *u32,
    dpi_y: *u32,
) callconv(.winapi) HRESULT;

pub extern "user32" fn MessageBeep(
    uType: u32,
) callconv(.winapi) i32;

pub extern "user32" fn SetWindowTextW(
    hWnd: HWND,
    lpString: [*:0]const u16,
) callconv(.winapi) i32;

pub extern "user32" fn ValidateRect(
    hWnd: ?HWND,
    lpRect: ?*const RECT,
) callconv(.winapi) i32;

pub extern "user32" fn InvalidateRect(
    hWnd: ?HWND,
    lpRect: ?*const RECT,
    bErase: i32,
) callconv(.winapi) i32;

pub extern "user32" fn LoadCursorW(
    hInstance: ?HINSTANCE,
    lpCursorName: usize,
) callconv(.winapi) ?HCURSOR;

pub extern "user32" fn GetKeyState(
    nVirtKey: i32,
) callconv(.winapi) i16;

pub extern "kernel32" fn GetModuleHandleW(
    lpModuleName: ?[*:0]const u16,
) callconv(.winapi) ?HINSTANCE;

pub extern "user32" fn ToUnicode(
    wVirtKey: u32,
    wScanCode: u32,
    lpKeyState: *const [256]u8,
    pwszBuff: [*]u16,
    cchBuff: i32,
    wFlags: u32,
) callconv(.winapi) i32;

pub extern "user32" fn GetKeyboardState(
    lpKeyState: *[256]u8,
) callconv(.winapi) i32;

pub extern "user32" fn SetCapture(
    hWnd: HWND,
) callconv(.winapi) ?HWND;

pub extern "user32" fn ReleaseCapture() callconv(.winapi) i32;

pub extern "user32" fn GetWindowLongW(
    hWnd: HWND,
    nIndex: i32,
) callconv(.winapi) u32;

pub extern "user32" fn SetWindowLongW(
    hWnd: HWND,
    nIndex: i32,
    dwNewLong: u32,
) callconv(.winapi) u32;

pub extern "user32" fn SetWindowPos(
    hWnd: HWND,
    hWndInsertAfter: ?HWND,
    X: i32,
    Y: i32,
    cx: i32,
    cy: i32,
    uFlags: u32,
) callconv(.winapi) i32;

pub const HDWP = *opaque {};
pub extern "user32" fn BeginDeferWindowPos(count: i32) callconv(.winapi) ?HDWP;
pub extern "user32" fn DeferWindowPos(batch: HDWP, hwnd: HWND, after: ?HWND, x: i32, y: i32, width: i32, height: i32, flags: u32) callconv(.winapi) ?HDWP;
pub extern "user32" fn EndDeferWindowPos(batch: HDWP) callconv(.winapi) i32;

pub extern "user32" fn SetLayeredWindowAttributes(
    hwnd: HWND,
    color_key: u32,
    alpha: u8,
    flags: u32,
) callconv(.winapi) i32;

pub extern "user32" fn GetWindowRect(
    hWnd: HWND,
    lpRect: *RECT,
) callconv(.winapi) i32;
pub const GW_HWNDPREV: u32 = 3;
pub extern "user32" fn GetWindow(hwnd: HWND, command: u32) callconv(.winapi) ?HWND;
pub const WINDOWPOS = extern struct {
    hwnd: HWND,
    hwndInsertAfter: ?HWND,
    x: i32,
    y: i32,
    cx: i32,
    cy: i32,
    flags: u32,
};

pub extern "user32" fn MonitorFromWindow(
    hwnd: HWND,
    dwFlags: u32,
) callconv(.winapi) HMONITOR;

pub extern "user32" fn GetMonitorInfoW(
    hMonitor: HMONITOR,
    lpmi: *MONITORINFO,
) callconv(.winapi) i32;

pub extern "user32" fn IsZoomed(
    hWnd: HWND,
) callconv(.winapi) i32;

pub extern "user32" fn IsIconic(hwnd: HWND) callconv(.winapi) i32;

pub extern "user32" fn SetCursor(
    // NULL is documented as valid — it hides the cursor. Make the
    // parameter optional so callers can pass null without a cast.
    hCursor: ?HCURSOR,
) callconv(.winapi) ?HCURSOR;

/// ShowCursor increments (true) or decrements (false) an internal
/// display counter. The cursor is shown when the count is >= 0.
/// Returns the new display count.
pub extern "user32" fn ShowCursor(
    bShow: i32,
) callconv(.winapi) i32;

// WM_GETMINMAXINFO — drives the OS-side resize clamp.
pub const WM_GETMINMAXINFO: u32 = 0x0024;

pub const MINMAXINFO = extern struct {
    ptReserved: POINT,
    ptMaxSize: POINT,
    ptMaxPosition: POINT,
    ptMinTrackSize: POINT,
    ptMaxTrackSize: POINT,
};

// Drag and drop (shell32) — used so dropping files onto a terminal
// pastes their paths.
pub const HDROP = *opaque {};
pub const WM_DROPFILES: u32 = 0x0233;

pub extern "shell32" fn DragAcceptFiles(
    hWnd: HWND,
    fAccept: i32,
) callconv(.winapi) void;

pub extern "shell32" fn DragQueryFileW(
    hDrop: HDROP,
    iFile: u32,
    lpszFile: ?[*]u16,
    cch: u32,
) callconv(.winapi) u32;

pub extern "shell32" fn DragFinish(
    hDrop: HDROP,
) callconv(.winapi) void;

// FlashWindowEx — used to draw attention to an unfocused window.
pub const FLASHW_STOP: u32 = 0;
pub const FLASHW_CAPTION: u32 = 0x00000001;
pub const FLASHW_TRAY: u32 = 0x00000002;
pub const FLASHW_ALL: u32 = 0x00000003;
pub const FLASHW_TIMER: u32 = 0x00000004;
pub const FLASHW_TIMERNOFG: u32 = 0x0000000C;

pub const FLASHWINFO = extern struct {
    cbSize: u32,
    hwnd: HWND,
    dwFlags: u32,
    uCount: u32,
    dwTimeout: u32,
};

pub extern "user32" fn FlashWindowEx(
    pfwi: *FLASHWINFO,
) callconv(.winapi) i32;

// GetSystemMetrics — used for cascade-position bounds checks etc.
// 0=SM_CXSCREEN, 1=SM_CYSCREEN.
pub extern "user32" fn GetSystemMetrics(
    nIndex: i32,
) callconv(.winapi) i32;

pub extern "shell32" fn ShellExecuteW(
    hwnd: ?HWND,
    lpOperation: ?[*:0]const u16,
    lpFile: [*:0]const u16,
    lpParameters: ?[*:0]const u16,
    lpDirectory: ?[*:0]const u16,
    nShowCmd: i32,
) callconv(.winapi) isize;

pub extern "user32" fn SetTimer(
    hWnd: ?HWND,
    nIDEvent: usize,
    uElapse: u32,
    lpTimerFunc: ?*const anyopaque,
) callconv(.winapi) usize;

pub extern "user32" fn KillTimer(
    hWnd: ?HWND,
    uIDEvent: usize,
) callconv(.winapi) i32;

/// The shortest interval of SetTimer.
pub const USER_TIMER_MINIMUM: u32 = 10;

pub const QS_TIMER: u32 = 0x0010;
pub const QS_PAINT: u32 = 0x0020;
pub const QS_HOTKEY: u32 = 0x0080;
/// Keyboard, mouse, raw input, touch and pointer messages.
pub const QS_INPUT: u32 = 0x1C07;

/// The high word of the result has the kinds of messages in the queue.
pub extern "user32" fn GetQueueStatus(flags: u32) callconv(.winapi) u32;

// -----------------------------------------------------------------------
// Synchronization API
// -----------------------------------------------------------------------

pub const HANDLE = std.os.windows.HANDLE;
pub const INFINITE: u32 = 0xFFFFFFFF;
pub const WAIT_OBJECT_0: u32 = 0x00000000;
pub const WAIT_TIMEOUT: u32 = 0x00000102;

pub extern "kernel32" fn CreateEventW(
    lpEventAttributes: ?*anyopaque,
    bManualReset: i32,
    bInitialState: i32,
    lpName: ?[*:0]const u16,
) callconv(.winapi) ?HANDLE;

pub extern "kernel32" fn SetEvent(
    hEvent: HANDLE,
) callconv(.winapi) i32;

pub extern "kernel32" fn ResetEvent(
    hEvent: HANDLE,
) callconv(.winapi) i32;

pub extern "kernel32" fn WaitForSingleObject(
    hHandle: HANDLE,
    dwMilliseconds: u32,
) callconv(.winapi) u32;
pub extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;

pub extern "kernel32" fn CloseHandle(
    hObject: HANDLE,
) callconv(.winapi) i32;

// Stock object indices for GetStockObject
pub const BLACK_BRUSH: i32 = 4;
pub const DC_BRUSH: i32 = 18;

pub extern "gdi32" fn GetStockObject(
    i: i32,
) callconv(.winapi) ?*anyopaque;

pub extern "gdi32" fn SetDCBrushColor(
    hdc: HDC,
    color: u32,
) callconv(.winapi) u32;

/// COLORREF is 0x00BBGGRR (blue in high byte, red in low byte).
pub fn RGB(r: u8, g: u8, b: u8) u32 {
    return @as(u32, r) | (@as(u32, g) << 8) | (@as(u32, b) << 16);
}

pub extern "gdi32" fn CreateSolidBrush(
    color: u32,
) callconv(.winapi) ?HBRUSH;

pub extern "gdi32" fn DeleteObject(
    ho: *anyopaque,
) callconv(.winapi) i32;

pub extern "user32" fn FillRect(
    hDC: HDC,
    lprc: *const RECT,
    hbr: HBRUSH,
) callconv(.winapi) i32;

// -----------------------------------------------------------------------
// Clipboard API
// -----------------------------------------------------------------------

// Clipboard format: Unicode text (UTF-16LE, null-terminated)
pub const CF_UNICODETEXT: u32 = 13;

// Clipboard format: a DROPFILES struct + path list, the same payload
// WM_DROPFILES delivers. This is what Explorer puts on the clipboard when
// you copy files, and it can be read with DragQueryFileW.
pub const CF_HDROP: u32 = 15;

// GlobalAlloc flags
pub const GMEM_MOVEABLE: u32 = 0x0002;

pub extern "user32" fn OpenClipboard(
    hWndNewOwner: ?HWND,
) callconv(.winapi) i32;

pub extern "user32" fn CloseClipboard() callconv(.winapi) i32;

pub extern "user32" fn EmptyClipboard() callconv(.winapi) i32;

pub extern "user32" fn GetClipboardData(
    uFormat: u32,
) callconv(.winapi) ?*anyopaque;

pub extern "user32" fn SetClipboardData(
    uFormat: u32,
    hMem: *anyopaque,
) callconv(.winapi) ?*anyopaque;

pub extern "kernel32" fn GlobalAlloc(
    uFlags: u32,
    dwBytes: usize,
) callconv(.winapi) ?*anyopaque;

pub extern "kernel32" fn GlobalLock(
    hMem: *anyopaque,
) callconv(.winapi) ?[*]u8;

pub extern "kernel32" fn GlobalSize(
    hMem: *anyopaque,
) callconv(.winapi) usize;

pub extern "kernel32" fn GlobalUnlock(
    hMem: *anyopaque,
) callconv(.winapi) i32;

pub extern "kernel32" fn GlobalFree(
    hMem: *anyopaque,
) callconv(.winapi) ?*anyopaque;

// -----------------------------------------------------------------------
// Edit control / child window API
// -----------------------------------------------------------------------

pub const WM_COMMAND: u32 = 0x0111;
pub const WM_CTLCOLOREDIT: u32 = 0x0133;
pub const WM_CTLCOLORSTATIC: u32 = 0x0138;
pub const WM_CTLCOLORLISTBOX: u32 = 0x0134;

// Native dialog navigation and Unicode tab-title filtering.
pub extern "user32" fn IsDialogMessageW(hDlg: HWND, lpMsg: *MSG) callconv(.winapi) i32;
pub extern "user32" fn EnableWindow(hWnd: HWND, bEnable: i32) callconv(.winapi) i32;
pub extern "kernel32" fn CompareStringOrdinal(
    lpString1: [*]const u16,
    cchCount1: i32,
    lpString2: [*]const u16,
    cchCount2: i32,
    bIgnoreCase: i32,
) callconv(.winapi) i32;
// STATIC control styles.
pub const SS_CENTER: u32 = 0x0001;
pub const SS_RIGHT: u32 = 0x0002;
pub const SS_CENTERIMAGE: u32 = 0x0200;
pub const SS_NOPREFIX: u32 = 0x0080;

pub const CHOOSECOLORW = extern struct {
    size: u32 = @sizeOf(CHOOSECOLORW),
    owner: ?HWND,
    instance: ?HINSTANCE = null,
    result: u32,
    custom_colors: *[16]u32,
    flags: u32 = 0x1 | 0x2, // CC_RGBINIT | CC_FULLOPEN
    data: isize = 0,
    hook: ?*anyopaque = null,
    template: ?[*:0]const u16 = null,
};
pub extern "comdlg32" fn ChooseColorW(options: *CHOOSECOLORW) callconv(.winapi) i32;

// Edit control notification codes (high word of wParam in WM_COMMAND)
pub const EN_CHANGE: u16 = 0x0300;
pub const EN_KILLFOCUS: u16 = 0x0200;

// Edit control styles
pub const ES_AUTOHSCROLL: u32 = 0x0080;

// Window styles for child windows
pub const WS_CHILD: u32 = 0x40000000;
pub const WS_VISIBLE_STYLE: u32 = 0x10000000;
pub const WS_BORDER: u32 = 0x00800000;

pub extern "user32" fn GetFocus() callconv(.winapi) ?HWND;

pub extern "user32" fn SetFocus(
    hWnd: ?HWND,
) callconv(.winapi) ?HWND;

pub extern "user32" fn GetWindowTextW(
    hWnd: HWND,
    lpString: [*]u16,
    nMaxCount: i32,
) callconv(.winapi) i32;

pub extern "user32" fn GetWindowTextLengthW(
    hWnd: HWND,
) callconv(.winapi) i32;

pub extern "user32" fn MoveWindow(
    hWnd: HWND,
    X: i32,
    Y: i32,
    nWidth: i32,
    nHeight: i32,
    bRepaint: i32,
) callconv(.winapi) i32;

// Imported under an underscore-suffixed Zig name to avoid colliding
// with `std.os.windows.user32.IsWindowVisible`. The `@extern` builtin
// pins the actual import name to "IsWindowVisible".
pub const IsWindowVisible_: *const fn (HWND) callconv(.winapi) i32 = @extern(
    *const fn (HWND) callconv(.winapi) i32,
    .{ .name = "IsWindowVisible", .library_name = "user32" },
);

pub extern "gdi32" fn SetBkColor(
    hdc: HDC,
    color: u32,
) callconv(.winapi) u32;

pub extern "gdi32" fn SetTextColor(
    hdc: HDC,
    color: u32,
) callconv(.winapi) u32;

pub extern "gdi32" fn CreateFontW(
    cHeight: i32,
    cWidth: i32,
    cEscapement: i32,
    cOrientation: i32,
    cWeight: i32,
    bItalic: u32,
    bUnderline: u32,
    bStrikeOut: u32,
    iCharSet: u32,
    iOutPrecision: u32,
    iClipPrecision: u32,
    iQuality: u32,
    iPitchAndFamily: u32,
    pszFaceName: ?[*:0]const u16,
) callconv(.winapi) ?*anyopaque;

pub const WM_SETFONT: u32 = 0x0030;

pub extern "user32" fn SendMessageW(
    hWnd: HWND,
    Msg: u32,
    wParam: usize,
    lParam: isize,
) callconv(.winapi) isize;

// -----------------------------------------------------------------------
// MessageBox API
// -----------------------------------------------------------------------

pub const MB_OKCANCEL: u32 = 0x00000001;
pub const MB_YESNO: u32 = 0x00000004;
pub const MB_ICONWARNING: u32 = 0x00000030;
pub const MB_DEFBUTTON2: u32 = 0x00000100;
pub const MB_TASKMODAL: u32 = 0x00002000;
pub const IDOK: i32 = 1;
pub const IDCANCEL: i32 = 2;
pub const IDYES: i32 = 6;
pub const IDNO: i32 = 7;

pub extern "user32" fn MessageBoxW(
    hWnd: ?HWND,
    lpText: [*:0]const u16,
    lpCaption: [*:0]const u16,
    uType: u32,
) callconv(.winapi) i32;

// -----------------------------------------------------------------------
// Common file dialog API
// -----------------------------------------------------------------------

pub const OFN_OVERWRITEPROMPT: u32 = 0x00000002;
pub const OFN_NOCHANGEDIR: u32 = 0x00000008;
pub const OFN_PATHMUSTEXIST: u32 = 0x00000800;
pub const OFN_EXPLORER: u32 = 0x00080000;

pub const OPENFILENAMEW = extern struct {
    lStructSize: u32,
    hwndOwner: ?HWND,
    hInstance: ?HINSTANCE,
    lpstrFilter: ?[*]const u16,
    lpstrCustomFilter: ?[*]u16,
    nMaxCustFilter: u32,
    nFilterIndex: u32,
    lpstrFile: [*]u16,
    nMaxFile: u32,
    lpstrFileTitle: ?[*]u16,
    nMaxFileTitle: u32,
    lpstrInitialDir: ?[*:0]const u16,
    lpstrTitle: ?[*:0]const u16,
    Flags: u32,
    nFileOffset: u16,
    nFileExtension: u16,
    lpstrDefExt: ?[*:0]const u16,
    lCustData: isize,
    lpfnHook: ?*const anyopaque,
    lpTemplateName: ?[*:0]const u16,
    pvReserved: ?*anyopaque,
    dwReserved: u32,
    FlagsEx: u32,
};

pub extern "comdlg32" fn GetSaveFileNameW(
    lpofn: *OPENFILENAMEW,
) callconv(.winapi) i32;

// -----------------------------------------------------------------------
// Scrollbar API
// -----------------------------------------------------------------------

pub const SB_VERT: i32 = 1;
pub const SIF_ALL: u32 = 0x0017;
pub const SIF_POS: u32 = 0x0004;
pub const SIF_RANGE: u32 = 0x0001;
pub const SIF_PAGE: u32 = 0x0002;
pub const SIF_TRACKPOS: u32 = 0x0010;
pub const SIF_DISABLENOSCROLL: u32 = 0x0008;

pub const WM_VSCROLL: u32 = 0x0115;

// Scrollbar request codes (from wParam low word)
pub const SB_LINEUP: u16 = 0;
pub const SB_LINEDOWN: u16 = 1;
pub const SB_PAGEUP: u16 = 2;
pub const SB_PAGEDOWN: u16 = 3;
pub const SB_THUMBTRACK: u16 = 5;
pub const SB_THUMBPOSITION: u16 = 4;
pub const SB_TOP: u16 = 6;
pub const SB_BOTTOM: u16 = 7;

pub const SCROLLINFO = extern struct {
    cbSize: u32,
    fMask: u32,
    nMin: i32,
    nMax: i32,
    nPage: u32,
    nPos: i32,
    nTrackPos: i32,
};

pub extern "user32" fn SetScrollInfo(
    hwnd: HWND,
    nBar: i32,
    lpsi: *const SCROLLINFO,
    redraw: i32,
) callconv(.winapi) i32;

pub extern "user32" fn GetScrollInfo(
    hwnd: HWND,
    nBar: i32,
    lpsi: *SCROLLINFO,
) callconv(.winapi) i32;

// Window style for vertical scrollbar
pub const WS_VSCROLL: u32 = 0x00200000;

pub extern "user32" fn ShowScrollBar(
    hWnd: HWND,
    wBar: i32,
    bShow: i32,
) callconv(.winapi) i32;

// -----------------------------------------------------------------------
// Shell notification (tray icon + balloon) API
// -----------------------------------------------------------------------

pub const NIM_ADD: u32 = 0x00000000;
pub const NIM_MODIFY: u32 = 0x00000001;
pub const NIM_DELETE: u32 = 0x00000002;

pub const NIF_MESSAGE: u32 = 0x00000001;
pub const NIF_ICON: u32 = 0x00000002;
pub const NIF_TIP: u32 = 0x00000004;
pub const NIF_INFO: u32 = 0x00000010;

// Tray-icon callback message values (delivered as lparam in the
// uCallbackMessage handler).
pub const NIN_BALLOONSHOW: u32 = 0x0402;
pub const NIN_BALLOONHIDE: u32 = 0x0403;
pub const NIN_BALLOONTIMEOUT: u32 = 0x0404;
pub const NIN_BALLOONUSERCLICK: u32 = 0x0405;

pub const NIIF_INFO: u32 = 0x00000001;

pub const NOTIFYICONDATAW = extern struct {
    cbSize: u32,
    hWnd: ?HWND,
    uID: u32,
    uFlags: u32,
    uCallbackMessage: u32,
    hIcon: ?HICON,
    szTip: [128]u16,
    dwState: u32,
    dwStateMask: u32,
    szInfo: [256]u16,
    uVersion_or_uTimeout: u32,
    szInfoTitle: [64]u16,
    dwInfoFlags: u32,
};

pub extern "shell32" fn Shell_NotifyIconW(
    dwMessage: u32,
    lpData: *NOTIFYICONDATAW,
) callconv(.winapi) i32;

// -----------------------------------------------------------------------
// IMM32 (Input Method Manager) API
// -----------------------------------------------------------------------

pub const HIMC = *opaque {};

pub const COMPOSITIONFORM = extern struct {
    dwStyle: u32,
    ptCurrentPos: POINT,
    rcArea: RECT,
};

pub extern "imm32" fn ImmGetContext(
    hWnd: HWND,
) callconv(.winapi) ?HIMC;

pub extern "imm32" fn ImmNotifyIME(
    hIMC: HIMC,
    dwAction: u32,
    dwIndex: u32,
    dwValue: u32,
) callconv(.winapi) i32;
pub const NI_COMPOSITIONSTR: u32 = 0x0015;
pub const CPS_CANCEL: u32 = 0x0004;

pub extern "imm32" fn ImmReleaseContext(
    hWnd: HWND,
    hIMC: HIMC,
) callconv(.winapi) i32;

pub extern "imm32" fn ImmGetCompositionStringW(
    hIMC: HIMC,
    dwIndex: u32,
    lpBuf: ?[*]u16,
    dwBufLen: u32,
) callconv(.winapi) i32;

pub extern "imm32" fn ImmSetCompositionWindow(
    hIMC: HIMC,
    lpCompForm: *const COMPOSITIONFORM,
) callconv(.winapi) i32;

// -----------------------------------------------------------------------
// DWM (Desktop Window Manager) API
// -----------------------------------------------------------------------

/// DWMWA_USE_IMMERSIVE_DARK_MODE — tells DWM to use dark-mode window chrome.
/// Supported on Windows 10 build 18985+ (formally documented from Windows 11).
pub const DWMWA_USE_IMMERSIVE_DARK_MODE: u32 = 20;
/// Title-bar fill color (Windows 11 22H2+). COLORREF 0x00BBGGRR.
pub const DWMWA_CAPTION_COLOR: u32 = 35;
// Sentinel for DWMWA_CAPTION_COLOR/TEXT_COLOR meaning "use the system default".
pub const DWMWA_COLOR_DEFAULT: u32 = 0xFFFFFFFF;
/// Title-bar text color (Windows 11 22H2+). COLORREF 0x00BBGGRR.
pub const DWMWA_TEXT_COLOR: u32 = 36;
/// Border color (Windows 11+). COLORREF 0x00BBGGRR.
pub const DWMWA_BORDER_COLOR: u32 = 34;

pub const MARGINS = extern struct {
    left: i32,
    right: i32,
    top: i32,
    bottom: i32,
};

pub extern "uxtheme" fn SetWindowTheme(
    hwnd: HWND,
    pszSubAppName: ?[*:0]const u16,
    pszSubIdList: ?[*:0]const u16,
) callconv(.winapi) i32;

pub extern "dwmapi" fn DwmExtendFrameIntoClientArea(
    hWnd: HWND,
    pMarInset: *const MARGINS,
) callconv(.winapi) i32;

pub extern "dwmapi" fn DwmSetWindowAttribute(
    hwnd: HWND,
    dwAttribute: u32,
    pvAttribute: *const anyopaque,
    cbAttribute: u32,
) callconv(.winapi) i32;

pub extern "dwmapi" fn DwmGetWindowAttribute(
    hwnd: HWND,
    dwAttribute: u32,
    pvAttribute: *anyopaque,
    cbAttribute: u32,
) callconv(.winapi) i32;

pub const DWMWA_SYSTEMBACKDROP_TYPE: u32 = 38;
pub const DWMSBT_NONE: u32 = 1;
pub const DWMSBT_TRANSIENTWINDOW: u32 = 3;

pub const HRGN = *opaque {};
pub extern "dwmapi" fn DwmIsCompositionEnabled(enabled: *BOOL) callconv(.winapi) HRESULT;
pub extern "gdi32" fn CreateRectRgn(left: i32, top: i32, right: i32, bottom: i32) callconv(.winapi) ?HRGN;
pub const RGN_OR: i32 = 2;
pub const RGN_DIFF: i32 = 4;
pub extern "gdi32" fn CombineRgn(dest: HRGN, src1: HRGN, src2: HRGN, mode: i32) callconv(.winapi) i32;
pub extern "user32" fn SetWindowRgn(hwnd: HWND, region: ?HRGN, redraw: i32) callconv(.winapi) i32;
pub extern "user32" fn MapWindowPoints(from: ?HWND, to: ?HWND, points: *POINT, count: u32) callconv(.winapi) i32;
pub extern "kernel32" fn SetLastError(code: u32) callconv(.winapi) void;
pub extern "gdi32" fn GdiFlush() callconv(.winapi) i32;
pub extern "gdi32" fn StretchDIBits(
    hdc: HDC,
    xDest: i32,
    yDest: i32,
    destWidth: i32,
    destHeight: i32,
    xSrc: i32,
    ySrc: i32,
    srcWidth: i32,
    srcHeight: i32,
    bits: *const anyopaque,
    info: *const BITMAPINFO,
    usage: u32,
    rop: u32,
) callconv(.winapi) i32;

// -----------------------------------------------------------------------
// GDI double-buffered painting API
// -----------------------------------------------------------------------

pub extern "gdi32" fn CreateCompatibleDC(hdc: ?HDC) callconv(.winapi) ?HDC;
pub extern "gdi32" fn CreateCompatibleBitmap(hdc: HDC, width: i32, height: i32) callconv(.winapi) ?*anyopaque;

pub extern "gdi32" fn SelectObject(hdc: HDC, h: ?*anyopaque) callconv(.winapi) ?*anyopaque;
pub extern "gdi32" fn DeleteDC(hdc: HDC) callconv(.winapi) i32;
pub extern "gdi32" fn BitBlt(hdcDest: HDC, x: i32, y: i32, cx: i32, cy: i32, hdcSrc: HDC, x1: i32, y1: i32, rop: u32) callconv(.winapi) i32;
// DrawTextW is exported by user32.dll, not gdi32.dll. The previous
// declaration on gdi32 worked only because user32 was linked anyway.
pub extern "user32" fn DrawTextW(hdc: HDC, lpchText: [*]const u16, cchText: i32, lprc: *RECT, format: u32) callconv(.winapi) i32;
pub extern "gdi32" fn SetBkMode(hdc: HDC, mode: i32) callconv(.winapi) i32;

pub extern "user32" fn BeginPaint(hwnd: HWND, lpPaint: *PAINTSTRUCT) callconv(.winapi) ?HDC;
pub extern "user32" fn EndPaint(hwnd: HWND, lpPaint: *const PAINTSTRUCT) callconv(.winapi) i32;

pub const PAINTSTRUCT = extern struct {
    hdc: HDC,
    fErase: i32,
    rcPaint: RECT,
    fRestore: i32,
    fIncUpdate: i32,
    rgbReserved: [32]u8,
};

pub const SRCCOPY: u32 = 0x00CC0020;
pub const TRANSPARENT: i32 = 1;
pub const DT_LEFT: u32 = 0;
pub const DT_CENTER: u32 = 1;
pub const DT_VCENTER: u32 = 4;
pub const DT_SINGLELINE: u32 = 32;
pub const DT_END_ELLIPSIS: u32 = 0x8000;
pub const DT_NOPREFIX: u32 = 0x800;
pub const DT_CALCRECT: u32 = 0x400;

pub extern "gdi32" fn ChoosePixelFormat(
    hdc: HDC,
    ppfd: *const PIXELFORMATDESCRIPTOR,
) callconv(.winapi) i32;

pub extern "gdi32" fn GetPixelFormat(hdc: HDC) callconv(.winapi) i32;

pub extern "gdi32" fn DescribePixelFormat(
    hdc: HDC,
    format: i32,
    bytes: u32,
    pfd: ?*PIXELFORMATDESCRIPTOR,
) callconv(.winapi) i32;
pub extern "gdi32" fn SetPixelFormat(
    hdc: HDC,
    format: i32,
    ppfd: *const PIXELFORMATDESCRIPTOR,
) callconv(.winapi) i32;

pub extern "gdi32" fn SwapBuffers(
    hdc: HDC,
) callconv(.winapi) i32;

pub extern "opengl32" fn wglCreateContext(
    hdc: HDC,
) callconv(.winapi) ?HGLRC;

pub extern "opengl32" fn wglMakeCurrent(
    hdc: ?HDC,
    hglrc: ?HGLRC,
) callconv(.winapi) i32;

pub extern "opengl32" fn wglGetCurrentDC() callconv(.winapi) ?HDC;
pub extern "user32" fn WindowFromDC(hdc: HDC) callconv(.winapi) ?HWND;

pub extern "opengl32" fn wglDeleteContext(
    hglrc: HGLRC,
) callconv(.winapi) i32;

// -----------------------------------------------------------------------
// TrackMouseEvent API (for WM_MOUSELEAVE tracking)
// -----------------------------------------------------------------------

pub const WM_MOUSELEAVE: u32 = 0x02A3;

pub const TRACKMOUSEEVENT = extern struct {
    cbSize: u32,
    dwFlags: u32,
    hwndTrack: HWND,
    dwHoverTime: u32,
};

pub const TME_LEAVE: u32 = 0x00000002;

pub extern "user32" fn TrackMouseEvent(
    lpEventTrack: *TRACKMOUSEEVENT,
) callconv(.winapi) i32;

// -----------------------------------------------------------------------
// Popup menu API
// -----------------------------------------------------------------------

pub const MF_STRING: u32 = 0x00000000;
pub const MF_SEPARATOR: u32 = 0x00000800;
pub const MF_GRAYED: u32 = 0x00000001;

pub const TPM_LEFTALIGN: u32 = 0x0000;
pub const TPM_TOPALIGN: u32 = 0x0000;
pub const TPM_RETURNCMD: u32 = 0x0100;

pub extern "user32" fn CreatePopupMenu() callconv(.winapi) ?HMENU;

pub extern "user32" fn AppendMenuW(
    hMenu: HMENU,
    uFlags: u32,
    uIDNewItem: usize,
    lpNewItem: ?[*:0]const u16,
) callconv(.winapi) i32;

pub extern "user32" fn TrackPopupMenuEx(
    hMenu: HMENU,
    uFlags: u32,
    x: i32,
    y: i32,
    hwnd: HWND,
    lptpm: ?*const anyopaque,
) callconv(.winapi) i32;

pub extern "user32" fn DestroyMenu(
    hMenu: HMENU,
) callconv(.winapi) i32;

// -----------------------------------------------------------------------
// Global hotkey API
// -----------------------------------------------------------------------

pub const WM_HOTKEY: u32 = 0x0312;

pub const MOD_ALT: u32 = 0x0001;
pub const MOD_CONTROL: u32 = 0x0002;
pub const MOD_SHIFT: u32 = 0x0004;
pub const MOD_WIN: u32 = 0x0008;
pub const MOD_NOREPEAT: u32 = 0x4000;

pub extern "user32" fn RegisterHotKey(
    hWnd: ?HWND,
    id: i32,
    fsModifiers: u32,
    vk: u32,
) callconv(.winapi) i32;

pub extern "user32" fn UnregisterHotKey(
    hWnd: ?HWND,
    id: i32,
) callconv(.winapi) i32;

// -----------------------------------------------------------------------
// Monitor API (additional)
// -----------------------------------------------------------------------

pub const MONITOR_DEFAULTTOPRIMARY: u32 = 0x00000001;

pub extern "user32" fn MonitorFromPoint(
    pt: POINT,
    dwFlags: u32,
) callconv(.winapi) ?HMONITOR;

// -----------------------------------------------------------------------
// Performance counter API
// -----------------------------------------------------------------------

pub extern "kernel32" fn QueryPerformanceCounter(
    lpPerformanceCount: *i64,
) callconv(.winapi) i32;

pub extern "kernel32" fn QueryPerformanceFrequency(
    lpFrequency: *i64,
) callconv(.winapi) i32;

// -----------------------------------------------------------------------
// Thread input and foreground focus API
// -----------------------------------------------------------------------

pub const WM_ACTIVATEAPP: u32 = 0x001C;
pub const WM_ACTIVATE: u32 = 0x0006;
pub const WA_INACTIVE: u16 = 0;

pub extern "kernel32" fn GetCurrentThreadId() callconv(.winapi) u32;

pub extern "user32" fn GetForegroundWindow() callconv(.winapi) ?HWND;

pub extern "user32" fn GetWindowThreadProcessId(
    hWnd: HWND,
    lpdwProcessId: ?*u32,
) callconv(.winapi) u32;

pub extern "user32" fn AttachThreadInput(
    idAttach: u32,
    idAttachTo: u32,
    fAttach: i32,
) callconv(.winapi) i32;

pub extern "user32" fn SetForegroundWindow(
    hWnd: HWND,
) callconv(.winapi) i32;

// -----------------------------------------------------------------------
// Window positioning constants (additional)
// -----------------------------------------------------------------------

pub const HWND_TOPMOST: ?HWND = @ptrFromInt(@as(usize, @bitCast(@as(isize, -1))));
pub const HWND_NOTOPMOST: ?HWND = @ptrFromInt(@as(usize, @bitCast(@as(isize, -2))));
pub const SWP_NOACTIVATE: u32 = 0x0010;
pub const SWP_SHOWWINDOW: u32 = 0x0040;
pub const WS_EX_TOPMOST: u32 = 0x00000008;
pub const SW_SHOWNOACTIVATE: i32 = 4;

// -----------------------------------------------------------------------
// WinINet — HTTP client for updates
// -----------------------------------------------------------------------

pub const HINTERNET = *opaque {};

pub const INTERNET_OPEN_TYPE_PRECONFIG: u32 = 0;
pub const INTERNET_OPEN_TYPE_DIRECT: u32 = 1;
pub const INTERNET_FLAG_SECURE: u32 = 0x00800000;
pub const INTERNET_FLAG_NO_CACHE_WRITE: u32 = 0x04000000;
pub const INTERNET_FLAG_RELOAD: u32 = 0x80000000;
pub const INTERNET_FLAG_NO_COOKIES: u32 = 0x00080000;

pub extern "wininet" fn InternetOpenW(
    lpszAgent: [*:0]const u16,
    dwAccessType: u32,
    lpszProxy: ?[*:0]const u16,
    lpszProxyBypass: ?[*:0]const u16,
    dwFlags: u32,
) callconv(.winapi) ?HINTERNET;

pub extern "wininet" fn InternetOpenUrlW(
    hInternet: HINTERNET,
    lpszUrl: [*:0]const u16,
    lpszHeaders: ?[*:0]const u16,
    dwHeadersLength: u32,
    dwFlags: u32,
    dwContext: usize,
) callconv(.winapi) ?HINTERNET;

pub const HTTP_QUERY_STATUS_CODE: u32 = 19;
pub const HTTP_QUERY_FLAG_NUMBER: u32 = 0x20000000;

pub extern "wininet" fn HttpQueryInfoW(
    hRequest: HINTERNET,
    dwInfoLevel: u32,
    lpBuffer: ?*anyopaque,
    lpdwBufferLength: *u32,
    lpdwIndex: ?*u32,
) callconv(.winapi) i32;

pub extern "wininet" fn InternetReadFile(
    hFile: HINTERNET,
    lpBuffer: [*]u8,
    dwNumberOfBytesToRead: u32,
    lpdwNumberOfBytesRead: *u32,
) callconv(.winapi) i32;

pub extern "wininet" fn InternetCloseHandle(hInternet: HINTERNET) callconv(.winapi) i32;

// -----------------------------------------------------------------------
// Layered window painting
// -----------------------------------------------------------------------

pub const ULW_ALPHA: u32 = 0x00000002;
pub const AC_SRC_OVER: u8 = 0x00;
pub const AC_SRC_ALPHA: u8 = 0x01;
pub const WS_EX_TRANSPARENT: u32 = 0x00000020;
pub const WS_EX_NOACTIVATE: u32 = 0x08000000;

pub const BLENDFUNCTION = extern struct {
    BlendOp: u8 = AC_SRC_OVER,
    BlendFlags: u8 = 0,
    SourceConstantAlpha: u8 = 255,
    AlphaFormat: u8 = AC_SRC_ALPHA,
};

pub const SIZE = extern struct { cx: i32, cy: i32 };

pub extern "user32" fn UpdateLayeredWindow(
    hwnd: HWND,
    hdcDst: ?HDC,
    pptDst: ?*const POINT,
    psize: ?*const SIZE,
    hdcSrc: ?HDC,
    pptSrc: ?*const POINT,
    crKey: u32,
    pblend: ?*const BLENDFUNCTION,
    dwFlags: u32,
) callconv(.winapi) c_int;

// -----------------------------------------------------------------------
// DIB section
// -----------------------------------------------------------------------

pub const BI_RGB: u32 = 0;
pub const DIB_RGB_COLORS: u32 = 0;

pub const BITMAPINFOHEADER = extern struct {
    biSize: u32 = @sizeOf(BITMAPINFOHEADER),
    biWidth: i32,
    biHeight: i32,
    biPlanes: u16 = 1,
    biBitCount: u16 = 32,
    biCompression: u32 = BI_RGB,
    biSizeImage: u32 = 0,
    biXPelsPerMeter: i32 = 0,
    biYPelsPerMeter: i32 = 0,
    biClrUsed: u32 = 0,
    biClrImportant: u32 = 0,
};

pub const BITMAPINFO = extern struct {
    bmiHeader: BITMAPINFOHEADER,
    bmiColors: [1]u32 = .{0},
};

pub extern "gdi32" fn CreateDIBSection(
    hdc: ?HDC,
    pbmi: *const BITMAPINFO,
    usage: u32,
    ppvBits: *?*anyopaque,
    hSection: ?HANDLE,
    offset: u32,
) callconv(.winapi) ?HANDLE;

// -----------------------------------------------------------------------
// Mouse activate
// -----------------------------------------------------------------------

pub const WM_MOUSEACTIVATE: u32 = 0x0021;
pub const MA_NOACTIVATE: isize = 3;

// -----------------------------------------------------------------------
// Registry
// -----------------------------------------------------------------------

pub const HKEY = *opaque {};
pub const HKEY_CURRENT_USER: HKEY = @ptrFromInt(0x80000001);
pub const KEY_READ: u32 = 0x00020019;
pub const REG_DWORD: u32 = 4;
pub const ERROR_SUCCESS: u32 = 0;

pub extern "advapi32" fn RegOpenKeyExW(
    hKey: HKEY,
    lpSubKey: [*:0]const u16,
    ulOptions: u32,
    samDesired: u32,
    phkResult: *HKEY,
) callconv(.winapi) u32;

pub extern "advapi32" fn RegQueryValueExW(
    hKey: HKEY,
    lpValueName: [*:0]const u16,
    lpReserved: ?*u32,
    lpType: ?*u32,
    lpData: ?[*]u8,
    lpcbData: *u32,
) callconv(.winapi) u32;

pub extern "advapi32" fn RegCloseKey(hKey: HKEY) callconv(.winapi) u32;

// -----------------------------------------------------------------------
// Settings change broadcast
// -----------------------------------------------------------------------

pub const WM_SETTINGCHANGE: u32 = 0x001A;
pub const WM_SHOWWINDOW: u32 = 0x0018;

// -----------------------------------------------------------------------
// Power management broadcast
// -----------------------------------------------------------------------

pub const WM_POWERBROADCAST: u32 = 0x0218;
// WM_POWERBROADCAST wParam values.
pub const PBT_APMSUSPEND: usize = 0x0004;
pub const PBT_APMRESUMESUSPEND: usize = 0x0007;
pub const PBT_APMRESUMEAUTOMATIC: usize = 0x0012;

// -----------------------------------------------------------------------
// SetWindowCompositionAttribute — accent blur-behind for background-blur.
// Undocumented but stable since Windows 10 (used by Windows Terminal et al).
// -----------------------------------------------------------------------

pub const ACCENT_DISABLED: i32 = 0;
pub const ACCENT_ENABLE_BLURBEHIND: i32 = 3;
pub const WCA_ACCENT_POLICY: u32 = 19;

pub const ACCENT_POLICY = extern struct {
    AccentState: i32,
    AccentFlags: u32,
    GradientColor: u32,
    AnimationId: u32,
};

pub const WINDOWCOMPOSITIONATTRIBDATA = extern struct {
    Attrib: u32,
    pvData: *anyopaque,
    cbData: usize,
};

pub extern "user32" fn SetWindowCompositionAttribute(
    hwnd: HWND,
    data: *WINDOWCOMPOSITIONATTRIBDATA,
) callconv(.winapi) i32;

// -----------------------------------------------------------------------
// COM: ITaskbarList3 — taskbar button progress (OSC 9;4 progress reports)
// -----------------------------------------------------------------------

pub const GUID = std.os.windows.GUID;
// Zig 0.16 removed HRESULT from std.os.windows.
pub const HRESULT = c_long;
pub const BOOL = std.os.windows.BOOL;

pub const CLSCTX_INPROC_SERVER: u32 = 0x1;
pub const COINIT_APARTMENTTHREADED: u32 = 0x2;

pub extern "ole32" fn CoInitializeEx(pvReserved: ?*anyopaque, dwCoInit: u32) callconv(.winapi) HRESULT;
pub extern "ole32" fn CoCreateInstance(
    rclsid: *const GUID,
    pUnkOuter: ?*anyopaque,
    dwClsContext: u32,
    riid: *const GUID,
    ppv: *?*anyopaque,
) callconv(.winapi) HRESULT;

// {56FDF344-FD6D-11D0-958A-006097C9A090}
pub const CLSID_TaskbarList: GUID = .{
    .Data1 = 0x56FDF344,
    .Data2 = 0xFD6D,
    .Data3 = 0x11D0,
    .Data4 = .{ 0x95, 0x8A, 0x00, 0x60, 0x97, 0xC9, 0xA0, 0x90 },
};
// {EA1AFB91-9E28-4B86-90E9-9E9F8A5EEFAF}
pub const IID_ITaskbarList3: GUID = .{
    .Data1 = 0xEA1AFB91,
    .Data2 = 0x9E28,
    .Data3 = 0x4B86,
    .Data4 = .{ 0x90, 0xE9, 0x9E, 0x9F, 0x8A, 0x5E, 0xEF, 0xAF },
};

// TBPFLAG taskbar progress states.
pub const TBPF_NOPROGRESS: c_int = 0x0;
pub const TBPF_INDETERMINATE: c_int = 0x1;
pub const TBPF_NORMAL: c_int = 0x2;
pub const TBPF_ERROR: c_int = 0x4;
pub const TBPF_PAUSED: c_int = 0x8;

/// Minimal ITaskbarList3, declared through SetProgressState (the only methods
/// we call). The vtable layout mirrors the COM inheritance chain
/// IUnknown -> ITaskbarList -> ITaskbarList2 -> ITaskbarList3; trailing
/// ITaskbarList3 methods are omitted because we never call them.
pub const ITaskbarList3 = extern struct {
    vtable: *const Vtbl,

    pub const Vtbl = extern struct {
        // IUnknown
        QueryInterface: *const fn (*ITaskbarList3, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
        AddRef: *const fn (*ITaskbarList3) callconv(.winapi) u32,
        Release: *const fn (*ITaskbarList3) callconv(.winapi) u32,
        // ITaskbarList
        HrInit: *const fn (*ITaskbarList3) callconv(.winapi) HRESULT,
        AddTab: *const fn (*ITaskbarList3, ?HWND) callconv(.winapi) HRESULT,
        DeleteTab: *const fn (*ITaskbarList3, ?HWND) callconv(.winapi) HRESULT,
        ActivateTab: *const fn (*ITaskbarList3, ?HWND) callconv(.winapi) HRESULT,
        SetActiveAlt: *const fn (*ITaskbarList3, ?HWND) callconv(.winapi) HRESULT,
        // ITaskbarList2
        MarkFullscreenWindow: *const fn (*ITaskbarList3, ?HWND, BOOL) callconv(.winapi) HRESULT,
        // ITaskbarList3
        SetProgressValue: *const fn (*ITaskbarList3, ?HWND, u64, u64) callconv(.winapi) HRESULT,
        SetProgressState: *const fn (*ITaskbarList3, ?HWND, c_int) callconv(.winapi) HRESULT,
    };

    pub fn HrInit(self: *ITaskbarList3) HRESULT {
        return self.vtable.HrInit(self);
    }
    pub fn Release(self: *ITaskbarList3) void {
        _ = self.vtable.Release(self);
    }
    pub fn SetProgressState(self: *ITaskbarList3, hwnd: ?HWND, flags: c_int) void {
        _ = self.vtable.SetProgressState(self, hwnd, flags);
    }
    pub fn SetProgressValue(self: *ITaskbarList3, hwnd: ?HWND, completed: u64, total: u64) void {
        _ = self.vtable.SetProgressValue(self, hwnd, completed, total);
    }
};
