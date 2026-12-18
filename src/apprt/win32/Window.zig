//! Win32 Window. Each Window is a top-level container HWND that owns
//! one or more Surface child HWNDs as tabs. The Window manages the tab
//! bar, tab switching, and window-level state (fullscreen, DPI scale).
const Window = @This();

const std = @import("std");
const product = @import("product.zig");
const Allocator = std.mem.Allocator;
const apprt = @import("../../apprt.zig");

const App = @import("App.zig");
const Surface = @import("Surface.zig");
const TabOverview = @import("TabOverview.zig");
const TabBarCanvas = @import("TabBarCanvas.zig");
const Backdrop = @import("Backdrop.zig");
const SplitTree = @import("../../datastruct/split_tree.zig").SplitTree;
const w32 = @import("win32.zig");

const log = std.log.scoped(.win32);

/// Maximum number of tabs per window.
const MAX_TABS: usize = 64;
const WM_TOGGLE_TAB_OVERVIEW = w32.WM_APP + 5;
const WM_REFRESH_TAB_OVERVIEW = w32.WM_APP + 6;
const WM_PAINT_TAB_BAR = w32.WM_APP + 7;
const WM_FOCUS_TERMINAL = w32.WM_APP + 8;
const WM_REFRESH_PANE_STATUS = w32.WM_APP + 9;
/// Retries a close of the whole window that waited for an input event (see
/// closeOrDefer).
pub const WM_CLOSE_DEFERRED = w32.WM_APP + 10;

/// The parent App.
app: *App,

/// The top-level window handle.
hwnd: ?w32.HWND = null,
chrome_hwnd: ?w32.HWND = null,
tab_bar_hwnd: ?w32.HWND = null,
tab_paint_pending: bool = false,
tab_canvas: TabBarCanvas = .{},

/// Tab split trees owned by this window (fixed-capacity inline array).
tab_count: usize = 0,
tab_overview: TabOverview = .{},
overview_refresh_pending: bool = false,
tab_trees: [64]SplitTree(Surface) = undefined,

/// The currently focused surface within each tab.
tab_active_surface: [64]*Surface = undefined,

/// Index of the currently active (visible) tab.
active_tab: usize = 0,

/// Whether the tab bar is visible (shown when >1 tab).
tab_bar_visible: bool = false,

/// DPI scale factor (DPI / 96.0).
scale: f32 = 1.0,

/// Windows can send mouse motion when a pane moves under a stationary cursor.
last_hover_point: ?w32.POINT = null,

/// Hit-test rectangles for each tab in the tab bar. Zero-initialized
/// so input handlers that read it before the first paint (e.g., a
/// synthetic WM_LBUTTONDOWN during startup) get a no-match instead of
/// stack garbage.
tab_rects: [64]w32.RECT = std.mem.zeroes([64]w32.RECT),

/// Hit-test rectangle for the "+" (new tab) button.
new_tab_rect: w32.RECT = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 },

/// Index of the tab currently being hovered (-1 = none).
hover_tab: isize = -1,

/// Whether the close button on the hovered tab is being hovered.
hover_close: bool = false,

/// Whether the "+" (new tab) button is being hovered.
hover_new_tab: bool = false,

/// Tab drag state: which tab is being dragged (-1 = none).
drag_tab: isize = -1,
/// Starting X position of the drag.
drag_start_x: i16 = 0,
/// Whether the drag has exceeded the threshold and is active.
drag_active: bool = false,

/// Non-owning HWND resolved against the current trees before each retry.
pending_tab_reveal: ?w32.HWND = null,
tab_reveal_deadline_ms: u64 = 0,
/// Presentation can lag logical selection; input follows active_tab.
displayed_tab: ?w32.HWND = null,

/// Inline tab rename: Edit control HWND, font, and target tab index.
rename_edit: ?w32.HWND = null,
rename_font: ?*anyopaque = null,
rename_tab: usize = 0,
rename_target: union(enum) { tab, window, surface: u64 } = .tab,

/// Each tab carries its effective caption and override flag through moves.
tab_labels: [64]TabLabel = @splat(.{}),
/// An empty window override follows the active tab.
window_title_override: Caption = .{},
bell_attention: bool = false,

/// Closed and hidden until its undo step expires (see UndoOp.window_show).
kept: bool = false,
/// Position in App.windows before the window was kept.
kept_index: usize = 0,

/// Whether the window is currently in fullscreen mode.
is_fullscreen: bool = false,
initial_size: ?apprt.action.ResizeWindow = null,

/// Saved window style for restoring from fullscreen.
saved_style: u32 = 0,

/// Saved window rect for restoring from fullscreen.
saved_rect: w32.RECT = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 },

/// Font used for painting the tab bar (Segoe UI).
tab_font: ?*anyopaque = null,
status_hwnd: ?w32.HWND = null,
status_refresh_pending: bool = false,

/// Whether WM_MOUSELEAVE tracking is active for the tab bar.
tracking_mouse: bool = false,

/// Whether this window is a quick terminal (borderless popup, no tabs).
is_quick_terminal: bool = false,

/// Split divider drag state.
dragging_split: bool = false,
drag_split_handle: SplitTree(Surface).Node.Handle = .root,
drag_split_layout: SplitTree(Surface).Split.Layout = .horizontal,
drag_start_rect: w32.RECT = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 },

/// True after the last tab has been closed and WM_CLOSE has been posted.
/// Input handlers must bail when this is set — between PostMessage(WM_CLOSE)
/// and the dispatch, queued mouse/keyboard messages can otherwise reach
/// handlers that allocate into a window about to be freed (e.g. the
/// new-tab "+" button calling addTab()).
closing: bool = false,

/// A confirmed close of the whole window waits for a pane's input event to
/// end (see closeOrDefer).
close_deferred: bool = false,

/// Optional resize limits in window-rect pixels (incl. non-client).
/// 0 means "no limit" — the OS default applies. Set by .size_limit
/// and consulted from WM_GETMINMAXINFO.
min_track_w: i32 = 0,
min_track_h: i32 = 0,
max_track_w: i32 = 0,
max_track_h: i32 = 0,

/// Transient "columns × rows" overlay shown while resizing
/// (resize-overlay config). Owned popup: destroyed with the window.
resize_overlay_hwnd: ?w32.HWND = null,

/// True once the initial WM_SIZE has been seen; resize-overlay =
/// after-first suppresses the overlay for that first layout pass.
resize_seen_first: bool = false,

opacity_mode: OpacityMode = .configured,
transparency_supported: bool = false,
/// Keep native interop failure latched across config and DWM refreshes.
native_composition_failed: bool = false,

pub const OpacityMode = enum { configured, forced_opaque };

pub const InitOptions = struct {
    is_quick_terminal: bool = false,
    opacity_mode: OpacityMode = .configured,
};

/// Read HKCU\...\Themes\Personalize\AppsUseLightTheme. Returns true when the
/// system apps theme is light. A missing/erroring value is treated as light,
/// which is how the Personalize key reads before it is ever written.
pub fn systemUsesLightTheme() bool {
    const subkey = std.unicode.utf8ToUtf16LeStringLiteral(
        "Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
    );
    const valname = std.unicode.utf8ToUtf16LeStringLiteral("AppsUseLightTheme");
    var hkey: w32.HKEY = undefined;
    if (w32.RegOpenKeyExW(w32.HKEY_CURRENT_USER, subkey, 0, w32.KEY_READ, &hkey) !=
        w32.ERROR_SUCCESS) return true;
    defer _ = w32.RegCloseKey(hkey);
    var kind: u32 = 0;
    var val: u32 = 0;
    var cb: u32 = @sizeOf(u32);
    if (w32.RegQueryValueExW(hkey, valname, null, &kind, @ptrCast(&val), &cb) !=
        w32.ERROR_SUCCESS) return true;
    if (kind != w32.REG_DWORD) return true;
    return val != 0; // 0 = dark, nonzero = light
}

/// Explicit window themes use the OS caption color; auto follows terminal luminance.
pub fn updateTheme(self: *Window) void {
    const hwnd = self.hwnd orelse return;
    const theme = self.app.effectiveWindowTheme();
    const dark = self.app.windowThemeIsDark();
    const dark_mode: u32 = @intFromBool(dark);
    _ = w32.SetWindowTheme(hwnd, controlTheme(dark), null);
    _ = w32.DwmSetWindowAttribute(
        hwnd,
        w32.DWMWA_USE_IMMERSIVE_DARK_MODE,
        @ptrCast(&dark_mode),
        @sizeOf(u32),
    );

    const tint_caption = switch (theme) {
        .auto, .ghostty => true,
        else => false,
    };
    const bg = self.app.config.background;
    const caption_color: u32 = if (tint_caption)
        (@as(u32, bg.r)) | (@as(u32, bg.g) << 8) | (@as(u32, bg.b) << 16)
    else
        w32.DWMWA_COLOR_DEFAULT;
    _ = w32.DwmSetWindowAttribute(
        hwnd,
        w32.DWMWA_CAPTION_COLOR,
        @ptrCast(&caption_color),
        @sizeOf(u32),
    );

    if (self.rename_edit) |edit| _ = w32.SetWindowTheme(edit, controlTheme(dark), null);
    for (self.tab_trees[0..self.tab_count]) |tree| {
        var it = tree.iterator();
        while (it.next()) |entry| entry.view.updatePopupTheme(dark);
    }
    self.tab_overview.updateAppearance();
    self.invalidateTabBar();
}

pub fn controlTheme(dark: bool) [*:0]const u16 {
    return if (dark) std.unicode.utf8ToUtf16LeStringLiteral("DarkMode_Explorer") else std.unicode.utf8ToUtf16LeStringLiteral("Explorer");
}

fn applyBackgroundBlur(self: *Window) void {
    const hwnd = self.hwnd orelse return;
    var presentation_ready = false;
    if (self.tab_count > 0) {
        const tree = self.tab_trees[self.active_tab];
        var it = tree.iterator();
        while (it.next()) |entry| {
            if (tree.zoomed) |zoomed| if (entry.handle != zoomed) continue;
            if (entry.view.transparency_supported) {
                presentation_ready = true;
                break;
            }
        }
    }
    const enabled = self.transparency_supported and presentation_ready and
        self.opacity_mode == .configured and
        self.app.config.@"background-opacity" < 1 and
        self.app.config.@"background-blur".enabled();
    Backdrop.apply(hwnd, enabled);
}

fn applyComposition(self: *Window) !void {
    if (self.hwnd == null) return;
    var enabled: w32.BOOL = .FALSE;
    const status = w32.DwmIsCompositionEnabled(&enabled);
    self.transparency_supported = status >= 0 and enabled.toBool() and
        !self.native_composition_failed;
    if (self.native_composition_failed) {
        log.warn("DirectComposition unavailable; using an opaque background", .{});
    } else if (!self.transparency_supported) {
        if (status < 0) log.warn("Windows transparency unavailable; using an opaque background (DwmIsCompositionEnabled HRESULT=0x{x})", .{@as(u32, @bitCast(status))}) else log.warn("Windows transparency unavailable; using an opaque background (DWM composition disabled)", .{});
    }
    self.refreshOpacity();
}

pub fn onConfigChange(self: *Window) void {
    self.updateTheme();
    self.updateTabBarVisibility();
    if (self.hwnd != null) self.updateTabFont();
    self.applyComposition() catch |err| log.warn("composition setup failed: {}", .{err});
    self.layoutSplits();
    self.invalidateTabBar();
}

pub fn refreshOpacity(self: *Window) void {
    self.applyBackgroundBlur();
    var tab: usize = 0;
    while (tab < self.tab_count) : (tab += 1) {
        var it = self.tab_trees[tab].iterator();
        while (it.next()) |entry| {
            const surface = entry.view;
            if (!surface.core_surface_ready) continue;
            surface.core_surface.setBackgroundOpacityOverride(surface.backgroundOpacityOverride()) catch |err| {
                log.warn("opacity override failed surface={*} err={}", .{ surface, err });
            };
        }
    }
    self.invalidateTabBar();
}

pub fn surfaceHwndReplaced(self: *Window, old: w32.HWND, new: w32.HWND) void {
    if (self.displayed_tab == old) self.displayed_tab = new;
    if (self.pending_tab_reveal == old) self.pending_tab_reveal = new;
}

/// Initialize the Window by creating the top-level HWND and tab bar font.
pub fn init(self: *Window, app: *App, options: InitOptions) !void {
    self.* = .{
        .app = app,
        .is_quick_terminal = options.is_quick_terminal,
        .opacity_mode = options.opacity_mode,
    };

    const style: u32 = (if (options.is_quick_terminal)
        w32.WS_POPUP
    else if (app.config.@"window-decoration" == .none)
        w32.WS_POPUP | w32.WS_THICKFRAME
    else
        w32.WS_OVERLAPPEDWINDOW) | w32.WS_CLIPCHILDREN;
    const ex_style: u32 = w32.WS_EX_NOREDIRECTIONBITMAP |
        (if (options.is_quick_terminal) w32.WS_EX_TOOLWINDOW else 0);

    // Cascade non-quick-terminal windows: stack each new window 30px
    // down/right of the most recently created window. Stops once the
    // offset would push the window off the work area, then resets.
    // Quick terminals are positioned by QuickTerminal.calculateRects.
    const cascade_step: i32 = 30;
    var cx: i32 = w32.CW_USEDEFAULT;
    var cy: i32 = w32.CW_USEDEFAULT;
    // Honor an explicit configured window position; it takes precedence over
    // the cascade below. Only when BOTH coordinates are set — passing
    // CW_USEDEFAULT for one axis is not a valid literal coordinate (Win32
    // only special-cases it on x, and would use a huge negative y or treat
    // y as nCmdShow), so a partial config falls back to full default.
    if (!options.is_quick_terminal) {
        if (app.config.@"window-position-x") |px| {
            if (app.config.@"window-position-y") |py| {
                cx = px;
                cy = py;
            }
        }
    }
    if (!options.is_quick_terminal and
        cx == w32.CW_USEDEFAULT and cy == w32.CW_USEDEFAULT and
        app.windows.items.len > 0)
    {
        // Find the previously created window's position and bump.
        const prev = app.windows.items[app.windows.items.len - 1];
        if (prev.hwnd) |ph| {
            var prev_rect: w32.RECT = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
            if (w32.GetWindowRect(ph, &prev_rect) != 0) {
                cx = prev_rect.left + cascade_step;
                cy = prev_rect.top + cascade_step;
                // Reset the cascade if it would push off-screen.
                if (cx + 800 > w32.GetSystemMetrics(0) or
                    cy + 600 > w32.GetSystemMetrics(1))
                {
                    cx = w32.CW_USEDEFAULT;
                    cy = w32.CW_USEDEFAULT;
                }
            }
        }
    }

    // Create the top-level container window using the GhosttyWindow class.
    const hwnd = w32.CreateWindowExW(
        ex_style,
        App.WINDOW_CLASS_NAME,
        product.name_w,
        style,
        cx,
        cy,
        800,
        600,
        null,
        null,
        app.hinstance,
        null,
    ) orelse return error.Win32Error;

    self.hwnd = hwnd;
    errdefer {
        self.tab_canvas.deinit();
        if (self.tab_bar_hwnd) |bar| {
            _ = w32.SetWindowLongPtrW(bar, w32.GWLP_USERDATA, 0);
            _ = w32.DestroyWindow(bar);
            self.tab_bar_hwnd = null;
        }
        if (self.chrome_hwnd) |chrome| {
            _ = w32.SetWindowLongPtrW(chrome, w32.GWLP_USERDATA, 0);
            _ = w32.DestroyWindow(chrome);
            self.chrome_hwnd = null;
        }
        _ = w32.DestroyWindow(hwnd);
        self.hwnd = null;
    }
    const chrome = w32.CreateWindowExW(
        w32.WS_EX_LAYERED,
        App.CHROME_CLASS_NAME,
        std.unicode.utf8ToUtf16LeStringLiteral(""),
        w32.WS_CHILD | w32.WS_VISIBLE_STYLE | w32.WS_CLIPCHILDREN,
        0,
        0,
        0,
        0,
        hwnd,
        null,
        app.hinstance,
        null,
    ) orelse return error.Win32Error;
    self.chrome_hwnd = chrome;
    // Give GDI chrome its own redirection surface under the nonredirected parent.
    if (w32.SetLayeredWindowAttributes(chrome, 0, 255, w32.LWA_ALPHA) == 0)
        return error.Win32Error;
    // Owned layers remain visible where this no-redirection parent drops layered-child pixels.
    const tab_bar = w32.CreateWindowExW(
        w32.WS_EX_LAYERED | w32.WS_EX_TOOLWINDOW | w32.WS_EX_NOACTIVATE,
        App.CHROME_CLASS_NAME,
        std.unicode.utf8ToUtf16LeStringLiteral(""),
        w32.WS_POPUP,
        0,
        0,
        0,
        0,
        hwnd,
        null,
        app.hinstance,
        null,
    ) orelse return error.Win32Error;
    self.tab_bar_hwnd = tab_bar;
    _ = w32.SetWindowLongPtrW(hwnd, w32.GWLP_USERDATA, @bitCast(@intFromPtr(self)));
    _ = w32.SetWindowLongPtrW(chrome, w32.GWLP_USERDATA, @bitCast(@intFromPtr(self)));
    _ = w32.SetWindowLongPtrW(tab_bar, w32.GWLP_USERDATA, @bitCast(@intFromPtr(self)));
    self.updateChromeRegion();

    self.updateTheme();
    self.applyComposition() catch |err| log.warn("composition setup failed: {}", .{err});

    // Query DPI scale.
    const dpi = w32.GetDpiForWindow(hwnd);
    if (dpi != 0) {
        self.scale = @as(f32, @floatFromInt(dpi)) / 96.0;
    }

    self.updateTabFont();

    // Don't show the window yet — addTab() will show the child
    // surface which triggers ShowWindow on the parent as needed.
    // Showing the parent before the terminal is ready can cause
    // timing issues with ConPTY.
}

fn updateTabFont(self: *Window) void {
    // LOGFONT face names allow 31 UTF-16 code units and a terminator.
    var face_buffer: [32]u16 = undefined;
    const face = if (self.app.config.@"window-title-font-family") |name| blk: {
        if (name.len == 0 or (std.unicode.calcUtf16LeLen(name) catch 32) >= face_buffer.len) break :blk null;
        const n = std.unicode.utf8ToUtf16Le(&face_buffer, name) catch break :blk null;
        face_buffer[n] = 0;
        break :blk face_buffer[0..n :0].ptr;
    } else null;
    const font = w32.CreateFontW(
        -@as(i32, @intFromFloat(@round(14.0 * self.scale))),
        0,
        0,
        0,
        w32.FW_NORMAL,
        0,
        0,
        0,
        w32.DEFAULT_CHARSET,
        0,
        0,
        4, // Grayscale antialiasing works over translucent backgrounds.
        0,
        face orelse std.unicode.utf8ToUtf16LeStringLiteral("Segoe UI"),
    ) orelse return;
    if (self.resize_overlay_hwnd) |overlay| _ = w32.SendMessageW(overlay, w32.WM_SETFONT, @intFromPtr(font), 1);
    if (self.status_hwnd) |overlay| _ = w32.SendMessageW(overlay, w32.WM_SETFONT, @intFromPtr(font), 1);
    if (self.tab_font) |previous| _ = w32.DeleteObject(previous);
    self.tab_font = font;
}

fn handleDpiChange(self: *Window, dpi: u16, suggested: *const w32.RECT) void {
    if (dpi == 0) return;
    const hwnd = self.hwnd orelse return;
    self.scale = @as(f32, @floatFromInt(dpi)) / 96.0;
    self.updateTabFont();
    _ = w32.SetWindowPos(
        hwnd,
        null,
        suggested.left,
        suggested.top,
        suggested.right - suggested.left,
        suggested.bottom - suggested.top,
        w32.SWP_NOACTIVATE | w32.SWP_NOZORDER,
    );
    self.handleResize();
}

test "tab caption font falls back for missing families and grows with monitor DPI" {
    const alloc = std.testing.allocator;
    var core: @import("../../App.zig") = undefined;
    try core.init(alloc);
    defer core.deinit();
    var app: App = .{
        .hinstance = w32.GetModuleHandleW(null) orelse return error.Win32Error,
        .core_app = &core,
        .config = try @import("../../config.zig").Config.default(alloc),
    };
    defer app.config.deinit();
    app.config.@"window-title-font-family" = "Ghostty Missing Test Font";
    app.config.@"resize-overlay" = .never;
    const class = std.unicode.utf8ToUtf16LeStringLiteral("STATIC");
    var window: Window = .{ .app = &app, .hwnd = w32.CreateWindowExW(0, class, class, 0, 0, 0, 160, 80, null, null, null, null) orelse return error.Win32Error };
    defer window.deinit();
    const dc = w32.CreateCompatibleDC(null) orelse return error.Win32Error;
    defer _ = w32.DeleteDC(dc);
    const caption = std.unicode.utf8ToUtf16LeStringLiteral("Tab title");
    const rect: w32.RECT = .{ .left = 0, .top = 0, .right = 160, .bottom = 80 };
    var previous_height: i32 = 0;
    for ([_]u16{ 96, 144, 192 }) |dpi| {
        window.handleDpiChange(dpi, &rect);
        const font = window.tab_font orelse return error.Win32Error;
        const old = w32.SelectObject(dc, font) orelse return error.Win32Error;
        defer _ = w32.SelectObject(dc, old);
        var bounds = std.mem.zeroes(w32.RECT);
        const height = w32.DrawTextW(dc, caption, caption.len, &bounds, w32.DT_CALCRECT | w32.DT_SINGLELINE);
        try std.testing.expect(height > previous_height and bounds.right > 0);
        previous_height = height;
    }
}

/// Deinitialize the Window: close all tabs, delete font, destroy HWNDs.
pub fn deinit(self: *Window) void {
    self.tab_overview.deinit();
    self.cleanupAllSurfaces();
    self.tab_canvas.deinit();
    if (self.tab_bar_hwnd) |bar| {
        _ = w32.SetWindowLongPtrW(bar, w32.GWLP_USERDATA, 0);
        _ = w32.DestroyWindow(bar);
        self.tab_bar_hwnd = null;
    }
    if (self.tab_font) |font| {
        _ = w32.DeleteObject(font);
        self.tab_font = null;
    }
    if (self.chrome_hwnd) |chrome| {
        _ = w32.SetWindowLongPtrW(chrome, w32.GWLP_USERDATA, 0);
        _ = w32.DestroyWindow(chrome);
        self.chrome_hwnd = null;
    }
    if (self.hwnd) |hwnd| {
        _ = w32.SetWindowLongPtrW(hwnd, w32.GWLP_USERDATA, 0);
        _ = w32.DestroyWindow(hwnd);
        self.hwnd = null;
    }
}

/// Returns the tab bar height in pixels, accounting for DPI scale.
/// Returns 0 if the tab bar is not visible.
pub fn tabBarHeight(self: *const Window) i32 {
    if (!self.tab_bar_visible) return 0;
    return @intFromFloat(@round(32.0 * self.scale));
}

