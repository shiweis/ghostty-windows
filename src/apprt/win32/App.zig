//! Win32 application runtime. Manages the Win32 window class, message loop,
//! and surface (window) lifecycle.
const App = @This();

const std = @import("std");
const product = @import("product.zig");
const Allocator = std.mem.Allocator;
const apprt = @import("../../apprt.zig");
const configpkg = @import("../../config.zig");
const Config = configpkg.Config;
const CoreApp = @import("../../App.zig");
const CoreSurface = @import("../../Surface.zig");
const internal_os = @import("../../os/main.zig");
const global = @import("../../global.zig");

const QuickTerminal = @import("QuickTerminal.zig");
const Surface = @import("Surface.zig");
const Window = @import("Window.zig");
const Accessibility = @import("Accessibility.zig");
const TabOverview = @import("TabOverview.zig");
const PaneDrag = @import("PaneDrag.zig");
const Notifications = @import("Notifications.zig");
const Updater = @import("Updater.zig");
const Inspector = @import("Inspector.zig");
const SplitTree = @import("../../datastruct/split_tree.zig").SplitTree;
const w32 = @import("win32.zig");
const UntrustedUrl = @import("UntrustedUrl.zig");
const Undo = @import("Undo.zig");

const OpenUrlRequest = struct {
    kind: apprt.action.OpenUrl.Kind,
    url: []u8,

    fn deinit(self: *OpenUrlRequest, alloc: Allocator) void {
        alloc.free(self.url);
        alloc.destroy(self);
    }
};

const build_config = @import("../../build_config.zig");
const input = @import("../../input.zig");

/// A registered global system hotkey: the RegisterHotKey id and the binding
/// action to perform when WM_HOTKEY delivers that id.
const GlobalHotkey = struct { id: i32, action: input.Binding.Action };

const log = std.log.scoped(.win32);

/// OpenGL draws happen on the renderer thread, not the app thread.
pub const must_draw_from_app_thread = false;

/// Custom window message used to wake up the message loop so that
/// core_app.tick() is called.
const WM_APP_WAKEUP: u32 = w32.WM_APP + 1;

/// The core holds the renderer lock during open_url, and ShellExecuteW pumps
/// messages whose handlers take that lock, so the URL is opened later.
const WM_APP_OPEN_URL: u32 = w32.WM_APP + 4;
const WM_APP_REFRESH_PALETTE: u32 = w32.WM_APP + 21;

/// Timer ID for the quit-after-last-window-closed delay.
const QUIT_TIMER_ID: usize = 1;
const TICK_TIMER_ID: usize = 2;
/// Fires at the nearest deadline of an undo or redo step.
const UNDO_TIMER_ID: usize = 6;
/// Applies an undo (wparam 0) or redo (wparam 1) step from the message loop.
const WM_APP_UNDO: u32 = w32.WM_APP + 24;

/// Window class for the top-level container (GDI painting, no CS_OWNDC).
pub const WINDOW_CLASS_NAME = std.unicode.utf8ToUtf16LeStringLiteral("GhosttyWindow");

/// Window class for terminal surfaces (OpenGL via WGL, needs CS_OWNDC).
pub const TERMINAL_CLASS_NAME = std.unicode.utf8ToUtf16LeStringLiteral("GhosttyTerminal");

/// Window class for GDI chrome that fills only regions outside terminal HWNDs.
pub const CHROME_CLASS_NAME = std.unicode.utf8ToUtf16LeStringLiteral("GhosttyChrome");

/// Window class for the message-only HWND (WM_APP_WAKEUP, WM_TIMER).
pub const MSG_CLASS_NAME = std.unicode.utf8ToUtf16LeStringLiteral("GhosttyMsg");
/// The core application.
core_app: *CoreApp,
selection_clipboard: @import("Clipboard.zig").Selection = .{},

/// The configuration for the application. Loaded during init and
/// updated in response to config_change actions.
config: Config,

/// A command changes the appearance for this process, including future windows.
window_theme_override: apprt.action.WindowTheme = .config,
color_scheme_sync_pending: bool = false,

/// A message-only window used to receive WM_APP_WAKEUP.
/// This is not a visible window; it just participates in the message loop.
msg_hwnd: ?w32.HWND = null,
/// A tick is posted or scheduled and has not started, so that it will see
/// every message sent until then.
wakeup_pending: std.atomic.Value(bool) = .init(false),
/// When the last tick ended.
last_tick: ?std.Io.Timestamp = null,

/// The HINSTANCE for this module.
hinstance: w32.HINSTANCE,

/// Window class atoms from RegisterClassExW.
class_atom: u16 = 0,
terminal_class_atom: u16 = 0,
overview_class_atom: u16 = 0,
pane_drag_class_atom: u16 = 0,
pane_drag_capture: ?w32.HWND = null,
inspector_class_atom: u16 = 0,
chrome_class_atom: u16 = 0,
msg_class_atom: u16 = 0,

/// List of active Window containers (tabbed windows).
windows: std.ArrayList(*Window) = .empty,
/// Windows that were closed and are hidden until their undo step expires.
closed_windows: std.ArrayList(*Window) = .empty,
/// Undo and redo steps for window, tab and split operations.
undo: Undo.Stack(Window.UndoOp) = .{},

/// The visible palette receives coalesced refreshes after surface and
/// config changes, outside core callbacks and native window destruction.
active_palette: ?w32.HWND = null,
palette_refresh_pending: bool = false,

/// What a click on the update balloon on screen does.
update_click: UpdateClick = .nothing,

/// Brush for opaque fallback surfaces.
bg_brush: ?w32.HBRUSH = null,

/// Quit timer state, mirroring GTK's three-state approach:
/// - off: no quit pending
/// - active: timer is running (waiting for delay to expire)
/// - expired: delay has elapsed, quit on next tick
quit_timer_state: enum { off, active, expired } = .off,

/// Whether quit has been requested.
quit_requested: bool = false,
quit_confirmation_pending: bool = false,

/// The quick terminal instance (if active).
quick_terminal: ?*QuickTerminal = null,

/// Registered global system hotkeys (RegisterHotKey). Maps the id delivered in
/// WM_HOTKEY back to the binding action to perform. Generalized from the old
/// single quick-terminal hotkey to every keybind flagged `global:`.
global_hotkeys: std.ArrayList(GlobalHotkey) = .empty,
next_tab_id: u64 = 1,
custom_tab_colors: [16]u32 = @splat(0xffffff),

/// Cached ITaskbarList3 for taskbar-button progress (OSC 9;4), created lazily
/// on first progress_report. Null until then / if COM creation fails.
taskbar: ?*w32.ITaskbarList3 = null,

notifications: Notifications = .{},
/// Whether CoInitializeEx has been called on the main thread.
com_initialized: bool = false,

/// A surface is registered before its core is initialized, and native
/// dialogs can return after it has closed.
pub fn findReadySurface(self: *App, id: u64) ?*Surface {
    for (self.core_app.surfaces.items) |surface| {
        if (surface.core_surface_ready and !surface.parent_window.closing and surface.core_surface.id == id) return surface;
    }
    return null;
}

/// Set the state that closing a pane, a tab or a window reads, for a test
/// fixture that leaves the App undefined. Undo is off: a close releases its
/// panes at once.
pub fn initCloseStateForTest(self: *App) void {
    self.undo = .{};
    self.windows = .empty;
    self.closed_windows = .empty;
    self.msg_hwnd = null;
    self.quick_terminal = null;
    self.config.@"undo-timeout" = .{ .duration = 0 };
}

pub fn undoValid(self: *App, op: *const Window.UndoOp) bool {
    return Window.validUndoOp(self, op);
}

pub fn undoApply(self: *App, op: Window.UndoOp) ?Window.UndoOp {
    return Window.applyUndoOp(self, op);
}

pub fn undoDrop(self: *App, op: Window.UndoOp) void {
    Window.dropUndoOp(self, op);
}

fn undoTimeoutMs(self: *const App) u64 {
    return self.config.@"undo-timeout".asMilliseconds();
}

/// Record one operation as its own step, or as part of the open step.
/// Takes ownership of `op`: with a zero `undo-timeout`, or when it cannot be
/// stored, the operation is dropped, which ends the sessions it holds.
pub fn recordUndo(self: *App, op: Window.UndoOp) void {
    self.beginUndoStep();
    self.undo.record(self.core_app.alloc, self, op);
    self.endUndoStep();
}

/// Open a step that collects the operations recorded until endUndoStep.
pub fn beginUndoStep(self: *App) void {
    self.undo.begin();
}

pub fn endUndoStep(self: *App) void {
    self.undo.commit(self.core_app.alloc, self, w32.GetTickCount64(), self.undoTimeoutMs());
    if (self.undo.open_depth == 0) {
        self.undoSweep();
        self.armUndoTimer();
    }
}

/// Handle the `undo` or `redo` action: report whether a step is waiting, and
/// apply it from the message loop. A binding runs inside an input event of a
/// pane that the step may close.
pub fn requestUndo(self: *App, side: Undo.Side) bool {
    const now = w32.GetTickCount64();
    self.expireUndo(now);
    if (!self.undo.has(side)) return false;
    const hwnd = self.msg_hwnd orelse return self.applyUndo(side, now);
    return w32.PostMessageW(hwnd, WM_APP_UNDO, @backingInt(side), 0) != 0;
}

/// Apply the newest step of `side` and return whether one was applied.
pub fn applyUndo(self: *App, side: Undo.Side, now_ms: u64) bool {
    const alloc = self.core_app.alloc;
    self.undo.expire(alloc, self, now_ms);
    // A step can take a pane out of its tab, and the pane then ends with the
    // step. A pane that is delivering an input event must stay, as a close
    // waits for the event (see Surface.deferClose). A prompt that such an
    // event opened dispatches this request from its own message loop.
    if (self.inputEventOpen()) return false;
    const applied = self.undo.apply(alloc, self, side, now_ms, self.undoTimeoutMs());
    self.undoSweep();
    self.armUndoTimer();
    return applied;
}

/// Whether a pane of any tab is delivering an input event.
fn inputEventOpen(self: *const App) bool {
    const open = struct {
        fn in(window: *const Window) bool {
            for (window.tab_trees[0..window.tab_count]) |*tree| {
                var it = tree.iterator();
                while (it.next()) |entry| {
                    if (entry.view.input_event_depth > 0) return true;
                }
            }
            return false;
        }
    };
    for (self.windows.items) |window| if (open.in(window)) return true;
    for (self.closed_windows.items) |window| if (open.in(window)) return true;
    if (self.quick_terminal) |qt| return open.in(qt.window);
    return false;
}

/// Drop the steps whose deadline has passed, which ends the sessions that
/// only they hold.
pub fn expireUndo(self: *App, now_ms: u64) void {
    self.undo.expire(self.core_app.alloc, self, now_ms);
    self.armUndoTimer();
}

fn armUndoTimer(self: *App) void {
    const hwnd = self.msg_hwnd orelse return;
    const deadline = self.undo.nextDeadline() orelse {
        _ = w32.KillTimer(hwnd, UNDO_TIMER_ID);
        return;
    };
    const wait = @min(@max(deadline -| w32.GetTickCount64(), w32.USER_TIMER_MINIMUM), std.math.maxInt(i32));
    _ = w32.SetTimer(hwnd, UNDO_TIMER_ID, @intCast(wait), null);
}

/// Drop every step. Used before a change that moves panes between tabs
/// without recording a step, which the steps could not be applied after.
pub fn clearUndo(self: *App) void {
    self.undo.clear(self.core_app.alloc, self);
    self.armUndoTimer();
}

/// Whether GhostWin keeps running once `window` is closed, so that a window
/// kept for undo can still be restored. The macOS app decides the same way:
/// a window is restorable until the application quits.
pub fn keepsRunningWithout(self: *const App, window: *const Window) bool {
    for (self.windows.items) |other| {
        if (other != window and !other.closing) return true;
    }
    if (self.quick_terminal != null) return true;
    if (!self.config.@"quit-after-last-window-closed") return true;
    return self.config.@"quit-after-last-window-closed-delay" != null;
}

/// Drop every step that names `window` or holds a pane that is its child.
/// Pane windows are destroyed with their top-level window.
pub fn dropUndoFor(self: *App, window: *Window) void {
    const touches = struct {
        fn tree(target: *Window, held: *const SplitTree(Surface)) bool {
            var it = held.iterator();
            while (it.next()) |entry| {
                if (entry.view.parent_window == target) return true;
            }
            return false;
        }
        fn op(target: *Window, held: *const Window.UndoOp) bool {
            return switch (held.*) {
                .tree => |*t| tree(target, &t.tree),
                .tab_insert => |*t| t.window == target or tree(target, &t.tree),
                .tab_remove => false,
                .window_hide => |w| w == target,
                // A pane of a kept window can be shown in another window
                // after a move (see Window.transferPane).
                .window_show => |w| w == target or for (w.tab_trees[0..w.tab_count]) |*t| {
                    if (tree(target, t)) break true;
                } else false,
            };
        }
    };
    self.undo.dropIf(self.core_app.alloc, self, window, touches.op);
}

/// Hide every held pane that is in no visible tab, and lay out the windows.
/// Recording and applying never hide a pane themselves: a pane can be in two
/// trees until a step is complete.
pub fn undoSweep(self: *App) void {
    const hide = struct {
        fn tree(held: *const SplitTree(Surface)) void {
            var it = held.iterator();
            while (it.next()) |entry| {
                if (entry.view.isKept()) entry.view.hideKept();
            }
        }
        fn op(_: *App, held: *const Window.UndoOp) void {
            switch (held.*) {
                .tree => |*t| tree(&t.tree),
                .tab_insert => |*t| tree(&t.tree),
                .tab_remove, .window_show, .window_hide => {},
            }
        }
    };
    self.undo.each(self, hide.op);
    for (self.windows.items) |window| self.undoLayout(window);
    if (self.quick_terminal) |qt| self.undoLayout(qt.window);
}

fn undoLayout(_: *App, window: *Window) void {
    const hwnd = window.hwnd orelse return;
    // A minimized window has no client area to lay out; its panes keep
    // their sizes until it is restored (see the WM_SIZE handler).
    if (window.closing or w32.IsIconic(hwnd) != 0) return;
    window.layoutSplits();
}

pub fn requestPaletteRefresh(self: *App) void {
    if (self.active_palette == null or self.palette_refresh_pending) return;
    const hwnd = self.msg_hwnd orelse return;
    self.palette_refresh_pending = w32.PostMessageW(hwnd, WM_APP_REFRESH_PALETTE, 0, 0) != 0;
}

pub fn init(
    self: *App,
    core_app: *CoreApp,
    opts: struct {},
) !void {
    _ = opts;

    const hinstance = w32.GetModuleHandleW(null) orelse
        return error.Win32Error;

    // Load the configuration for this application.
    const alloc = core_app.alloc;
    var config = Config.load(alloc) catch |err| err: {
        log.err("failed to load config: {}", .{err});
        var def: Config = try .default(alloc);
        errdefer def.deinit();
        try def.addDiagnosticFmt(
            "error loading user configuration: {}",
            .{err},
        );
        break :err def;
    };
    errdefer config.deinit();

    // Keep a configured-color brush for terminal surfaces using opaque fallback.
    const bg = config.background;
    const bg_brush = w32.CreateSolidBrush(w32.RGB(bg.r, bg.g, bg.b));

    self.* = .{
        .core_app = core_app,
        .config = config,
        .hinstance = hinstance,
        .bg_brush = bg_brush,
    };

    // Register the window container class (GDI painting, no CS_OWNDC).
    // CS_DBLCLKS is required to receive WM_LBUTTONDBLCLK for divider equalize.
    // Application icon, loaded from the embedded resource. Falls back
    // to the default app icon if missing (only happens with unusual
    // build configs that strip the .rc file).
    const app_icon = w32.LoadIconW(hinstance, w32.IDI_GHOSTTY) orelse
        w32.LoadIconW(null, w32.IDI_APPLICATION);

    const wc = w32.WNDCLASSEXW{
        .cbSize = @sizeOf(w32.WNDCLASSEXW),
        .style = w32.CS_DBLCLKS,
        .lpfnWndProc = &Window.windowWndProc,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .hInstance = hinstance,
        .hIcon = app_icon,
        .hCursor = w32.LoadCursorW(null, w32.IDC_ARROW),
        .hbrBackground = null,
        .lpszMenuName = null,
        .lpszClassName = WINDOW_CLASS_NAME,
        .hIconSm = app_icon,
    };

    self.class_atom = w32.RegisterClassExW(&wc);
    if (self.class_atom == 0) return error.Win32Error;
    errdefer if (self.class_atom != 0) {
        _ = w32.UnregisterClassW(WINDOW_CLASS_NAME, self.hinstance);
    };

    // Register the terminal surface class (OpenGL via WGL, needs CS_OWNDC).
    const tc = w32.WNDCLASSEXW{
        .cbSize = @sizeOf(w32.WNDCLASSEXW),
        .style = w32.CS_OWNDC,
        .lpfnWndProc = &surfaceWndProc,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .hInstance = hinstance,
        .hIcon = app_icon,
        .hCursor = w32.LoadCursorW(null, w32.IDC_ARROW),
        .hbrBackground = null,
        .lpszMenuName = null,
        .lpszClassName = TERMINAL_CLASS_NAME,
        .hIconSm = app_icon,
    };

    self.terminal_class_atom = w32.RegisterClassExW(&tc);
    if (self.terminal_class_atom == 0) return error.Win32Error;
    errdefer if (self.terminal_class_atom != 0) {
        _ = w32.UnregisterClassW(TERMINAL_CLASS_NAME, self.hinstance);
    };
    const cc = w32.WNDCLASSEXW{
        .cbSize = @sizeOf(w32.WNDCLASSEXW),
        .style = w32.CS_DBLCLKS,
        .lpfnWndProc = &Window.chromeWndProc,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .hInstance = hinstance,
        .hIcon = app_icon,
        .hCursor = w32.LoadCursorW(null, w32.IDC_ARROW),
        .hbrBackground = null,
        .lpszMenuName = null,
        .lpszClassName = CHROME_CLASS_NAME,
        .hIconSm = app_icon,
    };
    self.chrome_class_atom = w32.RegisterClassExW(&cc);
    if (self.chrome_class_atom == 0) return error.Win32Error;
    errdefer if (self.chrome_class_atom != 0) {
        _ = w32.UnregisterClassW(CHROME_CLASS_NAME, self.hinstance);
    };

    self.inspector_class_atom = try Inspector.registerClass(hinstance);
    errdefer _ = w32.UnregisterClassW(Inspector.class_name, hinstance);

    self.pane_drag_class_atom = try PaneDrag.registerClass(hinstance);
    errdefer _ = w32.UnregisterClassW(PaneDrag.class_name, hinstance);
    self.overview_class_atom = try TabOverview.registerClass(hinstance);
    errdefer _ = w32.UnregisterClassW(TabOverview.class_name, hinstance);

    // Register the message-only window class (WM_APP_WAKEUP, WM_TIMER).
    const mc = w32.WNDCLASSEXW{
        .cbSize = @sizeOf(w32.WNDCLASSEXW),
        .style = 0,
        .lpfnWndProc = &msgWndProc,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .hInstance = hinstance,
        .hIcon = null,
        .hCursor = null,
        .hbrBackground = null,
        .lpszMenuName = null,
        .lpszClassName = MSG_CLASS_NAME,
        .hIconSm = null,
    };

    self.msg_class_atom = w32.RegisterClassExW(&mc);
    if (self.msg_class_atom == 0) return error.Win32Error;
    errdefer if (self.msg_class_atom != 0) {
        _ = w32.UnregisterClassW(MSG_CLASS_NAME, self.hinstance);
    };

    // Create a message-only window for receiving WM_APP_WAKEUP.
    // HWND_MESSAGE makes it a message-only window (invisible, no rendering).
    self.msg_hwnd = w32.CreateWindowExW(
        0,
        MSG_CLASS_NAME,
        std.unicode.utf8ToUtf16LeStringLiteral("GhosttyMsg"),
        0, // no style needed
        0,
        0,
        0,
        0,
        w32.HWND_MESSAGE,
        null,
        hinstance,
        null,
    );
    if (self.msg_hwnd == null) return error.Win32Error;

    // Store self pointer in msg_hwnd's GWLP_USERDATA for msgWndProc access
    _ = w32.SetWindowLongPtrW(self.msg_hwnd.?, w32.GWLP_USERDATA, @bitCast(@intFromPtr(self)));

    // Register global hotkey for quick terminal (if configured).
    self.registerGlobalHotkey();

    // Check for updates in the background now and once a day.
    self.startUpdate(.automatic);
    _ = w32.SetTimer(self.msg_hwnd.?, UPDATE_CHECK_TIMER_ID, Updater.timer_interval_ms, null);
}