/// Returns the client rect available for the active surface, which is
/// the full client area minus the tab bar height from the top.
pub fn surfaceRect(self: *const Window) w32.RECT {
    const hwnd = self.hwnd orelse return .{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
    var rect: w32.RECT = undefined;
    if (w32.GetClientRect(hwnd, &rect) == 0) {
        return .{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
    }
    rect.top += self.tabBarHeight();
    return rect;
}

/// Returns the currently active Surface, or null if there are no tabs.
pub fn getActiveSurface(self: *Window) ?*Surface {
    if (self.tab_count == 0) return null;
    return self.tab_active_surface[self.active_tab];
}

fn canNavigateTo(self: *Window, hwnd: w32.HWND) bool {
    if (self.closing or w32.IsWindowVisible_(hwnd) == 0 or w32.IsIconic(hwnd) != 0) return false;
    const surface = self.getActiveSurface() orelse return false;
    return surface.core_surface_ready and surface.hwnd != null;
}

pub fn requestNavigationFocus(self: *Window) bool {
    const hwnd = self.hwnd orelse return false;
    // Activating another window delivers focus callbacks synchronously. The
    // binding that requested this switch can still hold the renderer lock.
    return self.canNavigateTo(hwnd) and w32.PostMessageW(hwnd, WM_FOCUS_TERMINAL, 0, 0) != 0;
}

/// Find the tab index containing a given surface.
/// Checks tab_active_surface first, then scans all trees.
pub fn findTabIndex(self: *Window, surface: *Surface) ?usize {
    for (self.tab_active_surface[0..self.tab_count], 0..) |s, i| {
        if (s == surface) return i;
    }
    for (0..self.tab_count) |i| {
        var it = self.tab_trees[i].iterator();
        while (it.next()) |entry| {
            if (entry.view == surface) return i;
        }
    }
    return null;
}

/// Find the Node.Handle for a surface in a given tab's tree.
fn findHandle(self: *Window, tab_idx: usize, surface: *Surface) ?SplitTree(Surface).Node.Handle {
    var it = self.tab_trees[tab_idx].iterator();
    while (it.next()) |entry| {
        if (entry.view == surface) return entry.handle;
    }
    return null;
}

/// Add a new tab surface to this window. The surface is created,
/// initialized, and inserted at the position dictated by config.
pub fn addTab(self: *Window) !*Surface {
    return self.addTabWithOptions(.{ .context = if (self.tab_count == 0) .window else .tab });
}

pub const AddTabOptions = Surface.InitOptions;

/// Add a tab with per-surface configuration overrides.
pub fn addTabWithOptions(self: *Window, options: AddTabOptions) !*Surface {
    if (self.closing) return error.WindowClosing;
    if (self.tab_count >= MAX_TABS) return error.TooManyTabs;
    self.cancelTabRename();

    const alloc = self.app.core_app.alloc;
    const surface = try alloc.create(Surface);
    try surface.initWithOptions(self.app, self, options);
    // After surface.init succeeds, create the SplitTree which takes ownership
    // via ref(). If this fails, we manually clean up.
    var tree = SplitTree(Surface).init(alloc, surface) catch |err| {
        surface.deinit();
        if (!surface.leaked) alloc.destroy(surface);
        return err;
    };
    errdefer tree.deinit(); // tree.deinit() calls unref() which deinits+frees surface

    // Determine insert position based on config.
    const pos: usize = switch (self.app.config.@"window-new-tab-position") {
        .current => if (self.tab_count > 0) self.active_tab + 1 else 0,
        .end => self.tab_count,
    };

    // Shift elements right to make room at pos.
    var i: usize = self.tab_count;
    while (i > pos) : (i -= 1) {
        self.tab_trees[i] = self.tab_trees[i - 1];
        self.tab_active_surface[i] = self.tab_active_surface[i - 1];
        self.tab_labels[i] = self.tab_labels[i - 1];
    }
    self.tab_trees[pos] = tree;
    self.tab_active_surface[pos] = surface;
    self.tab_count += 1;

    self.tab_labels[pos] = .{ .id = self.app.next_tab_id };
    self.app.next_tab_id += 1;
    self.refreshTabTitle(pos);
    // Prepare the incoming frame at its final geometry before revealing it.
    self.tab_bar_visible = self.shouldShowTabBar();

    if (self.tab_count == 1) {
        self.active_tab = pos;
        self.displayed_tab = surface.hwnd;
        self.layoutSplits();
        if (self.initial_size) |size| {
            _ = self.resizeSurface(surface, size);
            self.initial_size = null;
        }
        // First tab — show the parent window now that the terminal is ready.
        // Quick terminal windows are shown by QuickTerminal.animateIn() instead.
        if (!self.is_quick_terminal) {
            if (self.hwnd) |h| {
                self.showNewWindow(h);
                _ = w32.UpdateWindow(h);
            }
        }
        self.updateWindowTitle();
        // Set keyboard focus to the child surface so it receives input.
        if (!self.is_quick_terminal) {
            if (surface.hwnd) |h| _ = w32.SetFocus(h);
        }
    } else {
        self.selectTabIndex(pos);
    }
    self.updateTabBarVisibility();
    self.invalidateTabBar();
    // The first tab comes with its window, which has its own undo step.
    if (self.tab_count > 1) self.app.recordUndo(.{ .tab_remove = .{ .tab_id = self.tab_labels[pos].id } });
    return surface;
}

/// The core may hold the renderer lock during an action. Opening an owned
/// window changes focus and re-enters core handlers, so defer to the loop.
pub fn requestToggleTabOverview(self: *Window) bool {
    if (self.closing or self.is_quick_terminal or self.tab_count == 0) return false;
    return w32.PostMessageW(self.hwnd orelse return false, WM_TOGGLE_TAB_OVERVIEW, 0, 0) != 0;
}

/// Close every split in the selected tab, confirming once if any needs it.
pub fn requestCloseTab(self: *Window, id: u64) void {
    if (self.closing) return;
    const index = TabOverview.findTab(self, id) orelse return;
    var it = self.tab_trees[index].iterator();
    var needs_confirmation = false;
    while (it.next()) |entry| {
        if (entry.view.core_surface_ready and entry.view.core_surface.needsConfirmQuit()) {
            needs_confirmation = true;
            break;
        }
    }
    if (!needs_confirmation) {
        _ = self.closeTabByIndex(index);
        return;
    }

    const core_app = self.app.core_app;
    const owner_hwnd = self.hwnd;
    // The representative pane can exit while the dialog is open. Any
    // surviving pane from this tab can identify it after indices shift.
    var pane_ids: std.ArrayList(u64) = .empty;
    defer pane_ids.deinit(core_app.alloc);
    it = self.tab_trees[index].iterator();
    while (it.next()) |entry| {
        if (entry.view.core_surface_ready) {
            pane_ids.append(core_app.alloc, entry.view.core_surface.id) catch |err| {
                log.err("could not remember tab for close confirmation: {}", .{err});
                return;
            };
        }
    }
    const result = w32.MessageBoxW(
        owner_hwnd,
        std.unicode.utf8ToUtf16LeStringLiteral("Processes are still running in this tab.\nClose the tab and all its splits?"),
        product.name_w,
        w32.MB_OKCANCEL | w32.MB_ICONWARNING | w32.MB_DEFBUTTON2,
    );
    if (result != w32.IDOK) return;
    // The modal loop may have processed child exits or destroyed this
    // window. Resolve identity again; never dereference the old self.
    for (pane_ids.items) |pane_id| {
        const surface = core_app.findSurfaceByID(pane_id) orelse continue;
        const owner = surface.rt_surface.parent_window;
        if (owner.closing or owner.hwnd != owner_hwnd) continue;
        const tab = TabOverview.findTab(owner, pane_id) orelse continue;
        _ = owner.closeTabByIndex(tab);
        return;
    }
}

/// Close a tab by surface pointer. Removes from the tab list,
/// deinits the tree, and adjusts the active tab index.
pub fn closeTab(self: *Window, surface: *Surface) void {
    // A pane of a window that is kept for undo stays until the window is
    // shown again or destroyed.
    if (self.kept) return;
    log.debug("closeTab called for surface={x} tab_count={}", .{ @intFromPtr(surface), self.tab_count });
    const idx = self.findTabIndex(surface) orelse return;
    _ = self.closeTabByIndex(idx);
}

/// Close the tab at `idx`, and return whether it closed. A tab with a pane
/// that is delivering an input event closes once the event ends instead
/// (see Surface.deferClose).
fn closeTabByIndex(self: *Window, idx: usize) bool {
    return self.closeTabByIndexSelecting(idx, true);
}

/// `select` says whether undoing this close selects the restored tab.
fn closeTabByIndexSelecting(self: *Window, idx: usize, select: bool) bool {
    if (idx >= self.tab_count) return false;
    var deferred = false;
    var panes = self.tab_trees[idx].iterator();
    while (panes.next()) |entry| {
        if (entry.view.deferClose(.tab)) deferred = true;
    }
    if (deferred) return false;
    // Closing the last tab closes the window, which undo restores as a whole.
    if (self.tab_count == 1 and self.keepForUndo()) return true;
    if (self.tab_count == 1) {
        // Cancel any in-progress rename (the edit control may belong to this tab).
        self.cancelTabRename();
        // Releasing a pane hides its HWND and destroys its popups,
        // synchronously sending focus and paint messages. Publish the empty
        // window first. The message loop destroys the pane's HWND later.
        var tree = self.tab_trees[idx];
        defer tree.deinit();
        self.tab_count = 0;
        self.updateChromeRegion();
        self.closing = true;
        self.tab_overview.hide(false);
        if (self.hwnd) |hwnd| _ = w32.PostMessageW(hwnd, w32.WM_CLOSE, 0, 0);
        return true;
    }
    // The undo step keeps the tab and its processes until it expires. It
    // releases them at once when it cannot be kept, after takeTab has
    // published the surviving tabs.
    const removed = self.takeTab(idx);
    self.app.recordUndo(.{ .tab_insert = .{
        .window = self,
        .index = idx,
        .tree = removed.tree,
        .active = removed.active,
        .label = removed.label,
        .select = select,
    } });
    return true;
}

const RemovedTab = struct { tree: SplitTree(Surface), active: *Surface, label: TabLabel };

/// Take the tab at `idx` out of the window and select a neighbor. The caller
/// owns the result. The window must have another tab.
fn takeTab(self: *Window, idx: usize) RemovedTab {
    std.debug.assert(self.tab_count > 1 and idx < self.tab_count);
    // Cancel any in-progress rename (the edit control may belong to this tab).
    self.cancelTabRename();
    const removed: RemovedTab = .{
        .tree = self.tab_trees[idx],
        .active = self.tab_active_surface[idx],
        .label = self.tab_labels[idx],
    };
    var i: usize = idx;
    while (i + 1 < self.tab_count) : (i += 1) {
        self.tab_trees[i] = self.tab_trees[i + 1];
        self.tab_active_surface[i] = self.tab_active_surface[i + 1];
        self.tab_labels[i] = self.tab_labels[i + 1];
    }
    self.tab_count -= 1;
    if (self.active_tab > idx) {
        self.active_tab -= 1;
    } else if (self.active_tab == idx) {
        // The right neighbor now has the closed tab's index.
        const left = self.app.config.@"window-close-tab-focus" == .left;
        if (idx == self.tab_count or (left and idx > 0)) self.active_tab = idx - 1;
    }
    self.selectTabIndex(self.active_tab);
    self.updateTabBarVisibility();
    return removed;
}

/// Close tabs based on mode: this (current), other (all but current), right (all after current).
pub fn closeTabMode(self: *Window, mode: apprt.action.CloseTabMode, surface: *Surface) void {
    switch (mode) {
        .this => self.closeSplitSurface(surface),
        .other, .right => self.closeTabsAround(self.findTabIndex(surface) orelse return, mode),
    }
}

/// Close every other tab, or the tabs to the right of `tab`. The tab bar's
/// menu and the close_tab action both end here.
fn closeTabsAround(self: *Window, tab: usize, mode: apprt.action.CloseTabMode) void {
    // The tabs closed by one request are restored by one undo, which leaves
    // the tab that stayed open selected.
    self.app.beginUndoStep();
    defer self.app.endUndoStep();
    var current = tab;
    var i: usize = self.tab_count;
    while (i > 0) {
        i -= 1;
        const wanted = switch (mode) {
            .this => false,
            .other => i != current,
            .right => i > current,
        };
        if (wanted and self.closeTabByIndexSelecting(i, false) and i < current) current -= 1;
    }
}

/// Close a single surface within a split tree. If it's the last surface
/// in the tab, close the entire tab instead. A pane that is delivering an
/// input event closes once the event ends instead (see Surface.deferClose).
pub fn closeSplitSurface(self: *Window, surface: *Surface) void {
    // A pane of a window that is kept for undo stays until the window is
    // shown again or destroyed. So does a kept pane, which is in no tab.
    if (self.kept) return;
    if (surface.deferClose(.pane)) return;
    const alloc = self.app.core_app.alloc;
    const tab = self.findTabIndex(surface) orelse {
        log.debug("closeSplitSurface: surface not found in any tab", .{});
        return;
    };
    const tree = &self.tab_trees[tab];

    if (!tree.isSplit()) {
        log.debug("closeSplitSurface: not split, closing whole tab", .{});
        self.closeTab(surface);
        return;
    }

    const handle = self.findHandle(tab, surface) orelse {
        log.debug("closeSplitSurface: handle not found", .{});
        return;
    };
    log.debug("closeSplitSurface: removing handle={} from tab={}", .{ handle.idx(), tab });

    // Find next focus target BEFORE removing.
    const next_handle = (tree.goto(alloc, handle, .next) catch null) orelse
        (tree.goto(alloc, handle, .previous) catch null);

    // Extract the surface pointer from the next handle before we modify the tree.
    const next_surface: ?*Surface = if (next_handle) |nh| blk: {
        break :blk switch (tree.nodes[nh.idx()]) {
            .leaf => |v| v,
            .split => null,
        };
    } else null;
    log.debug("closeSplitSurface: has_next={}", .{next_surface != null});

    const new_tree = tree.remove(alloc, handle) catch {
        log.err("failed to remove surface from split tree", .{});
        return;
    };
    log.debug("closeSplitSurface: remove returned, new_tree nodes={}", .{new_tree.nodes.len});

    const was_pending = self.pending_tab_reveal != null and self.pending_tab_reveal == surface.hwnd;
    // The tree before the close goes to the undo step, which keeps the
    // closed pane and its process alive until the step expires.
    var old_tree = self.tab_trees[tab];
    const tab_id = self.tab_labels[tab].id;
    self.tab_trees[tab] = new_tree;

    if (next_surface) |ns| {
        log.debug("closeSplitSurface: focusing next surface", .{});
        self.tab_active_surface[tab] = ns;
        self.refreshTabTitle(tab);
        if (was_pending) self.pending_tab_reveal = ns.hwnd;
        self.layoutSplits();
        if (tab == self.active_tab and !self.tab_overview.active) {
            if (ns.hwnd) |h| _ = w32.SetFocus(h);
        }
        self.invalidateTabBar();
        // Releases the pane when the step cannot be kept.
        self.app.recordUndo(.{ .tree = .{ .tab_id = tab_id, .tree = old_tree, .focus = surface } });
    } else {
        log.debug("closeSplitSurface: no next surface, closing tab", .{});
        old_tree.deinit();
        _ = self.closeTabByIndex(tab);
    }
}

/// Whether the top-level window can display its active tab. A layout pass can
/// run while hidden (quick terminal, toggle_visibility) or minimized.
fn isVisible(self: *const Window) bool {
    const hwnd = self.hwnd orelse return false;
    return w32.IsWindowVisible_(hwnd) != 0 and w32.IsIconic(hwnd) == 0;
}

pub fn onSurfaceFocus(self: *Window, surface: *Surface) void {
    const idx = self.findTabIndex(surface) orelse return;
    self.tab_active_surface[idx] = surface;
    self.refreshTabTitle(idx);
    if (idx != self.active_tab) self.selectTabIndex(idx);
    self.updateSplitAppearance();
}

fn updateSplitAppearance(self: *Window) void {
    self.requestStatusRefresh();
    const active = self.getActiveSurface() orelse return;
    var it = self.tab_trees[self.active_tab].iterator();
    while (it.next()) |entry| entry.view.setSplitInactive(entry.view != active);
}

pub fn requestStatusRefresh(self: *Window) void {
    const owner = self.hwnd orelse return;
    if (self.status_refresh_pending or self.closing) return;
    if (self.status_hwnd == null) {
        const active = self.getActiveSurface() orelse return;
        if (!active.pane_status.active()) return;
    }
    self.status_refresh_pending = w32.PostMessageW(owner, WM_REFRESH_PANE_STATUS, 0, 0) != 0;
}

pub fn focusHoveredSurface(self: *Window, surface: *Surface, lparam: isize) void {
    if (!self.app.config.@"focus-follows-mouse") return;
    self.focusHoveredSurfaceIn(surface, lparam, w32.GetForegroundWindow());
}

fn focusHoveredSurfaceIn(self: *Window, surface: *Surface, lparam: isize, foreground: ?w32.HWND) void {
    const active = self.getActiveSurface() orelse return;
    const hwnd = surface.hwnd orelse return;
    var point: w32.POINT = .{ .x = @as(i16, @truncate(lparam)), .y = @as(i16, @truncate(lparam >> 16)) };
    if (w32.ClientToScreen(hwnd, &point) == 0) return;
    if (self.last_hover_point) |previous| if (std.meta.eql(previous, point)) return;
    self.last_hover_point = point;
    if (self.closing or active == surface or
        self.hwnd != foreground or active.hwnd != w32.GetFocus() or
        w32.GetCapture() != null or w32.IsWindowVisible_(hwnd) == 0 or
        self.findHandle(self.active_tab, surface) == null) return;
    _ = w32.SetFocus(hwnd);
}

test "native settings hover focuses visible panes only in the foreground window" {
    const testing = std.testing;
    const class = std.unicode.utf8ToUtf16LeStringLiteral("STATIC");
    const parent = w32.CreateWindowExW(0, class, class, w32.WS_POPUP, -30000, -30000, 120, 80, null, null, null, null) orelse return error.Win32Error;
    defer _ = w32.DestroyWindow(parent);
    _ = w32.ShowWindow(parent, w32.SW_SHOWNOACTIVATE);
    var app: App = undefined;
    app.config.@"focus-follows-mouse" = false;
    var window: Window = .{ .app = &app, .hwnd = parent, .tab_count = 1 };
    var surfaces: [2]Surface = undefined;
    var nodes: [3]SplitTree(Surface).Node = undefined;
    nodes[0] = .{ .split = .{ .layout = .horizontal, .ratio = 0.5, .left = @fromBackingInt(1), .right = @fromBackingInt(2) } };
    for (&surfaces, 0..) |*surface, i| {
        const child = w32.CreateWindowExW(0, class, class, w32.WS_CHILD | w32.WS_VISIBLE_STYLE, @as(i32, @intCast(i)) * 60, 0, 60, 80, parent, null, null, null) orelse return error.Win32Error;
        surface.* = .{ .app = &app, .hwnd = child };
        nodes[i + 1] = .{ .leaf = surface };
    }
    window.tab_trees[0] = .{ .arena = undefined, .nodes = &nodes, .zoomed = null };
    window.tab_active_surface[0] = &surfaces[1];
    const right = surfaces[1].hwnd.?;
    // USER32 can refuse keyboard focus to the whole session, for example at
    // the lock screen. The assertions below would then measure only that.
    _ = w32.SetFocus(right);
    if (w32.GetFocus() != right) return error.SkipZigTest;
    window.focusHoveredSurface(&surfaces[0], 0x00010001);
    try testing.expectEqual(right, w32.GetFocus());
    try testing.expect(window.last_hover_point == null);
    app.config.@"focus-follows-mouse" = true;

    // Only foreground ownership is supplied. Coordinates, visibility,
    // pointer capture and actual keyboard focus all come from USER32.
    window.focusHoveredSurfaceIn(&surfaces[0], 0x00020002, null);
    try testing.expectEqual(right, w32.GetFocus());
    window.focusHoveredSurfaceIn(&surfaces[0], 0x00020002, parent);
    try testing.expectEqual(right, w32.GetFocus());
    _ = w32.SetCapture(right);
    window.focusHoveredSurfaceIn(&surfaces[0], 0x00030003, parent);
    const during_capture = w32.GetFocus();
    _ = w32.ReleaseCapture();
    try testing.expectEqual(right, during_capture);
    const left = surfaces[0].hwnd.?;
    _ = w32.ShowWindow(left, w32.SW_HIDE);
    window.focusHoveredSurfaceIn(&surfaces[0], 0x00040004, parent);
    try testing.expectEqual(right, w32.GetFocus());
    _ = w32.ShowWindow(left, w32.SW_SHOWNOACTIVATE);
    window.focusHoveredSurfaceIn(&surfaces[0], 0x00050005, parent);
    try testing.expectEqual(left, w32.GetFocus());
}

/// Select a specific pane even when a different split was zoomed or
/// the destination tab is still waiting for its first frame.
pub fn focusPane(self: *Window, idx: usize, surface: *Surface) void {
    const tree = &self.tab_trees[idx];
    if (tree.zoomed) |zoomed| {
        const handle = self.findHandle(idx, surface) orelse return;
        if (zoomed != handle) tree.zoom(null);
    }
    self.tab_active_surface[idx] = surface;
    self.refreshTabTitle(idx);
    self.selectTabIndex(idx);
}

/// Publish parent visibility without exposing panes hidden by split zoom.
fn setActiveTabVisible(self: *Window, visible: bool) void {
    if (self.active_tab >= self.tab_count) return;
    const tree = self.tab_trees[self.active_tab];
    var it = tree.iterator();
    while (it.next()) |entry| {
        entry.view.setVisible(visible and (tree.zoomed == null or entry.handle == tree.zoomed.?));
    }
    if (self.displayedTabIndex()) |displayed| {
        if (displayed != self.active_tab) {
            const displayed_tree = self.tab_trees[displayed];
            it = displayed_tree.iterator();
            while (it.next()) |entry| {
                entry.view.setVisible(visible and (displayed_tree.zoomed == null or entry.handle == displayed_tree.zoomed.?));
            }
        }
    }
}

/// Switch to the tab at the given index.
pub fn selectTabIndex(self: *Window, idx: usize) void {
    if (idx >= self.tab_count) return;
    self.cancelPendingTabReveal(idx);
    self.cancelTabRename();
    // Clear any in-progress tab drag
    if (self.drag_tab >= 0) {
        self.drag_tab = -1;
        self.drag_active = false;
        _ = w32.ReleaseCapture();
    }
    // Only wait for the incoming frame while a different tab is on screen.
    // Closing the displayed tab leaves nothing visible during that wait.
    const previous = self.displayedTabIndex() orelse idx;
    self.active_tab = idx;
    if (previous != idx and self.tab_active_surface[idx].hwnd != null and !self.prepareTabReveal(idx)) {
        if (self.hwnd) |hwnd| {
            if (w32.SetTimer(hwnd, TAB_REVEAL_TIMER_ID, 10, null) != 0) {
                self.pending_tab_reveal = self.tab_active_surface[idx].hwnd;
                self.tab_reveal_deadline_ms = w32.GetTickCount64() + 250;
                if (self.pending_tab_reveal) |target| _ = w32.SetFocus(target);
                self.updateWindowTitle();
                return;
            }
        }
        // The first frame can still arrive after the child window is shown.
    }
    self.showSelectedTab(previous, idx);
}

fn showSelectedTab(self: *Window, previous: usize, idx: usize) void {
    self.cancelPendingTabReveal(idx);
    if (previous < self.tab_count and previous != idx) {
        var it = self.tab_trees[previous].iterator();
        while (it.next()) |entry| entry.view.setVisible(false);
    }
    self.swapTabVisibility(previous, idx) catch |err| {
        log.warn("tab visibility transaction failed err={}", .{err});
        if (previous < self.tab_count and previous != idx) {
            var it = self.tab_trees[previous].iterator();
            while (it.next()) |entry| {
                if (entry.view.hwnd) |h| _ = w32.ShowWindow(h, w32.SW_HIDE);
            }
        }
    };
    const surface = self.tab_active_surface[idx];
    self.displayed_tab = surface.hwnd;
    self.layoutSplits();
    // An inactive child can exit while the user is searching. Keep focus
    // in the overview; explicit activation hides it before selecting.
    if (self.chrome_hwnd) |chrome| _ = w32.UpdateWindow(chrome);
    if (!self.tab_overview.active) {
        if (surface.hwnd) |h| _ = w32.SetFocus(h);
    }
    self.updateWindowTitle();
    self.invalidateTabBar();
}

const TAB_REVEAL_TIMER_ID: usize = 0x5452;

test "tab reveal completes on input or timeout when no frame arrives" {
    const testing = std.testing;
    const class = std.unicode.utf8ToUtf16LeStringLiteral("STATIC");
    const title = std.unicode.utf8ToUtf16LeStringLiteral("");
    // Real child windows under a hidden parent. No renderer will ever signal a frame.
    const parent = w32.CreateWindowExW(0, class, title, 0, 0, 0, 120, 80, null, null, null, null) orelse return error.Win32Error;
    defer _ = w32.DestroyWindow(parent);
    var window: Window = .{ .app = undefined, .hwnd = parent, .tab_count = 2 };
    _ = w32.SetWindowLongPtrW(parent, w32.GWLP_USERDATA, @bitCast(@intFromPtr(&window)));
    const surfaces = try testing.allocator.alloc(Surface, 2);
    defer testing.allocator.free(surfaces);
    var leaves: [2]SplitTree(Surface).Node = undefined;
    for (surfaces, 0..) |*surface, i| {
        const child = w32.CreateWindowExW(0, class, title, w32.WS_CHILD, 0, 0, 120, 80, parent, null, null, null) orelse return error.Win32Error;
        surface.* = .{ .app = undefined, .hwnd = child };
        leaves[i] = .{ .leaf = surface };
        window.tab_trees[i] = .{ .arena = undefined, .nodes = leaves[i .. i + 1], .zoomed = null };
        window.tab_active_surface[i] = surface;
    }
    const first = surfaces[0].hwnd.?;
    const second = surfaces[1].hwnd.?;
    _ = w32.ShowWindow(first, w32.SW_SHOW);
    window.displayed_tab = first;
    window.selectTabIndex(1);
    try testing.expectEqual(second, window.pending_tab_reveal.?);
    window.revealBeforeInput(second);
    try testing.expect(window.pending_tab_reveal == null);
    try testing.expect(w32.GetWindowLongW(second, w32.GWL_STYLE) & w32.WS_VISIBLE_STYLE != 0);
    try testing.expect(w32.GetWindowLongW(first, w32.GWL_STYLE) & w32.WS_VISIBLE_STYLE == 0);

    window.selectTabIndex(0);
    try testing.expectEqual(first, window.pending_tab_reveal.?);
    window.tab_reveal_deadline_ms = 0;
    _ = windowWndProc(parent, w32.WM_TIMER, TAB_REVEAL_TIMER_ID, 0);
    try testing.expect(window.pending_tab_reveal == null);
    try testing.expect(w32.GetWindowLongW(first, w32.GWL_STYLE) & w32.WS_VISIBLE_STYLE != 0);
    try testing.expect(w32.GetWindowLongW(second, w32.GWL_STYLE) & w32.WS_VISIBLE_STYLE == 0);
}

test "tab reveal shows the surviving tab immediately after the displayed tab closes" {
    const testing = std.testing;
    const class = std.unicode.utf8ToUtf16LeStringLiteral("STATIC");
    const title = std.unicode.utf8ToUtf16LeStringLiteral("");
    const parent = w32.CreateWindowExW(0, class, title, 0, 0, 0, 120, 80, null, null, null, null) orelse return error.Win32Error;
    defer _ = w32.DestroyWindow(parent);

    var core: @import("../../App.zig") = undefined;
    try core.init(testing.allocator);
    defer core.deinit();
    var app: App = .{
        .core_app = &core,
        .hinstance = w32.GetModuleHandleW(null) orelse return error.Win32Error,
        .config = try @import("../../config.zig").Config.default(testing.allocator),
    };
    defer app.config.deinit();
    app.config.@"window-show-tab-bar" = .never;
    // With undo on, the closed tab's pane lives until its undo step expires.
    app.config.@"undo-timeout" = .{ .duration = 0 };
    var window: Window = .{ .app = &app, .hwnd = parent };
    defer for (window.tab_trees[0..window.tab_count]) |*tree| tree.deinit();
    for (0..2) |i| {
        const child = w32.CreateWindowExW(0, class, title, w32.WS_CHILD, 0, 0, 120, 80, parent, null, null, null) orelse return error.Win32Error;
        const surface = try testing.allocator.create(Surface);
        errdefer testing.allocator.destroy(surface);
        surface.* = .{ .app = &app, .hwnd = child, .parent_window = &window };
        window.tab_trees[i] = try .init(testing.allocator, surface);
        window.tab_active_surface[i] = surface;
        window.tab_count += 1;
    }
    const outgoing = window.tab_active_surface[0].hwnd.?;
    const survivor = window.tab_active_surface[1].hwnd.?;
    _ = w32.ShowWindow(outgoing, w32.SW_SHOW);
    window.displayed_tab = outgoing;

    // Destroying a pane's native popup re-enters the UI synchronously.
    // Its handler must already observe the surviving tab and active pane.
    const Observer = struct {
        owner: *Window,
        count: ?usize = null,
        active: ?w32.HWND = null,
        const Proc = *const fn (w32.HWND, u32, usize, isize, usize, usize) callconv(.winapi) isize;
        extern "comctl32" fn SetWindowSubclass(w32.HWND, Proc, usize, usize) callconv(.winapi) i32;
        extern "comctl32" fn DefSubclassProc(w32.HWND, u32, usize, isize) callconv(.winapi) isize;
        fn observe(hwnd: w32.HWND, msg: u32, wp: usize, lp: isize, _: usize, data: usize) callconv(.winapi) isize {
            if (msg == w32.WM_DESTROY) {
                const self: *@This() = @ptrFromInt(data);
                self.count = self.owner.tab_count;
                if (self.owner.getActiveSurface()) |pane| self.active = pane.hwnd;
            }
            return DefSubclassProc(hwnd, msg, wp, lp);
        }
    };
    var observer: Observer = .{ .owner = &window };
    const popup = w32.CreateWindowExW(0, class, title, w32.WS_CHILD, 0, 0, 10, 10, outgoing, null, null, null) orelse return error.Win32Error;
    window.tab_active_surface[0].search_hwnd = popup;
    try testing.expect(Observer.SetWindowSubclass(popup, Observer.observe, 1, @intFromPtr(&observer)) != 0);
    try testing.expect(window.closeTabByIndex(0));
    try testing.expectEqual(@as(?usize, 1), observer.count);
    try testing.expectEqual(@as(?w32.HWND, survivor), observer.active);
    try testing.expectEqual(@as(usize, 1), window.tab_count);
    try testing.expect(window.pending_tab_reveal == null);
    try testing.expectEqual(survivor, window.displayed_tab.?);
    try testing.expect(w32.GetWindowLongW(survivor, w32.GWL_STYLE) & w32.WS_VISIBLE_STYLE != 0);
}

test "closing the active tab follows window-close-tab-focus" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const class = std.unicode.utf8ToUtf16LeStringLiteral("STATIC");
    const title = std.unicode.utf8ToUtf16LeStringLiteral("");
    const parent = w32.CreateWindowExW(0, class, title, 0, 0, 0, 120, 80, null, null, null, null) orelse return error.Win32Error;
    defer _ = w32.DestroyWindow(parent);

    var core: @import("../../App.zig") = undefined;
    try core.init(alloc);
    defer core.deinit();
    var app: App = .{
        .core_app = &core,
        .hinstance = w32.GetModuleHandleW(null) orelse return error.Win32Error,
        .config = try @import("../../config.zig").Config.default(alloc),
    };
    defer app.config.deinit();
    app.config.@"window-show-tab-bar" = .never;
    // The closed tabs are released at once instead of kept for undo.
    app.config.@"undo-timeout" = .{ .duration = 0 };

    // Four tabs, 0 to 3. Each case closes one and names the tab that is
    // active afterwards by its original number.
    const Case = struct {
        focus: @import("../../config.zig").Config.WindowCloseTabFocus,
        active: usize,
        close: usize,
        expected: u64,
    };
    for ([_]Case{
        .{ .focus = .right, .active = 1, .close = 1, .expected = 2 },
        .{ .focus = .left, .active = 1, .close = 1, .expected = 0 },
        .{ .focus = .left, .active = 3, .close = 3, .expected = 2 },
        // The far edge falls back to the only neighbor.
        .{ .focus = .right, .active = 3, .close = 3, .expected = 2 },
        .{ .focus = .left, .active = 0, .close = 0, .expected = 1 },
        // Closing another tab keeps the active one.
        .{ .focus = .left, .active = 2, .close = 0, .expected = 2 },
        .{ .focus = .left, .active = 2, .close = 3, .expected = 2 },
        .{ .focus = .right, .active = 2, .close = 1, .expected = 2 },
    }) |case| {
        app.config.@"window-close-tab-focus" = case.focus;
        var window: Window = .{ .app = &app, .hwnd = parent };
        defer for (window.tab_trees[0..window.tab_count]) |*tree| tree.deinit();
        for (0..4) |i| {
            const child = w32.CreateWindowExW(0, class, title, w32.WS_CHILD, 0, 0, 120, 80, parent, null, null, null) orelse return error.Win32Error;
            const surface = try alloc.create(Surface);
            errdefer alloc.destroy(surface);
            surface.* = .{ .app = &app, .hwnd = child, .parent_window = &window };
            window.tab_trees[i] = try .init(alloc, surface);
            window.tab_active_surface[i] = surface;
            window.tab_labels[i] = .{ .id = i };
            window.tab_count += 1;
        }
        window.active_tab = case.active;
        window.displayed_tab = window.tab_active_surface[case.active].hwnd;

        try testing.expect(window.closeTabByIndex(case.close));
        try testing.expectEqual(@as(usize, 3), window.tab_count);
        try testing.expectEqual(case.expected, window.tab_labels[window.active_tab].id);
    }
}

test "closed splits and tabs destroy their pane windows while the window stays open" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    const User32 = struct {
        extern "user32" fn IsWindow(hWnd: ?w32.HWND) callconv(.winapi) i32;
    };
    // Pane HWNDs whose class routes to the real window procedure.
    const instance = w32.GetModuleHandleW(null) orelse return error.Win32Error;
    const class = wide("GhosttyPaneReleaseTest");
    if (w32.RegisterClassExW(&.{
        .cbSize = @sizeOf(w32.WNDCLASSEXW),
        .style = 0,
        .lpfnWndProc = &App.surfaceWndProc,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .hInstance = instance,
        .hIcon = null,
        .hCursor = null,
        .hbrBackground = null,
        .lpszMenuName = null,
        .lpszClassName = class,
        .hIconSm = null,
    }) == 0) return error.Win32Error;
    defer _ = w32.UnregisterClassW(class, instance);
    const parent = w32.CreateWindowExW(0, wide("STATIC"), wide(""), 0, 0, 0, 120, 80, null, null, instance, null) orelse
        return error.Win32Error;
    defer _ = w32.DestroyWindow(parent);

    var core: @import("../../App.zig") = undefined;
    try core.init(alloc);
    defer core.deinit();
    var app: App = .{
        .core_app = &core,
        .hinstance = instance,
        .config = try @import("../../config.zig").Config.default(alloc),
    };
    defer app.config.deinit();
    app.config.@"window-show-tab-bar" = .never;
    // With undo on, a closed pane lives until its undo step expires.
    app.config.@"undo-timeout" = .{ .duration = 0 };
    var window: Window = .{ .app = &app, .hwnd = parent };
    defer for (window.tab_trees[0..window.tab_count]) |*tree| tree.deinit();

    // The first tab splits three panes; the second holds one.
    var panes: [4]*Surface = undefined;
    var hwnds: [4]w32.HWND = undefined;
    for (&panes, &hwnds, 0..) |*pane, *hwnd, i| {
        hwnd.* = w32.CreateWindowExW(0, class, wide(""), w32.WS_CHILD, 0, 0, 120, 80, parent, null, instance, null) orelse
            return error.Win32Error;
        pane.* = try alloc.create(Surface);
        pane.*.* = .{ .app = &app, .hwnd = hwnd.*, .parent_window = &window };
        _ = w32.SetWindowLongPtrW(hwnd.*, w32.GWLP_USERDATA, @bitCast(@intFromPtr(pane.*)));
        var leaf = SplitTree(Surface).init(alloc, pane.*) catch |err| {
            alloc.destroy(pane.*);
            return err;
        };
        if (i == 0 or i == 3) {
            window.tab_trees[window.tab_count] = leaf;
            window.tab_active_surface[window.tab_count] = pane.*;
            window.tab_count += 1;
        } else {
            defer leaf.deinit();
            const tree = &window.tab_trees[0];
            const split = try tree.split(alloc, .root, .right, 0.5, &leaf);
            tree.deinit();
            tree.* = split;
        }
    }

    window.closeSplitSurface(panes[0]);
    window.closeSplitSurface(panes[1]);
    try testing.expect(window.closeTabByIndex(1));
    try testing.expectEqual(@as(usize, 1), window.tab_count);
    try testing.expect(!window.tab_trees[0].isSplit());

    // The message loop runs once the closes return.
    const released = [_]w32.HWND{ hwnds[0], hwnds[1], hwnds[3] };
    for (released) |hwnd| {
        var msg: w32.MSG = undefined;
        while (w32.PeekMessageW(&msg, hwnd, 0, 0, w32.PM_REMOVE) != 0) {
            if (msg.message == w32.WM_QUIT) {
                // A quit pending from elsewhere matches any filter.
                w32.PostQuitMessage(@bitCast(@as(u32, @truncate(msg.wParam))));
                return error.SkipZigTest;
            }
            _ = w32.DispatchMessageW(&msg);
        }
        try testing.expectEqual(@as(i32, 0), User32.IsWindow(hwnd));
    }
    try testing.expect(User32.IsWindow(hwnds[2]) != 0);
    try testing.expect(User32.IsWindow(parent) != 0);
}

/// Windows and panes for the undo tests. The panes have real windows whose
/// class runs the pane window procedure, because a released pane's window is
/// destroyed from the message loop. The top-level windows are plain: closing
/// one for real destroys its window without freeing the `Window`, which this
/// fixture owns.
const UndoTest = struct {
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    const class = wide("GhosttyUndoTestPane");
    const User32 = struct {
        extern "user32" fn IsWindow(hWnd: ?w32.HWND) callconv(.winapi) i32;
    };

    alloc: std.mem.Allocator,
    instance: w32.HINSTANCE,
    core: @import("../../App.zig"),
    app: App,
    windows: std.ArrayList(*Window) = .empty,

    /// Initialized in place: `app` points at `core`.
    fn init(self: *UndoTest) !void {
        const alloc = std.testing.allocator;
        const instance = w32.GetModuleHandleW(null) orelse return error.Win32Error;
        if (w32.RegisterClassExW(&.{
            .cbSize = @sizeOf(w32.WNDCLASSEXW),
            .style = 0,
            .lpfnWndProc = &App.surfaceWndProc,
            .cbClsExtra = 0,
            .cbWndExtra = 0,
            .hInstance = instance,
            .hIcon = null,
            .hCursor = null,
            .hbrBackground = null,
            .lpszMenuName = null,
            .lpszClassName = class,
            .hIconSm = null,
        }) == 0) return error.Win32Error;
        errdefer _ = w32.UnregisterClassW(class, instance);
        self.alloc = alloc;
        self.instance = instance;
        self.windows = .empty;
        try self.core.init(alloc);
        errdefer self.core.deinit();
        self.app = .{
            .core_app = &self.core,
            .hinstance = instance,
            .config = try @import("../../config.zig").Config.default(alloc),
        };
        self.app.config.@"window-show-tab-bar" = .never;
    }

    fn deinit(self: *UndoTest) void {
        const alloc = self.alloc;
        self.app.undo.clear(alloc, &self.app);
        for (self.windows.items) |window| {
            for (window.tab_trees[0..window.tab_count]) |*tree| tree.deinit();
            if (window.hwnd) |hwnd| {
                // A real close has destroyed the window already.
                if (User32.IsWindow(hwnd) != 0) {
                    pump(hwnd);
                    _ = w32.DestroyWindow(hwnd);
                }
            }
            alloc.destroy(window);
        }
        self.windows.deinit(alloc);
        self.app.windows.deinit(alloc);
        self.app.closed_windows.deinit(alloc);
        self.app.config.deinit();
        self.core.deinit();
        _ = w32.UnregisterClassW(class, self.instance);
    }

    /// A top-level window that the app lists.
    fn newWindow(self: *UndoTest) !*Window {
        const alloc = self.alloc;
        const hwnd = w32.CreateWindowExW(0, wide("STATIC"), wide(""), w32.WS_POPUP, 0, 0, 240, 160, null, null, self.instance, null) orelse
            return error.Win32Error;
        errdefer _ = w32.DestroyWindow(hwnd);
        const result = try alloc.create(Window);
        errdefer alloc.destroy(result);
        result.* = .{ .app = &self.app, .hwnd = hwnd };
        try self.windows.append(alloc, result);
        errdefer _ = self.windows.pop();
        try self.app.windows.append(alloc, result);
        return result;
    }

    /// A new tab of `owner` with `count` panes side by side. Returns the
    /// panes, which the tab's tree owns.
    fn newTab(self: *UndoTest, owner: *Window, id: u64, comptime count: usize) ![count]*Surface {
        const alloc = self.alloc;
        var panes: [count]*Surface = undefined;
        const idx = owner.tab_count;
        for (&panes, 0..) |*pane, i| {
            const hwnd = w32.CreateWindowExW(0, class, wide(""), w32.WS_CHILD, 0, 0, 120, 80, owner.hwnd, null, self.instance, null) orelse
                return error.Win32Error;
            pane.* = try alloc.create(Surface);
            pane.*.* = .{ .app = &self.app, .hwnd = hwnd, .parent_window = owner };
            _ = w32.SetWindowLongPtrW(hwnd, w32.GWLP_USERDATA, @bitCast(@intFromPtr(pane.*)));
            var leaf = SplitTree(Surface).init(alloc, pane.*) catch |err| {
                alloc.destroy(pane.*);
                return err;
            };
            if (i == 0) {
                owner.tab_trees[idx] = leaf;
                owner.tab_active_surface[idx] = pane.*;
                owner.tab_labels[idx] = .{ .id = id };
                owner.tab_count += 1;
            } else {
                defer leaf.deinit();
                const tree = &owner.tab_trees[idx];
                const split = try tree.split(alloc, tree.locate(panes[i - 1]).?, .right, 0.5, &leaf);
                tree.deinit();
                tree.* = split;
            }
        }
        return panes;
    }

    /// Run the messages queued for a window, which destroy a released pane.
    fn pump(hwnd: w32.HWND) void {
        var msg: w32.MSG = undefined;
        while (w32.PeekMessageW(&msg, hwnd, 0, 0, w32.PM_REMOVE) != 0) {
            if (msg.message == w32.WM_QUIT) {
                // A quit pending from elsewhere matches any filter.
                w32.PostQuitMessage(@bitCast(@as(u32, @truncate(msg.wParam))));
                return;
            }
            _ = w32.DispatchMessageW(&msg);
        }
    }

    fn alive(hwnd: w32.HWND) bool {
        pump(hwnd);
        return User32.IsWindow(hwnd) != 0;
    }

    fn visible(hwnd: w32.HWND) bool {
        return w32.GetWindowLongW(hwnd, w32.GWL_STYLE) & w32.WS_VISIBLE_STYLE != 0;
    }
};

test "undo restores a closed split with the same pane window and redo closes it again" {
    const testing = std.testing;
    var t: UndoTest = undefined;
    try t.init();
    defer t.deinit();
    const window = try t.newWindow();
    const panes = try t.newTab(window, 7, 2);
    const kept = panes[1].hwnd.?;
    window.layoutSplits();

    window.closeSplitSurface(panes[1]);
    try testing.expect(!window.tab_trees[0].isSplit());
    try testing.expectEqual(panes[0], window.tab_active_surface[0]);
    // The closed pane is kept: its window still exists and is hidden.
    try testing.expect(UndoTest.alive(kept));
    try testing.expect(!UndoTest.visible(kept));
    try testing.expect(panes[1].isKept());
    try testing.expect(t.app.undo.has(.undo));

    try testing.expect(t.app.applyUndo(.undo, 0));
    try testing.expect(window.tab_trees[0].isSplit());
    try testing.expectEqual(panes[1], window.tab_active_surface[0]);
    try testing.expectEqual(kept, panes[1].hwnd.?);
    try testing.expect(UndoTest.visible(kept));
    try testing.expect(!t.app.undo.has(.undo));
    try testing.expect(t.app.undo.has(.redo));

    try testing.expect(t.app.applyUndo(.redo, 0));
    try testing.expect(!window.tab_trees[0].isSplit());
    try testing.expectEqual(panes[0], window.tab_active_surface[0]);
    try testing.expect(UndoTest.alive(kept));
    try testing.expect(!UndoTest.visible(kept));

    // Expiry ends the kept pane.
    t.app.expireUndo(std.math.maxInt(u64));
    try testing.expect(!t.app.undo.has(.undo));
    try testing.expect(!UndoTest.alive(kept));
    try testing.expect(UndoTest.alive(panes[0].hwnd.?));
}

test "undo removes a new split and redo brings back the same pane" {
    const testing = std.testing;
    var t: UndoTest = undefined;
    try t.init();
    defer t.deinit();
    const alloc = t.alloc;
    const window = try t.newWindow();
    const panes = try t.newTab(window, 7, 2);
    window.layoutSplits();

    // newSplit needs a real terminal, so record what it records: the tree
    // before the split, which holds the first pane only.
    var before = try SplitTree(Surface).init(alloc, panes[0]);
    window.tab_active_surface[0] = panes[1];
    t.app.recordUndo(.{ .tree = .{ .tab_id = 7, .tree = before, .focus = panes[0] } });
    before = .empty;

    try testing.expect(t.app.applyUndo(.undo, 0));
    try testing.expect(!window.tab_trees[0].isSplit());
    try testing.expectEqual(panes[0], window.tab_active_surface[0]);
    try testing.expect(UndoTest.alive(panes[1].hwnd.?));
    try testing.expect(!UndoTest.visible(panes[1].hwnd.?));

    try testing.expect(t.app.applyUndo(.redo, 0));
    try testing.expect(window.tab_trees[0].isSplit());
    try testing.expectEqual(panes[1], window.tab_active_surface[0]);
    try testing.expect(UndoTest.visible(panes[1].hwnd.?));
}

test "undo restores a closed tab at its index with its label and its panes" {
    const testing = std.testing;
    var t: UndoTest = undefined;
    try t.init();
    defer t.deinit();
    const window = try t.newWindow();
    var panes: [4]*Surface = undefined;
    for (&panes, 0..) |*pane, i| pane.* = (try t.newTab(window, 10 + i, 1))[0];
    window.tab_labels[2].color = 0x112233;
    window.selectTabIndex(2);
    const kept = panes[2].hwnd.?;

    try testing.expect(window.closeTabByIndex(2));
    try testing.expectEqual(@as(usize, 3), window.tab_count);
    try testing.expectEqual(@as(u64, 13), window.tab_labels[window.active_tab].id);
    try testing.expect(UndoTest.alive(kept));
    try testing.expect(!UndoTest.visible(kept));

    try testing.expect(t.app.applyUndo(.undo, 0));
    try testing.expectEqual(@as(usize, 4), window.tab_count);
    try testing.expectEqual(@as(u64, 12), window.tab_labels[2].id);
    try testing.expectEqual(@as(?u32, 0x112233), window.tab_labels[2].color);
    try testing.expectEqual(panes[2], window.tab_active_surface[2]);
    try testing.expectEqual(@as(usize, 2), window.active_tab);
    try testing.expectEqual(kept, panes[2].hwnd.?);
    for (0..4) |i| try testing.expectEqual(@as(u64, 10 + i), window.tab_labels[i].id);

    try testing.expect(t.app.applyUndo(.redo, 0));
    try testing.expectEqual(@as(usize, 3), window.tab_count);
    try testing.expect(UndoTest.alive(kept));

    t.app.expireUndo(std.math.maxInt(u64));
    try testing.expect(!UndoTest.alive(kept));
    try testing.expectEqual(@as(usize, 3), window.tab_count);
}

test "undo removes a new tab and redo brings it back" {
    const testing = std.testing;
    var t: UndoTest = undefined;
    try t.init();
    defer t.deinit();
    const window = try t.newWindow();
    _ = try t.newTab(window, 10, 1);
    const added = (try t.newTab(window, 11, 1))[0];
    window.selectTabIndex(1);
    // addTab needs a real terminal, so record what it records.
    t.app.recordUndo(.{ .tab_remove = .{ .tab_id = 11 } });

    try testing.expect(t.app.applyUndo(.undo, 0));
    try testing.expectEqual(@as(usize, 1), window.tab_count);
    try testing.expectEqual(@as(u64, 10), window.tab_labels[0].id);
    try testing.expect(UndoTest.alive(added.hwnd.?));

    try testing.expect(t.app.applyUndo(.redo, 0));
    try testing.expectEqual(@as(usize, 2), window.tab_count);
    try testing.expectEqual(added, window.tab_active_surface[1]);
    try testing.expectEqual(@as(usize, 1), window.active_tab);
}

test "undo restores the tabs of close other tabs in one step" {
    const testing = std.testing;
    var t: UndoTest = undefined;
    try t.init();
    defer t.deinit();
    const window = try t.newWindow();
    var panes: [4]*Surface = undefined;
    for (&panes, 0..) |*pane, i| pane.* = (try t.newTab(window, 10 + i, 1))[0];
    window.selectTabIndex(1);

    window.closeTabMode(.other, panes[1]);
    try testing.expectEqual(@as(usize, 1), window.tab_count);
    try testing.expectEqual(@as(usize, 1), t.app.undo.undo.items.len);

    try testing.expect(t.app.applyUndo(.undo, 0));
    try testing.expectEqual(@as(usize, 4), window.tab_count);
    for (0..4) |i| {
        try testing.expectEqual(@as(u64, 10 + i), window.tab_labels[i].id);
        try testing.expectEqual(panes[i], window.tab_active_surface[i]);
    }
    // Undo ends on the tab that was selected, not on the last one restored.
    try testing.expectEqual(@as(usize, 1), window.active_tab);
    try testing.expect(!t.app.undo.has(.undo));

    try testing.expect(t.app.applyUndo(.redo, 0));
    try testing.expectEqual(@as(usize, 1), window.tab_count);
    try testing.expectEqual(@as(u64, 11), window.tab_labels[0].id);
}

test "undo shows a closed window again with its tabs and expiry destroys it" {
    const testing = std.testing;
    var t: UndoTest = undefined;
    try t.init();
    defer t.deinit();
    const first = try t.newWindow();
    const second = try t.newWindow();
    const panes = try t.newTab(first, 10, 2);
    _ = try t.newTab(first, 11, 1);
    _ = try t.newTab(second, 20, 1);
    const hwnd = first.hwnd.?;
    _ = w32.ShowWindow(hwnd, w32.SW_SHOWNOACTIVATE);
    first.selectTabIndex(0);

    first.closeOrDefer();
    try testing.expect(first.kept);
    try testing.expectEqualSlices(*Window, &.{second}, t.app.windows.items);
    try testing.expectEqualSlices(*Window, &.{first}, t.app.closed_windows.items);
    try testing.expect(!UndoTest.visible(hwnd));
    try testing.expectEqual(@as(usize, 2), first.tab_count);
    try testing.expect(panes[0].isKept());

    try testing.expect(t.app.applyUndo(.undo, 0));
    try testing.expect(!first.kept);
    try testing.expectEqualSlices(*Window, &.{ first, second }, t.app.windows.items);
    try testing.expectEqual(@as(usize, 0), t.app.closed_windows.items.len);
    try testing.expect(UndoTest.visible(hwnd));
    try testing.expectEqual(@as(usize, 2), first.tab_count);
    try testing.expectEqual(@as(usize, 0), first.active_tab);
    try testing.expect(!panes[0].isKept());

    try testing.expect(t.app.applyUndo(.redo, 0));
    try testing.expect(first.kept);
    try testing.expect(!UndoTest.visible(hwnd));

    // Expiry destroys the window and its panes.
    const pane = panes[0].hwnd.?;
    t.app.expireUndo(std.math.maxInt(u64));
    try testing.expectEqual(@as(usize, 0), t.app.closed_windows.items.len);
    try testing.expectEqual(@as(i32, 0), UndoTest.User32.IsWindow(hwnd));
    try testing.expectEqual(@as(i32, 0), UndoTest.User32.IsWindow(pane));
    try testing.expectEqual(@as(usize, 0), first.tab_count);
}

test "the last window is kept only when GhostWin keeps running" {
    const testing = std.testing;
    var t: UndoTest = undefined;
    try t.init();
    defer t.deinit();
    const window = try t.newWindow();
    _ = try t.newTab(window, 10, 1);

    // Closing it quits, so nothing could restore it.
    t.app.config.@"quit-after-last-window-closed" = true;
    t.app.config.@"quit-after-last-window-closed-delay" = null;
    try testing.expect(!window.keepForUndo());
    try testing.expect(!window.kept);
    try testing.expect(!t.app.undo.has(.undo));

    // Without a message window the fixture starts no quit timer.
    t.app.config.@"quit-after-last-window-closed" = false;
    try testing.expect(window.keepForUndo());
    try testing.expect(window.kept);
    try testing.expect(t.app.applyUndo(.undo, 0));
    try testing.expect(!window.kept);
    // Hiding it again by redo is allowed for the same reason.
    try testing.expect(t.app.applyUndo(.redo, 0));
    try testing.expect(window.kept);
    try testing.expect(t.app.applyUndo(.undo, 0));
}

test "closing the last tab or the last pane keeps the window" {
    const testing = std.testing;
    var t: UndoTest = undefined;
    try t.init();
    defer t.deinit();
    const first = try t.newWindow();
    _ = try t.newWindow();
    const pane = (try t.newTab(first, 10, 1))[0];

    first.closeSplitSurface(pane);
    try testing.expect(first.kept);
    try testing.expectEqual(@as(usize, 1), first.tab_count);
    try testing.expectEqual(@as(usize, 1), t.app.undo.undo.items.len);

    // A kept window ignores a pane that asks to close, as one does when its
    // program exits.
    first.closeSplitSurface(pane);
    first.closeTab(pane);
    try testing.expectEqual(@as(usize, 1), first.tab_count);
    try testing.expectEqual(@as(usize, 1), t.app.undo.undo.items.len);

    try testing.expect(t.app.applyUndo(.undo, 0));
    try testing.expect(!first.kept);
    try testing.expectEqual(pane, first.tab_active_surface[0]);
}

test "a kept window ignores a close request and is destroyed with its step" {
    const testing = std.testing;
    var t: UndoTest = undefined;
    try t.init();
    defer t.deinit();
    _ = try t.newWindow();
    const second = try t.newWindow();
    const pane = (try t.newTab(second, 20, 1))[0];
    const hwnd = second.hwnd.?;

    second.closeOrDefer();
    try testing.expect(second.kept);
    // An all: close_window binding reaches the panes of a kept window too.
    second.closeOrDefer();
    _ = w32.SetWindowLongPtrW(hwnd, w32.GWLP_USERDATA, @bitCast(@intFromPtr(second)));
    _ = windowWndProc(hwnd, w32.WM_CLOSE, 0, 0);
    _ = w32.SetWindowLongPtrW(hwnd, w32.GWLP_USERDATA, 0);
    try testing.expect(second.kept);
    try testing.expectEqual(@as(usize, 1), t.app.undo.undo.items.len);
    try testing.expect(UndoTest.User32.IsWindow(hwnd) != 0);

    // A click on a notification of one of its panes does not show it.
    pane.core_surface.rt_surface = pane;
    pane.core_surface_ready = true;
    const presented = try t.app.performAction(.{ .surface = &pane.core_surface }, .present_terminal, {});
    pane.core_surface_ready = false;
    try testing.expect(!presented);
    try testing.expect(!UndoTest.visible(hwnd));

    // Destroying it takes its step along.
    second.close();
    try testing.expect(!t.app.undo.has(.undo));
    try testing.expectEqual(@as(usize, 0), t.app.closed_windows.items.len);
    try testing.expectEqual(@as(i32, 0), UndoTest.User32.IsWindow(hwnd));
}

test "undo hides a new window and redo shows it again" {
    const testing = std.testing;
    var t: UndoTest = undefined;
    try t.init();
    defer t.deinit();
    _ = try t.newWindow();
    const added = try t.newWindow();
    _ = try t.newTab(added, 20, 1);
    // The new_window action needs a real terminal, so record what it records.
    t.app.recordUndo(.{ .window_hide = added });

    try testing.expect(t.app.applyUndo(.undo, 0));
    try testing.expect(added.kept);
    try testing.expectEqual(@as(usize, 1), t.app.windows.items.len);
    try testing.expect(t.app.applyUndo(.redo, 0));
    try testing.expect(!added.kept);
    try testing.expectEqual(added, t.app.windows.items[1]);
}

test "destroying a window drops the undo steps that hold its panes" {
    const testing = std.testing;
    var t: UndoTest = undefined;
    try t.init();
    defer t.deinit();
    const first = try t.newWindow();
    const second = try t.newWindow();
    _ = try t.newTab(first, 10, 1);
    const panes = try t.newTab(second, 20, 2);
    _ = try t.newTab(second, 21, 1);
    const split = panes[1].hwnd.?;

    // A closed split, a closed tab and then the window itself.
    second.closeSplitSurface(panes[1]);
    try testing.expect(second.closeTabByIndex(1));
    second.closeOrDefer();
    try testing.expect(second.kept);
    try testing.expectEqual(@as(usize, 3), t.app.undo.undo.items.len);

    // Dropping the window's own step destroys it, which drops the two
    // older steps before the pane windows die with it.
    t.app.undo.dropIf(t.alloc, &t.app, second, struct {
        fn window(target: *Window, op: *const UndoOp) bool {
            return op.* == .window_show and op.window_show == target;
        }
    }.window);
    try testing.expect(!t.app.undo.has(.undo));
    try testing.expectEqual(@as(usize, 0), t.app.closed_windows.items.len);
    try testing.expectEqual(@as(i32, 0), UndoTest.User32.IsWindow(split));
    try testing.expectEqual(@as(usize, 1), first.tab_count);
}

test "undo returns a pane that moved within its tab" {
    const testing = std.testing;
    var t: UndoTest = undefined;
    try t.init();
    defer t.deinit();
    const window = try t.newWindow();
    const panes = try t.newTab(window, 10, 2);
    window.layoutSplits();
    const Layout = SplitTree(Surface).Split.Layout;
    try testing.expectEqual(Layout.horizontal, window.tab_trees[0].nodes[0].split.layout);
    // The panes in the order of the tree, to compare after the undo.
    var before: [2]*Surface = undefined;
    var order = window.tab_trees[0].iterator();
    for (&before) |*pane| pane.* = order.next().?.view;

    try testing.expect(try transferPane(panes[0], panes[1], .down));
    try testing.expectEqual(Layout.vertical, window.tab_trees[0].nodes[0].split.layout);
    try testing.expectEqual(@as(usize, 1), t.app.undo.undo.items.len);

    try testing.expect(t.app.applyUndo(.undo, 0));
    try testing.expectEqual(Layout.horizontal, window.tab_trees[0].nodes[0].split.layout);
    order = window.tab_trees[0].iterator();
    for (before) |pane| try testing.expectEqual(pane, order.next().?.view);
    try testing.expect(UndoTest.visible(panes[0].hwnd.?) and UndoTest.visible(panes[1].hwnd.?));

    try testing.expect(t.app.applyUndo(.redo, 0));
    try testing.expectEqual(Layout.vertical, window.tab_trees[0].nodes[0].split.layout);
}

test "undo returns a pane that moved to another window and reopens its tab" {
    const testing = std.testing;
    var t: UndoTest = undefined;
    try t.init();
    defer t.deinit();
    const first = try t.newWindow();
    const second = try t.newWindow();
    const moved = (try t.newTab(first, 10, 1))[0];
    _ = try t.newTab(first, 11, 1);
    const target = (try t.newTab(second, 20, 1))[0];
    first.selectTabIndex(0);
    second.layoutSplits();
    const hwnd = moved.hwnd.?;

    // The move empties the first tab of the first window.
    try testing.expect(try transferPane(moved, target, .right));
    try testing.expectEqual(@as(usize, 1), first.tab_count);
    try testing.expectEqual(@as(u64, 11), first.tab_labels[0].id);
    try testing.expect(second.tab_trees[0].isSplit());
    try testing.expectEqual(second, moved.parent_window);
    try testing.expectEqual(second.hwnd, w32.GetParent(hwnd));
    try testing.expectEqual(@as(usize, 1), t.app.undo.undo.items.len);
    // The kept tab names the pane, which is shown in the other window.
    try testing.expect(!moved.isKept());
    try testing.expect(UndoTest.visible(hwnd));

    try testing.expect(t.app.applyUndo(.undo, 0));
    try testing.expectEqual(@as(usize, 2), first.tab_count);
    try testing.expectEqual(@as(u64, 10), first.tab_labels[0].id);
    try testing.expectEqual(moved, first.tab_active_surface[0]);
    try testing.expectEqual(first, moved.parent_window);
    try testing.expectEqual(first.hwnd, w32.GetParent(hwnd));
    try testing.expect(!second.tab_trees[0].isSplit());
    try testing.expectEqual(target, second.tab_active_surface[0]);
    try testing.expectEqual(hwnd, moved.hwnd.?);

    try testing.expect(t.app.applyUndo(.redo, 0));
    try testing.expectEqual(@as(usize, 1), first.tab_count);
    try testing.expect(second.tab_trees[0].isSplit());
    try testing.expectEqual(second, moved.parent_window);
    try testing.expectEqual(second.hwnd, w32.GetParent(hwnd));
    try testing.expect(UndoTest.visible(hwnd));
}

test "undo returns the only pane of a window that moved away and shows the window again" {
    const testing = std.testing;
    var t: UndoTest = undefined;
    try t.init();
    defer t.deinit();
    const first = try t.newWindow();
    const second = try t.newWindow();
    const moved = (try t.newTab(first, 10, 1))[0];
    const target = (try t.newTab(second, 20, 1))[0];
    _ = w32.ShowWindow(first.hwnd.?, w32.SW_SHOWNOACTIVATE);
    const hwnd = moved.hwnd.?;

    try testing.expect(try transferPane(moved, target, .left));
    try testing.expect(first.kept);
    try testing.expect(second.tab_trees[0].isSplit());
    try testing.expectEqual(second.hwnd, w32.GetParent(hwnd));

    try testing.expect(t.app.applyUndo(.undo, 0));
    try testing.expect(!first.kept);
    try testing.expectEqual(first.hwnd, w32.GetParent(hwnd));
    try testing.expectEqual(moved, first.tab_active_surface[0]);
    try testing.expect(!second.tab_trees[0].isSplit());

    // Destroying the destination window while the source is kept again must
    // not leave the kept window with a pane whose window is gone.
    try testing.expect(t.app.applyUndo(.redo, 0));
    try testing.expect(first.kept);
    second.close();
    try testing.expectEqual(@as(usize, 0), t.app.closed_windows.items.len);
    try testing.expect(!t.app.undo.has(.undo) and !t.app.undo.has(.redo));
}