pub const ChromeColors = struct {
    bg: Config.Color,
    fg: Config.Color,

    pub fn mix(self: ChromeColors, weight: u8) u32 {
        const bg = self.bg;
        const fg = self.fg;
        const foreground: u16 = weight;
        const background: u16 = 255 - foreground;
        return w32.RGB(
            @intCast((@as(u16, bg.r) * background + @as(u16, fg.r) * foreground + 127) / 255),
            @intCast((@as(u16, bg.g) * background + @as(u16, fg.g) * foreground + 127) / 255),
            @intCast((@as(u16, bg.b) * background + @as(u16, fg.b) * foreground + 127) / 255),
        );
    }
};

pub fn chromeColors(self: *const App) ChromeColors {
    // Preserve the configured terminal colors when using the configured chrome.
    if (self.window_theme_override == .config) return .{ .bg = self.config.background, .fg = self.config.foreground };
    return if (self.windowThemeIsDark())
        .{ .bg = .{ .r = 30, .g = 30, .b = 30 }, .fg = .{ .r = 225, .g = 225, .b = 225 } }
    else
        .{ .bg = .{ .r = 248, .g = 248, .b = 248 }, .fg = .{ .r = 28, .g = 28, .b = 28 } };
}

pub fn effectiveWindowTheme(self: *const App) Config.WindowTheme {
    return switch (self.window_theme_override) {
        .config => self.config.@"window-theme",
        .system => .system,
        .light => .light,
        .dark => .dark,
    };
}

pub fn windowThemeIsDark(self: *const App) bool {
    return switch (self.effectiveWindowTheme()) {
        .light => false,
        .dark => true,
        .system => !Window.systemUsesLightTheme(),
        .auto, .ghostty => if (self.config._conditional_set.contains(.theme))
            // The background itself depends on the scheme in this case.
            !Window.systemUsesLightTheme()
        else
            self.config.background.toTerminalRGB().perceivedLuminance() < 0.5,
    };
}

// A scheme change can reload the config, so dispatch it outside Win32
// callbacks and after any in-progress config or surface initialization.
pub fn requestColorSchemeSync(self: *App) void {
    if (self.color_scheme_sync_pending) return;
    self.color_scheme_sync_pending = true;
    self.wakeup();
}

fn syncColorScheme(self: *App) !void {
    self.color_scheme_sync_pending = false;
    const scheme: apprt.ColorScheme = if (self.windowThemeIsDark()) .dark else .light;
    try self.core_app.colorSchemeEvent(self, scheme);
    for (self.core_app.surfaces.items) |surface| {
        if (surface.core_surface_ready) try surface.core_surface.colorSchemeCallback(scheme);
    }
}

test "window theme session action applies the conditional theme and isolates surface config" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var dir = testing.tmpDir(.{});
    defer dir.cleanup();
    try dir.dir.writeFile(testing.io, .{ .sub_path = "light", .data = "background = #ffffff" });
    try dir.dir.writeFile(testing.io, .{ .sub_path = "dark", .data = "background = #111111" });
    const light = try dir.dir.realPathFileAlloc(testing.io, "light", alloc);
    defer alloc.free(light);
    const dark = try dir.dir.realPathFileAlloc(testing.io, "dark", alloc);
    defer alloc.free(dark);
    const themes = try std.fmt.allocPrint(alloc, "--theme=light:{s},dark:{s}", .{ light, dark });
    defer alloc.free(themes);

    var core: CoreApp = undefined;
    try core.init(alloc);
    defer core.deinit();
    var app: App = .{
        .core_app = &core,
        .config = try Config.default(alloc),
        .hinstance = undefined,
    };
    defer app.config.deinit();
    defer if (app.bg_brush) |brush| {
        _ = w32.DeleteObject(@ptrCast(brush));
    };
    var args = @import("../../cli.zig").args.sliceIterator(&.{ themes, "--window-theme=light" });
    try app.config.loadIter(alloc, &args);
    try app.config.finalize();
    try core.performAction(&app, .{ .set_window_theme = .dark });
    try app.syncColorScheme();
    try testing.expectEqual(.dark, core.config_conditional_state.theme);
    try testing.expect(!app.color_scheme_sync_pending);
    try testing.expectEqual(Config.Color{ .r = 17, .g = 17, .b = 17 }, app.config.background);
    try testing.expectEqual(.light, app.config.@"window-theme");

    const surface = try alloc.create(Surface);
    defer alloc.destroy(surface);
    surface.* = .{ .app = &app };
    surface.core_surface.rt_surface = surface;
    var unrelated = try Config.default(alloc);
    defer unrelated.deinit();
    unrelated.@"window-theme" = .system;
    try testing.expect(try app.performAction(.{ .surface = &surface.core_surface }, .config_change, .{ .config = &unrelated }));

    try core.performAction(&app, .{ .set_window_theme = .config });
    try app.syncColorScheme();
    try testing.expectEqual(.light, core.config_conditional_state.theme);
    try testing.expectEqual(Config.Color{ .r = 255, .g = 255, .b = 255 }, app.config.background);
}

fn initialLogicalDimension(total: u32, padding: u32, scale: f32) u32 {
    return total -| padding + @as(u32, @intFromFloat(@ceil(@as(f32, @floatFromInt(padding)) / scale)));
}

pub fn run(self: *App) !void {
    try self.syncColorScheme();

    if (self.config.@"initial-window") {
        const alloc = self.core_app.alloc;
        const window = blk: {
            const initial = try alloc.create(Window);
            errdefer alloc.destroy(initial);
            try initial.init(self, .{});
            errdefer initial.deinit();
            try self.windows.append(alloc, initial);
            break :blk initial;
        };
        _ = try window.addTab();
    } else if (self.quit_timer_state == .expired) {
        // A background launch has no window to close. Keep global bindings
        // available, while honoring an explicitly configured startup delay.
        self.stopQuitTimer();
    }

    // Enter the Win32 message loop
    var msg: w32.MSG = undefined;
    loop: while (true) {
        // A nested dialog can consume the wakeup. Keep the pending state on
        // the app and apply it when control returns to the main message loop.
        if (self.color_scheme_sync_pending)
            self.syncColorScheme() catch |err| log.warn("color scheme update failed: {}", .{err});

        // Bindings can run under the renderer lock. Check prompt state and
        // enter the modal dialog only after the action has returned.
        if (self.quit_confirmation_pending) {
            const quit = self.confirmQuitIfNeeded();
            self.quit_confirmation_pending = false;
            if (quit) break;
        }

        const result = w32.GetMessageW(&msg, null, 0, 0);
        if (result == 0) {
            // WM_QUIT received. Check if it's still wanted — stopQuitTimer()
            // resets quit_requested if a new surface opened after
            // PostQuitMessage was called (e.g. during startup).
            // GetMessageW consumes the quit flag, so the next call will
            // block normally for real messages.
            if (!self.quit_requested) continue;
            break;
        }
        if (result < 0) return error.Win32Error;
        if (self.quit_requested) {
            // GetMessageW already removed this message from the queue.
            self.discardOpenUrlRequest(msg);
            break;
        }

        if (msg.message == w32.WM_KEYDOWN and msg.wParam == w32.VK_ESCAPE) {
            if (self.pane_drag_capture) |handle| {
                _ = w32.SendMessageW(handle, w32.WM_CANCELMODE, 0, 0);
                continue;
            }
        }

        // Dispatch a global hotkey to its bound action.
        if (msg.message == w32.WM_HOTKEY) {
            const id: i32 = @intCast(msg.wParam);
            for (self.global_hotkeys.items) |hk| {
                if (hk.id != id) continue;
                // apprt.App is this win32 App, so `self` is the rt_app.
                self.core_app.performAllAction(self, hk.action) catch |err| {
                    log.warn("global hotkey action failed err={}", .{err});
                };
                break;
            }
            continue;
        }

        // Overview controls belong to TabOverview, not Surface. Route them
        // before the legacy popup code interprets the parent's userdata.
        // Include hidden controls so queued keys cannot reach that cast.
        if (msg.hwnd) |hwnd| {
            for (self.windows.items) |win| {
                if (!win.tab_overview.ownsInput(hwnd)) continue;
                if (msg.message == w32.WM_KEYDOWN) {
                    if (!win.tab_overview.active) continue :loop;
                    const vk: u16 = @truncate(msg.wParam);
                    if (win.tab_overview.handleKey(hwnd, vk)) continue :loop;
                    const ctrl = w32.GetKeyState(@as(i32, w32.VK_CONTROL)) < 0;
                    const shift = w32.GetKeyState(@as(i32, w32.VK_SHIFT)) < 0;
                    // A bare modifier press is how ctrl/shift+click starts in the list.
                    if (ctrl and !isModifierVk(vk) and (shift or !isEditShortcutVk(vk))) {
                        win.tab_overview.hide(true);
                        if (win.getActiveSurface()) |surface|
                            surface.handleKeyEvent(msg.wParam, msg.lParam, .press);
                        continue :loop;
                    }
                }
                if (w32.IsDialogMessageW(win.tab_overview.hwnd.?, &msg) == 0) {
                    _ = w32.TranslateMessage(&msg);
                    _ = w32.DispatchMessageW(&msg);
                }
                continue :loop;
            }
        }

        // Intercept keystrokes destined for popup edit controls so
        // Enter/Escape/Arrow keys can be handled by our code.
        if (msg.message == w32.WM_KEYDOWN and msg.hwnd != null) {
            const vk: u16 = @intCast(msg.wParam & 0xFFFF);

            // Check if this edit is a tab rename edit
            if (vk == w32.VK_RETURN or vk == w32.VK_ESCAPE) {
                for (self.windows.items) |win| {
                    if (win.rename_edit != null and win.rename_edit.? == msg.hwnd) {
                        if (vk == w32.VK_RETURN) {
                            win.finishTabRename();
                        } else {
                            win.cancelTabRename();
                        }
                        continue :loop;
                    }
                }
            }

            // Find the parent surface of this edit control
            if (self.popupSurface(msg.hwnd.?)) |surface| {
                if (surface.search_active and surface.search_edit == msg.hwnd) {
                    if (surface.handleSearchKey(vk)) continue;
                }
                if (surface.palette_active and surface.palette_edit == msg.hwnd) {
                    if (surface.handlePaletteKey(vk)) continue;
                }
            }

            // Bubble global keybindings from popup edit controls (tab
            // rename, command palette, search) up to the surface so that
            // e.g. `Ctrl+Shift+P` while renaming actually toggles the
            // palette instead of being eaten by the Edit. Excludes
            // Ctrl-only A/C/V/X/Y/Z so standard text-edit shortcuts keep
            // working inside the popup.
            const ctrl_held = w32.GetKeyState(@as(i32, w32.VK_CONTROL)) < 0;
            const shift_held = w32.GetKeyState(@as(i32, w32.VK_SHIFT)) < 0;
            const route_key = ctrl_held and (shift_held or !isEditShortcutVk(vk));
            if (route_key) {
                const target_surface: ?*Surface = blk: {
                    // Tab rename edit lives on the Window, not a surface.
                    // Commit (not cancel) — matches standard Win32 inline
                    // rename convention (Explorer, Edge): any action that
                    // takes focus away saves the typed title.
                    for (self.windows.items) |win| {
                        if (win.rename_edit != null and win.rename_edit.? == msg.hwnd) {
                            win.finishTabRename();
                            break :blk win.getActiveSurface();
                        }
                    }
                    // Palette/search edits are children of a surface HWND.
                    const surface = self.popupSurface(msg.hwnd.?) orelse break :blk null;
                    if (surface.palette_active and surface.palette_edit == msg.hwnd) {
                        surface.setCommandPaletteActive(false);
                        break :blk surface;
                    }
                    if (surface.search_active and surface.search_edit == msg.hwnd) {
                        surface.setSearchActive(false, &[_:0]u8{});
                        break :blk surface;
                    }
                    break :blk null;
                };
                if (target_surface) |s| {
                    s.handleKeyEvent(msg.wParam, msg.lParam, .press);
                    continue :loop;
                }
            }
        }

        self.dispatchMessage(&msg);
    }
}

/// Translate (unless the surface does it) and dispatch one message.
fn dispatchMessage(self: *const App, msg: *const w32.MSG) void {
    if (self.translatesMessage(msg)) _ = w32.TranslateMessage(msg);
    _ = w32.DispatchMessageW(msg);
}

/// Whether the message loop passes `msg` to TranslateMessage.
///
/// Skip TranslateMessage for keyboard events on terminal surface
/// windows: handleKeyEvent (and sendWin32InputEventWithNative in Win32
/// input mode) calls ToUnicode directly, and TranslateMessage's internal
/// ToUnicodeEx mutates the same per-queue dead-key state — racing
/// it broke dead-key composition on ABNT2 (`~`+`a` → `~a`). Edit
/// controls (search, palette, tab rename) still need it.
fn translatesMessage(self: *const App, msg: *const w32.MSG) bool {
    switch (msg.message) {
        w32.WM_KEYDOWN, w32.WM_KEYUP, w32.WM_SYSKEYDOWN, w32.WM_SYSKEYUP => {},
        else => return true,
    }

    // The virtual key is the low word, as in handleKeyEvent.
    const vk = msg.wParam & 0xFFFF;

    // Keys claimed by the IME arrive as VK_PROCESSKEY and MUST
    // go through TranslateMessage: that is what forwards them to
    // the IME (ImmTranslateMessage) to generate the
    // WM_IME_STARTCOMPOSITION/WM_IME_COMPOSITION messages and
    // drive the candidate window. Skipping it made CJK input
    // dead. This does not disturb the ToUnicode dead-key state:
    // handleKeyEvent never calls ToUnicode for VK_PROCESSKEY.
    if (vk == w32.VK_PROCESSKEY) return true;

    // Text injected with SendInput(KEYEVENTF_UNICODE) arrives as
    // VK_PACKET: the emoji panel, voice typing, touch and on-screen
    // keyboards, AutoHotkey. The key message does not hold the
    // character; only TranslateMessage turns it into WM_CHAR, which
    // handleCharEvent sends on. handleKeyEvent never calls ToUnicode
    // for VK_PACKET, so the dead-key state still has one owner.
    if (vk == w32.VK_PACKET) return true;

    const h = msg.hwnd orelse return true;
    const atom: u16 = @truncate(w32.GetClassLongW(h, w32.GCW_ATOM));
    return atom == 0 or atom != self.terminal_class_atom;
}

pub fn terminate(self: *App) void {
    self.stopQuitTimer();
    self.notifications.deinit(self.core_app.alloc, self.notificationSink());

    // Unregister all global hotkeys.
    for (self.global_hotkeys.items) |hk| _ = w32.UnregisterHotKey(null, hk.id);
    self.global_hotkeys.deinit(self.core_app.alloc);

    // Release the taskbar COM object if we created one.
    if (self.taskbar) |tb| {
        tb.Release();
        self.taskbar = null;
    }

    // Destroy quick terminal if active.
    if (self.quick_terminal) |qt| {
        qt.deinit();
        self.quick_terminal = null;
    }

    self.removeUpdateIcon();
    if (self.msg_hwnd) |hwnd| {
        // Clear GWLP_USERDATA before destroying so msgWndProc sees
        // userdata=0 and falls through to DefWindowProc for any
        // messages during destruction (e.g. WM_DESTROY).
        _ = w32.SetWindowLongPtrW(hwnd, w32.GWLP_USERDATA, 0);
        self.discardPendingOpenUrls();
        _ = w32.DestroyWindow(hwnd);
        self.msg_hwnd = null;
    }

    // Deinit and free all Window containers.
    const alloc = self.core_app.alloc;
    // The undo steps hold panes and hidden windows of their own.
    self.undo.clear(alloc, self);
    std.debug.assert(self.closed_windows.items.len == 0);
    self.closed_windows.deinit(alloc);
    for (self.windows.items) |window| {
        window.deinit();
        alloc.destroy(window);
    }
    self.windows.deinit(alloc);
    self.selection_clipboard.deinit();

    if (self.bg_brush) |brush| {
        _ = w32.DeleteObject(@ptrCast(brush));
        self.bg_brush = null;
    }

    if (self.msg_class_atom != 0) {
        _ = w32.UnregisterClassW(MSG_CLASS_NAME, self.hinstance);
        self.msg_class_atom = 0;
    }
    if (self.inspector_class_atom != 0) {
        _ = w32.UnregisterClassW(Inspector.class_name, self.hinstance);
        self.inspector_class_atom = 0;
    }
    if (self.chrome_class_atom != 0) {
        _ = w32.UnregisterClassW(CHROME_CLASS_NAME, self.hinstance);
        self.chrome_class_atom = 0;
    }

    if (self.terminal_class_atom != 0) {
        _ = w32.UnregisterClassW(TERMINAL_CLASS_NAME, self.hinstance);
        self.terminal_class_atom = 0;
    }
    if (self.pane_drag_class_atom != 0) {
        _ = w32.UnregisterClassW(PaneDrag.class_name, self.hinstance);
        self.pane_drag_class_atom = 0;
    }
    if (self.overview_class_atom != 0) {
        _ = w32.UnregisterClassW(TabOverview.class_name, self.hinstance);
        self.overview_class_atom = 0;
    }
    if (self.class_atom != 0) {
        _ = w32.UnregisterClassW(WINDOW_CLASS_NAME, self.hinstance);
        self.class_atom = 0;
    }

    self.config.deinit();
}

/// Wake up the message loop from any thread by posting a message
/// to the message-only window.
pub fn wakeup(self: *App) void {
    const hwnd = self.msg_hwnd orelse return;
    if (self.wakeup_pending.swap(true, .seq_cst)) return;
    if (w32.PostMessageW(hwnd, WM_APP_WAKEUP, 0, 0) == 0) self.wakeup_pending.store(false, .seq_cst);
}

fn confirmQuitIfNeeded(self: *App) bool {
    for (self.core_app.surfaces.items) |surface| {
        if (!surface.core_surface_ready or !surface.core_surface.needsConfirmQuit()) continue;
        // A closed pane that waits for its undo step was confirmed when it
        // closed.
        if (surface.isKept()) continue;
        // A task-modal dialog with no owner disables all of our windows.
        return w32.MessageBoxW(
            null,
            std.unicode.utf8ToUtf16LeStringLiteral("Quit " ++ product.name ++ " and close all terminal sessions?"),
            product.name_w,
            w32.MB_OKCANCEL | w32.MB_ICONWARNING | w32.MB_DEFBUTTON2 | w32.MB_TASKMODAL,
        ) == w32.IDOK;
    }
    return true;
}

fn gotoWindow(self: *App, target: apprt.Target, direction: apprt.action.GotoWindow) bool {
    const windows = self.windows.items;
    if (windows.len == 0) return false;
    const surface = switch (target) {
        .surface => |s| s,
        .app => self.core_app.focusedSurface(),
    };
    const origin = if (surface) |s| s.rt_surface.parent_window else null;
    // The quick terminal is managed separately. From it (or with no focused
    // window), start at the first or last normal window in creation order.
    var index = if (origin) |w| std.mem.indexOfScalar(*Window, windows, w) else null;
    for (0..windows.len) |_| {
        const next = switch (direction) {
            .next => if (index) |i| (i + 1) % windows.len else 0,
            .previous => if (index) |i| (if (i == 0) windows.len - 1 else i - 1) else windows.len - 1,
        };
        const window = windows[next];
        if (window == origin) break;
        if (window.requestNavigationFocus()) return true;
        index = next;
    }
    return false;
}

/// IPC from external processes. Not yet implemented for Win32.
pub fn performIpc(
    _: Allocator,
    _: apprt.ipc.Target,
    comptime action: apprt.ipc.Action.Key,
    _: apprt.ipc.Action.Value(action),
) !bool {
    return false;
}

pub fn performAction(
    self: *App,
    target: apprt.Target,
    comptime action: apprt.Action.Key,
    value: apprt.Action.Value(action),
) !bool {
    switch (action) {
        .quit, .close_all_windows => {
            if (!self.quit_confirmation_pending) {
                self.quit_confirmation_pending = true;
                self.wakeup();
            }
            return true;
        },

        .new_window => {
            const opacity_mode: Window.OpacityMode = switch (target) {
                .app => .configured,
                .surface => |cs| cs.rt_surface.parent_window.opacity_mode,
            };

            const alloc = self.core_app.alloc;
            const window = alloc.create(Window) catch |err| {
                log.err("failed to allocate new window err={}", .{err});
                return true;
            };
            window.init(self, .{ .opacity_mode = opacity_mode }) catch |err| {
                log.err("failed to init new window err={}", .{err});
                alloc.destroy(window);
                return true;
            };
            self.windows.append(alloc, window) catch |err| {
                log.err("failed to track new window err={}", .{err});
                window.deinit();
                alloc.destroy(window);
                return true;
            };
            _ = window.addTab() catch |err| {
                log.err("failed to add tab to new window err={}", .{err});
                return true;
            };
            self.recordUndo(.{ .window_hide = window });
            return true;
        },

        .set_title => {
            switch (target) {
                .app => {},
                .surface => |core_surface| {
                    const rt_surface = core_surface.rt_surface;
                    rt_surface.setTitle(value.title);
                },
            }
            return true;
        },

        .ring_bell => {
            if (target != .surface) return false;
            target.surface.rt_surface.ringBell();
            return true;
        },

        .quit_timer => {
            switch (value) {
                .start => self.startQuitTimer(),
                .stop => self.stopQuitTimer(),
            }
            return true;
        },

        .set_window_theme => {
            self.window_theme_override = value;
            for (self.windows.items) |window| window.updateTheme();
            for (self.closed_windows.items) |window| window.updateTheme();
            if (self.quick_terminal) |qt| qt.window.updateTheme();
            self.requestColorSchemeSync();
            return true;
        },

        .config_change => {
            self.requestPaletteRefresh();
            // A surface can have a different effective config. Its reload must
            // not replace the app config that the core is still iterating.
            if (target == .surface) {
                const surface = target.surface.rt_surface;
                surface.configureSplitTint(value.config);
                surface.bell.closeAudio();
                if (surface.bell.ringing) surface.updateBellIndicators();
                if (surface.scrollbar) |sb| {
                    sb.configure(value.config.scrollbar);
                    sb.setTheme(value.config.background.toTerminalRGB(), value.config.foreground.toTerminalRGB());
                }
                return true;
            }
            // Update our stored config with the new one.
            if (value.config.clone(self.core_app.alloc)) |new_config| {
                self.config.deinit();
                self.config = new_config;

                // Recreate the background brush from the new config.
                if (self.bg_brush) |old_brush| {
                    _ = w32.DeleteObject(@ptrCast(old_brush));
                }
                const bg = new_config.background;
                self.bg_brush = w32.CreateSolidBrush(w32.RGB(bg.r, bg.g, bg.b));

                // Refresh DWM chrome (dark/light, caption color) on
                // every live window so a config reload that changes
                // the background color updates the title bar.
                for (self.windows.items) |w| w.onConfigChange();
                for (self.closed_windows.items) |w| w.onConfigChange();

                // Re-register global hotkeys against the new keybinds.
                for (self.global_hotkeys.items) |hk| _ = w32.UnregisterHotKey(null, hk.id);
                self.global_hotkeys.clearRetainingCapacity();
                self.registerGlobalHotkey();

                // Update quick terminal config.
                if (self.quick_terminal) |qt| {
                    qt.onConfigChange(&self.config);
                }
            } else |err| {
                log.err("error updating app config err={}", .{err});
            }
            return true;
        },

        .toggle_fullscreen => {
            switch (target) {
                .app => {},
                .surface => |core_surface| {
                    core_surface.rt_surface.toggleFullscreen();
                },
            }
            return true;
        },

        .toggle_maximize => {
            switch (target) {
                .app => {},
                .surface => |core_surface| {
                    if (core_surface.rt_surface.parent_window.hwnd) |hwnd| {
                        if (w32.IsZoomed(hwnd) != 0) {
                            _ = w32.ShowWindow(hwnd, w32.SW_RESTORE);
                        } else {
                            _ = w32.ShowWindow(hwnd, w32.SW_MAXIMIZE);
                        }
                    }
                },
            }
            return true;
        },

        .close_window => {
            switch (target) {
                .app => {},
                .surface => |core_surface| {
                    // Close the entire window (all tabs), not just one tab.
                    // Confirm first if any tab still has a running process,
                    // unless the close is already confirmed and waiting.
                    const win = core_surface.rt_surface.parent_window;
                    if (win.close_deferred or win.confirmCloseIfNeeded()) win.closeOrDefer();
                },
            }
            return true;
        },

        .open_config => {
            const config_path = configpkg.edit.openPath(
                self.core_app.alloc,
            ) catch |err| {
                log.err("failed to get config path: {}", .{err});
                return false;
            };
            defer self.core_app.alloc.free(config_path);

            return switch (value) {
                .os_open => self.openConfigWithOs(config_path),
                .new_window => (try self.openConfigInNewWindow(config_path)) or
                    self.openConfigWithOs(config_path),
            };
        },

        .scrollbar => {
            switch (target) {
                .app => {},
                .surface => |core_surface| {
                    core_surface.rt_surface.setScrollbar(value);
                },
            }
            return true;
        },

        .mouse_shape => {
            switch (target) {
                .app => {},
                .surface => |core_surface| {
                    core_surface.rt_surface.setMouseShape(value);
                },
            }
            return true;
        },

        .open_url => {
            // Deferred via WM_APP_OPEN_URL; the handler owns the copy.
            if (value.url.len == 0) return true;
            const hwnd = self.msg_hwnd orelse return true;
            const alloc = self.core_app.alloc;
            const owned = alloc.dupe(u8, value.url) catch {
                log.warn("oom allocating url to open", .{});
                return true;
            };
            const request = alloc.create(OpenUrlRequest) catch {
                alloc.free(owned);
                return true;
            };
            request.* = .{ .kind = value.kind, .url = owned };
            if (w32.PostMessageW(hwnd, WM_APP_OPEN_URL, @intFromPtr(request), 0) == 0) {
                request.deinit(alloc);
            }
            return true;
        },

        .mouse_over_link => {
            // Show the hovered URL in a small status bubble at the bottom
            // of the surface (cursor shape is handled by mouse_shape).
            switch (target) {
                .app => {},
                .surface => |core_surface| {
                    core_surface.rt_surface.setMouseOverLink(value.url);
                },
            }
            return true;
        },

        .start_search => {
            switch (target) {
                .app => {},
                .surface => |core_surface| {
                    core_surface.rt_surface.setSearchActive(true, value.needle);
                },
            }
            return true;
        },

        .end_search => {
            switch (target) {
                .app => {},
                .surface => |core_surface| {
                    core_surface.rt_surface.setSearchActive(false, "");
                },
            }
            return true;
        },

        .search_total => {
            switch (target) {
                .app => {},
                .surface => |core_surface| {
                    core_surface.rt_surface.setSearchTotal(value.total);
                },
            }
            return true;
        },

        .search_selected => {
            switch (target) {
                .app => {},
                .surface => |core_surface| {
                    core_surface.rt_surface.setSearchSelected(value.selected);
                },
            }
            return true;
        },

        .desktop_notification => {
            self.showDesktopNotification(target, value.title, value.body);
            return true;
        },

        .new_tab => {
            // Add a new tab to the parent window of the focused surface.
            switch (target) {
                .app => {},
                .surface => |core_surface| {
                    const parent = core_surface.rt_surface.parent_window;
                    _ = parent.addTab() catch |err| {
                        log.err("failed to add new tab err={}", .{err});
                    };
                },
            }
            return true;
        },

        .close_tab => {
            switch (target) {
                .app => {},
                .surface => |core_surface| {
                    core_surface.rt_surface.parent_window.closeTabMode(
                        value,
                        core_surface.rt_surface,
                    );
                },
            }
            return true;
        },

        .goto_tab => {
            switch (target) {
                .app => {},
                .surface => |core_surface| {
                    _ = core_surface.rt_surface.parent_window.selectTab(value);
                },
            }
            return true;
        },

        .set_tab_title => {
            if (target != .surface) return false;
            const surface = target.surface.rt_surface;
            const win = surface.parent_window;
            const idx = win.findTabIndex(surface) orelse return false;
            win.setTabTitle(idx, value.title);
            return true;
        },

        .set_window_title => {
            switch (target) {
                .app => return false,
                .surface => |core_surface| {
                    core_surface.rt_surface.parent_window.setWindowTitle(value.title);
                },
            }
            return true;
        },

        .move_tab => {
            switch (target) {
                .app => {},
                .surface => |core_surface| {
                    core_surface.rt_surface.parent_window.moveTab(value.amount);
                },
            }
            return true;
        },

        .move_tab_to_new_window => {
            return switch (target) {
                .app => false,
                .surface => |core_surface| try core_surface.rt_surface.parent_window
                    .moveTabToNewWindow(core_surface.rt_surface),
            };
        },

        .toggle_tab_overview => {
            return switch (target) {
                .app => false,
                .surface => |surface| surface.rt_surface.parent_window.requestToggleTabOverview(),
            };
        },

        .initial_size => {
            if (target != .surface) return false;
            const surface = target.surface.rt_surface;
            const window = surface.parent_window;
            if (window.tab_count != 0 or window.is_quick_terminal) return false;
            // The core sends the grid in points with the padding in pixels.
            // Defer until the first tab has its final strip and gutter.
            const padding = target.surface.size.padding;
            const scale = surface.scale;
            window.initial_size = .{
                .width = initialLogicalDimension(value.width, padding.left + padding.right, scale),
                .height = initialLogicalDimension(value.height, padding.top + padding.bottom, scale),
            };
            return true;
        },

        .resize_window => {
            return switch (target) {
                .app => false,
                .surface => |core| core.rt_surface.parent_window.resizeSurface(core.rt_surface, value),
            };
        },

        .reload_config => {
            // Reload config and push to the core, which triggers
            // config_change actions on all surfaces.
            const alloc = self.core_app.alloc;
            if (value.soft) {
                // Soft reload: re-apply existing config (for conditional state changes)
                switch (target) {
                    .app => try self.core_app.updateConfig(self, &self.config),
                    .surface => |surface| try surface.updateConfig(&self.config),
                }
            } else {
                // Hard reload: read config from disk
                var new_config = Config.load(alloc) catch |err| {
                    log.err("failed to reload config: {}", .{err});
                    return true;
                };
                defer new_config.deinit();
                self.core_app.updateConfig(self, &new_config) catch |err| {
                    log.err("config update error: {}", .{err});
                    return true;
                };
                // A hard reload can change window-theme. Do not reschedule
                // from a soft reload caused by the scheme notification itself.
                self.requestColorSchemeSync();
            }
            return true;
        },

        .show_child_exited => {
            switch (target) {
                .app => {},
                .surface => |core_surface| {
                    const exit_code = value.exit_code;
                    if (exit_code != 0) {
                        // The program of a closed pane that waits for its
                        // undo step ended: report nothing.
                        if (core_surface.rt_surface.isKept()) return true;
                        // Show a message box including the actual exit code.
                        const hwnd_val = core_surface.rt_surface.parent_window.hwnd;
                        var utf8_buf: [128]u8 = undefined;
                        const msg_utf8 = std.mem.print(
                            &utf8_buf,
                            "The shell process exited with code {d}.",
                            .{exit_code},
                        ) catch "The shell process exited unexpectedly.";

                        var utf16_buf: [256]u16 = undefined;
                        const utf16_len = std.unicode.utf8ToUtf16Le(&utf16_buf, msg_utf8) catch {
                            _ = w32.MessageBoxW(
                                hwnd_val,
                                std.unicode.utf8ToUtf16LeStringLiteral("The shell process exited unexpectedly."),
                                product.name_w,
                                w32.MB_ICONWARNING,
                            );
                            return true;
                        };
                        utf16_buf[utf16_len] = 0;
                        _ = w32.MessageBoxW(
                            hwnd_val,
                            @ptrCast(&utf16_buf),
                            product.name_w,
                            w32.MB_ICONWARNING,
                        );
                    }
                },
            }
            return true;
        },

        .toggle_window_decorations => {
            switch (target) {
                .app => {},
                .surface => |core_surface| {
                    core_surface.rt_surface.toggleWindowDecorations();
                },
            }
            return true;
        },

        .toggle_background_opacity => {
            switch (target) {
                .app => {},
                .surface => |core_surface| {
                    const window = core_surface.rt_surface.parent_window;
                    window.opacity_mode = if (window.opacity_mode == .configured)
                        .forced_opaque
                    else
                        .configured;
                    window.refreshOpacity();
                },
            }
            return true;
        },

        .goto_window => return self.gotoWindow(target, value),

        .reset_window_size => {
            switch (target) {
                .app => {},
                .surface => |core_surface| {
                    if (core_surface.rt_surface.parent_window.hwnd) |h| {
                        // Reset to default 800x600
                        var rect = w32.RECT{
                            .left = 0,
                            .top = 0,
                            .right = 800,
                            .bottom = 600,
                        };
                        _ = w32.AdjustWindowRectEx(&rect, w32.WS_OVERLAPPEDWINDOW, 0, 0);
                        _ = w32.SetWindowPos(
                            h,
                            null,
                            0,
                            0,
                            rect.right - rect.left,
                            rect.bottom - rect.top,
                            w32.SWP_NOZORDER | w32.SWP_NOMOVE,
                        );
                    }
                },
            }
            return true;
        },

        .copy_title_to_clipboard => {
            if (target != .surface) return false;
            const surface = target.surface.rt_surface;
            const content = surface.titleClipboardContent() orelse return false;
            try surface.setClipboard(.standard, &.{content}, false);
            return true;
        },

        .export_terminal_io => {
            if (target != .surface) return false;
            const surface = target.surface.rt_surface;
            if (surface.inspector) |inspector| return inspector.queueExport(value.contents);
            return self.exportTerminalIo(surface.parent_window.hwnd, value.contents);
        },

        .inspector => {
            if (target != .surface) return false;
            const surface = target.surface.rt_surface;
            if (!surface.core_surface_ready or surface.parent_window.closing) return false;
            if (surface.inspector) |inspector| {
                switch (value) {
                    .show => inspector.present(),
                    .toggle, .hide => inspector.close(),
                }
            } else if (value != .hide) {
                const inspector = try Inspector.create(surface);
                inspector.present();
            }
            return true;
        },

        .render_inspector => {
            if (target != .surface) return false;
            const inspector = target.surface.rt_surface.inspector orelse return false;
            inspector.queueRender();
            return true;
        },

        .render => {
            switch (target) {
                .app => {},
                .surface => |core_surface| {
                    if (core_surface.rt_surface.core_surface_ready) {
                        core_surface.rt_surface.core_surface.renderer_thread.wakeup.notify() catch {};
                    }
                },
            }
            return true;
        },

        .pwd => {
            if (target == .surface) try target.surface.rt_surface.setWorkingDirectory(value.pwd);
            return true;
        },

        .key_sequence, .key_table, .readonly => {
            if (target != .surface) return false;
            const surface = target.surface.rt_surface;
            switch (action) {
                .key_sequence => try surface.pane_status.keySequence(self.core_app.alloc, value),
                .key_table => try surface.pane_status.keyTable(self.core_app.alloc, value),
                .readonly => surface.pane_status.readonly = value == .on,
                else => unreachable,
            }
            surface.parent_window.requestStatusRefresh();
            return true;
        },

        .cell_size,
        // Platform-specific actions that don't apply on Windows:
        .secure_input, // macOS EnableSecureEventInput
        .show_gtk_inspector, // GTK-only
        .show_on_screen_keyboard, // GTK/mobile
        => return true,

        .undo => return self.requestUndo(.undo),
        .redo => return self.requestUndo(.redo),

        .renderer_health => {
            // Surface a warning when the GPU renderer degrades so a frozen
            // display is explainable (macOS shows an in-window message).
            switch (value) {
                .healthy => {},
                .unhealthy => {
                    self.showDesktopNotification(
                        .app,
                        "Renderer Unhealthy",
                        "The GPU renderer is in an unhealthy state; terminal output may stop updating.",
                    );
                },
            }
            return true;
        },

        .progress_report => {
            // Reflect shell/TUI progress (OSC 9;4) on the taskbar button, the
            // Windows equivalent of the macOS Dock progress. Gated on
            // progress-style; the win32 apprt has no progress bar of its own.
            if (!self.config.@"progress-style") return true;
            switch (target) {
                .app => {},
                .surface => |core_surface| {
                    // A closed pane that waits for its undo step reports
                    // no progress.
                    if (core_surface.rt_surface.isKept()) return true;
                    const hwnd = core_surface.rt_surface.parent_window.hwnd orelse
                        return true;
                    const tb = self.taskbarList() orelse return true;
                    switch (value.state) {
                        .remove => tb.SetProgressState(hwnd, w32.TBPF_NOPROGRESS),
                        .indeterminate => tb.SetProgressState(hwnd, w32.TBPF_INDETERMINATE),
                        .set => {
                            tb.SetProgressState(hwnd, w32.TBPF_NORMAL);
                            if (value.progress) |p| tb.SetProgressValue(hwnd, p, 100);
                        },
                        .@"error" => {
                            tb.SetProgressState(hwnd, w32.TBPF_ERROR);
                            if (value.progress) |p| tb.SetProgressValue(hwnd, p, 100);
                        },
                        .pause => {
                            tb.SetProgressState(hwnd, w32.TBPF_PAUSED);
                            if (value.progress) |p| tb.SetProgressValue(hwnd, p, 100);
                        },
                    }
                },
            }
            return true;
        },

        .color_change => {
            // Keep the configured color available for opaque presentation fallback.
            if (value.kind != .background) return true;
            if (self.bg_brush) |old_brush| {
                _ = w32.DeleteObject(@ptrCast(old_brush));
            }
            self.bg_brush = w32.CreateSolidBrush(w32.RGB(value.r, value.g, value.b));
            return true;
        },

        .size_limit => {
            switch (target) {
                .app => {},
                .surface => |core_surface| {
                    const win = core_surface.rt_surface.parent_window;
                    win.min_track_w = @intCast(value.min_width);
                    win.min_track_h = @intCast(value.min_height);
                    win.max_track_w = @intCast(value.max_width);
                    win.max_track_h = @intCast(value.max_height);
                },
            }
            return true;
        },

        .toggle_visibility => {
            // Hide all visible top-level Ghostty windows; if any are
            // already hidden, show + restore them. Equivalent to macOS
            // NSApp hide / show.
            var any_visible = false;
            for (self.windows.items) |w| {
                if (w.hwnd) |h| {
                    if (w32.IsWindowVisible_(h) != 0) {
                        any_visible = true;
                        break;
                    }
                }
            }
            for (self.windows.items) |w| {
                if (w.hwnd) |h| {
                    if (any_visible) {
                        _ = w32.ShowWindow(h, w32.SW_HIDE);
                    } else {
                        _ = w32.ShowWindow(h, w32.SW_SHOWNOACTIVATE);
                    }
                }
            }
            // The quick terminal manages its own visibility separately.
            return true;
        },

        .float_window => {
            // Toggle WS_EX_TOPMOST so the window stays above non-topmost
            // windows. Equivalent to macOS NSWindow.level = .floating.
            switch (target) {
                .app => {},
                .surface => |core_surface| {
                    const win_hwnd = core_surface.rt_surface.parent_window.hwnd orelse return true;
                    const ex = w32.GetWindowLongPtrW(win_hwnd, w32.GWL_EXSTYLE);
                    const is_topmost = (ex & @as(isize, w32.WS_EX_TOPMOST)) != 0;
                    const want: bool = switch (value) {
                        .on => true,
                        .off => false,
                        .toggle => !is_topmost,
                    };
                    if (want == is_topmost) return true;
                    const insert_after = if (want) w32.HWND_TOPMOST else w32.HWND_NOTOPMOST;
                    _ = w32.SetWindowPos(
                        win_hwnd,
                        insert_after,
                        0,
                        0,
                        0,
                        0,
                        w32.SWP_NOMOVE | w32.SWP_NOSIZE | w32.SWP_NOACTIVATE,
                    );
                },
            }
            return true;
        },

        .command_finished => {
            // The core emits this for every finished command; all gating is
            // apprt-side (config notify-on-command-finish*), matching the
            // GTK and macOS runtimes.
            switch (target) {
                .app => {},
                .surface => |core_surface| {
                    const settings = core_surface.config.bell;
                    switch (settings.finish_mode) {
                        .never => return true,
                        .unfocused => if (core_surface.focused) return true,
                        .always => {},
                    }
                    if (value.duration.lte(settings.finish_after)) return true;
                    const act = settings.finish_action;
                    if (act.bell) core_surface.rt_surface.ringBell();
                    if (act.notify) {
                        const title: []const u8 = if (value.exit_code) |code|
                            (if (code == 0) "Command Succeeded" else "Command Failed")
                        else
                            "Command Finished";
                        var body_buf: [128]u8 = undefined;
                        const body: []const u8 = if (value.exit_code) |code|
                            std.mem.print(
                                &body_buf,
                                "Command took {f} and exited with code {d}.",
                                .{ value.duration.round(std.time.ns_per_ms), code },
                            ) catch "Command finished."
                        else
                            std.mem.print(
                                &body_buf,
                                "Command took {f}.",
                                .{value.duration.round(std.time.ns_per_ms)},
                            ) catch "Command finished.";
                        self.showDesktopNotification(target, title, body);
                    }
                },
            }
            return true;
        },

        .mouse_visibility => {
            switch (target) {
                .app => {},
                .surface => |core_surface| {
                    const visible = value == .visible;
                    core_surface.rt_surface.mouse_visible = visible;
                    // Force the next WM_SETCURSOR to apply the new state
                    // by issuing SetCursor immediately if the cursor is
                    // currently in our client area.
                    if (!visible) {
                        _ = w32.SetCursor(null);
                    } else if (core_surface.rt_surface.current_cursor) |c| {
                        _ = w32.SetCursor(c);
                    }
                },
            }
            return true;
        },

        .present_terminal => {
            if (target != .surface) return false;
            const surface = target.surface.rt_surface;
            const win = surface.parent_window;
            // A window that is kept for undo comes back by undo only.
            if (!surface.core_surface_ready or win.closing or win.kept) return false;
            const idx = win.findTabIndex(surface) orelse return false;
            if (self.quick_terminal) |qt| {
                if (qt.window == win and (if (qt.animating) qt.animation_direction == .out else !qt.visible)) qt.toggle();
            }
            if (win.hwnd) |hwnd| {
                if (w32.IsIconic(hwnd) != 0) {
                    _ = w32.ShowWindow(hwnd, w32.SW_RESTORE);
                } else if (w32.IsWindowVisible_(hwnd) == 0) {
                    _ = w32.ShowWindow(hwnd, w32.SW_SHOW);
                }
                _ = w32.SetForegroundWindow(hwnd);
            }
            win.focusPane(idx, surface);
            return true;
        },

        .new_split => {
            switch (target) {
                .app => {},
                .surface => |core_surface| {
                    const dir: SplitTree(Surface).Split.Direction = switch (value) {
                        .left => .left,
                        .right => .right,
                        .up => .up,
                        .down => .down,
                    };
                    core_surface.rt_surface.parent_window.newSplit(dir) catch |err| {
                        log.err("failed to create split: {}", .{err});
                    };
                },
            }
            return true;
        },

        .goto_split => {
            switch (target) {
                .app => {},
                .surface => |core_surface| {
                    core_surface.rt_surface.parent_window.gotoSplit(value);
                },
            }
            return true;
        },

        .resize_split => {
            switch (target) {
                .app => {},
                .surface => |core_surface| {
                    core_surface.rt_surface.parent_window.resizeSplit(value);
                },
            }
            return true;
        },

        .equalize_splits => {
            switch (target) {
                .app => {},
                .surface => |core_surface| {
                    core_surface.rt_surface.parent_window.equalizeSplits();
                },
            }
            return true;
        },

        .toggle_split_zoom => {
            switch (target) {
                .app => {},
                .surface => |core_surface| {
                    core_surface.rt_surface.parent_window.toggleSplitZoom();
                },
            }
            return true;
        },

        .prompt_title => {
            return switch (target) {
                .app => false,
                .surface => |core_surface| blk: {
                    const window = core_surface.rt_surface.parent_window;
                    switch (value) {
                        .surface => window.startSurfaceRename(core_surface.rt_surface),
                        .tab => window.startTabRename(window.findTabIndex(core_surface.rt_surface) orelse return false),
                        .window => window.startWindowRename(),
                    }
                    break :blk true;
                },
            };
        },

        .check_for_updates => {
            self.startUpdate(.manual);
            return true;
        },

        .toggle_command_palette => {
            switch (target) {
                .app => {},
                .surface => |core_surface| {
                    const active = core_surface.rt_surface.palette_active;
                    core_surface.rt_surface.setCommandPaletteActive(!active);
                },
            }
            return true;
        },

        .toggle_quick_terminal => {
            if (self.quick_terminal) |qt| {
                qt.toggle();
            } else {
                const qt = QuickTerminal.init(self) catch |err| {
                    log.err("failed to create quick terminal: {}", .{err});
                    return true;
                };
                self.quick_terminal = qt;
                qt.toggle();
            }
            return true;
        },

        // The shared core copies a committed selection to the configured
        // clipboard when the gesture or selection action completes.
        .selection_changed => return true,

        // Keep this exhaustive so upstream action additions require review.
    }
}