test "undo and redo work in the quick terminal's window" {
    const testing = std.testing;
    var t: UndoTest = undefined;
    try t.init();
    defer t.deinit();
    const normal = try t.newWindow();
    const added = (try t.newTab(normal, 10, 2))[1];
    const window = try t.newWindow();
    const panes = try t.newTab(window, 20, 2);
    // The quick terminal's window is not in the App's list.
    _ = t.app.windows.pop();
    window.is_quick_terminal = true;
    var quick: @import("QuickTerminal.zig") = .{ .app = &t.app, .window = window };
    t.app.quick_terminal = &quick;
    defer t.app.quick_terminal = null;
    const closed = panes[1].hwnd.?;

    // An older step of another window, which the undo must leave alone.
    normal.closeSplitSurface(added);
    window.closeSplitSurface(panes[1]);
    try testing.expectEqual(@as(usize, 2), t.app.undo.undo.items.len);

    try testing.expect(t.app.applyUndo(.undo, 0));
    try testing.expect(window.tab_trees[0].isSplit());
    try testing.expect(UndoTest.alive(closed));
    try testing.expect(!normal.tab_trees[0].isSplit());
    try testing.expectEqual(@as(usize, 1), t.app.undo.undo.items.len);

    try testing.expect(t.app.applyUndo(.redo, 0));
    try testing.expect(!window.tab_trees[0].isSplit());
}

test "undo waits while a pane is delivering an input event" {
    const testing = std.testing;
    var t: UndoTest = undefined;
    try t.init();
    defer t.deinit();
    const window = try t.newWindow();
    const panes = try t.newTab(window, 10, 2);
    window.closeSplitSurface(panes[1]);

    // A paste prompt of the other pane dispatches the request.
    panes[0].input_event_depth = 1;
    try testing.expect(!t.app.applyUndo(.undo, 0));
    try testing.expect(t.app.undo.has(.undo));
    try testing.expect(!window.tab_trees[0].isSplit());

    panes[0].input_event_depth = 0;
    try testing.expect(t.app.applyUndo(.undo, 0));
    try testing.expect(window.tab_trees[0].isSplit());
}

test "merging tabs clears the undo steps" {
    const testing = std.testing;
    var t: UndoTest = undefined;
    try t.init();
    defer t.deinit();
    const window = try t.newWindow();
    var panes: [4]*Surface = undefined;
    for (&panes, 0..) |*pane, i| pane.* = (try t.newTab(window, 10 + i, 1))[0];
    const closed = panes[3].hwnd.?;
    window.selectTabIndex(0);

    try testing.expect(window.closeTabByIndex(3));
    try testing.expect(t.app.undo.has(.undo));
    try testing.expect(try window.mergeTabs(&.{ 0, 1 }, .right));
    try testing.expect(!t.app.undo.has(.undo));
    try testing.expect(!UndoTest.alive(closed));
    try testing.expectEqual(@as(usize, 2), window.tab_count);
}

test "a zero undo-timeout ends a closed split at once" {
    const testing = std.testing;
    var t: UndoTest = undefined;
    try t.init();
    defer t.deinit();
    t.app.config.@"undo-timeout" = .{ .duration = 0 };
    const window = try t.newWindow();
    const panes = try t.newTab(window, 7, 2);
    const closed = panes[1].hwnd.?;

    window.closeSplitSurface(panes[1]);
    try testing.expect(!t.app.undo.has(.undo));
    try testing.expect(!UndoTest.alive(closed));
}

fn tabIndexForHwnd(self: *const Window, handle: ?w32.HWND) ?usize {
    const hwnd = handle orelse return null;
    for (0..self.tab_count) |idx| {
        var it = self.tab_trees[idx].iterator();
        while (it.next()) |entry| {
            if (entry.view.hwnd == hwnd) return idx;
        }
    }
    return null;
}

fn displayedTabIndex(self: *Window) ?usize {
    if (self.tabIndexForHwnd(self.displayed_tab)) |idx| {
        if (w32.GetWindowLongW(self.displayed_tab.?, w32.GWL_STYLE) & w32.WS_VISIBLE_STYLE != 0) return idx;
    }
    // A split pane can exit while another pane still displays this tab.
    for (0..self.tab_count) |idx| {
        var it = self.tab_trees[idx].iterator();
        while (it.next()) |entry| {
            const hwnd = entry.view.hwnd orelse continue;
            if (w32.GetWindowLongW(hwnd, w32.GWL_STYLE) & w32.WS_VISIBLE_STYLE == 0) continue;
            self.displayed_tab = hwnd;
            return idx;
        }
    }
    return null;
}

fn pendingTabIndex(self: *const Window) ?usize {
    return self.tabIndexForHwnd(self.pending_tab_reveal);
}

/// Deliver keyboard input only once its target is visible. Keep the ordinary
/// frame handoff when the renderer is ready within one more refresh interval.
pub fn revealBeforeInput(self: *Window, hwnd: w32.HWND) void {
    if (self.pending_tab_reveal != hwnd) return;
    const idx = self.pendingTabIndex() orelse return;
    _ = self.prepareTabReveal(idx);
    self.showSelectedTab(self.displayedTabIndex() orelse idx, idx);
}

fn cancelPendingTabReveal(self: *Window, next: ?usize) void {
    if (self.pending_tab_reveal == null) return;
    if (self.pendingTabIndex()) |idx| {
        if (self.displayedTabIndex() != idx and next != idx) {
            var it = self.tab_trees[idx].iterator();
            while (it.next()) |entry| entry.view.setVisible(false);
        }
    }
    self.pending_tab_reveal = null;
    if (self.hwnd) |h| _ = w32.KillTimer(h, TAB_REVEAL_TIMER_ID);
}

fn tabFramesReady(self: *const Window, idx: usize) bool {
    const tree = self.tab_trees[idx];
    var it = tree.iterator();
    while (it.next()) |entry| {
        if (tree.zoomed) |zoomed| if (entry.handle != zoomed) continue;
        if (!entry.view.hasPresentedFrame()) return false;
    }
    return true;
}

fn prepareTabReveal(self: *Window, idx: usize) bool {
    const tree = self.tab_trees[idx];
    var it = tree.iterator();
    var hidden = false;
    while (it.next()) |entry| {
        if (tree.zoomed) |zoomed| if (entry.handle != zoomed) continue;
        if (entry.view.hwnd) |h| {
            if (w32.GetWindowLongW(h, w32.GWL_STYLE) & w32.WS_VISIBLE_STYLE == 0) hidden = true;
        }
    }
    if (!hidden) return true;

    // Size and present hidden children before removing the outgoing frame.
    self.layoutNode(tree, tree.zoomed orelse .root, self.surfaceRect(), false);
    if (self.tabFramesReady(idx)) return true;
    it = tree.iterator();
    while (it.next()) |entry| {
        if (tree.zoomed) |zoomed| if (entry.handle != zoomed) continue;
        const view = entry.view;
        if (!view.core_surface_ready) continue;
        if (view.frame_event) |event| _ = w32.ResetEvent(event);
        const already_visible = view.last_reported_visible == true;
        view.setVisible(true);
        if (already_visible) view.core_surface.renderer_thread.wakeup.notify() catch |err| {
            log.warn("tab reveal wakeup failed err={}", .{err});
        };
    }
    // Share one frame budget across panes, including a stalled renderer.
    const started = w32.GetTickCount64();
    it = tree.iterator();
    while (it.next()) |entry| {
        if (tree.zoomed) |zoomed| if (entry.handle != zoomed) continue;
        const elapsed = w32.GetTickCount64() - started;
        if (elapsed >= 16) break;
        if (entry.view.frame_event) |event| _ = w32.WaitForSingleObject(event, @intCast(16 - elapsed));
    }
    return self.tabFramesReady(idx);
}

fn swapTabVisibility(self: *Window, previous: usize, next: usize) !void {
    var count: i32 = 0;
    if (previous < self.tab_count and previous != next) {
        var it = self.tab_trees[previous].iterator();
        while (it.next()) |entry| {
            if (entry.view.hwnd != null) count += 1;
        }
    }
    const tree = self.tab_trees[next];
    var it = tree.iterator();
    while (it.next()) |entry| {
        if (entry.view.hwnd != null) count += 1;
    }
    var batch = w32.BeginDeferWindowPos(count) orelse return error.Win32Error;
    const flags = w32.SWP_NOMOVE | w32.SWP_NOSIZE | w32.SWP_NOZORDER | w32.SWP_NOACTIVATE;
    if (previous < self.tab_count and previous != next) {
        var old = self.tab_trees[previous].iterator();
        while (old.next()) |entry| {
            const h = entry.view.hwnd orelse continue;
            batch = w32.DeferWindowPos(batch, h, null, 0, 0, 0, 0, flags | w32.SWP_HIDEWINDOW) orelse return error.Win32Error;
        }
    }
    it = tree.iterator();
    while (it.next()) |entry| {
        const h = entry.view.hwnd orelse continue;
        const visible = if (tree.zoomed) |zoomed| entry.handle == zoomed else true;
        batch = w32.DeferWindowPos(batch, h, null, 0, 0, 0, 0, flags | (if (visible) w32.SWP_SHOWWINDOW else w32.SWP_HIDEWINDOW)) orelse return error.Win32Error;
    }
    if (w32.EndDeferWindowPos(batch) == 0) return error.Win32Error;
}

/// Layout split panes for the active tab.
pub fn layoutSplits(self: *Window) void {
    defer self.updateDragHandles();
    if (self.tab_count == 0) {
        self.updateChromeRegion();
        self.applyBackgroundBlur();
        return;
    }
    self.updateSplitAppearance();
    const tree = self.tab_trees[self.active_tab];
    const rect = self.surfaceRect();
    if (self.pending_tab_reveal != null) {
        self.layoutNode(tree, tree.zoomed orelse .root, rect, false);
        return;
    }
    if (tree.zoomed) |zoomed_handle| {
        var it = tree.iterator();
        while (it.next()) |entry| {
            if (entry.handle == zoomed_handle) {
                entry.view.setVisible(self.isVisible());
                if (entry.view.hwnd) |h| {
                    const w = @max(rect.right - rect.left, 1);
                    const ht = @max(rect.bottom - rect.top, 1);
                    _ = w32.MoveWindow(h, rect.left, rect.top, @intCast(w), @intCast(ht), 1);
                    _ = w32.ShowWindow(h, w32.SW_SHOW);
                }
            } else {
                entry.view.setVisible(false);
                if (entry.view.hwnd) |h| _ = w32.ShowWindow(h, w32.SW_HIDE);
            }
        }
        self.updateChromeRegion();
        self.applyBackgroundBlur();
        return;
    }
    self.layoutNode(tree, .root, rect, true);
    self.updateChromeRegion();
    self.applyBackgroundBlur();
}

fn positionTabBar(self: *Window, visible: bool) void {
    const parent = self.hwnd orelse return;
    const bar = self.tab_bar_hwnd orelse return;
    var client: w32.RECT = undefined;
    var origin = w32.POINT{ .x = 0, .y = 0 };
    if (w32.GetClientRect(parent, &client) == 0 or w32.ClientToScreen(parent, &origin) == 0) return;
    const height = self.tabBarHeight();
    const show = visible and height > 0 and !self.closing;
    const visibility: u32 = if (show) w32.SWP_SHOWWINDOW else w32.SWP_HIDEWINDOW;
    var after: ?w32.HWND = null;
    if (show) {
        var previous = w32.GetWindow(parent, w32.GW_HWNDPREV);
        if (previous == bar) previous = w32.GetWindow(bar, w32.GW_HWNDPREV);
        const topmost = w32.GetWindowLongW(parent, w32.GWL_EXSTYLE) & w32.WS_EX_TOPMOST != 0;
        const band = if (topmost) w32.HWND_TOPMOST else w32.HWND_NOTOPMOST;
        after = if (previous) |p|
            if ((w32.GetWindowLongW(p, w32.GWL_EXSTYLE) & w32.WS_EX_TOPMOST != 0) == topmost) p else band
        else
            band;
    }
    // Match the owner's z-order without raising it or covering unrelated apps.
    const flags = w32.SWP_NOACTIVATE | w32.SWP_NOOWNERZORDER | visibility |
        (if (show) @as(u32, 0) else w32.SWP_NOZORDER);
    if (w32.SetWindowPos(bar, after, origin.x, origin.y, client.right - client.left, height, flags) == 0) {
        log.warn("could not position translucent tab strip", .{});
    }
}

fn updateDragHandles(self: *Window) void {
    if (self.active_tab >= self.tab_count or self.is_quick_terminal) return;
    const tree = &self.tab_trees[self.active_tab];
    var it = tree.iterator();
    while (it.next()) |entry| {
        const pane = entry.view;
        if (!pane.core_surface_initialized) continue;
        const enabled = switch (self.app.config.@"drag-handle") {
            .never => false,
            .auto => tree.isSplit(),
            .always => true,
        };
        pane.drag_handle.update(pane, enabled and !self.closing and self.isVisible() and
            self.pending_tab_reveal == null and pane.hwnd != null and
            w32.IsWindowVisible_(pane.hwnd.?) != 0 and (tree.zoomed == null or tree.zoomed.? == entry.handle));
    }
}

fn updateChromeRegion(self: *Window) void {
    const parent = self.hwnd orelse return;
    const chrome = self.chrome_hwnd orelse return;
    var client: w32.RECT = undefined;
    if (w32.GetClientRect(parent, &client) == 0) return;
    const width = client.right - client.left;
    const height = client.bottom - client.top;
    const flags = w32.SWP_NOACTIVATE | (if (self.rename_edit == null) w32.SWP_NOZORDER else @as(u32, 0));
    if (w32.SetWindowPos(chrome, null, 0, 0, width, height, flags) == 0) {
        log.warn("could not size composition chrome", .{});
        return;
    }
    const bar_height = self.tabBarHeight();
    self.positionTabBar(self.isVisible());
    self.invalidateTabBar();

    const region = w32.CreateRectRgn(0, 0, width, height) orelse {
        log.warn("could not allocate composition chrome region", .{});
        return;
    };
    var owned = false;
    defer {
        if (!owned) _ = w32.DeleteObject(region);
    }
    const tab_region = w32.CreateRectRgn(0, 0, width, bar_height) orelse return;
    var tab_region_owned = false;
    defer {
        if (!tab_region_owned) _ = w32.DeleteObject(tab_region);
    }
    if (bar_height > 0) {
        const bar_region = w32.CreateRectRgn(0, 0, width, bar_height) orelse return;
        defer _ = w32.DeleteObject(bar_region);
        if (w32.CombineRgn(region, region, bar_region, w32.RGN_DIFF) == 0) {
            log.warn("could not exclude translucent tab strip from opaque chrome", .{});
            return;
        }
    }
    if (self.tab_count > 0) {
        const displayed = self.displayedTabIndex() orelse self.active_tab;
        const tree = self.tab_trees[displayed];
        var it = tree.iterator();
        while (it.next()) |entry| {
            if (tree.zoomed) |zoomed| if (entry.handle != zoomed) continue;
            const child = entry.view.hwnd orelse continue;
            if (w32.GetWindowLongW(child, w32.GWL_STYLE) & w32.WS_VISIBLE_STYLE == 0) continue;
            var rect: w32.RECT = undefined;
            if (w32.GetWindowRect(child, &rect) == 0) {
                log.warn("could not locate composition child", .{});
                return;
            }
            var points = [2]w32.POINT{
                .{ .x = rect.left, .y = rect.top },
                .{ .x = rect.right, .y = rect.bottom },
            };
            w32.SetLastError(0);
            if (w32.MapWindowPoints(null, chrome, &points[0], 2) == 0 and
                std.os.windows.GetLastError() != .SUCCESS)
            {
                log.warn("could not map composition child rectangle", .{});
                return;
            }
            const hole = w32.CreateRectRgn(points[0].x, points[0].y, points[1].x, points[1].y) orelse {
                log.warn("could not allocate composition child region", .{});
                return;
            };
            defer _ = w32.DeleteObject(hole);
            if (w32.CombineRgn(region, region, hole, w32.RGN_DIFF) == 0) {
                log.warn("could not exclude composition child region", .{});
                return;
            }
        }
    }
    if (self.rename_edit) |edit| {
        // Single-tab window-title editing can overlap a terminal.
        var rect: w32.RECT = undefined;
        if (w32.GetWindowRect(edit, &rect) == 0) {
            log.warn("could not locate composition title editor", .{});
            return;
        }
        var points = [2]w32.POINT{
            .{ .x = rect.left, .y = rect.top },
            .{ .x = rect.right, .y = rect.bottom },
        };
        w32.SetLastError(0);
        if (w32.MapWindowPoints(null, chrome, &points[0], 2) == 0 and
            std.os.windows.GetLastError() != .SUCCESS)
        {
            log.warn("could not map composition title editor", .{});
            return;
        }
        const overlay = w32.CreateRectRgn(points[0].x, points[0].y, points[1].x, points[1].y) orelse {
            log.warn("could not allocate composition title editor region", .{});
            return;
        };
        defer _ = w32.DeleteObject(overlay);
        if (w32.CombineRgn(region, region, overlay, w32.RGN_OR) == 0) {
            log.warn("could not include composition title editor region", .{});
            return;
        }
        if (w32.CombineRgn(tab_region, tab_region, overlay, w32.RGN_DIFF) == 0) {
            log.warn("could not expose native title editor through tab strip", .{});
            return;
        }
    }
    if (w32.SetWindowRgn(chrome, region, 1) != 0) {
        owned = true;
    } else {
        log.warn("could not apply composition chrome region", .{});
    }
    if (self.tab_bar_hwnd) |bar| {
        if (w32.SetWindowRgn(bar, tab_region, 1) != 0) {
            tab_region_owned = true;
        } else {
            log.warn("could not apply translucent tab strip region", .{});
        }
    }
    _ = w32.InvalidateRect(chrome, null, 1);
}

fn layoutNode(self: *Window, tree: SplitTree(Surface), handle: SplitTree(Surface).Node.Handle, rect: w32.RECT, show: bool) void {
    if (handle.idx() >= tree.nodes.len) return;
    switch (tree.nodes[handle.idx()]) {
        .leaf => |view| {
            if (show) view.setVisible(self.isVisible());
            if (view.hwnd) |h| {
                const w = @max(rect.right - rect.left, 1);
                const ht = @max(rect.bottom - rect.top, 1);
                _ = w32.MoveWindow(h, rect.left, rect.top, @intCast(w), @intCast(ht), @intFromBool(show));
                if (show) _ = w32.ShowWindow(h, w32.SW_SHOW);
            }
        },
        .split => |s| {
            const gap: i32 = @intFromFloat(@round(5.0 * self.scale));
            if (s.layout == .horizontal) {
                const total_w = rect.right - rect.left;
                const split_x = rect.left + @as(i32, @intFromFloat(@as(f32, @floatCast(s.ratio)) * @as(f32, @floatFromInt(total_w))));
                const left_rect = w32.RECT{ .left = rect.left, .top = rect.top, .right = split_x - @divTrunc(gap, 2), .bottom = rect.bottom };
                const right_rect = w32.RECT{ .left = split_x + @divTrunc(gap + 1, 2), .top = rect.top, .right = rect.right, .bottom = rect.bottom };
                self.layoutNode(tree, s.left, left_rect, show);
                self.layoutNode(tree, s.right, right_rect, show);
            } else {
                const total_h = rect.bottom - rect.top;
                const split_y = rect.top + @as(i32, @intFromFloat(@as(f32, @floatCast(s.ratio)) * @as(f32, @floatFromInt(total_h))));
                const top_rect = w32.RECT{ .left = rect.left, .top = rect.top, .right = rect.right, .bottom = split_y - @divTrunc(gap, 2) };
                const bottom_rect = w32.RECT{ .left = rect.left, .top = split_y + @divTrunc(gap + 1, 2), .right = rect.right, .bottom = rect.bottom };
                self.layoutNode(tree, s.left, top_rect, show);
                self.layoutNode(tree, s.right, bottom_rect, show);
            }
        },
    }
}

/// Paint divider lines between split panes in the active tab.
fn paintDividers(self: *Window, hdc: w32.HDC) void {
    if (self.tab_count == 0) return;
    const tree = self.tab_trees[self.active_tab];
    if (!tree.isSplit()) return;
    if (tree.zoomed != null) return;
    const rect = self.surfaceRect();
    self.paintDividerNode(hdc, tree, .root, rect);
}

fn dividerBitmapInfo() w32.BITMAPINFO {
    return .{ .bmiHeader = .{
        .biWidth = 1,
        .biHeight = -1,
        .biPlanes = 1,
        .biBitCount = 32,
        .biCompression = w32.BI_RGB,
        .biSizeImage = 4,
        .biXPelsPerMeter = 0,
        .biYPelsPerMeter = 0,
        .biClrUsed = 0,
        .biClrImportant = 0,
    } };
}
fn paintDividerNode(self: *Window, hdc: w32.HDC, tree: SplitTree(Surface), handle: SplitTree(Surface).Node.Handle, rect: w32.RECT) void {
    if (handle.idx() >= tree.nodes.len) return;
    switch (tree.nodes[handle.idx()]) {
        .leaf => {},
        .split => |s| {
            const gap: i32 = @intFromFloat(@round(5.0 * self.scale));
            const line_w: i32 = @max(@as(i32, @intFromFloat(@round(1.0 * self.scale))), 1);
            const pixel = if (self.app.config.@"split-divider-color") |c|
                [4]u8{ c.b, c.g, c.r, 255 }
            else
                [4]u8{ 128, 128, 128, 255 };
            const info = dividerBitmapInfo();

            if (s.layout == .horizontal) {
                const total_w = rect.right - rect.left;
                const split_x = rect.left + @as(i32, @intFromFloat(@as(f32, @floatCast(s.ratio)) * @as(f32, @floatFromInt(total_w))));
                _ = w32.StretchDIBits(hdc, split_x - @divTrunc(line_w, 2), rect.top, line_w, rect.bottom - rect.top, 0, 0, 1, 1, &pixel, &info, w32.DIB_RGB_COLORS, w32.SRCCOPY);
                const left_rect = w32.RECT{ .left = rect.left, .top = rect.top, .right = split_x - @divTrunc(gap, 2), .bottom = rect.bottom };
                const right_rect = w32.RECT{ .left = split_x + @divTrunc(gap + 1, 2), .top = rect.top, .right = rect.right, .bottom = rect.bottom };
                self.paintDividerNode(hdc, tree, s.left, left_rect);
                self.paintDividerNode(hdc, tree, s.right, right_rect);
            } else {
                const total_h = rect.bottom - rect.top;
                const split_y = rect.top + @as(i32, @intFromFloat(@as(f32, @floatCast(s.ratio)) * @as(f32, @floatFromInt(total_h))));
                _ = w32.StretchDIBits(hdc, rect.left, split_y - @divTrunc(line_w, 2), rect.right - rect.left, line_w, 0, 0, 1, 1, &pixel, &info, w32.DIB_RGB_COLORS, w32.SRCCOPY);
                const top_rect = w32.RECT{ .left = rect.left, .top = rect.top, .right = rect.right, .bottom = split_y - @divTrunc(gap, 2) };
                const bottom_rect = w32.RECT{ .left = rect.left, .top = split_y + @divTrunc(gap + 1, 2), .right = rect.right, .bottom = rect.bottom };
                self.paintDividerNode(hdc, tree, s.left, top_rect);
                self.paintDividerNode(hdc, tree, s.right, bottom_rect);
            }
        },
    }
}

const DividerHit = struct {
    handle: SplitTree(Surface).Node.Handle,
    layout: SplitTree(Surface).Split.Layout,
};

fn hitTestDivider(self: *Window, x: i32, y: i32) ?DividerHit {
    if (self.tab_count == 0) return null;
    const tree = self.tab_trees[self.active_tab];
    if (!tree.isSplit()) return null;
    if (tree.zoomed != null) return null;
    const rect = self.surfaceRect();
    return self.hitTestDividerNode(tree, .root, rect, x, y);
}

fn hitTestDividerNode(
    self: *Window,
    tree: SplitTree(Surface),
    handle: SplitTree(Surface).Node.Handle,
    rect: w32.RECT,
    x: i32,
    y: i32,
) ?DividerHit {
    if (handle.idx() >= tree.nodes.len) return null;
    switch (tree.nodes[handle.idx()]) {
        .leaf => return null,
        .split => |s| {
            const gap: i32 = @as(i32, @intFromFloat(@round(5.0 * self.scale)));
            const hit_area: i32 = @max(@as(i32, @intFromFloat(@round(3.0 * self.scale))), 3);

            if (s.layout == .horizontal) {
                const total_w = rect.right - rect.left;
                const split_x = rect.left + @as(i32, @intFromFloat(@as(f32, @floatCast(s.ratio)) * @as(f32, @floatFromInt(total_w))));
                if (x >= split_x - hit_area and x <= split_x + hit_area and y >= rect.top and y <= rect.bottom) {
                    return .{ .handle = handle, .layout = .horizontal };
                }
                const left_rect = w32.RECT{ .left = rect.left, .top = rect.top, .right = split_x - @divTrunc(gap, 2), .bottom = rect.bottom };
                const right_rect = w32.RECT{ .left = split_x + @divTrunc(gap + 1, 2), .top = rect.top, .right = rect.right, .bottom = rect.bottom };
                return self.hitTestDividerNode(tree, s.left, left_rect, x, y) orelse
                    self.hitTestDividerNode(tree, s.right, right_rect, x, y);
            } else {
                const total_h = rect.bottom - rect.top;
                const split_y = rect.top + @as(i32, @intFromFloat(@as(f32, @floatCast(s.ratio)) * @as(f32, @floatFromInt(total_h))));
                if (y >= split_y - hit_area and y <= split_y + hit_area and x >= rect.left and x <= rect.right) {
                    return .{ .handle = handle, .layout = .vertical };
                }
                const top_rect = w32.RECT{ .left = rect.left, .top = rect.top, .right = rect.right, .bottom = split_y - @divTrunc(gap, 2) };
                const bottom_rect = w32.RECT{ .left = rect.left, .top = split_y + @divTrunc(gap + 1, 2), .right = rect.right, .bottom = rect.bottom };
                return self.hitTestDividerNode(tree, s.left, top_rect, x, y) orelse
                    self.hitTestDividerNode(tree, s.right, bottom_rect, x, y);
            }
        },
    }
}

fn startDividerDrag(self: *Window, handle: SplitTree(Surface).Node.Handle, layout: SplitTree(Surface).Split.Layout) void {
    self.dragging_split = true;
    self.drag_split_handle = handle;
    self.drag_split_layout = layout;
    self.drag_start_rect = self.surfaceRect();
    if (self.hwnd) |hwnd| _ = w32.SetCapture(hwnd);
}

fn updateDividerDrag(self: *Window, x: i32, y: i32) void {
    if (!self.dragging_split) return;
    const rect = self.drag_start_rect;
    const handle = self.drag_split_handle;

    const new_ratio: f16 = switch (self.drag_split_layout) {
        .horizontal => ratio: {
            const total: f32 = @floatFromInt(@max(rect.right - rect.left, 1));
            const pos: f32 = @floatFromInt(x - rect.left);
            break :ratio @floatCast(std.math.clamp(pos / total, 0.1, 0.9));
        },
        .vertical => ratio: {
            const total: f32 = @floatFromInt(@max(rect.bottom - rect.top, 1));
            const pos: f32 = @floatFromInt(y - rect.top);
            break :ratio @floatCast(std.math.clamp(pos / total, 0.1, 0.9));
        },
    };

    self.tab_trees[self.active_tab].resizeInPlace(handle, new_ratio);
    self.layoutSplits();
}

fn endDividerDrag(self: *Window) void {
    if (!self.dragging_split) return;
    self.dragging_split = false;
    _ = w32.ReleaseCapture();
}

/// The number of panes `tree` lays out along `layout`, counted as
/// SplitTree.equalize counts them: a split across the other axis is one pane.
fn panesAlong(
    tree: *const SplitTree(Surface),
    handle: SplitTree(Surface).Node.Handle,
    layout: SplitTree(Surface).Split.Layout,
) usize {
    return switch (tree.nodes[handle.idx()]) {
        .leaf => 1,
        .split => |s| if (s.layout == layout)
            panesAlong(tree, s.left, layout) + panesAlong(tree, s.right, layout)
        else
            1,
    };
}