/// Open the configuration with the Windows file association.
fn openConfigWithOs(self: *App, path: [:0]const u8) bool {
    const alloc = self.core_app.alloc;
    const path_w = std.unicode.utf8ToUtf16LeAllocZ(alloc, path) catch |err| {
        log.warn("unable to encode config path: {}", .{err});
        return false;
    };
    defer alloc.free(path_w);

    const result = w32.ShellExecuteW(
        null,
        std.unicode.utf8ToUtf16LeStringLiteral("open"),
        path_w,
        null,
        null,
        w32.SW_SHOW,
    );
    return result > 32;
}

/// Open the configuration in a new Ghostty window using VISUAL or EDITOR.
/// Returns false when no terminal editor is configured so callers can fall
/// back to the Windows file association.
fn openConfigInNewWindow(self: *App, path: [:0]const u8) !bool {
    const alloc = self.core_app.alloc;
    const command_text = internal_os.getConfigEditCommand(alloc, path, .{ .default_editor = .failure }) catch |err| switch (err) {
        error.NoEditorConfigured => return false,
        else => return err,
    };
    defer alloc.free(command_text);
    const command: configpkg.Command = .{ .shell = command_text };

    const title = try alloc.printSentinel(
        "Editing configuration file {s}",
        .{path},
        0,
    );
    defer alloc.free(title);

    const window = try alloc.create(Window);
    window.init(self, .{}) catch |err| {
        alloc.destroy(window);
        return err;
    };
    self.windows.append(alloc, window) catch |err| {
        window.deinit();
        alloc.destroy(window);
        return err;
    };

    _ = window.addTabWithOptions(.{
        .context = .window,
        .command = &command,
        .title = title,
    }) catch |err| {
        window.close();
        return err;
    };
    return true;
}

/// Present a native Save As dialog and write the borrowed terminal-I/O log
/// before returning from the action callback.
pub fn exportTerminalIo(self: *App, owner: ?w32.HWND, contents: []const u8) bool {
    var file_buf: [32768]u16 = std.mem.zeroes([32768]u16);
    const default_name = std.unicode.utf8ToUtf16LeStringLiteral(product.exe_name ++ "-terminal-io.txt");
    @memcpy(file_buf[0..default_name.len], default_name);

    // The common-dialog filter is a sequence of NUL-terminated label/pattern
    // pairs followed by an additional NUL.
    const filter = std.unicode.utf8ToUtf16LeStringLiteral(
        "Text files (*.txt)\x00*.txt\x00All files (*.*)\x00*.*\x00",
    );
    var dialog: w32.OPENFILENAMEW = std.mem.zeroes(w32.OPENFILENAMEW);
    dialog.lStructSize = @sizeOf(w32.OPENFILENAMEW);
    dialog.hwndOwner = owner;
    dialog.lpstrFilter = filter;
    dialog.nFilterIndex = 1;
    dialog.lpstrFile = &file_buf;
    dialog.nMaxFile = file_buf.len;
    dialog.lpstrTitle = std.unicode.utf8ToUtf16LeStringLiteral("Export Terminal IO Events");
    dialog.lpstrDefExt = std.unicode.utf8ToUtf16LeStringLiteral("txt");
    dialog.Flags = w32.OFN_EXPLORER |
        w32.OFN_NOCHANGEDIR |
        w32.OFN_PATHMUSTEXIST |
        w32.OFN_OVERWRITEPROMPT;

    // Cancellation is a handled action, just with no file written.
    if (w32.GetSaveFileNameW(&dialog) == 0) return true;

    const path_len = std.mem.indexOfScalar(u16, &file_buf, 0) orelse file_buf.len;
    const alloc = self.core_app.alloc;
    const path = std.unicode.utf16LeToUtf8Alloc(alloc, file_buf[0..path_len]) catch |err| {
        log.warn("unable to decode terminal IO export path: {}", .{err});
        return false;
    };
    defer alloc.free(path);

    var file = std.Io.Dir.createFileAbsolute(global.io(), path, .{ .truncate = true }) catch |err| {
        log.warn("unable to create terminal IO export file: {}", .{err});
        return false;
    };
    defer file.close(global.io());
    var write_buf: [4096]u8 = undefined;
    var writer = file.writer(global.io(), &write_buf);
    writer.interface.writeAll(contents) catch |err| {
        log.warn("unable to write terminal IO export file: {}", .{err});
        return false;
    };
    writer.interface.flush() catch |err| {
        log.warn("unable to flush terminal IO export file: {}", .{err});
        return false;
    };
    return true;
}

/// Ctrl-modified VKs that should remain with the focused Edit control
/// rather than bubbling to the surface as a keybinding. Select-all,
/// copy, paste, cut, redo, undo.
fn isEditShortcutVk(vk: u16) bool {
    return switch (vk) {
        'A', 'C', 'V', 'X', 'Y', 'Z' => true,
        else => false,
    };
}

fn isModifierVk(vk: u16) bool {
    return switch (vk) {
        w32.VK_SHIFT, w32.VK_CONTROL, w32.VK_MENU, 0xA0...0xA5 => true,
        else => false,
    };
}

/// Only surface-class parents store Surface userdata. A terminal child has
/// a Window parent; interpreting that pointer as Surface is invalid even
/// when we only intended to check whether a popup edit is active.
fn popupSurface(self: *const App, child: w32.HWND) ?*Surface {
    const parent = w32.GetParent(child) orelse return null;
    if (self.terminal_class_atom == 0 or
        @as(u16, @truncate(w32.GetClassLongW(parent, w32.GCW_ATOM))) != self.terminal_class_atom)
        return null;
    const userdata = w32.GetWindowLongPtrW(parent, w32.GWLP_USERDATA);
    if (userdata == 0) return null;
    return @ptrFromInt(@as(usize, @bitCast(userdata)));
}

/// Register a system-wide hotkey for toggle_quick_terminal.
/// Scans keybinds for entries with the `global` flag.
/// Lazily create (and cache) the shell ITaskbarList3 used for taskbar-button
/// progress. Returns null if COM or the taskbar object is unavailable.
fn taskbarList(self: *App) ?*w32.ITaskbarList3 {
    if (self.taskbar) |tb| return tb;

    // COM must be initialized on this (the UI) thread before CoCreateInstance.
    // S_FALSE (already initialized) is fine; we only need it done once.
    if (!self.com_initialized) {
        _ = w32.CoInitializeEx(null, w32.COINIT_APARTMENTTHREADED);
        self.com_initialized = true;
    }

    var ptr: ?*anyopaque = null;
    const hr = w32.CoCreateInstance(
        &w32.CLSID_TaskbarList,
        null,
        w32.CLSCTX_INPROC_SERVER,
        &w32.IID_ITaskbarList3,
        &ptr,
    );
    if (hr < 0 or ptr == null) return null;

    const tb: *w32.ITaskbarList3 = @ptrCast(@alignCast(ptr.?));
    _ = tb.HrInit();
    self.taskbar = tb;
    return tb;
}

fn registerGlobalHotkey(self: *App) void {
    const alloc = self.core_app.alloc;
    var next_id: i32 = 1;
    var it = self.config.keybind.set.bindings.iterator();
    while (it.next()) |entry| {
        const leaf = switch (entry.value_ptr.*) {
            .leaf => |l| l,
            // Leader and chained bindings are not registered as global hotkeys.
            .leader, .leaf_chained => continue,
        };
        if (!leaf.flags.global) continue;

        const trigger = entry.key_ptr.*;

        // Convert Ghostty mods to Win32 mods.
        var mods: u32 = w32.MOD_NOREPEAT;
        if (trigger.mods.ctrl) mods |= w32.MOD_CONTROL;
        if (trigger.mods.alt) mods |= w32.MOD_ALT;
        if (trigger.mods.shift) mods |= w32.MOD_SHIFT;
        if (trigger.mods.super) mods |= w32.MOD_WIN;

        // Convert Ghostty key to Win32 VK.
        const vk: ?u32 = switch (trigger.key) {
            .physical => |phys| keyToVk(phys),
            .unicode => |cp| blk: {
                // For ASCII characters, VK code = uppercase char.
                if (cp >= 'a' and cp <= 'z') break :blk @as(u32, cp - 'a' + 'A');
                if (cp >= '0' and cp <= '9') break :blk @as(u32, cp);
                break :blk null;
            },
            else => null,
        };

        const vk_code = vk orelse {
            log.warn("unsupported key for global hotkey action={s}", .{@tagName(leaf.action)});
            continue;
        };

        const id = next_id;
        if (w32.RegisterHotKey(null, id, mods, vk_code) == 0) {
            log.warn("failed to register global hotkey (may be in use) action={s}", .{@tagName(leaf.action)});
            continue;
        }
        self.global_hotkeys.append(alloc, .{ .id = id, .action = leaf.action }) catch {
            _ = w32.UnregisterHotKey(null, id);
            continue;
        };
        next_id += 1;
        log.info("registered global hotkey id={} action={s}", .{ id, @tagName(leaf.action) });
    }
}

/// Map a Ghostty physical key to a Win32 virtual key code.
fn keyToVk(key: @import("../../input/key.zig").Key) ?u32 {
    return switch (key) {
        .key_a => 0x41,
        .key_b => 0x42,
        .key_c => 0x43,
        .key_d => 0x44,
        .key_e => 0x45,
        .key_f => 0x46,
        .key_g => 0x47,
        .key_h => 0x48,
        .key_i => 0x49,
        .key_j => 0x4A,
        .key_k => 0x4B,
        .key_l => 0x4C,
        .key_m => 0x4D,
        .key_n => 0x4E,
        .key_o => 0x4F,
        .key_p => 0x50,
        .key_q => 0x51,
        .key_r => 0x52,
        .key_s => 0x53,
        .key_t => 0x54,
        .key_u => 0x55,
        .key_v => 0x56,
        .key_w => 0x57,
        .key_x => 0x58,
        .key_y => 0x59,
        .key_z => 0x5A,
        .digit_0 => 0x30,
        .digit_1 => 0x31,
        .digit_2 => 0x32,
        .digit_3 => 0x33,
        .digit_4 => 0x34,
        .digit_5 => 0x35,
        .digit_6 => 0x36,
        .digit_7 => 0x37,
        .digit_8 => 0x38,
        .digit_9 => 0x39,
        .backquote => w32.VK_OEM_3,
        .minus => w32.VK_OEM_MINUS,
        .equal => w32.VK_OEM_PLUS,
        .bracket_left => w32.VK_OEM_4,
        .bracket_right => w32.VK_OEM_6,
        .backslash => w32.VK_OEM_5,
        .semicolon => w32.VK_OEM_1,
        .quote => w32.VK_OEM_7,
        .comma => w32.VK_OEM_COMMA,
        .period => w32.VK_OEM_PERIOD,
        .slash => w32.VK_OEM_2,
        .enter => w32.VK_RETURN,
        .tab => w32.VK_TAB,
        .space => w32.VK_SPACE,
        .backspace => w32.VK_BACK,
        .escape => w32.VK_ESCAPE,
        .f1 => w32.VK_F1,
        .f2 => w32.VK_F2,
        .f3 => w32.VK_F3,
        .f4 => w32.VK_F4,
        .f5 => w32.VK_F5,
        .f6 => w32.VK_F6,
        .f7 => w32.VK_F7,
        .f8 => w32.VK_F8,
        .f9 => w32.VK_F9,
        .f10 => w32.VK_F10,
        .f11 => w32.VK_F11,
        .f12 => w32.VK_F12,
        else => null,
    };
}

// -----------------------------------------------------------------------
// Updates
// -----------------------------------------------------------------------

/// Posted by the updater with a `*Updater.Event` in wparam.
const WM_APP_UPDATE: u32 = w32.WM_APP + 2;

/// Tray-icon notification callback (uCallbackMessage). The wparam is
/// the tray icon's uID; lparam carries NIN_* events.
const WM_APP_TRAY: u32 = Notifications.callback;

/// The updater has its own tray ID and timers, separate from the quick
/// terminal animation timer and the per-delivery desktop notification IDs.
const NOTIF_UPDATE_UID: u32 = 2;
const NOTIF_UPDATE_TIMER_ID: usize = 4;
const UPDATE_CHECK_TIMER_ID: usize = 5;

const UpdateClick = union(enum) {
    nothing,
    install,
    release_page: Updater.Channel,
};

/// Look for an update, or install the one that the user clicked.
fn startUpdate(self: *App, trigger: Updater.Trigger) void {
    const mode = self.config.@"auto-update" orelse .check;
    if (trigger == .automatic and mode == .off) {
        log.debug("skipping update check (auto-update=off)", .{});
        return;
    }
    const hwnd = self.msg_hwnd orelse return;
    if (!Updater.claimCheck(self.core_app.alloc, trigger != .automatic)) {
        log.debug("skipping update check (checked recently)", .{});
        return;
    }
    const answer = Updater.start(.{
        .hwnd = hwnd,
        .message = WM_APP_UPDATE,
        .trigger = trigger,
        .download = mode == .download,
        .channel = self.config.@"auto-update-channel" orelse build_config.release_channel,
    });
    if (trigger == .automatic) return;
    if (answer) |event| self.showUpdateEvent(&event);
}

/// Tell the user how a check or an installation ended.
fn showUpdateEvent(self: *App, event: *const Updater.Event) void {
    var buf: [256]u8 = undefined;
    const message = UpdateMessage.init(&buf, event) catch return;
    self.showUpdateBalloon(message);
}

/// Do what the notification offered. Its icon goes with it.
fn clickUpdate(self: *App) void {
    const click = self.update_click;
    self.update_click = .nothing;
    self.removeUpdateIcon();
    switch (click) {
        .nothing => {},
        .install => self.startUpdate(.install),
        .release_page => |channel| {
            var buf: [256]u16 = undefined;
            const len = std.unicode.utf8ToUtf16Le(buf[0 .. buf.len - 1], Updater.releasePage(channel)) catch return;
            buf[len] = 0;
            _ = w32.ShellExecuteW(null, std.unicode.utf8ToUtf16LeStringLiteral("open"), @ptrCast(&buf), null, null, w32.SW_SHOW);
        },
    }
}

fn removeUpdateIcon(self: *App) void {
    const hwnd = self.msg_hwnd orelse return;
    _ = w32.KillTimer(hwnd, NOTIF_UPDATE_TIMER_ID);
    var nid: w32.NOTIFYICONDATAW = std.mem.zeroes(w32.NOTIFYICONDATAW);
    nid.cbSize = @sizeOf(w32.NOTIFYICONDATAW);
    nid.hWnd = hwnd;
    nid.uID = NOTIF_UPDATE_UID;
    _ = w32.Shell_NotifyIconW(w32.NIM_DELETE, &nid);
}

const UpdateMessage = struct {
    title: []const u8,
    body: []const u8,
    click: UpdateClick,
    /// Keep the icon in the notification area until it is clicked. Windows
    /// drops a notification together with its icon, and nobody may be there
    /// to see this one.
    stays: bool = false,

    fn init(buf: []u8, event: *const Updater.Event) std.fmt.BufPrintError!UpdateMessage {
        // Build metadata tells a person nothing.
        const full = event.version();
        const version = full[0 .. std.mem.indexOfScalar(u8, full, '+') orelse full.len];
        const page: UpdateClick = .{ .release_page = event.channel };
        return switch (event.kind) {
            .available => .{
                .title = product.name ++ " Update Available",
                .body = try std.fmt.bufPrint(buf, "Version {s} is available.\nClick to open the download page.", .{version}),
                .click = page,
                .stays = true,
            },
            .installable => .{
                .title = product.name ++ " Update Available",
                .body = try std.fmt.bufPrint(buf, "Version {s} is available.\nClick to install it. Open sessions keep running.", .{version}),
                .click = .install,
                .stays = true,
            },
            .managed => .{
                .title = product.name ++ " Update Available",
                .body = try std.fmt.bufPrint(buf, "Version {s} is available.\nUpdate it with {s}.", .{ version, event.manager() }),
                .click = page,
                .stays = true,
            },
            .installing => .{
                .title = product.name ++ " Update",
                .body = try std.fmt.bufPrint(buf, "Downloading and installing version {s}.", .{version}),
                .click = .nothing,
            },
            .in_progress => .{
                .title = product.name ++ " Update",
                .body = product.name ++ " is already checking for an update or installing one.",
                .click = .nothing,
            },
            .installed => .{
                .title = product.name ++ " Updated",
                .body = try std.fmt.bufPrint(buf, "Version {s} is installed. It is used the next time " ++ product.name ++ " starts.", .{version}),
                .click = .nothing,
            },
            .up_to_date => .{
                .title = product.name ++ " Update",
                .body = "No newer version is available.",
                .click = .nothing,
            },
            .failed => .{
                .title = product.name ++ " Update Failed",
                .body = if (version.len == 0)
                    "The check for updates failed.\nClick to open the download page."
                else
                    try std.fmt.bufPrint(buf, "Version {s} could not be installed.\nClick to open the download page.", .{version}),
                .click = page,
            },
        };
    }
};

fn showUpdateBalloon(self: *App, message: UpdateMessage) void {
    const title = message.title;
    const body = message.body;
    const hwnd = self.msg_hwnd orelse return;
    var nid: w32.NOTIFYICONDATAW = std.mem.zeroes(w32.NOTIFYICONDATAW);
    nid.cbSize = @sizeOf(w32.NOTIFYICONDATAW);
    nid.hWnd = hwnd;
    nid.uID = NOTIF_UPDATE_UID;
    // NIF_MESSAGE registers our callback so a click on the balloon
    // is delivered as WM_APP_TRAY.
    nid.uFlags = w32.NIF_INFO | w32.NIF_ICON | w32.NIF_TIP | w32.NIF_MESSAGE;
    nid.uCallbackMessage = WM_APP_TRAY;
    nid.hIcon = w32.LoadIconW(self.hinstance, w32.IDI_GHOSTTY) orelse w32.LoadIconW(null, w32.IDI_APPLICATION);
    nid.dwInfoFlags = w32.NIIF_INFO;
    nid.uVersion_or_uTimeout = 10000;
    // The fields are zeroed, so anything shorter than them is terminated.
    if (title.len >= nid.szInfoTitle.len or body.len >= nid.szInfo.len) return;
    _ = std.unicode.utf8ToUtf16Le(&nid.szInfoTitle, title) catch return;
    _ = std.unicode.utf8ToUtf16Le(&nid.szInfo, body) catch return;
    _ = std.unicode.utf8ToUtf16Le(nid.szTip[0 .. nid.szTip.len - 1], title) catch return;

    self.update_click = message.click;
    // Fails when the icon of an earlier balloon is still there, which
    // NIM_MODIFY then updates.
    _ = w32.Shell_NotifyIconW(w32.NIM_ADD, &nid);
    _ = w32.Shell_NotifyIconW(w32.NIM_MODIFY, &nid);
    if (message.stays)
        _ = w32.KillTimer(hwnd, NOTIF_UPDATE_TIMER_ID)
    else
        _ = w32.SetTimer(hwnd, NOTIF_UPDATE_TIMER_ID, 10000, null);
}

/// Start the quit timer. Called when the last surface closes.
pub fn startQuitTimer(self: *App) void {
    // Cancel any existing timer first.
    self.stopQuitTimer();

    // Check if we should quit at all.
    if (!self.config.@"quit-after-last-window-closed") return;

    // If a delay is configured, start a Win32 timer.
    if (self.config.@"quit-after-last-window-closed-delay") |v| {
        const ms = v.asMilliseconds();
        if (self.msg_hwnd) |hwnd| {
            _ = w32.SetTimer(hwnd, QUIT_TIMER_ID, ms, null);
            self.quit_timer_state = .active;
        }
    } else {
        // No delay — quit immediately.
        self.quit_timer_state = .expired;
        self.quit_requested = true;
        w32.PostQuitMessage(0);
    }
}

/// Cancel the quit timer. Called when a new surface opens.
pub fn stopQuitTimer(self: *App) void {
    switch (self.quit_timer_state) {
        .off => {},
        .expired => {
            self.quit_timer_state = .off;
            // Reset quit_requested. The WM_QUIT posted by startQuitTimer's
            // no-delay path can't be removed from the queue (it's a flag,
            // not a real message). Instead, the message loop checks
            // quit_requested when GetMessageW returns 0 — if false, it
            // ignores the spurious WM_QUIT and continues. This handles
            // the normal startup sequence: main_ghostty calls
            // startQuitTimer() before any surfaces exist, then run()
            // creates the first surface which triggers stopQuitTimer().
            self.quit_requested = false;
        },
        .active => {
            if (self.msg_hwnd) |hwnd| {
                _ = w32.KillTimer(hwnd, QUIT_TIMER_ID);
            }
            self.quit_timer_state = .off;
        },
    }
}

fn notificationSink(self: *App) Notifications.Shell {
    return .{ .hwnd = self.msg_hwnd, .instance = self.hinstance, .notify = self.notifications.notify };
}

fn showDesktopNotification(self: *App, target: apprt.Target, title: []const u8, body: []const u8) void {
    if (self.msg_hwnd == null) return;
    const id: u64 = switch (target) {
        .app => 0,
        .surface => |core| blk: {
            // A closed pane that waits for its undo step stays silent.
            if (core.rt_surface.isKept()) return;
            core.rt_surface.has_desktop_notifications = true;
            break :blk core.id;
        },
    };
    self.notifications.send(self.core_app.alloc, self.notificationSink(), id, target == .surface and target.surface.focused, title, body) catch |err| {
        log.warn("could not show desktop notification: {}", .{err});
    };
}

pub fn clearDesktopNotifications(self: *App, surface_id: u64) void {
    self.notifications.clear(self.notificationSink(), surface_id);
}

/// How long one tick can keep input and painting waiting. Ticks closer
/// together than this let them go first.
const tick_limit: std.Io.Duration = .fromMilliseconds(8);

/// Notify the core app of a tick.
fn tick(self: *App) void {
    // A thread that sends messages all the time posts the next wakeup right
    // after a tick, and Windows gives out input, painting and timers only
    // when no posted message is left. The timer comes after all of them.
    if (self.last_tick) |last| {
        const waiting = w32.GetQueueStatus(w32.QS_INPUT | w32.QS_HOTKEY | w32.QS_PAINT | w32.QS_TIMER) >> 16;
        if (waiting != 0 and
            last.untilNow(global.io(), .awake).toNanoseconds() < tick_limit.toNanoseconds() and
            w32.SetTimer(self.msg_hwnd, TICK_TIMER_ID, w32.USER_TIMER_MINIMUM, null) != 0) return;
    }
    // Before the messages are read, so that a later one posts another wakeup.
    // A message can open a dialog, whose message loop needs it too.
    self.wakeup_pending.store(false, .seq_cst);
    defer self.last_tick = .now(global.io(), .awake);

    const more = self.core_app.tickFor(tick_limit) catch |err| more: {
        // The message that failed is gone, but not the ones behind it.
        log.err("core app tick error: {}", .{err});
        break :more true;
    };
    if (more) self.wakeup();
}

/// The button of a WM_XBUTTONDOWN or WM_XBUTTONUP message. Back and forward
/// are buttons 8 and 9, as on the other platforms: terminals report 4 to 7 as
/// the wheel.
pub fn sideMouseButton(wparam: usize) input.MouseButton {
    return if ((wparam >> 16) & 0xFFFF == w32.XBUTTON2) .nine else .eight;
}

/// Window procedure for terminal surface child HWNDs (GhosttyTerminal class).
/// GWLP_USERDATA stores a *Surface pointer.
pub fn surfaceWndProc(
    hwnd: w32.HWND,
    msg: u32,
    wparam: usize,
    lparam: isize,
) callconv(.winapi) isize {
    const userdata = w32.GetWindowLongPtrW(hwnd, w32.GWLP_USERDATA);
    const surface: *Surface = if (userdata != 0)
        @ptrFromInt(@as(usize, @bitCast(userdata)))
    else
        return unownedSurfaceWndProc(hwnd, msg, wparam, lparam);

    // Guard: verify this is a surface window or one of its popups.
    const is_surface_window = surface.hwnd != null and surface.hwnd.? == hwnd;
    const is_search_popup = surface.search_hwnd != null and surface.search_hwnd.? == hwnd;
    const is_palette_popup = surface.palette_hwnd != null and surface.palette_hwnd.? == hwnd;
    if (!is_surface_window and !is_search_popup and !is_palette_popup)
        return unownedSurfaceWndProc(hwnd, msg, wparam, lparam);

    if (is_surface_window and surface.core_surface_ready) switch (msg) {
        w32.WM_KEYDOWN,
        w32.WM_SYSKEYDOWN,
        w32.WM_KEYUP,
        w32.WM_SYSKEYUP,
        w32.WM_CHAR,
        w32.WM_IME_STARTCOMPOSITION,
        w32.WM_IME_COMPOSITION,
        => surface.parent_window.revealBeforeInput(hwnd),
        else => {},
    };

    if (!is_surface_window) switch (msg) {
        w32.WM_LBUTTONDOWN,
        w32.WM_LBUTTONUP,
        w32.WM_RBUTTONDOWN,
        w32.WM_RBUTTONUP,
        w32.WM_MBUTTONDOWN,
        w32.WM_MBUTTONUP,
        w32.WM_XBUTTONDOWN,
        w32.WM_XBUTTONUP,
        => return popupMouseButton(surface, hwnd, msg, lparam),
        else => {},
    };

    switch (msg) {
        Surface.WM_OPAQUE_PRESENTATION_FALLBACK => {
            if (is_surface_window) surface.completeOpaquePresentationFallback();
            return 0;
        },
        Surface.WM_REPLAY_KEY_MESSAGES => {
            // Posted when an input event ends that deferred key messages.
            if (is_surface_window) surface.replayKeyMessages();
            return 0;
        },
        w32.WM_TIMER => {
            if (!is_surface_window or wparam != Surface.TITLE_TIMER_ID)
                return w32.DefWindowProcW(hwnd, msg, wparam, lparam);
            surface.showTitle();
            return 0;
        },
        w32.WM_ENTERSIZEMOVE => {
            surface.in_live_resize = true;
            return 0;
        },

        w32.WM_EXITSIZEMOVE => {
            surface.in_live_resize = false;
            return 0;
        },

        w32.WM_SIZE => {
            const width: u32 = @intCast(lparam & 0xFFFF);
            const height: u32 = @intCast((lparam >> 16) & 0xFFFF);
            surface.handleResize(width, height);
            return 0;
        },

        w32.WM_MOVE => {
            if (surface.scrollbar) |sb| _ = sb.repositionAndResize();
            return w32.DefWindowProcW(hwnd, msg, wparam, lparam);
        },

        w32.WM_SHOWWINDOW => {
            if (surface.scrollbar) |sb| sb.setOwnerVisible(wparam != 0);
            return w32.DefWindowProcW(hwnd, msg, wparam, lparam);
        },

        w32.WM_SETTINGCHANGE => {
            if (surface.scrollbar) |sb| sb.configure(sb.policy);
            return w32.DefWindowProcW(hwnd, msg, wparam, lparam);
        },

        w32.WM_CLOSE => {
            // Posted by Surface.requestClose to defer destruction to the
            // message loop. This is the safe place to call closeSplitSurface
            // (outside of core_surface callbacks). If a modal loop that a key
            // binding or a click opened dispatched it, the close waits for
            // that event (see Surface.deferClose).
            surface.close_requested = false;
            surface.parent_window.closeSplitSurface(surface);
            return 0;
        },
        Surface.WM_CLOSE_TAB => {
            // Posted when an input event ends that a close of this pane's
            // tab waited for.
            surface.parent_window.closeTab(surface);
            return 0;
        },

        w32.WM_DESTROY => {
            _ = w32.SetWindowLongPtrW(hwnd, w32.GWLP_USERDATA, 0);
            if (is_surface_window) {
                // Only terminal destruction ends the core surface's native
                // lifetime. Its owned popups can be destroyed independently.
                surface.cancelOpaquePresentationFallback();
                Accessibility.windowDestroyed(hwnd);
                surface.hwnd = null;
                surface.core_surface_ready = false;
                // The window is detached first, so a message dispatched
                // while the queue is read takes the unowned path.
                releaseQueuedDrops(hwnd);
            } else {
                surface.popupDestroyed(hwnd);
            }
            return 0;
        },

        w32.WM_ERASEBKGND => {
            if (is_search_popup or is_palette_popup) {
                const hdc: w32.HDC = @ptrFromInt(wparam);
                var rect: w32.RECT = undefined;
                if (w32.GetClientRect(hwnd, &rect) != 0) {
                    _ = w32.SetDCBrushColor(hdc, surface.app.chromeColors().mix(0));
                    if (w32.GetStockObject(w32.DC_BRUSH)) |brush| _ = w32.FillRect(hdc, &rect, @ptrCast(brush));
                }
                return 1;
            }
            if (!surface.transparency_supported or
                !surface.parent_window.transparency_supported)
            {
                if (surface.app.bg_brush) |brush| {
                    const hdc_erase: w32.HDC = @ptrFromInt(wparam);
                    var rect: w32.RECT = undefined;
                    if (w32.GetClientRect(hwnd, &rect) != 0) _ = w32.FillRect(hdc_erase, &rect, brush);
                }
            }
            return 1;
        },

        w32.WM_PAINT => {
            if (is_palette_popup) {
                surface.paintPalette(hwnd);
                return 0;
            }
            // Validate the paint region to stop Windows from
            // sending more WM_PAINT messages, then wake the
            // renderer thread to redraw.
            _ = w32.ValidateRect(hwnd, null);
            if (surface.core_surface_ready) {
                surface.core_surface.renderer_thread.wakeup.notify() catch {};
            }
            return 0;
        },

        w32.WM_DPICHANGED => {
            surface.handleDpiChange();
            return 0;
        },

        w32.WM_KEYDOWN, w32.WM_SYSKEYDOWN => {
            surface.handleKeyEvent(wparam, lparam, .press);
            return 0;
        },

        w32.WM_KEYUP, w32.WM_SYSKEYUP => {
            surface.handleKeyEvent(wparam, lparam, .release);
            return 0;
        },

        w32.WM_SYSCHAR => {
            // Forwarding it to DefWindowProc would treat it as an unmatched
            // menu accelerator and ring MessageBeep, so always consume it.
            surface.handleSysCharEvent(wparam);
            return 0;
        },

        w32.WM_DEADCHAR, w32.WM_SYSDEADCHAR => {
            // The message loop skips TranslateMessage for surface windows,
            // so WM_DEADCHAR is normally never posted for them. If one
            // arrives via another path (e.g. SendInput), drop it — dead
            // keys are composed via ToUnicode in handleKeyEvent.
            return 0;
        },

        w32.WM_CHAR => {
            // Text that did not come from a key the surface translates
            // itself: a Unicode packet from SendInput (VK_PACKET, see
            // App.translatesMessage) or a character posted to the window.
            // IME commits arrive as WM_IME_COMPOSITION instead.
            surface.handleCharEvent(wparam);
            return 0;
        },

        w32.WM_GETOBJECT => {
            // Opt out of MSAA accessibility for OBJID_CLIENT. Without this,
            // DefWindowProc creates an oleacc AccWrap proxy for each surface
            // HWND. When focus moves between split panes (which are sibling
            // child HWNDs in our layout), oleacc destroys the outgoing
            // surface's AccWrap synchronously inside DefWindowProc; the
            // destructor re-enters our WindowProc via SetFocus, which fires
            // ImeSystemHandler -> oleacc!CreateClient -> COM marshaling that
            // waits for a reply this thread cannot pump (deep WindowProc
            // stack). Result: SleepConditionVariableSRW forever — the
            // ghost-hang dumps all bottom out exactly there.
            //
            // wezterm avoids this by being single-HWND (no cross-window
            // focus dance), so AccWraps that exist there are never
            // destroyed in this re-entrant pattern. Returning 0 here for
            // OBJID_CLIENT prevents AccWrap creation for our surface
            // windows, breaking the chain at the source.
            //
            // Screen readers read the terminal through UI Automation
            // instead. Its provider does not have this problem: clients call
            // it on other threads, and it is not destroyed here (see
            // Accessibility.zig).
            switch (w32.objectId(lparam)) {
                w32.OBJID_CLIENT => return 0,
                w32.UiaRootObjectId => if (is_surface_window) {
                    if (surface.handleGetObject(wparam, lparam)) |result| return result;
                },
                else => {},
            }
            return w32.DefWindowProcW(hwnd, msg, wparam, lparam);
        },

        w32.WM_IME_SETCONTEXT => {
            // The composition (preedit) is rendered inline in the terminal
            // by the core, so tell the system not to show the default
            // floating composition window. The IME candidate list is
            // unaffected and still anchors to ImmSetCompositionWindow.
            const cleared = lparam & ~w32.ISC_SHOWUICOMPOSITIONWINDOW;
            return w32.DefWindowProcW(hwnd, msg, wparam, cleared);
        },

        w32.WM_IME_STARTCOMPOSITION => {
            surface.handleImeStartComposition();
            // Consume: we draw the composition inline; no default window.
            return 0;
        },

        w32.WM_IME_COMPOSITION => {
            // Handles both intermediate preedit (GCS_COMPSTR, mirrored
            // inline) and the final result string (GCS_RESULTSTR, committed
            // to the terminal). Always consume so DefWindowProc doesn't
            // generate WM_IME_CHAR or draw a default composition window.
            _ = surface.handleImeComposition(lparam);
            return 0;
        },

        w32.WM_IME_ENDCOMPOSITION => {
            surface.handleImeEndComposition();
            return w32.DefWindowProcW(hwnd, msg, wparam, lparam);
        },

        w32.WM_LBUTTONDOWN => {
            // Take keyboard focus on click. WS_CHILD windows don't
            // auto-focus the way top-level windows do, so without this
            // an active sibling popup edit (tab rename, search, palette)
            // keeps focus and the click never commits/dismisses it.
            _ = w32.SetFocus(hwnd);
            surface.handleMouseButton(.left, .press, lparam);
            return 0;
        },
        w32.WM_LBUTTONUP => {
            surface.handleMouseButton(.left, .release, lparam);
            return 0;
        },
        w32.WM_RBUTTONDOWN => {
            _ = w32.SetFocus(hwnd);
            surface.handleMouseButton(.right, .press, lparam);
            return 0;
        },
        w32.WM_RBUTTONUP => {
            surface.handleMouseButton(.right, .release, lparam);
            return 0;
        },
        w32.WM_MBUTTONDOWN => {
            _ = w32.SetFocus(hwnd);
            surface.handleMouseButton(.middle, .press, lparam);
            return 0;
        },
        w32.WM_MBUTTONUP => {
            surface.handleMouseButton(.middle, .release, lparam);
            return 0;
        },
        w32.WM_XBUTTONDOWN => {
            // Deliver to the terminal for mouse reporting instead of the
            // shell's back and forward navigation.
            _ = w32.SetFocus(hwnd);
            surface.handleMouseButton(sideMouseButton(wparam), .press, lparam);
            return 1; // TRUE: handled; suppresses the default WM_APPCOMMAND.
        },
        w32.WM_XBUTTONUP => {
            surface.handleMouseButton(sideMouseButton(wparam), .release, lparam);
            return 1;
        },

        w32.WM_MOUSEMOVE => {
            if (!is_surface_window) return w32.DefWindowProcW(hwnd, msg, wparam, lparam);
            if (surface.core_surface_ready) surface.parent_window.focusHoveredSurface(surface, lparam);
            surface.handleMouseMove(lparam);
            return 0;
        },

        w32.WM_MOUSEWHEEL => {
            surface.handleMouseWheel(wparam, lparam, .vertical);
            return 0;
        },

        w32.WM_MOUSEHWHEEL => {
            surface.handleMouseWheel(wparam, lparam, .horizontal);
            return 0;
        },

        w32.WM_CAPTURECHANGED, w32.WM_CANCELMODE => {
            if (is_surface_window) surface.handleMouseCaptureLost();
            return w32.DefWindowProcW(hwnd, msg, wparam, lparam);
        },

        w32.WM_DROPFILES => {
            surface.handleDropFiles(wparam);
            return 0;
        },

        w32.WM_SETCURSOR => {
            // Only override the cursor in the client area. For non-client
            // areas (resize borders, title bar), let DefWindowProc handle it.
            const hit_test: u16 = @intCast(lparam & 0xFFFF);
            if (hit_test == w32.HTCLIENT and surface.handleSetCursor()) {
                return 1; // TRUE = we set the cursor
            }
            return w32.DefWindowProcW(hwnd, msg, wparam, lparam);
        },

        w32.WM_COMMAND => {
            const notification: u16 = @intCast((wparam >> 16) & 0xFFFF);
            const control_id: u16 = @intCast(wparam & 0xFFFF);
            if (control_id == Surface.SEARCH_EDIT_ID and notification == w32.EN_CHANGE) {
                surface.handleSearchChange();
                return 0;
            }
            if (control_id == Surface.PALETTE_EDIT_ID and notification == w32.EN_CHANGE) {
                surface.handlePaletteChange();
                return 0;
            }
            // Auto-dismiss popups when the Edit loses focus (click outside,
            // Alt+Tab away). Matches standard popup UX (VS Code palette,
            // macOS Spotlight). The dismiss helpers clear *_active first,
            // so any re-entrant EN_KILLFOCUS during ShowWindow(SW_HIDE) /
            // SetFocus falls through these guards as a no-op.
            if (notification == w32.EN_KILLFOCUS) {
                if (control_id == Surface.PALETTE_EDIT_ID and surface.palette_active) {
                    surface.setCommandPaletteActive(false);
                    return 0;
                }
                if (control_id == Surface.SEARCH_EDIT_ID and surface.search_active) {
                    surface.setSearchActive(false, &[_:0]u8{});
                    return 0;
                }
            }
            return w32.DefWindowProcW(hwnd, msg, wparam, lparam);
        },

        w32.WM_CTLCOLOREDIT, w32.WM_CTLCOLORSTATIC => {
            if (is_search_popup or is_palette_popup) {
                const colors = surface.app.chromeColors();
                const hdc: w32.HDC = @ptrFromInt(wparam);
                _ = w32.SetTextColor(hdc, colors.mix(if (msg == w32.WM_CTLCOLOREDIT) 255 else 180));
                _ = w32.SetBkColor(hdc, colors.mix(0));
                _ = w32.SetDCBrushColor(hdc, colors.mix(0));
                if (w32.GetStockObject(w32.DC_BRUSH)) |brush| return @bitCast(@intFromPtr(brush));
            }
            return w32.DefWindowProcW(hwnd, msg, wparam, lparam);
        },

        w32.WM_ACTIVATE => {
            // Dismiss command palette when it loses focus
            if (is_palette_popup) {
                const activate = @as(u16, @intCast(wparam & 0xFFFF));
                if (activate == 0) { // WA_INACTIVE
                    surface.setCommandPaletteActive(false);
                }
                return 0;
            }
            return w32.DefWindowProcW(hwnd, msg, wparam, lparam);
        },

        w32.WM_SETFOCUS => {
            surface.parent_window.onSurfaceFocus(surface);
            surface.handleFocus(true);
            return 0;
        },
        w32.WM_KILLFOCUS => {
            surface.handleFocus(false);
            return 0;
        },

        else => return w32.DefWindowProcW(hwnd, msg, wparam, lparam),
    }
}