/// Build a new split tree from multiple existing tabs. The panes along the
/// merge direction share it equally, and the splits inside each tab keep
/// the sizes the user gave them.
fn buildMergedTabTree(
    self: *Window,
    indices: []const usize,
    direction: SplitTree(Surface).Split.Direction,
) !SplitTree(Surface) {
    if (indices.len < 2) return error.InvalidTabSelection;

    for (indices, 0..) |idx, i| {
        if (idx >= self.tab_count) return error.InvalidTabSelection;

        for (indices[0..i]) |previous| {
            if (previous == idx) return error.InvalidTabSelection;
        }
    }

    const alloc = self.app.core_app.alloc;

    // The first tree is borrowed. Subsequent trees are owned here.
    var merged = self.tab_trees[indices[0]];
    var owns_merged = false;

    errdefer {
        if (owns_merged) merged.deinit();
    }

    const layout: SplitTree(Surface).Split.Layout, const insert_first = switch (direction) {
        .left => .{ .horizontal, true },
        .right => .{ .horizontal, false },
        .up => .{ .vertical, true },
        .down => .{ .vertical, false },
    };

    // Split at the root so panes keep the order of the selected tabs.
    for (indices[1..]) |idx| {
        const insert = &self.tab_trees[idx];
        // A split's ratio is the share of its left or top side.
        const kept: f16 = @floatFromInt(panesAlong(&merged, .root, layout));
        const added: f16 = @floatFromInt(panesAlong(insert, .root, layout));
        const next = try merged.split(
            alloc,
            .root,
            direction,
            (if (insert_first) added else kept) / (kept + added),
            insert,
        );

        if (owns_merged) merged.deinit();

        merged = next;
        owns_merged = true;
    }

    return merged;
}

/// Merge selected tabs while preserving their existing split trees.
pub fn mergeTabs(
    self: *Window,
    indices: []const usize,
    direction: SplitTree(Surface).Split.Direction,
) !bool {
    if (indices.len < 2 or self.closing) return false;

    var selected: [MAX_TABS]bool = @splat(false);

    for (indices) |idx| {
        if (idx >= self.tab_count or selected[idx]) return false;
        selected[idx] = true;
    }
    // Merging moves panes between tabs without an undo step.
    self.app.clearUndo();

    const anchor_idx = indices[0];
    const anchor_surface = self.tab_active_surface[anchor_idx];
    const anchor_label = self.tab_labels[anchor_idx];

    // Build the replacement before releasing any original tree.
    const merged = try self.buildMergedTabTree(indices, direction);

    // Keep ownership of all original trees until the new tab list
    // has been published.
    var old_trees: [MAX_TABS]SplitTree(Surface) = undefined;

    for (indices, 0..) |idx, i| {
        old_trees[i] = self.tab_trees[idx];
    }

    const old_count = self.tab_count;
    var write: usize = 0;
    var new_anchor_idx: usize = 0;

    // Compact the tab arrays, preserving the order of unselected tabs.
    for (0..old_count) |read| {
        if (selected[read]) {
            if (read == anchor_idx) {
                new_anchor_idx = write;
                self.tab_trees[write] = merged;
                self.tab_active_surface[write] = anchor_surface;
                self.tab_labels[write] = anchor_label;
                write += 1;
            }
            continue;
        }

        if (write != read) {
            self.tab_trees[write] = self.tab_trees[read];
            self.tab_active_surface[write] = self.tab_active_surface[read];
            self.tab_labels[write] = self.tab_labels[read];
        }

        write += 1;
    }

    // Publish the new tab list before releasing old references.
    self.tab_count = write;
    self.active_tab = new_anchor_idx;

    for (old_trees[0..indices.len]) |*tree| {
        tree.deinit();
    }

    self.refreshTabTitle(new_anchor_idx);
    self.selectTabIndex(new_anchor_idx);
    self.updateTabBarVisibility();
    self.app.requestPaletteRefresh();

    return true;
}

test "merging tabs keeps every pane, the tab order and the split sizes inside each tab" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const Tree = SplitTree(Surface);
    const class = std.unicode.utf8ToUtf16LeStringLiteral("STATIC");
    const title = std.unicode.utf8ToUtf16LeStringLiteral("");
    // Hidden test-owned HWNDs only: no foreground activation or global input.
    const parent = w32.CreateWindowExW(0, class, title, 0, 0, 0, 900, 600, null, null, null, null) orelse return error.Win32Error;
    defer _ = w32.DestroyWindow(parent);

    var core: @import("../../App.zig") = undefined;
    try core.init(alloc);
    defer core.deinit();
    var app: App = .{
        .core_app = &core,
        .hinstance = w32.GetModuleHandleW(null) orelse return error.Win32Error,
        .config = try @import("../../config.zig").Config.default(alloc),
    };
    defer app.config.deinit();
    app.config.@"window-show-tab-bar" = .never;
    var window: Window = .{ .app = &app, .hwnd = parent };
    defer for (window.tab_trees[0..window.tab_count]) |*tree| tree.deinit();

    // Four tabs: A, B above C, D and E.
    var panes: [5]*Surface = undefined;
    for (&panes, 0..) |*pane, i| {
        const child = w32.CreateWindowExW(0, class, title, w32.WS_CHILD, 0, 0, 120, 80, parent, null, null, null) orelse return error.Win32Error;
        pane.* = try alloc.create(Surface);
        pane.*.* = .{ .app = &app, .hwnd = child, .parent_window = &window };
        var leaf = Tree.init(alloc, pane.*) catch |err| {
            alloc.destroy(pane.*);
            return err;
        };
        if (i == 2) {
            defer leaf.deinit();
            const tree = &window.tab_trees[1];
            const split = try tree.split(alloc, .root, .down, 0.75, &leaf);
            tree.deinit();
            tree.* = split;
            continue;
        }
        window.tab_trees[window.tab_count] = leaf;
        window.tab_active_surface[window.tab_count] = pane.*;
        window.tab_labels[window.tab_count] = .{ .id = 100 + i };
        window.tab_count += 1;
    }
    const a, const b, const c, const d, const e = panes;
    window.tab_labels[2].color = 0x123456;
    _ = w32.ShowWindow(a.hwnd.?, w32.SW_SHOW);
    window.displayed_tab = a.hwnd;

    const Probe = struct {
        fn rect(pane: *const Surface) !w32.RECT {
            var result: w32.RECT = undefined;
            if (w32.GetWindowRect(pane.hwnd.?, &result) == 0) return error.Win32Error;
            return result;
        }
        fn shown(pane: *const Surface) bool {
            return w32.GetWindowLongW(pane.hwnd.?, w32.GWL_STYLE) & w32.WS_VISIBLE_STYLE != 0;
        }
    };

    // Rejected selections leave the tabs as they were.
    try testing.expect(!try window.mergeTabs(&.{1}, .right));
    try testing.expect(!try window.mergeTabs(&.{ 1, 1 }, .right));
    try testing.expect(!try window.mergeTabs(&.{ 1, 4 }, .right));
    try testing.expectEqual(@as(usize, 4), window.tab_count);

    // Merge D, B above C, and E while the unselected tab A is on screen. The
    // first index stays as the tab, and the panes follow the given order.
    try testing.expect(try window.mergeTabs(&.{ 2, 1, 3 }, .right));
    try testing.expectEqual(@as(usize, 2), window.tab_count);
    try testing.expectEqual(@as(usize, 1), window.active_tab);
    try testing.expectEqual(a, window.tab_active_surface[0]);
    try testing.expectEqual(d, window.tab_active_surface[1]);
    try testing.expectEqual(@as(u64, 100), window.tab_labels[0].id);
    try testing.expectEqual(@as(u64, 103), window.tab_labels[1].id);
    try testing.expectEqual(@as(?u32, 0x123456), window.tab_labels[1].color);
    for (panes) |pane| try testing.expectEqual(@as(u32, 1), pane.ref_count);

    // No renderer presents a frame here, so the reveal waits for input.
    try testing.expectEqual(d.hwnd, window.pending_tab_reveal);
    window.revealBeforeInput(d.hwnd.?);
    try testing.expect(window.pending_tab_reveal == null);
    try testing.expect(!Probe.shown(a));
    for (panes[1..]) |pane| try testing.expect(Probe.shown(pane));

    var area: w32.RECT = undefined;
    try testing.expect(w32.GetClientRect(parent, &area) != 0);
    const third = @divTrunc(area.right, 3);
    const rd = try Probe.rect(d);
    const rb = try Probe.rect(b);
    const rc = try Probe.rect(c);
    const re = try Probe.rect(e);
    try testing.expect(rd.right <= rb.left and rb.right <= re.left);
    try testing.expectEqual(rb.left, rc.left);
    try testing.expect(rb.bottom <= rc.top);
    // Three tabs take a third each, less the dividers.
    for ([_]w32.RECT{ rd, rb, rc, re }) |r| try testing.expect(@abs(r.right - r.left - third) <= 8);
    // B keeps its three quarters of the tab it came from.
    const upper = rb.bottom - rb.top;
    const lower = rc.bottom - rc.top;
    try testing.expect(@abs(upper - 3 * lower) <= 16);

    // Merge the result above A. The displayed tab is the one that stays.
    try testing.expect(try window.mergeTabs(&.{ 1, 0 }, .down));
    try testing.expectEqual(@as(usize, 1), window.tab_count);
    try testing.expectEqual(@as(usize, 0), window.active_tab);
    try testing.expectEqual(d, window.tab_active_surface[0]);
    try testing.expectEqual(@as(u64, 103), window.tab_labels[0].id);
    try testing.expect(window.pending_tab_reveal == null);
    for (panes) |pane| {
        try testing.expectEqual(@as(u32, 1), pane.ref_count);
        try testing.expect(Probe.shown(pane));
    }
    const ra = try Probe.rect(a);
    const top = try Probe.rect(d);
    try testing.expect(top.bottom <= ra.top);
    try testing.expect(@abs((ra.bottom - ra.top) - (top.bottom - top.top)) <= 8);
    try testing.expect(@abs((ra.right - ra.left) - area.right) <= 2);
}

/// Create a new split in the active tab.
pub fn newSplit(self: *Window, direction: SplitTree(Surface).Split.Direction) !void {
    if (self.tab_count == 0) return;
    const alloc = self.app.core_app.alloc;
    const tab = self.active_tab;

    const active_surface = self.tab_active_surface[tab];
    const handle = self.findHandle(tab, active_surface) orelse return;

    // Create new surface.
    const new_surface = try alloc.create(Surface);
    errdefer {
        new_surface.deinit();
        if (!new_surface.leaked) alloc.destroy(new_surface);
    }
    try new_surface.init(self.app, self, .split);

    // Create a single-node tree for the new surface.
    var insert_tree = try SplitTree(Surface).init(alloc, new_surface);
    defer insert_tree.deinit();

    // Split the current tree at the active surface.
    const new_tree = try self.tab_trees[tab].split(
        alloc,
        handle,
        direction,
        @as(f16, 0.5),
        &insert_tree,
    );

    // Replace old tree. It goes to the undo step.
    const old_tree = self.tab_trees[tab];
    self.tab_trees[tab] = new_tree;

    // Focus the new surface.
    self.tab_active_surface[tab] = new_surface;
    self.refreshTabTitle(tab);

    self.layoutSplits();
    if (new_surface.hwnd) |h| _ = w32.SetFocus(h);
    self.app.recordUndo(.{ .tree = .{ .tab_id = self.tab_labels[tab].id, .tree = old_tree, .focus = active_surface } });
}

/// Transfer the live pane to an edge of the destination pane.
pub fn movePane(source: *Surface, target: *Surface, direction: SplitTree(Surface).Split.Direction) !bool {
    const from = source.parent_window;
    const to = target.parent_window;
    if (source == target or from.closing or to.closing or from.is_quick_terminal or to.is_quick_terminal or
        !source.core_surface_ready or !target.core_surface_ready or
        source.core_surface.child_exited or target.core_surface.child_exited) return false;
    // A pane that is delivering an input event, such as one with a paste
    // prompt open, cannot leave its tab: closing the emptied tab would wait
    // for the event.
    if (source.input_event_depth > 0) return false;
    return transferPane(source, target, direction);
}

/// Move a pane that movePane accepted, and record the undo step that moves
/// it back.
fn transferPane(source: *Surface, target: *Surface, direction: SplitTree(Surface).Split.Direction) !bool {
    const from = source.parent_window;
    const to = target.parent_window;
    const src_idx = from.findTabIndex(source) orelse return false;
    const dst_idx = to.findTabIndex(target) orelse return false;
    const src = &from.tab_trees[src_idx];
    const dst = &to.tab_trees[dst_idx];
    const alloc = from.app.core_app.alloc;

    // Construct both replacement trees before disturbing either session.
    // Each tree holds its own references to the existing live surfaces.
    var leaf = try SplitTree(Surface).init(alloc, source);
    defer leaf.deinit();
    var remaining = try src.remove(alloc, src.locate(source) orelse return false);
    defer remaining.deinit();
    const base = if (src == dst) &remaining else dst;
    const at = base.locate(target) orelse return false;
    var inserted = try base.split(alloc, at, direction, 0.5, &leaf);
    errdefer inserted.deinit();
    if (from != to) try source.reparentNativeWindows(to.hwnd orelse return error.Win32Error);

    // One undo step holds the trees of both sides from before the move. The
    // source side is recorded first: undo then restores the destination
    // before it gives the pane back to the source window.
    const app = from.app;
    app.beginUndoStep();
    defer app.endUndoStep();
    const dst_id = to.tab_labels[dst_idx].id;
    const dst_old = dst.*;
    const dst_focus = to.tab_active_surface[dst_idx];
    dst.* = inserted;
    source.parent_window = to;
    if (src != dst) {
        // A moved visible HWND must no longer identify the displayed source tab.
        if (from.displayed_tab == source.hwnd) from.displayed_tab = null;
        if (from.pending_tab_reveal == source.hwnd) from.cancelPendingTabReveal(null);
        if (source.hwnd) |hwnd| _ = w32.ShowWindow(hwnd, w32.SW_HIDE);
        if (remaining.isEmpty()) {
            // The source tab leaves with its tree, which still names the
            // moved pane, so that undo can put the tab or its window back.
            _ = from.closeTabByIndex(src_idx);
        } else {
            const src_old = src.*;
            const src_id = from.tab_labels[src_idx].id;
            const src_focus = from.tab_active_surface[src_idx];
            src.* = remaining;
            remaining = .empty;
            if (from.tab_active_surface[src_idx] == source) {
                var it = src.iterator();
                from.tab_active_surface[src_idx] = it.next().?.view;
            }
            // An inactive pane may have supplied the tab's bell indicator.
            from.refreshTabTitle(src_idx);
            from.layoutSplits();
            app.recordUndo(.{ .tree = .{ .tab_id = src_id, .tree = src_old, .focus = src_focus } });
        }
    }
    app.recordUndo(.{ .tree = .{ .tab_id = dst_id, .tree = dst_old, .focus = dst_focus } });

    if (from != to) to.refreshOpacity();
    if (to.hwnd) |hwnd| _ = w32.SetForegroundWindow(hwnd);
    // Removing an empty tab may have shifted the destination index.
    to.focusPane(to.findTabIndex(target).?, source);
    to.app.requestPaletteRefresh();
    return true;
}

/// Navigate to a split in the given direction.
pub fn gotoSplit(self: *Window, goto_target: apprt.action.GotoSplit) void {
    if (self.tab_count == 0) return;
    const alloc = self.app.core_app.alloc;
    const tab = self.active_tab;
    const tree = &self.tab_trees[tab];

    const active_surface = self.tab_active_surface[tab];
    const handle = self.findHandle(tab, active_surface) orelse return;

    const target: SplitTree(Surface).Goto = switch (goto_target) {
        .previous => .previous,
        .next => .next,
        .up => .{ .spatial = .up },
        .down => .{ .spatial = .down },
        .left => .{ .spatial = .left },
        .right => .{ .spatial = .right },
    };

    const dest_handle = (tree.goto(alloc, handle, target) catch return) orelse return;

    switch (tree.nodes[dest_handle.idx()]) {
        .leaf => |surface| {
            self.tab_active_surface[tab] = surface;
            self.refreshTabTitle(tab);
            if (tree.zoomed != null) {
                tree.zoom(if (self.app.config.@"split-preserve-zoom".navigation) dest_handle else null);
                self.layoutSplits();
            }
            if (surface.hwnd) |h| _ = w32.SetFocus(h);
        },
        .split => {},
    }
}

/// Resize the nearest split in the given direction by the given pixel amount.
pub fn resizeSplit(self: *Window, rs: apprt.action.ResizeSplit) void {
    if (self.tab_count == 0) return;
    const alloc = self.app.core_app.alloc;
    const tab = self.active_tab;
    const tree = &self.tab_trees[tab];

    const active_surface = self.tab_active_surface[tab];
    const handle = self.findHandle(tab, active_surface) orelse return;

    const layout: SplitTree(Surface).Split.Layout = switch (rs.direction) {
        .left, .right => .horizontal,
        .up, .down => .vertical,
    };

    const rect = self.surfaceRect();
    const dimension: f32 = switch (layout) {
        .horizontal => @floatFromInt(@max(rect.right - rect.left, 1)),
        .vertical => @floatFromInt(@max(rect.bottom - rect.top, 1)),
    };
    const sign: f32 = switch (rs.direction) {
        .left, .up => -1.0,
        .right, .down => 1.0,
    };
    const delta: f16 = @floatCast(sign * @as(f32, @floatFromInt(rs.amount)) / dimension);

    const new_tree = tree.resize(alloc, handle, layout, delta) catch return;
    var old_tree = self.tab_trees[tab];
    old_tree.deinit();
    self.tab_trees[tab] = new_tree;
    self.layoutSplits();
}

/// Equalize all splits in the active tab.
pub fn equalizeSplits(self: *Window) void {
    if (self.tab_count == 0) return;
    const alloc = self.app.core_app.alloc;
    const tab = self.active_tab;

    const new_tree = self.tab_trees[tab].equalize(alloc) catch return;
    var old_tree = self.tab_trees[tab];
    old_tree.deinit();
    self.tab_trees[tab] = new_tree;
    self.layoutSplits();
}

/// Toggle zoom on the active split surface.
pub fn toggleSplitZoom(self: *Window) void {
    if (self.tab_count == 0) return;
    const tab = self.active_tab;
    var tree = &self.tab_trees[tab];

    if (!tree.isSplit()) return;

    const active_surface = self.tab_active_surface[tab];
    const handle = self.findHandle(tab, active_surface) orelse return;

    if (tree.zoomed) |z| {
        if (z == handle) {
            tree.zoom(null);
        } else {
            tree.zoom(handle);
        }
    } else {
        tree.zoom(handle);
    }
    self.layoutSplits();
}

/// Navigate to a tab by GotoTab target (previous, next, last, or index).
pub fn selectTab(self: *Window, target: apprt.action.GotoTab) bool {
    if (self.tab_count <= 1) return false;
    const idx = gotoTabIndex(target, self.active_tab, self.tab_count) orelse return false;
    self.selectTabIndex(idx);
    self.invalidateTabBar();
    return true;
}

/// The tab index a GotoTab target selects, or null if it selects none.
/// Numbers are 1-based like `goto_tab:N`; a number past the last tab
/// selects the last tab and 0 selects nothing, matching GTK.
fn gotoTabIndex(target: apprt.action.GotoTab, active: usize, count: usize) ?usize {
    if (count == 0) return null;
    return switch (target) {
        .previous => if (active > 0) active - 1 else count - 1,
        .next => if (active + 1 < count) active + 1 else 0,
        .last => count - 1,
        _ => blk: {
            // GotoTab carries a c_int; reject 0 and unknown negative values
            // before casting so the @intCast cannot panic.
            const raw = @backingInt(target);
            if (raw <= 0) break :blk null;
            const n: usize = @intCast(raw);
            break :blk @min(n - 1, count - 1);
        },
    };
}

test "gotoTabIndex treats goto_tab numbers as 1-based" {
    const testing = std.testing;
    // Three tabs with the last one active, as in issue #49.
    try testing.expectEqual(@as(?usize, 0), gotoTabIndex(@fromBackingInt(1), 2, 3));
    try testing.expectEqual(@as(?usize, 2), gotoTabIndex(@fromBackingInt(3), 0, 3));
    try testing.expectEqual(@as(?usize, 2), gotoTabIndex(@fromBackingInt(9), 0, 3));
    try testing.expectEqual(@as(?usize, null), gotoTabIndex(@fromBackingInt(0), 2, 3));
}

/// Move the active tab by a relative offset, wrapping cyclically.
pub fn moveTab(self: *Window, amount: isize) void {
    if (self.tab_count <= 1) return;
    const n: isize = @intCast(self.active_tab);
    const count: isize = @intCast(self.tab_count);
    const new_index: usize = @intCast(@mod(n + amount, count));
    if (new_index == self.active_tab) return;
    self.cancelTabRename();

    // Swap all tab state between active_tab and new_index.
    std.mem.swap(SplitTree(Surface), &self.tab_trees[self.active_tab], &self.tab_trees[new_index]);
    std.mem.swap(*Surface, &self.tab_active_surface[self.active_tab], &self.tab_active_surface[new_index]);
    std.mem.swap(TabLabel, &self.tab_labels[self.active_tab], &self.tab_labels[new_index]);
    self.active_tab = new_index;
    self.invalidateTabBar();
}

/// Move the tab containing `surface`, including all of its splits, into a new
/// native window without restarting any child processes.
pub fn moveTabToNewWindow(self: *Window, surface: *Surface) !bool {
    if (self.is_quick_terminal or self.tab_count <= 1) return false;
    const tab_idx = self.findTabIndex(surface) orelse return false;
    // Detaching moves a tab between windows without an undo step, and a
    // pane that a step holds for this tab would stay a child of this window.
    self.app.clearUndo();

    const alloc = self.app.core_app.alloc;
    const destination = try alloc.create(Window);
    destination.init(self.app, .{ .opacity_mode = self.opacity_mode }) catch |err| {
        alloc.destroy(destination);
        return err;
    };
    errdefer {
        destination.deinit();
        alloc.destroy(destination);
    }

    try self.app.windows.append(alloc, destination);
    var tracked = true;
    errdefer if (tracked) {
        for (self.app.windows.items, 0..) |window, i| {
            if (window == destination) {
                _ = self.app.windows.orderedRemove(i);
                break;
            }
        }
    };

    const destination_hwnd = destination.hwnd orelse return error.Win32Error;
    var moved_tree = self.tab_trees[tab_idx];

    // Move child HWNDs and owned popups before mutating either tab array.
    try reparentTabWindows(&moved_tree, self.hwnd.?, destination_hwnd);

    const moved_active = self.tab_active_surface[tab_idx];
    const moved_label = self.tab_labels[tab_idx];

    var i = tab_idx;
    while (i + 1 < self.tab_count) : (i += 1) {
        self.tab_trees[i] = self.tab_trees[i + 1];
        self.tab_active_surface[i] = self.tab_active_surface[i + 1];
        self.tab_labels[i] = self.tab_labels[i + 1];
    }
    self.tab_count -= 1;
    if (self.active_tab > tab_idx) {
        self.active_tab -= 1;
    } else if (self.active_tab >= self.tab_count) {
        self.active_tab = self.tab_count - 1;
    }

    destination.tab_trees[0] = moved_tree;
    destination.tab_active_surface[0] = moved_active;
    destination.tab_labels[0] = moved_label;
    destination.tab_count = 1;
    destination.active_tab = 0;

    var it = destination.tab_trees[0].iterator();
    while (it.next()) |entry| entry.view.parent_window = destination;
    destination.refreshOpacity();

    self.selectTabIndex(self.active_tab);
    self.updateTabBarVisibility();
    self.invalidateTabBar();

    destination.updateTabBarVisibility();
    destination.updateWindowTitle();
    destination.showNewWindow(destination_hwnd);
    _ = w32.UpdateWindow(destination_hwnd);
    destination.layoutSplits();
    if (moved_active.hwnd) |h| _ = w32.SetFocus(h);

    tracked = false;
    return true;
}

fn reparentTabWindows(tree: *const SplitTree(Surface), source: w32.HWND, destination: w32.HWND) !void {
    var moved: usize = 0;
    var it = tree.iterator();
    while (it.next()) |entry| {
        entry.view.reparentNativeWindows(destination) catch |err| {
            var rollback = tree.iterator();
            for (0..moved) |_| {
                rollback.next().?.view.reparentNativeWindows(source) catch |rollback_err| {
                    log.err("tab window transfer rollback failed: {}", .{rollback_err});
                };
            }
            return err;
        };
        moved += 1;
    }
}

test "detached tab rolls back child and popup transfers" {
    const testing = std.testing;
    const class = std.unicode.utf8ToUtf16LeStringLiteral("STATIC");
    const empty = std.unicode.utf8ToUtf16LeStringLiteral("");
    const source = w32.CreateWindowExW(0, class, empty, 0, 0, 0, 1, 1, null, null, null, null) orelse return error.Win32Error;
    defer _ = w32.DestroyWindow(source);
    const destination = w32.CreateWindowExW(0, class, empty, 0, 0, 0, 1, 1, null, null, null, null) orelse return error.Win32Error;
    defer _ = w32.DestroyWindow(destination);

    const first = try testing.allocator.create(Surface);
    defer testing.allocator.destroy(first);
    const second = try testing.allocator.create(Surface);
    defer testing.allocator.destroy(second);
    for ([_]*Surface{ first, second }) |surface| {
        surface.* = .{ .app = undefined };
        surface.hwnd = w32.CreateWindowExW(0, class, empty, w32.WS_CHILD, 0, 0, 1, 1, source, null, null, null) orelse return error.Win32Error;
        surface.search_hwnd = w32.CreateWindowExW(0, class, empty, w32.WS_POPUP, 0, 0, 1, 1, source, null, null, null) orelse return error.Win32Error;
    }
    // Fail after moving the first complete surface and the second surface's
    // child/search popup, exercising both levels of transaction rollback.
    second.palette_hwnd = @ptrFromInt(1);
    const nodes = [_]SplitTree(Surface).Node{
        .{ .split = .{ .layout = .horizontal, .ratio = 0.5, .left = @fromBackingInt(1), .right = @fromBackingInt(2) } },
        .{ .leaf = first },
        .{ .leaf = second },
    };
    const tree: SplitTree(Surface) = .{ .arena = undefined, .nodes = &nodes, .zoomed = null };
    try testing.expectError(error.Win32Error, reparentTabWindows(&tree, source, destination));
    for ([_]*Surface{ first, second }) |surface| {
        try testing.expectEqual(@as(?w32.HWND, source), w32.GetParent(surface.hwnd.?));
        try testing.expectEqual(@as(isize, @bitCast(@intFromPtr(source))), w32.GetWindowLongPtrW(surface.search_hwnd.?, w32.GWLP_HWNDPARENT));
    }

    second.palette_hwnd = null;
    try reparentTabWindows(&tree, source, destination);
    for ([_]*Surface{ first, second }) |surface| {
        try testing.expectEqual(@as(?w32.HWND, destination), w32.GetParent(surface.hwnd.?));
        try testing.expectEqual(@as(isize, @bitCast(@intFromPtr(destination))), w32.GetWindowLongPtrW(surface.search_hwnd.?, w32.GWLP_HWNDPARENT));
    }
}

/// One reversible change to the windows, tabs and splits (see Undo.zig). An
/// operation that holds a tree holds a reference to each of its panes, which
/// keeps a closed pane and its process alive until the step expires.
pub const UndoOp = union(enum) {
    /// Swap the split tree of a tab with the held one.
    tree: struct { tab_id: u64, tree: SplitTree(Surface), focus: ?*Surface },
    /// Put a removed tab back. `select` is false for a tab that was closed
    /// together with others while another tab stayed selected: undo then
    /// leaves the selection where it is.
    tab_insert: struct { window: *Window, index: usize, tree: SplitTree(Surface), active: *Surface, label: TabLabel, select: bool = true },
    /// Remove a tab and keep it.
    tab_remove: struct { tab_id: u64, select: bool = true },
    /// Show a window that was closed and kept.
    window_show: *Window,
    /// Hide a window and keep it.
    window_hide: *Window,
};

/// Release what an operation holds. A pane that no other tree references is
/// destroyed, and so is a kept window.
pub fn dropUndoOp(app: *App, op: UndoOp) void {
    _ = app;
    switch (op) {
        .tree => |held| {
            var tree = held.tree;
            tree.deinit();
        },
        .tab_insert => |held| {
            var tree = held.tree;
            tree.deinit();
        },
        .tab_remove, .window_hide => {},
        .window_show => |window| window.destroyKept(),
    }
}

/// Whether the target of an operation still exists.
pub fn validUndoOp(app: *App, op: *const UndoOp) bool {
    return switch (op.*) {
        .tree => |*held| tabById(app, held.tab_id) != null,
        .tab_insert => |*held| !held.window.closing and held.window.tab_count < MAX_TABS and
            (std.mem.indexOfScalar(*Window, app.windows.items, held.window) != null or
                std.mem.indexOfScalar(*Window, app.closed_windows.items, held.window) != null or
                (if (app.quick_terminal) |qt| qt.window == held.window else false)),
        .tab_remove => |held| valid: {
            const target = tabById(app, held.tab_id) orelse break :valid false;
            // Removing the only tab hides the window instead.
            if (target.window.tab_count > 1) break :valid true;
            break :valid validUndoOp(app, &.{ .window_hide = target.window });
        },
        .window_show => |window| std.mem.indexOfScalar(*Window, app.closed_windows.items, window) != null,
        .window_hide => |window| !window.closing and !window.is_quick_terminal and
            std.mem.indexOfScalar(*Window, app.windows.items, window) != null and
            app.keepsRunningWithout(window),
    };
}

/// Apply an operation and return its inverse. Takes ownership of `op`. The
/// caller hides the panes that left every tab and lays the windows out
/// (App.undoSweep) once the whole step is applied.
pub fn applyUndoOp(app: *App, op: UndoOp) ?UndoOp {
    switch (op) {
        .tree => |held| {
            const target = tabById(app, held.tab_id) orelse {
                dropUndoOp(app, op);
                return null;
            };
            const window = target.window;
            const idx = target.index;
            window.adoptPanes(&held.tree) catch |err| {
                log.err("could not restore a split: {}", .{err});
                dropUndoOp(app, op);
                return null;
            };
            window.cancelTabRename();
            const replaced = window.tab_trees[idx];
            const replaced_focus = window.tab_active_surface[idx];
            window.tab_trees[idx] = held.tree;
            var first = held.tree.iterator();
            const focus = held.focus orelse first.next().?.view;
            window.tab_active_surface[idx] = focus;
            if (idx == window.active_tab) {
                // The pane that displays the tab, or that it waits for, can
                // have left it.
                window.cancelPendingTabReveal(idx);
                window.displayed_tab = focus.hwnd;
            }
            window.refreshTabTitle(idx);
            if (idx == window.active_tab and !window.tab_overview.active) {
                if (focus.hwnd) |h| _ = w32.SetFocus(h);
            }
            window.invalidateTabBar();
            return .{ .tree = .{ .tab_id = held.tab_id, .tree = replaced, .focus = replaced_focus } };
        },
        .tab_insert => |held| {
            const window = held.window;
            window.adoptPanes(&held.tree) catch |err| {
                log.err("could not restore a tab: {}", .{err});
                dropUndoOp(app, op);
                return null;
            };
            window.cancelTabRename();
            const pos = @min(held.index, window.tab_count);
            var i: usize = window.tab_count;
            while (i > pos) : (i -= 1) {
                window.tab_trees[i] = window.tab_trees[i - 1];
                window.tab_active_surface[i] = window.tab_active_surface[i - 1];
                window.tab_labels[i] = window.tab_labels[i - 1];
            }
            window.tab_trees[pos] = held.tree;
            window.tab_active_surface[pos] = held.active;
            window.tab_labels[pos] = held.label;
            window.tab_count += 1;
            if (window.active_tab >= pos) window.active_tab += 1;
            window.tab_bar_visible = window.shouldShowTabBar();
            if (held.select) window.selectTabIndex(pos);
            window.updateTabBarVisibility();
            window.invalidateTabBar();
            return .{ .tab_remove = .{ .tab_id = held.label.id, .select = held.select } };
        },
        .tab_remove => |held| {
            const target = tabById(app, held.tab_id) orelse return null;
            const window = target.window;
            if (window.tab_count == 1) return applyUndoOp(app, .{ .window_hide = window });
            const removed = window.takeTab(target.index);
            return .{ .tab_insert = .{
                .window = window,
                .index = target.index,
                .tree = removed.tree,
                .active = removed.active,
                .label = removed.label,
                .select = held.select,
            } };
        },
        .window_show => |window| {
            if (!window.kept) return null;
            if (!window.unkeep()) {
                // Nothing holds the hidden window any more.
                window.destroyKept();
                return null;
            }
            return .{ .window_hide = window };
        },
        .window_hide => |window| {
            if (!window.keep()) return null;
            return .{ .window_show = window };
        },
    }
}

/// Close this window by hiding it and recording an undo step, which keeps
/// its tabs and their processes until the step expires. Returns false when
/// the close must happen for real instead: undo is off, or GhostWin quits
/// with this window, so nothing could restore it.
pub fn keepForUndo(self: *Window) bool {
    const app = self.app;
    if (self.kept or self.closing or self.is_quick_terminal or self.tab_count == 0) return false;
    if (app.config.@"undo-timeout".asMilliseconds() == 0) return false;
    if (!app.keepsRunningWithout(self)) return false;
    if (!self.keep()) return false;
    // Destroys this window when the step cannot be stored.
    app.recordUndo(.{ .window_show = self });
    return true;
}

/// Hide the window and move it from the App's windows to its closed windows.
fn keep(self: *Window) bool {
    const app = self.app;
    const index = std.mem.indexOfScalar(*Window, app.windows.items, self) orelse return false;
    app.closed_windows.append(app.core_app.alloc, self) catch return false;
    _ = app.windows.orderedRemove(index);
    self.kept = true;
    self.kept_index = index;
    self.close_deferred = false;
    self.cancelTabRename();
    self.tab_overview.hide(false);
    self.setActiveTabVisible(false);
    if (self.hwnd) |hwnd| _ = w32.ShowWindow(hwnd, w32.SW_HIDE);
    // As when the last window is destroyed (see onDestroy).
    if (app.windows.items.len == 0 and app.quick_terminal == null) app.startQuitTimer();
    return true;
}

/// Show a kept window again at its old place among the App's windows.
fn unkeep(self: *Window) bool {
    const app = self.app;
    const index = @min(self.kept_index, app.windows.items.len);
    app.windows.insert(app.core_app.alloc, index, self) catch return false;
    for (app.closed_windows.items, 0..) |window, i| {
        if (window == self) {
            _ = app.closed_windows.orderedRemove(i);
            break;
        }
    }
    self.kept = false;
    app.stopQuitTimer();
    // A pane can have moved to another window and back while this one was
    // hidden.
    for (self.tab_trees[0..self.tab_count]) |*tree| {
        self.adoptPanes(tree) catch |err| log.err("could not restore a window pane: {}", .{err});
    }
    if (self.hwnd) |hwnd| {
        _ = w32.ShowWindow(hwnd, w32.SW_SHOW);
        _ = w32.SetForegroundWindow(hwnd);
    }
    self.setActiveTabVisible(self.isVisible());
    if (self.tab_count > 0) self.selectTabIndex(self.active_tab);
    return true;
}

/// Make every pane of `tree` a child of this window.
fn adoptPanes(self: *Window, tree: *const SplitTree(Surface)) !void {
    const hwnd = self.hwnd orelse return error.Win32Error;
    var it = tree.iterator();
    while (it.next()) |entry| {
        if (entry.view.parent_window == self) continue;
        try entry.view.reparentNativeWindows(hwnd);
        entry.view.parent_window = self;
    }
}

/// Destroy a window that was kept for undo.
fn destroyKept(self: *Window) void {
    const app = self.app;
    // Closing drops the other steps of this window, which can end here again.
    if (self.closing) return;
    self.closing = true;
    for (app.closed_windows.items, 0..) |window, i| {
        if (window == self) {
            _ = app.closed_windows.orderedRemove(i);
            break;
        }
    }
    self.close();
}

pub const TabLabel = struct {
    caption: Caption = .{},
    color: ?u32 = null,
    id: u64 = 0,
};

pub const Caption = struct {
    text: [256:0]u16 = @splat(0),
    overridden: bool = false,

    pub fn slice(self: *const Caption) [:0]const u16 {
        return std.mem.sliceTo(&self.text, 0);
    }

    fn set(self: *Caption, utf8: []const u8) void {
        const view = std.unicode.Utf8View.init(utf8) catch {
            self.text[0] = 0;
            return;
        };
        var it = view.iterator();
        var len: usize = 0;
        while (it.nextCodepointSlice()) |cp| {
            const units: usize = if (cp.len == 4) 2 else 1;
            if (len + units >= self.text.len) break;
            len += std.unicode.utf8ToUtf16Le(self.text[len..], cp) catch unreachable;
        }
        self.text[len] = 0;
    }
};

/// A background split can alert the user through its tab even when another
/// split supplies the tab caption. Overrides and copied titles stay verbatim.
pub fn displayCaption(self: *const Window, idx: usize, caption: *const Caption, buf: *[260]u16) [:0]const u16 {
    const plain = caption.slice();
    var panes = self.tab_trees[idx].iterator();
    while (panes.next()) |pane| {
        if (!pane.view.bell.title_visible) continue;
        const prefix = std.unicode.utf8ToUtf16LeStringLiteral("🔔 ");
        @memcpy(buf[0..prefix.len], prefix);
        @memcpy(buf[prefix.len..][0..plain.len], plain);
        const end = prefix.len + plain.len;
        buf[end] = 0;
        return buf[0..end :0];
    }
    return plain;
}

pub fn requestBellAttention(self: *Window) void {
    // The quick terminal is a tool window without a taskbar button.
    const target = owner: {
        if (self.is_quick_terminal) for (self.app.windows.items) |window| {
            if (!window.closing and window.hwnd != null and !window.is_quick_terminal) break :owner window;
        };
        break :owner self;
    };
    const hwnd = target.hwnd orelse return;
    if (target.bell_attention) return;
    var foreground_pid: u32 = 0;
    if (w32.GetForegroundWindow()) |fg| _ = w32.GetWindowThreadProcessId(fg, &foreground_pid);
    if (foreground_pid == std.os.windows.GetCurrentProcessId()) return;
    target.bell_attention = true;
    flashTaskbar(hwnd, w32.FLASHW_TRAY | w32.FLASHW_TIMERNOFG);
}

fn flashTaskbar(hwnd: w32.HWND, flags: u32) void {
    var flash: w32.FLASHWINFO = .{
        .cbSize = @sizeOf(w32.FLASHWINFO),
        .hwnd = hwnd,
        .dwFlags = flags,
        .uCount = 0,
        .dwTimeout = 0,
    };
    _ = w32.FlashWindowEx(&flash);
}

pub fn surfaceBellChanged(self: *Window, surface: *Surface) void {
    const idx = self.findTabIndex(surface) orelse return;
    if (idx == self.active_tab) self.updateWindowTitle();
    self.invalidateTabBar();
}

fn updateWindowTitle(self: *Window) void {
    const hwnd = self.hwnd orelse return;
    if (self.tab_count == 0) return;
    const caption = if (self.window_title_override.text[0] == 0)
        &self.tab_labels[self.active_tab].caption
    else
        &self.window_title_override;
    var buf: [260]u16 = undefined;
    _ = w32.SetWindowTextW(hwnd, self.displayCaption(self.active_tab, caption, &buf).ptr);
}

pub fn setWindowTitle(self: *Window, title: []const u8) void {
    self.window_title_override.set(title);
    self.updateWindowTitle();
}

pub fn setTabTitle(self: *Window, idx: usize, title: []const u8) void {
    const caption = &self.tab_labels[idx].caption;
    caption.overridden = title.len != 0;
    if (caption.overridden) caption.set(title);
    self.refreshTabTitle(idx);
}

fn refreshTabTitle(self: *Window, idx: usize) void {
    const caption = &self.tab_labels[idx].caption;
    if (!caption.overridden) caption.set(self.tab_active_surface[idx].effectiveTitle() orelse product.name);
    if (idx == self.active_tab) self.updateWindowTitle();
    self.invalidateTabBar();
}

pub fn surfaceTitleChanged(self: *Window, surface: *Surface) void {
    const idx = self.findTabIndex(surface) orelse return;
    if (self.tab_active_surface[idx] == surface) self.refreshTabTitle(idx);
}

fn shouldShowTabBar(self: *const Window) bool {
    if (self.is_quick_terminal) return false;
    return switch (self.app.config.@"window-show-tab-bar") {
        .always => true,
        .auto => self.tab_count > 1,
        .never => false,
    };
}

/// Update tab bar visibility based on config and tab count.
fn updateTabBarVisibility(self: *Window) void {
    const should_show = self.shouldShowTabBar();
    if (should_show != self.tab_bar_visible) {
        self.tab_bar_visible = should_show;
        self.handleResize();
    }
}

/// Invalidate the tab bar region so it gets repainted.
pub fn invalidateTabBar(self: *Window) void {
    const hwnd = self.hwnd orelse return;
    if (self.tab_overview.active and !self.overview_refresh_pending) {
        self.overview_refresh_pending = w32.PostMessageW(hwnd, WM_REFRESH_TAB_OVERVIEW, 0, 0) != 0;
    }
    if (self.tab_bar_hwnd) |bar| {
        // A layered HWND needs its first pixels before Windows will paint it.
        if (!self.tab_paint_pending) {
            self.tab_paint_pending = w32.PostMessageW(bar, WM_PAINT_TAB_BAR, 0, 0) != 0;
        }
    }
    if (self.chrome_hwnd) |chrome| {
        _ = w32.InvalidateRect(chrome, null, 1);
        return;
    }
    var rect = w32.RECT{
        .left = 0,
        .top = 0,
        .right = 10000,
        .bottom = self.tabBarHeight(),
    };
    _ = w32.InvalidateRect(hwnd, &rect, 0);
}

/// Fill the strip with adjacent tabs, retaining a minimum width on overflow.
fn layoutTabRects(
    rects: []w32.RECT,
    available_w: i32,
    bar_h: i32,
    min_tab_w: i32,
) i32 {
    const tab_count: i32 = @intCast(rects.len);
    if (tab_count == 0) return 0;
    const tab_w = @max(@divTrunc(available_w, tab_count), min_tab_w);
    const remainder: usize = @intCast(@max(available_w - tab_w * tab_count, 0));
    var x: i32 = 0;
    for (rects, 0..) |*rect, i| {
        const width = tab_w + @as(i32, @intFromBool(i < remainder));
        rect.* = .{ .left = x, .top = 0, .right = x + width, .bottom = bar_h };
        x += width;
    }
    return x;
}

/// Select the last tab midpoint crossed by a drag. Remainder pixels make the
/// fitted tabs differ by one pixel, so use their actual rectangles.
fn tabDragTarget(rects: []const w32.RECT, x: i32) usize {
    var target: usize = 0;
    for (rects, 0..) |rect, i| {
        if (x >= rect.left + @divTrunc(rect.right - rect.left, 2)) target = i;
    }
    return target;
}

test "tab bar fills fitted width and retains minimum widths on overflow" {
    const testing = std.testing;
    var rects: [3]w32.RECT = undefined;
    try testing.expectEqual(@as(i32, 965), layoutTabRects(&rects, 965, 32, 60));
    try testing.expectEqual(@as(i32, 322), rects[0].right - rects[0].left);
    try testing.expectEqual(@as(i32, 322), rects[1].right - rects[1].left);
    try testing.expectEqual(@as(i32, 321), rects[2].right - rects[2].left);
    try testing.expectEqual(rects[0].right, rects[1].left);
    try testing.expectEqual(rects[1].right, rects[2].left);
    try testing.expectEqual(@as(i32, 180), layoutTabRects(&rects, 100, 32, 60));
    for (rects) |rect| try testing.expectEqual(@as(i32, 60), rect.right - rect.left);
}

test "tab bar drag reorder follows actual nonuniform tab midpoints" {
    const testing = std.testing;
    // Only the first tab gets the remainder pixel. Multiplying its width
    // for every slot would put the final drag threshold a whole tab late.
    var rects: [64]w32.RECT = undefined;
    _ = layoutTabRects(&rects, 64 * 60 + 1, 32, 60);
    for (rects, 0..) |rect, i| {
        const midpoint = rect.left + @divTrunc(rect.right - rect.left, 2);
        try testing.expectEqual(i, tabDragTarget(&rects, midpoint));
        if (i > 0) try testing.expectEqual(i - 1, tabDragTarget(&rects, midpoint - 1));
    }
    try testing.expectEqual(@as(usize, 0), tabDragTarget(&rects, -100));
    try testing.expectEqual(@as(usize, 63), tabDragTarget(&rects, 10000));
}

fn tabCloseRect(self: *const Window, tab: w32.RECT) w32.RECT {
    const size: i32 = @intFromFloat(@round(24.0 * self.scale));
    const inset: i32 = @intFromFloat(@round(4.0 * self.scale));
    const top = @divTrunc(self.tabBarHeight() - size, 2);
    return .{ .left = tab.right - inset - size, .top = top, .right = tab.right - inset, .bottom = top + size };
}

fn paintTabBar(self: *Window, hwnd: w32.HWND) void {
    if (!self.tab_bar_visible) return;

    const bar_h = self.tabBarHeight();
    var client_rect: w32.RECT = undefined;
    if (bar_h <= 0 or w32.GetClientRect(hwnd, &client_rect) == 0) return;
    const client_w = client_rect.right - client_rect.left;
    if (client_w <= 0) return;
    const opacity = if (self.getActiveSurface()) |surface|
        surface.backgroundOpacityOverride() orelse self.app.config.@"background-opacity"
    else
        1;
    const canvas = &self.tab_canvas;
    canvas.begin(client_w, bar_h, self.tab_font, opacity) catch |err| {
        log.warn("could not prepare tab strip pixels err={}", .{err});
        return;
    };

    const colors = self.app.chromeColors();
    const bar_color = colors.mix(7);
    const hover_color = colors.mix(16);
    const active_bg_color = colors.mix(25);
    const divider_color = colors.mix(40);
    const active_text_color = colors.mix(255);
    const inactive_text_color = colors.mix(195);
    const bar_rect = w32.RECT{ .left = 0, .top = 0, .right = client_w, .bottom = bar_h };
    canvas.fillRect(&bar_rect, bar_color);

    const new_tab_btn_w: i32 = @intFromFloat(@round(36.0 * self.scale));
    const title_pad: i32 = @intFromFloat(@round(28.0 * self.scale));
    const divider_w: i32 = @max(1, @as(i32, @intFromFloat(@round(self.scale))));
    const divider_inset: i32 = @intFromFloat(@round(8.0 * self.scale));
    const available_w = client_w - new_tab_btn_w;
    const min_tab_w: i32 = @intFromFloat(@round(60.0 * self.scale));
    const tabs_right = layoutTabRects(
        self.tab_rects[0..self.tab_count],
        available_w,
        bar_h,
        min_tab_w,
    );

    for (0..self.tab_count) |i| {
        const is_active = i == self.active_tab;
        const is_hovered = @as(isize, @intCast(i)) == self.hover_tab;
        const x = self.tab_rects[i].left;
        const this_tab_w = self.tab_rects[i].right - x;
        if (is_active) {
            canvas.fillRect(&self.tab_rects[i], active_bg_color);
        } else if (is_hovered) {
            canvas.fillRect(&self.tab_rects[i], hover_color);
        }
        if (i > 0) {
            const divider = w32.RECT{
                .left = x,
                .top = divider_inset,
                .right = x + divider_w,
                .bottom = bar_h - divider_inset,
            };
            canvas.fillRect(&divider, divider_color);
        }
        var caption_buf: [260]u16 = undefined;
        const title = self.displayCaption(i, &self.tab_labels[i].caption, &caption_buf);
        if (self.tab_labels[i].color) |color| {
            const side: i32 = @intFromFloat(@round(10 * self.scale));
            const left = x + divider_inset;
            const top = @divTrunc(bar_h - side, 2);
            const outline: w32.RECT = .{ .left = left, .top = top, .right = left + side, .bottom = top + side };
            canvas.fillRect(&outline, inactive_text_color);
            canvas.fillRect(&.{ .left = outline.left + divider_w, .top = outline.top + divider_w, .right = outline.right - divider_w, .bottom = outline.bottom - divider_w }, color);
        }
        if (title.len > 0) {
            var text_rect = w32.RECT{
                .left = x + title_pad,
                .top = 0,
                .right = x + this_tab_w - title_pad,
                .bottom = bar_h,
            };
            canvas.drawText(
                title.ptr,
                @intCast(title.len),
                &text_rect,
                w32.DT_CENTER | w32.DT_VCENTER | w32.DT_SINGLELINE | w32.DT_END_ELLIPSIS | w32.DT_NOPREFIX,
                if (is_active) active_text_color else inactive_text_color,
            );
        }
        if (is_hovered) {
            var close_rect = self.tabCloseRect(self.tab_rects[i]);
            if (self.hover_close) canvas.fillRect(&close_rect, divider_color);
            canvas.drawText(
                std.unicode.utf8ToUtf16LeStringLiteral("\u{00D7}"),
                1,
                &close_rect,
                w32.DT_CENTER | w32.DT_VCENTER | w32.DT_SINGLELINE | w32.DT_NOPREFIX,
                if (self.hover_close) active_text_color else inactive_text_color,
            );
        }
    }

    self.new_tab_rect = .{
        .left = tabs_right,
        .top = 0,
        .right = tabs_right + new_tab_btn_w,
        .bottom = bar_h,
    };
    if (self.hover_new_tab) canvas.fillRect(&self.new_tab_rect, hover_color);
    var plus_rect = self.new_tab_rect;
    canvas.drawText(
        std.unicode.utf8ToUtf16LeStringLiteral("+"),
        1,
        &plus_rect,
        w32.DT_CENTER | w32.DT_VCENTER | w32.DT_SINGLELINE | w32.DT_NOPREFIX,
        inactive_text_color,
    );
    canvas.present(hwnd) catch |err| log.warn("could not present translucent tab strip err={}", .{err});
}

/// Honor a program's CSI 8 t resize only when it owns the whole window.
/// Changing the outer dimensions by the surface-size delta accounts for
/// non-client borders without assuming a particular decoration or DPI.
pub fn resizeSurface(self: *Window, surface: *Surface, size: apprt.action.ResizeWindow) bool {
    const hwnd = self.hwnd orelse return false;
    if (self.closing or self.is_quick_terminal or self.is_fullscreen or
        w32.IsZoomed(hwnd) != 0 or w32.IsIconic(hwnd) != 0) return false;
    if (self.tab_count != 1 or self.tab_trees[0].isSplit() or
        self.tab_active_surface[0] != surface) return false;
    const surface_hwnd = surface.hwnd orelse return false;
    var outer: w32.RECT = undefined;
    var client: w32.RECT = undefined;
    if (w32.GetWindowRect(hwnd, &outer) == 0 or
        w32.GetClientRect(surface_hwnd, &client) == 0) return false;

    // The surface's drawable width excludes a reserved (non-overlay)
    // scrollbar strip; the child HWND's client rectangle does not.
    const current = surface.getSize() catch return false;
    var width = resizedDimension(size.width, surface.scale, @intCast(current.width), outer.right - outer.left);
    var height = resizedDimension(size.height, surface.scale, @intCast(current.height), outer.bottom - outer.top);
    var monitor: w32.MONITORINFO = undefined;
    monitor.cbSize = @sizeOf(w32.MONITORINFO);
    if (w32.GetMonitorInfoW(w32.MonitorFromWindow(hwnd, w32.MONITOR_DEFAULTTONEAREST), &monitor) != 0) {
        if (size.width > 0) width = @min(width, monitor.rcWork.right - monitor.rcWork.left);
        if (size.height > 0) height = @min(height, monitor.rcWork.bottom - monitor.rcWork.top);
    }
    return w32.SetWindowPos(hwnd, null, 0, 0, width, height, w32.SWP_NOZORDER | w32.SWP_NOMOVE | w32.SWP_NOACTIVATE) != 0;
}

fn resizedDimension(requested: u32, scale: f32, current: i32, outer: i32) i32 {
    if (requested == 0) return outer;
    // Bound untrusted terminal requests before converting back to Win32's
    // signed dimensions. Larger sizes are not useful desktop window sizes.
    const px = @min(@as(f64, @floatFromInt(requested)) * scale, 32_767);
    return @max(1, outer - current + @as(i32, @intFromFloat(@ceil(px))));
}

test "program resize preserves zero dimensions and scales points" {
    const testing = std.testing;
    try testing.expectEqual(@as(i32, 816), resizedDimension(0, 1.5, 800, 816));
    try testing.expectEqual(@as(i32, 916), resizedDimension(600, 1.5, 800, 816));
    try testing.expectEqual(@as(i32, 516), resizedDimension(500, 1, 800, 816));
    try testing.expectEqual(@as(i32, 32_783), resizedDimension(std.math.maxInt(u32), 2, 800, 816));
}

test "program resize native window guards and zero dimensions" {
    const testing = std.testing;
    const class = std.unicode.utf8ToUtf16LeStringLiteral("STATIC");
    const title = std.unicode.utf8ToUtf16LeStringLiteral("");
    // Hidden system-class windows need neither a renderer nor an application.
    const hwnd = w32.CreateWindowExW(0, class, title, w32.WS_OVERLAPPEDWINDOW, 0, 0, 400, 300, null, null, null, null) orelse return error.Win32Error;
    defer _ = w32.DestroyWindow(hwnd);
    const child = w32.CreateWindowExW(0, class, title, w32.WS_CHILD, 0, 0, 200, 100, hwnd, null, null, null) orelse return error.Win32Error;
    defer _ = w32.DestroyWindow(child);
    var surface: Surface = undefined;
    surface.hwnd = child;
    surface.scale = 1;
    // Simulate a 20-pixel scrollbar reservation within the 200-pixel child.
    surface.width = 180;
    surface.height = 100;
    var window: Window = .{ .app = undefined, .hwnd = hwnd, .tab_count = 1 };
    window.tab_active_surface[0] = &surface;
    window.tab_trees[0] = .{ .arena = undefined, .nodes = &.{.{ .leaf = &surface }}, .zoomed = null };

    var before: w32.RECT = undefined;
    var after: w32.RECT = undefined;
    try testing.expect(w32.GetWindowRect(hwnd, &before) != 0);
    try testing.expect(window.resizeSurface(&surface, .{ .width = 220, .height = 0 }));
    try testing.expect(w32.GetWindowRect(hwnd, &after) != 0);
    try testing.expectEqual(before.right - before.left + 40, after.right - after.left);
    try testing.expectEqual(before.bottom - before.top, after.bottom - after.top);
    before = after;
    try testing.expect(window.resizeSurface(&surface, .{ .width = 0, .height = 120 }));
    try testing.expect(w32.GetWindowRect(hwnd, &after) != 0);
    try testing.expectEqual(before.right - before.left, after.right - after.left);
    try testing.expectEqual(before.bottom - before.top + 20, after.bottom - after.top);

    window.is_fullscreen = true;
    try testing.expect(!window.resizeSurface(&surface, .{ .width = 100, .height = 100 }));
    window.is_fullscreen = false;
    window.is_quick_terminal = true;
    try testing.expect(!window.resizeSurface(&surface, .{ .width = 100, .height = 100 }));
    window.is_quick_terminal = false;
    window.tab_count = 2;
    try testing.expect(!window.resizeSurface(&surface, .{ .width = 100, .height = 100 }));
    window.tab_count = 1;
    window.tab_trees[0].nodes = &.{.{ .split = undefined }};
    try testing.expect(!window.resizeSurface(&surface, .{ .width = 100, .height = 100 }));
}

/// Apply startup state once the first terminal is ready to show.
fn showNewWindow(self: *Window, hwnd: w32.HWND) void {
    _ = w32.ShowWindow(hwnd, if (self.app.config.maximize and self.app.config.fullscreen == .false) w32.SW_MAXIMIZE else w32.SW_SHOW);
    if (self.app.config.fullscreen != .false) self.toggleFullscreen();
}

/// Toggle fullscreen mode on the top-level window.
/// Saves/restores window style and placement.
pub fn toggleFullscreen(self: *Window) void {
    const hwnd = self.hwnd orelse return;
    if (!self.is_fullscreen) {
        self.saved_style = w32.GetWindowLongW(hwnd, w32.GWL_STYLE);
        _ = w32.GetWindowRect(hwnd, &self.saved_rect);
        _ = w32.SetWindowLongW(hwnd, w32.GWL_STYLE, w32.WS_POPUP | w32.WS_VISIBLE_STYLE | w32.WS_CLIPCHILDREN);
        const monitor = w32.MonitorFromWindow(hwnd, w32.MONITOR_DEFAULTTONEAREST);
        var mi: w32.MONITORINFO = undefined;
        mi.cbSize = @sizeOf(w32.MONITORINFO);
        if (w32.GetMonitorInfoW(monitor, &mi) != 0) {
            _ = w32.SetWindowPos(hwnd, null, mi.rcMonitor.left, mi.rcMonitor.top, mi.rcMonitor.right - mi.rcMonitor.left, mi.rcMonitor.bottom - mi.rcMonitor.top, w32.SWP_NOZORDER | w32.SWP_FRAMECHANGED);
        }
    } else {
        _ = w32.SetWindowLongW(hwnd, w32.GWL_STYLE, self.saved_style | w32.WS_CLIPCHILDREN);
        _ = w32.SetWindowPos(hwnd, null, self.saved_rect.left, self.saved_rect.top, self.saved_rect.right - self.saved_rect.left, self.saved_rect.bottom - self.saved_rect.top, w32.SWP_NOZORDER | w32.SWP_FRAMECHANGED);
    }
    self.is_fullscreen = !self.is_fullscreen;
}