/// A mouse button message on the search bar or the command palette. They
/// share the terminal's window class, but a click on them is not one in the
/// pane: the core would take the popup's client position for a cell near the
/// pane's top left, and the press would take the pane's pointer capture.
/// The search bar's padding and its match count, a STATIC control that is
/// transparent to clicks, send theirs here.
fn popupMouseButton(surface: *Surface, hwnd: w32.HWND, msg: u32, lparam: isize) isize {
    switch (msg) {
        w32.WM_LBUTTONDOWN => if (surface.palette_hwnd == hwnd) {
            const y: i32 = @intCast(@as(i16, @truncate((lparam >> 16) & 0xFFFF)));
            surface.clickPalette(hwnd, y);
        } else if (surface.search_edit) |edit| {
            // Focus on the popup itself would end the search (EN_KILLFOCUS),
            // so keep it in the search box.
            _ = w32.SetFocus(edit);
        },
        else => {},
    }
    // TRUE for an X button: handled, so DefWindowProc sends no WM_APPCOMMAND.
    return if (msg == w32.WM_XBUTTONDOWN or msg == w32.WM_XBUTTONUP) 1 else 0;
}

/// A terminal HWND that no live Surface owns. A released pane keeps its
/// hidden HWND until the message loop destroys it, or until its window is
/// destroyed on the leak path, and a pane whose HWND is replaced detaches
/// the old one before destroying it. Drops can still be queued for either.
fn unownedSurfaceWndProc(hwnd: w32.HWND, msg: u32, wparam: usize, lparam: isize) isize {
    switch (msg) {
        Surface.WM_DESTROY_RELEASED_PANE => {
            _ = w32.DestroyWindow(hwnd);
            return 0;
        },
        // The receiver owns the drop handle, and DefWindowProcW does not
        // release it.
        w32.WM_DROPFILES => {
            if (wparam != 0) w32.DragFinish(@ptrFromInt(wparam));
            return 0;
        },
        w32.WM_DESTROY => {
            releaseQueuedDrops(hwnd);
            Accessibility.windowDestroyed(hwnd);
        },
        else => {},
    }
    return w32.DefWindowProcW(hwnd, msg, wparam, lparam);
}

/// Destroying a window discards the messages still queued for it, but not
/// the drop handle a queued WM_DROPFILES carries. Release those first, as
/// discardPendingOpenUrls does for posted URL requests. With nothing else
/// posted, PeekMessageW returns a pending WM_QUIT whatever its filter, and
/// closing the last window posts one before Win32 destroys the HWNDs of the
/// panes it released, so post the quit again for the message loop.
fn releaseQueuedDrops(hwnd: w32.HWND) void {
    releaseQueuedDropsWithNative(hwnd, w32);
}

fn releaseQueuedDropsWithNative(hwnd: w32.HWND, comptime native: type) void {
    var quit_code: ?usize = null;
    var msg: w32.MSG = undefined;
    while (w32.PeekMessageW(&msg, hwnd, w32.WM_DROPFILES, w32.WM_DROPFILES, w32.PM_REMOVE) != 0) {
        if (msg.message == w32.WM_QUIT) {
            quit_code = msg.wParam;
        } else if (msg.wParam != 0) native.DragFinish(@ptrFromInt(msg.wParam));
    }
    if (quit_code) |code| w32.PostQuitMessage(@bitCast(@as(u32, @truncate(code))));
}

/// Open a URL in the default handler. internal_os.open() uses
/// std.process.Child which can hit unreachable on Windows, so we use
/// ShellExecuteW directly.
fn openUrlNow(value: apprt.action.OpenUrl) void {
    const decision = UntrustedUrl.decide(value);
    if (decision == .deny) {
        log.warn("blocked unsafe terminal URL", .{});
        return;
    }
    const url = value.url;
    var wbuf: [2048]u16 = undefined;
    const wlen = std.unicode.utf8ToUtf16Le(&wbuf, url) catch return;
    if (wlen >= wbuf.len) return;
    wbuf[wlen] = 0;
    if (decision == .confirm) {
        var prompt_buf: [8192]u8 = undefined;
        const prompt = std.mem.print(&prompt_buf, "Open this terminal-supplied link in its registered application?\n" ++
            "This may execute commands. Continue only if you trust the target.\n\n{s}", .{url}) catch return;
        var wide_prompt: [8192]u16 = undefined;
        const prompt_len = std.unicode.utf8ToUtf16Le(&wide_prompt, prompt) catch return;
        if (prompt_len >= wide_prompt.len) return;
        wide_prompt[prompt_len] = 0;
        if (w32.MessageBoxW(null, @ptrCast(&wide_prompt), std.unicode.utf8ToUtf16LeStringLiteral("Open external link?"), w32.MB_OKCANCEL | w32.MB_ICONWARNING | w32.MB_DEFBUTTON2) != w32.IDOK) return;
    }
    _ = w32.ShellExecuteW(
        null,
        std.unicode.utf8ToUtf16LeStringLiteral("open"),
        @ptrCast(&wbuf),
        null,
        null,
        w32.SW_SHOW,
    );
}

/// Posted payloads are not freed by DestroyWindow if we quit before
/// dispatching them. Discard them without opening URLs during shutdown.
fn discardPendingOpenUrls(self: *App) void {
    const hwnd = self.msg_hwnd orelse return;
    var msg: w32.MSG = undefined;
    while (w32.PeekMessageW(&msg, hwnd, WM_APP_OPEN_URL, WM_APP_OPEN_URL, w32.PM_REMOVE) != 0) {
        self.discardOpenUrlRequest(msg);
    }
}

fn discardOpenUrlRequest(self: *App, msg: w32.MSG) void {
    if (msg.message == WM_APP_OPEN_URL and msg.wParam != 0) {
        const request: *OpenUrlRequest = @ptrFromInt(msg.wParam);
        request.deinit(self.core_app.alloc);
    }
}

/// Window procedure for the message-only HWND (GhosttyMsg class).
/// GWLP_USERDATA stores an *App pointer.
fn msgWndProc(
    hwnd: w32.HWND,
    msg: u32,
    wparam: usize,
    lparam: isize,
) callconv(.winapi) isize {
    const userdata = w32.GetWindowLongPtrW(hwnd, w32.GWLP_USERDATA);
    if (userdata == 0) return w32.DefWindowProcW(hwnd, msg, wparam, lparam);
    const app: *App = @ptrFromInt(@as(usize, @bitCast(userdata)));

    if (msg == WM_APP_REFRESH_PALETTE) {
        app.palette_refresh_pending = false;
        if (app.active_palette) |popup| {
            const data = w32.GetWindowLongPtrW(popup, w32.GWLP_USERDATA);
            if (data != 0) {
                const surface: *Surface = @ptrFromInt(@as(usize, @bitCast(data)));
                surface.refreshPalette(true) catch |err| log.err("refresh palette failed err={}", .{err});
            }
        }
        return 0;
    }
    if (msg == WM_APP_WAKEUP) {
        app.tick();
        return 0;
    }
    if (msg == w32.WM_TIMER and wparam == TICK_TIMER_ID) {
        _ = w32.KillTimer(hwnd, TICK_TIMER_ID);
        app.tick();
        return 0;
    }

    if (msg == WM_APP_UPDATE) {
        if (wparam != 0) {
            const event: *Updater.Event = @ptrFromInt(wparam);
            defer event.destroy();
            app.showUpdateEvent(event);
        }
        return 0;
    }

    if (msg == WM_APP_OPEN_URL) {
        // Preserve the trust hint alongside the owned URL until dispatch.
        if (wparam != 0) {
            const request: *OpenUrlRequest = @ptrFromInt(wparam);
            defer request.deinit(app.core_app.alloc);
            openUrlNow(.{ .kind = request.kind, .url = request.url });
        }
        return 0;
    }

    if (msg == WM_APP_TRAY) {
        const event: u32 = @intCast(lparam & 0xFFFF);
        if (wparam >= Notifications.first_id) {
            switch (event) {
                w32.NIN_BALLOONUSERCLICK, w32.NIN_BALLOONHIDE, w32.NIN_BALLOONTIMEOUT => {
                    const id = app.notifications.dismiss(app.notificationSink(), wparam) orelse return 0;
                    if (event == w32.NIN_BALLOONUSERCLICK and id != 0) {
                        if (app.findReadySurface(id)) |pane| {
                            _ = app.performAction(.{ .surface = &pane.core_surface }, .present_terminal, {}) catch |err| {
                                log.warn("present_terminal from notification failed err={}", .{err});
                            };
                        }
                    }
                },
                else => {},
            }
            return 0;
        }
        if (wparam == NOTIF_UPDATE_UID and
            (event == w32.NIN_BALLOONUSERCLICK or event == w32.WM_LBUTTONUP))
        {
            app.clickUpdate();
        }
        return 0;
    }

    if (msg == w32.WM_TIMER and wparam == UNDO_TIMER_ID) {
        app.expireUndo(w32.GetTickCount64());
        return 0;
    }
    if (msg == WM_APP_UNDO) {
        _ = app.applyUndo(if (wparam == 0) .undo else .redo, w32.GetTickCount64());
        return 0;
    }

    if (msg == w32.WM_TIMER and wparam == QUIT_TIMER_ID) {
        _ = w32.KillTimer(hwnd, QUIT_TIMER_ID);
        app.quit_timer_state = .expired;
        app.quit_requested = true;
        w32.PostQuitMessage(0);
        return 0;
    }

    // Timer ID 3: quick terminal animation tick.
    if (msg == w32.WM_TIMER and wparam == QuickTerminal.ANIM_TIMER_ID) {
        if (app.quick_terminal) |qt| qt.onAnimationTick();
        return 0;
    }

    if (msg == w32.WM_TIMER and wparam >= Notifications.first_id) {
        _ = app.notifications.dismiss(app.notificationSink(), wparam);
        return 0;
    }
    if (msg == w32.WM_TIMER and wparam == UPDATE_CHECK_TIMER_ID) {
        app.startUpdate(.automatic);
        return 0;
    }
    if (msg == w32.WM_TIMER and wparam == NOTIF_UPDATE_TIMER_ID) {
        app.removeUpdateIcon();
        return 0;
    }

    return w32.DefWindowProcW(hwnd, msg, wparam, lparam);
}

test "tab overview popup routing rejects container userdata" {
    const instance = w32.GetModuleHandleW(null) orelse return error.Win32Error;
    const name = std.unicode.utf8ToUtf16LeStringLiteral("GhosttyPopupRoutingTest");
    const atom = w32.RegisterClassExW(&.{
        .cbSize = @sizeOf(w32.WNDCLASSEXW),
        .style = 0,
        .lpfnWndProc = &w32.DefWindowProcW,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .hInstance = instance,
        .hIcon = null,
        .hCursor = null,
        .hbrBackground = null,
        .lpszMenuName = null,
        .lpszClassName = name,
        .hIconSm = null,
    });
    if (atom == 0) return error.Win32Error;
    defer _ = w32.UnregisterClassW(name, instance);
    const empty = std.unicode.utf8ToUtf16LeStringLiteral("");
    const container = w32.CreateWindowExW(0, std.unicode.utf8ToUtf16LeStringLiteral("STATIC"), empty, 0, 0, 0, 1, 1, null, null, instance, null) orelse return error.Win32Error;
    defer _ = w32.DestroyWindow(container);
    const terminal = w32.CreateWindowExW(0, name, empty, w32.WS_CHILD, 0, 0, 1, 1, container, null, instance, null) orelse return error.Win32Error;
    var app: App = .{ .core_app = undefined, .config = undefined, .hinstance = instance, .terminal_class_atom = atom };
    // A non-Surface sentinel must never be dereferenced during routing.
    _ = w32.SetWindowLongPtrW(container, w32.GWLP_USERDATA, 1);
    try std.testing.expectEqual(@as(?*Surface, null), app.popupSurface(terminal));
    const edit = w32.CreateWindowExW(0, std.unicode.utf8ToUtf16LeStringLiteral("EDIT"), empty, w32.WS_CHILD, 0, 0, 1, 1, terminal, null, instance, null) orelse return error.Win32Error;
    var surface: Surface = .{ .app = &app };
    _ = w32.SetWindowLongPtrW(terminal, w32.GWLP_USERDATA, @bitCast(@intFromPtr(&surface)));
    try std.testing.expectEqual(@as(?*Surface, &surface), app.popupSurface(edit));
}

test "detached tab keeps hidden popups and popup destruction preserves terminal" {
    const testing = std.testing;
    const Native = struct {
        extern "user32" fn IsWindow(hwnd: w32.HWND) callconv(.winapi) i32;

        fn create(class: [*:0]const u16, style: u32, parent: ?w32.HWND, instance: w32.HINSTANCE) !w32.HWND {
            return w32.CreateWindowExW(0, class, std.unicode.utf8ToUtf16LeStringLiteral(""), style, 0, 0, 1, 1, parent, null, instance, null) orelse error.Win32Error;
        }
    };
    const instance = w32.GetModuleHandleW(null) orelse return error.Win32Error;
    const class = std.unicode.utf8ToUtf16LeStringLiteral("GhosttyDetachedPopupTest");
    if (w32.RegisterClassExW(&.{
        .cbSize = @sizeOf(w32.WNDCLASSEXW),
        .style = 0,
        .lpfnWndProc = &surfaceWndProc,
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

    var app: App = .{ .core_app = undefined, .config = undefined, .hinstance = instance };
    const surface = try testing.allocator.create(Surface);
    defer testing.allocator.destroy(surface);
    surface.* = .{ .app = &app };
    const static = std.unicode.utf8ToUtf16LeStringLiteral("STATIC");
    const source = try Native.create(static, 0, null, instance);
    var source_alive = true;
    defer if (source_alive) {
        _ = w32.DestroyWindow(source);
    };
    const destination = try Native.create(static, 0, null, instance);
    defer _ = w32.DestroyWindow(destination);
    const child = try Native.create(class, w32.WS_CHILD, source, instance);
    const search = try Native.create(class, w32.WS_POPUP, source, instance);
    const palette = try Native.create(class, w32.WS_POPUP, source, instance);
    const preview = try Native.create(static, w32.WS_POPUP, source, instance);
    surface.hwnd = child;
    surface.search_hwnd = search;
    surface.search_edit = try Native.create(std.unicode.utf8ToUtf16LeStringLiteral("EDIT"), w32.WS_CHILD, search, instance);
    surface.search_count_label = try Native.create(static, w32.WS_CHILD, search, instance);
    surface.palette_hwnd = palette;
    surface.palette_edit = try Native.create(std.unicode.utf8ToUtf16LeStringLiteral("EDIT"), w32.WS_CHILD, palette, instance);
    surface.link_preview_hwnd = preview;
    for ([_]w32.HWND{ child, search, palette }) |hwnd| {
        _ = w32.SetWindowLongPtrW(hwnd, w32.GWLP_USERDATA, @bitCast(@intFromPtr(surface)));
    }
    defer for ([_]w32.HWND{ child, search, palette }) |hwnd| {
        if (Native.IsWindow(hwnd) != 0) _ = w32.SetWindowLongPtrW(hwnd, w32.GWLP_USERDATA, 0);
    };

    // Popups persist after dismissal. Exercise the production transfer on
    // hidden real HWNDs, without a renderer, focus changes, or global input.
    try surface.reparentNativeWindows(destination);
    surface.core_surface_ready = true;
    for ([_]w32.HWND{ search, palette, preview }) |hwnd| {
        try testing.expectEqual(@as(i32, 0), w32.IsWindowVisible_(hwnd));
        try testing.expectEqual(@as(isize, @bitCast(@intFromPtr(destination))), w32.GetWindowLongPtrW(hwnd, w32.GWLP_HWNDPARENT));
    }
    try testing.expect(w32.DestroyWindow(source) != 0);
    source_alive = false;
    for ([_]w32.HWND{ child, search, palette, preview }) |hwnd| {
        try testing.expect(Native.IsWindow(hwnd) != 0);
    }
    try testing.expectEqual(@as(?w32.HWND, child), surface.hwnd);
    try testing.expect(surface.core_surface_ready);

    // Popup WM_DESTROY must clear only its own cached handles/state. The
    // terminal remains usable, and a later open can create a new popup.
    surface.search_active = true;
    surface.search_total = 3;
    surface.search_selected = 1;
    try testing.expect(w32.DestroyWindow(search) != 0);
    try testing.expect(surface.search_hwnd == null);
    try testing.expect(surface.search_edit == null);
    try testing.expect(surface.search_count_label == null);
    try testing.expect(!surface.search_active);
    try testing.expect(surface.search_total == null);
    try testing.expect(surface.search_selected == null);
    try testing.expectEqual(@as(?w32.HWND, palette), surface.palette_hwnd);
    try testing.expectEqual(@as(?w32.HWND, child), surface.hwnd);
    try testing.expect(surface.core_surface_ready);

    surface.palette_active = true;
    try testing.expect(w32.DestroyWindow(palette) != 0);
    try testing.expect(surface.palette_hwnd == null);
    try testing.expect(surface.palette_edit == null);
    try testing.expect(!surface.palette_active);
    try testing.expectEqual(@as(?w32.HWND, child), surface.hwnd);
    try testing.expect(surface.core_surface_ready);

    try testing.expect(w32.DestroyWindow(child) != 0);
    try testing.expect(surface.hwnd == null);
    try testing.expect(!surface.core_surface_ready);
}

/// Test fixture: a hidden terminal-class window bound to a Surface with just
/// enough core state to turn keyboard messages into terminal input. Messages
/// are posted to this window and pumped through `dispatchMessage`, so the
/// tests need no focus, renderer, child process, or global input.
///
/// Windows keeps this thread's key state in line with the real keyboard,
/// which someone may be typing on. Post only messages that the surface
/// handles without reading it: Unicode packets and WM_CHAR. Typed keys are
/// tested in Surface.zig, with a stand-in for the keyboard.
const KeyboardMessageTest = struct {
    const terminal = @import("../../terminal/main.zig");
    const termio = @import("../../termio.zig");
    const alloc = std.testing.allocator;
    const class_name = std.unicode.utf8ToUtf16LeStringLiteral("GhosttyKeyboardMessageTest");

    core_app: CoreApp,
    app: App,
    window: Window,
    mutex: std.Io.Mutex,
    surface: *Surface,
    container: w32.HWND,
    hwnd: w32.HWND,

    fn init(self: *KeyboardMessageTest, win32_input: bool) !void {
        const instance = w32.GetModuleHandleW(null) orelse return error.Win32Error;

        const atom = w32.RegisterClassExW(&.{
            .cbSize = @sizeOf(w32.WNDCLASSEXW),
            .style = 0,
            .lpfnWndProc = &surfaceWndProc,
            .cbClsExtra = 0,
            .cbWndExtra = 0,
            .hInstance = instance,
            .hIcon = null,
            .hCursor = null,
            .hbrBackground = null,
            .lpszMenuName = null,
            .lpszClassName = class_name,
            .hIconSm = null,
        });
        if (atom == 0) return error.Win32Error;
        errdefer _ = w32.UnregisterClassW(class_name, instance);

        const empty = std.unicode.utf8ToUtf16LeStringLiteral("");
        self.container = w32.CreateWindowExW(0, std.unicode.utf8ToUtf16LeStringLiteral("STATIC"), empty, 0, 0, 0, 1, 1, null, null, instance, null) orelse return error.Win32Error;
        errdefer _ = w32.DestroyWindow(self.container);
        self.hwnd = w32.CreateWindowExW(0, class_name, empty, w32.WS_CHILD, 0, 0, 1, 1, self.container, null, instance, null) orelse return error.Win32Error;

        self.core_app = undefined;
        self.core_app.alloc = alloc;
        self.core_app.surfaces = .empty;
        self.app = .{ .core_app = &self.core_app, .config = undefined, .hinstance = instance, .terminal_class_atom = atom };
        self.window = .{ .app = &self.app };
        self.mutex = .init;

        const surface = try alloc.create(Surface);
        errdefer alloc.destroy(surface);
        surface.* = .{ .app = &self.app, .hwnd = self.hwnd, .parent_window = &self.window, .core_surface_ready = true };
        const core = &surface.core_surface;
        core.id = 1;
        core.mouse = .{};
        core.keyboard = .{};
        core.pressed_key = null;
        core.inspector = null;
        core.child_exited = false;
        core.readonly = false;
        core.config = try .init(alloc, &.{});
        errdefer core.config.deinit();
        core.io.terminal = try terminal.Terminal.init(global.io(), alloc, .{ .cols = 8, .rows = 2 });
        errdefer core.io.terminal.deinit(alloc);
        core.io.terminal.modes.set(.win32_input, win32_input);
        core.renderer_state.mutex = &self.mutex;
        core.renderer_thread.wakeup = try global.xev.Async.init();
        errdefer core.renderer_thread.wakeup.deinit();
        core.io.mailbox = try termio.Mailbox.initSPSC(alloc);
        self.surface = surface;
        _ = w32.SetWindowLongPtrW(self.hwnd, w32.GWLP_USERDATA, @bitCast(@intFromPtr(surface)));
    }

    fn deinit(self: *KeyboardMessageTest) void {
        // Detach first so destruction does not reach the surface.
        _ = w32.SetWindowLongPtrW(self.hwnd, w32.GWLP_USERDATA, 0);
        _ = w32.DestroyWindow(self.container);
        _ = w32.UnregisterClassW(class_name, self.app.hinstance);
        const core = &self.surface.core_surface;
        core.io.mailbox.deinit(alloc);
        core.renderer_thread.wakeup.deinit();
        core.io.terminal.deinit(alloc);
        core.config.deinit();
        alloc.destroy(self.surface);
    }

    fn post(self: *const KeyboardMessageTest, message: u32, wparam: usize, lparam: isize) !void {
        if (w32.PostMessageW(self.hwnd, message, wparam, lparam) == 0) return error.Win32Error;
    }

    /// Post what SendInput with KEYEVENTF_UNICODE delivers for one UTF-16
    /// code unit: a VK_PACKET key-down, the WM_CHAR that TranslateMessage
    /// posts for it, and the key-up. Only real injected input makes
    /// TranslateMessage supply the character, so it is posted here.
    fn postPacket(self: *const KeyboardMessageTest, char: u16) !void {
        try self.post(w32.WM_KEYDOWN, w32.VK_PACKET, 1);
        try self.post(w32.WM_CHAR, char, 1);
        try self.post(w32.WM_KEYUP, w32.VK_PACKET, 0xC0000001);
    }

    /// Run every queued message for the terminal window through the main
    /// loop's translate-and-dispatch step. Returns how many were WM_CHAR.
    fn pump(self: *const KeyboardMessageTest) usize {
        var chars: usize = 0;
        var msg: w32.MSG = undefined;
        while (w32.PeekMessageW(&msg, self.hwnd, 0, 0, w32.PM_REMOVE) != 0) {
            if (msg.message == w32.WM_CHAR) chars += 1;
            self.app.dispatchMessage(&msg);
        }
        return chars;
    }

    /// Pump, then compare the bytes queued for the terminal program.
    fn expectInput(self: *const KeyboardMessageTest, expected: []const u8) !void {
        _ = self.pump();
        var actual: std.ArrayList(u8) = .empty;
        defer actual.deinit(alloc);
        while (self.surface.core_surface.io.mailbox.spsc.queue.pop(global.io())) |msg| {
            defer msg.deinit();
            switch (msg) {
                .write_small => |write| try actual.appendSlice(alloc, write.data[0..write.len]),
                else => return error.UnexpectedTerminalMessage,
            }
        }
        try std.testing.expectEqualStrings(expected, actual.items);
    }
};

test "message loop translates IME and injected Unicode keys for terminal windows" {
    var t: KeyboardMessageTest = undefined;
    try t.init(true);
    defer t.deinit();

    const Case = struct { hwnd: w32.HWND, message: u32, key: usize, translate: bool };
    for ([_]Case{
        // The surface translates ordinary keys itself (see App.run).
        .{ .hwnd = t.hwnd, .message = w32.WM_KEYDOWN, .key = 'A', .translate = false },
        .{ .hwnd = t.hwnd, .message = w32.WM_KEYUP, .key = 'A', .translate = false },
        .{ .hwnd = t.hwnd, .message = w32.WM_SYSKEYDOWN, .key = 'A', .translate = false },
        .{ .hwnd = t.hwnd, .message = w32.WM_SYSKEYUP, .key = 'A', .translate = false },
        // Keys owned by the IME and Unicode packets from SendInput carry no
        // key to translate. Only TranslateMessage turns them into
        // composition messages or WM_CHAR.
        .{ .hwnd = t.hwnd, .message = w32.WM_KEYDOWN, .key = w32.VK_PROCESSKEY, .translate = true },
        .{ .hwnd = t.hwnd, .message = w32.WM_KEYDOWN, .key = w32.VK_PACKET, .translate = true },
        .{ .hwnd = t.hwnd, .message = w32.WM_KEYUP, .key = w32.VK_PACKET, .translate = true },
        .{ .hwnd = t.hwnd, .message = w32.WM_SYSKEYDOWN, .key = w32.VK_PACKET, .translate = true },
        // Only the low word names the virtual key, as in handleKeyEvent.
        .{ .hwnd = t.hwnd, .message = w32.WM_KEYDOWN, .key = (0x4E2D << 16) | @as(usize, w32.VK_PACKET), .translate = true },
        // Windows other than terminals, such as popup edit controls.
        .{ .hwnd = t.container, .message = w32.WM_KEYDOWN, .key = 'A', .translate = true },
        .{ .hwnd = t.container, .message = w32.WM_KEYDOWN, .key = w32.VK_PACKET, .translate = true },
    }) |case| {
        const msg: w32.MSG = .{ .hwnd = case.hwnd, .message = case.message, .wParam = case.key, .lParam = 1, .time = 0, .pt = .{ .x = 0, .y = 0 } };
        std.testing.expectEqual(case.translate, t.app.translatesMessage(&msg)) catch |err| {
            std.debug.print("message=0x{x} key=0x{x} terminal={}\n", .{ case.message, case.key, case.hwnd == t.hwnd });
            return err;
        };
    }
}

test "ordinary terminal typing is not translated into WM_CHAR" {
    var t: KeyboardMessageTest = undefined;
    try t.init(true);
    defer t.deinit();

    // Only the message loop is under test. A surface that is not ready
    // ignores the key without reading the keyboard state.
    t.surface.core_surface_ready = false;

    // lParam of a first key-down and of its key-up, as Windows sends them.
    const down: isize = (0x39 << 16) | 1;
    try t.post(w32.WM_KEYDOWN, w32.VK_SPACE, down);
    try t.post(w32.WM_KEYUP, w32.VK_SPACE, 0xC0000000 | down);
    try std.testing.expectEqual(@as(usize, 0), t.pump());
}

test "injected Unicode text reaches the program as Win32 input records" {
    var t: KeyboardMessageTest = undefined;
    try t.init(true);
    defer t.deinit();

    try t.postPacket(0x4E2D);
    try t.expectInput("\x1b[0;0;20013;1;0;1_\x1b[0;0;20013;0;0;1_");

    // Above U+FFFF, SendInput delivers one packet per surrogate.
    try t.postPacket(0xD83D);
    try t.postPacket(0xDE00);
    try t.expectInput("\x1b[0;0;55357;1;0;1_\x1b[0;0;55357;0;0;1_" ++
        "\x1b[0;0;56832;1;0;1_\x1b[0;0;56832;0;0;1_");

    // A character posted on its own, as window-targeted automation does.
    try t.post(w32.WM_CHAR, 'z', 1);
    try t.expectInput("\x1b[0;0;122;1;0;1_\x1b[0;0;122;0;0;1_");

    // NUL and other C0 controls are not text. A posted packet translates
    // to NUL because only real injected input carries a character.
    try t.post(w32.WM_CHAR, 0, 1);
    try t.post(w32.WM_CHAR, 0x1B, 1);
    try t.expectInput("");

    t.surface.core_surface.readonly = true;
    try t.postPacket(0x4E2D);
    try t.post(w32.WM_CHAR, 'z', 1);
    try t.expectInput("");
}

test "injected Unicode text reaches the program as UTF-8 outside Win32 Input Mode" {
    var t: KeyboardMessageTest = undefined;
    try t.init(false);
    defer t.deinit();

    try t.postPacket(0x4E2D);
    try t.expectInput("\xe4\xb8\xad");

    try t.postPacket(0xD83D);
    try t.postPacket(0xDE00);
    try t.expectInput("\xf0\x9f\x98\x80");

    try t.post(w32.WM_CHAR, 0, 1);
    try t.expectInput("");

    t.surface.core_surface.readonly = true;
    try t.postPacket(0x4E2D);
    try t.expectInput("");
}

/// Hidden terminal HWNDs whose class routes to the real surfaceWndProc, with
/// no renderer behind them, for tests that dispatch file drops.
const TerminalWndProcTest = struct {
    /// Returns GMEM_INVALID_HANDLE once DragFinish has freed a drop handle.
    extern "kernel32" fn GlobalFlags(hMem: *anyopaque) callconv(.winapi) u32;
    const GMEM_INVALID_HANDLE: u32 = 0x8000;

    fn register(class: [*:0]const u16) !w32.HINSTANCE {
        const instance = w32.GetModuleHandleW(null) orelse return error.Win32Error;
        if (w32.RegisterClassExW(&.{
            .cbSize = @sizeOf(w32.WNDCLASSEXW),
            .style = 0,
            .lpfnWndProc = &surfaceWndProc,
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
        return instance;
    }

    fn create(class: [*:0]const u16, style: u32, parent: ?w32.HWND, instance: w32.HINSTANCE) !w32.HWND {
        return w32.CreateWindowExW(0, class, std.unicode.utf8ToUtf16LeStringLiteral(""), style, 0, 0, 1, 1, parent, null, instance, null) orelse error.Win32Error;
    }
};

test "a file drop on a terminal window that no live surface owns releases its drop handle" {
    const testing = std.testing;
    const Proc = TerminalWndProcTest;
    const class = std.unicode.utf8ToUtf16LeStringLiteral("GhosttyOrphanDropTest");
    const instance = try Proc.register(class);
    defer _ = w32.UnregisterClassW(class, instance);
    const container = try Proc.create(std.unicode.utf8ToUtf16LeStringLiteral("STATIC"), 0, null, instance);
    defer _ = w32.DestroyWindow(container);
    const terminal = try Proc.create(class, w32.WS_CHILD, container, instance);
    defer _ = w32.SetWindowLongPtrW(terminal, w32.GWLP_USERDATA, 0);
    const other = try testing.allocator.create(Surface);
    defer testing.allocator.destroy(other);
    other.* = .{ .app = undefined };

    // Releasing a pane clears GWLP_USERDATA but keeps its hidden HWND until
    // the window is destroyed, so a drop queued behind the pane's WM_CLOSE is
    // dispatched after its surface is gone. A surface that does not own the
    // HWND does not take a drop either. Each drop handle comes with its
    // message, and DefWindowProcW does not release it.
    for ([_]isize{ 0, @bitCast(@intFromPtr(other)) }) |userdata| {
        _ = w32.SetWindowLongPtrW(terminal, w32.GWLP_USERDATA, userdata);
        const handle = try Surface.testDropHandle(&.{"C:\\drop\\late.txt"});
        try testing.expect(w32.PostMessageW(terminal, w32.WM_DROPFILES, handle, 0) != 0);
        var msg: w32.MSG = undefined;
        try testing.expect(w32.PeekMessageW(&msg, terminal, w32.WM_DROPFILES, w32.WM_DROPFILES, w32.PM_REMOVE) != 0);
        _ = w32.DispatchMessageW(&msg);
        try testing.expectEqual(Proc.GMEM_INVALID_HANDLE, Proc.GlobalFlags(@ptrFromInt(handle)));
    }
}

test "destroying a terminal window releases file drops still queued for it" {
    const testing = std.testing;
    const Proc = TerminalWndProcTest;
    const class = std.unicode.utf8ToUtf16LeStringLiteral("GhosttyQueuedDropTest");
    const instance = try Proc.register(class);
    defer _ = w32.UnregisterClassW(class, instance);
    var app: App = .{ .core_app = undefined, .config = undefined, .hinstance = instance };
    const surface = try testing.allocator.create(Surface);
    defer testing.allocator.destroy(surface);
    surface.* = .{ .app = &app };

    // Destroying a window discards the messages still queued for it, with
    // the drop handles they carry. Closing a window destroys the hidden
    // HWNDs of the panes it has released along with it, replacing a pane's
    // HWND destroys the old one alone, and a live pane can lose its HWND.
    const Case = enum { with_window, alone, live };
    for ([_]Case{ .with_window, .alone, .live }) |case| {
        errdefer std.debug.print("failing queued drop case: {s}\n", .{@tagName(case)});
        const container = try Proc.create(std.unicode.utf8ToUtf16LeStringLiteral("STATIC"), 0, null, instance);
        var container_alive = true;
        defer if (container_alive) {
            _ = w32.DestroyWindow(container);
        };
        const terminal = try Proc.create(class, w32.WS_CHILD, container, instance);
        if (case == .live) {
            surface.hwnd = terminal;
            _ = w32.SetWindowLongPtrW(terminal, w32.GWLP_USERDATA, @bitCast(@intFromPtr(surface)));
        }
        const handle = try Surface.testDropHandle(&.{"C:\\drop\\queued.txt"});
        try testing.expect(w32.PostMessageW(terminal, w32.WM_DROPFILES, handle, 0) != 0);
        const destroyed = if (case == .with_window) container else terminal;
        try testing.expect(w32.DestroyWindow(destroyed) != 0);
        container_alive = destroyed != container;
        try testing.expectEqual(Proc.GMEM_INVALID_HANDLE, Proc.GlobalFlags(@ptrFromInt(handle)));
    }
    // Releasing the drops leaves the live pane's own teardown in place.
    try testing.expect(surface.hwnd == null);
}

test "releasing file drops queued for a terminal window keeps a pending quit" {
    const testing = std.testing;
    const Proc = TerminalWndProcTest;
    const class: [*:0]const u16 = std.unicode.utf8ToUtf16LeStringLiteral("GhosttyQuitDropTest");
    const instance = try Proc.register(class);
    defer _ = w32.UnregisterClassW(class, instance);

    // Closing the last window posts the quit from the window's WM_DESTROY,
    // before Win32 destroys the hidden HWNDs of the panes it has released.
    // Once no other message is posted to the thread, PeekMessageW returns a
    // pending WM_QUIT whatever its filter, and the quit's wParam is its exit
    // code, not a drop handle. Each case runs on a new thread, which starts
    // with an empty queue and keeps the quit out of the test runner's.
    const Outcome = struct {
        drop_flags: u32 = 0,
        quit_code: ?usize = null,
        err: ?anyerror = null,
    };
    // Records each handle the release passes to DragFinish, and frees only
    // the drop. Otherwise a call with the quit's exit code shows only by
    // chance: a zero code is skipped as an empty wParam, and the real
    // DragFinish on a non-zero one may fail silently or corrupt the heap.
    const Native = struct {
        var drop: usize = 0;
        var finished: [2]usize = undefined;
        var finish_count: usize = 0;

        fn DragFinish(hdrop: w32.HDROP) void {
            if (finish_count < finished.len) finished[finish_count] = @intFromPtr(hdrop);
            finish_count += 1;
            if (@intFromPtr(hdrop) == drop) w32.DragFinish(hdrop);
        }
    };
    const Case = struct {
        fn run(class_name: [*:0]const u16, inst: w32.HINSTANCE, exit_code: i32, observe: bool, outcome: *Outcome) void {
            closeWindow(class_name, inst, exit_code, observe, outcome) catch |err| {
                outcome.err = err;
            };
        }

        fn closeWindow(class_name: [*:0]const u16, inst: w32.HINSTANCE, exit_code: i32, observe: bool, outcome: *Outcome) !void {
            const container = try Proc.create(std.unicode.utf8ToUtf16LeStringLiteral("STATIC"), 0, null, inst);
            var container_alive = true;
            defer if (container_alive) {
                _ = w32.DestroyWindow(container);
            };
            const terminal = try Proc.create(class_name, w32.WS_CHILD, container, inst);
            // The app's loop handles what creating a window posts, such as
            // WM_DWMNCRENDERINGCHANGED, long before the window closes.
            var queued: w32.MSG = undefined;
            while (w32.PeekMessageW(&queued, null, 0, 0, w32.PM_REMOVE) != 0) _ = w32.DispatchMessageW(&queued);
            const handle = try Surface.testDropHandle(&.{"C:\\drop\\quit.txt"});
            if (w32.PostMessageW(terminal, w32.WM_DROPFILES, handle, 0) == 0) return error.Win32Error;
            w32.PostQuitMessage(exit_code);
            if (observe) {
                // Release the queue as the terminal's WM_DESTROY does, with
                // DragFinish observed. The window is destroyed only after
                // the quit has been taken below.
                Native.drop = handle;
                releaseQueuedDropsWithNative(terminal, Native);
            } else {
                if (w32.DestroyWindow(container) == 0) return error.Win32Error;
                container_alive = false;
            }
            outcome.drop_flags = Proc.GlobalFlags(@ptrFromInt(handle));
            var msg: w32.MSG = undefined;
            if (w32.PeekMessageW(&msg, null, w32.WM_QUIT, w32.WM_QUIT, w32.PM_REMOVE) != 0)
                outcome.quit_code = msg.wParam;
        }
    };
    const Scenario = struct { exit_code: i32, observe: bool = false };
    for ([_]Scenario{
        // First, because passing the exit code to the real DragFinish can
        // end the process with heap corruption before any assertion runs.
        .{ .exit_code = 7, .observe = true },
        .{ .exit_code = 0 },
        .{ .exit_code = 7 },
    }) |scenario| {
        errdefer std.debug.print("failing quit exit code: {d}, DragFinish observed: {}\n", .{ scenario.exit_code, scenario.observe });
        Native.finish_count = 0;
        var outcome: Outcome = .{};
        const thread = try std.Thread.spawn(.{}, Case.run, .{ class, instance, scenario.exit_code, scenario.observe, &outcome });
        thread.join();
        if (outcome.err) |err| return err;
        try testing.expectEqual(Proc.GMEM_INVALID_HANDLE, outcome.drop_flags);
        const expected: usize = @intCast(scenario.exit_code);
        try testing.expectEqual(@as(?usize, expected), outcome.quit_code);
        // DragFinish took the drop handle alone, never the exit code.
        if (scenario.observe) {
            try testing.expectEqual(@as(usize, 1), Native.finish_count);
            try testing.expectEqual(Native.drop, Native.finished[0]);
        }
    }
}

test "core tickFor stops at its limit and reports what is left" {
    const testing = std.testing;
    var core: CoreApp = undefined;
    try core.init(testing.allocator);
    defer core.deinit();

    // No surface has this ID, so the app drops the messages.
    const message: CoreApp.Message = .{ .surface_message = .{ .surface_id = 1, .message = .ring_bell } };
    for (0..3) |_| try testing.expect(core.mailbox.push(global.io(), message, .instant) > 0);

    // A limit that has already passed still handles one message.
    try testing.expect(try core.tickFor(.zero));
    try testing.expectEqual(2, core.mailbox.len);
    try testing.expect(!try core.tickFor(.fromMilliseconds(60_000)));
    try testing.expectEqual(0, core.mailbox.len);
    try testing.expect(!try core.tickFor(.zero));
}

test "a tick right after another one lets waiting input, painting and timers go first" {
    const testing = std.testing;
    const hinstance = w32.GetModuleHandleW(null).?;
    const class = std.unicode.utf8ToUtf16LeStringLiteral("GhosttyTickTest");
    const wc: w32.WNDCLASSEXW = .{
        .cbSize = @sizeOf(w32.WNDCLASSEXW),
        .style = 0,
        .lpfnWndProc = msgWndProc,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .hInstance = hinstance,
        .hIcon = null,
        .hCursor = null,
        .hbrBackground = null,
        .lpszMenuName = null,
        .lpszClassName = class,
        .hIconSm = null,
    };
    if (w32.RegisterClassExW(&wc) == 0) return error.Win32Error;
    defer _ = w32.UnregisterClassW(class, hinstance);
    const hwnd = w32.CreateWindowExW(0, class, class, 0, 0, 0, 0, 0, w32.HWND_MESSAGE, null, hinstance, null) orelse
        return error.Win32Error;
    defer _ = w32.DestroyWindow(hwnd);

    var core: CoreApp = undefined;
    try core.init(testing.allocator);
    defer core.deinit();
    var app: App = .{
        .core_app = &core,
        .config = try Config.default(testing.allocator),
        .msg_hwnd = hwnd,
        .hinstance = hinstance,
    };
    defer app.config.deinit();
    _ = w32.SetWindowLongPtrW(hwnd, w32.GWLP_USERDATA, @bitCast(@intFromPtr(&app)));
    defer _ = w32.SetWindowLongPtrW(hwnd, w32.GWLP_USERDATA, 0);

    const mailbox: CoreApp.Mailbox = .{ .rt_app = &app, .mailbox = &core.mailbox };
    // No surface has this ID, so the app drops the messages.
    const message: CoreApp.Message = .{ .surface_message = .{ .surface_id = 1, .message = .ring_bell } };

    // A timer stands for input and painting, which also wait until no posted
    // message is left.
    const other_timer = w32.SetTimer(null, 0, w32.USER_TIMER_MINIMUM, null);
    if (other_timer == 0) return error.Win32Error;
    defer _ = w32.KillTimer(null, other_timer);
    const armed = w32.GetTickCount64();
    while (w32.GetQueueStatus(w32.QS_TIMER) >> 16 == 0) {
        if (w32.GetTickCount64() - armed > 10_000) return error.NoTimer;
        try std.Thread.yield();
    }

    // The first tick runs at once.
    _ = mailbox.push(message, .instant);
    app.tick();
    try testing.expectEqual(0, core.mailbox.len);

    // The next one comes too soon after it.
    app.last_tick = .now(global.io(), .awake);
    _ = mailbox.push(message, .instant);
    app.tick();
    try testing.expectEqual(1, core.mailbox.len);
    try testing.expect(app.wakeup_pending.load(.seq_cst));

    // It is only delayed.
    const start = w32.GetTickCount64();
    var msg: w32.MSG = undefined;
    while (core.mailbox.len > 0) {
        if (w32.GetTickCount64() - start > 10_000) return error.TickLost;
        if (w32.PeekMessageW(&msg, null, 0, 0, w32.PM_REMOVE) != 0) _ = w32.DispatchMessageW(&msg);
    }
}

test "a thread of a closing surface does not wait for room in the app's mailbox" {
    const testing = std.testing;
    var core: CoreApp = undefined;
    try core.init(testing.allocator);
    defer core.deinit();
    // Without a window, wakeups do nothing.
    var app: App = undefined;
    app.msg_hwnd = null;
    const surface = try testing.allocator.create(CoreSurface);
    defer testing.allocator.destroy(surface);
    surface.id = 1;
    surface.closing = .init(false);
    const mailbox: apprt.surface.Mailbox = .{
        .surface = surface,
        .app = .{ .rt_app = &app, .mailbox = &core.mailbox },
    };
    while (mailbox.push(.ring_bell, .instant) > 0) {}

    const Sender = struct {
        fn run(target: apprt.surface.Mailbox, sent: *usize) void {
            // Too long for the small variant, so testing.allocator reports
            // it if the message is dropped and not freed.
            const pwd: [apprt.surface.Message.WriteReq.Small.Max + 1]u8 = @splat('/');
            const request = apprt.surface.Message.WriteReq.init(testing.allocator, @as([]const u8, &pwd)) catch unreachable;
            sent.* = target.push(.{ .pwd_change = request }, .forever);
        }
    };
    var sent: usize = 1;
    const thread = try std.Thread.spawn(.{}, Sender.run, .{ mailbox, &sent });
    surface.closing.store(true, .release);
    thread.join();
    try testing.expectEqual(0, sent);
}

test "export terminal IO requires a surface target" {
    var app: App = undefined;
    try std.testing.expect(!try app.performAction(.app, .export_terminal_io, .{ .contents = "test contents" }));
}

test "open URL is deferred and owns its input until dispatch" {
    const testing = std.testing;
    // A system message-only window lets us inspect the posted request
    // without launching a browser or initializing a renderer.
    const hwnd = w32.CreateWindowExW(
        0,
        std.unicode.utf8ToUtf16LeStringLiteral("STATIC"),
        std.unicode.utf8ToUtf16LeStringLiteral(""),
        0,
        0,
        0,
        0,
        0,
        w32.HWND_MESSAGE,
        null,
        null,
        null,
    ) orelse return error.Win32Error;
    defer _ = w32.DestroyWindow(hwnd);

    var core_app: CoreApp = undefined;
    core_app.alloc = testing.allocator;
    var app: App = undefined;
    app.core_app = &core_app;
    app.msg_hwnd = hwnd;
    defer app.discardPendingOpenUrls();

    // Invalid UTF-8 also keeps a regression to synchronous ShellExecuteW
    // from launching a browser in the test runner.
    const original = "https://example.com/\xff";
    var url = original.*;
    try testing.expect(try app.performAction(.app, .open_url, .{
        .kind = .osc8,
        .url = &url,
    }));
    @memset(&url, 'x');

    var msg: w32.MSG = undefined;
    try testing.expect(w32.PeekMessageW(&msg, hwnd, WM_APP_OPEN_URL, WM_APP_OPEN_URL, w32.PM_REMOVE) != 0);
    const request: *OpenUrlRequest = @ptrFromInt(msg.wParam);
    _ = w32.SetWindowLongPtrW(hwnd, w32.GWLP_USERDATA, @bitCast(@intFromPtr(&app)));
    defer _ = msgWndProc(hwnd, msg.message, msg.wParam, msg.lParam);
    try testing.expectEqualStrings(original, request.url);
    try testing.expectEqual(apprt.action.OpenUrl.Kind.osc8, request.kind);
}

test "open URL frees undelivered requests" {
    const testing = std.testing;
    const hwnd = w32.CreateWindowExW(
        0,
        std.unicode.utf8ToUtf16LeStringLiteral("STATIC"),
        std.unicode.utf8ToUtf16LeStringLiteral(""),
        0,
        0,
        0,
        0,
        0,
        w32.HWND_MESSAGE,
        null,
        null,
        null,
    ) orelse return error.Win32Error;
    var window_alive = true;
    defer if (window_alive) {
        _ = w32.DestroyWindow(hwnd);
    };

    var core_app: CoreApp = undefined;
    core_app.alloc = testing.allocator;
    var app: App = undefined;
    app.core_app = &core_app;
    app.msg_hwnd = hwnd;
    defer app.discardPendingOpenUrls();

    try testing.expect(try app.performAction(.app, .open_url, .{
        .kind = .osc8,
        .url = "",
    }));
    var msg: w32.MSG = undefined;
    try testing.expectEqual(@as(i32, 0), w32.PeekMessageW(&msg, hwnd, WM_APP_OPEN_URL, WM_APP_OPEN_URL, w32.PM_REMOVE));

    // The testing allocator detects leaks both when shutdown discards a
    // successfully posted request and when PostMessageW fails.
    for (0..2) |_| {
        try testing.expect(try app.performAction(.app, .open_url, .{
            .kind = .osc8,
            .url = "https://example.com/\xff",
        }));
    }
    // One request has already been dequeued when run() notices a quit;
    // the other is still pending when terminate() destroys the HWND.
    try testing.expect(w32.PeekMessageW(&msg, hwnd, WM_APP_OPEN_URL, WM_APP_OPEN_URL, w32.PM_REMOVE) != 0);
    app.discardOpenUrlRequest(msg);
    app.discardPendingOpenUrls();
    try testing.expectEqual(@as(i32, 0), w32.PeekMessageW(&msg, hwnd, WM_APP_OPEN_URL, WM_APP_OPEN_URL, w32.PM_REMOVE));

    try testing.expect(w32.DestroyWindow(hwnd) != 0);
    window_alive = false;
    try testing.expect(try app.performAction(.app, .open_url, .{
        .kind = .osc8,
        .url = "https://example.com/\xff",
    }));
    app.msg_hwnd = null;
    try testing.expect(try app.performAction(.app, .open_url, .{
        .kind = .osc8,
        .url = "https://example.com/\xff",
    }));
}

test "update check off skips startup before accessing application state" {
    var app: App = undefined;
    app.config.@"auto-update" = .off;
    // No core_app or message window is needed when checks are disabled.
    app.startUpdate(.automatic);
}

test "update messages fit their notification" {
    const t = std.testing;
    const data: w32.NOTIFYICONDATAW = undefined;
    for (std.enums.values(Updater.Event.Kind)) |kind| {
        var event: Updater.Event = .{ .kind = kind, .channel = .tip };
        event.version_len = event.version_buf.len;
        @memset(&event.version_buf, '9');
        event.manager_len = event.manager_buf.len;
        @memset(&event.manager_buf, 'm');
        var buf: [256]u8 = undefined;
        const message = try UpdateMessage.init(&buf, &event);
        try t.expect(message.title.len > 0 and message.title.len < data.szInfoTitle.len);
        try t.expect(message.body.len > 0 and message.body.len < data.szInfo.len);
    }

    var event: Updater.Event = .{ .kind = .installable };
    const version = "1.4.2-tip.6+8ad58fd83";
    @memcpy(event.version_buf[0..version.len], version);
    event.version_len = version.len;
    var buf: [256]u8 = undefined;
    const message = try UpdateMessage.init(&buf, &event);
    try t.expect(message.click == .install);
    try t.expect(std.mem.startsWith(u8, message.body, "Version 1.4.2-tip.6 is available."));
}

test "native desktop notifications replace by pane and content, route clicks, and withdraw on focus and teardown" {
    const t = std.testing;
    // Only the fake Shell_NotifyIcon sink receives the tray operations.
    // A hidden HWND owns the timers and dispatches the real Win32 callbacks.
    const Mock = struct {
        var active: [256]bool = @splat(false);
        var last: u32 = 0;
        var modified: usize = 0;
        var fail: bool = false;

        fn notify(op: u32, data: *w32.NOTIFYICONDATAW) callconv(.winapi) i32 {
            const id = data.uID;
            std.debug.assert(id >= Notifications.first_id and id < active.len);
            switch (op) {
                w32.NIM_ADD => {
                    std.debug.assert(!active[id] and data.uCallbackMessage == WM_APP_TRAY);
                    std.debug.assert(data.uFlags & w32.NIF_INFO == 0);
                    active[id] = true;
                    last = id;
                },
                w32.NIM_MODIFY => {
                    std.debug.assert(active[id] and data.uFlags == w32.NIF_INFO);
                    std.debug.assert(std.mem.indexOfScalar(u16, &data.szInfoTitle, 0) != null);
                    std.debug.assert(std.mem.indexOfScalar(u16, &data.szInfo, 0) != null);
                    modified += 1;
                    if (fail) return 0;
                },
                w32.NIM_DELETE => active[id] = false,
                else => unreachable,
            }
            return 1;
        }
    };
    Mock.active = @splat(false);
    Mock.modified = 0;
    Mock.fail = false;
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    const hwnd = w32.CreateWindowExW(0, wide("STATIC"), wide(""), 0, 0, 0, 100, 50, null, null, null, null) orelse return error.Win32Error;
    defer _ = w32.DestroyWindow(hwnd);
    const alloc = t.allocator;
    var core: CoreApp = undefined;
    try core.init(alloc);
    defer core.deinit();
    var app: App = .{ .core_app = &core, .config = try Config.default(alloc), .msg_hwnd = hwnd, .hinstance = w32.GetModuleHandleW(null).? };
    defer app.config.deinit();
    app.notifications.notify = Mock.notify;
    defer app.notifications.deinit(alloc, app.notificationSink());
    _ = w32.SetWindowLongPtrW(hwnd, w32.GWLP_USERDATA, @bitCast(@intFromPtr(&app)));
    var win: Window = .{ .app = &app, .tab_count = 2 };
    const panes = try alloc.alloc(Surface, 2);
    defer alloc.free(panes);
    var nodes: [2]SplitTree(Surface).Node = undefined;
    for (panes, 0..) |*pane, i| {
        pane.* = .{ .app = &app, .parent_window = &win, .core_surface_ready = true, .last_reported_visible = false };
        pane.core_surface.id = i + 10;
        pane.core_surface.app = &core;
        pane.core_surface.rt_surface = pane;
        pane.core_surface.focused = false;
        pane.core_surface.renderer_focus_delivered = true;
        try core.surfaces.append(alloc, pane);
        nodes[i] = .{ .leaf = pane };
        win.tab_active_surface[i] = pane;
        win.tab_trees[i] = .{ .arena = undefined, .nodes = nodes[i .. i + 1], .zoomed = null };
    }
    defer core.surfaces.clearRetainingCapacity();
    const a: apprt.Target = .{ .surface = &panes[0].core_surface };
    const b: apprt.Target = .{ .surface = &panes[1].core_surface };
    const notice: apprt.Action.Value(.desktop_notification) = .{ .title = "Build", .body = "Finished" };
    try t.expect(try app.performAction(a, .desktop_notification, notice));
    const old = Mock.last;
    try t.expect(try app.performAction(b, .desktop_notification, notice));
    const peer = Mock.last;
    try t.expect(try app.performAction(a, .desktop_notification, notice));
    const replacement = Mock.last;
    try t.expect(!Mock.active[old] and Mock.active[peer] and Mock.active[replacement]);
    try t.expectEqual(@as(usize, 2), app.notifications.entries.items.len);
    _ = msgWndProc(hwnd, WM_APP_TRAY, old, w32.NIN_BALLOONUSERCLICK);
    _ = msgWndProc(hwnd, w32.WM_TIMER, old, 0);
    try t.expectEqual(@as(usize, 0), win.active_tab);
    // The most recent send came from pane A. Clicking B still selects B.
    _ = msgWndProc(hwnd, WM_APP_TRAY, peer, w32.NIN_BALLOONUSERCLICK);
    try t.expectEqual(@as(usize, 1), win.active_tab);
    try t.expect(!Mock.active[peer] and Mock.active[replacement]);
    _ = msgWndProc(hwnd, WM_APP_TRAY, peer, w32.NIN_BALLOONUSERCLICK);
    try t.expectEqual(@as(usize, 1), app.notifications.entries.items.len);

    app.showDesktopNotification(a, "Build", "Failed");
    const different = Mock.last;
    app.showDesktopNotification(b, "Session", "Background");
    const background = Mock.last;
    panes[0].core_surface.focused = true;
    panes[0].handleFocus(true);
    try t.expect(!Mock.active[replacement] and !Mock.active[different] and Mock.active[background]);
    app.showDesktopNotification(a, "Focused", "Timeout");
    const focused = Mock.last;
    try t.expect(w32.KillTimer(hwnd, focused) != 0);
    try t.expectEqual(@as(i32, 0), w32.KillTimer(hwnd, background));
    _ = msgWndProc(hwnd, w32.WM_TIMER, focused, 0);
    try t.expect(!Mock.active[focused] and Mock.active[background]);
    panes[1].deinit();
    try t.expect(!Mock.active[background]);
    win.active_tab = 0;
    _ = msgWndProc(hwnd, WM_APP_TRAY, background, w32.NIN_BALLOONUSERCLICK);
    try t.expectEqual(@as(usize, 0), win.active_tab);

    app.showDesktopNotification(a, "", "Retry");
    const retained = Mock.last;
    Mock.fail = true;
    try t.expectError(error.NotificationUnavailable, app.notifications.send(alloc, app.notificationSink(), a.surface.id, false, "", "Retry"));
    try t.expect(!Mock.active[Mock.last] and Mock.active[retained]);
    _ = msgWndProc(hwnd, WM_APP_TRAY, retained, w32.NIN_BALLOONTIMEOUT);
    try t.expectEqual(@as(usize, 0), app.notifications.entries.items.len);

    // A noisy pane evicts only its own oldest notice.
    Mock.fail = false;
    app.showDesktopNotification(.app, product.name, "Persistent");
    const independent = Mock.last;
    var oldest: u32 = 0;
    for (0..65) |i| {
        var buf: [32]u8 = undefined;
        app.showDesktopNotification(a, "Output", try std.mem.print(&buf, "{d}", .{i}));
        if (i == 0) oldest = Mock.last;
    }
    try t.expect(!Mock.active[oldest] and Mock.active[independent]);
    try t.expectEqual(@as(usize, 65), app.notifications.entries.items.len);
    app.clearDesktopNotifications(a.surface.id);
    _ = msgWndProc(hwnd, WM_APP_TRAY, independent, w32.NIN_BALLOONHIDE);
    try t.expectEqual(@as(usize, 0), app.notifications.entries.items.len);
}

test "undo and redo report nothing to do on empty stacks" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var core: CoreApp = undefined;
    try core.init(alloc);
    defer core.deinit();
    var app: App = .{
        .core_app = &core,
        .hinstance = w32.GetModuleHandleW(null) orelse return error.Win32Error,
        .config = try Config.default(alloc),
    };
    defer app.config.deinit();
    defer app.undo.clear(alloc, &app);
    try testing.expect(!app.requestUndo(.undo));
    try testing.expect(!app.requestUndo(.redo));
    try testing.expect(!app.applyUndo(.undo, 0));
}