/// Toggle window decorations (title bar + borders) on/off.
pub fn toggleWindowDecorations(self: *Window) void {
    const hwnd = self.hwnd orelse return;
    const style = w32.GetWindowLongW(hwnd, w32.GWL_STYLE);
    const has_decorations = (style & w32.WS_CAPTION) != 0;

    if (has_decorations) {
        // Remove decorations: strip caption and thick frame.
        const new_style = style & ~@as(u32, w32.WS_CAPTION | w32.WS_THICKFRAME);
        _ = w32.SetWindowLongW(hwnd, w32.GWL_STYLE, new_style);
    } else {
        // Restore decorations.
        const new_style = style | w32.WS_CAPTION | w32.WS_THICKFRAME;
        _ = w32.SetWindowLongW(hwnd, w32.GWL_STYLE, new_style);
    }
    // Force frame recalculation.
    _ = w32.SetWindowPos(hwnd, null, 0, 0, 0, 0, w32.SWP_NOZORDER | w32.SWP_FRAMECHANGED | w32.SWP_NOMOVE | w32.SWP_NOSIZE);
}

/// Handle WM_SIZE: re-layout the active tab's split panes and repaint tab bar.
/// Timer id used to auto-hide the resize overlay.
const RESIZE_OVERLAY_TIMER_ID: usize = 0x5247; // 'RG'

fn handleResize(self: *Window) void {
    self.layoutSplits();
    self.invalidateTabBar();
    self.showResizeOverlay();
}

/// Show the transient "columns × rows" overlay during a resize, honoring
/// the resize-overlay / -position / -duration config. Auto-hides via a
/// timer that each subsequent resize re-arms.
fn showResizeOverlay(self: *Window) void {
    switch (self.app.config.@"resize-overlay") {
        .never => return,
        .@"after-first" => if (!self.resize_seen_first) {
            // Suppress for the initial layout pass at window creation.
            self.resize_seen_first = true;
            return;
        },
        .always => {},
    }
    self.resize_seen_first = true;
    const hwnd = self.hwnd orelse return;

    // Grid dimensions from the active surface.
    const surface = self.getActiveSurface() orelse return;
    if (!surface.core_surface_ready) return;
    const grid = surface.core_surface.size.grid();

    var buf8: [32]u8 = undefined;
    const text8 = std.mem.print(&buf8, "{d} \u{00D7} {d}", .{
        grid.columns,
        grid.rows,
    }) catch return;
    var buf16: [32]u16 = undefined;
    const len16 = std.unicode.utf8ToUtf16Le(&buf16, text8) catch return;
    buf16[len16] = 0;

    if (self.resize_overlay_hwnd == null) {
        self.resize_overlay_hwnd = w32.CreateWindowExW(
            w32.WS_EX_TOOLWINDOW | w32.WS_EX_NOACTIVATE,
            std.unicode.utf8ToUtf16LeStringLiteral("STATIC"),
            std.unicode.utf8ToUtf16LeStringLiteral(""),
            w32.WS_POPUP | w32.WS_BORDER | w32.SS_CENTER | w32.SS_CENTERIMAGE,
            0,
            0,
            10,
            10,
            hwnd,
            null,
            self.app.hinstance,
            null,
        );
        if (self.resize_overlay_hwnd) |h| {
            if (self.tab_font) |f| {
                _ = w32.SendMessageW(h, w32.WM_SETFONT, @intFromPtr(f), 1);
            }
        }
    }
    const overlay = self.resize_overlay_hwnd orelse return;
    _ = w32.SetWindowTextW(overlay, @ptrCast(&buf16));

    // Position within the client area per resize-overlay-position.
    const s = self.scale;
    const ow: i32 = @intFromFloat(@round(110.0 * s));
    const oh: i32 = @intFromFloat(@round(34.0 * s));
    const margin: i32 = @intFromFloat(@round(16.0 * s));
    var client: w32.RECT = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
    _ = w32.GetClientRect(hwnd, &client);
    const cw = client.right - client.left;
    const ch = client.bottom - client.top;
    const cx = @divTrunc(cw - ow, 2);
    const cy = @divTrunc(ch - oh, 2);
    var pt: w32.POINT = switch (self.app.config.@"resize-overlay-position") {
        .center => .{ .x = cx, .y = cy },
        .@"top-left" => .{ .x = margin, .y = margin },
        .@"top-center" => .{ .x = cx, .y = margin },
        .@"top-right" => .{ .x = cw - ow - margin, .y = margin },
        .@"bottom-left" => .{ .x = margin, .y = ch - oh - margin },
        .@"bottom-center" => .{ .x = cx, .y = ch - oh - margin },
        .@"bottom-right" => .{ .x = cw - ow - margin, .y = ch - oh - margin },
    };
    _ = w32.ClientToScreen(hwnd, &pt);
    _ = w32.SetWindowPos(overlay, null, pt.x, pt.y, ow, oh, w32.SWP_NOACTIVATE | w32.SWP_NOZORDER);
    _ = w32.ShowWindow(overlay, w32.SW_SHOWNOACTIVATE);

    // (Re-)arm the auto-hide timer. asMilliseconds saturates, so huge
    // configured durations don't overflow the u32 SetTimer argument.
    const dur_ms: u32 = @max(1, self.app.config.@"resize-overlay-duration".asMilliseconds());
    _ = w32.SetTimer(hwnd, RESIZE_OVERLAY_TIMER_ID, dur_ms, null);
}

/// Handle a left-button click in the tab bar region.
/// Dispatches to addTab, closeTab, or selectTabIndex depending on hit position.
fn handleTabBarClick(self: *Window, x: i16, y: i16) void {
    if (!self.tab_bar_visible) return;
    if (y >= self.tabBarHeight()) return;

    // Check new-tab button.
    if (x >= self.new_tab_rect.left and x < self.new_tab_rect.right) {
        _ = self.addTab() catch |err| {
            log.err("failed to create new tab: {}", .{err});
            return;
        };
        return;
    }

    // Check each tab.
    for (0..self.tab_count) |i| {
        const rect = self.tab_rects[i];
        if (x >= rect.left and x < rect.right) {
            const close_rect = self.tabCloseRect(rect);
            if (x >= close_rect.left and x < close_rect.right and y >= close_rect.top and y < close_rect.bottom) {
                const surface = self.tab_active_surface[i];
                if (!surface.core_surface_ready) return;
                self.requestCloseTab(surface.core_surface.id);
            } else {
                self.selectTabIndex(i);
                // Start tracking potential tab drag
                self.drag_tab = @intCast(i);
                self.drag_start_x = x;
                self.drag_active = false;
                if (self.hwnd) |h| _ = w32.SetCapture(h);
                self.invalidateTabBar();
            }
            return;
        }
    }
}

fn handleTabBarMiddleClick(self: *Window, x: i16, y: i16) void {
    // Mouse capture can deliver a middle press while a divider still holds
    // a handle into the active tab's split tree.
    if (self.dragging_split) return;
    if (self.closing or !self.tab_bar_visible or y < 0 or y >= self.tabBarHeight()) return;
    const new_tab = self.new_tab_rect;
    if (x >= new_tab.left and x < new_tab.right and y >= new_tab.top and y < new_tab.bottom) return;

    for (self.tab_rects[0..self.tab_count], 0..) |rect, i| {
        if (x >= rect.left and x < rect.right and y >= rect.top and y < rect.bottom) {
            const surface = self.tab_active_surface[i];
            if (!surface.core_surface_ready) return;
            self.requestCloseTab(surface.core_surface.id);
            return;
        }
    }
}

/// Move a tab from one index to another, shifting intermediate tabs.
fn moveTabTo(self: *Window, from: usize, to: usize) void {
    if (from == to) return;
    if (from >= self.tab_count or to >= self.tab_count) return;

    // Cancel any in-progress rename: the edit control's tab index
    // would otherwise point at the wrong tab after the move.
    self.cancelTabRename();

    // Save the source tab state
    const saved_tree = self.tab_trees[from];
    const saved_surface = self.tab_active_surface[from];
    const saved_label = self.tab_labels[from];

    if (from < to) {
        // Shift left: move [from+1..to+1] to [from..to]
        var i: usize = from;
        while (i < to) : (i += 1) {
            self.tab_trees[i] = self.tab_trees[i + 1];
            self.tab_active_surface[i] = self.tab_active_surface[i + 1];
            self.tab_labels[i] = self.tab_labels[i + 1];
        }
    } else {
        // Shift right: move [to..from] to [to+1..from+1]
        var i: usize = from;
        while (i > to) : (i -= 1) {
            self.tab_trees[i] = self.tab_trees[i - 1];
            self.tab_active_surface[i] = self.tab_active_surface[i - 1];
            self.tab_labels[i] = self.tab_labels[i - 1];
        }
    }

    // Place the saved tab at the destination
    self.tab_trees[to] = saved_tree;
    self.tab_active_surface[to] = saved_surface;
    self.tab_labels[to] = saved_label;

    self.active_tab = to;
    self.invalidateTabBar();
}

/// Handle mouse movement over the tab bar for hover effects.
/// Registers TrackMouseEvent on first move so we get WM_MOUSELEAVE.
fn handleTabBarMouseMove(self: *Window, x: i16, y: i16) void {
    if (!self.tab_bar_visible) return;

    // Register for WM_MOUSELEAVE if not already tracking.
    if (!self.tracking_mouse) {
        var tme = w32.TRACKMOUSEEVENT{
            .cbSize = @sizeOf(w32.TRACKMOUSEEVENT),
            .dwFlags = w32.TME_LEAVE,
            .hwndTrack = self.hwnd.?,
            .dwHoverTime = 0,
        };
        _ = w32.TrackMouseEvent(&tme);
        self.tracking_mouse = true;
    }

    var new_hover: isize = -1;
    var new_close = false;
    var new_new_tab = false;

    if (y < self.tabBarHeight()) {
        // Check new-tab button.
        if (x >= self.new_tab_rect.left and x < self.new_tab_rect.right) {
            new_new_tab = true;
        } else {
            // Check tabs.
            for (0..self.tab_count) |i| {
                const rect = self.tab_rects[i];
                if (x >= rect.left and x < rect.right) {
                    new_hover = @intCast(i);
                    const close_rect = self.tabCloseRect(rect);
                    new_close = x >= close_rect.left and x < close_rect.right and y >= close_rect.top and y < close_rect.bottom;
                    break;
                }
            }
        }
    }

    if (new_hover != self.hover_tab or new_close != self.hover_close or new_new_tab != self.hover_new_tab) {
        self.hover_tab = new_hover;
        self.hover_close = new_close;
        self.hover_new_tab = new_new_tab;
        self.invalidateTabBar();
    }
}

// Context menu command IDs.
const TAB_CTX_CLOSE: usize = 9001;
const TAB_CTX_CLOSE_OTHERS: usize = 9002;
const TAB_CTX_CLOSE_RIGHT: usize = 9003;
const TAB_CTX_NEW_TAB: usize = 9004;
const TAB_CTX_COLOR: usize = 9005;
const TAB_CTX_CLEAR_COLOR: usize = 9006;

fn tabById(app: *App, id: u64) ?struct { window: *Window, index: usize } {
    for (app.windows.items) |window| {
        if (window.closing) continue;
        for (window.tab_labels[0..window.tab_count], 0..) |*label, i| {
            if (label.id == id) return .{ .window = window, .index = i };
        }
    }
    // The quick terminal's window is not in the list.
    if (app.quick_terminal) |qt| {
        const window = qt.window;
        if (!window.closing) {
            for (window.tab_labels[0..window.tab_count], 0..) |*label, i| {
                if (label.id == id) return .{ .window = window, .index = i };
            }
        }
    }
    return null;
}

fn setTabColor(app: *App, id: u64, color: ?u32) void {
    const target = tabById(app, id) orelse return;
    target.window.tab_labels[target.index].color = color;
    target.window.invalidateTabBar();
}

test "tab color follows the native tab on reorder and detach and clears in both themes" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const instance = w32.GetModuleHandleW(null) orelse return error.Win32Error;
    const names = [_][*:0]const u16{ App.WINDOW_CLASS_NAME, App.CHROME_CLASS_NAME };
    var registered: usize = 0;
    defer for (names[0..registered]) |name| {
        _ = w32.UnregisterClassW(name, instance);
    };
    for (names) |name| {
        const class: w32.WNDCLASSEXW = .{
            .cbSize = @sizeOf(w32.WNDCLASSEXW),
            .style = 0,
            .lpfnWndProc = w32.DefWindowProcW,
            .cbClsExtra = 0,
            .cbWndExtra = 0,
            .hInstance = instance,
            .hIcon = null,
            .hCursor = null,
            .hbrBackground = null,
            .lpszMenuName = null,
            .lpszClassName = name,
            .hIconSm = null,
        };
        if (w32.RegisterClassExW(&class) == 0) return error.Win32Error;
        registered += 1;
    }
    var core: @import("../../App.zig") = undefined;
    try core.init(alloc);
    defer core.deinit();
    var app: App = .{ .core_app = &core, .hinstance = instance, .config = try @import("../../config.zig").Config.default(alloc) };
    defer app.config.deinit();
    defer app.windows.deinit(alloc);
    app.config.@"window-show-tab-bar" = .always;
    const original_background = app.config.background;
    var source: Window = undefined;
    try source.init(&app, .{});
    defer source.deinit();
    try app.windows.append(alloc, &source);
    const static = std.unicode.utf8ToUtf16LeStringLiteral("STATIC");
    for (0..2) |i| {
        const pane = try alloc.create(Surface);
        errdefer alloc.destroy(pane);
        pane.* = .{ .app = &app, .parent_window = &source };
        pane.hwnd = w32.CreateWindowExW(0, static, static, w32.WS_CHILD, 0, 0, 128, 100, source.hwnd, null, instance, null) orelse return error.Win32Error;
        errdefer _ = w32.DestroyWindow(pane.hwnd.?);
        source.tab_trees[i] = try .init(alloc, pane);
        source.tab_active_surface[i] = pane;
        source.tab_labels[i].id = i + 1;
        source.tab_count += 1;
    }
    source.tab_bar_visible = true;
    const marked = source.tab_active_surface[0];
    const color = w32.RGB(255, 0, 128);
    setTabColor(&app, 1, color);
    source.moveTab(1);
    try testing.expectEqual(marked, source.tab_active_surface[1]);
    try testing.expectEqual(color, source.tab_labels[1].color.?);
    try testing.expectEqual(@as(?u32, null), source.tab_labels[0].color);
    try testing.expect(try source.moveTabToNewWindow(marked));
    const dest = app.windows.items[1];
    defer {
        dest.deinit();
        alloc.destroy(dest);
    }
    try testing.expectEqual(marked, dest.tab_active_surface[0]);
    try testing.expectEqual(dest.hwnd.?, w32.GetParent(marked.hwnd.?).?);
    const bar = dest.tab_bar_hwnd.?;
    for ([_]@import("../../config.zig").Config.WindowTheme{ .light, .dark }) |theme| {
        app.config.@"window-theme" = theme;
        setTabColor(&app, 1, color);
        dest.paintTabBar(bar);
        const canvas = &dest.tab_canvas;
        const x: i32 = @intFromFloat(@round(13 * dest.scale));
        const pixel: usize = @intCast(@divTrunc(canvas.height, 2) * canvas.width + x);
        try testing.expectEqual(@as(u32, 0xff0080), canvas.color_bits.?[pixel] & 0xffffff);
        setTabColor(&app, 1, null);
        dest.paintTabBar(bar);
        try testing.expect(canvas.color_bits.?[pixel] & 0xffffff != 0xff0080);
        try testing.expectEqual(original_background, app.config.background);
    }
    // A result arriving after the destination has closed must be discarded.
    dest.closing = true;
    setTabColor(&app, 1, color);
    try testing.expectEqual(@as(?u32, null), dest.tab_labels[0].color);
}

/// Handle a right-button click in the tab bar region.
/// Shows a context menu for the clicked tab.
fn handleTabBarRightClick(self: *Window, x: i16, y: i16) void {
    if (!self.tab_bar_visible) return;
    if (y >= self.tabBarHeight()) return;

    // Hit-test to find which tab was right-clicked.
    var clicked_tab: ?usize = null;
    for (0..self.tab_count) |i| {
        const rect = self.tab_rects[i];
        if (x >= rect.left and x < rect.right) {
            clicked_tab = i;
            break;
        }
    }

    // If clicked on empty area (not a tab), only show "New Tab".
    const app = self.app;
    const owner = self.hwnd orelse return;
    const tab_id = if (clicked_tab) |i| self.tab_labels[i].id else null;
    const menu = w32.CreatePopupMenu() orelse return;
    defer _ = w32.DestroyMenu(menu);

    if (clicked_tab) |tab| {
        _ = w32.AppendMenuW(menu, w32.MF_STRING, TAB_CTX_COLOR, std.unicode.utf8ToUtf16LeStringLiteral("&Set Tab Color…"));
        _ = w32.AppendMenuW(menu, if (self.tab_labels[tab].color != null) w32.MF_STRING else w32.MF_GRAYED, TAB_CTX_CLEAR_COLOR, std.unicode.utf8ToUtf16LeStringLiteral("C&lear Tab Color"));
        _ = w32.AppendMenuW(menu, w32.MF_SEPARATOR, 0, null);
        _ = w32.AppendMenuW(menu, w32.MF_STRING, TAB_CTX_CLOSE, std.unicode.utf8ToUtf16LeStringLiteral("Close Tab"));
        _ = w32.AppendMenuW(menu, if (self.tab_count > 1) w32.MF_STRING else w32.MF_GRAYED, TAB_CTX_CLOSE_OTHERS, std.unicode.utf8ToUtf16LeStringLiteral("Close Other Tabs"));
        _ = w32.AppendMenuW(menu, if (tab + 1 < self.tab_count) w32.MF_STRING else w32.MF_GRAYED, TAB_CTX_CLOSE_RIGHT, std.unicode.utf8ToUtf16LeStringLiteral("Close Tabs to the Right"));
        _ = w32.AppendMenuW(menu, w32.MF_SEPARATOR, 0, null);
    }
    _ = w32.AppendMenuW(menu, w32.MF_STRING, TAB_CTX_NEW_TAB, std.unicode.utf8ToUtf16LeStringLiteral("New Tab"));

    // Convert client coords to screen coords for the popup.
    var pt = w32.POINT{ .x = @intCast(x), .y = @intCast(y) };
    _ = w32.ClientToScreen(owner, &pt);

    const cmd = w32.TrackPopupMenuEx(
        menu,
        w32.TPM_LEFTALIGN | w32.TPM_TOPALIGN | w32.TPM_RETURNCMD,
        pt.x,
        pt.y,
        owner,
        null,
    );

    if (cmd == 0) return;
    // TrackPopupMenuEx also dispatches messages. Resolve the window and tab
    // again before acting on any command that uses the original tab index.
    if (tab_id) |id| {
        const target = tabById(app, id) orelse return;
        if (target.window.hwnd != owner) return;
        clicked_tab = target.index;
    } else {
        for (app.windows.items) |window| {
            if (window == self and window.hwnd == owner and !window.closing) break;
        } else return;
    }
    switch (@as(usize, @intCast(cmd))) {
        TAB_CTX_COLOR => {
            const id = tab_id orelse return;
            const target = tabById(app, id) orelse return;
            var picker: w32.CHOOSECOLORW = .{
                .owner = target.window.hwnd,
                .custom_colors = &app.custom_tab_colors,
                .result = target.window.tab_labels[target.index].color orelse app.chromeColors().mix(160),
            };
            // The native dialog runs a nested message loop, during which a
            // shell may exit or the tab may be detached or reordered.
            if (w32.ChooseColorW(&picker) != 0) setTabColor(app, id, picker.result);
        },
        TAB_CTX_CLEAR_COLOR => if (tab_id) |id| setTabColor(app, id, null),
        TAB_CTX_CLOSE => {
            if (clicked_tab) |tab| _ = self.closeTabByIndex(tab);
        },
        TAB_CTX_CLOSE_OTHERS => if (clicked_tab) |tab| self.closeTabsAround(tab, .other),
        TAB_CTX_CLOSE_RIGHT => if (clicked_tab) |tab| self.closeTabsAround(tab, .right),
        TAB_CTX_NEW_TAB => {
            _ = self.addTab() catch |err| {
                log.err("failed to create new tab: {}", .{err});
            };
        },
        else => {},
    }
}

/// Handle WM_MOUSELEAVE: reset all hover state and repaint.
fn handleTabBarMouseLeave(self: *Window) void {
    self.tracking_mouse = false;
    if (self.hover_tab != -1 or self.hover_new_tab) {
        self.hover_tab = -1;
        self.hover_close = false;
        self.hover_new_tab = false;
        self.invalidateTabBar();
    }
}

/// Rename edit control child ID.
const RENAME_EDIT_ID: u16 = 300;

/// Start inline editing of a tab title. Creates a small Edit control
/// overlay on the tab and pre-fills it with the current title.
pub fn startTabRename(self: *Window, tab_idx: usize) void {
    // Cancel any existing rename
    self.cancelTabRename();
    self.rename_target = .tab;

    const hwnd = self.hwnd orelse return;
    // EDIT uses CS_PARENTDC and must draw into the redirected chrome.
    const chrome = self.chrome_hwnd orelse return;
    const rect = rect: {
        if (self.tab_bar_visible) break :rect self.tab_rects[tab_idx];

        // A single-tab window has no tab bar. Use a compact editor at the
        // top of the client area so prompt_*_title remains usable.
        var client: w32.RECT = undefined;
        if (w32.GetClientRect(hwnd, &client) == 0) return;
        break :rect w32.RECT{
            .left = 8,
            .top = 8,
            .right = @max(168, client.right - 8),
            .bottom = 38,
        };
    };

    // Create an Edit control overlaid on the tab
    const edit = w32.CreateWindowExW(
        0,
        std.unicode.utf8ToUtf16LeStringLiteral("EDIT"),
        self.tab_labels[tab_idx].caption.slice().ptr,
        w32.WS_CHILD | w32.WS_VISIBLE_STYLE | w32.ES_AUTOHSCROLL | w32.WS_BORDER,
        rect.left + 2,
        rect.top + 2,
        rect.right - rect.left - 4,
        rect.bottom - rect.top - 4,
        chrome,
        @ptrFromInt(@as(usize, RENAME_EDIT_ID)),
        self.app.hinstance,
        null,
    ) orelse return;

    _ = w32.SetWindowTheme(edit, controlTheme(self.app.windowThemeIsDark()), null);

    // Set font — stored for cleanup
    self.rename_font = w32.CreateFontW(
        -@as(i32, @intFromFloat(@round(12.0 * self.scale))),
        0,
        0,
        0,
        400,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        std.unicode.utf8ToUtf16LeStringLiteral("Segoe UI"),
    );
    if (self.rename_font) |f| {
        _ = w32.SendMessageW(edit, w32.WM_SETFONT, @intFromPtr(f), 1);
    }

    // Select all text
    _ = w32.SendMessageW(edit, 0x00B1, 0, -1); // EM_SETSEL(0, -1)

    self.rename_edit = edit;
    self.rename_tab = tab_idx;
    self.updateChromeRegion();
    _ = w32.SetFocus(edit);
}

/// Edit the chosen pane even if another split gets focus while the
/// inline editor is open. Surface IDs survive tab moves and closure.
pub fn startSurfaceRename(self: *Window, surface: *Surface) void {
    const idx = self.findTabIndex(surface) orelse return;
    self.startTabRename(idx);
    const edit = self.rename_edit orelse return;
    self.rename_target = .{ .surface = surface.core_surface.id };
    var title: Caption = .{};
    title.set(surface.effectiveTitle() orelse "");
    _ = w32.SetWindowTextW(edit, title.slice().ptr);
    _ = w32.SendMessageW(edit, 0x00B1, 0, -1);
}

pub fn startWindowRename(self: *Window) void {
    self.startTabRename(self.active_tab);
    const edit = self.rename_edit orelse return;
    self.rename_target = .window;
    if (self.window_title_override.text[0] != 0) {
        _ = w32.SetWindowTextW(edit, self.window_title_override.slice().ptr);
        _ = w32.SendMessageW(edit, 0x00B1, 0, -1);
    }
}

pub fn finishTabRename(self: *Window) void {
    const edit = self.rename_edit orelse return;

    var wide: [257]u16 = undefined;
    var len: usize = @intCast(w32.GetWindowTextW(edit, &wide, wide.len));
    if (len > 0 and std.unicode.utf16IsHighSurrogate(wide[len - 1])) len -= 1;
    var utf8: [wide.len * 3]u8 = undefined;
    if (std.unicode.utf16LeToUtf8(&utf8, wide[0..len])) |n| {
        const title = utf8[0..n];
        switch (self.rename_target) {
            .window => self.setWindowTitle(title),
            .tab => self.setTabTitle(self.rename_tab, title),
            .surface => |id| {
                if (self.app.findReadySurface(id)) |surface| {
                    surface.setTitleOverride(title) catch |err| log.warn("setting pane title failed err={}", .{err});
                }
            },
        }
    } else |_| {}

    // Clear our state BEFORE DestroyWindow: the Edit synchronously emits
    // EN_KILLFOCUS as it's torn down, which re-enters this function via
    // the WM_COMMAND handler. The early `orelse return` then makes that
    // re-entrant call a no-op.
    self.rename_edit = null;
    self.rename_target = .tab;
    _ = w32.DestroyWindow(edit);
    if (self.rename_font) |f| {
        _ = w32.DeleteObject(f);
        self.rename_font = null;
    }
    self.updateChromeRegion();
    self.invalidateTabBar();

    // Return focus to the active surface
    if (self.getActiveSurface()) |s| {
        if (s.hwnd) |h| _ = w32.SetFocus(h);
    }
}

test "native title overrides keep pane, tab, window and clipboard independent" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var core_app: @import("../../App.zig") = undefined;
    try core_app.init(alloc);
    defer core_app.deinit();
    var app: App = .{
        .core_app = &core_app,
        .config = try @import("../../config.zig").Config.default(alloc),
        .hinstance = w32.GetModuleHandleW(null) orelse return error.Win32Error,
    };
    defer app.config.deinit();
    const class = std.unicode.utf8ToUtf16LeStringLiteral("STATIC");
    const empty = std.unicode.utf8ToUtf16LeStringLiteral("");
    const hwnd = w32.CreateWindowExW(0, class, empty, 0, 0, 0, 400, 200, null, null, null, null) orelse return error.Win32Error;
    defer _ = w32.DestroyWindow(hwnd);
    const chrome = w32.CreateWindowExW(0, class, empty, w32.WS_CHILD, 0, 0, 400, 200, hwnd, null, null, null) orelse return error.Win32Error;
    var win: Window = .{ .app = &app, .hwnd = hwnd, .chrome_hwnd = chrome, .tab_count = 1 };
    const panes = try alloc.alloc(Surface, 2);
    defer alloc.free(panes);
    for (panes, 0..) |*pane, i| {
        pane.* = .{ .app = &app, .parent_window = &win, .core_surface_ready = true };
        pane.core_surface.id = i + 1;
        pane.core_surface.rt_surface = pane;
        try core_app.surfaces.append(alloc, pane);
    }
    defer core_app.surfaces.clearRetainingCapacity();
    var nodes = [_]SplitTree(Surface).Node{
        .{ .split = .{ .layout = .horizontal, .ratio = 0.5, .left = @fromBackingInt(1), .right = @fromBackingInt(2) } },
        .{ .leaf = &panes[0] },
        .{ .leaf = &panes[1] },
    };
    win.tab_trees[0] = .{ .arena = undefined, .nodes = &nodes, .zoomed = null };
    win.tab_active_surface[0] = &panes[0];
    const Harness = struct {
        fn caption(window: w32.HWND, expected: []const u16) !void {
            var buf: [257]u16 = undefined;
            const n: usize = @intCast(w32.GetWindowTextW(window, &buf, buf.len));
            try testing.expectEqualSlices(u16, expected, buf[0..n]);
        }
        fn enter(window: *Window, value: [*:0]const u16) !void {
            const edit = window.rename_edit orelse return error.MissingTitleEditor;
            _ = w32.SetWindowTextW(edit, value);
            window.finishTabRename();
        }
    };
    const first = &panes[0];
    const second = &panes[1];
    defer if (second.title_override) |v| alloc.free(v);
    first.setTitle("Editor");
    second.setTitle("Shell");
    try Harness.caption(hwnd, std.unicode.utf8ToUtf16LeStringLiteral("Editor"));
    win.onSurfaceFocus(second);
    try Harness.caption(hwnd, std.unicode.utf8ToUtf16LeStringLiteral("Shell"));

    const target: apprt.Target = .{ .surface = &second.core_surface };
    try testing.expect(try app.performAction(target, .prompt_title, .surface));
    try Harness.enter(&win, std.unicode.utf8ToUtf16LeStringLiteral("工具"));
    second.setTitle("New OSC title");
    try testing.expectEqualStrings("New OSC title", second.getTitle().?);
    try testing.expectEqualStrings("工具", second.titleClipboardContent().?.data);
    try Harness.caption(hwnd, std.unicode.utf8ToUtf16LeStringLiteral("工具"));
    try testing.expect(try app.performAction(target, .set_tab_title, .{ .title = "Builds" }));
    try testing.expect(try app.performAction(target, .set_window_title, .{ .title = "Workspace" }));
    win.onSurfaceFocus(first);
    try testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("Builds"), win.tab_labels[0].caption.slice());
    try Harness.caption(hwnd, std.unicode.utf8ToUtf16LeStringLiteral("Workspace"));
    try testing.expectEqualStrings("Editor", first.titleClipboardContent().?.data);
    try testing.expect(try app.performAction(target, .prompt_title, .window));
    try Harness.enter(&win, empty);
    try Harness.caption(hwnd, std.unicode.utf8ToUtf16LeStringLiteral("Builds"));
    try testing.expect(try app.performAction(target, .prompt_title, .tab));
    try Harness.enter(&win, empty);
    try Harness.caption(hwnd, std.unicode.utf8ToUtf16LeStringLiteral("Editor"));

    // Clearing the inactive pane's override must not rename the active one.
    try testing.expect(try app.performAction(target, .prompt_title, .surface));
    try Harness.enter(&win, empty);
    try Harness.caption(hwnd, std.unicode.utf8ToUtf16LeStringLiteral("Editor"));
    win.onSurfaceFocus(second);
    try Harness.caption(hwnd, std.unicode.utf8ToUtf16LeStringLiteral("New OSC title"));

    // With a window to run the timer, quick changes wait, and then the last
    // one is shown.
    second.hwnd = chrome;
    second.title_shown_ms = w32.GetTickCount64() + 60_000;
    second.setTitle("Line 1");
    second.setTitle("Line 2");
    try Harness.caption(hwnd, std.unicode.utf8ToUtf16LeStringLiteral("New OSC title"));
    try testing.expectEqualStrings("Line 2", second.getTitle().?);
    try testing.expect(second.title_timer);
    second.showTitle();
    try Harness.caption(hwnd, std.unicode.utf8ToUtf16LeStringLiteral("Line 2"));
    try testing.expect(!second.title_timer);
    second.title_shown_ms = 0;
    second.setTitle("Later");
    try Harness.caption(hwnd, std.unicode.utf8ToUtf16LeStringLiteral("Later"));
    second.hwnd = null;

    second.setTitle("");
    try testing.expect(second.titleClipboardContent() == null);
}

/// Cancel inline rename without applying changes.
pub fn cancelTabRename(self: *Window) void {
    if (self.rename_edit) |edit| {
        // Same re-entry concern as finishTabRename: null before destroy.
        self.rename_edit = null;
        self.rename_target = .tab;
        _ = w32.DestroyWindow(edit);
        if (self.rename_font) |f| {
            _ = w32.DeleteObject(f);
            self.rename_font = null;
        }
        self.updateChromeRegion();
        if (self.getActiveSurface()) |s| {
            if (s.hwnd) |h| _ = w32.SetFocus(h);
        }
    }
}

/// Return true if it is safe to close this whole window. If any tab still
/// has a running process, show a single aggregate confirmation dialog
/// (mirroring macOS/GTK, which confirm once per window) and return whether
/// the user approved. Whole-window close paths (title-bar X, Alt+F4,
/// close_window) previously skipped this check entirely; the per-surface
/// close path (Ctrl+Shift+W) still confirms separately in Surface.close.
/// When the last tab has already been closed (tab_count == 0) there is
/// nothing to confirm, so this returns true silently.
pub fn confirmCloseIfNeeded(self: *Window) bool {
    var needs = false;
    outer: for (0..self.tab_count) |i| {
        var it = self.tab_trees[i].iterator();
        while (it.next()) |entry| {
            const surface = entry.view;
            if (surface.core_surface_ready and
                surface.core_surface.needsConfirmQuit())
            {
                needs = true;
                break :outer;
            }
        }
    }
    if (!needs) return true;

    const result = w32.MessageBoxW(
        self.hwnd,
        std.unicode.utf8ToUtf16LeStringLiteral(
            "Processes are still running in this window.\nClose anyway?",
        ),
        product.name_w,
        w32.MB_OKCANCEL | w32.MB_ICONWARNING | w32.MB_DEFBUTTON2,
    );
    return result == w32.IDOK;
}

/// Close the whole window, unless one of its panes is delivering an input
/// event to the core. A key binding such as close_window runs inside one,
/// and so does a modal dialog that a binding or a click opened, whose loop
/// dispatches the messages of every window. The core and the input
/// handlers still use those panes afterwards, so the close waits until the
/// last such event ends (see Surface.deferClose).
pub fn closeOrDefer(self: *Window) void {
    // A window that is kept for undo is closed already.
    if (self.kept) return;
    var deferred = false;
    for (self.tab_trees[0..self.tab_count]) |*tree| {
        var panes = tree.iterator();
        while (panes.next()) |entry| {
            if (entry.view.deferClose(.window)) deferred = true;
        }
    }
    if (deferred) {
        self.close_deferred = true;
        return;
    }
    if (!self.keepForUndo()) self.close();
}

/// Retry a deferred close from the message loop (see closeOrDefer).
pub fn requestDeferredClose(self: *Window) void {
    const hwnd = self.hwnd orelse return;
    if (w32.PostMessageW(hwnd, WM_CLOSE_DEFERRED, 0, 0) == 0) log.warn("could not post deferred window close", .{});
}

/// Clean up all tabs, then destroy the window. Owners that free the window
/// afterwards call this directly; the close paths use closeOrDefer.
/// OpenGL contexts and DCs must be released BEFORE DestroyWindow,
/// because Win32 destroys child HWNDs during DestroyWindow and the
/// OpenGL driver crashes if contexts are still active on destroyed windows.
pub fn close(self: *Window) void {
    // A window that is kept for undo is destroyed by dropping its step,
    // which calls this again through destroyKept.
    if (self.kept and !self.closing) {
        const app = self.app;
        app.dropUndoFor(self);
        // No step held it.
        if (std.mem.indexOfScalar(*Window, app.closed_windows.items, self) != null) self.destroyKept();
        return;
    }
    // Pane windows die with this window: release the undo steps that hold
    // them, and those that name this window.
    self.app.dropUndoFor(self);
    self.tab_overview.deinit();
    // First, cleanly shut down all surfaces (renderer/IO threads, WGL, DC).
    self.cleanupAllSurfaces();

    // Now safe to destroy the parent HWND (children already cleaned up).
    if (self.hwnd) |hwnd| {
        _ = w32.DestroyWindow(hwnd);
    }
}

/// Deinit and free all tab trees (which unrefs and frees surfaces).
fn cleanupAllSurfaces(self: *Window) void {
    // Releasing the first pane can synchronously dispatch focus and paint
    // while later panes are being released. Remove every tab from view first.
    const count = self.tab_count;
    self.tab_count = 0;
    for (self.tab_trees[0..count]) |*tree| {
        tree.deinit();
        tree.* = .empty;
    }
}

/// Handle WM_DESTROY: remove this window from the App's list,
/// free resources, and start the quit timer if no windows remain.
/// Surfaces are already cleaned up by close() before DestroyWindow.
fn onDestroy(self: *Window) void {
    const app = self.app;
    self.tab_overview.deinit();
    self.tab_canvas.deinit();
    if (self.tab_bar_hwnd) |bar| {
        _ = w32.SetWindowLongPtrW(bar, w32.GWLP_USERDATA, 0);
        self.tab_bar_hwnd = null;
    }
    if (self.chrome_hwnd) |chrome| {
        _ = w32.SetWindowLongPtrW(chrome, w32.GWLP_USERDATA, 0);
        self.chrome_hwnd = null;
    }

    // Quick terminal windows are managed by QuickTerminal, not the windows list.
    if (self.is_quick_terminal) {
        if (self.tab_font) |font| {
            _ = w32.DeleteObject(font);
            self.tab_font = null;
        }
        self.hwnd = null;
        // QuickTerminal handles the rest of cleanup (freeing self, quit timer).
        if (app.quick_terminal) |qt| {
            qt.onWindowDestroyed();
        }
        return;
    }

    // Remove from App's window list.
    for (app.windows.items, 0..) |w, i| {
        if (w == self) {
            _ = app.windows.orderedRemove(i);
            break;
        }
    }

    // Clean up Window-level resources.
    if (self.tab_font) |font| {
        _ = w32.DeleteObject(font);
        self.tab_font = null;
    }
    self.hwnd = null;
    // A window that was kept for undo left the list when it was hidden.
    const was_kept = self.kept;

    // Free the Window allocation.
    app.core_app.alloc.destroy(self);

    // If no windows remain (and no quick terminal), start the quit timer.
    if (!was_kept and app.windows.items.len == 0 and app.quick_terminal == null) {
        app.startQuitTimer();
    }
}

/// Window procedure for the redirected chrome child.
/// GWLP_USERDATA stores a *Window pointer.
pub fn chromeWndProc(
    hwnd: w32.HWND,
    msg: u32,
    wparam: usize,
    lparam: isize,
) callconv(.winapi) isize {
    const userdata = w32.GetWindowLongPtrW(hwnd, w32.GWLP_USERDATA);
    if (userdata == 0) return w32.DefWindowProcW(hwnd, msg, wparam, lparam);
    const window: *Window = @ptrFromInt(@as(usize, @bitCast(userdata)));
    switch (msg) {
        w32.WM_NCHITTEST => return @intCast(w32.HTTRANSPARENT),
        w32.WM_COMMAND => {
            const parent = window.hwnd orelse return 0;
            return w32.SendMessageW(parent, msg, wparam, lparam);
        },
        WM_PAINT_TAB_BAR => {
            window.tab_paint_pending = false;
            window.paintTabBar(hwnd);
            return 0;
        },
        w32.WM_PAINT => {
            var ps: w32.PAINTSTRUCT = undefined;
            if (w32.BeginPaint(hwnd, &ps)) |dc| {
                if (window.tab_bar_hwnd != hwnd) window.paintDividers(dc);
                _ = w32.EndPaint(hwnd, &ps);
            }
            return 0;
        },
        w32.WM_ERASEBKGND => return 1,
        else => return w32.DefWindowProcW(hwnd, msg, wparam, lparam),
    }
}

pub fn windowWndProc(
    hwnd: w32.HWND,
    msg: u32,
    wparam: usize,
    lparam: isize,
) callconv(.winapi) isize {
    const userdata = w32.GetWindowLongPtrW(hwnd, w32.GWLP_USERDATA);
    const window: *Window = if (userdata != 0)
        @ptrFromInt(@as(usize, @bitCast(userdata)))
    else
        return w32.DefWindowProcW(hwnd, msg, wparam, lparam);

    // Once the last tab is closed and WM_CLOSE has been posted, drop any
    // input messages still queued for this window. They could otherwise
    // mutate state (allocate, capture mouse, start drags) on a window
    // about to be destroyed. WM_CLOSE/WM_DESTROY/paint/size still flow
    // through so close itself can complete cleanly.
    if (window.closing) switch (msg) {
        w32.WM_LBUTTONDOWN,
        w32.WM_LBUTTONUP,
        w32.WM_LBUTTONDBLCLK,
        w32.WM_RBUTTONUP,
        w32.WM_MBUTTONDOWN,
        w32.WM_MOUSEMOVE,
        w32.WM_MOUSELEAVE,
        w32.WM_MOUSEWHEEL,
        w32.WM_MOUSEHWHEEL,
        w32.WM_KEYDOWN,
        w32.WM_KEYUP,
        w32.WM_SYSKEYDOWN,
        w32.WM_SYSKEYUP,
        w32.WM_CHAR,
        w32.WM_SETFOCUS,
        w32.WM_SETCURSOR,
        => return w32.DefWindowProcW(hwnd, msg, wparam, lparam),
        else => {},
    };

    switch (msg) {
        WM_FOCUS_TERMINAL => {
            if (window.canNavigateTo(hwnd) and w32.SetForegroundWindow(hwnd) != 0) {
                // Use the current selected tab and split, even if a tab was
                // moved or closed after the navigation request was posted.
                if (window.getActiveSurface()) |s| {
                    if (s.core_surface_ready) _ = w32.SetFocus(s.hwnd);
                }
            }
            return 0;
        },
        WM_TOGGLE_TAB_OVERVIEW => {
            window.tab_overview.toggle(window) catch |err| {
                log.warn("unable to open tab overview err={}", .{err});
            };
            return 0;
        },
        WM_REFRESH_PANE_STATUS => {
            window.status_refresh_pending = false;
            @import("PaneStatus.zig").refresh(window) catch |err| log.warn("pane status refresh failed err={}", .{err});
            return 0;
        },
        WM_REFRESH_TAB_OVERVIEW => {
            window.overview_refresh_pending = false;
            window.tab_overview.refresh();
            return 0;
        },
        w32.WM_SETTINGCHANGE => {
            // Windows broadcasts settings changes to top-level windows.
            for (window.tab_trees[0..window.tab_count]) |*tree| {
                var it = tree.iterator();
                while (it.next()) |entry| {
                    if (entry.view.scrollbar) |sb| sb.configure(sb.policy);
                }
            }
            if (window.app.effectiveWindowTheme() == .system or window.app.config._conditional_set.contains(.theme)) {
                window.updateTheme();
                window.app.requestColorSchemeSync();
            }
            return w32.DefWindowProcW(hwnd, msg, wparam, lparam);
        },
        w32.WM_DWMCOMPOSITIONCHANGED => {
            window.applyComposition() catch |err| log.warn("composition setup failed: {}", .{err});
            window.invalidateTabBar();
            window.layoutSplits();
            return 0;
        },
        w32.WM_WINDOWPOSCHANGED => {
            const position: *const w32.WINDOWPOS = @ptrFromInt(@as(usize, @bitCast(lparam)));
            const z_order_changed = position.flags & w32.SWP_NOZORDER == 0;
            const visibility_changed = position.flags & (w32.SWP_SHOWWINDOW | w32.SWP_HIDEWINDOW) != 0;
            const result = w32.DefWindowProcW(hwnd, msg, wparam, lparam);
            if (z_order_changed) window.positionTabBar(window.isVisible());
            if (visibility_changed) window.updateDragHandles();
            return result;
        },
        w32.WM_DPICHANGED => {
            const suggested: *const w32.RECT = @ptrFromInt(@as(usize, @bitCast(lparam)));
            window.handleDpiChange(@truncate(wparam), suggested);
            return 0;
        },
        w32.WM_GETOBJECT => {
            // Opt out of MSAA accessibility for OBJID_CLIENT on the
            // top-level window too. See the matching handler in
            // App.surfaceWndProc for the rationale: returning 0 here
            // prevents oleacc from creating an AccWrap proxy whose
            // later destruction can re-enter our WindowProc via
            // SetFocus and deadlock on a COM marshaling reply.
            if (w32.objectId(lparam) == w32.OBJID_CLIENT) return 0;
            return w32.DefWindowProcW(hwnd, msg, wparam, lparam);
        },
        w32.WM_TIMER => {
            if (wparam == TAB_REVEAL_TIMER_ID) {
                const idx = window.pendingTabIndex() orelse {
                    window.cancelPendingTabReveal(null);
                    return 0;
                };
                if (window.tabFramesReady(idx) or w32.GetTickCount64() >= window.tab_reveal_deadline_ms) {
                    window.showSelectedTab(window.displayedTabIndex() orelse idx, idx);
                } else {
                    // Retry a visibility notification that could not enter the renderer mailbox.
                    const tree = window.tab_trees[idx];
                    var panes = tree.iterator();
                    while (panes.next()) |entry| {
                        if (tree.zoomed) |zoomed| if (entry.handle != zoomed) continue;
                        entry.view.setVisible(true);
                    }
                }
                return 0;
            }
            if (wparam == RESIZE_OVERLAY_TIMER_ID) {
                if (window.resize_overlay_hwnd) |h| _ = w32.ShowWindow(h, w32.SW_HIDE);
                _ = w32.KillTimer(hwnd, RESIZE_OVERLAY_TIMER_ID);
                return 0;
            }
            return w32.DefWindowProcW(hwnd, msg, wparam, lparam);
        },

        w32.WM_CTLCOLORSTATIC => {
            // Dark theming for the STATIC popups owned by this window
            // (hovered-URL link preview, resize overlay). Static controls
            // send this to their owner, i.e. here — not to surfaceWndProc.
            const hdc_static: w32.HDC = @ptrFromInt(wparam);
            _ = w32.SetTextColor(hdc_static, w32.RGB(220, 220, 220));
            _ = w32.SetBkColor(hdc_static, w32.RGB(45, 45, 45));
            if (window.app.bg_brush) |brush| {
                return @bitCast(@intFromPtr(@as(*const anyopaque, @ptrCast(brush))));
            }
            return w32.DefWindowProcW(hwnd, msg, wparam, lparam);
        },

        w32.WM_SHOWWINDOW => {
            window.requestStatusRefresh();
            // ShowWindow sends this before updating WS_VISIBLE, so use its
            // new state rather than querying the old native style. This also
            // covers quick-terminal animation completion and app hide/show.
            window.setActiveTabVisible(wparam != 0 and w32.IsIconic(hwnd) == 0);
            window.positionTabBar(wparam != 0 and w32.IsIconic(hwnd) == 0);
            return w32.DefWindowProcW(hwnd, msg, wparam, lparam);
        },

        w32.WM_SIZE => {
            // Minimizing does not hide child surface HWNDs, so tell the core
            // to stop rendering the active tab while minimized. Return early:
            // the client rect is 0x0 while minimized, so re-laying-out would
            // both re-mark the surfaces visible (undoing the occlusion) and
            // collapse the grid, and the resize overlay would flash offscreen.
            if (wparam == w32.SIZE_MINIMIZED) {
                window.setActiveTabVisible(false);
                window.positionTabBar(false);
                return 0;
            }
            if (wparam == w32.SIZE_RESTORED or wparam == w32.SIZE_MAXIMIZED) {
                window.setActiveTabVisible(window.isVisible());
            }
            window.handleResize();
            return 0;
        },
        w32.WM_POWERBROADCAST => {
            // After system sleep/resume nothing else kicks a re-present:
            // the renderer has no vsync/power awareness, so without this
            // the last pre-sleep frame can stay on screen stale (the same
            // bug as microsoft/terminal#14483). Invalidate every surface
            // in the active tab; the surface WM_PAINT handler validates
            // and wakes the renderer thread, driving a full re-present
            // through the existing pipeline. Both resume events may
            // arrive for a single resume; the redundant invalidation is
            // harmless. Return TRUE per the message contract.
            if (wparam == w32.PBT_APMRESUMEAUTOMATIC or
                wparam == w32.PBT_APMRESUMESUSPEND)
            {
                if (window.active_tab < window.tab_count) {
                    var it = window.tab_trees[window.active_tab].iterator();
                    while (it.next()) |entry| {
                        if (entry.view.hwnd) |h| _ = w32.InvalidateRect(h, null, 0);
                    }
                }
                return 1;
            }
            return w32.DefWindowProcW(hwnd, msg, wparam, lparam);
        },
        w32.WM_MOVE => {
            window.updateDragHandles();
            window.requestStatusRefresh();
            window.positionTabBar(window.isVisible());
            // Top-level move: child surface HWNDs do NOT receive WM_MOVE
            // (their position relative to the parent is unchanged), but the
            // scrollbar is a screen-positioned popup that must follow its
            // owner. Reposition every surface's scrollbar across all tabs
            // so hidden tabs don't surface a stale position when activated.
            for (0..window.tab_count) |i| {
                var it = window.tab_trees[i].iterator();
                while (it.next()) |entry| {
                    if (entry.view.scrollbar) |sb| _ = sb.repositionAndResize();
                }
            }
            return w32.DefWindowProcW(hwnd, msg, wparam, lparam);
        },
        w32.WM_GETMINMAXINFO => {
            // Apply user-configured size limits if any. lparam points
            // to a MINMAXINFO the OS will consult for resize clamping.
            if (window.min_track_w > 0 or window.min_track_h > 0 or
                window.max_track_w > 0 or window.max_track_h > 0)
            {
                const mmi: *w32.MINMAXINFO = @ptrFromInt(@as(usize, @bitCast(lparam)));
                if (window.min_track_w > 0) mmi.ptMinTrackSize.x = window.min_track_w;
                if (window.min_track_h > 0) mmi.ptMinTrackSize.y = window.min_track_h;
                if (window.max_track_w > 0) mmi.ptMaxTrackSize.x = window.max_track_w;
                if (window.max_track_h > 0) mmi.ptMaxTrackSize.y = window.max_track_h;
                return 0;
            }
            // No limits → fall through to DefWindowProc.
            return w32.DefWindowProcW(hwnd, msg, wparam, lparam);
        },
        w32.WM_ENTERSIZEMOVE => {
            if (window.tab_count > 0) {
                var it = window.tab_trees[window.active_tab].iterator();
                while (it.next()) |entry| entry.view.in_live_resize = true;
            }
            return 0;
        },
        w32.WM_EXITSIZEMOVE => {
            if (window.tab_count > 0) {
                var it = window.tab_trees[window.active_tab].iterator();
                while (it.next()) |entry| entry.view.in_live_resize = false;
            }
            return 0;
        },
        w32.WM_CLOSE => {
            // Title-bar X / Alt+F4 / close_all_windows land here. Confirm
            // once for the whole window if any tab has a running process.
            // A window that is kept for undo is closed already.
            if (window.kept) return 0;
            if (!window.close_deferred and !window.confirmCloseIfNeeded()) return 0;
            window.closeOrDefer();
            return 0;
        },
        WM_CLOSE_DEFERRED => {
            if (window.close_deferred) window.closeOrDefer();
            return 0;
        },
        w32.WM_DESTROY => {
            _ = w32.SetWindowLongPtrW(hwnd, w32.GWLP_USERDATA, 0);
            window.onDestroy();
            return 0;
        },
        w32.WM_PAINT => {
            var ps: w32.PAINTSTRUCT = undefined;
            if (w32.BeginPaint(hwnd, &ps)) |_| _ = w32.EndPaint(hwnd, &ps);
            window.invalidateTabBar();
            return 0;
        },
        w32.WM_COMMAND => {
            const notification: u16 = @intCast((wparam >> 16) & 0xFFFF);
            const control_id: u16 = @intCast(wparam & 0xFFFF);
            // Tab rename Edit lost focus — commit (standard Win32
            // convention, matches Explorer file rename and Edge tabs).
            // Esc still cancels via the message-loop intercept that
            // catches VK_ESCAPE before it reaches the Edit.
            if (control_id == RENAME_EDIT_ID and notification == w32.EN_KILLFOCUS) {
                window.finishTabRename();
                return 0;
            }
            return w32.DefWindowProcW(hwnd, msg, wparam, lparam);
        },
        w32.WM_SETFOCUS => {
            // Forward keyboard focus to the active child surface.
            // Without this, keyboard input stays on the parent and
            // is never delivered to the terminal.
            if (window.getActiveSurface()) |s| {
                if (s.hwnd) |h| _ = w32.SetFocus(h);
            }
            return 0;
        },
        w32.WM_ERASEBKGND => return 1,
        w32.WM_MBUTTONDOWN => {
            const x: i16 = @truncate(lparam & 0xFFFF);
            const y: i16 = @truncate((lparam >> 16) & 0xFFFF);
            if (window.tab_bar_visible and y >= 0 and y < window.tabBarHeight()) {
                window.handleTabBarMiddleClick(x, y);
                return 0;
            }
            return w32.DefWindowProcW(hwnd, msg, wparam, lparam);
        },
        w32.WM_LBUTTONDOWN => {
            const x: i32 = @as(i16, @truncate(lparam & 0xFFFF));
            const y: i32 = @as(i16, @truncate((lparam >> 16) & 0xFFFF));
            if (window.hitTestDivider(x, y)) |hit| {
                window.startDividerDrag(hit.handle, hit.layout);
                return 0;
            }
            if (y < window.tabBarHeight()) {
                window.handleTabBarClick(@truncate(x), @truncate(y));
            }
            return 0;
        },
        w32.WM_LBUTTONUP => {
            if (window.dragging_split) {
                window.endDividerDrag();
                return 0;
            }
            if (window.drag_tab >= 0) {
                window.drag_tab = -1;
                window.drag_active = false;
                _ = w32.ReleaseCapture();
                return 0;
            }
            return 0;
        },
        w32.WM_LBUTTONDBLCLK => {
            const x: i32 = @as(i16, @truncate(lparam & 0xFFFF));
            const y: i32 = @as(i16, @truncate((lparam >> 16) & 0xFFFF));
            // Double-click on tab bar starts inline rename
            if (y < window.tabBarHeight()) {
                for (0..window.tab_count) |i| {
                    const rect = window.tab_rects[i];
                    if (x >= rect.left and x < rect.right) {
                        window.startTabRename(i);
                        return 0;
                    }
                }
                return 0;
            }
            if (window.hitTestDivider(x, y)) |hit| {
                window.tab_trees[window.active_tab].resizeInPlace(hit.handle, @as(f16, 0.5));
                window.layoutSplits();
                return 0;
            }
            return 0;
        },
        w32.WM_RBUTTONUP => {
            const x: i16 = @truncate(lparam & 0xFFFF);
            const y: i16 = @truncate((lparam >> 16) & 0xFFFF);
            if (y < window.tabBarHeight()) {
                window.handleTabBarRightClick(x, y);
                return 0;
            }
            return w32.DefWindowProcW(hwnd, msg, wparam, lparam);
        },
        w32.WM_MOUSEMOVE => {
            const x: i32 = @as(i16, @truncate(lparam & 0xFFFF));
            const y: i32 = @as(i16, @truncate((lparam >> 16) & 0xFFFF));
            if (window.dragging_split) {
                window.updateDividerDrag(x, y);
                return 0;
            }
            // Handle tab drag reorder
            if (window.drag_tab >= 0) {
                const xi16: i16 = @truncate(x);
                const dx = if (xi16 > window.drag_start_x) xi16 - window.drag_start_x else window.drag_start_x - xi16;
                if (!window.drag_active and dx > 5) {
                    window.drag_active = true;
                }
                if (window.drag_active and window.tab_count > 1) {
                    const from: usize = @intCast(window.drag_tab);
                    const target = tabDragTarget(window.tab_rects[0..window.tab_count], x);
                    if (target != from) {
                        window.moveTabTo(from, target);
                        window.drag_tab = @intCast(target);
                        if (window.hwnd) |h| _ = w32.UpdateWindow(h);
                    }
                }
                return 0;
            }
            if (y < window.tabBarHeight()) {
                window.handleTabBarMouseMove(@truncate(x), @truncate(y));
            }
            return 0;
        },
        w32.WM_SETCURSOR => {
            var pt: w32.POINT = undefined;
            if (w32.GetCursorPos_(&pt) != 0) {
                if (window.hwnd) |h| _ = w32.ScreenToClient(h, &pt);
                if (window.hitTestDivider(pt.x, pt.y)) |hit| {
                    const cursor_id: usize = if (hit.layout == .horizontal) w32.IDC_SIZEWE else w32.IDC_SIZENS;
                    if (w32.LoadCursorW(null, cursor_id)) |cursor| {
                        _ = w32.SetCursor(cursor);
                    }
                    return 1;
                }
            }
            return w32.DefWindowProcW(hwnd, msg, wparam, lparam);
        },
        w32.WM_MOUSELEAVE => {
            window.handleTabBarMouseLeave();
            return 0;
        },
        w32.WM_ACTIVATEAPP => {
            // The foreground may be a different Ghostty window or its
            // inspector. Stop flashing as soon as the app receives focus.
            if (wparam != 0 and window.bell_attention) {
                window.bell_attention = false;
                flashTaskbar(hwnd, w32.FLASHW_STOP);
            }
            return w32.DefWindowProcW(hwnd, msg, wparam, lparam);
        },
        w32.WM_ACTIVATE => {
            const activated = @as(u16, @truncate(wparam & 0xFFFF));
            if (activated == w32.WA_INACTIVE and window.is_quick_terminal) {
                if (window.app.quick_terminal) |qt| {
                    qt.onFocusLost();
                }
                return 0;
            }
            return w32.DefWindowProcW(hwnd, msg, wparam, lparam);
        },
        else => return w32.DefWindowProcW(hwnd, msg, wparam, lparam),
    }
}
