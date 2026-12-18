//! Win32 Surface. Each Surface corresponds to one HWND (window) and
//! owns an OpenGL (WGL) context for rendering.
const Surface = @This();

const std = @import("std");
const product = @import("product.zig");
const Allocator = std.mem.Allocator;
const apprt = @import("../../apprt.zig");
const configpkg = @import("../../config.zig");
const input = @import("../../input.zig");
const terminal = @import("../../terminal/main.zig");
const termio = @import("../../termio.zig");
const CoreSurface = @import("../../Surface.zig");
const internal_os = @import("../../os/main.zig");
const global = @import("../../global.zig");

const App = @import("App.zig");
const Window = @import("Window.zig");
const w32 = @import("win32.zig");
const Clipboard = @import("Clipboard.zig");
const Scrollbar = @import("Scrollbar.zig").Scrollbar;
const Accessibility = @import("Accessibility.zig");

const log = std.log.scoped(.win32);

pub const WM_OPAQUE_PRESENTATION_FALLBACK = w32.WM_APP + 20;

/// Posted to a pane when an input event ends that a close of the pane's tab
/// waited for (see deferClose).
pub const WM_CLOSE_TAB = w32.WM_APP + 22;

/// Posted to a pane when an input event ends that deferred key messages
/// (see replayKeyMessages).
pub const WM_REPLAY_KEY_MESSAGES = w32.WM_APP + 30;

/// Posted to the HWND of a released pane once nothing uses it any more, so
/// that the message loop destroys it (see destroyReleasedWindow).
pub const WM_DESTROY_RELEASED_PANE = w32.WM_APP + 31;

/// What a close that waits for an input event closes, from the narrowest to
/// the widest.
pub const CloseScope = enum { pane, tab, window };

pub const OpaqueFallback = enum(u8) {
    idle,
    requested,
    waiting_for_ui,
    replacing,
    ready,
    failed,
    cancelled,
};

/// The Win32 window handle.
hwnd: ?w32.HWND = null,

/// Device context for the window (with CS_OWNDC, this persists for the
/// lifetime of the window).
hdc: ?w32.HDC = null,

/// WGL OpenGL rendering context.
hglrc: ?w32.HGLRC = null,

/// Current client area dimensions in pixels.
width: u32 = 800,
height: u32 = 600,

/// DPI scale factor (DPI / 96.0).
scale: f32 = 1.0,

/// The parent App.
app: *App,

/// The parent Window that contains this Surface as a tab.
parent_window: *Window = undefined,
transparency_supported: bool = false,

/// Last title reported by the core for getTitle/copy-title consumers.
title_len: usize = 0,
title: [4096]u8 = std.mem.zeroes([4096]u8),
title_override: ?[:0]const u8 = null,
/// When the window last showed a title that the program set, and whether a
/// timer will show a newer one.
title_shown_ms: ?u64 = null,
title_timer: bool = false,

/// The core terminal surface. Initialized by init() after creating
/// the window and WGL context. Manages fonts, renderer, PTY, and IO.
core_surface: CoreSurface = undefined,

/// Whether core_surface has been fully initialized. Win32 messages
/// (WM_SETFOCUS, WM_SIZE, etc.) can arrive during init before
/// core_surface is ready — handlers must check this flag.
core_surface_ready: bool = false,

/// Whether core_surface.init() completed successfully (ever).
/// Different from core_surface_ready which is cleared during shutdown.
core_surface_initialized: bool = false,

/// Buffered high surrogate from WM_CHAR for supplementary plane characters.
/// Win32 delivers codepoints > U+FFFF as two WM_CHAR messages (surrogate pair).
high_surrogate: u16 = 0,

/// Mirrors the pending dead key owned by this focused thread's ToUnicode
/// calls. Both keyboard encoders update it; focus loss drains and clears it.
dead_key_pending: bool = false,

/// Whether the pending dead key was typed by a key held in the core's
/// pending key sequence. If a binding discards that sequence, the dead key
/// is drained too, since the program never received it (see
/// settleKeySequence).
dead_key_held: bool = false,

/// Win32 Input Mode keys whose latest key-down is held in the core's pending
/// key sequence, to be written only if no binding consumes the sequence
/// (see routeWin32InputKey). Keys are indexed as in program_keys.
key_sequence_keys: std.bit_set.Static(256) = .empty,

/// The keys of key_sequence_keys whose key-up is held after that key-down.
key_sequence_released: std.bit_set.Static(256) = .empty,

/// The core's keySequenceFlushes when settleKeySequence last accounted for
/// the held keys.
key_sequence_flushes: usize = 0,

/// Win32 Input Mode keys whose key-down reached the program, directly or in
/// a written key sequence, and whose key-up has not. Only their key-ups are
/// written (see routeWin32InputKey). Keys are indexed by virtual key, with
/// Shift, Ctrl and Alt split by side (see win32InputKeyIndex).
program_keys: std.bit_set.Static(256) = .empty,

/// The latest Win32 Input Mode key-down of each key in program_keys and
/// key_sequence_keys, by the same index, so that a pane losing focus can
/// write their key-ups (see releaseHeldKeys).
held_keys: [256]HeldKey = @splat(.{}),

/// The pane lost the keyboard focus while an input event was being
/// delivered, after releaseHeldKeys wrote the key-ups of the keys held then.
/// The window that took the focus gets the key-up of a key that the event
/// writes afterwards. The next key event clears it.
focus_lost_in_input_event: bool = false,

/// While set, writeWin32InputSequence holds records in the core's pending
/// key sequence instead of writing them to the pty.
holding_key_sequence_input: bool = false,

/// Bitmask of currently-pressed mouse buttons (left=1, right=2,
/// middle=4). Used so SetCapture/ReleaseCapture only run on the
/// 0→nonzero and nonzero→0 transitions; without this, a right-click
/// in the middle of a left-button drag would call SetCapture again
/// (replacing capture) and the next button-up would release prematurely.
mouse_button_mask: u3 = 0,

/// Buttons whose release releaseMouseButtons passed to the core before their
/// button-up message arrived. That message, should it still arrive, is
/// dropped, so that the core sees each release once.
mouse_buttons_released: u3 = 0,

/// Client position of the last mouse message this pane handled: a move, a
/// button or the wheel. getCursorPos returns it, as the GTK and embedded
/// runtimes return theirs, so that the core resolves a click it handles late
/// where it happened, not where the pointer is now. Null before the first.
cursor_pos: ?apprt.CursorPos = null,

/// Client position last passed to the core's cursorPosCallback. Windows also
/// sends WM_MOUSEMOVE when the pointer has not moved, for example when a
/// window is shown, hidden, moved or resized under it. One at this position
/// is not passed on, or the core would show a pointer that
/// mouse-hide-while-typing hid.
core_cursor_pos: ?apprt.CursorPos = null,

/// Whether an IME composition session is active. When true, handleKeyEvent
/// skips VK_PROCESSKEY events (the IME is intercepting keys), and composed
/// text is extracted from WM_IME_COMPOSITION instead.
ime_composing: bool = false,

/// The UTF-16 units that ToUnicode produced for the last key-down, in either
/// keyboard encoder. App.run does not pass such keys to TranslateMessage,
/// but other message loops (window move/size, a message box) do, and post
/// each unit again as WM_CHAR. handleCharEvent drops the WM_CHAR messages
/// that repeat these units in order (see dropKeyTextCopy). The next key
/// event clears them.
key_text: [4]u16 = undefined,
key_text_units: u8 = 0,
/// How many of the units in key_text their WM_CHAR copies repeated so far.
key_text_copies: u8 = 0,

/// The last key event was the key-down of a Unicode packet, whose character
/// follows as WM_CHAR, or as WM_SYSCHAR while Alt is held (see
/// handleSysCharEvent). The next key or character event clears it.
packet_char_pending: bool = false,

/// Whether the user is actively dragging a window border/titlebar.
/// During live resize, handleResize blocks until the renderer draws
/// one frame at the new size (or a timeout expires), eliminating the
/// visual flicker from the DWM stretching stale content.
in_live_resize: bool = false,

/// Manual-reset event signaled by the renderer thread after presenting
/// a frame. The main thread waits on this during live resize to
/// synchronize rendering with the DWM compositor.
frame_event: ?w32.HANDLE = null,

/// Renderer-to-UI handshake for switching an unsupported compositor to an
/// opaque child window after the renderer has released its WGL context.
opaque_fallback: std.atomic.Value(OpaqueFallback) = .init(.idle),

/// Last successfully presented client extent, published by the renderer.
presented_size: std.atomic.Value(u64) = .init(0),

/// Themed scrollbar (custom layered-popup overlay).
/// Created lazily after the surface HWND exists.
scrollbar: ?*Scrollbar = null,
drag_handle: @import("PaneDrag.zig") = .{},

/// What screen readers see of this pane. Null until a UI Automation client
/// asks for it. The UI thread sets it, and the renderer thread reads it.
accessibility: std.atomic.Value(?*Accessibility) = .init(null),

/// The current mouse cursor. Cached so WM_SETCURSOR can restore it
/// (DefWindowProc resets the cursor to the class cursor on every
/// WM_SETCURSOR, so we must override it ourselves).
current_cursor: ?w32.HCURSOR = null,

/// When false, WM_SETCURSOR sets the cursor to null (invisible). The
/// core surface toggles this for typing-while-mouse-still etc.
mouse_visible: bool = true,

/// Search popup HWND (a small top-level window containing an Edit
/// control). Uses a popup instead of a child window because the
/// OpenGL viewport covers the entire client area and would paint
/// over a child control.
search_hwnd: ?w32.HWND = null,

/// The Edit control inside the search popup.
search_edit: ?w32.HWND = null,

/// Whether the search bar is currently visible.
search_active: bool = false,

/// Font handle for the search edit (must be deleted on cleanup).
search_font: ?*anyopaque = null,

/// Right-aligned STATIC control in the search popup showing the
/// "selected/total" match count (search_total / search_selected actions).
search_count_label: ?w32.HWND = null,

/// Small popup at the bottom-left of the surface showing the hovered URL
/// (mouse_over_link action), like a browser status bubble.
link_preview_hwnd: ?w32.HWND = null,

/// Font for the link preview popup (deleted on cleanup).
link_font: ?*anyopaque = null,

/// Last reported search match count and selected index (0-based), from
/// the search_total / search_selected apprt actions.
search_total: ?usize = null,
search_selected: ?usize = null,

/// Last visibility state DELIVERED to the core occlusionCallback, so
/// setVisible can drop redundant updates on the producer side. This must
/// happen here: occlusionCallback pushes into the renderer mailbox with
/// a bounded timeout, and the consumer-side dedupe in the renderer
/// thread never runs while that mailbox is undrained, so repeated
/// identical pushes (e.g. layoutSplits on every WM_SIZE of a resize
/// drag) would stall the GUI thread and drop. Reset to null when
/// delivery fails so the next call retries.
last_reported_visible: ?bool = null,

// The UI thread chooses the tint. The WGL thread samples it when presenting.
inactive_split: bool = false,
pane_status: @import("PaneStatus.zig") = .{},
bell: @import("Bell.zig") = .{},
has_desktop_notifications: bool = false,
inactive_split_tint: [4]u8 = .{ 0, 0, 0, 0 },
split_overlay: std.atomic.Value(u32) = .init(0),

/// An inspector is owned by this pane and closed before its core shuts down.
inspector: ?*@import("Inspector.zig") = null,

/// Command palette popup HWND.
palette_hwnd: ?w32.HWND = null,
/// Edit control inside the command palette popup.
palette_edit: ?w32.HWND = null,
/// Font handle for the palette edit (must be deleted on cleanup).
palette_font: ?*anyopaque = null,
/// Cached paint-time font for the palette list (14pt Segoe UI). The
/// edit control uses palette_font (16pt); this is for FillRect/DrawText
/// in paintPalette. Cached so we don't allocate a new HFONT on every
/// keystroke-driven repaint.
palette_paint_font: ?*anyopaque = null,
/// Whether the command palette is currently visible.
palette_active: bool = false,
/// Owned command and surface snapshots while the palette is open.
palette: ?Palette = null,
/// Last working directory reported by the shell.
working_directory: []const u8 = "",

/// Reference count for SplitTree ownership. Starts at 0 because
/// SplitTree.init() calls ref() to take initial ownership.
ref_count: u32 = 0,

/// Set when core_surface.deinit() timed out joining a wedged surface
/// thread and leaked its state. The wedged thread can still reach this
/// allocation (it embeds core_surface and the renderer thread struct),
/// so it must never be freed.
leaked: bool = false,

/// Input events being delivered to the core surface (see deliverKeyEvent
/// and deliverMouseButton), including those a modal loop dispatches while
/// one is handled.
input_event_depth: u32 = 0,

/// Key and character messages that a modal loop dispatched to this pane
/// while an input event was being delivered (see deferKeyMessage).
deferred_key_messages: [deferred_key_message_limit]DeferredKeyMessage = undefined,
deferred_key_message_count: u8 = 0,

/// WM_REPLAY_KEY_MESSAGES is queued for this pane.
key_replay_posted: bool = false,

/// A close of this pane, its tab or its window was requested while an input
/// event was being delivered. It is requested again once that event has been
/// handled (see deferClose).
close_pending: ?CloseScope = null,

/// The close prompt of this pane is open, or its WM_CLOSE is queued. Close
/// requests meanwhile do nothing: a key can request one, and then the copy
/// of its text that a modal loop translated requests another.
close_requested: bool = false,

/// SplitTree view protocol: increment reference count.
pub fn ref(self: *Surface, alloc: Allocator) Allocator.Error!*Surface {
    _ = alloc;
    self.ref_count += 1;
    return self;
}

/// SplitTree view protocol: decrement reference count.
pub fn unref(self: *Surface, alloc: Allocator) void {
    self.ref_count -= 1;
    if (self.ref_count == 0) {
        if (self.hwnd) |h| _ = w32.ShowWindow(h, w32.SW_HIDE);
        self.deinit();
        if (!self.leaked) alloc.destroy(self);
    }
}

/// Whether this pane is closed and waiting for its undo step: it is in no
/// tab of a visible window (see Window.UndoOp).
pub fn isKept(self: *Surface) bool {
    const window = self.parent_window;
    return window.kept or window.findTabIndex(self) == null;
}

/// Hide a kept pane, as a tab switch hides the panes of the other tabs.
pub fn hideKept(self: *Surface) void {
    self.setVisible(false);
    if (self.hwnd) |h| _ = w32.ShowWindow(h, w32.SW_HIDE);
}

/// SplitTree view protocol: identity comparison.
pub fn eql(self: *const Surface, other: *const Surface) bool {
    return self == other;
}

/// Initialize a new Surface by creating a Win32 window and WGL context,
/// then initialize the core terminal surface (fonts, renderer, PTY, IO).
pub fn init(
    self: *Surface,
    app: *App,
    parent: *Window,
    context: apprt.surface.NewSurfaceContext,
) !void {
    return self.initWithOptions(app, parent, .{ .context = context });
}

pub const InitOptions = struct {
    context: apprt.surface.NewSurfaceContext,
    command: ?*const configpkg.Command = null,
    title: ?[:0]const u8 = null,
};

/// Initialize a surface with optional per-surface config overrides. The
/// overrides are cloned into the surface config arena before this function
/// returns, so callers only need to keep them alive for the duration of init.
pub fn initWithOptions(
    self: *Surface,
    app: *App,
    parent: *Window,
    options: InitOptions,
) !void {
    self.* = .{
        .app = app,
        .parent_window = parent,
        .transparency_supported = parent.transparency_supported,
    };

    // Create a manual-reset event for synchronizing resize with the
    // renderer thread. Manual-reset so we control exactly when it's reset.
    self.frame_event = w32.CreateEventW(null, 1, 0, null);
    if (self.frame_event == null) return error.Win32Error;
    errdefer if (self.frame_event) |event| {
        _ = w32.CloseHandle(event);
        self.frame_event = null;
    };

    // Create a WS_CHILD window inside the parent Window container.
    const parent_hwnd = parent.hwnd orelse return error.Win32Error;
    const sr = parent.surfaceRect();
    const hwnd = w32.CreateWindowExW(
        if (parent.transparency_supported) w32.WS_EX_NOREDIRECTIONBITMAP else 0,
        App.TERMINAL_CLASS_NAME,
        std.unicode.utf8ToUtf16LeStringLiteral(""),
        w32.WS_CHILD,
        sr.left,
        sr.top,
        @intCast(@max(sr.right - sr.left, 1)),
        @intCast(@max(sr.bottom - sr.top, 1)),
        parent_hwnd,
        null,
        app.hinstance,
        null,
    ) orelse return error.Win32Error;
    self.hwnd = hwnd;
    errdefer {
        if (self.hwnd) |owned| _ = w32.DestroyWindow(owned);
        self.hwnd = null;
    }
    // A client can ask for the provider before the core surface is ready.
    errdefer if (self.accessibility.swap(null, .acq_rel)) |accessibility| {
        accessibility.detach();
        accessibility.release();
    };

    // Accept dropped files so a file dragged onto the terminal pastes
    // its path. WM_DROPFILES is delivered to surfaceWndProc.
    w32.DragAcceptFiles(hwnd, 1);

    // Store the Surface pointer in the window's GWLP_USERDATA so that
    // the WndProc can retrieve it.
    _ = w32.SetWindowLongPtrW(hwnd, w32.GWLP_USERDATA, @bitCast(@intFromPtr(self)));

    // Get the device context. With CS_OWNDC, this DC is valid for
    // the lifetime of the window.
    self.hdc = w32.GetDC(hwnd);
    if (self.hdc == null) return error.Win32Error;
    errdefer {
        if (self.hwnd) |owned| _ = w32.ReleaseDC(owned, self.hdc.?);
        self.hdc = null;
    }

    // Set up the pixel format for OpenGL
    try setupPixelFormat(self.hdc.?);

    // Create the WGL context
    self.hglrc = w32.wglCreateContext(self.hdc.?);
    if (self.hglrc == null) return error.Win32Error;
    errdefer {
        _ = w32.wglMakeCurrent(null, null);
        _ = w32.wglDeleteContext(self.hglrc.?);
        self.hglrc = null;
    }

    // Query the initial DPI and size
    self.updateDpiScale();
    self.updateClientSize();

    log.debug("Win32 surface created: {}x{} scale={d:.2}", .{
        self.width,
        self.height,
        self.scale,
    });

    // Keep additional children hidden during core initialization so they
    // cannot obscure the outgoing tab before its owner prepares a frame.
    if (parent.tab_count == 0) {
        _ = w32.ShowWindow(hwnd, w32.SW_SHOW);
        _ = w32.UpdateWindow(hwnd);
    }

    // --- Core terminal surface initialization ---
    const alloc = app.core_app.alloc;

    // Create the themed scrollbar popup (owned by the surface HWND).
    self.scrollbar = try Scrollbar.create(alloc, hwnd, self);
    errdefer if (self.scrollbar) |sb| {
        sb.destroy();
        self.scrollbar = null;
    };

    // Seed initial theme colors from the app config.
    if (self.scrollbar) |sb| {
        self.handleResize(self.width, self.height);
        sb.setTheme(
            app.config.background.toTerminalRGB(),
            app.config.foreground.toTerminalRGB(),
        );
    }

    // Register this surface with the core app.
    try app.core_app.addSurface(self);
    errdefer app.core_app.deleteSurface(self);

    // Create a config copy for this surface.
    var config = try apprt.surface.newConfig(app.core_app, &app.config, options.context);
    defer config.deinit();
    self.configureSplitTint(&config);

    if (options.command) |command| {
        config.command = try command.clone(config.arenaAlloc());
        config.@"shell-integration" = .detect;
    }
    if (options.title) |title| {
        config.title = try config.arenaAlloc().dupeSentinel(u8, title, 0);
    }

    // Initialize the core surface. This sets up fonts, the renderer, PTY,
    // and spawns the renderer + IO threads.
    try self.core_surface.init(
        alloc,
        &config,
        app.core_app,
        app,
        self,
    );

    // Mark the surface as ready. Before this point, Win32 messages
    // (triggered by ShowWindow, wglCreateContext, etc.) must be ignored.
    self.core_surface_ready = true;
    self.core_surface_initialized = true;
    if (self.accessibility.load(.acquire)) |accessibility|
        accessibility.attach(&self.core_surface.renderer_state);
    app.requestPaletteRefresh();
}
/// The presenter runs on the renderer thread. Once it returns, the thread
/// can safely release the context and start the native-window transition.
pub fn requestOpaquePresentation(self: *Surface) void {
    _ = self.opaque_fallback.cmpxchgStrong(.idle, .requested, .acq_rel, .acquire);
}

pub fn cancelOpaquePresentationFallback(self: *Surface) void {
    self.opaque_fallback.store(.cancelled, .release);
}

/// Called only after the renderer has unbound WGL. Posting never waits for
/// the UI thread, which may itself be waiting for the renderer to stop.
pub fn postOpaquePresentationFallback(self: *Surface, from: OpaqueFallback) void {
    if (self.opaque_fallback.cmpxchgStrong(from, .waiting_for_ui, .acq_rel, .acquire) != null) return;
    if (self.hwnd) |hwnd| {
        if (w32.PostMessageW(hwnd, WM_OPAQUE_PRESENTATION_FALLBACK, 0, 0) != 0) return;
    }
    log.warn("failed to post opaque presentation fallback", .{});
    self.finishOpaquePresentationFallback(.waiting_for_ui, .failed);
}

fn finishOpaquePresentationFallback(self: *Surface, from: OpaqueFallback, result: OpaqueFallback) void {
    if (self.opaque_fallback.cmpxchgStrong(from, result, .acq_rel, .acquire) != null) return;
    self.core_surface.renderer_thread.draw_now.notify() catch |err| {
        log.err("failed to wake renderer after opaque presentation fallback: {}", .{err});
    };
}

/// Complete a single pending request, even if other messages were dispatched
/// during HWND replacement. Teardown cancels both requests and acknowledgments.
pub fn completeOpaquePresentationFallback(self: *Surface) void {
    if (self.opaque_fallback.cmpxchgStrong(.waiting_for_ui, .replacing, .acq_rel, .acquire) != null) return;
    self.parent_window.native_composition_failed = true;
    self.parent_window.transparency_supported = false;
    self.prepareOpaquePresentation() catch |err| {
        log.err("opaque presentation fallback failed: {}", .{err});
        self.parent_window.refreshOpacity();
        self.finishOpaquePresentationFallback(.replacing, .failed);
        return;
    };
    self.parent_window.refreshOpacity();
    self.finishOpaquePresentationFallback(.replacing, .ready);
}

test "opaque presentation fallback handles post failure, duplicate messages and teardown" {
    const testing = std.testing;
    const surface = try testing.allocator.create(Surface);
    defer testing.allocator.destroy(surface);
    surface.* = .{ .app = undefined };
    surface.core_surface.renderer_thread.draw_now = try global.xev.Async.init();
    defer surface.core_surface.renderer_thread.draw_now.deinit();

    // A hidden native window receives one request, even across repeated wakes.
    const hwnd = w32.CreateWindowExW(
        0,
        std.unicode.utf8ToUtf16LeStringLiteral("STATIC"),
        std.unicode.utf8ToUtf16LeStringLiteral(""),
        0,
        0,
        0,
        0,
        0,
        null,
        null,
        null,
        null,
    ) orelse return error.Win32Error;
    var retired = false;
    defer if (!retired) {
        _ = w32.DestroyWindow(hwnd);
    };
    surface.hwnd = hwnd;
    surface.requestOpaquePresentation();
    surface.postOpaquePresentationFallback(.requested);
    try testing.expectEqual(.waiting_for_ui, surface.opaque_fallback.load(.acquire));
    var msg: w32.MSG = undefined;
    try testing.expect(w32.PeekMessageW(&msg, hwnd, WM_OPAQUE_PRESENTATION_FALLBACK, WM_OPAQUE_PRESENTATION_FALLBACK, w32.PM_REMOVE) != 0);
    surface.postOpaquePresentationFallback(.requested);
    try testing.expect(w32.PeekMessageW(&msg, hwnd, WM_OPAQUE_PRESENTATION_FALLBACK, WM_OPAQUE_PRESENTATION_FALLBACK, w32.PM_REMOVE) == 0);
    try testing.expect(w32.DestroyWindow(hwnd) != 0);
    retired = true;

    // Posting to the retired HWND must acknowledge failure without waiting.
    surface.opaque_fallback.store(.failed, .release);
    surface.postOpaquePresentationFallback(.failed);
    try testing.expectEqual(.failed, surface.opaque_fallback.load(.acquire));
    surface.completeOpaquePresentationFallback();
    try testing.expectEqual(.failed, surface.opaque_fallback.load(.acquire));

    // A successful acknowledgment is accepted once even after a slow UI turn.
    surface.opaque_fallback.store(.replacing, .release);
    surface.finishOpaquePresentationFallback(.replacing, .ready);
    surface.completeOpaquePresentationFallback();
    try testing.expectEqual(.ready, surface.opaque_fallback.load(.acquire));

    // Closing a surface wins over both a queued request and a late UI reply.
    surface.opaque_fallback.store(.waiting_for_ui, .release);
    surface.cancelOpaquePresentationFallback();
    surface.completeOpaquePresentationFallback();
    surface.finishOpaquePresentationFallback(.replacing, .ready);
    surface.requestOpaquePresentation();
    try testing.expectEqual(.cancelled, surface.opaque_fallback.load(.acquire));
}

/// Replace the child HWND with a redirected one while the renderer is unbound.
pub fn prepareOpaquePresentation(self: *Surface) !void {
    const old_hwnd = self.hwnd orelse return error.Win32Error;
    const old_hdc = self.hdc orelse return error.Win32Error;
    const parent = self.parent_window.hwnd orelse return error.Win32Error;
    const was_visible = w32.GetWindowLongW(old_hwnd, w32.GWL_STYLE) & w32.WS_VISIBLE_STYLE != 0;

    const pixel_format = w32.GetPixelFormat(old_hdc);
    if (pixel_format == 0) return error.Win32Error;
    var pfd: w32.PIXELFORMATDESCRIPTOR = undefined;
    if (w32.DescribePixelFormat(old_hdc, pixel_format, @sizeOf(w32.PIXELFORMATDESCRIPTOR), &pfd) == 0)
        return error.Win32Error;

    var rect: w32.RECT = undefined;
    if (w32.GetWindowRect(old_hwnd, &rect) == 0) return error.Win32Error;
    var points = [2]w32.POINT{
        .{ .x = rect.left, .y = rect.top },
        .{ .x = rect.right, .y = rect.bottom },
    };
    w32.SetLastError(0);
    if (w32.MapWindowPoints(null, parent, &points[0], 2) == 0 and
        std.os.windows.GetLastError() != .SUCCESS)
        return error.Win32Error;

    const replacement = w32.CreateWindowExW(
        0,
        App.TERMINAL_CLASS_NAME,
        std.unicode.utf8ToUtf16LeStringLiteral(""),
        w32.WS_CHILD,
        points[0].x,
        points[0].y,
        @max(points[1].x - points[0].x, 1),
        @max(points[1].y - points[0].y, 1),
        parent,
        null,
        self.app.hinstance,
        null,
    ) orelse return error.Win32Error;
    errdefer _ = w32.DestroyWindow(replacement);

    const new_hdc = w32.GetDC(replacement) orelse return error.Win32Error;
    errdefer _ = w32.ReleaseDC(replacement, new_hdc);
    if (w32.SetPixelFormat(new_hdc, pixel_format, &pfd) == 0) return error.Win32Error;
    const userdata: isize = @bitCast(@intFromPtr(self));
    _ = w32.SetWindowLongPtrW(replacement, w32.GWLP_USERDATA, userdata);
    if (w32.GetWindowLongPtrW(replacement, w32.GWLP_USERDATA) != userdata)
        return error.Win32Error;

    if (self.scrollbar) |sb| {
        if (w32.SetWindowLongPtrW(
            sb.hwnd,
            w32.GWLP_HWNDPARENT,
            @bitCast(@intFromPtr(replacement)),
        ) == 0) return error.Win32Error;
        sb.owner = replacement;
    }

    _ = w32.DragAcceptFiles(replacement, 1);
    self.hwnd = replacement;
    self.hdc = new_hdc;
    self.parent_window.surfaceHwndReplaced(old_hwnd, replacement);
    if (was_visible) {
        _ = w32.ShowWindow(replacement, w32.SW_SHOW);
        _ = w32.UpdateWindow(replacement);
    }
    self.updateDpiScale();
    self.updateClientSize();
    self.transparency_supported = false;
    _ = w32.SetWindowLongPtrW(old_hwnd, w32.GWLP_USERDATA, 0);
    _ = w32.ReleaseDC(old_hwnd, old_hdc);
    if (w32.GetFocus() == old_hwnd) _ = w32.SetFocus(replacement);
    _ = w32.DestroyWindow(old_hwnd);
}

/// Read mutable native presentation state on the UI thread before sending a renderer snapshot.
pub fn backgroundOpacityOverride(self: *const Surface) ?f64 {
    if (self.parent_window.opacity_mode == .forced_opaque or
        !self.parent_window.transparency_supported or !self.transparency_supported)
    {
        return 1;
    }
    return null;
}

pub fn deinit(self: *Surface) void {
    // Before the terminal it reads is freed.
    if (self.accessibility.load(.acquire)) |accessibility| accessibility.detach();
    self.withdrawDesktopNotifications();
    self.bell.closeAudio();
    self.drag_handle.deinit();
    if (self.inspector) |inspector| inspector.close();
    self.cancelOpaquePresentationFallback();
    log.debug("surface deinit: start addr={x}", .{@intFromPtr(self)});

    if (self.core_surface_initialized) {
        log.debug("surface deinit: core_surface.deinit start", .{});
        self.core_surface.deinit();
        log.debug("surface deinit: core_surface.deinit done", .{});

        self.app.core_app.deleteSurface(self);
        self.app.requestPaletteRefresh();
        log.debug("surface deinit: deleteSurface done", .{});

        if (self.core_surface.deinit_leaked) {
            // A wedged surface thread can still SetEvent the frame_event
            // (signalFrameDrawn), use the WGL context, and SwapBuffers the
            // DC, so leave all three alive alongside everything the core
            // deinit leaked, and the accessibility state it reports to.
            // GUI-only resources are still safe to destroy.
            self.leaked = true;
            self.deinitGui();
            return;
        }
    }

    // The renderer thread, which reports frames to it, is gone.
    if (self.accessibility.swap(null, .acq_rel)) |accessibility| accessibility.release();

    if (self.frame_event) |event| {
        _ = w32.CloseHandle(event);
        self.frame_event = null;
    }
    log.debug("surface deinit: frame_event closed", .{});

    if (self.hglrc) |hglrc| {
        log.debug("surface deinit: wglMakeCurrent(null)", .{});
        _ = w32.wglMakeCurrent(null, null);
        log.debug("surface deinit: wglDeleteContext", .{});
        _ = w32.wglDeleteContext(hglrc);
        self.hglrc = null;
    }
    log.debug("surface deinit: GL context cleaned up", .{});

    if (self.hdc) |hdc| {
        if (self.hwnd) |hwnd| {
            log.debug("surface deinit: ReleaseDC", .{});
            _ = w32.ReleaseDC(hwnd, hdc);
        }
        self.hdc = null;
    }
    log.debug("surface deinit: DC released", .{});

    const released = self.hwnd;
    self.deinitGui();
    // The renderer thread has been joined and the WGL context and the DC
    // released, so nothing uses the HWND any more.
    if (released) |hwnd| destroyReleasedWindow(hwnd);
}

/// Have the message loop destroy the HWND of a released pane, which would
/// otherwise stay, hidden, until its top-level window is destroyed. A pane
/// is released inside a close, which can run in the pane's own window
/// procedure, and destroying a window sends it and its neighbors messages
/// synchronously. Messages already queued for the HWND go first, to
/// App.unownedSurfaceWndProc. Should the post fail, Win32 destroys the
/// window with its parent. Only this thread can destroy its windows.
fn destroyReleasedWindow(hwnd: w32.HWND) void {
    if (w32.GetWindowThreadProcessId(hwnd, null) != w32.GetCurrentThreadId()) return;
    if (w32.PostMessageW(hwnd, WM_DESTROY_RELEASED_PANE, 0, 0) == 0)
        log.warn("could not post the destruction of a released pane's window", .{});
}

/// Destroy resources only the GUI thread touches: the scrollbar, popup
/// windows, GDI objects, and the GWLP_USERDATA back-pointer. Called on
/// both the normal deinit path and the leak path (wedged surface thread),
/// where everything the renderer/IO threads can reach must stay alive.
fn deinitGui(self: *Surface) void {
    self.pane_status.deinit(self.app.core_app.alloc);
    self.clearPalette();
    if (self.title_override) |v| self.app.core_app.alloc.free(v);
    self.title_override = null;
    if (self.working_directory.len != 0) self.app.core_app.alloc.free(self.working_directory);
    self.working_directory = "";
    // Destroy the themed scrollbar before the surface HWND is gone.
    if (self.scrollbar) |sb| {
        sb.destroy();
        self.scrollbar = null;
    }

    // Destroy popup windows and their GDI resources.
    if (self.search_hwnd) |popup| {
        _ = w32.DestroyWindow(popup);
        self.search_hwnd = null;
        self.search_edit = null;
        self.search_count_label = null;
    }
    if (self.search_font) |f| {
        _ = w32.DeleteObject(f);
        self.search_font = null;
    }
    if (self.link_preview_hwnd) |h| {
        _ = w32.DestroyWindow(h);
        self.link_preview_hwnd = null;
    }
    if (self.link_font) |f| {
        _ = w32.DeleteObject(f);
        self.link_font = null;
    }
    if (self.palette_hwnd) |popup| {
        _ = w32.DestroyWindow(popup);
        self.palette_hwnd = null;
        self.palette_edit = null;
    }
    if (self.palette_font) |f| {
        _ = w32.DeleteObject(f);
        self.palette_font = null;
    }
    if (self.palette_paint_font) |f| {
        _ = w32.DeleteObject(f);
        self.palette_paint_font = null;
    }

    // Keep the child HWND for now. unref hides it first; the deinit calls
    // on Window's error paths for a pane it could not add do not. On the
    // normal path deinit then has the message loop destroy it, once the WGL
    // context and the DC are released, which Window.close requires before
    // DestroyWindow too. On the leak path it stays until Win32 destroys it
    // with the parent Window HWND, because a wedged renderer thread can
    // still use the WGL context and the DC, and DestroyWindow would
    // invalidate the DC. Messages queued for the HWND go to
    // App.unownedSurfaceWndProc once its back-pointer is cleared. Null the
    // hwnd field so nothing else tries to use it.
    if (self.hwnd) |hwnd| {
        _ = w32.SetWindowLongPtrW(hwnd, w32.GWLP_USERDATA, 0);
    }
    self.hwnd = null;
    log.debug("surface deinit: complete", .{});
}

/// Move the terminal child and its top-level popups together. Each popup has
/// a non-null owner, so a zero previous owner from SetWindowLongPtrW means
/// the transfer failed. Restore every completed change before returning.
pub fn reparentNativeWindows(self: *Surface, parent: w32.HWND) !void {
    const hwnd = self.hwnd orelse return;
    const previous_parent = w32.SetParent(hwnd, parent) orelse return error.Win32Error;
    errdefer _ = w32.SetParent(hwnd, previous_parent);

    const popups = [_]?w32.HWND{
        self.search_hwnd,                           self.palette_hwnd,                                        self.link_preview_hwnd, self.drag_handle.hwnd,
        if (self.scrollbar) |sb| sb.hwnd else null, if (self.inspector) |inspector| inspector.hwnd else null,
    };
    var previous_owners: [popups.len]isize = @splat(0);
    errdefer for (popups, previous_owners) |popup, owner| {
        if (owner != 0) _ = w32.SetWindowLongPtrW(popup.?, w32.GWLP_HWNDPARENT, owner);
    };
    for (popups, 0..) |popup, i| {
        const h = popup orelse continue;
        const owner = w32.SetWindowLongPtrW(h, w32.GWLP_HWNDPARENT, @bitCast(@intFromPtr(parent)));
        if (owner == 0) return error.Win32Error;
        previous_owners[i] = owner;
    }
}

/// A popup can be destroyed without destroying its terminal surface.
pub fn popupDestroyed(self: *Surface, hwnd: w32.HWND) void {
    if (self.search_hwnd == hwnd) {
        self.search_hwnd = null;
        self.search_edit = null;
        self.search_count_label = null;
        self.search_active = false;
        self.search_total = null;
        self.search_selected = null;
        if (self.search_font) |font| _ = w32.DeleteObject(font);
        self.search_font = null;
    } else if (self.palette_hwnd == hwnd) {
        self.clearPalette();
        self.palette_hwnd = null;
        self.palette_edit = null;
        self.palette_active = false;
        if (self.palette_font) |font| _ = w32.DeleteObject(font);
        self.palette_font = null;
        if (self.palette_paint_font) |font| _ = w32.DeleteObject(font);
        self.palette_paint_font = null;
    }
}

/// WGL contexts are per-surface; the shared renderer device has no options.
pub fn renderDeviceOptions(_: *Surface) !@import("../../renderer.zig").Device.Options {
    return .{};
}

/// Recreate the WGL context after context loss. The renderer thread owns this
/// call; fallback HWND replacement is acknowledged by the UI before HDC reuse.
pub fn recreateGLContext(self: *Surface) !void {
    const hdc = self.hdc orelse return error.Win32Error;
    const new = w32.wglCreateContext(hdc) orelse return error.Win32Error;
    _ = w32.wglMakeCurrent(null, null);
    if (self.hglrc) |old| _ = w32.wglDeleteContext(old);
    self.hglrc = new;
    if (w32.wglMakeCurrent(hdc, new) == 0) return error.Win32Error;
}

/// Set up a pixel format suitable for OpenGL rendering.
pub fn setupPixelFormat(hdc: w32.HDC) !void {
    const pfd = w32.PIXELFORMATDESCRIPTOR{
        .nSize = @sizeOf(w32.PIXELFORMATDESCRIPTOR),
        .nVersion = 1,
        .dwFlags = w32.PFD_DRAW_TO_WINDOW | w32.PFD_SUPPORT_OPENGL | w32.PFD_DOUBLEBUFFER,
        .iPixelType = w32.PFD_TYPE_RGBA,
        .cColorBits = 32,
        .cRedBits = 0,
        .cRedShift = 0,
        .cGreenBits = 0,
        .cGreenShift = 0,
        .cBlueBits = 0,
        .cBlueShift = 0,
        .cAlphaBits = 8,
        .cAlphaShift = 0,
        .cAccumBits = 0,
        .cAccumRedBits = 0,
        .cAccumGreenBits = 0,
        .cAccumBlueBits = 0,
        .cAccumAlphaBits = 0,
        .cDepthBits = 24,
        .cStencilBits = 8,
        .cAuxBuffers = 0,
        .iLayerType = 0, // PFD_MAIN_PLANE
        .bReserved = 0,
        .dwLayerMask = 0,
        .dwVisibleMask = 0,
        .dwDamageMask = 0,
    };

    const format = w32.ChoosePixelFormat(hdc, &pfd);
    if (format == 0) return error.Win32Error;

    if (w32.SetPixelFormat(hdc, format, &pfd) == 0)
        return error.Win32Error;
}

/// Update the DPI scale factor from the window's DPI.
fn updateDpiScale(self: *Surface) void {
    if (self.hwnd) |hwnd| {
        const dpi = w32.GetDpiForWindow(hwnd);
        if (dpi != 0) {
            self.scale = @as(f32, @floatFromInt(dpi)) / 96.0;
        }
    }
}

/// Update the cached client area size.
fn updateClientSize(self: *Surface) void {
    if (self.hwnd) |hwnd| {
        var rect: w32.RECT = undefined;
        if (w32.GetClientRect(hwnd, &rect) != 0) {
            self.width = @intCast(rect.right - rect.left);
            self.height = @intCast(rect.bottom - rect.top);
        }
    }
}

// -----------------------------------------------------------------------
// Methods called by the core Surface.zig (rt_surface.*)
// -----------------------------------------------------------------------

pub fn ringBell(self: *Surface) void {
    if (!self.core_surface_ready) return;
    // A closed pane that waits for its undo step stays silent.
    if (self.isKept()) return;
    self.bell.ringing = true;
    self.updateBellIndicators();
    const settings = self.core_surface.config.bell;
    if (settings.features.attention) self.parent_window.requestBellAttention();
    self.bell.ring(settings);
}

fn clearBell(self: *Surface) void {
    if (!self.bell.ringing) return;
    self.bell.ringing = false;
    self.updateBellIndicators();
}

pub fn updateBellIndicators(self: *Surface) void {
    const features = self.core_surface.config.bell.features;
    const title = self.bell.ringing and features.title;
    if (self.bell.title_visible != title) {
        self.bell.title_visible = title;
        self.app.requestPaletteRefresh();
        self.parent_window.surfaceBellChanged(self);
    }
    const width: u32 = if (self.bell.ringing and features.border) @intFromFloat(@max(1, @round(3 * self.scale))) else 0;
    if (self.bell.border_width.swap(width, .monotonic) != width and self.core_surface_ready)
        self.core_surface.renderer_thread.draw_now.notify() catch {};
}

test "a pane that is kept for undo rings no bell and shows no notification" {
    const t = std.testing;
    const alloc = t.allocator;
    const CoreApp = @import("../../App.zig");
    var core_app: CoreApp = undefined;
    try core_app.init(alloc);
    defer core_app.deinit();
    var app: App = .{ .core_app = &core_app, .config = try configpkg.Config.default(alloc), .hinstance = undefined };
    defer app.config.deinit();
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    const hwnd = w32.CreateWindowExW(0, wide("STATIC"), wide(""), 0, 0, 0, 200, 100, null, null, null, null) orelse return error.Win32Error;
    defer _ = w32.DestroyWindow(hwnd);
    var win: Window = .{ .app = &app, .hwnd = hwnd, .tab_count = 1 };
    // The first pane is in the window's only tab. The second is in none, as
    // a closed pane is while an undo step holds it.
    const panes = try alloc.alloc(Surface, 2);
    defer alloc.free(panes);
    const Tree = @import("../../datastruct/split_tree.zig").SplitTree(Surface);
    var nodes = [_]Tree.Node{.{ .leaf = &panes[0] }};
    win.tab_trees[0] = .{ .arena = undefined, .nodes = &nodes, .zoomed = null };
    win.tab_active_surface[0] = &panes[0];
    for (panes) |*pane| {
        pane.* = .{ .app = &app, .parent_window = &win, .core_surface_ready = true };
        pane.core_surface.rt_surface = pane;
        pane.core_surface.app = &core_app;
        pane.core_surface.config.bell = try @import("Bell.zig").Settings.init(alloc, &app.config);
        pane.core_surface.config.bell.features = .{ .attention = false, .title = false, .border = false, .system = false, .audio = false };
    }
    const shown = &panes[0];
    const kept = &panes[1];
    try t.expect(!shown.isKept() and kept.isKept());

    try t.expect(try app.performAction(.{ .surface = &kept.core_surface }, .ring_bell, {}));
    try t.expect(!kept.bell.ringing);
    try t.expect(try app.performAction(.{ .surface = &shown.core_surface }, .ring_bell, {}));
    try t.expect(shown.bell.ringing);

    // A message window makes the app try to show a notification.
    app.msg_hwnd = hwnd;
    try t.expect(try app.performAction(.{ .surface = &kept.core_surface }, .desktop_notification, .{ .title = "done", .body = "" }));
    try t.expect(!kept.has_desktop_notifications);
}

test "native bell dispatch honors pane settings and clears visual alerts on key input and focus" {
    const t = std.testing;
    const alloc = t.allocator;
    const CoreApp = @import("../../App.zig");
    var core_app: CoreApp = undefined;
    try core_app.init(alloc);
    defer core_app.deinit();
    var app: App = .{ .core_app = &core_app, .config = try configpkg.Config.default(alloc), .hinstance = undefined };
    defer app.config.deinit();
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    // A hidden test-owned HWND observes real WM_SETTEXT calls without flashing
    // a taskbar button, playing the system sound or sending desktop input.
    const hwnd = w32.CreateWindowExW(0, wide("STATIC"), wide(""), 0, 0, 0, 200, 100, null, null, null, null) orelse return error.Win32Error;
    defer _ = w32.DestroyWindow(hwnd);
    var win: Window = .{ .app = &app, .hwnd = hwnd, .tab_count = 1 };
    const panes = try alloc.alloc(Surface, 2);
    defer alloc.free(panes);
    const Tree = @import("../../datastruct/split_tree.zig").SplitTree(Surface);
    var nodes = [_]Tree.Node{
        .{ .split = .{ .layout = .horizontal, .ratio = 0.5, .left = @fromBackingInt(1), .right = @fromBackingInt(2) } },
        .{ .leaf = &panes[0] },
        .{ .leaf = &panes[1] },
    };
    win.tab_trees[0] = .{ .arena = undefined, .nodes = &nodes, .zoomed = null };
    win.tab_active_surface[0] = &panes[0];
    for (panes) |*pane| {
        pane.* = .{ .app = &app, .parent_window = &win, .core_surface_ready = true, .scale = 1.5 };
        pane.core_surface.rt_surface = pane;
        pane.core_surface.app = &core_app;
        pane.core_surface.focused = true;
        pane.core_surface.renderer_focus_delivered = true;
        pane.core_surface.config.bell = try @import("Bell.zig").Settings.init(alloc, &app.config);
        pane.core_surface.config.bell.features = .{ .attention = false, .title = false };
        pane.core_surface.renderer_thread.draw_now = try global.xev.Async.init();
    }
    defer for (panes) |*pane| pane.core_surface.renderer_thread.draw_now.deinit();
    const first = &panes[0];
    const second = &panes[1];
    const target: apprt.Target = .{ .surface = &second.core_surface };
    win.setTabTitle(0, "Sessions");
    _ = w32.SetWindowLongPtrW(hwnd, w32.GWLP_USERDATA, @bitCast(@intFromPtr(&win)));
    // A muted pane leaves every outward channel quiet. Enable attention on
    // its hidden owner only, and simulate the app receiving focus again.
    try t.expect(try app.performAction(.{ .surface = &first.core_surface }, .ring_bell, {}));
    try t.expect(!first.bell.title_visible and first.bell.device == null and !win.bell_attention);
    try t.expectEqual(@as(u32, 0), first.bell.border_width.load(.monotonic));
    first.core_surface.config.bell.features.attention = true;
    try t.expect(try app.performAction(.{ .surface = &first.core_surface }, .ring_bell, {}));
    try t.expect(win.bell_attention);
    _ = Window.windowWndProc(hwnd, w32.WM_ACTIVATEAPP, 1, 0);
    try t.expect(!win.bell_attention);
    first.handleFocus(true);
    // The app defaults do not override the inactive pane's enabled features.
    second.core_surface.config.bell.features.border = true;
    second.core_surface.config.bell.features.title = true;
    try t.expect(try app.performAction(target, .ring_bell, {}));
    try t.expectEqual(@as(u32, 5), second.bell.border_width.load(.monotonic));
    try t.expect(!first.bell.ringing);
    var caption: [260]u16 = undefined;
    var len: usize = @intCast(w32.GetWindowTextW(hwnd, &caption, caption.len));
    try t.expectEqualSlices(u16, wide("🔔 Sessions"), caption[0..len]);
    try t.expectEqualSlices(u16, wide("Sessions"), win.tab_labels[0].caption.slice());
    second.handleKeyEvent(w32.VK_PROCESSKEY, 0, .release);
    try t.expect(second.bell.ringing);
    second.handleKeyEvent(w32.VK_PROCESSKEY, 0, .press);
    try t.expect(!second.bell.ringing);
    try t.expectEqual(@as(u32, 0), second.bell.border_width.load(.monotonic));
    len = @intCast(w32.GetWindowTextW(hwnd, &caption, caption.len));
    try t.expectEqualSlices(u16, wide("Sessions"), caption[0..len]);

    // Command completion must dispatch exactly the same configured bell.
    second.core_surface.config.bell.finish_mode = .always;
    second.core_surface.config.bell.finish_after = .{ .duration = 1 };
    second.core_surface.config.bell.finish_action = .{ .bell = true, .notify = false };
    try t.expect(try app.performAction(target, .command_finished, .{ .duration = .{ .duration = 1 }, .exit_code = 0 }));
    try t.expect(!second.bell.ringing);
    try t.expect(try app.performAction(target, .command_finished, .{ .duration = .{ .duration = 2 }, .exit_code = 0 }));
    try t.expect(second.bell.title_visible);
    second.handleFocus(true);
    try t.expect(!second.bell.ringing);

    // Removing an enabled feature on reload clears its existing indicator.
    try t.expect(try app.performAction(target, .ring_bell, {}));
    second.core_surface.config.bell.features = .{ .title = false, .attention = false };
    try t.expect(try app.performAction(target, .config_change, .{ .config = &app.config }));
    try t.expect(!second.bell.title_visible);
    try t.expectEqual(@as(u32, 0), second.bell.border_width.load(.monotonic));
}

pub fn configureSplitTint(self: *Surface, config: *const configpkg.Config) void {
    const fill = config.@"unfocused-split-fill" orelse config.background;
    const alpha: u8 = @intFromFloat(@round(255 * (1 - config.@"unfocused-split-opacity")));
    self.inactive_split_tint = .{ fill.r, fill.g, fill.b, alpha };
    self.setSplitInactive(self.inactive_split);
}

pub fn setSplitInactive(self: *Surface, inactive: bool) void {
    self.inactive_split = inactive;
    const color: u32 = if (inactive and self.inactive_split_tint[3] != 0) @bitCast(self.inactive_split_tint) else 0;
    if (self.split_overlay.swap(color, .monotonic) != color and self.core_surface_ready)
        self.core_surface.renderer_thread.draw_now.notify() catch {};
}

pub fn getContentScale(self: *const Surface) !apprt.ContentScale {
    return .{ .x = self.scale, .y = self.scale };
}

pub fn getSize(self: *const Surface) !apprt.SurfaceSize {
    return .{ .width = self.width, .height = self.height };
}

pub fn getCursorPos(self: *const Surface) !apprt.CursorPos {
    // The core asks while it handles a click or a scroll, which can run
    // after the pointer moved on, so answer with that event's position.
    if (self.cursor_pos) |pos| return pos;
    // Before the first mouse message, ask the desktop.
    if (self.hwnd) |hwnd| {
        var point: w32.POINT = undefined;
        if (w32.GetCursorPos_(&point) != 0) {
            _ = w32.ScreenToClient(hwnd, &point);
            return .{
                .x = @floatFromInt(point.x),
                .y = @floatFromInt(point.y),
            };
        }
    }
    // Signal failure rather than returning a bogus {0,0} origin, so the
    // core skips the mouse computation instead of resolving it against the
    // top-left cell (which produced spurious hover/selection at 0,0).
    return error.GetCursorPosFailed;
}

pub fn getTitle(self: *const Surface) ?[:0]const u8 {
    if (self.title_len == 0) return null;
    return self.title[0..self.title_len :0];
}

/// Notify the core whether this surface is currently visible. When a surface
/// is occluded (background tab, hidden split-zoom pane, minimized window) the
/// renderer skips rebuilding/rendering frames until it is visible again
/// (src/renderer/Thread.zig). We must dedupe redundant states here on the
/// producer side: the core pushes every call into the renderer mailbox with
/// a bounded timeout, and the consumer-side dedupe in the renderer thread
/// never runs while that mailbox is undrained, so unconditionally
/// re-asserting the same visibility on every layout pass (one per WM_SIZE)
/// would fill the queue and stall the GUI thread for the push timeout each,
/// then drop.
pub fn setVisible(self: *Surface, visible: bool) void {
    // Hide the hovered-URL bubble when this surface is occluded so a stale
    // preview doesn't float over the newly-active tab.
    if (!visible) {
        self.drag_handle.hide();
        if (self.link_preview_hwnd) |h| _ = w32.ShowWindow(h, w32.SW_HIDE);
    }
    if (self.accessibility.load(.acquire)) |accessibility| accessibility.setVisible(visible);
    if (!self.core_surface_ready) return;
    if (self.last_reported_visible == visible) return;
    self.last_reported_visible = visible;
    self.core_surface.occlusionCallback(visible) catch |err| {
        // Not delivered (mailbox full or wakeup failed): clear the
        // latch so the next call retries instead of treating this
        // state as sent — otherwise a dropped .visible=true could
        // leave the renderer invisible forever.
        self.last_reported_visible = null;
        log.warn("occlusionCallback failed err={}", .{err});
    };
}

pub fn close(self: *Surface, process_active: bool) void {
    self.closeWithNative(process_active, w32);
}

fn closeWithNative(self: *Surface, process_active: bool, comptime native: type) void {
    log.debug("Surface.close called process_active={}", .{process_active});
    if (self.close_requested) return;
    const core_app = self.app.core_app;
    const surface_id = self.core_surface.id;
    // If a shell command is still running, prompt the user before
    // closing. Without this, Ctrl+Shift+W silently kills the running
    // process — macOS shows the same kind of dialog for parity. We
    // only prompt for programmatic close paths; the X-button path
    // bypasses needsConfirmQuit entirely (cmd.exe lacks OSC 133 so
    // the core would return process_active=true unconditionally).
    if (process_active) {
        const parent_hwnd = self.parent_window.hwnd;
        self.close_requested = true;
        const result = native.MessageBoxW(
            parent_hwnd,
            std.unicode.utf8ToUtf16LeStringLiteral(
                "A process is still running in this terminal.\nClose anyway?",
            ),
            product.name_w,
            w32.MB_OKCANCEL | w32.MB_ICONWARNING | w32.MB_DEFBUTTON2,
        );
        // A child can exit while the modal prompt pumps messages and free
        // self. Resolve its identity again before touching any
        // surface-owned state.
        const core_surface = core_app.findSurfaceByID(surface_id) orelse return;
        const surface = core_surface.rt_surface;
        surface.close_requested = false;
        if (result != w32.IDOK) return;
        surface.requestCloseWithNative(native);
        return;
    }
    self.requestCloseWithNative(native);
}

/// Close this pane from the message loop: the WM_CLOSE handler in
/// surfaceWndProc closes it. Calling surface.deinit() from inside
/// core_surface callbacks (during tick) causes reentrancy and crashes.
fn requestClose(self: *Surface) void {
    self.requestCloseWithNative(w32);
}

fn requestCloseWithNative(self: *Surface, comptime native: type) void {
    if (self.close_requested) return;
    if (self.deferClose(.pane)) return;
    const hwnd = self.hwnd orelse return;
    if (native.PostMessageW(hwnd, w32.WM_CLOSE, 0, 0) != 0) {
        self.close_requested = true;
    } else log.warn("could not post pane close", .{});
}

/// Defer closing this pane, its tab or its window while an input event is
/// being delivered to the core, and return whether it was deferred. A key
/// binding such as close_tab or close_window runs inside the event, and a
/// binding or a click can open a modal loop, like the unsafe paste
/// confirmation, which dispatches the messages that close panes. The core
/// and the input handlers still use the pane after the binding or the loop
/// returns, so endInputEvent requests the close again afterwards.
pub fn deferClose(self: *Surface, scope: CloseScope) bool {
    if (self.input_event_depth == 0) return false;
    // A wider close covers a narrower one.
    if (self.close_pending) |pending| {
        if (@backingInt(pending) >= @backingInt(scope)) return true;
    }
    self.close_pending = scope;
    return true;
}

/// Finish delivering an input event to the core. Returns false when a close
/// was deferred meanwhile: it is requested now, and the caller must stop
/// handling the event.
fn endInputEvent(self: *Surface) bool {
    self.input_event_depth -= 1;
    if (self.input_event_depth > 0) return true;
    const scope = self.close_pending orelse {
        if (self.deferred_key_message_count > 0) self.postKeyReplay();
        return true;
    };
    // The keys typed meanwhile went to a pane that is closing. If its close
    // prompt is cancelled, they are lost.
    self.deferred_key_message_count = 0;
    self.close_pending = null;
    switch (scope) {
        .pane => self.requestClose(),
        .tab => if (self.hwnd) |hwnd| {
            if (w32.PostMessageW(hwnd, WM_CLOSE_TAB, 0, 0) == 0) log.warn("could not post deferred tab close", .{});
        },
        .window => self.parent_window.requestDeferredClose(),
    }
    return false;
}

test "Windows close confirmation tolerates child exit during the prompt" {
    const testing = std.testing;
    const Native = struct {
        var core_app: *@import("../../App.zig") = undefined;
        var surface: *Surface = undefined;
        var posted = false;

        fn MessageBoxW(_: ?w32.HWND, _: [*:0]const u16, _: [*:0]const u16, _: u32) i32 {
            // Simulate the modal loop dispatching a child-exit callback that
            // removes and frees the surface before the user confirms.
            core_app.surfaces.clearRetainingCapacity();
            std.testing.allocator.destroy(surface);
            return w32.IDOK;
        }

        fn PostMessageW(_: w32.HWND, _: u32, _: usize, _: isize) i32 {
            posted = true;
            return 1;
        }
    };
    var core_app: @import("../../App.zig") = undefined;
    core_app.surfaces = .empty;
    defer core_app.surfaces.deinit(testing.allocator);
    var app: App = undefined;
    app.core_app = &core_app;
    var window: Window = undefined;
    window.hwnd = @ptrFromInt(0x1000);
    const surface = try testing.allocator.create(Surface);
    surface.* = .{ .app = &app, .parent_window = &window, .hwnd = @ptrFromInt(0x2000) };
    surface.core_surface.id = 1;
    try core_app.surfaces.append(testing.allocator, surface);
    Native.core_app = &core_app;
    Native.surface = surface;
    Native.posted = false;
    surface.closeWithNative(true, Native);
    try testing.expect(core_app.surfaces.items.len == 0);
    try testing.expect(!Native.posted);
}

test "a close requested again while the pane's close prompt is open asks once" {
    const testing = std.testing;
    const Native = struct {
        var surface: *Surface = undefined;
        var prompts: usize = 0;
        var posts: usize = 0;

        fn MessageBoxW(_: ?w32.HWND, _: [*:0]const u16, _: [*:0]const u16, _: u32) i32 {
            prompts += 1;
            // The prompt's modal loop dispatches another close request, as
            // a typed key does in a read-only pane whose program exited.
            if (prompts == 1) surface.closeWithNative(true, @This());
            return w32.IDOK;
        }

        fn PostMessageW(_: w32.HWND, msg: u32, _: usize, _: isize) i32 {
            if (msg == w32.WM_CLOSE) posts += 1;
            return 1;
        }
    };
    var core_app: @import("../../App.zig") = undefined;
    core_app.surfaces = .empty;
    defer core_app.surfaces.deinit(testing.allocator);
    var app: App = undefined;
    app.core_app = &core_app;
    app.initCloseStateForTest();
    var window: Window = undefined;
    window.hwnd = @ptrFromInt(0x1000);
    var surface: Surface = .{ .app = &app, .parent_window = &window, .hwnd = @ptrFromInt(0x2000) };
    surface.core_surface.id = 1;
    surface.core_surface.rt_surface = &surface;
    try core_app.surfaces.append(testing.allocator, &surface);
    Native.surface = &surface;
    Native.prompts = 0;
    Native.posts = 0;

    surface.closeWithNative(true, Native);
    try testing.expectEqual(@as(usize, 1), Native.prompts);
    try testing.expectEqual(@as(usize, 1), Native.posts);

    // Until the window procedure handles the close, another request asks
    // nothing and posts nothing.
    surface.closeWithNative(true, Native);
    surface.closeWithNative(false, Native);
    try testing.expectEqual(@as(usize, 1), Native.prompts);
    try testing.expectEqual(@as(usize, 1), Native.posts);
}

pub fn supportsClipboard(
    self: *const Surface,
    clipboard_type: apprt.Clipboard,
) bool {
    _ = self;
    return switch (clipboard_type) {
        .standard, .selection, .primary => true,
    };
}

pub fn clipboardRequest(
    self: *Surface,
    clipboard_type: apprt.Clipboard,
    state: apprt.ClipboardRequest,
) !apprt.ClipboardReadResult {
    if (state == .kitty_write) {
        if (!clipboardSupportsContents(clipboard_type, state.kitty_write.contents)) return .unsupported;
        return self.completeClipboardRequestWithConfirmation(state, &.{}, &.{});
    }

    const app = self.app.core_app;
    const id = self.core_surface.id;
    var arena: std.heap.ArenaAllocator = .init(app.alloc);
    defer arena.deinit();
    const result = (switch (clipboard_type) {
        .standard => Clipboard.read(arena.allocator(), self.hwnd, state, hdropPathsToUtf8),
        .selection, .primary => self.app.selection_clipboard.read(arena.allocator(), state),
    }) catch |err| switch (err) {
        error.ClipboardUnavailable => return .unavailable,
        else => return err,
    };
    const cs = app.findSurfaceByID(id) orelse {
        if (state == .kitty_read) state.kitty_read.destroy();
        return .started;
    };
    if (state != .list and result.contents.items.len == 0 and
        !(state == .kitty_read and state.kitty_read.list)) return .unavailable;
    return cs.rt_surface.completeClipboardRequestWithConfirmation(
        state,
        result.contents.items,
        result.available.items,
    );
}

fn completeClipboardRequestWithConfirmation(
    self: *Surface,
    state: apprt.ClipboardRequest,
    contents: []const terminal.clipboard.Content,
    available: []const []const u8,
) apprt.ClipboardReadResult {
    return self.completeClipboardRequestWithNative(state, contents, available, Clipboard);
}

fn completeClipboardRequestWithNative(
    self: *Surface,
    state: apprt.ClipboardRequest,
    contents: []const terminal.clipboard.Content,
    available: []const []const u8,
    comptime native: type,
) apprt.ClipboardReadResult {
    const core_app = self.app.core_app;
    const surface_id = self.core_surface.id;
    self.core_surface.completeClipboardRequest(state, .{
        .contents = contents,
        .available = available,
    }) catch |err| {
        switch (err) {
            error.UnsafePaste, error.UnauthorizedPaste => {},
            else => {
                log.err("completeClipboardRequest error: {}", .{err});
                return .started;
            },
        }
        const result = switch (state) {
            .kitty_write => |req| native.confirm(core_app.alloc, self.parent_window.hwnd, state, req.contents),
            else => native.confirm(core_app.alloc, self.parent_window.hwnd, state, contents),
        };
        // The modal dialog pumps messages, including child exits.
        const cs = core_app.findSurfaceByID(surface_id) orelse {
            switch (state) {
                .kitty_read => |kitty| kitty.destroy(),
                .kitty_write => |kitty| kitty.destroy(),
                else => {},
            }
            return .started;
        };
        if (result.button == .allow) {
            if (state == .osc_52_read and result.remember) cs.config.clipboard_read = .allow;
            cs.completeClipboardRequest(state, .{
                .contents = contents,
                .available = available,
                .confirmed = true,
                .remember = result.remember,
            }) catch |e| log.err("completeClipboardRequest (confirmed) error: {}", .{e});
        } else {
            cs.denyClipboardRequest(state);
            if (state == .osc_52_read and result.remember) cs.config.clipboard_read = .deny;
        }
    };
    return .started;
}

pub fn setClipboard(
    self: *Surface,
    clipboard_type: apprt.Clipboard,
    contents: []const apprt.ClipboardContent,
    confirm: bool,
) !void {
    return self.setClipboardWithNative(clipboard_type, contents, confirm, Clipboard);
}

fn clipboardSupportsContents(location: apprt.Clipboard, contents: []const apprt.ClipboardContent) bool {
    return switch (location) {
        .standard => Clipboard.supported(contents),
        .selection, .primary => Clipboard.Selection.supported(contents),
    };
}

fn setClipboardWithNative(
    self: *Surface,
    clipboard_type: apprt.Clipboard,
    contents: []const apprt.ClipboardContent,
    confirm: bool,
    comptime native: type,
) !void {
    if (!clipboardSupportsContents(clipboard_type, contents)) return error.UnsupportedClipboardFormat;
    const app = self.app;
    const core_app = app.core_app;
    if (confirm) {
        const id = self.core_surface.id;
        const result = native.confirm(core_app.alloc, self.parent_window.hwnd, .{
            .osc_52_write = clipboard_type,
        }, contents);
        const cs = core_app.findSurfaceByID(id) orelse return;
        if (result.remember and result.button != .cancel) {
            cs.config.clipboard_write = if (result.button == .allow) .allow else .deny;
        }
        if (result.button != .allow) return;
    }
    switch (clipboard_type) {
        .standard => try native.write(core_app.alloc, contents),
        .selection, .primary => try app.selection_clipboard.write(core_app.alloc, contents),
    }
}

test "Windows clipboard rejects unsupported Kitty commits before native access" {
    const unsupported = [_][]const apprt.ClipboardContent{
        &.{.{ .mime = "image/png", .data = "png" }},
        &.{ .{ .mime = "text/plain", .data = "text" }, .{ .mime = "invalid/name/extra", .data = "invalid" } },
        &.{.{ .mime = "text/plain", .data = "before\x00after" }},
    };
    var surface: Surface = .{ .app = undefined };
    for (unsupported) |contents| {
        var request: apprt.ClipboardRequest.KittyWrite = undefined;
        request.contents = contents;
        try std.testing.expectEqual(apprt.ClipboardReadResult.unsupported, try surface.clipboardRequest(.standard, .{ .kitty_write = &request }));
    }
    try std.testing.expect(Clipboard.supported(&.{}));
    try std.testing.expect(Clipboard.supported(&.{
        .{ .mime = "text/plain", .data = "text" }, .{ .mime = "text/html", .data = "<b>text</b>" },
    }));
}

test "Windows clipboard closing requester during confirmation preserves clipboard and sibling" {
    const testing = std.testing;
    const Native = struct {
        var core_app: *@import("../../App.zig") = undefined;
        var requester: *Surface = undefined;
        var wrote = false;

        fn confirm(_: Allocator, _: ?w32.HWND, _: apprt.ClipboardRequest, _: anytype) Clipboard.Decision {
            _ = core_app.surfaces.swapRemove(0);
            testing.allocator.destroy(requester);
            return .{ .button = .allow, .remember = true };
        }
        fn write(_: Allocator, _: []const apprt.ClipboardContent) !void {
            wrote = true;
        }
    };
    var core_app: @import("../../App.zig") = undefined;
    core_app.alloc = testing.allocator;
    core_app.surfaces = .empty;
    defer core_app.surfaces.deinit(testing.allocator);
    var app: App = undefined;
    app.core_app = &core_app;
    var window: Window = undefined;
    window.hwnd = @ptrFromInt(0x1000);
    const requester = try testing.allocator.create(Surface);
    requester.* = .{ .app = &app, .parent_window = &window };
    requester.core_surface.id = 1;
    const sibling = try testing.allocator.create(Surface);
    defer testing.allocator.destroy(sibling);
    sibling.* = .{ .app = &app, .parent_window = &window };
    sibling.core_surface.id = 2;
    sibling.core_surface.config.clipboard_write = .ask;
    try core_app.surfaces.appendSlice(testing.allocator, &.{ requester, sibling });
    Native.core_app = &core_app;
    Native.requester = requester;
    Native.wrote = false;
    try requester.setClipboardWithNative(.standard, &.{.{ .mime = "text/plain", .data = "test" }}, true, Native);
    try testing.expect(!Native.wrote);
    try testing.expectEqual(sibling, core_app.surfaces.items[0]);
    try testing.expectEqual(.ask, sibling.core_surface.config.clipboard_write);
}

pub fn defaultTermioEnv(self: *const Surface) !std.process.Environ.Map {
    var env = try global.environMap();
    errdefer env.deinit();
    if (self.parent_window.is_quick_terminal) try env.put("GHOSTTY_QUICK_TERMINAL", "1");

    // TERM and COLORTERM are set by termio/Exec.zig with platform-aware
    // logic (checking for terminfo, resources_dir, etc.). Do not set them here.

    return env;
}

/// Set the window title. Called from performAction(.set_title).
pub fn setTitle(self: *Surface, title: [:0]const u8) void {
    var len = @min(title.len, self.title.len - 1);
    while (len > 0 and len < title.len and title[len] & 0xc0 == 0x80) len -= 1;
    @memcpy(self.title[0..len], title[0..len]);
    self.title[len] = 0;
    self.title_len = len;
    self.updateAccessibleTitle();

    // Changing the caption of a window is slow, and some programs set a title
    // for each line they print, so show only the last of several quick
    // changes. The macOS app waits as long.
    if (self.title_timer) return;
    if (self.title_shown_ms) |last| if (self.hwnd) |hwnd| {
        const elapsed = w32.GetTickCount64() -| last;
        if (elapsed < title_interval_ms and
            w32.SetTimer(hwnd, TITLE_TIMER_ID, @intCast(title_interval_ms - elapsed), null) != 0)
        {
            self.title_timer = true;
            return;
        }
    };
    self.showTitle();
}

pub const TITLE_TIMER_ID: usize = 0x544C; // 'TL'
const title_interval_ms = 75;

/// Show the program's title where the window, its tabs and the command
/// palette have it.
pub fn showTitle(self: *Surface) void {
    if (self.title_timer) {
        self.title_timer = false;
        if (self.hwnd) |hwnd| _ = w32.KillTimer(hwnd, TITLE_TIMER_ID);
    }
    self.title_shown_ms = w32.GetTickCount64();
    self.app.requestPaletteRefresh();
    self.parent_window.surfaceTitleChanged(self);
}

pub fn effectiveTitle(self: *const Surface) ?[:0]const u8 {
    return self.title_override orelse self.getTitle();
}

pub fn titleClipboardContent(self: *const Surface) ?apprt.ClipboardContent {
    return .{ .mime = "text/plain", .data = self.effectiveTitle() orelse return null };
}

pub fn setTitleOverride(self: *Surface, title: []const u8) !void {
    const alloc = self.app.core_app.alloc;
    const next = if (title.len == 0) null else try alloc.dupeSentinel(u8, title, 0);
    if (self.title_override) |old| alloc.free(old);
    self.title_override = next;
    self.updateAccessibleTitle();
    self.parent_window.surfaceTitleChanged(self);
    self.app.requestPaletteRefresh();
}

fn updateAccessibleTitle(self: *Surface) void {
    if (self.accessibility.load(.acquire)) |accessibility| accessibility.setTitle(self.effectiveTitle());
}

/// Handle the WM_GETOBJECT of a UI Automation client. Null if there is no
/// provider to return.
pub fn handleGetObject(self: *Surface, wparam: usize, lparam: isize) ?isize {
    const hwnd = self.hwnd orelse return null;
    const accessibility = self.accessibility.load(.acquire) orelse accessibility: {
        const created = Accessibility.create(
            hwnd,
            self.effectiveTitle(),
            if (self.core_surface_ready) .init(self.core_surface.size) else .{},
            w32.GetFocus() == hwnd,
            self.last_reported_visible orelse true,
        ) catch |err| {
            log.warn("could not create a UI Automation provider: {}", .{err});
            return null;
        };
        if (self.core_surface_ready) created.attach(&self.core_surface.renderer_state);
        self.accessibility.store(created, .release);
        break :accessibility created;
    };
    return accessibility.getObject(wparam, lparam);
}

/// Toggle fullscreen mode. Delegates to the parent Window.
pub fn toggleFullscreen(self: *Surface) void {
    self.parent_window.toggleFullscreen();
}

/// Set the mouse cursor shape. Caches the handle so WM_SETCURSOR can
/// restore it (Windows resets the cursor on every mouse move otherwise).
pub fn setMouseShape(self: *Surface, shape: terminal.MouseShape) void {
    const cursor = switch (shape) {
        .text => w32.LoadCursorW(null, w32.IDC_IBEAM),
        .pointer => w32.LoadCursorW(null, w32.IDC_HAND),
        .crosshair => w32.LoadCursorW(null, w32.IDC_CROSS),
        .e_resize, .w_resize, .ew_resize => w32.LoadCursorW(null, w32.IDC_SIZEWE),
        .n_resize, .s_resize, .ns_resize => w32.LoadCursorW(null, w32.IDC_SIZENS),
        .nwse_resize, .nw_resize, .se_resize => w32.LoadCursorW(null, w32.IDC_SIZENWSE),
        .nesw_resize, .ne_resize, .sw_resize => w32.LoadCursorW(null, w32.IDC_SIZENESW),
        .not_allowed => w32.LoadCursorW(null, w32.IDC_NO),
        .progress => w32.LoadCursorW(null, w32.IDC_APPSTARTING),
        .wait => w32.LoadCursorW(null, w32.IDC_WAIT),
        else => w32.LoadCursorW(null, w32.IDC_ARROW),
    };
    self.current_cursor = cursor;
    if (cursor) |c| _ = w32.SetCursor(c);
}

/// Handle WM_SETCURSOR — restore our cached cursor so Windows doesn't
/// reset it to the class cursor (IDC_ARROW) on every mouse move.
/// Returns true if we handled it (caller should return TRUE).
pub fn handleSetCursor(self: *Surface) bool {
    // Hidden cursor: pass NULL.
    if (!self.mouse_visible) {
        _ = w32.SetCursor(null);
        return true;
    }
    if (self.current_cursor) |c| {
        _ = w32.SetCursor(c);
        return true;
    }
    return false;
}

/// Child window ID for the search edit control.
pub const SEARCH_EDIT_ID: u16 = 100;

/// Show or hide the search bar.
/// Show (or clear, when url is empty) the hovered-URL preview at the
/// bottom-left of the surface, like a browser status bubble. Driven by the
/// mouse_over_link action.
pub fn setMouseOverLink(self: *Surface, url: []const u8) void {
    if (url.len == 0) {
        if (self.link_preview_hwnd) |h| _ = w32.ShowWindow(h, w32.SW_HIDE);
        return;
    }
    const hwnd = self.hwnd orelse return;
    const s = self.scale;

    if (self.link_preview_hwnd == null) {
        self.link_preview_hwnd = w32.CreateWindowExW(
            w32.WS_EX_TOOLWINDOW | w32.WS_EX_NOACTIVATE,
            std.unicode.utf8ToUtf16LeStringLiteral("STATIC"),
            std.unicode.utf8ToUtf16LeStringLiteral(""),
            w32.WS_POPUP | w32.WS_BORDER | w32.SS_CENTERIMAGE,
            0,
            0,
            10,
            10,
            self.parent_window.hwnd.?,
            null,
            self.app.hinstance,
            null,
        );
        if (self.link_preview_hwnd) |h| {
            if (self.link_font == null) {
                self.link_font = w32.CreateFontW(
                    -@as(i32, @intFromFloat(@round(13.0 * s))),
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
            }
            if (self.link_font) |f| {
                _ = w32.SendMessageW(h, w32.WM_SETFONT, @intFromPtr(f), 1);
            }
        }
    }
    const preview = self.link_preview_hwnd orelse return;

    var buf16: [512]u16 = undefined;
    const truncated = if (url.len > 480) url[0..480] else url;
    const len16 = std.unicode.utf8ToUtf16Le(&buf16, truncated) catch return;
    buf16[@min(len16, buf16.len - 1)] = 0;
    _ = w32.SetWindowTextW(preview, @ptrCast(&buf16));

    // Rough width from character count, capped to the surface width.
    const char_w: i32 = @intFromFloat(@round(7.0 * s));
    const pad: i32 = @intFromFloat(@round(12.0 * s));
    const pw: i32 = @min(
        @as(i32, @intCast(self.width)),
        @as(i32, @intCast(len16)) * char_w + pad,
    );
    const ph: i32 = @intFromFloat(@round(22.0 * s));
    var pt = w32.POINT{ .x = 0, .y = @as(i32, @intCast(self.height)) - ph };
    _ = w32.ClientToScreen(hwnd, &pt);
    _ = w32.SetWindowPos(preview, null, pt.x, pt.y, pw, ph, w32.SWP_NOACTIVATE | w32.SWP_NOZORDER);
    _ = w32.ShowWindow(preview, w32.SW_SHOWNOACTIVATE);
}

/// Store the total match count from the search_total action and refresh
/// the "selected/total" label in the search bar.
pub fn setSearchTotal(self: *Surface, total: ?usize) void {
    self.search_total = total;
    self.updateSearchCountLabel();
}

/// Store the selected match index (0-based) from the search_selected
/// action and refresh the "selected/total" label in the search bar.
pub fn setSearchSelected(self: *Surface, selected: ?usize) void {
    self.search_selected = selected;
    self.updateSearchCountLabel();
}

fn updateSearchCountLabel(self: *Surface) void {
    const label = self.search_count_label orelse return;
    var buf8: [32]u8 = undefined;
    const text8: []const u8 = blk: {
        const total = self.search_total orelse break :blk "";
        if (total == 0) break :blk "0/0";
        if (self.search_selected) |sel| {
            break :blk std.mem.print(&buf8, "{d}/{d}", .{ sel + 1, total }) catch "";
        }
        break :blk std.mem.print(&buf8, "-/{d}", .{total}) catch "";
    };
    var buf16: [64]u16 = undefined;
    const len16 = std.unicode.utf8ToUtf16Le(&buf16, text8) catch 0;
    buf16[len16] = 0;
    _ = w32.SetWindowTextW(label, @ptrCast(&buf16));
}

pub fn setSearchActive(self: *Surface, active: bool, needle: [:0]const u8) void {
    if (active) {
        // Close command palette if open (mutual exclusion)
        if (self.palette_active) {
            self.setCommandPaletteActive(false);
        }
        self.search_active = true;
        self.ensureSearchBar();
        if (self.search_hwnd) |popup| {
            self.positionSearchBar();
            _ = w32.ShowWindow(popup, w32.SW_SHOW);

            // Set the search text if provided
            if (needle.len > 0) {
                if (self.search_edit) |edit| {
                    var wbuf: [512]u16 = undefined;
                    const wlen = std.unicode.utf8ToUtf16Le(&wbuf, needle) catch 0;
                    if (wlen < wbuf.len) {
                        wbuf[wlen] = 0;
                        _ = w32.SetWindowTextW(edit, @ptrCast(&wbuf));
                    }
                }
            }

            // Focus the edit control
            if (self.search_edit) |edit| {
                _ = w32.SetFocus(edit);
            }
        }
    } else {
        self.search_active = false;
        self.search_total = null;
        self.search_selected = null;
        self.updateSearchCountLabel();
        if (self.search_hwnd) |popup| {
            _ = w32.ShowWindow(popup, 0); // SW_HIDE
        }
        // Return focus to the main window
        if (self.hwnd) |hwnd| {
            _ = w32.SetFocus(hwnd);
        }
    }
}

/// Create the search popup window if it doesn't exist. The popup is a
/// small top-level window (WS_POPUP) that floats over the main window.
/// A child Edit control inside it handles the actual text input.
/// We can't use a child window of the main HWND because OpenGL covers
/// the entire client area and paints over child controls.
fn ensureSearchBar(self: *Surface) void {
    if (self.search_hwnd != null) return;

    const s = self.scale;
    const bar_w: i32 = @intFromFloat(@round(310.0 * s));
    const bar_h: i32 = @intFromFloat(@round(32.0 * s));
    const pad: i32 = @intFromFloat(@round(4.0 * s));

    // Create the popup container (no title bar, tool window so it
    // doesn't appear in the taskbar). Parent is the top-level Window
    // HWND so it floats above the terminal surface.
    const popup = w32.CreateWindowExW(
        w32.WS_EX_TOOLWINDOW,
        App.TERMINAL_CLASS_NAME,
        std.unicode.utf8ToUtf16LeStringLiteral(""),
        w32.WS_POPUP | w32.WS_BORDER,
        0,
        0,
        bar_w,
        bar_h,
        self.parent_window.hwnd.?,
        null,
        self.app.hinstance,
        null,
    ) orelse return;

    // Create the Edit control inside the popup, leaving room on the right
    // for the match-count label ("3/17").
    const count_w: i32 = @intFromFloat(@round(64.0 * s));
    const edit = w32.CreateWindowExW(
        0,
        std.unicode.utf8ToUtf16LeStringLiteral("EDIT"),
        std.unicode.utf8ToUtf16LeStringLiteral(""),
        w32.WS_CHILD | w32.WS_VISIBLE_STYLE | w32.ES_AUTOHSCROLL,
        pad,
        pad,
        bar_w - pad * 2 - 2 - count_w,
        bar_h - pad * 2 - 2,
        popup,
        @ptrFromInt(@as(usize, SEARCH_EDIT_ID)),
        self.app.hinstance,
        null,
    ) orelse {
        _ = w32.DestroyWindow(popup);
        return;
    };

    // Right-aligned match-count label, filled by search_total /
    // search_selected actions (see setSearchTotal/setSearchSelected).
    self.search_count_label = w32.CreateWindowExW(
        0,
        std.unicode.utf8ToUtf16LeStringLiteral("STATIC"),
        std.unicode.utf8ToUtf16LeStringLiteral(""),
        w32.WS_CHILD | w32.WS_VISIBLE_STYLE | w32.SS_RIGHT | w32.SS_CENTERIMAGE,
        bar_w - pad - count_w,
        pad,
        count_w - pad,
        bar_h - pad * 2 - 2,
        popup,
        null,
        self.app.hinstance,
        null,
    );

    // Set a readable font (DPI-scaled)
    self.search_font = w32.CreateFontW(
        -@as(i32, @intFromFloat(@round(16.0 * s))),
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
    if (self.search_font) |f| {
        _ = w32.SendMessageW(edit, w32.WM_SETFONT, @intFromPtr(f), 1);
        if (self.search_count_label) |label| {
            _ = w32.SendMessageW(label, w32.WM_SETFONT, @intFromPtr(f), 1);
        }
    }

    // Set GWLP_USERDATA on the popup so surfaceWndProc can route
    // WM_COMMAND (EN_CHANGE) and WM_CTLCOLOREDIT to this Surface.
    _ = w32.SetWindowLongPtrW(popup, w32.GWLP_USERDATA, @bitCast(@intFromPtr(self)));

    self.search_hwnd = popup;
    self.search_edit = edit;
    self.updatePopupTheme(self.app.windowThemeIsDark());
}

/// Position the search popup at the top-right corner of the parent window.
fn positionSearchBar(self: *Surface) void {
    const popup = self.search_hwnd orelse return;
    const hwnd = self.parent_window.hwnd orelse return;
    var rect: w32.RECT = undefined;
    if (w32.GetWindowRect(hwnd, &rect) != 0) {
        const s = self.scale;
        const bar_width: i32 = @intFromFloat(@round(310.0 * s));
        const bar_height: i32 = @intFromFloat(@round(32.0 * s));
        const padding: i32 = @intFromFloat(@round(8.0 * s));
        const title_bar: i32 = @intFromFloat(@round(32.0 * s));
        // Position at top-right of the window, below the title bar
        _ = w32.MoveWindow(
            popup,
            rect.right - bar_width - padding,
            rect.top + title_bar + padding,
            bar_width,
            bar_height,
            1,
        );
    }
}

/// Handle text changes in the search edit control (EN_CHANGE).
pub fn handleSearchChange(self: *Surface) void {
    if (!self.core_surface_ready) return;
    const search = self.search_edit orelse return;

    // Get the current search text
    var wbuf: [512]u16 = undefined;
    const wlen: usize = @intCast(w32.GetWindowTextW(search, &wbuf, @intCast(wbuf.len)));

    var utf8_buf: [1024]u8 = undefined;
    const utf8_len = std.unicode.utf16LeToUtf8(&utf8_buf, wbuf[0..wlen]) catch 0;

    // Need a null-terminated slice for performBindingAction
    var needle_buf: [1025]u8 = undefined;
    @memcpy(needle_buf[0..utf8_len], utf8_buf[0..utf8_len]);
    needle_buf[utf8_len] = 0;
    const needle: [:0]const u8 = needle_buf[0..utf8_len :0];

    _ = self.core_surface.performBindingAction(.{ .search = needle }) catch |err| {
        log.err("search error: {}", .{err});
    };
}

/// Handle key events in the search bar. Returns true if handled.
pub fn handleSearchKey(self: *Surface, vk: u16) bool {
    if (!self.core_surface_ready) return false;

    switch (vk) {
        w32.VK_RETURN => {
            // Enter = next match, Shift+Enter = previous match
            const shift = w32.GetKeyState(@as(i32, w32.VK_SHIFT)) < 0;
            const nav: input.Binding.Action = if (shift)
                .{ .navigate_search = .previous }
            else
                .{ .navigate_search = .next };
            _ = self.core_surface.performBindingAction(nav) catch |err| {
                log.err("navigate_search error: {}", .{err});
            };
            return true;
        },
        w32.VK_ESCAPE => {
            _ = self.core_surface.performBindingAction(.end_search) catch |err| {
                log.err("end_search error: {}", .{err});
            };
            return true;
        },
        else => return false,
    }
}

// -----------------------------------------------------------------------
// Command Palette
// -----------------------------------------------------------------------

pub const PALETTE_EDIT_ID: u16 = 200;
const PALETTE_LIST_TOP: f32 = 40;
const PALETTE_ITEM_HEIGHT: f32 = 42;

const Palette = struct {
    arena: std.heap.ArenaAllocator,
    entries: []Entry,
    filtered: std.ArrayList(usize),
    selected: ?usize = null,

    const Entry = struct {
        title: []const u16,
        description: []const u16,
        target: union(enum) { command: input.Binding.Action, surface: u64 },

        fn sameTarget(a: Entry, b: Entry) bool {
            return switch (a.target) {
                .surface => |id| b.target == .surface and b.target.surface == id,
                .command => |action| b.target == .command and
                    action.hash() == b.target.command.hash() and std.mem.eql(u16, a.title, b.title),
            };
        }
    };

    fn wide(alloc: Allocator, text: []const u8) ![]const u16 {
        return std.unicode.utf8ToUtf16LeAlloc(alloc, text) catch |err| switch (err) {
            error.InvalidUtf8 => std.unicode.utf8ToUtf16LeStringLiteral("�"),
            else => |other| return other,
        };
    }

    fn init(owner: *Surface) !Palette {
        var arena = std.heap.ArenaAllocator.init(owner.app.core_app.alloc);
        errdefer arena.deinit();
        const alloc = arena.allocator();
        var entries: std.ArrayList(Entry) = .empty;
        for (owner.core_surface.config.palette_entries) |entry| {
            // These bindings are explicitly unsupported by the native runtime.
            switch (entry.action) {
                .toggle_secure_input, .show_gtk_inspector, .show_on_screen_keyboard, .undo, .redo => continue,
                else => {},
            }
            try entries.append(alloc, .{
                .title = try wide(alloc, entry.title),
                .description = try wide(alloc, entry.description),
                .target = .{ .command = try entry.action.clone(alloc) },
            });
        }
        for (owner.app.core_app.surfaces.items) |surface| {
            if (!surface.core_surface_ready or surface.parent_window.closing) continue;
            // A closed pane that waits for its undo step cannot be focused.
            if (surface.isKept()) continue;
            const title = try std.fmt.allocPrint(alloc, "Focus: {s}{s}", .{
                if (surface.bell.title_visible) "🔔 " else "",
                surface.effectiveTitle() orelse "Untitled",
            });
            try entries.append(alloc, .{
                .title = try wide(alloc, title),
                .description = try wide(alloc, surface.working_directory),
                .target = .{ .surface = surface.core_surface.id },
            });
        }
        const filtered = try std.ArrayList(usize).initCapacity(alloc, entries.items.len);
        return .{ .arena = arena, .entries = entries.items, .filtered = filtered };
    }

    fn filter(self: *Palette, query: []const u16, previous: ?Entry, preserve: bool) void {
        self.filtered.clearRetainingCapacity();
        self.selected = null;
        const matches = @import("TabOverview.zig").matches;
        for (self.entries, 0..) |entry, i| {
            if (!matches(entry.title, query) and !matches(entry.description, query)) continue;
            if (previous) |old| {
                if (self.selected == null and entry.sameTarget(old)) self.selected = self.filtered.items.len;
            }
            self.filtered.appendAssumeCapacity(i);
        }
        if (!preserve and self.filtered.items.len != 0) self.selected = 0;
    }

    fn selection(self: *const Palette) ?Entry {
        const row = self.selected orelse return null;
        return self.entries[self.filtered.items[row]];
    }

    fn scrollOffset(self: *const Palette, visible: usize) usize {
        return ((self.selected orelse 0) + 1) -| visible;
    }
};

fn clearPalette(self: *Surface) void {
    if (self.palette) |*palette| palette.arena.deinit();
    self.palette = null;
    if (self.palette_hwnd != null and self.app.active_palette == self.palette_hwnd) self.app.active_palette = null;
}

pub fn setWorkingDirectory(self: *Surface, path: []const u8) !void {
    if (std.mem.eql(u8, self.working_directory, path)) return;
    const alloc = self.app.core_app.alloc;
    const copy = try alloc.dupe(u8, path);
    alloc.free(self.working_directory);
    self.working_directory = copy;
    self.app.requestPaletteRefresh();
}

/// Toggle the command palette visibility.
pub fn setCommandPaletteActive(self: *Surface, active: bool) void {
    if (active) {
        // Close search bar if open (mutual exclusion)
        if (self.search_active) {
            self.setSearchActive(false, &[_:0]u8{});
        }
        self.ensureCommandPalette();
        if (self.palette_hwnd) |popup| {
            self.palette_active = true;
            self.app.active_palette = popup;
            self.positionCommandPalette();
            self.refreshPalette(false) catch |err| log.err("refresh palette failed err={}", .{err});
            _ = w32.ShowWindow(popup, w32.SW_SHOW);
            if (self.palette_edit) |edit| {
                _ = w32.SetWindowTextW(edit, std.unicode.utf8ToUtf16LeStringLiteral(""));
                _ = w32.SetFocus(edit);
            }
        }
    } else {
        self.palette_active = false;
        self.clearPalette();
        if (self.palette_hwnd) |popup| {
            _ = w32.ShowWindow(popup, 0); // SW_HIDE
        }
        if (self.hwnd) |hwnd| {
            _ = w32.SetFocus(hwnd);
        }
    }
}

/// Create the command palette popup if it doesn't exist.
fn ensureCommandPalette(self: *Surface) void {
    if (self.palette_hwnd != null) return;

    const s = self.scale;
    const pal_w: i32 = @intFromFloat(@round(500.0 * s));
    const pal_h: i32 = @intFromFloat(@round(450.0 * s));
    const pad: i32 = @intFromFloat(@round(8.0 * s));
    const edit_h: i32 = @intFromFloat(@round(24.0 * s));

    const popup = w32.CreateWindowExW(
        w32.WS_EX_TOOLWINDOW,
        App.TERMINAL_CLASS_NAME,
        std.unicode.utf8ToUtf16LeStringLiteral(""),
        w32.WS_POPUP | w32.WS_BORDER,
        0,
        0,
        pal_w,
        pal_h,
        self.parent_window.hwnd.?,
        null,
        self.app.hinstance,
        null,
    ) orelse return;

    // Create the search edit at the top (DPI-scaled)
    const edit = w32.CreateWindowExW(
        0,
        std.unicode.utf8ToUtf16LeStringLiteral("EDIT"),
        std.unicode.utf8ToUtf16LeStringLiteral(""),
        w32.WS_CHILD | w32.WS_VISIBLE_STYLE | w32.ES_AUTOHSCROLL,
        pad,
        pad,
        pal_w - pad * 2 - 2,
        edit_h,
        popup,
        @ptrFromInt(@as(usize, PALETTE_EDIT_ID)),
        self.app.hinstance,
        null,
    ) orelse {
        _ = w32.DestroyWindow(popup);
        return;
    };

    // Set font (DPI-scaled) — stored for cleanup in deinit
    self.palette_font = w32.CreateFontW(
        -@as(i32, @intFromFloat(@round(16.0 * s))),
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
    if (self.palette_font) |f| {
        _ = w32.SendMessageW(edit, w32.WM_SETFONT, @intFromPtr(f), 1);
    }

    // Set placeholder text via EM_SETCUEBANNER
    const placeholder = std.unicode.utf8ToUtf16LeStringLiteral("Type a command...");
    _ = w32.SendMessageW(edit, 0x1501, 1, @bitCast(@intFromPtr(placeholder))); // EM_SETCUEBANNER

    // Store surface pointer for message routing
    _ = w32.SetWindowLongPtrW(popup, w32.GWLP_USERDATA, @bitCast(@intFromPtr(self)));

    self.palette_hwnd = popup;
    self.palette_edit = edit;
    self.updatePopupTheme(self.app.windowThemeIsDark());
}

pub fn updatePopupTheme(self: *Surface, dark: bool) void {
    if (self.inspector) |inspector| inspector.updateTheme(dark);
    for ([_]?w32.HWND{ self.search_hwnd, self.search_edit, self.search_count_label, self.palette_hwnd, self.palette_edit }) |maybe| {
        const hwnd = maybe orelse continue;
        _ = w32.SetWindowTheme(hwnd, Window.controlTheme(dark), null);
        _ = w32.InvalidateRect(hwnd, null, 1);
    }
}

/// Position the command palette centered at the top of the parent window.
fn positionCommandPalette(self: *Surface) void {
    const popup = self.palette_hwnd orelse return;
    const hwnd = self.parent_window.hwnd orelse return;
    var rect: w32.RECT = undefined;
    if (w32.GetWindowRect(hwnd, &rect) != 0) {
        const s = self.scale;
        const win_width = rect.right - rect.left;
        const pal_width: i32 = @intFromFloat(@round(500.0 * s));
        const pal_height: i32 = @intFromFloat(@round(450.0 * s));
        const title_bar: i32 = @intFromFloat(@round(40.0 * s));
        const x = rect.left + @divTrunc(win_width - pal_width, 2);
        const y = rect.top + title_bar;
        _ = w32.MoveWindow(popup, x, y, pal_width, pal_height, 1);
    }
}

/// Refreshes use the selected action or stable surface ID, so a closed
/// pane cannot cause Enter to activate the next row in the list.
pub fn refreshPalette(self: *Surface, preserve: bool) !void {
    if (!self.palette_active) return;
    var fresh = try Palette.init(self);
    errdefer fresh.arena.deinit();
    const previous = if (self.palette) |*old| old.selection() else null;
    try self.applyPaletteQuery(&fresh, previous, preserve);
    if (self.palette) |*old| old.arena.deinit();
    self.palette = fresh;
    if (self.palette_hwnd) |popup| _ = w32.InvalidateRect(popup, null, 1);
}

fn applyPaletteQuery(self: *Surface, palette: *Palette, previous: ?Palette.Entry, preserve: bool) !void {
    var buf: [256]u16 = undefined;
    var stack = std.heap.BufferFirstAllocator.init(std.mem.sliceAsBytes(&buf), self.app.core_app.alloc);
    const alloc = stack.allocator();
    const edit = self.palette_edit orelse return palette.filter(&.{}, previous, preserve);
    const len: usize = @intCast(w32.GetWindowTextLengthW(edit));
    const wide = try alloc.alloc(u16, len + 1);
    defer alloc.free(wide);
    const n: usize = @intCast(w32.GetWindowTextW(edit, wide.ptr, @intCast(wide.len)));
    palette.filter(wide[0..n], previous, preserve);
}

pub fn handlePaletteChange(self: *Surface) void {
    const palette = if (self.palette) |*p| p else return;
    self.applyPaletteQuery(palette, null, false) catch return;
    if (self.palette_hwnd) |popup| _ = w32.InvalidateRect(popup, null, 1);
}

pub fn handlePaletteKey(self: *Surface, vk: u16) bool {
    switch (vk) {
        w32.VK_ESCAPE => self.setCommandPaletteActive(false),
        w32.VK_RETURN => self.executePaletteSelection(),
        w32.VK_UP, w32.VK_DOWN => {
            const palette = if (self.palette) |*p| p else return true;
            if (palette.filtered.items.len == 0) return true;
            palette.selected = if (palette.selected) |idx|
                if (vk == w32.VK_UP) idx -| 1 else @min(idx + 1, palette.filtered.items.len - 1)
            else
                0;
            if (self.palette_hwnd) |popup| _ = w32.InvalidateRect(popup, null, 1);
        },
        else => return false,
    }
    return true;
}

pub fn clickPalette(self: *Surface, hwnd: w32.HWND, y: i32) void {
    const palette = if (self.palette) |*p| p else return;
    const top: i32 = @intFromFloat(@round(PALETTE_LIST_TOP * self.scale));
    const height: i32 = @intFromFloat(@round(PALETTE_ITEM_HEIGHT * self.scale));
    var rect: w32.RECT = undefined;
    if (w32.GetClientRect(hwnd, &rect) == 0 or y < top or rect.bottom <= top) return;
    const visible: usize = @intCast(@divTrunc(rect.bottom - top, height));
    const offset: usize = @intCast(@divTrunc(y - top, height));
    const row = palette.scrollOffset(visible) + offset;
    if (offset >= visible or row >= palette.filtered.items.len) return;
    palette.selected = row;
    self.executePaletteSelection();
}

pub fn executePaletteSelection(self: *Surface) void {
    if (!self.core_surface_ready) return;
    if (self.app.palette_refresh_pending) self.refreshPalette(true) catch return;
    const palette = if (self.palette) |*p| p else return;
    const entry = palette.selection() orelse return;
    // Detach the snapshot before hiding the popup. An action can reload
    // configuration or close this very surface; its payload must outlive both.
    const app = self.app;
    var arena = palette.arena;
    defer arena.deinit();
    self.palette = null;
    const source_id = self.core_surface.id;
    self.setCommandPaletteActive(false);
    switch (entry.target) {
        .command => |action| {
            const source = app.findReadySurface(source_id) orelse return;
            _ = source.core_surface.performBindingAction(action) catch |err| {
                log.err("palette action error: {}", .{err});
            };
        },
        .surface => |id| {
            const dest = app.findReadySurface(id) orelse return;
            _ = app.performAction(.{ .surface = &dest.core_surface }, .present_terminal, {}) catch |err| {
                log.err("palette focus error: {}", .{err});
            };
        },
    }
}

/// Paint the command palette list area.
pub fn paintPalette(self: *Surface, hwnd: w32.HWND) void {
    var ps: w32.PAINTSTRUCT = undefined;
    const hdc = w32.BeginPaint(hwnd, &ps) orelse return;
    defer _ = w32.EndPaint(hwnd, &ps);

    var client_rect: w32.RECT = undefined;
    if (w32.GetClientRect(hwnd, &client_rect) == 0) return;

    const colors = self.app.chromeColors();
    const brush = w32.GetStockObject(w32.DC_BRUSH) orelse return;
    _ = w32.SetDCBrushColor(hdc, colors.mix(0));
    _ = w32.FillRect(hdc, &client_rect, @ptrCast(brush));

    // Reuse a cached 14pt font; create on first paint and keep it for
    // the lifetime of this popup. Rebuilt by handleDpiChange.
    const s = self.scale;
    if (self.palette_paint_font == null) {
        self.palette_paint_font = w32.CreateFontW(
            -@as(i32, @intFromFloat(@round(14.0 * s))),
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
    }
    const old_font = if (self.palette_paint_font) |f| w32.SelectObject(hdc, f) else null;
    defer {
        if (old_font) |of| _ = w32.SelectObject(hdc, of);
    }

    _ = w32.SetBkMode(hdc, 1); // TRANSPARENT

    const item_height: i32 = @intFromFloat(@round(PALETTE_ITEM_HEIGHT * s));
    const list_top: i32 = @intFromFloat(@round(PALETTE_LIST_TOP * s));
    const max_visible = @divTrunc(client_rect.bottom - list_top, item_height);
    if (max_visible <= 0) return; // popup too small to render any items

    const palette = if (self.palette) |*p| p else return;
    const visible: usize = @intCast(max_visible);
    const start = palette.scrollOffset(visible);
    const end = @min(start + visible, palette.filtered.items.len);
    for (palette.filtered.items[start..end], start..) |entry_idx, i| {
        const y = list_top + @as(i32, @intCast(i - start)) * item_height;
        const entry = palette.entries[entry_idx];

        // Draw selection highlight
        if (i == palette.selected) {
            _ = w32.SetDCBrushColor(hdc, colors.mix(36));
            const sel_rect = w32.RECT{
                .left = 0,
                .top = y,
                .right = client_rect.right,
                .bottom = y + item_height,
            };
            _ = w32.FillRect(hdc, &sel_rect, @ptrCast(brush));
        }

        // Draw action name
        const text_pad: i32 = @intFromFloat(@round(12.0 * s));
        const text_top_pad: i32 = @intFromFloat(@round(4.0 * s));
        const kb_area: i32 = @intFromFloat(@round(160.0 * s));
        _ = w32.SetTextColor(hdc, colors.mix(255));
        var name_rect = w32.RECT{
            .left = text_pad,
            .top = y + text_top_pad,
            .right = client_rect.right - kb_area,
            .bottom = y + item_height,
        };
        const flags = w32.DT_SINGLELINE | w32.DT_END_ELLIPSIS | w32.DT_NOPREFIX;
        const trigger = switch (entry.target) {
            .command => |action| self.core_surface.config.keybind.set.getTrigger(action),
            .surface => null,
        };
        if (trigger == null) name_rect.right = client_rect.right - text_pad;
        _ = w32.DrawTextW(hdc, entry.title.ptr, @intCast(entry.title.len), &name_rect, flags);
        if (entry.description.len != 0) {
            var desc_rect = name_rect;
            desc_rect.top = y + @divTrunc(item_height, 2);
            desc_rect.right = client_rect.right - text_pad;
            _ = w32.SetTextColor(hdc, colors.mix(170));
            _ = w32.DrawTextW(hdc, entry.description.ptr, @intCast(entry.description.len), &desc_rect, flags);
        }

        if (trigger) |t| {
            _ = w32.SetTextColor(hdc, colors.mix(170));
            var kb_buf: [64]u8 = undefined;
            const kb_len = formatTrigger(t, &kb_buf);
            var wkb_buf: [64]u16 = undefined;
            const wkb_len = std.unicode.utf8ToUtf16Le(&wkb_buf, kb_buf[0..kb_len]) catch 0;
            var kb_rect = w32.RECT{
                .left = client_rect.right - kb_area + text_top_pad,
                .top = y + text_top_pad,
                .right = client_rect.right - text_pad,
                .bottom = y + item_height,
            };
            _ = w32.DrawTextW(hdc, @ptrCast(&wkb_buf), @intCast(wkb_len), &kb_rect, 0x0002); // DT_RIGHT
        }
    }
}

test "command palette uses effective entries, reloads, and invokes a match beyond 64" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var core_app: @import("../../App.zig") = undefined;
    try core_app.init(alloc);
    defer core_app.deinit();
    var app: App = .{ .core_app = &core_app, .config = try configpkg.Config.default(alloc), .hinstance = undefined };
    defer app.config.deinit();
    const surface = try alloc.create(Surface);
    defer alloc.destroy(surface);
    var win: Window = .{ .app = &app };
    surface.* = .{ .app = &app, .parent_window = &win, .core_surface_ready = true, .palette_active = true };
    surface.core_surface.id = 1;
    // The palette lists the panes that are in a tab.
    const Tree = @import("../../datastruct/split_tree.zig").SplitTree(Surface);
    var only_tab = [_]Tree.Node{.{ .leaf = surface }};
    win.tab_trees[0] = .{ .arena = undefined, .nodes = &only_tab, .zoomed = null };
    win.tab_active_surface[0] = surface;
    win.tab_count = 1;
    try core_app.surfaces.append(alloc, surface);
    defer core_app.surfaces.clearRetainingCapacity();
    defer surface.clearPalette();
    var effective = try configpkg.Config.default(alloc);
    defer effective.deinit();
    const DerivedConfig = @TypeOf(surface.core_surface.config);
    surface.core_surface.config = try DerivedConfig.init(alloc, &effective);
    defer surface.core_surface.config.deinit();
    surface.core_surface.app = &core_app;
    surface.core_surface.rt_app = &app;
    surface.core_surface.rt_surface = surface;
    const edit = w32.CreateWindowExW(0, std.unicode.utf8ToUtf16LeStringLiteral("EDIT"), std.unicode.utf8ToUtf16LeStringLiteral(""), 0, 0, 0, 100, 20, null, null, null, null) orelse return error.Win32Error;
    defer _ = w32.DestroyWindow(edit);
    surface.palette_edit = edit;
    try surface.refreshPalette(false);
    try testing.expect(surface.palette.?.entries.len > 0);

    const commands = &effective.@"command-palette-entry";
    const cfg_alloc = effective.arenaAlloc();
    try commands.parseCLI(cfg_alloc, "clear");
    surface.core_surface.config.deinit();
    surface.core_surface.config = try DerivedConfig.init(alloc, &effective);
    try surface.refreshPalette(true);
    try testing.expectEqual(1, surface.palette.?.entries.len);
    try testing.expect(surface.palette.?.entries[0].target == .surface);
    for (0..70) |i| {
        const entry = try std.fmt.allocPrint(cfg_alloc, "title:Custom {d},action:set_window_theme:light", .{i});
        try commands.parseCLI(cfg_alloc, entry);
    }
    try commands.parseCLI(cfg_alloc, "title:Last Entry,description:Beyond the limit,action:set_window_theme:dark");
    surface.core_surface.config.deinit();
    surface.core_surface.config = try DerivedConfig.init(alloc, &effective);
    try surface.refreshPalette(true);
    try surface.refreshPalette(true);
    try testing.expectEqual(72, surface.palette.?.entries.len);
    _ = w32.SetWindowTextW(edit, std.unicode.utf8ToUtf16LeStringLiteral("beyond"));
    surface.handlePaletteChange();
    try testing.expectEqual(1, surface.palette.?.filtered.items.len);
    try testing.expect(surface.handlePaletteKey(w32.VK_RETURN));
    try testing.expectEqual(.dark, app.window_theme_override);
}

test "command palette tracks live pane titles and directories, preserves identity, and reveals a hidden split" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const Tree = @import("../../datastruct/split_tree.zig").SplitTree(Surface);
    var core_app: @import("../../App.zig") = undefined;
    try core_app.init(alloc);
    defer core_app.deinit();
    var app: App = .{ .core_app = &core_app, .config = try configpkg.Config.default(alloc), .hinstance = undefined };
    defer app.config.deinit();
    const windows = try alloc.alloc(Window, 2);
    defer alloc.free(windows);
    for (windows) |*win| win.* = .{ .app = &app };
    const surfaces = try alloc.alloc(Surface, 5);
    defer alloc.free(surfaces);
    for (surfaces, 0..) |*surface, i| {
        surface.* = .{
            .app = &app,
            .parent_window = &windows[if (i < 2) @as(usize, 0) else 1],
            .core_surface_ready = true,
            .last_reported_visible = false,
        };
        surface.core_surface.config.palette_entries = &.{};
        surface.core_surface.rt_surface = surface;
        surface.core_surface.id = i + 10;
        try core_app.surfaces.append(alloc, surface);
    }
    defer core_app.surfaces.clearRetainingCapacity();
    const source = &surfaces[0];
    const sibling = &surfaces[3];
    const wanted = &surfaces[4];
    const destination = &windows[1];
    var nodes = [_]Tree.Node{
        .{ .split = .{ .layout = .horizontal, .ratio = 0.5, .left = @fromBackingInt(@intCast(1)), .right = @fromBackingInt(@intCast(2)) } },
        .{ .leaf = sibling },
        .{ .leaf = wanted },
    };
    var other_tab = [_]Tree.Node{.{ .leaf = &surfaces[2] }};
    // The palette lists the panes that are in a tab.
    var source_tab = [_]Tree.Node{
        .{ .split = .{ .layout = .horizontal, .ratio = 0.5, .left = @fromBackingInt(@intCast(1)), .right = @fromBackingInt(@intCast(2)) } },
        .{ .leaf = &surfaces[0] },
        .{ .leaf = &surfaces[1] },
    };
    windows[0].tab_count = 1;
    windows[0].tab_trees[0] = .{ .arena = undefined, .nodes = &source_tab, .zoomed = null };
    windows[0].tab_active_surface[0] = &surfaces[0];
    destination.tab_count = 2;
    destination.tab_trees[0] = .{ .arena = undefined, .nodes = &other_tab, .zoomed = null };
    destination.tab_trees[1] = .{ .arena = undefined, .nodes = &nodes, .zoomed = @fromBackingInt(@intCast(1)) };
    destination.tab_active_surface[0] = &surfaces[2];
    destination.tab_active_surface[1] = sibling;
    wanted.setTitle("Editor");
    try testing.expect(try app.performAction(.{ .surface = &wanted.core_surface }, .pwd, .{ .pwd = "C:\\Project\\Résumé" }));
    defer alloc.free(wanted.working_directory);
    const edit = w32.CreateWindowExW(0, std.unicode.utf8ToUtf16LeStringLiteral("EDIT"), std.unicode.utf8ToUtf16LeStringLiteral(""), 0, 0, 0, 100, 20, null, null, null, null) orelse return error.Win32Error;
    defer _ = w32.DestroyWindow(edit);
    source.palette_edit = edit;
    source.palette_active = true;
    defer source.clearPalette();
    try source.refreshPalette(false);
    try testing.expectEqual(5, source.palette.?.entries.len);
    _ = w32.SetWindowTextW(edit, std.unicode.utf8ToUtf16LeStringLiteral("rÉSUMÉ"));
    source.handlePaletteChange();
    try testing.expectEqual(wanted.core_surface.id, source.palette.?.selection().?.target.surface);
    try testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("Focus: Editor"), source.palette.?.selection().?.title);

    // Removing an unrelated row swaps indices in the core surface list.
    core_app.deleteSurface(&surfaces[1]);
    try source.refreshPalette(true);
    try testing.expectEqual(wanted.core_surface.id, source.palette.?.selection().?.target.surface);
    source.executePaletteSelection();
    try testing.expectEqual(1, destination.active_tab);
    try testing.expectEqual(wanted, destination.getActiveSurface());
    try testing.expect(destination.tab_trees[1].zoomed == null);

    // A closed result must never activate the survivor at the same position.
    source.palette_active = true;
    _ = w32.SetWindowTextW(edit, std.unicode.utf8ToUtf16LeStringLiteral("Focus:"));
    try source.refreshPalette(false);
    try testing.expect(source.handlePaletteKey(w32.VK_DOWN));
    try testing.expectEqual(wanted.core_surface.id, source.palette.?.selection().?.target.surface);
    core_app.deleteSurface(wanted);
    try source.refreshPalette(true);
    try testing.expectEqual(3, source.palette.?.filtered.items.len);
    try testing.expect(source.palette.?.selection() == null);
    source.executePaletteSelection();
    try testing.expect(source.palette_active);
}

/// Format a keybinding trigger as a human-readable string (e.g. "Ctrl+Shift+T").
fn formatTrigger(trigger: input.Binding.Trigger, buf: []u8) usize {
    var pos: usize = 0;

    if (trigger.mods.super) {
        const s = "Win+";
        @memcpy(buf[pos..][0..s.len], s);
        pos += s.len;
    }
    if (trigger.mods.ctrl) {
        const s = "Ctrl+";
        @memcpy(buf[pos..][0..s.len], s);
        pos += s.len;
    }
    if (trigger.mods.alt) {
        const s = "Alt+";
        @memcpy(buf[pos..][0..s.len], s);
        pos += s.len;
    }
    if (trigger.mods.shift) {
        const s = "Shift+";
        @memcpy(buf[pos..][0..s.len], s);
        pos += s.len;
    }

    switch (trigger.key) {
        .unicode => |cp| {
            // Convert to upper-case letter for display
            if (cp >= 'a' and cp <= 'z') {
                buf[pos] = @intCast(cp - 32);
                pos += 1;
            } else if (cp >= ' ' and cp <= '~') {
                buf[pos] = @intCast(cp);
                pos += 1;
            }
        },
        .physical => |k| {
            const name = keyName(k);
            if (name.len > 0 and pos + name.len <= buf.len) {
                @memcpy(buf[pos..][0..name.len], name);
                pos += name.len;
            }
        },
        .catch_all => {},
    }

    return pos;
}

/// Map physical key enum to display name.
fn keyName(k: input.Key) []const u8 {
    return switch (k) {
        .key_a => "A",
        .key_b => "B",
        .key_c => "C",
        .key_d => "D",
        .key_e => "E",
        .key_f => "F",
        .key_g => "G",
        .key_h => "H",
        .key_i => "I",
        .key_j => "J",
        .key_k => "K",
        .key_l => "L",
        .key_m => "M",
        .key_n => "N",
        .key_o => "O",
        .key_p => "P",
        .key_q => "Q",
        .key_r => "R",
        .key_s => "S",
        .key_t => "T",
        .key_u => "U",
        .key_v => "V",
        .key_w => "W",
        .key_x => "X",
        .key_y => "Y",
        .key_z => "Z",
        .digit_0 => "0",
        .digit_1 => "1",
        .digit_2 => "2",
        .digit_3 => "3",
        .digit_4 => "4",
        .digit_5 => "5",
        .digit_6 => "6",
        .digit_7 => "7",
        .digit_8 => "8",
        .digit_9 => "9",
        .f1 => "F1",
        .f2 => "F2",
        .f3 => "F3",
        .f4 => "F4",
        .f5 => "F5",
        .f6 => "F6",
        .f7 => "F7",
        .f8 => "F8",
        .f9 => "F9",
        .f10 => "F10",
        .f11 => "F11",
        .f12 => "F12",
        .space => "Space",
        .enter => "Enter",
        .tab => "Tab",
        .backspace => "Backspace",
        .escape => "Escape",
        .arrow_left => "Left",
        .arrow_right => "Right",
        .arrow_up => "Up",
        .arrow_down => "Down",
        .page_up => "PgUp",
        .page_down => "PgDn",
        .home => "Home",
        .end => "End",
        .insert => "Insert",
        .delete => "Delete",
        .comma => ",",
        .period => ".",
        .slash => "/",
        .semicolon => ";",
        .quote => "'",
        .bracket_left => "[",
        .bracket_right => "]",
        .backslash => "\\",
        .minus => "-",
        .equal => "=",
        .backquote => "`",
        else => "",
    };
}

/// Toggle window decorations (title bar + borders) on/off.
/// Delegates to the parent Window.
pub fn toggleWindowDecorations(self: *Surface) void {
    self.parent_window.toggleWindowDecorations();
}

/// Update the themed scrollbar to reflect the terminal's scroll state.
/// Called from performAction(.scrollbar) when the viewport changes.
pub fn setScrollbar(self: *Surface, scrollbar: terminal.Scrollbar) void {
    if (self.scrollbar) |sb| sb.update(scrollbar);
}

/// Scroll the terminal to the given absolute row offset.
/// Called by the themed scrollbar during drag / click.
pub fn scrollToOffset(self: *Surface, offset: usize) void {
    if (!self.core_surface_ready) return;
    _ = self.core_surface.performBindingAction(.{ .scroll_to_row = offset }) catch |err| {
        log.err("scrollToOffset error: {}", .{err});
    };
}

// -----------------------------------------------------------------------
// Message handlers called from App.surfaceWndProc
// -----------------------------------------------------------------------

/// Handle WM_SIZE.
pub fn handleResize(self: *Surface, width: u32, height: u32) void {
    // Skip zero-size events (minimized windows).
    if (width == 0 or height == 0) return;

    self.height = height;

    // Pre-flight the scrollbar so we know whether to subtract its width.
    // This must happen before sizeCallback so the grid gets the right width.
    var grid_width = width;
    if (self.scrollbar) |sb| {
        const sub = sb.repositionAndResize();
        if (sub > 0 and grid_width > @as(u32, @intCast(sub))) {
            grid_width -= @as(u32, @intCast(sub));
        }
    }
    self.width = grid_width;

    // Reposition popups with corrected width.
    if (self.search_active) self.positionSearchBar();
    if (self.palette_active) self.positionCommandPalette();

    if (!self.core_surface_ready) return;

    // Notify the core surface so it recalculates the terminal grid,
    // updates the renderer viewport, and sends SIGWINCH to the PTY.
    self.core_surface.sizeCallback(.{ .width = grid_width, .height = height }) catch |err| {
        log.err("sizeCallback error: {}", .{err});
        return;
    };

    // During live resize (user dragging the border), block until the
    // renderer has presented one frame at the new size. This prevents
    // the DWM from stretching stale framebuffer content to fill the
    // new window area, which causes visible flicker.
    if (self.in_live_resize) {
        if (self.frame_event) |event| {
            // Reset the event before waking the renderer, so we
            // wait for a NEW frame, not a previously drawn one.
            _ = w32.ResetEvent(event);
        }

        // Wake the renderer to redraw at the new size.
        self.core_surface.renderer_thread.wakeup.notify() catch {};

        if (self.frame_event) |event| {
            // Wait for the renderer to present. Use a short timeout
            // so we never stall the UI if the renderer is slow.
            _ = w32.WaitForSingleObject(event, 16);
        }
    } else {
        // Outside live resize (programmatic resize, initial layout),
        // just wake the renderer asynchronously.
        self.core_surface.renderer_thread.wakeup.notify() catch {};
    }
}

/// Handle WM_DPICHANGED.
pub fn handleDpiChange(self: *Surface) void {
    self.updateDpiScale();
    if (self.bell.ringing) self.updateBellIndicators();

    // Popup fonts were created at the previous DPI. Rebuild them at
    // the new scale so search-bar / palette text doesn't render
    // tiny/huge after dragging the window between monitors.
    const s = self.scale;
    if (self.search_font) |old| {
        _ = w32.DeleteObject(old);
        self.search_font = null;
    }
    if (self.palette_font) |old| {
        _ = w32.DeleteObject(old);
        self.palette_font = null;
    }
    if (self.palette_paint_font) |old| {
        _ = w32.DeleteObject(old);
        self.palette_paint_font = null;
    }
    if (self.search_edit) |edit| {
        self.search_font = w32.CreateFontW(
            -@as(i32, @intFromFloat(@round(16.0 * s))),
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
        if (self.search_font) |f| {
            _ = w32.SendMessageW(edit, w32.WM_SETFONT, @intFromPtr(f), 1);
            // The count label shares the search font; re-send it too or the
            // label keeps a handle to the just-deleted HFONT.
            if (self.search_count_label) |label| {
                _ = w32.SendMessageW(label, w32.WM_SETFONT, @intFromPtr(f), 1);
            }
        }
    }
    if (self.palette_edit) |edit| {
        self.palette_font = w32.CreateFontW(
            -@as(i32, @intFromFloat(@round(16.0 * s))),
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
        if (self.palette_font) |f| {
            _ = w32.SendMessageW(edit, w32.WM_SETFONT, @intFromPtr(f), 1);
        }
    }

    // Notify the scrollbar of the new DPI.
    if (self.scrollbar) |sb| sb.onDpiChanged(@intFromFloat(self.scale * 96.0));
}

/// Pass a key event to the core surface. Returns its effect, or null when
/// the caller must stop handling the event: this pane is gone or closing,
/// so `self` may be invalid. A key that keyCallback failed to handle is
/// dropped, as `.ignored`.
///
/// A binding can open a modal loop, like the unsafe paste confirmation,
/// that dispatches the messages closing this pane, for instance when its
/// program exits. The core and the caller still use the pane after the
/// binding returns, so that close waits until now (see deferClose).
///
/// `win32_input` is Win32 Input Mode as the caller read it to prepare the
/// event, and the core uses that reading too (see
/// CoreSurface.Keyboard.win32_input). The effect is `.unencoded` exactly
/// when it is set and the key reaches the program.
fn deliverKeyEvent(self: *Surface, event: input.KeyEvent, win32_input: bool) ?CoreSurface.InputEffect {
    const core_app = self.app.core_app;
    const id = self.core_surface.id;
    self.input_event_depth += 1;
    const keyboard = &self.core_surface.keyboard;
    const pinned = keyboard.win32_input;
    keyboard.win32_input = win32_input;
    var failed = false;
    const effect = self.core_surface.keyCallback(event) catch |err| effect: {
        log.warn("key callback error, key dropped: {}", .{err});
        failed = true;
        break :effect .ignored;
    };
    // Closing bindings and every other close wait for this event (see
    // deferClose). Should a pane be released during it anyway, no surface
    // has its ID any more.
    if ((failed or effect == .closed) and core_app.findSurfaceByID(id) == null) return null;
    self.core_surface.keyboard.win32_input = pinned;
    return if (self.endInputEvent()) effect else null;
}

const deferred_key_message_limit = 32;

/// A key or character message deferred during an input event.
const DeferredKeyMessage = struct {
    kind: Kind,
    wparam: usize,
    lparam: isize,

    const Kind = enum { press, release, char };
};

/// Defer a key or character message that arrives while an input event is
/// being delivered to the core, and return whether it was deferred.
/// replayKeyMessages handles it once that event has been handled.
///
/// A binding can open a modal loop, like the unsafe paste confirmation, and
/// that loop dispatches the messages already queued for the pane, such as
/// keys typed ahead and the WM_CHAR copies it translated. Handling them at
/// once would run keyCallback inside the binding's own keyCallback, and type
/// them before the binding's paste. IME composition messages are not
/// deferred: the IME owns that state.
///
/// When the buffer is full, a key-up takes the place of the latest key-down
/// or character, so that the program sees no key held that is up. Other
/// messages are dropped then.
fn deferKeyMessage(self: *Surface, kind: DeferredKeyMessage.Kind, wparam: usize, lparam: isize) bool {
    if (self.input_event_depth == 0) return false;
    const messages = &self.deferred_key_messages;
    var count: usize = self.deferred_key_message_count;
    if (count == messages.len) {
        var i = count;
        const replaced: ?usize = while (i > 0) {
            i -= 1;
            if (messages[i].kind != .release) break i;
        } else null;
        log.warn("too many key messages during an input event, one dropped", .{});
        if (kind != .release) return true;
        const at = replaced orelse return true;
        std.mem.copyForwards(DeferredKeyMessage, messages[at .. count - 1], messages[at + 1 .. count]);
        count -= 1;
    }
    messages[count] = .{ .kind = kind, .wparam = wparam, .lparam = lparam };
    self.deferred_key_message_count = @intCast(count + 1);
    return true;
}

/// Ask the window procedure to replay the deferred key messages.
fn postKeyReplay(self: *Surface) void {
    if (self.key_replay_posted) return;
    if (self.hwnd) |hwnd| {
        if (w32.PostMessageW(hwnd, WM_REPLAY_KEY_MESSAGES, 0, 0) != 0) {
            self.key_replay_posted = true;
            return;
        }
    }
    log.warn("could not post the replay of deferred key messages", .{});
    self.deferred_key_message_count = 0;
}

/// Handle the key and character messages deferred during an input event
/// (see deferKeyMessage), in order. They are handled here rather than
/// posted again, so that no message loop translates a key a second time,
/// and they come before any key still in the input queue. Each key reads
/// the keyboard state as it is now.
pub fn replayKeyMessages(self: *Surface) void {
    self.replayKeyMessagesWithNative(w32);
}

fn replayKeyMessagesWithNative(self: *Surface, comptime native: type) void {
    self.key_replay_posted = false;
    // The modal loop of a later binding can dispatch this message. The
    // messages then wait until that input event ends, after which
    // endInputEvent posts it again.
    if (self.input_event_depth > 0) return;
    const count = self.deferred_key_message_count;
    self.deferred_key_message_count = 0;
    if (!self.core_surface_ready or count == 0) return;
    // Messages that the replayed events defer come after these.
    var messages: [deferred_key_message_limit]DeferredKeyMessage = undefined;
    @memcpy(messages[0..count], self.deferred_key_messages[0..count]);
    // The replay is one input event: a close that a replayed key requests
    // waits until the replay ends, and ends it.
    self.input_event_depth += 1;
    for (messages[0..count]) |message| {
        if (self.close_pending != null or !self.core_surface_ready) break;
        switch (message.kind) {
            .press => self.handleKeyEventWithNative(message.wparam, message.lparam, .press, native),
            .release => self.handleKeyEventWithNative(message.wparam, message.lparam, .release, native),
            .char => {
                self.packet_char_pending = false;
                const char_code: u16 = @intCast(message.wparam & 0xFFFF);
                if (!self.dropKeyTextCopy(char_code)) self.typeChar(char_code);
            },
        }
    }
    _ = self.endInputEvent();
}

/// Handle WM_KEYDOWN / WM_SYSKEYDOWN / WM_KEYUP / WM_SYSKEYUP.
pub fn handleKeyEvent(self: *Surface, wparam: usize, lparam: isize, action: input.Action) void {
    // The key-down of a Unicode packet only notes that its character
    // follows, and a WM_SYSCHAR is typed only right after it (see
    // handleSysCharEvent). An IME key goes to the IME.
    const vk = wparam & 0xFFFF;
    if (self.core_surface_ready and vk != w32.VK_PACKET and vk != w32.VK_PROCESSKEY and
        self.deferKeyMessage(if (action == .release) .release else .press, wparam, lparam)) return;
    self.handleKeyEventWithNative(wparam, lparam, action, w32);
}

fn handleKeyEventWithNative(
    self: *Surface,
    wparam: usize,
    lparam: isize,
    action: input.Action,
    comptime native: type,
) void {
    if (!self.core_surface_ready) return;
    if (action != .release) self.clearBell();
    const vk: u16 = @intCast(wparam & 0xFFFF);
    self.focus_lost_in_input_event = false;

    // WM_CHAR copies directly follow the key-down they repeat (see
    // handleCharEvent). After any other key event, including an IME key or
    // a Unicode packet, WM_CHAR is new text.
    self.key_text_units = 0;

    // When the IME is active, physical key presses arrive as VK_PROCESSKEY.
    // The IME will produce the composed text via WM_IME_COMPOSITION — skip
    // the key event so we don't feed garbage to the terminal.
    if (vk == w32.VK_PROCESSKEY) return;

    // VK_PACKET is sent by SendInput with KEYEVENTF_UNICODE (used by the
    // emoji panel, voice typing, on-screen keyboards, and Unicode
    // injection). The message loop translates it (see
    // App.translatesMessage) and the character follows as WM_CHAR.
    if (vk == w32.VK_PACKET) {
        if (action != .release) self.packet_char_pending = true;
        return;
    }
    self.packet_char_pending = false;

    // Determine left/right for modifier keys using the extended key flag
    // (bit 24 of lparam), the scan code and specific left/right VK codes.
    const extended = (lparam & (1 << 24)) != 0;
    const scancode: u8 = @intCast((lparam >> 16) & 0xFF);

    const key = mapVirtualKey(vk, scancode, extended);

    // Win32 Input Mode (mode 9001): encode key events as
    // \x1b[Vk;Sc;Uc;Kd;Cs;Rc_ sequences that ConPTY reconstructs
    // into INPUT_RECORD structs. This provides full Unicode support
    // and bypasses ConPTY codepage issues.
    //
    // The IO thread applies the program's mode changes meanwhile, so the
    // mode is read once here, and the core encodes the key for the same
    // reading (see deliverKeyEvent).
    const win32_input = self.isWin32InputMode();

    // Build modifier state
    const mods = getModifiers(native);

    // We still need to check keybindings first (e.g., Ctrl+Shift+C
    // for copy) so they work in this mode. Only fall through to
    // Win32 input encoding if no binding matched.
    if (win32_input) {
        // Every key goes through keyCallback first, modifier keys included.
        // It performs the key's bindings (Ctrl+Shift+C, shift+left_shift,
        // etc.), updates link hover when a modifier changes, and for a
        // key-down it leaves unencoded it clears the selection, or closes
        // the surface once the child exited, as for any typed key. It does
        // neither for a modifier or a lock key (see keyCallback).
        //
        // As on other runtimes and outside this mode, a catch_all binding
        // matches a modifier key's press too, so catch_all=ignore drops it.
        // Its key-up is dropped with it (see routeWin32InputKey), and the
        // records of the other keys carry the modifier state anyway, which
        // is where ConPTY takes it from.
        const actual_action_w32 = if (action == .press and (lparam & (1 << 30)) != 0)
            input.Action.repeat
        else
            action;
        const unshifted_cp: u21 = if (key.codepoint()) |cp| cp else 0;
        self.settleKeySequence(native);
        // A binding's modal loop can dispatch the key's WM_CHAR copies
        // during keyCallback, so note its text first.
        if (action != .release and !isModifierVk(vk)) self.expectKeyText(vk, lparam, native);
        const effect = self.deliverKeyEvent(.{
            .action = actual_action_w32,
            .key = key,
            .mods = mods,
            .consumed_mods = .{},
            .utf8 = "", // no text — let Win32 input handle it
            .unshifted_codepoint = unshifted_cp,
        }, true) orelse return;
        // A closing binding ended the key event in the core.
        if (effect == .closed) return;
        // keyCallback updates link hover for a modifier key it leaves
        // unencoded. A binding that resolves the key first, such as
        // catch_all=ignore, a bound modifier key or the release of a key a
        // binding consumed, returns before that.
        if (key.modifier() and effect != .unencoded) self.core_surface.modifiersChangedCallback(mods) catch |err| {
            log.err("modifier callback error: {}", .{err});
        };
        self.settleKeySequence(native);
        const index = win32InputKeyIndex(vk, key);
        if (action != .release and index < self.held_keys.len) self.held_keys[index] = .{
            .vk = @intCast(vk),
            .scancode = scancode,
            .extended = extended,
        };
        switch (self.routeWin32InputKey(index, actual_action_w32, effect)) {
            // Keys the core left unencoded are written as Win32 input
            // sequences.
            .write => self.sendWin32InputEventWithNative(vk, lparam, action, native),
            // The core holds the keys of a pending key sequence and writes
            // them only if no binding consumes the sequence. Its encoder is
            // silent in this mode, so hold this key's records there too.
            .hold => {
                self.holding_key_sequence_input = true;
                defer self.holding_key_sequence_input = false;
                self.sendWin32InputEventWithNative(vk, lparam, action, native);
            },
            // A binding consumed or dropped the key. handleCharEvent drops
            // its WM_CHAR copies (see expectKeyText).
            .drop => {},
        }
        // A binding moved the focus to another window, such as a dialog or a
        // new tab, and then left the key to the program, as `unconsumed:`
        // does. That window gets the key's key-up, so write it now.
        if (self.focus_lost_in_input_event and action != .release) self.releaseHeldKeys(native);
        // Windows sends no key-up for the first Shift key released while
        // both are down, only for the second one. Release the other one too
        // once it is up, or the program would see it held.
        if (vk == w32.VK_SHIFT and action == .release) {
            const other: u8 = if (key == .shift_right) w32.VK_LSHIFT else w32.VK_RSHIFT;
            const other_held = self.program_keys.isSet(other) or
                (self.key_sequence_keys.isSet(other) and !self.key_sequence_released.isSet(other));
            if (other_held and native.GetKeyState(@as(i32, other)) >= 0) {
                const other_scancode: isize = if (other == w32.VK_RSHIFT) 0x36 else 0x2A;
                self.handleKeyEventWithNative(w32.VK_SHIFT, (other_scancode << 16) | 0xC0000001, .release, native);
            }
        }
        return;
    }

    // Check if the key is a repeat (bit 30 of lparam is set for KEYDOWN
    // if the key was already down).
    const actual_action = if (action == .press and (lparam & (1 << 30)) != 0)
        input.Action.repeat
    else
        action;

    // Try to get the unshifted codepoint for this key
    const unshifted_codepoint: u21 = if (key.codepoint()) |cp| cp else 0;

    // Use ToUnicode to translate the key press into UTF-16 text,
    // then convert to UTF-8 for the key event. Only for press/repeat.
    var utf8_buf: [16]u8 = undefined;
    var utf8_text: []const u8 = "";
    var consumed_mods: input.Mods = .{};
    // The modifier set actually encoded into the key event. AltGr handling
    // below may clear ctrl+alt on this copy without disturbing `mods`.
    var event_mods = mods;
    // Whether this key-down typed a dead key.
    var typed_dead_key = false;

    // Settle a key sequence that ended outside a keyCallback, as a config
    // reload drops it, before ToUnicode composes this key with a dead key
    // that the discarded sequence held. The sequence may have begun in Win32
    // Input Mode, before the mode was turned off.
    self.settleKeySequence(native);

    if ((actual_action == .press or actual_action == .repeat) and !isModifierVk(vk)) {
        // App.run skips TranslateMessage for surface keyboard messages, so
        // this ToUnicode call owns the per-queue dead-key state. result>0
        // means composed text (including composition with a previously
        // pending dead key); result<0 means VK is itself a dead key and
        // ToUnicode just stored it for the next call.
        //
        // The text is needed before keyCallback, for the bindings and the
        // encoder, so a key that translates (a letter, Space, Enter) uses
        // up a pending dead key here even when a binding then consumes or
        // drops it. In Win32 Input Mode such a key leaves the dead key for
        // the next key instead, as an accelerator does in other Windows
        // programs (see expectKeyText). Matching that here would mean
        // translating without changing the state first and committing the
        // translation only once the key reaches the program, but
        // keyCallback's effect does not tell a binding that consumed the key
        // from the core encoding it. Sequence leaders use up the dead key on
        // both paths.
        var keyboard_state: [256]u8 = undefined;
        if (native.GetKeyboardState(&keyboard_state) != 0) {
            // The scan code is masked to 8 bits: bit 24 of lparam is the
            // extended-key flag. Including it broke ToUnicode for AltGr
            // layouts (German, Polish) and arrow/numpad keys.
            var utf16_buf: [4]u16 = undefined;
            const result = native.ToUnicode(
                @intCast(vk),
                scancode,
                &keyboard_state,
                &utf16_buf,
                utf16_buf.len,
                0,
            );
            self.recordKeyTranslation(result);
            typed_dead_key = result < 0;
            if (result > 0) {
                const utf16_slice = utf16_buf[0..@min(@as(usize, @intCast(result)), utf16_buf.len)];
                self.setKeyText(utf16_slice);
                // Skip Ctrl-induced control chars (0x01-0x1A): the core
                // handles modifier combos via key + mods, and emitting
                // the control char here would double-encode.
                if (utf16_slice[0] >= 0x20) {
                    const len = std.unicode.utf16LeToUtf8(&utf8_buf, utf16_slice) catch 0;
                    if (len > 0) {
                        utf8_text = utf8_buf[0..len];
                        if (mods.shift) consumed_mods.shift = true;
                        // AltGr layouts: Windows reports AltGr as
                        // Left-Ctrl+Right-Alt. When that combination itself
                        // produced printable text (e.g. German AltGr+Q '@',
                        // AltGr+8 '['), strip ctrl+alt from the ENCODED mods.
                        // The core key encoder reads raw event.mods and would
                        // otherwise turn the literal into a C0/CSIu control
                        // sequence. Gate on the right-Alt physically being down
                        // so genuine Ctrl+Alt chords are left untouched.
                        if (mods.ctrl and mods.alt and
                            (keyboard_state[w32.VK_RMENU] & 0x80) != 0)
                        {
                            event_mods.ctrl = false;
                            event_mods.alt = false;
                            consumed_mods.ctrl = true;
                            consumed_mods.alt = true;
                        }
                    }
                }
            }
        }
    }

    const event = input.KeyEvent{
        .action = actual_action,
        .key = key,
        .mods = event_mods,
        .consumed_mods = consumed_mods,
        .utf8 = utf8_text,
        .unshifted_codepoint = unshifted_codepoint,
    };

    // A key pressed before Win32 Input Mode was turned off is released
    // now. Its Win32 key-up is not written in this mode, and a focus loss
    // must not write it later either (see releaseHeldKeys).
    if (action == .release) {
        const index = win32InputKeyIndex(vk, key);
        if (index < @TypeOf(self.program_keys).bit_length) self.program_keys.unset(index);
    }

    const effect = self.deliverKeyEvent(event, false) orelse return;
    // A closing binding ended the key event in the core.
    if (effect == .closed) return;
    // A key sequence can end in this keyCallback too.
    self.settleKeySequence(native);
    // A dead key typed as a key of a pending sequence waits with it, and is
    // drained if a binding discards the sequence, as in Win32 Input Mode.
    if (typed_dead_key and effect == .consumed and self.core_surface.keySequencePending()) {
        self.dead_key_held = true;
    }
}

/// Handle WM_CHAR — character input after translation.
/// Win32 delivers codepoints > U+FFFF as two WM_CHAR messages
/// containing a UTF-16 surrogate pair (high then low). See sendText.
pub fn handleCharEvent(self: *Surface, wparam: usize) void {
    if (!self.core_surface_ready) return;
    self.packet_char_pending = false;
    const char_code: u16 = @intCast(wparam & 0xFFFF);
    // A message loop that is not App.run (window move/size, a message box)
    // passes every key to TranslateMessage. Its WM_CHAR messages repeat text
    // the key event sent or is sending.
    if (self.dropKeyTextCopy(char_code)) return;
    // A typed WM_SYSCHAR is deferred as a character too.
    if (self.deferKeyMessage(.char, wparam, 0)) return;
    self.typeChar(char_code);
}

/// Type the character of a WM_CHAR that repeats no key's text.
fn typeChar(self: *Surface, char_code: u16) void {
    self.clearBell();

    // Skip control characters that are handled via WM_KEYDOWN
    if (char_code < 0x20 and char_code != '\t' and char_code != '\r' and char_code != '\n') return;

    // Handle UTF-16 surrogate pairs for codepoints > U+FFFF (e.g. emoji).
    if (std.unicode.utf16IsHighSurrogate(char_code)) {
        // High surrogate — buffer it and wait for the low surrogate.
        self.high_surrogate = char_code;
        return;
    }
    if (std.unicode.utf16IsLowSurrogate(char_code)) {
        const high = self.high_surrogate;
        self.high_surrogate = 0;
        // Low surrogate without preceding high — invalid, skip.
        if (high == 0) return;
        _ = self.sendText(&.{ high, char_code });
        return;
    }
    self.high_surrogate = 0; // Reset any stale high surrogate.
    _ = self.sendText(&.{char_code});
}

/// Handle WM_SYSCHAR. App.run skips TranslateMessage for ordinary keys on
/// terminal surface windows (see App.translatesMessage), so it holds the
/// character of a Unicode packet injected while Alt is held, which is
/// typed. Other WM_SYSCHAR messages come from PostMessage, or from another
/// message loop that translated a key the pane already handled.
pub fn handleSysCharEvent(self: *Surface, wparam: usize) void {
    if (self.packet_char_pending) self.handleCharEvent(wparam);
}

/// Release pointer capture when recovering from an interrupted mouse session.
pub fn cancelMouseCapture(self: *Surface) void {
    if (self.mouse_button_mask == 0) return;
    self.mouse_button_mask = 0;
    _ = w32.ReleaseCapture();
}

/// Pass a mouse button event to the core surface. Returns whether the core
/// consumed it, or null when this pane is closing and the caller must stop
/// handling the event.
///
/// A click can open a modal loop, like the unsafe paste confirmation of
/// right-click-action = paste, that dispatches the messages closing this
/// pane, for instance when its program exits. The core still uses the pane
/// after the loop returns, so that close waits until now (see deferClose).
fn deliverMouseButton(
    self: *Surface,
    action: input.MouseButtonState,
    button: input.MouseButton,
    mods: input.Mods,
) ?bool {
    self.input_event_depth += 1;
    const consumed = self.core_surface.mouseButtonCallback(action, button, mods) catch |err| consumed: {
        log.err("mouse button callback error: {}", .{err});
        break :consumed true;
    };
    return if (self.endInputEvent()) consumed else null;
}

/// Handle WM_LBUTTONDOWN / WM_RBUTTONDOWN / WM_MBUTTONDOWN /
/// WM_LBUTTONUP / WM_RBUTTONUP / WM_MBUTTONUP.
pub fn handleMouseButton(
    self: *Surface,
    button: input.MouseButton,
    action: input.MouseButtonState,
    lparam: isize,
) void {
    self.handleMouseButtonWithNative(button, action, lparam, w32);
}

fn handleMouseButtonWithNative(
    self: *Surface,
    button: input.MouseButton,
    action: input.MouseButtonState,
    lparam: isize,
    comptime native: type,
) void {
    if (!self.core_surface_ready) return;
    if (action == .press) self.clearBell();
    const pos = mouseMessagePos(lparam);
    self.cursor_pos = pos;

    const mods = getModifiers(native);

    // Capture mouse on the first pressed button; release only when all
    // buttons are up. Otherwise a right-click in the middle of a left-
    // button drag clobbers capture, and the next up-event releases it
    // for everyone.
    const bit: u3 = switch (button) {
        .left => 1,
        .right => 2,
        .middle => 4,
        else => 0,
    };
    if (bit != 0) {
        const prev = self.mouse_button_mask;
        if (action == .press) {
            self.mouse_buttons_released &= ~bit;
            self.mouse_button_mask |= bit;
            if (prev == 0) {
                if (self.hwnd) |hwnd| _ = native.SetCapture(hwnd);
            }
        } else {
            if (self.mouse_buttons_released & bit != 0) {
                self.mouse_buttons_released &= ~bit;
                return;
            }
            self.mouse_button_mask &= ~bit;
            if (prev != 0 and self.mouse_button_mask == 0) {
                _ = native.ReleaseCapture();
            }
        }
    }

    // Update cursor position first
    self.core_cursor_pos = pos;
    self.core_surface.cursorPosCallback(pos, mods) catch |err| {
        log.err("cursor pos callback error: {}", .{err});
    };

    const held = heldMouseButtons(native);
    const consumed = self.deliverMouseButton(action, button, mods) orelse return;
    if (action != .press) return;

    // Unconsumed right-press under the default right-click-action =
    // context-menu: the core has already selected the hovered word/link
    // and returned false, signalling the apprt to show its context menu
    // (same contract the GTK apprt follows).
    if (!consumed and button == .right) {
        self.showContextMenu(lparam);
        return;
    }

    // A modal loop that the press opened, like the unsafe paste confirmation
    // of right-click-action = paste, can take the button-up message of a
    // button held now: for instance when the pane lost its capture to the
    // prompt, and the button was released over the prompt.
    self.releaseMouseButtons(held & ~heldMouseButtons(native), native);
}

/// The client position in the lParam of a mouse message other than the
/// wheel's.
fn mouseMessagePos(lparam: isize) apprt.CursorPos {
    return .{
        .x = @floatFromInt(@as(i16, @truncate(@as(isize, lparam & 0xFFFF)))),
        .y = @floatFromInt(@as(i16, @truncate(@as(isize, (lparam >> 16) & 0xFFFF)))),
    };
}

/// The buttons of mouse_button_mask, with their bit there and their virtual
/// key.
const mask_buttons = [_]struct { input.MouseButton, u3, i32 }{
    .{ .left, 1, 0x01 }, // VK_LBUTTON
    .{ .right, 2, 0x02 }, // VK_RBUTTON
    .{ .middle, 4, 0x04 }, // VK_MBUTTON
};

/// The buttons of mouse_button_mask that are down, as of the mouse messages
/// this thread has read. Unlike GetAsyncKeyState, GetKeyState does not report
/// a button up while its button-up message is still queued for the pane.
fn heldMouseButtons(comptime native: type) u3 {
    var held: u3 = 0;
    for (mask_buttons) |entry| {
        _, const bit, const vk = entry;
        if (native.GetKeyState(vk) < 0) held |= bit;
    }
    return held;
}

/// Release buttons that mouse_button_mask holds although their button-up
/// message went elsewhere: clear their bits, release the pointer capture
/// when no button is left, and pass the core each release, as
/// showContextMenu does around its menu.
fn releaseMouseButtons(self: *Surface, buttons: u3, comptime native: type) void {
    const released = buttons & self.mouse_button_mask;
    if (released == 0) return;
    self.mouse_button_mask &= ~released;
    self.mouse_buttons_released |= released;
    // Another window may have taken the capture already.
    if (self.mouse_button_mask == 0) if (self.hwnd) |hwnd| {
        if (native.GetCapture() == hwnd) _ = native.ReleaseCapture();
    };
    const mods = getModifiers(native);
    for (mask_buttons) |entry| {
        const button, const bit, _ = entry;
        if (released & bit == 0) continue;
        _ = self.deliverMouseButton(.release, button, mods) orelse return;
    }
}

/// Handle WM_CAPTURECHANGED and WM_CANCELMODE. A window that takes the
/// pointer capture, or a modal loop, can take the button-up messages of the
/// buttons held in this pane.
pub fn handleMouseCaptureLost(self: *Surface) void {
    self.handleMouseCaptureLostWithNative(w32);
}

fn handleMouseCaptureLostWithNative(self: *Surface, comptime native: type) void {
    if (!self.core_surface_ready) return;
    self.releaseMouseButtons(self.mouse_button_mask & ~heldMouseButtons(native), native);
}

/// Show the surface right-click context menu at the given client coords
/// (packed in lparam like a mouse message). Items dispatch through the
/// core's binding actions, mirroring the macOS surface menu.
fn showContextMenu(self: *Surface, lparam: isize) void {
    const hwnd = self.hwnd orelse return;
    const app = self.app;
    const surface_id = self.core_surface.id;

    // The press handler took mouse capture; release it and clear the mask
    // before the modal menu loop, otherwise the pending button-up is
    // captured and immediately dismisses the menu.
    if (self.mouse_button_mask != 0) {
        self.mouse_button_mask = 0;
        _ = w32.ReleaseCapture();
    }

    // TrackPopupMenuEx's modal loop takes capture and swallows the physical
    // WM_RBUTTONUP, so the core would never see the right-button release and
    // would leave click_state[right] stuck at .press (corrupting later mouse
    // motion). Synthesize the release now.
    _ = self.core_surface.mouseButtonCallback(.release, .right, getModifiers(w32)) catch |err| {
        log.err("mouse button callback error: {}", .{err});
    };

    const CTX_COPY: usize = 1;
    const CTX_PASTE: usize = 2;
    const CTX_SELECT_ALL: usize = 3;
    const CTX_SPLIT_RIGHT: usize = 4;
    const CTX_SPLIT_DOWN: usize = 5;
    const CTX_RESET: usize = 6;
    const CTX_CLOSE_SPLIT: usize = 7;
    const CTX_SPLIT_LEFT: usize = 8;
    const CTX_SPLIT_UP: usize = 9;

    const menu = w32.CreatePopupMenu() orelse return;
    defer _ = w32.DestroyMenu(menu);

    const has_sel = self.core_surface.hasSelection();
    _ = w32.AppendMenuW(menu, if (has_sel) w32.MF_STRING else w32.MF_GRAYED, CTX_COPY, std.unicode.utf8ToUtf16LeStringLiteral("Copy"));
    _ = w32.AppendMenuW(menu, w32.MF_STRING, CTX_PASTE, std.unicode.utf8ToUtf16LeStringLiteral("Paste"));
    _ = w32.AppendMenuW(menu, w32.MF_SEPARATOR, 0, null);
    _ = w32.AppendMenuW(menu, w32.MF_STRING, CTX_SELECT_ALL, std.unicode.utf8ToUtf16LeStringLiteral("Select All"));
    _ = w32.AppendMenuW(menu, w32.MF_SEPARATOR, 0, null);
    _ = w32.AppendMenuW(menu, w32.MF_STRING, CTX_SPLIT_RIGHT, std.unicode.utf8ToUtf16LeStringLiteral("Split Right"));
    _ = w32.AppendMenuW(menu, w32.MF_STRING, CTX_SPLIT_LEFT, std.unicode.utf8ToUtf16LeStringLiteral("Split Left"));
    _ = w32.AppendMenuW(menu, w32.MF_STRING, CTX_SPLIT_DOWN, std.unicode.utf8ToUtf16LeStringLiteral("Split Down"));
    _ = w32.AppendMenuW(menu, w32.MF_STRING, CTX_SPLIT_UP, std.unicode.utf8ToUtf16LeStringLiteral("Split Up"));
    _ = w32.AppendMenuW(menu, w32.MF_SEPARATOR, 0, null);
    _ = w32.AppendMenuW(menu, w32.MF_STRING, CTX_CLOSE_SPLIT, std.unicode.utf8ToUtf16LeStringLiteral("Close Split"));
    _ = w32.AppendMenuW(menu, w32.MF_SEPARATOR, 0, null);
    _ = w32.AppendMenuW(menu, w32.MF_STRING, CTX_RESET, std.unicode.utf8ToUtf16LeStringLiteral("Reset Terminal"));

    var pt = w32.POINT{
        .x = @intCast(@as(i16, @truncate(@as(isize, lparam & 0xFFFF)))),
        .y = @intCast(@as(i16, @truncate(@as(isize, (lparam >> 16) & 0xFFFF)))),
    };
    _ = w32.ClientToScreen(hwnd, &pt);

    const cmd = w32.TrackPopupMenuEx(
        menu,
        w32.TPM_LEFTALIGN | w32.TPM_TOPALIGN | w32.TPM_RETURNCMD,
        pt.x,
        pt.y,
        hwnd,
        null,
    );

    const binding: ?input.Binding.Action = switch (@as(usize, @intCast(cmd))) {
        CTX_COPY => .{ .copy_to_clipboard = .mixed },
        CTX_PASTE => .paste_from_clipboard,
        CTX_SELECT_ALL => .select_all,
        CTX_SPLIT_RIGHT => .{ .new_split = .right },
        CTX_SPLIT_LEFT => .{ .new_split = .left },
        CTX_SPLIT_DOWN => .{ .new_split = .down },
        CTX_SPLIT_UP => .{ .new_split = .up },
        CTX_CLOSE_SPLIT => .close_surface,
        CTX_RESET => .reset,
        else => null,
    };
    if (binding) |b| {
        // TrackPopupMenuEx pumps the app's queue, including child exits.
        const surface = app.findReadySurface(surface_id) orelse return;
        _ = surface.core_surface.performBindingAction(b) catch |err| {
            log.err("context menu action failed err={}", .{err});
        };
    }
}

/// Handle WM_MOUSEMOVE.
pub fn handleMouseMove(self: *Surface, lparam: isize) void {
    self.handleMouseMoveWithNative(lparam, w32);
}

fn handleMouseMoveWithNative(self: *Surface, lparam: isize, comptime native: type) void {
    if (!self.core_surface_ready) return;
    const pos = mouseMessagePos(lparam);
    self.cursor_pos = pos;

    // A move that does not move the pointer (see core_cursor_pos), as the
    // GTK and embedded runtimes skip too.
    if (self.core_cursor_pos) |last| if (last.x == pos.x and last.y == pos.y) return;
    self.core_cursor_pos = pos;

    // Pass modifiers so the core can detect Ctrl+hover for link highlighting.
    const mods = getModifiers(native);

    self.core_surface.cursorPosCallback(pos, mods) catch |err| {
        log.err("cursor pos callback error: {}", .{err});
    };
}

/// Handle WM_DROPFILES — a file (or files) was dropped onto this
/// surface. Convert the paths to one UTF-8 string, each path
/// double-quoted, and paste it into the terminal.
pub fn handleDropFiles(self: *Surface, wparam: usize) void {
    self.handleDropFilesWithNative(wparam, Clipboard);
}

fn handleDropFilesWithNative(self: *Surface, wparam: usize, comptime native: type) void {
    // The drop handle comes with the message, so release it on every path,
    // including while the core surface is not ready to take a paste. A zero
    // wParam has no handle to release.
    if (wparam == 0) return;
    const hdrop: w32.HDROP = @ptrFromInt(wparam);
    defer w32.DragFinish(hdrop);
    if (!self.core_surface_ready) return;

    const alloc = self.app.core_app.alloc;
    const text = (hdropPathsToUtf8(alloc, hdrop) catch |err| {
        log.err("drop-files path conversion: {}", .{err});
        return;
    }) orelse return;
    defer alloc.free(text);

    // Paste the paths rather than sending them as a key event: the core key
    // encoder is silent while Win32 Input Mode is set, which ConPTY requests
    // for its sessions, so a key event would be discarded. A paste is also
    // framed as a bracketed paste when the program asked for that.
    //
    // Complete it as a clipboard paste so that paste protection applies, as
    // it does when the same paths are pasted from the clipboard: a name
    // holding a line break is not written until the user confirms. That
    // confirmation is modal and the surface may be closed before it returns,
    // so `self` must not be used after this call.
    _ = self.completeClipboardRequestWithNative(
        .{ .paste = .standard },
        &.{.{ .mime = "text/plain", .data = text }},
        &.{},
        native,
    );
}

/// Convert the path list in an HDROP into one shell-ready UTF-8 string:
/// each path double-quoted, joined with single spaces.
///
/// Used by both WM_DROPFILES and CF_HDROP clipboard pastes. The caller owns
/// the returned slice; this function never releases the HDROP. A
/// WM_DROPFILES handle must be DragFinish'd by the caller. A clipboard
/// handle from GetClipboardData(CF_HDROP) must NOT be freed, DragFinish'd,
/// or unlocked — the clipboard owns it, and DragQueryFileW takes and drops
/// its own lock internally, so the caller neither locks nor unlocks it.
/// Returns null when there is nothing usable.
fn hdropPathsToUtf8(alloc: Allocator, hdrop: w32.HDROP) Allocator.Error!?[]u8 {
    // Number of files (passing 0xFFFFFFFF as iFile).
    const count = w32.DragQueryFileW(hdrop, 0xFFFFFFFF, null, 0);
    if (count == 0) return null;

    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);

    var i: u32 = 0;
    while (i < count) : (i += 1) {
        // First call with NULL gets length (in chars, excluding NUL).
        const u16_len = w32.DragQueryFileW(hdrop, i, null, 0);
        if (u16_len == 0) continue;
        const u16_buf = try alloc.alloc(u16, u16_len + 1);
        defer alloc.free(u16_buf);
        const got = w32.DragQueryFileW(hdrop, i, u16_buf.ptr, @intCast(u16_buf.len));
        if (got == 0) continue;

        // UTF-16 → UTF-8.
        const utf8_buf = try alloc.alloc(u8, u16_buf.len * 4);
        defer alloc.free(utf8_buf);
        const utf8_len = std.unicode.utf16LeToUtf8(utf8_buf, u16_buf[0..got]) catch continue;
        const path = utf8_buf[0..utf8_len];

        // A double quote can't occur in a path created through the Win32
        // API, but volumes written by WSL, Samba/NFS, or via \\?\ paths can
        // carry one. It would close the wrapper below and let the rest of
        // the name — and the quoting of every path after it — be read as
        // shell syntax, so refuse to emit such a path at all. Logged
        // without the name: it can also hold control characters.
        if (std.mem.indexOfScalar(u8, path, '"') != null) {
            log.warn("refusing to paste a path containing a double quote", .{});
            continue;
        }

        // Quote unconditionally, not just for whitespace. Windows filenames
        // may legally contain & | ( ) ; ^ < > and glob characters, and
        // wrapping neutralizes those in cmd.exe, PowerShell and POSIX
        // shells alike. Residual, and not fixable without knowing which
        // shell is on the other end: $(...) and backticks still expand
        // inside double quotes under bash/zsh/PowerShell, as does %VAR%
        // under cmd.exe. The core unsafe-paste check does not cover these
        // (input/paste.zig isSafe only looks for line breaks and \x1b[201~), but
        // pasting never submits a line on its own.
        //
        // Separate from whatever we already appended rather than keying off
        // `i`, so a skipped entry can't leave a leading or doubled space.
        if (buf.items.len > 0) try buf.append(alloc, ' ');
        try buf.append(alloc, '"');
        try buf.appendSlice(alloc, path);
        try buf.append(alloc, '"');
    }

    if (buf.items.len == 0) {
        buf.deinit(alloc);
        return null;
    }
    return try buf.toOwnedSlice(alloc);
}

/// The axis that a wheel message scrolls.
pub const WheelAxis = enum { vertical, horizontal };

/// Handle WM_MOUSEWHEEL (vertical) and WM_MOUSEHWHEEL (horizontal).
/// `axis` selects which scroll axis to deliver the delta on.
pub fn handleMouseWheel(self: *Surface, wparam: usize, lparam: isize, axis: WheelAxis) void {
    self.handleMouseWheelWithNative(wparam, lparam, axis, w32);
}

fn handleMouseWheelWithNative(
    self: *Surface,
    wparam: usize,
    lparam: isize,
    axis: WheelAxis,
    comptime native: type,
) void {
    if (!self.core_surface_ready) return;
    // Unlike other mouse messages, the wheel's carries the pointer's screen
    // position.
    if (self.hwnd) |hwnd| {
        var point: w32.POINT = .{
            .x = @as(i16, @truncate(lparam & 0xFFFF)),
            .y = @as(i16, @truncate((lparam >> 16) & 0xFFFF)),
        };
        if (native.ScreenToClient(hwnd, &point) != 0) self.cursor_pos = .{
            .x = @floatFromInt(point.x),
            .y = @floatFromInt(point.y),
        };
    }

    // The high word of wparam contains the wheel delta (signed).
    const raw_delta: i16 = @bitCast(@as(u16, @intCast((wparam >> 16) & 0xFFFF)));
    const delta: f64 = @as(f64, @floatFromInt(raw_delta)) / @as(f64, @floatFromInt(w32.WHEEL_DELTA));

    const scroll_mods: input.ScrollMods = .{};

    // Win32 horizontal wheel positive-right; core API positive-right also.
    const xoff: f64 = if (axis == .horizontal) delta else 0;
    const yoff: f64 = if (axis == .vertical) delta else 0;
    self.core_surface.scrollCallback(xoff, yoff, scroll_mods) catch |err| {
        log.err("scroll callback error: {}", .{err});
    };
}

/// A pane for the mouse tests below, without a window: a stub core surface
/// over an 8x2 terminal of 10x20 pixel cells, registered with a stub app.
const MouseTestPane = struct {
    core_app: @import("../../App.zig"),
    app: App,
    window: Window,
    surface: Surface,
    mutex: std.Io.Mutex,

    /// Stands in for the pane's window. Only Native receives it.
    const hwnd: w32.HWND = @ptrFromInt(0x10000);

    /// The desktop for the mouse tests: no key is held, the buttons in
    /// `held` are, the pointer capture never leaves the test, and the pane's
    /// client area starts at (100, 200) on the screen.
    const Native = struct {
        var held: u3 = 0;
        var captured: ?w32.HWND = null;

        fn GetKeyState(vk: i32) i16 {
            const bit: u3 = switch (vk) {
                0x01 => 1, // VK_LBUTTON
                0x02 => 2, // VK_RBUTTON
                0x04 => 4, // VK_MBUTTON
                else => 0,
            };
            return if (held & bit != 0) std.math.minInt(i16) else 0;
        }

        fn SetCapture(window: w32.HWND) ?w32.HWND {
            defer captured = window;
            return captured;
        }

        fn ReleaseCapture() i32 {
            captured = null;
            return 1;
        }

        fn GetCapture() ?w32.HWND {
            return captured;
        }

        fn ScreenToClient(_: w32.HWND, point: *w32.POINT) i32 {
            point.x -= 100;
            point.y -= 200;
            return 1;
        }
    };

    fn init(self: *MouseTestPane) !void {
        const alloc = std.testing.allocator;
        Native.held = 0;
        Native.captured = null;
        self.core_app = undefined;
        self.core_app.alloc = alloc;
        self.core_app.surfaces = .empty;
        errdefer self.core_app.surfaces.deinit(alloc);
        self.app = undefined;
        self.app.core_app = &self.core_app;
        self.window = .{ .app = &self.app };
        self.mutex = .init;
        self.surface = .{ .app = &self.app, .parent_window = &self.window, .core_surface_ready = true };
        const cs = &self.surface.core_surface;
        cs.id = 1;
        cs.alloc = alloc;
        cs.app = &self.core_app;
        cs.rt_app = &self.app;
        cs.rt_surface = &self.surface;
        cs.mouse = .{};
        cs.keyboard = .{};
        cs.pressed_key = null;
        cs.inspector = null;
        cs.child_exited = false;
        cs.readonly = false;
        cs.config = try .init(alloc, &.{});
        errdefer cs.config.deinit();
        cs.io.terminal = try terminal.Terminal.init(global.io(), alloc, .{ .cols = 8, .rows = 2 });
        errdefer cs.io.terminal.deinit(alloc);
        cs.size = .{
            .screen = .{ .width = 80, .height = 40 },
            .cell = .{ .width = 10, .height = 20 },
            .padding = .{},
        };
        cs.renderer_state = .{ .mutex = &self.mutex, .terminal = &cs.io.terminal };
        cs.io.renderer_state = &cs.renderer_state;
        cs.renderer_thread.wakeup = try global.xev.Async.init();
        errdefer cs.renderer_thread.wakeup.deinit();
        cs.io.mailbox = try termio.Mailbox.initSPSC(alloc);
        errdefer cs.io.mailbox.deinit(alloc);
        try self.core_app.surfaces.append(alloc, &self.surface);
    }

    fn deinit(self: *MouseTestPane) void {
        const alloc = std.testing.allocator;
        const cs = &self.surface.core_surface;
        cs.io.mailbox.deinit(alloc);
        cs.renderer_thread.wakeup.deinit();
        cs.io.terminal.deinit(alloc);
        cs.config.deinit();
        cs.keyboard.deinit(alloc);
        self.surface.pane_status.deinit(alloc);
        self.core_app.surfaces.deinit(alloc);
    }

    /// What the pane wrote to its program since the last call.
    fn output(self: *MouseTestPane, arena: Allocator) ![]const u8 {
        var bytes: std.Io.Writer.Allocating = .init(arena);
        while (self.surface.core_surface.io.mailbox.spsc.queue.pop(global.io())) |msg| {
            defer msg.deinit();
            try bytes.writer.writeAll(switch (msg) {
                .write_small => |v| v.data[0..v.len],
                .write_alloc => |v| v.data,
                .write_stable => |v| v,
                else => return error.UnexpectedInputMessage,
            });
        }
        return bytes.written();
    }

    /// Have the program report clicks and the wheel in SGR format:
    /// button;column;row, counted from 1.
    fn reportClicks(self: *MouseTestPane) void {
        const flags = &self.surface.core_surface.io.terminal.flags;
        flags.mouse_event = .normal;
        flags.mouse_format = .sgr;
    }
};

test "mouse buttons and the wheel are reported where their messages put the pointer" {
    const testing = std.testing;
    const Native = MouseTestPane.Native;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pane = try testing.allocator.create(MouseTestPane);
    defer testing.allocator.destroy(pane);
    try pane.init();
    defer pane.deinit();
    const surface = &pane.surface;
    pane.reportClicks();

    // Before the first mouse message the desktop is asked, and a pane
    // without a window cannot ask it.
    try testing.expectError(error.GetCursorPosFailed, surface.getCursorPos());

    // Not where the pointer is when the core handles the message.
    surface.handleMouseButtonWithNative(.left, .press, (5 << 16) | 25, Native);
    try testing.expectEqualStrings("\x1b[<0;3;1M", try pane.output(arena.allocator()));
    surface.handleMouseButtonWithNative(.left, .release, (25 << 16) | 75, Native);
    try testing.expectEqualStrings("\x1b[<0;8;2m", try pane.output(arena.allocator()));

    // The wheel's message holds a screen position.
    surface.hwnd = MouseTestPane.hwnd;
    surface.handleMouseWheelWithNative(@as(usize, @intCast(w32.WHEEL_DELTA)) << 16, (225 << 16) | 145, .vertical, Native);
    const report = "\x1b[<64;5;2M";
    const scrolled = try pane.output(arena.allocator());
    try testing.expect(scrolled.len > 0);
    try testing.expectEqual(scrolled.len, std.mem.count(u8, scrolled, report) * report.len);

    surface.handleMouseMoveWithNative((7 << 16) | 33, Native);
    try testing.expectEqual(apprt.CursorPos{ .x = 33, .y = 7 }, try surface.getCursorPos());
}

test "a mouse move that does not move the pointer leaves it hidden while typing" {
    const testing = std.testing;
    const Native = MouseTestPane.Native;
    const User32 = struct {
        extern "user32" fn GetCursor() callconv(.winapi) ?w32.HCURSOR;
    };
    // Hiding the mouse sets the native cursor.
    const saved_cursor = User32.GetCursor();
    defer _ = w32.SetCursor(saved_cursor);

    const pane = try testing.allocator.create(MouseTestPane);
    defer testing.allocator.destroy(pane);
    try pane.init();
    defer pane.deinit();
    const surface = &pane.surface;
    const cs = &surface.core_surface;
    cs.config.mouse_hide_while_typing = true;
    surface.handleMouseMoveWithNative((5 << 16) | 25, Native);

    surface.handleCharEvent('a');
    try testing.expect(cs.mouse.hidden);
    try testing.expect(!surface.mouse_visible);

    // Windows sends such a move when a window is shown, hidden, moved or
    // resized under the pointer.
    surface.handleMouseMoveWithNative((5 << 16) | 25, Native);
    try testing.expect(cs.mouse.hidden);
    try testing.expect(!surface.mouse_visible);

    surface.handleMouseMoveWithNative((5 << 16) | 26, Native);
    try testing.expect(!cs.mouse.hidden);
    try testing.expect(surface.mouse_visible);
}

test "a button released while its click's paste prompt is open is released in the pane" {
    const testing = std.testing;
    const Native = MouseTestPane.Native;

    // Stands in for the system clipboard, which the desktop shares. A
    // newline makes the paste unsafe, so the core asks to confirm it.
    const SystemClipboard = struct {
        fn read(arena: Allocator, _: apprt.ClipboardRequest) Allocator.Error!Clipboard.Read {
            var result: Clipboard.Read = .{};
            try result.available.append(arena, "text/plain");
            try result.contents.append(arena, .{ .mime = "text/plain", .data = "echo hi\n" });
            return result;
        }
    };
    // Stands in for the unsafe paste confirmation. The right button may be
    // released while it is open, and the prompt then takes its button-up
    // message.
    const Prompt = struct {
        var asked: usize = 0;
        var released = false;

        fn answer(_: apprt.ClipboardRequest) Clipboard.Decision {
            asked += 1;
            if (released) Native.held = 0;
            return .{};
        }
    };
    Clipboard.test_read = &SystemClipboard.read;
    defer Clipboard.test_read = null;
    Clipboard.test_answer = &Prompt.answer;
    defer Clipboard.test_answer = null;

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]bool{ true, false }) |released| {
        errdefer std.debug.print("failing with the button released during the prompt: {}\n", .{released});
        Prompt.asked = 0;
        Prompt.released = released;
        const pane = try testing.allocator.create(MouseTestPane);
        defer testing.allocator.destroy(pane);
        try pane.init();
        defer pane.deinit();
        const surface = &pane.surface;
        const cs = &surface.core_surface;
        cs.config.right_click_action = .paste;
        surface.hwnd = MouseTestPane.hwnd;
        const right = &cs.mouse.click_state[@backingInt(input.MouseButton.right)];

        Native.held = 2;
        surface.handleMouseButtonWithNative(.right, .press, (5 << 16) | 25, Native);
        try testing.expectEqual(@as(usize, 1), Prompt.asked);
        // The dismissed paste was not sent.
        try testing.expectEqualStrings("", try pane.output(arena.allocator()));
        if (!released) {
            // A button still held stays pressed until its button-up.
            try testing.expectEqual(input.MouseButtonState.press, right.*);
            try testing.expectEqual(@as(u3, 2), surface.mouse_button_mask);
            try testing.expectEqual(@as(?w32.HWND, MouseTestPane.hwnd), Native.captured);
            Native.held = 0;
            surface.handleMouseButtonWithNative(.right, .release, (5 << 16) | 25, Native);
        }
        try testing.expectEqual(input.MouseButtonState.release, right.*);
        try testing.expectEqual(@as(u3, 0), surface.mouse_button_mask);
        try testing.expectEqual(@as(?w32.HWND, null), Native.captured);

        pane.reportClicks();
        if (released) {
            // Should its button-up still arrive, the core does not see a
            // second release.
            surface.handleMouseButtonWithNative(.right, .release, (5 << 16) | 25, Native);
            try testing.expectEqualStrings("", try pane.output(arena.allocator()));
        }

        // The next press takes the pointer capture.
        Native.held = 1;
        surface.handleMouseButtonWithNative(.left, .press, (5 << 16) | 25, Native);
        try testing.expectEqual(@as(?w32.HWND, MouseTestPane.hwnd), Native.captured);
        Native.held = 0;
        surface.handleMouseButtonWithNative(.left, .release, (5 << 16) | 25, Native);
        try testing.expectEqualStrings("\x1b[<0;3;1M\x1b[<0;3;1m", try pane.output(arena.allocator()));
        try testing.expectEqual(@as(?w32.HWND, null), Native.captured);
    }
}

test "a pane that lost the pointer capture releases the buttons no longer held" {
    const testing = std.testing;
    const Native = MouseTestPane.Native;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pane = try testing.allocator.create(MouseTestPane);
    defer testing.allocator.destroy(pane);
    try pane.init();
    defer pane.deinit();
    const surface = &pane.surface;
    const cs = &surface.core_surface;
    surface.hwnd = MouseTestPane.hwnd;
    const left = &cs.mouse.click_state[@backingInt(input.MouseButton.left)];
    const other: w32.HWND = @ptrFromInt(0x20000);

    Native.held = 1;
    surface.handleMouseButtonWithNative(.left, .press, (5 << 16) | 25, Native);
    try testing.expectEqual(@as(?w32.HWND, MouseTestPane.hwnd), Native.captured);

    // Another window takes the capture while the button is held.
    Native.captured = other;
    surface.handleMouseCaptureLostWithNative(Native);
    try testing.expectEqual(input.MouseButtonState.press, left.*);
    try testing.expectEqual(@as(u3, 1), surface.mouse_button_mask);

    // The button is released over that window, which keeps its capture.
    Native.held = 0;
    surface.handleMouseCaptureLostWithNative(Native);
    try testing.expectEqual(input.MouseButtonState.release, left.*);
    try testing.expectEqual(@as(u3, 0), surface.mouse_button_mask);
    try testing.expectEqual(@as(?w32.HWND, other), Native.captured);

    // Should its button-up still arrive, the core does not see a second
    // release.
    pane.reportClicks();
    surface.handleMouseButtonWithNative(.left, .release, (5 << 16) | 25, Native);
    try testing.expectEqualStrings("", try pane.output(arena.allocator()));
}

test "side mouse buttons report as back and forward, not as the wheel" {
    const testing = std.testing;
    const Native = MouseTestPane.Native;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pane = try testing.allocator.create(MouseTestPane);
    defer testing.allocator.destroy(pane);
    try pane.init();
    defer pane.deinit();
    pane.surface.hwnd = MouseTestPane.hwnd;
    pane.reportClicks();

    // The low word of wParam holds the buttons that are down.
    const lparam: isize = (5 << 16) | 25;
    for ([_]struct { wparam: usize, expected: []const u8 }{
        .{ .wparam = (w32.XBUTTON1 << 16) | 0x20, .expected = "\x1b[<128;3;1M\x1b[<128;3;1m" },
        .{ .wparam = (w32.XBUTTON2 << 16) | 0x40, .expected = "\x1b[<129;3;1M\x1b[<129;3;1m" },
    }) |case| {
        const button = App.sideMouseButton(case.wparam);
        pane.surface.handleMouseButtonWithNative(button, .press, lparam, Native);
        pane.surface.handleMouseButtonWithNative(button, .release, lparam, Native);
        try testing.expectEqualStrings(case.expected, try pane.output(arena.allocator()));
    }
}

test "clicks on the search bar and the command palette do not reach the pane" {
    const testing = std.testing;
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pane = try testing.allocator.create(MouseTestPane);
    defer testing.allocator.destroy(pane);
    try pane.init();
    defer pane.deinit();
    const surface = &pane.surface;
    const screen = surface.core_surface.io.terminal.screens.active;
    try screen.select(terminal.Selection.init(
        screen.pages.pin(.{ .active = .{ .x = 0, .y = 0 } }).?,
        screen.pages.pin(.{ .active = .{ .x = 3, .y = 0 } }).?,
        false,
    ));
    const selection = screen.selection.?;

    // Stands in for the popup: a message-only window that routes to the
    // pane the way the popups do. Neither has an edit box or a list here.
    const popup = w32.CreateWindowExW(0, wide("STATIC"), wide(""), 0, 0, 0, 0, 0, w32.HWND_MESSAGE, null, null, null) orelse
        return error.Win32Error;
    defer _ = w32.DestroyWindow(popup);
    _ = w32.SetWindowLongPtrW(popup, w32.GWLP_USERDATA, @bitCast(@intFromPtr(surface)));

    // Each button, at the popup's top left: near the pane's first cell.
    const messages = [_][2]u32{
        .{ w32.WM_LBUTTONDOWN, w32.WM_LBUTTONUP },
        .{ w32.WM_RBUTTONDOWN, w32.WM_RBUTTONUP },
        .{ w32.WM_MBUTTONDOWN, w32.WM_MBUTTONUP },
        .{ w32.WM_XBUTTONDOWN, w32.WM_XBUTTONUP },
    };
    const lparam: isize = (5 << 16) | 5;
    for ([_]bool{ true, false }) |search| {
        errdefer std.debug.print("failing on the {s}\n", .{if (search) "search bar" else "command palette"});
        surface.search_hwnd = if (search) popup else null;
        surface.palette_hwnd = if (search) null else popup;
        defer {
            surface.search_hwnd = null;
            surface.palette_hwnd = null;
        }
        for ([_]bool{ true, false }) |reporting| {
            if (reporting) pane.reportClicks() else surface.core_surface.io.terminal.flags.mouse_event = .none;
            // Without mouse reporting, the core shows its context menu for
            // an unconsumed right press, so only the left button is clicked.
            const clicks: []const [2]u32 = if (reporting) &messages else messages[0..1];
            for (clicks) |pair| {
                const xbutton: usize = if (pair[0] == w32.WM_XBUTTONDOWN) w32.XBUTTON1 << 16 else 0;
                for (pair) |msg| _ = App.surfaceWndProc(popup, msg, xbutton, lparam);
            }
            try testing.expectEqualStrings("", try pane.output(arena.allocator()));
            try testing.expectEqualDeep(selection, screen.selection.?);
            try testing.expectEqual(@as(u3, 0), surface.mouse_button_mask);
            try testing.expectEqual(@as(?apprt.CursorPos, null), surface.cursor_pos);
        }
    }
}

/// Handle WM_IME_STARTCOMPOSITION — an IME composition session has begun.
/// Position the candidate window near the terminal cursor and let Windows
/// show its default composition UI.
pub fn handleImeStartComposition(self: *Surface) void {
    self.ime_composing = true;
    // Drop any buffered high surrogate so it can't pair with IME output.
    self.high_surrogate = 0;
    self.positionImeWindow(w32);
}

/// Handle WM_IME_ENDCOMPOSITION — the IME composition session has ended.
pub fn handleImeEndComposition(self: *Surface) void {
    self.ime_composing = false;
    // Clear any leftover inline preedit (e.g. composition cancelled with Esc).
    if (self.core_surface_ready) {
        self.core_surface.preeditCallback(null) catch {};
    }
}

/// Handle WM_IME_COMPOSITION — intermediate or final text from the IME.
/// When the result string is available (GCS_RESULTSTR), extract it and
/// send it to the terminal. Returns true if we handled the result string.
pub fn handleImeComposition(self: *Surface, lparam: isize) bool {
    return self.handleImeCompositionWithNative(lparam, w32);
}

fn handleImeCompositionWithNative(self: *Surface, lparam: isize, comptime native: type) bool {
    if (!self.core_surface_ready) return false;

    const flags: u32 = @intCast(lparam & 0xFFFFFFFF);

    // Intermediate composition text: mirror it inline at the cursor via the
    // core's preedit (underlined, like macOS/GTK) instead of the default
    // floating composition window (suppressed via WM_IME_SETCONTEXT).
    if (flags & w32.GCS_RESULTSTR == 0) {
        if (flags & w32.GCS_COMPSTR != 0) {
            self.updateImePreedit(native);
            return true;
        }
        return false;
    }

    // Result string: clear the inline preedit, then commit the text below.
    self.core_surface.preeditCallback(null) catch {};

    const hwnd = self.hwnd orelse return false;
    const himc = native.ImmGetContext(hwnd) orelse return false;
    defer _ = native.ImmReleaseContext(hwnd, himc);

    // Query the length of the result string (in bytes).
    const byte_len = native.ImmGetCompositionStringW(himc, w32.GCS_RESULTSTR, null, 0);
    if (byte_len <= 0) return false;
    // The W variant always returns an even byte count, but reject odd
    // values defensively rather than panicking via @divExact.
    if (byte_len & 1 != 0) return false;

    const u16_len: usize = @intCast(@divTrunc(byte_len, 2));

    // Stack buffer for typical IME results (up to 64 UTF-16 code units).
    var stack_buf: [64]u16 = undefined;

    if (u16_len <= stack_buf.len) {
        const got = native.ImmGetCompositionStringW(himc, w32.GCS_RESULTSTR, &stack_buf, @intCast(byte_len));
        if (got <= 0) return false;
        if (got & 1 != 0) return false;
        const actual_len: usize = @intCast(@divTrunc(got, 2));
        // A closing binding can free this pane during the commit.
        if (!self.sendText(stack_buf[0..actual_len])) return true;
    } else {
        // Unusual: very long composition. Allocate on the heap.
        const alloc = self.app.core_app.alloc;
        const buf = alloc.alloc(u16, u16_len) catch return false;
        defer alloc.free(buf);
        const got = native.ImmGetCompositionStringW(himc, w32.GCS_RESULTSTR, buf.ptr, @intCast(byte_len));
        if (got <= 0) return false;
        if (got & 1 != 0) return false;
        const actual_len: usize = @intCast(@divTrunc(got, 2));
        if (!self.sendText(buf[0..actual_len])) return true;
    }

    // GCS_RESULTSTR and GCS_COMPSTR can arrive together (e.g. an IME commits
    // a syllable while starting the next). We cleared the preedit above for
    // the result; re-mirror the new composition so it isn't invisible until
    // the next keystroke.
    if (flags & w32.GCS_COMPSTR != 0) self.updateImePreedit(native);

    // Reposition the IME window for the next composition
    self.positionImeWindow(native);
    return true;
}

/// Read the current GCS_COMPSTR composition string and mirror it into the
/// core's preedit so it renders inline at the cursor. An empty composition
/// clears the preedit.
fn updateImePreedit(self: *Surface, comptime native: type) void {
    const hwnd = self.hwnd orelse return;
    const himc = native.ImmGetContext(hwnd) orelse return;
    defer _ = native.ImmReleaseContext(hwnd, himc);

    var buf16: [128]u16 = undefined;
    const byte_len = native.ImmGetCompositionStringW(himc, w32.GCS_COMPSTR, null, 0);
    if (byte_len <= 0 or byte_len & 1 != 0) {
        self.core_surface.preeditCallback(null) catch {};
        return;
    }
    const u16_len: usize = @intCast(@divTrunc(byte_len, 2));
    if (u16_len > buf16.len) {
        // Absurdly long composition; clear rather than truncate mid-pair.
        self.core_surface.preeditCallback(null) catch {};
        return;
    }
    const got = native.ImmGetCompositionStringW(himc, w32.GCS_COMPSTR, &buf16, @intCast(byte_len));
    if (got <= 0 or got & 1 != 0) return;
    const n: usize = @intCast(@divTrunc(got, 2));

    // Worst case 3 bytes of UTF-8 per UTF-16 code unit.
    var buf8: [buf16.len * 3]u8 = undefined;
    const len8 = std.unicode.utf16LeToUtf8(&buf8, buf16[0..n]) catch return;
    self.core_surface.preeditCallback(if (len8 == 0) null else buf8[0..len8]) catch |err| {
        log.warn("preeditCallback failed err={}", .{err});
    };
}

/// Send text from WM_CHAR or an IME commit to the terminal.
///
/// The text goes through keyCallback (not textCallback, which is for
/// clipboard paste) with key=.unidentified, as GTK's imCommit does. Like a
/// typed key, it ends or continues a pending key sequence and honors an
/// `ignore` binding. In Win32 Input Mode the core leaves the text unencoded
/// and the apprt writes it as input records, one per UTF-16 code unit, so
/// that ConPTY can reconstruct codepoints above U+FFFF.
///
/// Returns false when the caller must not use the pane any more, as for a
/// null from deliverKeyEvent: the text closed or freed it.
fn sendText(self: *Surface, utf16: []const u16) bool {
    // UTF-8 takes at most 3 bytes per UTF-16 code unit. The stack buffer
    // covers long CJK phrases.
    var stack_buf: [256]u8 = undefined;
    const alloc = self.app.core_app.alloc;
    const heap_buf: ?[]u8 = if (utf16.len * 3 > stack_buf.len)
        alloc.alloc(u8, utf16.len * 3) catch |err| {
            log.warn("text buffer allocation error: {}", .{err});
            return true;
        }
    else
        null;
    defer if (heap_buf) |buf| alloc.free(buf);
    if (self.accessibility.load(.acquire)) |accessibility| accessibility.typed(utf16);
    const utf8_buf = heap_buf orelse &stack_buf;
    const len = std.unicode.utf16LeToUtf8(utf8_buf, utf16) catch |err| {
        log.warn("text utf16→utf8 error: {}", .{err});
        return true;
    };
    if (len == 0) return true;

    // Read once: the core encodes the text for this reading, and the
    // records are held below for it (see deliverKeyEvent).
    const win32_input = self.isWin32InputMode();
    self.settleKeySequence(w32);
    const effect = self.deliverKeyEvent(.{
        .action = .press,
        .key = .unidentified,
        .mods = .{},
        .consumed_mods = .{},
        .composing = false,
        .utf8 = utf8_buf[0..len],
    }, win32_input) orelse return false;
    // A closing binding ended the key event in the core. deliverKeyEvent
    // found the pane, so it is still there.
    if (effect == .closed) return true;
    self.settleKeySequence(w32);
    switch (effect) {
        .unencoded => for (utf16) |unit| self.sendWin32CharEvent(unit),
        // The core wrote the text, a binding consumed it, or it started or
        // continued a key sequence. Outside Win32 Input Mode the core holds
        // its own encoding in the sequence; in it, hold the records there.
        .consumed => if (self.core_surface.keySequencePending() and win32_input) {
            self.holding_key_sequence_input = true;
            defer self.holding_key_sequence_input = false;
            for (utf16) |unit| self.sendWin32CharEvent(unit);
        },
        // A binding dropped the text, or it encodes to nothing.
        .ignored, .closed => {},
    }
    return true;
}

/// Position the IME candidate/composition window near the terminal cursor.
fn positionImeWindow(self: *Surface, comptime native: type) void {
    const hwnd = self.hwnd orelse return;
    const himc = native.ImmGetContext(hwnd) orelse return;
    defer _ = native.ImmReleaseContext(hwnd, himc);

    // Use the core surface's imePoint() which calculates the cursor
    // position in pixels from the terminal grid, accounting for padding
    // and content scale.
    var pos = w32.POINT{ .x = 0, .y = 0 };
    if (self.core_surface_ready) {
        const ime_pos = self.core_surface.imePoint();
        pos.x = @intFromFloat(ime_pos.x);
        pos.y = @intFromFloat(ime_pos.y);
    }

    const cf = w32.COMPOSITIONFORM{
        .dwStyle = w32.CFS_POINT,
        .ptCurrentPos = pos,
        .rcArea = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 },
    };
    _ = native.ImmSetCompositionWindow(himc, &cf);
}

// -----------------------------------------------------------------------
// Win32 Input Mode (mode 9001)
// -----------------------------------------------------------------------

/// Check if Win32 Input Mode is active. This mode is requested by ConPTY
/// via \x1b[?9001h and causes key events to be sent as
/// \x1b[Vk;Sc;Uc;Kd;Cs;Rc_ sequences.
pub fn isWin32InputMode(self: *Surface) bool {
    self.core_surface.renderer_state.mutex.lockUncancelable(global.io());
    defer self.core_surface.renderer_state.mutex.unlock(global.io());
    return self.core_surface.io.terminal.modes.get(.win32_input);
}

/// Account for the Win32 Input Mode records held in the core's key sequence
/// once the core has written or discarded them. A sequence can end in any
/// keyCallback, for a key or for text, and outside one (a config reload
/// drops it), so this runs before and after each keyCallback.
fn settleKeySequence(self: *Surface, comptime native: type) void {
    const flushes = self.core_surface.keySequenceFlushes();
    if (flushes != self.key_sequence_flushes) {
        // The program received every held record. A dead key among them
        // still applies to the next key.
        self.key_sequence_flushes = flushes;
        self.program_keys.setUnion(self.key_sequence_keys);
        self.program_keys.setIntersection(self.key_sequence_released.complement());
    } else if (self.core_surface.keySequencePending()) {
        return;
    } else if (self.dead_key_held and self.dead_key_pending) {
        // The program never received the dead key that a held key typed.
        // Drain it with a plain space, whatever modifiers are down.
        self.dead_key_pending = false;
        const no_keys: [256]u8 = @splat(0);
        drainDeadKey(native, &no_keys);
    }
    self.key_sequence_keys = .empty;
    self.key_sequence_released = .empty;
    self.dead_key_held = false;
}

const Win32KeyRoute = enum { write, hold, drop };

/// A key's latest Win32 Input Mode key-down (see held_keys).
const HeldKey = struct { vk: u8 = 0, scancode: u8 = 0, extended: bool = false };

/// Write the key-ups of the Win32 Input Mode keys still held when the pane
/// loses the keyboard focus. Their real key-ups go to the window that has
/// the focus then, so the program would see them held. The key-up of a key
/// held in a pending key sequence is held there with its key-down. A real
/// key-up that still arrives here later is dropped (see routeWin32InputKey).
///
/// Windows reports the keys down until WM_KILLFOCUS returns, so the
/// modifier state in each record follows the keys released so far rather
/// than GetKeyState: other keys first, then the modifier keys.
fn releaseHeldKeys(self: *Surface, comptime native: type) void {
    // A key that the input event writes after this goes to the program
    // after its key-up went to the window with the focus.
    if (self.input_event_depth > 0) self.focus_lost_in_input_event = true;
    const program = self.program_keys;
    self.program_keys = .empty;
    // Outside Win32 Input Mode the program reads no input records.
    if (!self.isWin32InputMode()) return;

    // The keys whose key-down a pending sequence holds and whose key-up it
    // does not. During a binding's actions, after the core cleared the
    // sequence set and before it wrote or dropped the sequence, nothing more
    // can be held, and a held key's key-up is lost if the sequence is
    // written. A binding that consumes its sequence drops it.
    var held: @TypeOf(self.key_sequence_keys) = .empty;
    if (self.core_surface.keySequencePending()) {
        held = self.key_sequence_keys;
        held.setIntersection(self.key_sequence_released.complement());
        self.key_sequence_released.setUnion(held);
    }

    var keys = program;
    keys.setUnion(held);
    const modifier_vks = [_]u8{
        w32.VK_LSHIFT, w32.VK_RSHIFT, w32.VK_LCONTROL, w32.VK_RCONTROL,
        w32.VK_LMENU,  w32.VK_RMENU,  w32.VK_LWIN,     w32.VK_RWIN,
    };
    var modifiers: @TypeOf(keys) = .empty;
    for (modifier_vks) |vk| modifiers.set(vk);
    var others = keys;
    others.setIntersection(modifiers.complement());
    var held_modifiers = keys;
    held_modifiers.setIntersection(modifiers);

    // Lock keys report their toggle state, which focus does not change.
    var locks: u32 = 0;
    if (native.GetKeyState(@as(i32, w32.VK_CAPITAL)) & 1 != 0) locks |= 0x0080; // CAPSLOCK_ON
    if (native.GetKeyState(@as(i32, w32.VK_NUMLOCK)) & 1 != 0) locks |= 0x0020; // NUMLOCK_ON
    if (native.GetKeyState(@as(i32, w32.VK_SCROLL)) & 1 != 0) locks |= 0x0040; // SCROLLLOCK_ON

    inline for (.{ others, held_modifiers }) |group| {
        var it = group.iterator(.{});
        while (it.next()) |index| {
            keys.unset(index);
            var cs = locks;
            if (keys.isSet(w32.VK_LSHIFT) or keys.isSet(w32.VK_RSHIFT)) cs |= 0x0010; // SHIFT_PRESSED
            if (keys.isSet(w32.VK_LCONTROL)) cs |= 0x0008; // LEFT_CTRL_PRESSED
            if (keys.isSet(w32.VK_RCONTROL)) cs |= 0x0004; // RIGHT_CTRL_PRESSED
            if (keys.isSet(w32.VK_LMENU)) cs |= 0x0002; // LEFT_ALT_PRESSED
            if (keys.isSet(w32.VK_RMENU)) cs |= 0x0001; // RIGHT_ALT_PRESSED
            const key = self.held_keys[index];
            if (key.extended) cs |= 0x0100; // ENHANCED_KEY
            self.holding_key_sequence_input = !program.isSet(index);
            defer self.holding_key_sequence_input = false;
            self.writeWin32InputSequence(key.vk, key.scancode, 0, 0, cs, 1);
        }
    }
}

/// The index of a key in program_keys and key_sequence_keys: its virtual
/// key, except that the generic Shift, Ctrl and Alt keys are told apart by
/// side, since both keys of a pair can be held at once.
fn win32InputKeyIndex(vk: u16, key: input.Key) u16 {
    return switch (key) {
        .shift_left => w32.VK_LSHIFT,
        .shift_right => w32.VK_RSHIFT,
        .control_left => w32.VK_LCONTROL,
        .control_right => w32.VK_RCONTROL,
        .alt_left => w32.VK_LMENU,
        .alt_right => w32.VK_RMENU,
        else => vk,
    };
}

/// Where a Win32 Input Mode key event goes, given the effect keyCallback
/// returned for it (never `.closed`), after settleKeySequence. `vk` is the
/// key's index (see win32InputKeyIndex).
///
/// A key-down the core left unencoded is written. One that started or
/// continued a key sequence is held in the core's pending sequence, which
/// writes it only if no binding consumes the sequence, and so are its
/// repeats while the sequence is pending. A binding consumed or dropped any
/// other key-down.
///
/// A key-up goes where its key-down went: it is held after a held key-down,
/// written once the program has the key-down, and dropped otherwise, so the
/// program never sees a key released that it never saw pressed. The core's
/// effect for a key-up does not matter.
fn routeWin32InputKey(
    self: *Surface,
    vk: u16,
    action: input.Action,
    effect: CoreSurface.InputEffect,
) Win32KeyRoute {
    if (vk >= @TypeOf(self.program_keys).bit_length) {
        return if (effect == .unencoded) .write else .drop;
    }
    const pending = self.core_surface.keySequencePending();
    switch (action) {
        .press, .repeat => {
            // A key whose press a pending sequence holds, such as the
            // modifier key that started it, goes on repeating while the
            // sequence waits for its next key. Hold the repeats with it.
            if (action == .repeat and pending and self.key_sequence_keys.isSet(vk) and
                !self.key_sequence_released.isSet(vk)) return .hold;
            // A repeat continues a press the program may have seen.
            if (action == .press) self.program_keys.unset(vk);
            if (effect == .unencoded) {
                self.program_keys.set(vk);
                return .write;
            }
            // Holding a key the program has seen pressed would leave its
            // key-up to the fate of the sequence.
            if (effect != .consumed or !pending or self.program_keys.isSet(vk)) return .drop;
            self.key_sequence_keys.set(vk);
            self.key_sequence_released.unset(vk);
            return .hold;
        },
        .release => {
            if (pending and self.key_sequence_keys.isSet(vk)) {
                if (self.key_sequence_released.isSet(vk)) return .drop;
                self.key_sequence_released.set(vk);
                return .hold;
            }
            if (!self.program_keys.isSet(vk)) return .drop;
            self.program_keys.unset(vk);
            return .write;
        },
    }
}

/// Encode and send a key event in Win32 Input Mode format.
/// Format: \x1b[Vk;Sc;Uc;Kd;Cs;Rc_
fn sendWin32InputEventWithNative(
    self: *Surface,
    vk: u16,
    lparam: isize,
    action: input.Action,
    comptime native: type,
) void {
    const scancode: u16 = @intCast((lparam >> 16) & 0xFF);
    const extended = (lparam & (1 << 24)) != 0;
    const repeat_count: u16 = @intCast(lparam & 0xFFFF);
    const key_down: u1 = if (action == .press or action == .repeat) 1 else 0;

    // Build the Win32 dwControlKeyState bitmask.
    var ctrl_state: u32 = 0;
    if (native.GetKeyState(@as(i32, w32.VK_RSHIFT)) < 0 or
        native.GetKeyState(@as(i32, w32.VK_LSHIFT)) < 0 or
        native.GetKeyState(@as(i32, w32.VK_SHIFT)) < 0)
        ctrl_state |= 0x0010; // SHIFT_PRESSED
    if (native.GetKeyState(@as(i32, w32.VK_LCONTROL)) < 0)
        ctrl_state |= 0x0008; // LEFT_CTRL_PRESSED
    if (native.GetKeyState(@as(i32, w32.VK_RCONTROL)) < 0)
        ctrl_state |= 0x0004; // RIGHT_CTRL_PRESSED
    if (native.GetKeyState(@as(i32, w32.VK_LMENU)) < 0)
        ctrl_state |= 0x0002; // LEFT_ALT_PRESSED
    if (native.GetKeyState(@as(i32, w32.VK_RMENU)) < 0)
        ctrl_state |= 0x0001; // RIGHT_ALT_PRESSED
    if (native.GetKeyState(@as(i32, w32.VK_CAPITAL)) & 1 != 0)
        ctrl_state |= 0x0080; // CAPSLOCK_ON
    if (native.GetKeyState(@as(i32, w32.VK_NUMLOCK)) & 1 != 0)
        ctrl_state |= 0x0020; // NUMLOCK_ON
    if (native.GetKeyState(@as(i32, w32.VK_SCROLL)) & 1 != 0)
        ctrl_state |= 0x0040; // SCROLLLOCK_ON
    if (extended)
        ctrl_state |= 0x0100; // ENHANCED_KEY

    // Only key-downs consume the thread's dead-key state. Modifier-only
    // keys cannot produce text, and releases must stay one physical event.
    var keyboard_state: [256]u8 = undefined;
    if (key_down == 0 or isModifierVk(vk) or
        native.GetKeyboardState(&keyboard_state) == 0)
    {
        self.writeWin32InputSequence(vk, scancode, 0, key_down, ctrl_state, repeat_count);
        return;
    }

    // A key press that types text hides the mouse (mouse-hide-while-typing).
    // keyCallback does that only for a key event with text, but in this mode
    // only the translation below knows the text, so apply its rule here: not
    // for a repeat, and not for a key that a pending key sequence holds,
    // which keyCallback consumed.
    const typing = action == .press and (lparam & (1 << 30)) == 0 and
        !self.holding_key_sequence_input;

    var remaining = @max(repeat_count, 1);
    while (remaining > 0) {
        var utf16_buf: [4]u16 = @splat(0);
        const was_dead_key = self.dead_key_pending;
        const result = native.ToUnicode(
            @intCast(vk),
            @intCast(scancode),
            &keyboard_state,
            &utf16_buf,
            utf16_buf.len,
            0,
        );
        self.recordKeyTranslation(result);
        const text = utf16_buf[0..if (result > 0)
            @min(@as(usize, @intCast(result)), utf16_buf.len)
        else
            0];
        // As outside this mode (see handleKeyEventWithNative), a control
        // character such as Enter's is not text.
        if (typing and text.len > 0 and text[0] >= 0x20) self.core_surface.hideMouseWhileTyping();

        // Preserve the compact ordinary-key path. Once a dead key is
        // consumed, translate again for the remaining repeats: '~' then
        // three 'a' presses is "\u{e3}aa", not three composed characters.
        if (result == 0 or (text.len == 1 and !was_dead_key)) {
            self.writeWin32InputSequence(vk, scancode, if (text.len == 1) text[0] else 0, 1, ctrl_state, remaining);
            return;
        }

        self.writeWin32TranslatedKey(vk, scancode, ctrl_state, text);
        remaining -= 1;
    }
}

/// Record what ToUnicode returned for a key-down. Both keyboard encoders
/// call this.
fn recordKeyTranslation(self: *Surface, result: i32) void {
    // A key with no translation (for example F1) leaves a dead key pending.
    if (result != 0) {
        self.dead_key_pending = result < 0;
        self.dead_key_held = result < 0 and self.holding_key_sequence_input;
    }
}

/// ToUnicode flag (Windows 10 1607 and later): translate without changing
/// the keyboard state, such as a pending dead key.
const to_unicode_keep_state: u32 = 1 << 2;

/// Note the text of a Win32 Input Mode key-down before keyCallback, so that
/// handleCharEvent drops its WM_CHAR copies whatever happens to the key (see
/// key_text). The keyboard state is left alone: a key that reaches the
/// program is translated when it is written, and a key that a binding
/// consumed or dropped leaves a dead key for the next key. Outside this mode
/// the key has used up the dead key already (see handleKeyEventWithNative).
fn expectKeyText(self: *Surface, vk: u16, lparam: isize, comptime native: type) void {
    var keyboard_state: [256]u8 = undefined;
    if (native.GetKeyboardState(&keyboard_state) == 0) return;
    const scancode: u32 = @intCast((lparam >> 16) & 0xFF);
    var utf16_buf: [4]u16 = undefined;
    const result = native.ToUnicode(
        @intCast(vk),
        scancode,
        &keyboard_state,
        &utf16_buf,
        utf16_buf.len,
        to_unicode_keep_state,
    );
    if (result > 0) self.setKeyText(utf16_buf[0..@min(@as(usize, @intCast(result)), utf16_buf.len)]);
}

/// Note the text that ToUnicode produced for a key-down. TranslateMessage
/// posts one WM_CHAR per UTF-16 unit for exactly the keys that translate to
/// text, control characters such as Enter and Tab included.
fn setKeyText(self: *Surface, text: []const u16) void {
    if (self.accessibility.load(.acquire)) |accessibility| accessibility.typed(text);
    const len = @min(text.len, self.key_text.len);
    @memcpy(self.key_text[0..len], text[0..len]);
    self.key_text_units = @intCast(len);
    self.key_text_copies = 0;
}

/// Whether a WM_CHAR repeats the next unit of the last key-down's text (see
/// key_text). A loop posts the copies when it translates the key, before any
/// text that arrives later, so other text means that no copies follow.
fn dropKeyTextCopy(self: *Surface, unit: u16) bool {
    if (self.key_text_copies >= self.key_text_units) return false;
    if (self.key_text[self.key_text_copies] != unit) {
        self.key_text_units = 0;
        return false;
    }
    self.key_text_copies += 1;
    return true;
}

/// A physical key can produce a spacing dead character plus text, a ligature,
/// or a surrogate pair. Preserve the text without replaying the physical VK
/// or its modifiers for every UTF-16 unit. Only the final scalar carries the
/// real key-down. All other units are synthetic text, like committed IME input.
fn writeWin32TranslatedKey(self: *Surface, vk: u16, sc: u16, cs: u32, text: []const u16) void {
    if (text.len == 0) {
        self.writeWin32InputSequence(vk, sc, 0, 1, cs, 1);
        return;
    }
    const physical_idx = if (text.len >= 2 and
        text[text.len - 1] >= 0xDC00 and text[text.len - 1] <= 0xDFFF and
        text[text.len - 2] >= 0xD800 and text[text.len - 2] <= 0xDBFF)
        text.len - 2
    else
        text.len - 1;
    for (text, 0..) |char, i| {
        if (i == physical_idx) {
            self.writeWin32InputSequence(vk, sc, char, 1, cs, 1);
        } else {
            self.sendWin32CharEvent(char);
        }
    }
}

/// Send a UTF-16 code unit from an IME commit or keyboard translation as
/// a synthetic key press and release with no physical key or scan code.
pub fn sendWin32CharEvent(self: *Surface, char_code: u16) void {
    // Key-down event with the Unicode character
    self.writeWin32InputSequence(0, 0, char_code, 1, 0, 1);
    // Key-up event
    self.writeWin32InputSequence(0, 0, char_code, 0, 0, 1);
}

/// Format and write a Win32 input sequence directly to the PTY,
/// bypassing keyCallback to avoid side effects (selection clearing,
/// modifier tracking, cursor hiding, etc.).
/// Format: \x1b[Vk;Sc;Uc;Kd;Cs;Rc_
fn writeWin32InputSequence(
    self: *Surface,
    vk: u16,
    sc: u16,
    uc: u16,
    kd: u1,
    cs: u32,
    rc: u16,
) void {
    // Keyboard input and IME commits share this emitter.
    // These writes bypass the core's queueIo filter, so apply its read-only
    // policy here while allowing keybindings to run before emission.
    if (self.core_surface.readonly) return;

    var buf: [64]u8 = undefined;
    const seq = std.mem.print(&buf, "\x1b[{};{};{};{};{};{}_", .{
        vk, sc, uc, kd, cs, rc,
    }) catch return;

    // A key of a pending key sequence reaches the PTY only if the core
    // writes the sequence (see routeWin32InputKey).
    if (self.holding_key_sequence_input) {
        self.core_surface.queueKeySequenceInput(seq) catch |err| {
            log.err("failed to hold key sequence input err={}", .{err});
        };
        return;
    }

    // Write directly to the PTY via the IO queue.
    const msg = termio.Message.writeReq(
        self.app.core_app.alloc,
        seq,
    ) catch return;
    self.core_surface.io.queueMessage(msg, .unlocked);

    // These native PTY writes bypass keyCallback's scroll-to-bottom handling.
    if (kd == 1 and !isModifierVk(vk)) self.core_surface.scrollToBottomOnKeystroke();
}

test "Win32 Input Mode preserves translated text without replaying physical keys" {
    const testing = std.testing;
    const Translation = struct { result: i32, text: []const u16 };
    const Native = struct {
        var translations: []const Translation = &.{};
        var index: usize = 0;
        var controls: u32 = 0;
        var keyboard_available = true;
        var expected_scancode: u32 = 53;

        fn GetKeyboardState(keys: *[256]u8) i32 {
            @memset(keys, 0);
            return if (keyboard_available) 1 else 0;
        }

        fn GetKeyState(vk: i32) i16 {
            const flag: u32 = switch (vk) {
                w32.VK_RSHIFT => 0x10,
                w32.VK_LCONTROL => 0x08,
                w32.VK_RCONTROL => 0x04,
                w32.VK_LMENU => 0x02,
                w32.VK_RMENU => 0x01,
                w32.VK_CAPITAL => return if (controls & 0x80 != 0) 1 else 0,
                w32.VK_NUMLOCK => return if (controls & 0x20 != 0) 1 else 0,
                w32.VK_SCROLL => return if (controls & 0x40 != 0) 1 else 0,
                else => 0,
            };
            return if (controls & flag != 0) std.math.minInt(i16) else 0;
        }

        fn ToUnicode(_: u32, sc: u32, _: *const [256]u8, text: [*]u16, capacity: i32, flags: u32) i32 {
            // Extended-key state belongs in Cs, never in the scancode.
            std.debug.assert(sc == expected_scancode);
            std.debug.assert(capacity == 4 and flags == 0);
            const next = translations[index];
            index += 1;
            const len = @min(next.text.len, @as(usize, @intCast(capacity)));
            @memcpy(text[0..len], next.text[0..len]);
            return next.result;
        }

        fn expect(surface: *Surface, packets: []const []const u8) !void {
            for (packets) |packet| {
                const msg = surface.core_surface.io.mailbox.spsc.queue.pop(global.io()) orelse return error.ExpectedInput;
                defer msg.deinit();
                switch (msg) {
                    .write_small => |write| try std.testing.expectEqualStrings(packet, write.data[0..write.len]),
                    else => return error.UnexpectedInput,
                }
            }
            try std.testing.expect(surface.core_surface.io.mailbox.spsc.queue.pop(global.io()) == null);
            try std.testing.expectEqual(translations.len, index);
        }
    };
    var core_app: @import("../../App.zig") = undefined;
    core_app.alloc = testing.allocator;
    var app: App = undefined;
    app.core_app = &core_app;
    const surface = try testing.allocator.create(Surface);
    defer testing.allocator.destroy(surface);
    surface.* = .{ .app = &app };
    surface.core_surface.readonly = false;
    surface.core_surface.config.scroll_to_bottom = .{ .keystroke = false };
    surface.core_surface.config.mouse_hide_while_typing = false;
    surface.core_surface.io.mailbox = try termio.Mailbox.initSPSC(testing.allocator);
    defer surface.core_surface.io.mailbox.deinit(testing.allocator);
    const single: isize = (53 << 16) | 1;

    // The first translation contains the spacing dead key. Only '/' carries
    // the real VK and modifiers, and only that character repeats thereafter.
    surface.recordKeyTranslation(-1);
    Native.controls = 0xFF;
    Native.translations = &.{ .{ .result = 2, .text = &.{ '~', '/' } }, .{ .result = 1, .text = &.{'/'} } };
    Native.index = 0;
    surface.sendWin32InputEventWithNative(w32.VK_OEM_2, (1 << 24) | (53 << 16) | 3, .repeat, Native);
    surface.sendWin32InputEventWithNative(w32.VK_OEM_2, (1 << 24) | single, .release, Native);
    try Native.expect(surface, &.{
        "\x1b[0;0;126;1;0;1_",     "\x1b[0;0;126;0;0;1_",
        "\x1b[191;53;47;1;511;1_", "\x1b[191;53;47;1;511;2_",
        "\x1b[191;53;0;0;511;1_",
    });
    try testing.expect(!surface.dead_key_pending);

    Native.controls = 0;
    Native.translations = &.{ .{ .result = 1, .text = &.{0xE3} }, .{ .result = 1, .text = &.{'a'} } };
    Native.index = 0;
    surface.recordKeyTranslation(-1);
    surface.sendWin32InputEventWithNative('A', (53 << 16) | 3, .repeat, Native);
    try Native.expect(surface, &.{ "\x1b[65;53;227;1;0;1_", "\x1b[65;53;97;1;0;2_" });

    // Surrogate repeats must remain high/low/high/low. Rc=2 on each unit
    // would instead reconstruct high/high/low/low in the console input queue.
    Native.translations = &.{ .{ .result = 2, .text = &.{ 0xD83D, 0xDE00 } }, .{ .result = 2, .text = &.{ 0xD83D, 0xDE00 } } };
    Native.index = 0;
    surface.sendWin32InputEventWithNative('A', (53 << 16) | 2, .repeat, Native);
    try Native.expect(surface, &.{
        "\x1b[65;53;55357;1;0;1_", "\x1b[0;0;56832;1;0;1_", "\x1b[0;0;56832;0;0;1_",
        "\x1b[65;53;55357;1;0;1_", "\x1b[0;0;56832;1;0;1_", "\x1b[0;0;56832;0;0;1_",
    });

    // Ligatures repeat the entire string, not each character independently.
    Native.translations = &.{ .{ .result = 2, .text = &.{ 'f', 'i' } }, .{ .result = 2, .text = &.{ 'f', 'i' } } };
    Native.index = 0;
    surface.sendWin32InputEventWithNative('A', (53 << 16) | 2, .repeat, Native);
    try Native.expect(surface, &.{
        "\x1b[0;0;102;1;0;1_", "\x1b[0;0;102;0;0;1_", "\x1b[65;53;105;1;0;1_",
        "\x1b[0;0;102;1;0;1_", "\x1b[0;0;102;0;0;1_", "\x1b[65;53;105;1;0;1_",
    });

    // Only the documented returned length is valid; trailing units are ignored.
    Native.translations = &.{.{ .result = 1, .text = &.{ 'x', 'y', 'z', '!' } }};
    Native.index = 0;
    surface.sendWin32InputEventWithNative('X', single, .press, Native);
    try Native.expect(surface, &.{"\x1b[88;53;120;1;0;1_"});

    // Even an invalid native count must never index outside the supplied
    // buffer. Exercise every valid unit, with one real physical key action.
    Native.translations = &.{.{ .result = 99, .text = &.{ 'w', 'x', 'y', 'z' } }};
    Native.index = 0;
    surface.sendWin32InputEventWithNative('Z', single, .press, Native);
    try Native.expect(surface, &.{
        "\x1b[0;0;119;1;0;1_",   "\x1b[0;0;119;0;0;1_",
        "\x1b[0;0;120;1;0;1_",   "\x1b[0;0;120;0;0;1_",
        "\x1b[0;0;121;1;0;1_",   "\x1b[0;0;121;0;0;1_",
        "\x1b[90;53;122;1;0;1_",
    });

    // Coalesced repetitions of the dead key itself need separate translation
    // too: later repeats can emit text and leave a new dead key pending.
    Native.translations = &.{
        .{ .result = -1, .text = &.{'~'} },
        .{ .result = 1, .text = &.{'~'} },
        .{ .result = -1, .text = &.{'~'} },
    };
    Native.index = 0;
    surface.sendWin32InputEventWithNative(w32.VK_OEM_3, (53 << 16) | 3, .repeat, Native);
    try Native.expect(surface, &.{ "\x1b[192;53;0;1;0;1_", "\x1b[192;53;126;1;0;1_", "\x1b[192;53;0;1;0;1_" });
    try testing.expect(surface.dead_key_pending);

    // No-text keys, modifiers, and releases do not consume the pending state.
    Native.translations = &.{.{ .result = 0, .text = &.{} }};
    Native.index = 0;
    surface.sendWin32InputEventWithNative(w32.VK_F1, (53 << 16) | 2, .repeat, Native);
    surface.sendWin32InputEventWithNative(w32.VK_SHIFT, single, .press, Native);
    surface.sendWin32InputEventWithNative(w32.VK_SHIFT, single, .release, Native);
    surface.sendWin32InputEventWithNative(w32.VK_F1, single, .release, Native);
    try Native.expect(surface, &.{ "\x1b[112;53;0;1;0;2_", "\x1b[16;53;0;1;0;1_", "\x1b[16;53;0;0;0;1_", "\x1b[112;53;0;0;0;1_" });
    try testing.expect(surface.dead_key_pending);

    Native.keyboard_available = false;
    Native.translations = &.{};
    Native.index = 0;
    surface.sendWin32InputEventWithNative('A', single, .press, Native);
    try Native.expect(surface, &.{"\x1b[65;53;0;1;0;1_"});
    try testing.expect(surface.dead_key_pending);
    Native.keyboard_available = true;

    // Both ordinary VT and Win32-input paths report their ToUnicode results
    // through the same state latch, so a protocol switch cannot stale it.
    surface.recordKeyTranslation(1);
    try testing.expect(!surface.dead_key_pending);
    surface.recordKeyTranslation(-1);
    surface.recordKeyTranslation(0);
    try testing.expect(surface.dead_key_pending);

    // Focus loss clears both our latch and the thread's native buffer. The
    // fake native boundary makes this independent of the active keyboard layout.
    surface.high_surrogate = 0xD83D;
    Native.expected_scancode = 0x39;
    Native.translations = &.{ .{ .result = 0, .text = &.{} }, .{ .result = 0, .text = &.{} } };
    Native.index = 0;
    surface.clearPendingKeyboardText(Native);
    try Native.expect(surface, &.{});
    try testing.expect(!surface.dead_key_pending);
    try testing.expectEqual(@as(u16, 0), surface.high_surrogate);

    surface.core_surface.readonly = true;
    Native.expected_scancode = 53;
    Native.translations = &.{.{ .result = 2, .text = &.{ '~', '/' } }};
    Native.index = 0;
    surface.sendWin32InputEventWithNative(w32.VK_OEM_2, single, .press, Native);
    try Native.expect(surface, &.{});
}

pub fn invalidatePresentedFrame(self: *Surface) void {
    self.presented_size.store(0, .release);
}

/// Called on the UI thread after laying out a hidden tab.
pub fn hasPresentedFrame(self: *const Surface) bool {
    const hwnd = self.hwnd orelse return false;
    var rect: w32.RECT = undefined;
    if (w32.GetClientRect(hwnd, &rect) == 0 or
        rect.right <= rect.left or rect.bottom <= rect.top) return false;
    // GPU targets span the HWND client; the grid can reserve a scrollbar gutter.
    const extent = (@as(u64, @intCast(rect.right - rect.left)) << 32) |
        @as(u32, @intCast(rect.bottom - rect.top));
    return self.presented_size.load(.acquire) == extent;
}

/// Publish only an actual successful present, not a skipped draw attempt.
pub fn signalFrameDrawn(self: *Surface, width: u32, height: u32) void {
    self.presented_size.store((@as(u64, width) << 32) | height, .release);
    if (self.frame_event) |event| {
        _ = w32.SetEvent(event);
    }
    if (self.accessibility.load(.acquire)) |accessibility|
        accessibility.frameDrawn(.init(self.core_surface.renderer.size));
}

/// Handle WM_SETFOCUS / WM_KILLFOCUS.
fn withdrawDesktopNotifications(self: *Surface) void {
    if (!self.has_desktop_notifications) return;
    self.has_desktop_notifications = false;
    self.app.clearDesktopNotifications(self.core_surface.id);
}

pub fn handleFocus(self: *Surface, focused: bool) void {
    if (self.accessibility.load(.acquire)) |accessibility| accessibility.setFocused(focused);
    if (!self.core_surface_ready) return;
    if (focused) {
        self.clearBell();
        self.withdrawDesktopNotifications();
    }
    // Drop any buffered high surrogate and pending dead key on focus loss —
    // otherwise they would combine with the next character when focus returns.
    if (!focused) {
        self.clearPendingKeyboardText(w32);
        // The key-ups of the keys still held go to the window that gets the
        // focus. The core releases its own pressed key in focusCallback.
        self.releaseHeldKeys(w32);
        // Composition messages follow keyboard focus, so a split losing
        // focus mid-composition never gets its own WM_IME_ENDCOMPOSITION.
        // Cancel the composition and clear its inline preedit now.
        if (self.ime_composing) {
            self.ime_composing = false;
            if (self.hwnd) |hwnd| {
                if (w32.ImmGetContext(hwnd)) |himc| {
                    defer _ = w32.ImmReleaseContext(hwnd, himc);
                    _ = w32.ImmNotifyIME(himc, w32.NI_COMPOSITIONSTR, w32.CPS_CANCEL, 0);
                }
            }
            self.core_surface.preeditCallback(null) catch {};
        }
    }
    self.core_surface.focusCallback(focused) catch |err| {
        log.err("focus callback error: {}", .{err});
    };
}

fn clearPendingKeyboardText(self: *Surface, comptime native: type) void {
    // Clear local state before any following IME cancellation can dispatch
    // more messages, and drain native state before focus moves elsewhere.
    self.high_surrogate = 0;
    self.dead_key_pending = false;
    var keys: [256]u8 = undefined;
    if (native.GetKeyboardState(&keys) != 0) drainDeadKey(native, &keys);
}

/// Complete any dead key pending in this thread's keyboard state with a
/// space press and discard the result.
fn drainDeadKey(comptime native: type, keys: *const [256]u8) void {
    var buf: [4]u16 = undefined;
    // 0x39 is the standard scancode for VK_SPACE on all layouts.
    _ = native.ToUnicode(@intCast(w32.VK_SPACE), 0x39, keys, &buf, buf.len, 0);
    _ = native.ToUnicode(@intCast(w32.VK_SPACE), 0x39, keys, &buf, buf.len, 0);
}

/// Get the current keyboard modifier state from Win32.
fn getModifiers(comptime native: type) input.Mods {
    var mods: input.Mods = .{};

    // GetKeyState returns a value where the high bit indicates the key
    // is currently down.
    if (native.GetKeyState(@as(i32, w32.VK_SHIFT)) < 0) {
        mods.shift = true;
        // Determine which shift key is pressed
        if (native.GetKeyState(@as(i32, w32.VK_RSHIFT)) < 0) {
            mods.sides.shift = .right;
        }
    }
    if (native.GetKeyState(@as(i32, w32.VK_CONTROL)) < 0) {
        mods.ctrl = true;
        if (native.GetKeyState(@as(i32, w32.VK_RCONTROL)) < 0) {
            mods.sides.ctrl = .right;
        }
    }
    if (native.GetKeyState(@as(i32, w32.VK_MENU)) < 0) {
        mods.alt = true;
        if (native.GetKeyState(@as(i32, w32.VK_RMENU)) < 0) {
            mods.sides.alt = .right;
        }
    }

    // Check super (Windows key)
    if (native.GetKeyState(@as(i32, w32.VK_LWIN)) < 0 or
        native.GetKeyState(@as(i32, w32.VK_RWIN)) < 0)
    {
        mods.super = true;
        if (native.GetKeyState(@as(i32, w32.VK_RWIN)) < 0) {
            mods.sides.super = .right;
        }
    }

    // Lock keys (low bit indicates toggle state)
    if (native.GetKeyState(@as(i32, w32.VK_CAPITAL)) & 1 != 0) {
        mods.caps_lock = true;
    }
    if (native.GetKeyState(@as(i32, w32.VK_NUMLOCK)) & 1 != 0) {
        mods.num_lock = true;
    }

    return mods;
}

/// True for VKs that on their own never produce a character (Shift, Ctrl,
/// Alt, Win, lock keys). Calling ToUnicode for these is wasted at best and
/// can perturb the kernel's per-thread keyboard state at worst (in
/// particular, ToUnicode buffers any pending dead key into kernel state
/// even when the result is unused).
fn isModifierVk(vk: u16) bool {
    return switch (vk) {
        w32.VK_SHIFT,
        w32.VK_LSHIFT,
        w32.VK_RSHIFT,
        w32.VK_CONTROL,
        w32.VK_LCONTROL,
        w32.VK_RCONTROL,
        w32.VK_MENU,
        w32.VK_LMENU,
        w32.VK_RMENU,
        w32.VK_LWIN,
        w32.VK_RWIN,
        w32.VK_CAPITAL,
        w32.VK_NUMLOCK,
        w32.VK_SCROLL,
        => true,
        else => false,
    };
}

/// Map a Win32 virtual key code to a Ghostty input.Key.
fn mapVirtualKey(vk: u16, scancode: u8, extended: bool) input.Key {
    return switch (vk) {
        // Letter keys (A-Z: 0x41-0x5A)
        0x41 => .key_a,
        0x42 => .key_b,
        0x43 => .key_c,
        0x44 => .key_d,
        0x45 => .key_e,
        0x46 => .key_f,
        0x47 => .key_g,
        0x48 => .key_h,
        0x49 => .key_i,
        0x4A => .key_j,
        0x4B => .key_k,
        0x4C => .key_l,
        0x4D => .key_m,
        0x4E => .key_n,
        0x4F => .key_o,
        0x50 => .key_p,
        0x51 => .key_q,
        0x52 => .key_r,
        0x53 => .key_s,
        0x54 => .key_t,
        0x55 => .key_u,
        0x56 => .key_v,
        0x57 => .key_w,
        0x58 => .key_x,
        0x59 => .key_y,
        0x5A => .key_z,

        // Number keys (0-9: 0x30-0x39)
        0x30 => .digit_0,
        0x31 => .digit_1,
        0x32 => .digit_2,
        0x33 => .digit_3,
        0x34 => .digit_4,
        0x35 => .digit_5,
        0x36 => .digit_6,
        0x37 => .digit_7,
        0x38 => .digit_8,
        0x39 => .digit_9,

        // Function keys
        w32.VK_F1 => .f1,
        w32.VK_F2 => .f2,
        w32.VK_F3 => .f3,
        w32.VK_F4 => .f4,
        w32.VK_F5 => .f5,
        w32.VK_F6 => .f6,
        w32.VK_F7 => .f7,
        w32.VK_F8 => .f8,
        w32.VK_F9 => .f9,
        w32.VK_F10 => .f10,
        w32.VK_F11 => .f11,
        w32.VK_F12 => .f12,
        w32.VK_F13 => .f13,
        w32.VK_F14 => .f14,
        w32.VK_F15 => .f15,
        w32.VK_F16 => .f16,
        w32.VK_F17 => .f17,
        w32.VK_F18 => .f18,
        w32.VK_F19 => .f19,
        w32.VK_F20 => .f20,
        w32.VK_F21 => .f21,
        w32.VK_F22 => .f22,
        w32.VK_F23 => .f23,
        w32.VK_F24 => .f24,

        // Navigation / editing keys
        w32.VK_RETURN => if (extended) .numpad_enter else .enter,
        w32.VK_BACK => .backspace,
        w32.VK_TAB => .tab,
        w32.VK_ESCAPE => .escape,
        w32.VK_SPACE => .space,
        w32.VK_PRIOR => .page_up,
        w32.VK_NEXT => .page_down,
        w32.VK_END => .end,
        w32.VK_HOME => .home,
        w32.VK_LEFT => .arrow_left,
        w32.VK_UP => .arrow_up,
        w32.VK_RIGHT => .arrow_right,
        w32.VK_DOWN => .arrow_down,
        w32.VK_INSERT => .insert,
        w32.VK_DELETE => .delete,

        // Modifier keys
        w32.VK_LSHIFT => .shift_left,
        w32.VK_RSHIFT => .shift_right,
        w32.VK_LCONTROL => .control_left,
        w32.VK_RCONTROL => .control_right,
        w32.VK_LMENU => .alt_left,
        w32.VK_RMENU => .alt_right,
        w32.VK_LWIN => .meta_left,
        w32.VK_RWIN => .meta_right,
        // Windows sets the extended-key flag for neither Shift key. Right
        // Shift has its own scan code on every layout.
        w32.VK_SHIFT => if (scancode == 0x36) .shift_right else .shift_left,
        w32.VK_CONTROL => if (extended) .control_right else .control_left,
        w32.VK_MENU => if (extended) .alt_right else .alt_left,

        // Lock keys
        w32.VK_CAPITAL => .caps_lock,
        w32.VK_NUMLOCK => .num_lock,
        w32.VK_SCROLL => .scroll_lock,

        // OEM keys (US keyboard layout)
        w32.VK_OEM_1 => .semicolon,
        w32.VK_OEM_PLUS => .equal,
        w32.VK_OEM_COMMA => .comma,
        w32.VK_OEM_MINUS => .minus,
        w32.VK_OEM_PERIOD => .period,
        w32.VK_OEM_2 => .slash,
        w32.VK_OEM_3 => .backquote,
        w32.VK_OEM_4 => .bracket_left,
        w32.VK_OEM_5 => .backslash,
        w32.VK_OEM_6 => .bracket_right,
        w32.VK_OEM_7 => .quote,

        // Numpad keys
        w32.VK_NUMPAD0 => .numpad_0,
        w32.VK_NUMPAD1 => .numpad_1,
        w32.VK_NUMPAD2 => .numpad_2,
        w32.VK_NUMPAD3 => .numpad_3,
        w32.VK_NUMPAD4 => .numpad_4,
        w32.VK_NUMPAD5 => .numpad_5,
        w32.VK_NUMPAD6 => .numpad_6,
        w32.VK_NUMPAD7 => .numpad_7,
        w32.VK_NUMPAD8 => .numpad_8,
        w32.VK_NUMPAD9 => .numpad_9,
        w32.VK_MULTIPLY => .numpad_multiply,
        w32.VK_ADD => .numpad_add,
        w32.VK_SEPARATOR => .numpad_separator,
        w32.VK_SUBTRACT => .numpad_subtract,
        w32.VK_DECIMAL => .numpad_decimal,
        w32.VK_DIVIDE => .numpad_divide,

        // Misc
        w32.VK_APPS => .context_menu,
        w32.VK_PAUSE => .pause,

        else => .unidentified,
    };
}

/// Return a pointer to the core terminal surface.
pub fn core(self: *Surface) *CoreSurface {
    return &self.core_surface;
}

/// Return a reference to the App for use by core code.
pub fn rtApp(self: *Surface) *App {
    return self.app;
}

test "Win32 modifier releases clear link hover without changing selection or input" {
    const testing = std.testing;
    const Native = struct {
        extern "user32" fn GetCursor() callconv(.winapi) ?w32.HCURSOR;

        // Hold the keyboard snapshot for this event independent of the desktop.
        var mods: input.Mods = .{};
        fn GetKeyState(vk: i32) i16 {
            const down = switch (vk) {
                w32.VK_SHIFT, w32.VK_LSHIFT => mods.shift,
                w32.VK_CONTROL, w32.VK_LCONTROL => mods.ctrl,
                else => false,
            };
            return if (down) std.math.minInt(i16) else 0;
        }

        fn GetKeyboardState(_: *[256]u8) i32 {
            unreachable; // Modifier releases do not translate text.
        }

        fn ToUnicode(_: u32, _: u32, _: *const [256]u8, _: [*]u16, _: i32, _: u32) i32 {
            unreachable;
        }
    };

    const saved_cursor = Native.GetCursor();
    defer _ = w32.SetCursor(saved_cursor);

    const Release = struct {
        vk: u16,
        scancode: u16,
        remaining: input.Mods,
        expected_input: []const u8,
    };
    const orders = [_][2]Release{
        .{
            .{ .vk = w32.VK_SHIFT, .scancode = 42, .remaining = .{ .ctrl = true }, .expected_input = "\x1b[16;42;0;0;8;1_" },
            .{ .vk = w32.VK_CONTROL, .scancode = 29, .remaining = .{}, .expected_input = "\x1b[17;29;0;0;0;1_" },
        },
        .{
            .{ .vk = w32.VK_CONTROL, .scancode = 29, .remaining = .{ .shift = true }, .expected_input = "\x1b[17;29;0;0;16;1_" },
            .{ .vk = w32.VK_SHIFT, .scancode = 42, .remaining = .{}, .expected_input = "\x1b[16;42;0;0;0;1_" },
        },
    };

    for (orders) |order| {
        var core_app: @import("../../App.zig") = undefined;
        core_app.alloc = testing.allocator;
        core_app.surfaces = .empty;
        var app: App = undefined;
        app.core_app = &core_app;
        const surface = try testing.allocator.create(Surface);
        defer testing.allocator.destroy(surface);
        surface.* = .{ .app = &app, .core_surface_ready = true };

        const core_surface = &surface.core_surface;
        core_surface.id = 1;
        core_surface.alloc = testing.allocator;
        core_surface.readonly = false;
        core_surface.rt_app = &app;
        core_surface.rt_surface = surface;
        // Modifier keys go through keyCallback, which looks for bindings.
        core_surface.keyboard = .{};
        defer core_surface.keyboard.deinit(testing.allocator);
        core_surface.pressed_key = null;
        core_surface.inspector = null;
        core_surface.child_exited = false;
        const config: configpkg.Config = .{};
        core_surface.config = try .init(testing.allocator, &config);
        defer core_surface.config.deinit();
        core_surface.config.mouse_shift_capture = .false;
        core_surface.config.mouse_reporting = true;
        core_surface.mouse = .{
            .mods = .{ .ctrl = true, .shift = true },
            .over_link = true,
            .link_point = .{ .x = 1, .y = 0 },
        };
        core_surface.io.terminal = try terminal.Terminal.init(global.io(), testing.allocator, .{ .cols = 8, .rows = 2 });
        defer core_surface.io.terminal.deinit(testing.allocator);
        const term = &core_surface.io.terminal;
        term.modes.set(.win32_input, true);
        term.flags.mouse_event = .any;
        term.flags.mouse_shift_capture = .false;
        term.mouse_shape = .crosshair;
        const screen = term.screens.active;
        try screen.select(terminal.Selection.init(
            screen.pages.pin(.{ .active = .{ .x = 0, .y = 0 } }).?,
            screen.pages.pin(.{ .active = .{ .x = 3, .y = 0 } }).?,
            false,
        ));
        const selection = screen.selection.?;

        var mutex: std.Io.Mutex = .init;
        core_surface.renderer_state = .{
            .mutex = &mutex,
            .terminal = term,
            .mouse = .{ .mods = .{ .ctrl = true }, .point = .{ .x = 1, .y = 0 } },
        };
        core_surface.renderer_thread.wakeup = try global.xev.Async.init();
        defer core_surface.renderer_thread.wakeup.deinit();
        core_surface.io.mailbox = try termio.Mailbox.initSPSC(testing.allocator);
        defer core_surface.io.mailbox.deinit(testing.allocator);
        surface.current_cursor = w32.LoadCursorW(null, w32.IDC_HAND);
        // The program saw both keys pressed, so it sees them released.
        surface.program_keys.set(w32.VK_LSHIFT);
        surface.program_keys.set(w32.VK_LCONTROL);

        for (order) |release| {
            Native.mods = release.remaining;
            const lparam: isize = (@as(isize, release.scancode) << 16) | 1;
            surface.handleKeyEventWithNative(release.vk, lparam, .release, Native);

            // No HWND is needed: losing the link must clear stale hover
            // even when a stationary cursor's position cannot be queried.
            try testing.expect(!core_surface.mouse.over_link);
            try testing.expect(core_surface.mouse.link_point == null);
            try testing.expect(core_surface.renderer_state.mouse.point == null);
            try testing.expect(core_surface.mouse.mods.equal(release.remaining));
            const cursor_id = if (release.remaining.shift) w32.IDC_IBEAM else w32.IDC_CROSS;
            try testing.expectEqual(w32.LoadCursorW(null, cursor_id), surface.current_cursor);
            try testing.expectEqualDeep(selection, screen.selection.?);

            const msg = core_surface.io.mailbox.spsc.queue.pop(global.io()) orelse return error.ExpectedKeyRelease;
            defer msg.deinit();
            switch (msg) {
                .write_small => |write| try testing.expectEqualStrings(release.expected_input, write.data[0..write.len]),
                else => return error.UnexpectedInputMessage,
            }
            try testing.expect(core_surface.io.mailbox.spsc.queue.pop(global.io()) == null);
        }
    }
}

test "Win32 Input Mode drops keys bound to ignore and their releases" {
    const testing = std.testing;
    const Native = struct {
        extern "user32" fn GetCursor() callconv(.winapi) ?w32.HCURSOR;

        /// The keys held down for each event, independent of the desktop.
        var down: std.bit_set.Static(256) = .empty;

        fn GetKeyState(vk: i32) i16 {
            const key: usize = @intCast(if (vk == w32.VK_CONTROL) w32.VK_LCONTROL else vk);
            return if (down.isSet(key)) std.math.minInt(i16) else 0;
        }

        fn GetKeyboardState(keys: *[256]u8) i32 {
            for (keys, 0..) |*key, vk| key.* = if (down.isSet(vk)) 0x80 else 0;
            keys[w32.VK_CONTROL] = keys[w32.VK_LCONTROL];
            return 1;
        }

        /// Letters, which Ctrl turns into control characters.
        fn ToUnicode(vk: u32, _: u32, keys: *const [256]u8, text: [*]u16, _: i32, _: u32) i32 {
            if (vk < 'A' or vk > 'Z') return 0;
            text[0] = @intCast(if (keys[w32.VK_CONTROL] & 0x80 != 0) vk - 'A' + 1 else vk - 'A' + 'a');
            return 1;
        }
    };

    // Modifier changes set the native cursor shape.
    const saved_cursor = Native.GetCursor();
    defer _ = w32.SetCursor(saved_cursor);

    const Key = struct { vk: u16, scancode: u8 };
    const ctrl: Key = .{ .vk = w32.VK_CONTROL, .scancode = 0x1D };
    const a: Key = .{ .vk = 'A', .scancode = 0x1E };
    const x: Key = .{ .vk = 'X', .scancode = 0x2D };
    const y: Key = .{ .vk = 'Y', .scancode = 0x15 };
    const Event = struct { Key, input.Action };
    const Keys = struct {
        /// A repeat is a WM_KEYDOWN with the previous key state bit set.
        fn send(surface: *Surface, events: []const Event) void {
            for (events) |event| {
                const key, const action = event;
                Native.down.setValue(if (key.vk == w32.VK_CONTROL) w32.VK_LCONTROL else key.vk, action != .release);
                const previous: isize = if (action == .repeat) 1 << 30 else 0;
                const lparam = previous | (@as(isize, key.scancode) << 16) | 1;
                surface.handleKeyEventWithNative(key.vk, lparam, if (action == .repeat) .press else action, Native);
            }
        }
    };

    // Records are \x1b[Vk;Sc;Uc;Kd;Cs;Rc_, and Cs 8 is LEFT_CTRL_PRESSED.
    // Modifier records are written as soon as the modifier changes, before
    // the key that a binding may match arrives.
    const ctrl_down = "\x1b[17;29;0;1;8;1_";
    const ctrl_up = "\x1b[17;29;0;0;0;1_";
    const x_down = "\x1b[88;45;120;1;0;1_";
    const x_up = "\x1b[88;45;0;0;0;1_";
    const ctrl_x_up = "\x1b[88;45;0;0;8;1_";
    const ctrl_y_down = "\x1b[89;21;25;1;8;1_";
    const ctrl_y_up = "\x1b[89;21;0;0;8;1_";

    const Case = struct {
        /// Events that start a key sequence. Their records are not checked
        /// here, only those of the events after them.
        leader: []const Event = &.{},
        events: []const Event,
        expected: []const u8,
    };
    const Bindings = struct { keybinds: []const []const u8, cases: []const Case };
    for ([_]Bindings{
        .{
            .keybinds = &.{"ctrl+x=ignore"},
            .cases = &.{
                // Neither the key, its repeats, nor its release reach the program.
                .{
                    .events = &.{ .{ ctrl, .press }, .{ x, .press }, .{ x, .repeat }, .{ x, .release }, .{ ctrl, .release } },
                    .expected = ctrl_down ++ ctrl_up,
                },
                // Releasing Ctrl first does not let the key-up through.
                .{
                    .events = &.{ .{ ctrl, .press }, .{ x, .press }, .{ ctrl, .release }, .{ x, .release } },
                    .expected = ctrl_down ++ ctrl_up,
                },
                // Keys the binding does not match are written as usual.
                .{
                    .events = &.{
                        .{ x, .press }, .{ x, .release }, .{ ctrl, .press },
                        .{ y, .press }, .{ y, .release }, .{ ctrl, .release },
                    },
                    .expected = x_down ++ x_up ++ ctrl_down ++ ctrl_y_down ++ ctrl_y_up ++ ctrl_up,
                },
                // A key the program saw pressed is released even if a later repeat
                // is ignored, and an ignored key is released once a repeat reaches
                // the program. Windows repeats only the last key pressed, so these
                // orders come from injected input rather than a physical keyboard.
                .{
                    .events = &.{ .{ x, .press }, .{ ctrl, .press }, .{ x, .repeat }, .{ x, .release }, .{ ctrl, .release } },
                    .expected = x_down ++ ctrl_down ++ ctrl_x_up ++ ctrl_up,
                },
                .{
                    .events = &.{ .{ ctrl, .press }, .{ x, .press }, .{ ctrl, .release }, .{ x, .repeat }, .{ x, .release } },
                    .expected = ctrl_down ++ ctrl_up ++ x_down ++ x_up,
                },
            },
        },
        // A key that does not continue a pending sequence ends it, and
        // catch_all=ignore drops that key as well.
        .{ .keybinds = &.{ "ctrl+a>n=text:N", "catch_all=ignore" }, .cases = &.{.{
            .leader = &.{ .{ ctrl, .press }, .{ a, .press }, .{ a, .release }, .{ ctrl, .release } },
            .events = &.{ .{ x, .press }, .{ x, .release } },
            .expected = "",
        }} },
    }) |bindings| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var config: configpkg.Config = .{};
        for (bindings.keybinds) |keybind| try config.keybind.parseCLI(arena.allocator(), keybind);

        var core_app: @import("../../App.zig") = undefined;
        core_app.alloc = testing.allocator;
        core_app.surfaces = .empty;
        var app: App = undefined;
        app.core_app = &core_app;
        // Without an HWND, the pane status that shows a sequence is not drawn.
        var window: Window = undefined;
        window.hwnd = null;
        const surface = try testing.allocator.create(Surface);
        defer testing.allocator.destroy(surface);
        surface.* = .{ .app = &app, .parent_window = &window, .core_surface_ready = true };
        defer surface.pane_status.deinit(testing.allocator);
        const core_surface = &surface.core_surface;
        core_surface.id = 1;
        core_surface.alloc = testing.allocator;
        // App-scoped binding actions such as ignore are performed by the app.
        core_surface.app = &core_app;
        core_surface.rt_app = &app;
        core_surface.rt_surface = surface;
        core_surface.mouse = .{};
        core_surface.keyboard = .{};
        defer core_surface.keyboard.deinit(testing.allocator);
        core_surface.pressed_key = null;
        core_surface.inspector = null;
        core_surface.child_exited = false;
        core_surface.config = try .init(testing.allocator, &config);
        defer core_surface.config.deinit();
        core_surface.readonly = false;
        core_surface.io.terminal = try terminal.Terminal.init(global.io(), testing.allocator, .{ .cols = 8, .rows = 2 });
        defer core_surface.io.terminal.deinit(testing.allocator);
        const term = &core_surface.io.terminal;
        // ConPTY requests this mode for its sessions; the core key encoder is
        // silent while it is set.
        term.modes.set(.win32_input, true);
        var mutex: std.Io.Mutex = .init;
        core_surface.renderer_state = .{ .mutex = &mutex, .terminal = term };
        core_surface.renderer_thread.wakeup = try global.xev.Async.init();
        defer core_surface.renderer_thread.wakeup.deinit();
        core_surface.io.mailbox = try termio.Mailbox.initSPSC(testing.allocator);
        defer core_surface.io.mailbox.deinit(testing.allocator);
        defer while (core_surface.io.mailbox.spsc.queue.pop(global.io())) |msg| msg.deinit();

        for (bindings.cases, 0..) |case, index| {
            errdefer std.debug.print("failing ignore case: {s} {d}\n", .{ bindings.keybinds[0], index });
            if (case.leader.len != 0) {
                Keys.send(surface, case.leader);
                try testing.expect(core_surface.keyboard.sequence_set != null);
                while (core_surface.io.mailbox.spsc.queue.pop(global.io())) |msg| msg.deinit();
            }
            Keys.send(surface, case.events);
            try testing.expectEqual(@as(usize, 0), Native.down.count());
            try testing.expect(core_surface.keyboard.sequence_set == null);

            var written: std.ArrayList(u8) = .empty;
            defer written.deinit(testing.allocator);
            while (core_surface.io.mailbox.spsc.queue.pop(global.io())) |msg| {
                defer msg.deinit();
                switch (msg) {
                    .write_small => |write| try written.appendSlice(testing.allocator, write.data[0..write.len]),
                    .write_alloc => |write| try written.appendSlice(testing.allocator, write.data),
                    else => return error.UnexpectedInput,
                }
            }
            try testing.expectEqualStrings(case.expected, written.items);
        }
    }
}

test "read-only blocks native keyboard character and IME input" {
    const testing = std.testing;
    // The keyboard for this test: no key is held, no lock key is on, and
    // Enter translates to "\r". SetKeyboardState cannot hold the real one in
    // that state: GetKeyState first updates every key that had an event
    // anywhere on the desktop since the thread's last read.
    const Native = struct {
        fn GetKeyState(_: i32) i16 {
            return 0;
        }

        fn GetKeyboardState(keys: *[256]u8) i32 {
            @memset(keys, 0);
            return 1;
        }

        fn ToUnicode(vk: u32, _: u32, _: *const [256]u8, text: [*]u16, _: i32, _: u32) i32 {
            if (vk != w32.VK_RETURN) return 0;
            text[0] = '\r';
            return 1;
        }
    };

    var core_app: @import("../../App.zig") = undefined;
    core_app.alloc = testing.allocator;
    // A key event that closes or fails looks the pane up here by ID.
    core_app.surfaces = .empty;
    var app: App = undefined;
    app.core_app = &core_app;
    const surface = try testing.allocator.create(Surface);
    defer testing.allocator.destroy(surface);
    surface.* = .{ .app = &app, .core_surface_ready = true };
    const core_surface = &surface.core_surface;
    core_surface.id = 1;
    core_surface.mouse = .{};
    // Keys and text go through keyCallback, and a modifier key sets the
    // native cursor shape.
    core_surface.rt_app = &app;
    core_surface.rt_surface = surface;
    const saved_cursor = KeyBindingTest.GetCursor();
    defer _ = w32.SetCursor(saved_cursor);
    core_surface.keyboard = .{};
    core_surface.pressed_key = null;
    core_surface.inspector = null;
    core_surface.config = try .init(testing.allocator, &.{});
    defer core_surface.config.deinit();
    core_surface.config.scroll_to_bottom = .{ .keystroke = false };
    core_surface.io.terminal = try terminal.Terminal.init(global.io(), testing.allocator, .{ .cols = 8, .rows = 2 });
    defer core_surface.io.terminal.deinit(testing.allocator);
    core_surface.io.terminal.modes.set(.win32_input, true);
    var mutex: std.Io.Mutex = .init;
    core_surface.renderer_state.mutex = &mutex;
    // Typed text clears the selection and queues a render, or closes the
    // surface once its child exited.
    core_surface.child_exited = false;
    core_surface.renderer_thread.wakeup = try global.xev.Async.init();
    defer core_surface.renderer_thread.wakeup.deinit();
    core_surface.io.mailbox = try termio.Mailbox.initSPSC(testing.allocator);
    defer core_surface.io.mailbox.deinit(testing.allocator);

    // The real native emitters read the fake keyboard and run without an
    // HWND, renderer, child process, or global input.
    for ([_]bool{ true, false }) |readonly| {
        core_surface.readonly = readonly;
        surface.sendWin32InputEventWithNative(w32.VK_RETURN, (28 << 16) | 1, .press, Native);
        surface.sendWin32InputEventWithNative(w32.VK_RETURN, (28 << 16) | 1, .release, Native);
        surface.handleKeyEventWithNative(w32.VK_CONTROL, (29 << 16) | 1, .press, Native);
        surface.handleKeyEventWithNative(w32.VK_CONTROL, (29 << 16) | 1, .release, Native);
        surface.sendWin32CharEvent('x');
        try testing.expect(surface.sendText(&.{ 0x4E2D, 0xD83D, 0xDE00 }));

        const expected = [_][]const u8{
            "\x1b[13;28;13;1;0;1_",  "\x1b[13;28;0;0;0;1_",
            "\x1b[17;29;0;1;0;1_",   "\x1b[17;29;0;0;0;1_",
            "\x1b[0;0;120;1;0;1_",   "\x1b[0;0;120;0;0;1_",
            "\x1b[0;0;20013;1;0;1_", "\x1b[0;0;20013;0;0;1_",
            "\x1b[0;0;55357;1;0;1_", "\x1b[0;0;55357;0;0;1_",
            "\x1b[0;0;56832;1;0;1_", "\x1b[0;0;56832;0;0;1_",
        };
        if (!readonly) for (expected) |sequence| {
            const msg = core_surface.io.mailbox.spsc.queue.pop(global.io()) orelse return error.ExpectedInput;
            defer msg.deinit();
            switch (msg) {
                .write_small => |write| try testing.expectEqualStrings(sequence, write.data[0..write.len]),
                else => return error.UnexpectedInput,
            }
        };
        const extra = core_surface.io.mailbox.spsc.queue.pop(global.io());
        defer if (extra) |msg| msg.deinit();
        try testing.expect(extra == null);
    }
}

test "WM_CHAR copies of a key translated to several UTF-16 units are all dropped" {
    const testing = std.testing;
    // A ligature key, such as LAM+ALEF on Arabic layouts.
    const Native = struct {
        fn GetKeyboardState(keys: *[256]u8) i32 {
            @memset(keys, 0);
            return 1;
        }

        fn GetKeyState(_: i32) i16 {
            return 0;
        }

        fn ToUnicode(_: u32, _: u32, _: *const [256]u8, text: [*]u16, _: i32, _: u32) i32 {
            text[0] = 0x0644;
            text[1] = 0x0627;
            return 2;
        }
    };

    var core_app: @import("../../App.zig") = undefined;
    core_app.alloc = testing.allocator;
    // A key event that closes or fails looks the pane up here by ID.
    core_app.surfaces = .empty;
    var app: App = undefined;
    app.core_app = &core_app;
    const surface = try testing.allocator.create(Surface);
    defer testing.allocator.destroy(surface);
    surface.* = .{ .app = &app, .core_surface_ready = true };
    const core_surface = &surface.core_surface;
    core_surface.id = 1;
    core_surface.readonly = false;
    // Text goes through keyCallback.
    core_surface.mouse = .{};
    core_surface.keyboard = .{};
    core_surface.pressed_key = null;
    core_surface.inspector = null;
    core_surface.config = try .init(testing.allocator, &.{});
    defer core_surface.config.deinit();
    core_surface.config.scroll_to_bottom = .{ .keystroke = false };
    core_surface.io.terminal = try terminal.Terminal.init(global.io(), testing.allocator, .{ .cols = 8, .rows = 2 });
    defer core_surface.io.terminal.deinit(testing.allocator);
    core_surface.io.terminal.modes.set(.win32_input, true);
    var mutex: std.Io.Mutex = .init;
    core_surface.renderer_state.mutex = &mutex;
    // Typed text clears the selection and queues a render, or closes the
    // surface once its child exited.
    core_surface.child_exited = false;
    core_surface.renderer_thread.wakeup = try global.xev.Async.init();
    defer core_surface.renderer_thread.wakeup.deinit();
    core_surface.io.mailbox = try termio.Mailbox.initSPSC(testing.allocator);
    defer core_surface.io.mailbox.deinit(testing.allocator);

    // As handleKeyEventWithNative does before it delivers the key.
    surface.expectKeyText('B', (48 << 16) | 1, Native);
    surface.sendWin32InputEventWithNative('B', (48 << 16) | 1, .press, Native);
    // TranslateMessage in another message loop posts one WM_CHAR per unit.
    surface.handleCharEvent(0x0644);
    surface.handleCharEvent(0x0627);
    // A character after the copies is new text.
    surface.handleCharEvent('z');

    for ([_][]const u8{
        "\x1b[0;0;1604;1;0;1_", "\x1b[0;0;1604;0;0;1_", "\x1b[66;48;1575;1;0;1_",
        "\x1b[0;0;122;1;0;1_",  "\x1b[0;0;122;0;0;1_",
    }) |sequence| {
        const msg = core_surface.io.mailbox.spsc.queue.pop(global.io()) orelse return error.ExpectedInput;
        defer msg.deinit();
        switch (msg) {
            .write_small => |write| try testing.expectEqualStrings(sequence, write.data[0..write.len]),
            else => return error.UnexpectedInput,
        }
    }
    const extra = core_surface.io.mailbox.spsc.queue.pop(global.io());
    defer if (extra) |msg| msg.deinit();
    try testing.expect(extra == null);
}

/// Test fixture: a Surface with no window and just enough core state to turn
/// key and character events into terminal input. `Native` is the keyboard,
/// so the tests do not depend on the desktop's real one.
const TypedKeyTest = struct {
    const alloc = std.testing.allocator;

    /// No modifier is down, no lock key is on, and Space and Enter translate
    /// to their characters.
    const Native = struct {
        fn GetKeyboardState(keys: *[256]u8) i32 {
            @memset(keys, 0);
            return 1;
        }

        fn GetKeyState(_: i32) i16 {
            return 0;
        }

        fn ToUnicode(vk: u32, _: u32, _: *const [256]u8, text: [*]u16, _: i32, _: u32) i32 {
            text[0] = switch (vk) {
                w32.VK_SPACE => ' ',
                w32.VK_RETURN => '\r',
                else => return 0,
            };
            return 1;
        }
    };

    core_app: @import("../../App.zig"),
    app: App,
    mutex: std.Io.Mutex,
    surface: *Surface,

    fn init(self: *TypedKeyTest, win32_input: bool) !void {
        self.core_app = undefined;
        self.core_app.alloc = alloc;
        self.core_app.surfaces = .empty;
        self.app = undefined;
        self.app.core_app = &self.core_app;
        self.app.initCloseStateForTest();
        self.mutex = .init;

        const surface = try alloc.create(Surface);
        errdefer alloc.destroy(surface);
        surface.* = .{ .app = &self.app, .core_surface_ready = true };
        const core_surface = &surface.core_surface;
        core_surface.id = 1;
        core_surface.mouse = .{};
        core_surface.keyboard = .{};
        core_surface.pressed_key = null;
        core_surface.inspector = null;
        core_surface.child_exited = false;
        core_surface.readonly = false;
        core_surface.config = try .init(alloc, &.{});
        errdefer core_surface.config.deinit();
        core_surface.io.terminal = try terminal.Terminal.init(global.io(), alloc, .{ .cols = 8, .rows = 2 });
        errdefer core_surface.io.terminal.deinit(alloc);
        core_surface.io.terminal.modes.set(.win32_input, win32_input);
        core_surface.renderer_state.mutex = &self.mutex;
        core_surface.renderer_thread.wakeup = try global.xev.Async.init();
        errdefer core_surface.renderer_thread.wakeup.deinit();
        core_surface.io.mailbox = try termio.Mailbox.initSPSC(alloc);
        self.surface = surface;
    }

    fn deinit(self: *TypedKeyTest) void {
        const core_surface = &self.surface.core_surface;
        core_surface.io.mailbox.deinit(alloc);
        core_surface.renderer_thread.wakeup.deinit();
        core_surface.io.terminal.deinit(alloc);
        core_surface.config.deinit();
        alloc.destroy(self.surface);
    }

    /// Deliver a first key-down or its key-up, as the window procedure does.
    fn key(self: *const TypedKeyTest, vk: u16, scancode: u8, action: input.Action) void {
        const down: isize = (@as(isize, scancode) << 16) | 1;
        const lparam = if (action == .release) 0xC0000000 | down else down;
        self.surface.handleKeyEventWithNative(vk, lparam, action, Native);
    }

    /// Compare the bytes queued for the terminal program.
    fn expectInput(self: *const TypedKeyTest, expected: []const u8) !void {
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

test "a typed key's WM_CHAR copy from another message loop is not repeated" {
    // A modal loop such as window move/size passes every key to
    // TranslateMessage, which posts a WM_CHAR copy of text the surface
    // already produced from the key-down.
    for ([_]bool{ true, false }) |win32_input| {
        var t: TypedKeyTest = undefined;
        try t.init(win32_input);
        defer t.deinit();

        t.key(w32.VK_SPACE, 57, .press);
        t.surface.handleCharEvent(' ');
        t.key(w32.VK_SPACE, 57, .release);
        try t.expectInput(if (win32_input) "\x1b[32;57;32;1;0;1_\x1b[32;57;0;0;0;1_" else " ");

        t.key(w32.VK_RETURN, 28, .press);
        t.surface.handleCharEvent('\r');
        t.key(w32.VK_RETURN, 28, .release);
        try t.expectInput(if (win32_input) "\x1b[13;28;13;1;0;1_\x1b[13;28;0;0;0;1_" else "\r");
    }
}

test "a Unicode packet injected while a typed key is down is new text" {
    for ([_]bool{ true, false }) |win32_input| {
        var t: TypedKeyTest = undefined;
        try t.init(win32_input);
        defer t.deinit();

        t.key(w32.VK_SPACE, 57, .press);
        // SendInput delivers the packet as a VK_PACKET key, then WM_CHAR.
        t.key(w32.VK_PACKET, 0, .press);
        t.surface.handleCharEvent(0x4E2D);
        t.key(w32.VK_PACKET, 0, .release);
        t.key(w32.VK_SPACE, 57, .release);
        try t.expectInput(if (win32_input)
            "\x1b[32;57;32;1;0;1_" ++
                "\x1b[0;0;20013;1;0;1_\x1b[0;0;20013;0;0;1_" ++
                "\x1b[32;57;0;0;0;1_"
        else
            " \xe4\xb8\xad");
    }
}

test "Win32 Input Mode key-downs and IME commits honor scroll-to-bottom keystroke" {
    const testing = std.testing;
    // The keyboard for this test, independent of the desktop's: no key is
    // held, no lock key is on, and Enter translates to "\r". See "read-only
    // blocks native keyboard character and IME input" for why it is a fake.
    const Native = struct {
        fn GetKeyState(_: i32) i16 {
            return 0;
        }

        fn GetKeyboardState(keys: *[256]u8) i32 {
            @memset(keys, 0);
            return 1;
        }

        fn ToUnicode(vk: u32, _: u32, _: *const [256]u8, text: [*]u16, _: i32, _: u32) i32 {
            if (vk != w32.VK_RETURN) return 0;
            text[0] = '\r';
            return 1;
        }
    };

    var core_app: @import("../../App.zig") = undefined;
    core_app.alloc = testing.allocator;
    var app: App = undefined;
    app.core_app = &core_app;
    const surface = try testing.allocator.create(Surface);
    defer testing.allocator.destroy(surface);
    surface.* = .{ .app = &app, .core_surface_ready = true };
    const core_surface = &surface.core_surface;
    core_surface.mouse = .{};
    // A modifier key goes through keyCallback, which sets the native cursor
    // shape.
    core_surface.rt_app = &app;
    core_surface.rt_surface = surface;
    const saved_cursor = KeyBindingTest.GetCursor();
    defer _ = w32.SetCursor(saved_cursor);
    core_surface.keyboard = .{};
    core_surface.pressed_key = null;
    core_surface.inspector = null;
    core_surface.config = try .init(testing.allocator, &.{});
    defer core_surface.config.deinit();
    core_surface.readonly = false;
    // A typed key closes the surface once its child exited.
    core_surface.child_exited = false;
    core_surface.io.terminal = try terminal.Terminal.init(global.io(), testing.allocator, .{ .cols = 8, .rows = 2 });
    defer core_surface.io.terminal.deinit(testing.allocator);
    const term = &core_surface.io.terminal;
    term.modes.set(.win32_input, true);
    try term.printString("1\r\n2\r\n3\r\n4\r\n5");
    var mutex: std.Io.Mutex = .init;
    core_surface.renderer_state.mutex = &mutex;
    core_surface.renderer_thread.wakeup = try global.xev.Async.init();
    defer core_surface.renderer_thread.wakeup.deinit();
    core_surface.io.mailbox = try termio.Mailbox.initSPSC(testing.allocator);
    defer core_surface.io.mailbox.deinit(testing.allocator);
    defer while (core_surface.io.mailbox.spsc.queue.pop(global.io())) |msg| msg.deinit();

    const pages = &term.screens.active.pages;
    for ([_]bool{ false, true }) |keystroke| {
        core_surface.config.scroll_to_bottom = .{ .keystroke = keystroke };

        // Releases and modifier key-downs never move the viewport.
        term.scrollViewport(.top);
        surface.handleKeyEventWithNative(w32.VK_RETURN, (28 << 16) | 1, .release, Native);
        surface.handleKeyEventWithNative(w32.VK_SHIFT, (42 << 16) | 1, .press, Native);
        try testing.expect(pages.viewport != .active);

        surface.handleKeyEventWithNative(w32.VK_RETURN, (28 << 16) | 1, .press, Native);
        try testing.expectEqual(keystroke, pages.viewport == .active);

        term.scrollViewport(.top);
        try testing.expect(surface.sendText(&.{0x4E2D}));
        try testing.expectEqual(keystroke, pages.viewport == .active);
    }
}

test "an IME commit that closes its pane ends the composition handling" {
    const testing = std.testing;
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;

    // The IME for this test commits `result` while it starts composing "y",
    // and counts what the handler asks of it afterwards.
    const Ime = struct {
        extern "user32" fn GetCursor() callconv(.winapi) ?w32.HCURSOR;

        var result: []const u16 = wide("x");
        var composition_reads: usize = 0;
        var placements: usize = 0;

        fn ImmGetContext(_: w32.HWND) ?w32.HIMC {
            return @ptrFromInt(0x1000);
        }

        fn ImmReleaseContext(_: w32.HWND, _: w32.HIMC) i32 {
            return 1;
        }

        fn ImmGetCompositionStringW(_: w32.HIMC, index: u32, buf: ?[*]u16, len: u32) i32 {
            const text: []const u16 = switch (index) {
                w32.GCS_RESULTSTR => result,
                w32.GCS_COMPSTR => blk: {
                    composition_reads += 1;
                    break :blk wide("y");
                },
                else => return 0,
            };
            const bytes: u32 = @intCast(text.len * 2);
            if (buf) |units| {
                if (len < bytes) return 0;
                @memcpy(units[0..text.len], text);
            }
            return @intCast(bytes);
        }

        fn ImmSetCompositionWindow(_: w32.HIMC, _: *const w32.COMPOSITIONFORM) i32 {
            placements += 1;
            return 1;
        }
    };
    // Typed text can set the native cursor.
    const saved_cursor = Ime.GetCursor();
    defer _ = w32.SetCursor(saved_cursor);

    // The pane's window: a message-only window that receives its close.
    const hwnd = w32.CreateWindowExW(0, wide("STATIC"), wide(""), 0, 0, 0, 0, 0, w32.HWND_MESSAGE, null, null, null) orelse
        return error.Win32Error;
    defer _ = w32.DestroyWindow(hwnd);

    var core_app: @import("../../App.zig") = undefined;
    core_app.alloc = testing.allocator;
    // Closing a pane looks it up here by ID.
    core_app.surfaces = .empty;
    defer core_app.surfaces.deinit(testing.allocator);
    var app: App = undefined;
    app.core_app = &core_app;
    app.initCloseStateForTest();
    const surface = try testing.allocator.create(Surface);
    defer testing.allocator.destroy(surface);
    surface.* = .{ .app = &app, .hwnd = hwnd, .core_surface_ready = true };
    defer surface.pane_status.deinit(testing.allocator);
    try core_app.surfaces.append(testing.allocator, surface);
    const core_surface = &surface.core_surface;
    core_surface.id = 1;
    core_surface.alloc = testing.allocator;
    core_surface.app = &core_app;
    core_surface.rt_app = &app;
    core_surface.rt_surface = surface;
    core_surface.mouse = .{};
    core_surface.keyboard = .{};
    defer core_surface.keyboard.deinit(testing.allocator);
    core_surface.pressed_key = null;
    core_surface.inspector = null;
    core_surface.readonly = false;
    core_surface.config = try .init(testing.allocator, &.{});
    defer core_surface.config.deinit();
    core_surface.io.terminal = try terminal.Terminal.init(global.io(), testing.allocator, .{ .cols = 8, .rows = 2 });
    defer core_surface.io.terminal.deinit(testing.allocator);
    // ConPTY requests Win32 Input Mode for its sessions.
    core_surface.io.terminal.modes.set(.win32_input, true);
    var mutex: std.Io.Mutex = .init;
    core_surface.renderer_state = .{ .mutex = &mutex, .terminal = &core_surface.io.terminal };
    core_surface.renderer_thread.wakeup = try global.xev.Async.init();
    defer core_surface.renderer_thread.wakeup.deinit();
    // The IME window goes to the cursor.
    core_surface.size = .{ .screen = .{ .width = 64, .height = 32 }, .cell = .{ .width = 8, .height = 16 }, .padding = .{} };
    core_surface.io.mailbox = try termio.Mailbox.initSPSC(testing.allocator);
    defer core_surface.io.mailbox.deinit(testing.allocator);
    defer while (core_surface.io.mailbox.spsc.queue.pop(global.io())) |msg| msg.deinit();
    defer core_surface.preeditCallback(null) catch {};
    var queued: w32.MSG = undefined;

    // While the program runs, the commit is typed. The handler then shows
    // the composition that follows it and moves the IME window to the cursor.
    core_surface.child_exited = false;
    try testing.expect(surface.handleImeCompositionWithNative(w32.GCS_RESULTSTR | w32.GCS_COMPSTR, Ime));
    for ([_][]const u8{ "\x1b[0;0;120;1;0;1_", "\x1b[0;0;120;0;0;1_" }) |sequence| {
        const msg = core_surface.io.mailbox.spsc.queue.pop(global.io()) orelse return error.ExpectedInput;
        defer msg.deinit();
        switch (msg) {
            .write_small => |write| try testing.expectEqualStrings(sequence, write.data[0..write.len]),
            else => return error.UnexpectedInput,
        }
    }
    try testing.expect(Ime.composition_reads > 0);
    try testing.expect(core_surface.renderer_state.preedit != null);
    try testing.expectEqual(@as(usize, 1), Ime.placements);
    // A WM_QUIT left pending would match any filter; leave it queued.
    if (w32.PeekMessageW(&queued, hwnd, w32.WM_CLOSE, w32.WM_CLOSE, w32.PM_NOREMOVE) != 0)
        try testing.expect(queued.message != w32.WM_CLOSE);

    // Once the program exited, the commit closes the pane instead, as a typed
    // key does. That close waits for the message loop, but a closing binding
    // frees the pane during the commit, so the handler leaves the pane alone.
    Ime.composition_reads = 0;
    Ime.placements = 0;
    core_surface.child_exited = true;
    try testing.expect(surface.handleImeCompositionWithNative(w32.GCS_RESULTSTR | w32.GCS_COMPSTR, Ime));
    try testing.expectEqual(@as(usize, 0), Ime.composition_reads);
    try testing.expectEqual(@as(usize, 0), Ime.placements);
    const written = core_surface.io.mailbox.spsc.queue.pop(global.io());
    defer if (written) |msg| msg.deinit();
    try testing.expect(written == null);
    try testing.expect(w32.PeekMessageW(&queued, hwnd, w32.WM_CLOSE, w32.WM_CLOSE, w32.PM_REMOVE) != 0);
    try testing.expectEqual(w32.WM_CLOSE, queued.message);
    if (w32.PeekMessageW(&queued, hwnd, w32.WM_CLOSE, w32.WM_CLOSE, w32.PM_NOREMOVE) != 0)
        try testing.expect(queued.message != w32.WM_CLOSE);

    // The same holds for a commit longer than the handler's stack buffer.
    // The test keeps the pane its close would free.
    surface.close_requested = false;
    Ime.composition_reads = 0;
    Ime.placements = 0;
    const result_65: [65]u16 = @splat('x');
    Ime.result = &result_65;
    try testing.expect(surface.handleImeCompositionWithNative(w32.GCS_RESULTSTR | w32.GCS_COMPSTR, Ime));
    try testing.expectEqual(@as(usize, 0), Ime.composition_reads);
    try testing.expectEqual(@as(usize, 0), Ime.placements);
    try testing.expect(w32.PeekMessageW(&queued, hwnd, w32.WM_CLOSE, w32.WM_CLOSE, w32.PM_REMOVE) != 0);
    try testing.expectEqual(w32.WM_CLOSE, queued.message);
    surface.close_requested = false;

    // A commit that fails in the core leaves the pane open, so the handler
    // goes on. Outside Win32 Input Mode, encoding this commit allocates.
    core_surface.child_exited = false;
    core_surface.io.terminal.modes.set(.win32_input, false);
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    core_surface.alloc = failing.allocator();
    defer core_surface.alloc = testing.allocator;
    Ime.composition_reads = 0;
    Ime.placements = 0;
    const result_40: [40]u16 = @splat('x');
    Ime.result = &result_40;
    try testing.expect(surface.handleImeCompositionWithNative(w32.GCS_RESULTSTR | w32.GCS_COMPSTR, Ime));
    try testing.expect(failing.has_induced_failure);
    try testing.expect(Ime.composition_reads > 0);
    try testing.expectEqual(@as(usize, 1), Ime.placements);
    if (w32.PeekMessageW(&queued, hwnd, w32.WM_CLOSE, w32.WM_CLOSE, w32.PM_NOREMOVE) != 0)
        try testing.expect(queued.message != w32.WM_CLOSE);
}

test "text typed in Win32 Input Mode hides the mouse as it does outside it" {
    const testing = std.testing;
    // The keyboard for this test, independent of the desktop's: no key is
    // held and no lock key is on. Letters type their lowercase letter, Enter
    // types "\r", and the quote key is a dead key that turns 'a' into 'á'.
    // F1 types nothing.
    const Native = struct {
        extern "user32" fn GetCursor() callconv(.winapi) ?w32.HCURSOR;

        var accent_pending = false;

        fn GetKeyState(_: i32) i16 {
            return 0;
        }

        fn GetKeyboardState(keys: *[256]u8) i32 {
            @memset(keys, 0);
            return 1;
        }

        fn ToUnicode(vk: u32, _: u32, _: *const [256]u8, text: [*]u16, _: i32, _: u32) i32 {
            switch (vk) {
                w32.VK_OEM_7 => {
                    accent_pending = true;
                    return -1;
                },
                'A'...'Z' => {
                    text[0] = if (accent_pending and vk == 'A') 0xE1 else @intCast(vk - 'A' + 'a');
                    accent_pending = false;
                },
                w32.VK_RETURN => text[0] = '\r',
                else => return 0,
            }
            return 1;
        }
    };

    // Hiding the mouse sets the native cursor.
    const saved_cursor = Native.GetCursor();
    defer _ = w32.SetCursor(saved_cursor);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var config: configpkg.Config = .{};
    try config.keybind.parseCLI(arena.allocator(), "q>w=ignore");

    const Event = union(enum) {
        /// WM_KEYDOWN or WM_KEYUP of a virtual key and scan code. A repeat
        /// is a WM_KEYDOWN with the previous key state bit set.
        key: struct { u16, u8, input.Action },
        /// WM_CHAR, as for a Unicode packet from the emoji panel.
        char: u16,
        /// An IME commit.
        ime: []const u16,
    };
    const a: Event = .{ .key = .{ 'A', 0x1E, .press } };
    const dead_key: Event = .{ .key = .{ w32.VK_OEM_7, 0x28, .press } };
    const q: Event = .{ .key = .{ 'Q', 0x10, .press } };
    const Case = struct {
        events: []const Event,
        hidden: bool,
        mouse_hide_while_typing: bool = true,
    };
    const cases = [_]Case{
        // A key press that types text hides the mouse.
        .{ .events = &.{a}, .hidden = true },
        .{ .events = &.{ dead_key, a }, .hidden = true },
        .{ .events = &.{.{ .char = 0x4E2D }}, .hidden = true },
        .{ .events = &.{.{ .ime = &.{ 0x4E2D, 0x6587 } }}, .hidden = true },
        .{ .events = &.{a}, .mouse_hide_while_typing = false, .hidden = false },
        // A repeat, a key-up, a dead key, a control character, or a key
        // without text does not.
        .{ .events = &.{.{ .key = .{ 'A', 0x1E, .repeat } }}, .hidden = false },
        .{ .events = &.{.{ .key = .{ 'A', 0x1E, .release } }}, .hidden = false },
        .{ .events = &.{dead_key}, .hidden = false },
        .{ .events = &.{.{ .key = .{ w32.VK_RETURN, 0x1C, .press } }}, .hidden = false },
        .{ .events = &.{.{ .key = .{ w32.VK_F1, 0x3B, .press } }}, .hidden = false },
        // Neither does a key that a pending key sequence holds, until a key
        // that ends the sequence types text.
        .{ .events = &.{q}, .hidden = false },
        .{ .events = &.{ q, a }, .hidden = true },
    };

    // Each case runs outside Win32 Input Mode first, where keyCallback sees
    // the text of each event, and then in it.
    for ([_]bool{ false, true }) |win32_input| {
        for (cases, 0..) |case, i| {
            errdefer std.debug.print("failing case {d} with win32_input={}\n", .{ i, win32_input });
            Native.accent_pending = false;

            var core_app: @import("../../App.zig") = undefined;
            core_app.alloc = testing.allocator;
            // A key event that closes or fails looks the pane up here by ID.
            core_app.surfaces = .empty;
            var app: App = undefined;
            app.core_app = &core_app;
            // Without an HWND, the pane status that shows a key sequence is
            // not drawn.
            var window: Window = undefined;
            window.hwnd = null;
            const surface = try testing.allocator.create(Surface);
            defer testing.allocator.destroy(surface);
            surface.* = .{ .app = &app, .parent_window = &window, .core_surface_ready = true };
            defer surface.pane_status.deinit(testing.allocator);
            const core_surface = &surface.core_surface;
            core_surface.id = 1;
            core_surface.alloc = testing.allocator;
            core_surface.rt_app = &app;
            core_surface.rt_surface = surface;
            core_surface.mouse = .{};
            core_surface.keyboard = .{};
            defer core_surface.keyboard.deinit(testing.allocator);
            core_surface.pressed_key = null;
            core_surface.inspector = null;
            core_surface.child_exited = false;
            core_surface.config = try .init(testing.allocator, &config);
            defer core_surface.config.deinit();
            core_surface.config.mouse_hide_while_typing = case.mouse_hide_while_typing;
            core_surface.readonly = false;
            core_surface.io.terminal = try terminal.Terminal.init(global.io(), testing.allocator, .{ .cols = 8, .rows = 2 });
            defer core_surface.io.terminal.deinit(testing.allocator);
            core_surface.io.terminal.modes.set(.win32_input, win32_input);
            var mutex: std.Io.Mutex = .init;
            core_surface.renderer_state = .{ .mutex = &mutex, .terminal = &core_surface.io.terminal };
            core_surface.renderer_thread.wakeup = try global.xev.Async.init();
            defer core_surface.renderer_thread.wakeup.deinit();
            core_surface.io.mailbox = try termio.Mailbox.initSPSC(testing.allocator);
            defer core_surface.io.mailbox.deinit(testing.allocator);
            defer while (core_surface.io.mailbox.spsc.queue.pop(global.io())) |msg| msg.deinit();

            for (case.events) |event| switch (event) {
                .key => |key| {
                    const vk, const scancode, const action = key;
                    const previous: isize = switch (action) {
                        .press => 0,
                        .repeat => 1 << 30,
                        .release => 0xC0000000,
                    };
                    const lparam = previous | (@as(isize, scancode) << 16) | 1;
                    surface.handleKeyEventWithNative(vk, lparam, if (action == .repeat) .press else action, Native);
                },
                .char => |unit| surface.handleCharEvent(unit),
                .ime => |text| try testing.expect(surface.sendText(text)),
            };
            try testing.expectEqual(case.hidden, core_surface.mouse.hidden);
            // WM_SETCURSOR draws no cursor while the mouse is hidden.
            try testing.expectEqual(!case.hidden, surface.mouse_visible);
        }
    }
}

/// The payload of WM_DROPFILES: a DROPFILES header followed by a
/// double-NUL-terminated list of wide paths. Whoever receives the message
/// takes ownership and releases it with DragFinish.
pub fn testDropHandle(paths: []const []const u8) !usize {
    const header_len = 20; // pFiles, pt.x, pt.y, fNC, fWide
    var units: [128]u16 = undefined;
    var len: usize = 0;
    for (paths) |path| {
        len += try std.unicode.utf8ToUtf16Le(units[len..], path);
        units[len] = 0;
        len += 1;
    }
    units[len] = 0;
    len += 1;
    const mem = w32.GlobalAlloc(w32.GMEM_MOVEABLE, header_len + len * 2) orelse return error.OutOfMemory;
    errdefer _ = w32.GlobalFree(mem);
    const dest = w32.GlobalLock(mem) orelse return error.Win32Error;
    defer _ = w32.GlobalUnlock(mem);
    @memset(dest[0..header_len], 0);
    std.mem.writeInt(u32, dest[0..4], header_len, .little);
    std.mem.writeInt(u32, dest[16..20], 1, .little);
    @memcpy(dest[header_len..][0 .. len * 2], std.mem.sliceAsBytes(units[0..len]));
    return @intFromPtr(mem);
}

test "dropped file paths are pasted into a Win32 Input Mode terminal and honor paste protection" {
    const testing = std.testing;
    const Native = struct {
        var decision: Clipboard.Decision = .{};
        var asked: usize = 0;

        /// Stands in for the modal paste confirmation.
        fn confirm(_: Allocator, _: ?w32.HWND, _: apprt.ClipboardRequest, _: anytype) Clipboard.Decision {
            asked += 1;
            return decision;
        }
    };

    var core_app: @import("../../App.zig") = undefined;
    core_app.alloc = testing.allocator;
    core_app.surfaces = .empty;
    defer core_app.surfaces.deinit(testing.allocator);
    var app: App = undefined;
    app.core_app = &core_app;
    var window: Window = undefined;
    window.hwnd = @ptrFromInt(0x1000);
    const surface = try testing.allocator.create(Surface);
    defer testing.allocator.destroy(surface);
    surface.* = .{ .app = &app, .parent_window = &window, .core_surface_ready = true };
    try core_app.surfaces.append(testing.allocator, surface);
    const core_surface = &surface.core_surface;
    core_surface.id = 1;
    core_surface.alloc = testing.allocator;
    core_surface.mouse = .{};
    core_surface.keyboard = .{};
    core_surface.pressed_key = null;
    core_surface.inspector = null;
    core_surface.config = try .init(testing.allocator, &.{});
    defer core_surface.config.deinit();
    core_surface.readonly = false;
    core_surface.io.terminal = try terminal.Terminal.init(global.io(), testing.allocator, .{ .cols = 8, .rows = 2 });
    defer core_surface.io.terminal.deinit(testing.allocator);
    const term = &core_surface.io.terminal;
    // ConPTY requests this mode for its sessions; the core key encoder is
    // silent while it is set, so a drop must not depend on that encoder.
    term.modes.set(.win32_input, true);
    var mutex: std.Io.Mutex = .init;
    core_surface.renderer_state.mutex = &mutex;
    core_surface.renderer_thread.wakeup = try global.xev.Async.init();
    defer core_surface.renderer_thread.wakeup.deinit();
    core_surface.io.mailbox = try termio.Mailbox.initSPSC(testing.allocator);
    defer core_surface.io.mailbox.deinit(testing.allocator);
    defer while (core_surface.io.mailbox.spsc.queue.pop(global.io())) |msg| msg.deinit();

    const plain: []const []const u8 = &.{ "C:\\drop\\a b.txt", "C:\\drop\\\u{4e2d}.png" };
    const quoted = "\"C:\\drop\\a b.txt\" \"C:\\drop\\\u{4e2d}.png\"";
    // A volume written by another system can hold a name with a line break.
    // Unbracketed, the break would submit the text before it as a command
    // line, so it must wait for the same confirmation as any other paste.
    const broken: []const []const u8 = &.{"C:\\drop\\a\nb.txt"};
    const Case = struct {
        paths: []const []const u8,
        bracketed: bool = false,
        decision: Clipboard.Decision = .{},
        asked: usize = 0,
        expected: []const u8,
    };
    for ([_]Case{
        .{ .paths = plain, .expected = quoted },
        .{ .paths = plain, .bracketed = true, .expected = "\x1b[200~" ++ quoted ++ "\x1b[201~" },
        // The confirmation is dismissed, denied, then allowed.
        .{ .paths = broken, .asked = 1, .expected = "" },
        .{ .paths = broken, .decision = .{ .button = .deny }, .asked = 1, .expected = "" },
        .{ .paths = broken, .decision = .{ .button = .allow }, .asked = 1, .expected = "\"C:\\drop\\a\rb.txt\"" },
        // A bracketed paste is framed, and trusted by default.
        .{ .paths = broken, .bracketed = true, .expected = "\x1b[200~\"C:\\drop\\a\nb.txt\"\x1b[201~" },
    }, 0..) |case, index| {
        errdefer std.debug.print("failing drop case: {d}\n", .{index});
        term.modes.set(.bracketed_paste, case.bracketed);
        Native.decision = case.decision;
        Native.asked = 0;
        surface.handleDropFilesWithNative(try testDropHandle(case.paths), Native);

        var written: std.ArrayList(u8) = .empty;
        defer written.deinit(testing.allocator);
        while (core_surface.io.mailbox.spsc.queue.pop(global.io())) |msg| {
            defer msg.deinit();
            switch (msg) {
                .write_small => |write| try written.appendSlice(testing.allocator, write.data[0..write.len]),
                .write_alloc => |write| try written.appendSlice(testing.allocator, write.data),
                else => return error.UnexpectedInput,
            }
        }
        try testing.expectEqualStrings(case.expected, written.items);
        try testing.expectEqual(case.asked, Native.asked);
    }
}

test "Windows clipboard private station pastes copied files as quoted paths and leaves them on the clipboard" {
    if (!Clipboard.privateTestStation()) return error.SkipZigTest;
    const testing = std.testing;
    const Dialog = struct {
        extern "kernel32" fn GlobalFlags(hMem: *anyopaque) callconv(.winapi) u32;
        const GMEM_INVALID_HANDLE: u32 = 0x8000;
        var decision: Clipboard.Decision = .{};
        var pastes: usize = 0;
        var others: usize = 0;

        /// Stands in for the modal paste confirmation.
        fn answer(state: apprt.ClipboardRequest) Clipboard.Decision {
            if (state == .paste) pastes += 1 else others += 1;
            return decision;
        }
    };
    Clipboard.test_answer = &Dialog.answer;
    defer Clipboard.test_answer = null;

    var core_app: @import("../../App.zig") = undefined;
    core_app.alloc = testing.allocator;
    core_app.surfaces = .empty;
    defer core_app.surfaces.deinit(testing.allocator);
    var app: App = undefined;
    app.core_app = &core_app;
    var window: Window = undefined;
    window.hwnd = @ptrFromInt(0x1000);
    const surface = try testing.allocator.create(Surface);
    defer testing.allocator.destroy(surface);
    surface.* = .{ .app = &app, .parent_window = &window, .core_surface_ready = true };
    try core_app.surfaces.append(testing.allocator, surface);
    const core_surface = &surface.core_surface;
    core_surface.id = 1;
    core_surface.alloc = testing.allocator;
    core_surface.rt_surface = surface;
    core_surface.mouse = .{};
    core_surface.keyboard = .{};
    core_surface.pressed_key = null;
    core_surface.inspector = null;
    core_surface.config = try .init(testing.allocator, &.{});
    defer core_surface.config.deinit();
    core_surface.readonly = false;
    core_surface.io.terminal = try terminal.Terminal.init(global.io(), testing.allocator, .{ .cols = 8, .rows = 2 });
    defer core_surface.io.terminal.deinit(testing.allocator);
    var mutex: std.Io.Mutex = .init;
    core_surface.renderer_state.mutex = &mutex;
    core_surface.renderer_thread.wakeup = try global.xev.Async.init();
    defer core_surface.renderer_thread.wakeup.deinit();
    core_surface.io.mailbox = try termio.Mailbox.initSPSC(testing.allocator);
    defer core_surface.io.mailbox.deinit(testing.allocator);
    defer while (core_surface.io.mailbox.spsc.queue.pop(global.io())) |msg| msg.deinit();

    // Files copied in Explorer reach the clipboard as CF_HDROP, a DROPFILES
    // block like the one a drop carries. A paste reads the same quoted paths.
    const broken: []const []const u8 = &.{"C:\\drop\\a\nb.txt"};
    const Case = struct {
        paths: []const []const u8,
        quoted: []const u8,
        decision: Clipboard.Decision = .{},
        asked: usize = 0,
        expected: []const u8,
    };
    for ([_]Case{
        .{
            .paths = &.{ "C:\\drop\\a b.txt", "C:\\drop\\\u{4e2d}.png" },
            .quoted = "\"C:\\drop\\a b.txt\" \"C:\\drop\\\u{4e2d}.png\"",
            .expected = "\"C:\\drop\\a b.txt\" \"C:\\drop\\\u{4e2d}.png\"",
        },
        // A name holding a line break waits for the paste confirmation, as
        // it does when the file is dropped.
        .{ .paths = broken, .quoted = "\"C:\\drop\\a\nb.txt\"", .decision = .{ .button = .deny }, .asked = 1, .expected = "" },
        .{ .paths = broken, .quoted = "\"C:\\drop\\a\nb.txt\"", .decision = .{ .button = .allow }, .asked = 1, .expected = "\"C:\\drop\\a\rb.txt\"" },
    }, 0..) |case, index| {
        errdefer std.debug.print("failing copied files case: {d}\n", .{index});
        {
            if (w32.OpenClipboard(null) == 0) return error.ClipboardUnavailable;
            defer _ = w32.CloseClipboard();
            if (w32.EmptyClipboard() == 0) return error.ClipboardWriteFailed;
            const handle: *anyopaque = @ptrFromInt(try testDropHandle(case.paths));
            if (w32.SetClipboardData(w32.CF_HDROP, handle) == null) {
                _ = w32.GlobalFree(handle);
                return error.ClipboardWriteFailed;
            }
        }
        Dialog.decision = case.decision;
        Dialog.pastes = 0;
        try testing.expectEqual(apprt.ClipboardReadResult.started, try surface.clipboardRequest(.standard, .{ .paste = .standard }));

        var written: std.ArrayList(u8) = .empty;
        defer written.deinit(testing.allocator);
        while (core_surface.io.mailbox.spsc.queue.pop(global.io())) |msg| {
            defer msg.deinit();
            switch (msg) {
                .write_small => |write| try written.appendSlice(testing.allocator, write.data[0..write.len]),
                .write_alloc => |write| try written.appendSlice(testing.allocator, write.data),
                else => return error.UnexpectedInput,
            }
        }
        try testing.expectEqualStrings(case.expected, written.items);
        try testing.expectEqual(case.asked, Dialog.pastes);

        // Unlike a drop handle, the clipboard owns this one. The paste must
        // not release it: other applications and the next paste read it too.
        try testing.expect(w32.OpenClipboard(null) != 0);
        defer _ = w32.CloseClipboard();
        const drop = w32.GetClipboardData(w32.CF_HDROP) orelse return error.TestUnexpectedResult;
        try testing.expect(Dialog.GlobalFlags(drop) != Dialog.GMEM_INVALID_HANDLE);
        try testing.expectEqual(case.paths.len, w32.DragQueryFileW(@ptrCast(drop), 0xFFFFFFFF, null, 0));
        const again = try hdropPathsToUtf8(testing.allocator, @ptrCast(drop)) orelse return error.TestUnexpectedResult;
        defer testing.allocator.free(again);
        try testing.expectEqualStrings(case.quoted, again);
    }
    try testing.expectEqual(@as(usize, 0), Dialog.others);
}

test "a file drop before the surface is ready still releases the drop handle" {
    const testing = std.testing;
    const Native = struct {
        extern "kernel32" fn GlobalFlags(hMem: *anyopaque) callconv(.winapi) u32;
        const GMEM_INVALID_HANDLE: u32 = 0x8000;

        fn confirm(_: Allocator, _: ?w32.HWND, _: apprt.ClipboardRequest, _: anytype) Clipboard.Decision {
            unreachable; // Nothing is pasted before the core surface exists.
        }
    };
    const surface = try testing.allocator.create(Surface);
    defer testing.allocator.destroy(surface);
    // Win32 can deliver messages while the core surface is being created,
    // and the drop handle comes with the message all the same. Teardown
    // detaches the HWND instead, so its drops never reach this handler; the
    // window procedure releases them (see the drop tests in App.zig).
    surface.* = .{ .app = undefined, .core_surface_ready = false };
    const handle = try testDropHandle(&.{"C:\\drop\\early.txt"});
    surface.handleDropFilesWithNative(handle, Native);
    // DragFinish frees the handle's memory, after which Windows rejects it.
    try testing.expectEqual(Native.GMEM_INVALID_HANDLE, Native.GlobalFlags(@ptrFromInt(handle)));
}

test "a file drop message without a drop handle is ignored" {
    const Native = struct {
        fn confirm(_: Allocator, _: ?w32.HWND, _: apprt.ClipboardRequest, _: anytype) Clipboard.Decision {
            unreachable;
        }
    };
    const surface = try std.testing.allocator.create(Surface);
    defer std.testing.allocator.destroy(surface);
    // Even on a ready surface, a zero wParam carries no handle to convert,
    // read, or release.
    surface.* = .{ .app = undefined, .core_surface_ready = true };
    surface.handleDropFilesWithNative(0, Native);
}

test "Win32 Input Mode replays key sequence leaders unless a binding consumes them" {
    const testing = std.testing;
    const Native = struct {
        extern "user32" fn GetCursor() callconv(.winapi) ?w32.HCURSOR;

        /// The keys held down for each event, independent of the desktop.
        var down: std.bit_set.Static(256) = .empty;

        fn GetKeyState(vk: i32) i16 {
            const key: usize = @intCast(if (vk == w32.VK_CONTROL) w32.VK_LCONTROL else vk);
            return if (down.isSet(key)) std.math.minInt(i16) else 0;
        }

        fn GetKeyboardState(keys: *[256]u8) i32 {
            for (keys, 0..) |*key, vk| key.* = if (down.isSet(vk)) 0x80 else 0;
            keys[w32.VK_CONTROL] = keys[w32.VK_LCONTROL];
            return 1;
        }

        /// Letters, which Ctrl turns into control characters, and Escape.
        fn ToUnicode(vk: u32, _: u32, keys: *const [256]u8, text: [*]u16, _: i32, _: u32) i32 {
            text[0] = switch (vk) {
                'A'...'Z' => @intCast(if (keys[w32.VK_CONTROL] & 0x80 != 0) vk - 'A' + 1 else vk - 'A' + 'a'),
                w32.VK_ESCAPE => 0x1B,
                else => return 0,
            };
            return 1;
        }
    };

    // Modifier changes set the native cursor shape.
    const saved_cursor = Native.GetCursor();
    defer _ = w32.SetCursor(saved_cursor);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var config: configpkg.Config = .{};
    for ([_][]const u8{
        "ctrl+a>n=text:N",
        "ctrl+a>escape=end_key_sequence",
        "performable:ctrl+a>c=copy_to_clipboard",
        "unconsumed:ctrl+a>u=text:U",
        "ctrl+a>ctrl+b>n=text:N",
    }) |binding| try config.keybind.parseCLI(arena.allocator(), binding);

    var core_app: @import("../../App.zig") = undefined;
    core_app.alloc = testing.allocator;
    core_app.surfaces = .empty;
    var app: App = undefined;
    app.core_app = &core_app;
    // Without an HWND, the pane status that shows the sequence is not drawn.
    var window: Window = undefined;
    window.hwnd = null;
    const surface = try testing.allocator.create(Surface);
    defer testing.allocator.destroy(surface);
    surface.* = .{ .app = &app, .parent_window = &window, .core_surface_ready = true };
    defer surface.pane_status.deinit(testing.allocator);
    const core_surface = &surface.core_surface;
    core_surface.id = 1;
    core_surface.alloc = testing.allocator;
    core_surface.rt_app = &app;
    core_surface.rt_surface = surface;
    core_surface.mouse = .{};
    core_surface.keyboard = .{};
    defer core_surface.keyboard.deinit(testing.allocator);
    core_surface.pressed_key = null;
    core_surface.inspector = null;
    core_surface.child_exited = false;
    core_surface.config = try .init(testing.allocator, &config);
    defer core_surface.config.deinit();
    core_surface.readonly = false;
    core_surface.io.terminal = try terminal.Terminal.init(global.io(), testing.allocator, .{ .cols = 8, .rows = 2 });
    defer core_surface.io.terminal.deinit(testing.allocator);
    const term = &core_surface.io.terminal;
    // ConPTY requests this mode for its sessions; the core key encoder is
    // silent while it is set.
    term.modes.set(.win32_input, true);
    var mutex: std.Io.Mutex = .init;
    core_surface.renderer_state = .{ .mutex = &mutex, .terminal = term };
    core_surface.renderer_thread.wakeup = try global.xev.Async.init();
    defer core_surface.renderer_thread.wakeup.deinit();
    core_surface.io.mailbox = try termio.Mailbox.initSPSC(testing.allocator);
    defer core_surface.io.mailbox.deinit(testing.allocator);
    defer while (core_surface.io.mailbox.spsc.queue.pop(global.io())) |msg| msg.deinit();

    const Key = struct { vk: u16, scancode: u8 };
    const ctrl: Key = .{ .vk = w32.VK_CONTROL, .scancode = 0x1D };
    const a: Key = .{ .vk = 'A', .scancode = 0x1E };
    const b: Key = .{ .vk = 'B', .scancode = 0x30 };
    const c: Key = .{ .vk = 'C', .scancode = 0x2E };
    const n: Key = .{ .vk = 'N', .scancode = 0x31 };
    const u: Key = .{ .vk = 'U', .scancode = 0x16 };
    const x: Key = .{ .vk = 'X', .scancode = 0x2D };
    const escape: Key = .{ .vk = w32.VK_ESCAPE, .scancode = 0x01 };
    const Event = struct { Key, input.Action };

    // Records are \x1b[Vk;Sc;Uc;Kd;Cs;Rc_, and Cs 8 is LEFT_CTRL_PRESSED.
    const ctrl_down = "\x1b[17;29;0;1;8;1_";
    const ctrl_up = "\x1b[17;29;0;0;0;1_";
    const a_down = "\x1b[65;30;1;1;8;1_";
    const a_up = "\x1b[65;30;0;0;8;1_";
    const b_down = "\x1b[66;48;2;1;8;1_";
    const b_up = "\x1b[66;48;0;0;8;1_";
    const c_down = "\x1b[67;46;99;1;0;1_";
    const c_up = "\x1b[67;46;0;0;0;1_";
    const u_down = "\x1b[85;22;117;1;0;1_";
    const u_up = "\x1b[85;22;0;0;0;1_";
    const x_down = "\x1b[88;45;120;1;0;1_";
    const x_up = "\x1b[88;45;0;0;0;1_";

    // Ctrl+A, the leader of every sequence. Modifier records are written at
    // once, so a dropped sequence never leaves Ctrl down for the program.
    const leader = [_]Event{ .{ ctrl, .press }, .{ a, .press }, .{ a, .release }, .{ ctrl, .release } };
    const Case = struct { events: []const Event, expected: []const u8 };
    for ([_]Case{
        // A key outside the sequence sends the leader first, as if unbound.
        .{
            .events = &(leader ++ [_]Event{ .{ x, .press }, .{ x, .release } }),
            .expected = ctrl_down ++ ctrl_up ++ a_down ++ a_up ++ x_down ++ x_up,
        },
        // A binding that completes the sequence consumes all of its keys.
        .{
            .events = &(leader ++ [_]Event{ .{ n, .press }, .{ n, .release } }),
            .expected = ctrl_down ++ ctrl_up ++ "N",
        },
        // end_key_sequence sends the keys before it, but not its own.
        .{
            .events = &(leader ++ [_]Event{ .{ escape, .press }, .{ escape, .release } }),
            .expected = ctrl_down ++ ctrl_up ++ a_down ++ a_up,
        },
        // A performable binding that cannot be performed acts as if unbound.
        .{
            .events = &(leader ++ [_]Event{ .{ c, .press }, .{ c, .release } }),
            .expected = ctrl_down ++ ctrl_up ++ a_down ++ a_up ++ c_down ++ c_up,
        },
        // An unconsumed binding runs its action, then sends every key.
        .{
            .events = &(leader ++ [_]Event{ .{ u, .press }, .{ u, .release } }),
            .expected = ctrl_down ++ ctrl_up ++ "U" ++ a_down ++ a_up ++ u_down ++ u_up,
        },
        // Each leader of a nested sequence is sent, in order.
        .{
            .events = &[_]Event{
                .{ ctrl, .press }, .{ a, .press },   .{ a, .release },
                .{ b, .press },    .{ b, .release }, .{ ctrl, .release },
                .{ x, .press },    .{ x, .release },
            },
            .expected = ctrl_down ++ ctrl_up ++ a_down ++ a_up ++ b_down ++ b_up ++ x_down ++ x_up,
        },
        // A leader still down when the sequence ends is released afterwards.
        .{
            .events = &[_]Event{
                .{ ctrl, .press }, .{ a, .press },   .{ ctrl, .release },
                .{ x, .press },    .{ a, .release }, .{ x, .release },
            },
            .expected = ctrl_down ++ ctrl_up ++ a_down ++ x_down ++ "\x1b[65;30;0;0;0;1_" ++ x_up,
        },
        // A key pressed before the sequence started is not held with it.
        .{
            .events = &[_]Event{
                .{ x, .press },   .{ ctrl, .press }, .{ a, .press },
                .{ x, .release }, .{ a, .release },  .{ ctrl, .release },
                .{ n, .press },   .{ n, .release },
            },
            .expected = x_down ++ ctrl_down ++ "\x1b[88;45;0;0;8;1_" ++ ctrl_up ++ "N",
        },
    }, 0..) |case, index| {
        errdefer std.debug.print("failing key sequence case: {d}\n", .{index});
        for (case.events) |event| {
            const key, const action = event;
            Native.down.setValue(if (key.vk == w32.VK_CONTROL) w32.VK_LCONTROL else key.vk, action == .press);
            surface.handleKeyEventWithNative(key.vk, (@as(isize, key.scancode) << 16) | 1, action, Native);
        }
        try testing.expectEqual(@as(usize, 0), Native.down.count());
        try testing.expect(core_surface.keyboard.sequence_set == null);

        var written: std.ArrayList(u8) = .empty;
        defer written.deinit(testing.allocator);
        while (core_surface.io.mailbox.spsc.queue.pop(global.io())) |msg| {
            defer msg.deinit();
            switch (msg) {
                .write_small => |write| try written.appendSlice(testing.allocator, write.data[0..write.len]),
                .write_alloc => |write| try written.appendSlice(testing.allocator, write.data),
                else => return error.UnexpectedInput,
            }
        }
        try testing.expectEqualStrings(case.expected, written.items);
    }
}

test "a pane whose program exits during the unsafe paste prompt closes after the key event" {
    const testing = std.testing;
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;

    // Ctrl+Shift+V held down, independent of the desktop's keyboard.
    const Native = struct {
        const down = [_]u16{ w32.VK_SHIFT, w32.VK_LSHIFT, w32.VK_CONTROL, w32.VK_LCONTROL, 'V' };

        fn GetKeyState(vk: i32) i16 {
            for (down) |key| if (vk == key) return std.math.minInt(i16);
            return 0;
        }

        fn GetKeyboardState(keys: *[256]u8) i32 {
            @memset(keys, 0);
            for (down) |key| keys[key] = 0x80;
            return 1;
        }

        fn ToUnicode(_: u32, _: u32, _: *const [256]u8, _: [*]u16, _: i32, _: u32) i32 {
            return 0;
        }
    };

    // Stands in for the unsafe paste confirmation, whose modal loop
    // dispatches the pane's messages while it is open. The pane's program
    // exits meanwhile: the loop delivers the exit to the core, as App.tick
    // does, and then dispatches whatever that queued for the pane.
    const Dialog = struct {
        var surface: *Surface = undefined;
        var asked: usize = 0;
        var pane_open = false;

        fn answer(_: apprt.ClipboardRequest) Clipboard.Decision {
            asked += 1;
            const window = surface.parent_window;
            const core_app = surface.app.core_app;
            const hwnd = surface.hwnd.?;
            surface.core_surface.handleMessage(.{ .child_exited = .{
                .exit_code = 0,
                .runtime_ms = 60_000,
            } }) catch unreachable;
            var msg: w32.MSG = undefined;
            while (w32.PeekMessageW(&msg, hwnd, 0, 0, w32.PM_REMOVE) != 0) _ = w32.DispatchMessageW(&msg);
            pane_open = window.findTabIndex(surface) != null;
            // A released pane leaves the app, as Surface.deinit does for an
            // initialized core surface, so the key event goes on as in the app.
            if (!pane_open) if (std.mem.indexOfScalar(*Surface, core_app.surfaces.items, surface)) |i| {
                _ = core_app.surfaces.swapRemove(i);
            };
            return .{};
        }
    };

    // A hidden pane HWND whose class routes to the real surfaceWndProc.
    const instance = w32.GetModuleHandleW(null) orelse return error.Win32Error;
    const class = wide("GhosttyPasteCloseTest");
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
    const container = w32.CreateWindowExW(0, wide("STATIC"), wide(""), 0, 0, 0, 1, 1, null, null, instance, null) orelse
        return error.Win32Error;
    defer _ = w32.DestroyWindow(container);
    const hwnd = w32.CreateWindowExW(0, class, wide(""), w32.WS_CHILD, 0, 0, 1, 1, container, null, instance, null) orelse
        return error.Win32Error;

    var core_app: @import("../../App.zig") = undefined;
    core_app.alloc = testing.allocator;
    core_app.surfaces = .empty;
    defer core_app.surfaces.deinit(testing.allocator);
    var app: App = undefined;
    app.core_app = &core_app;
    app.initCloseStateForTest();
    app.selection_clipboard = .{};
    defer app.selection_clipboard.deinit();
    // A newline makes the paste unsafe, so the core asks to confirm it.
    try app.selection_clipboard.write(testing.allocator, &.{.{ .mime = "text/plain", .data = "echo hi\n" }});
    // Without an HWND, the window draws no pane status.
    var window: Window = .{ .app = &app };
    const surface = try testing.allocator.create(Surface);
    surface.* = .{ .app = &app, .parent_window = &window, .hwnd = hwnd, .core_surface_ready = true };
    const SplitTree = @import("../../datastruct/split_tree.zig").SplitTree(Surface);
    window.tab_trees[0] = SplitTree.init(testing.allocator, surface) catch |err| {
        testing.allocator.destroy(surface);
        return err;
    };
    window.tab_active_surface[0] = surface;
    window.tab_count = 1;
    // Closing the tab releases the pane's last reference, which frees it.
    defer if (window.findTabIndex(surface) != null) window.closeTab(surface);
    _ = w32.SetWindowLongPtrW(hwnd, w32.GWLP_USERDATA, @bitCast(@intFromPtr(surface)));
    try core_app.surfaces.append(testing.allocator, surface);

    {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var config: configpkg.Config = .{};
        try config.keybind.parseCLI(arena.allocator(), "ctrl+shift+v=paste_from_selection");
        const cs = &surface.core_surface;
        cs.id = 1;
        cs.alloc = testing.allocator;
        cs.app = &core_app;
        cs.rt_app = &app;
        cs.rt_surface = surface;
        cs.mouse = .{};
        cs.keyboard = .{};
        defer cs.keyboard.deinit(testing.allocator);
        cs.pressed_key = null;
        cs.inspector = null;
        cs.child_exited = false;
        cs.readonly = false;
        cs.config = try .init(testing.allocator, &config);
        defer cs.config.deinit();
        cs.io.terminal = try terminal.Terminal.init(global.io(), testing.allocator, .{ .cols = 8, .rows = 2 });
        defer cs.io.terminal.deinit(testing.allocator);
        // ConPTY requests Win32 Input Mode for its sessions.
        cs.io.terminal.modes.set(.win32_input, true);
        var mutex: std.Io.Mutex = .init;
        cs.renderer_state = .{ .mutex = &mutex, .terminal = &cs.io.terminal };
        cs.renderer_thread.wakeup = try global.xev.Async.init();
        defer cs.renderer_thread.wakeup.deinit();
        cs.io.mailbox = try termio.Mailbox.initSPSC(testing.allocator);
        defer cs.io.mailbox.deinit(testing.allocator);
        defer while (cs.io.mailbox.spsc.queue.pop(global.io())) |msg| msg.deinit();

        Dialog.surface = surface;
        Clipboard.test_answer = &Dialog.answer;
        defer Clipboard.test_answer = null;
        surface.handleKeyEventWithNative('V', (0x2F << 16) | 1, .press, Native);

        try testing.expectEqual(@as(usize, 1), Dialog.asked);
        try testing.expect(cs.child_exited);
        // The pane outlives the dialog's loop and the rest of the key event.
        try testing.expect(Dialog.pane_open);
        try testing.expect(window.findTabIndex(surface) != null);
        // The paste binding consumed the key, and the dismissed paste was not sent.
        const written = cs.io.mailbox.spsc.queue.pop(global.io());
        defer if (written) |msg| msg.deinit();
        try testing.expect(written == null);
    }

    // Afterwards, the close the core requested is queued once, and it
    // closes the pane.
    var queued: w32.MSG = undefined;
    try testing.expect(w32.PeekMessageW(&queued, hwnd, w32.WM_CLOSE, w32.WM_CLOSE, w32.PM_REMOVE) != 0);
    try testing.expectEqual(w32.WM_CLOSE, queued.message);
    // A WM_QUIT left pending would match any filter; leave it queued.
    var duplicate: w32.MSG = undefined;
    if (w32.PeekMessageW(&duplicate, hwnd, w32.WM_CLOSE, w32.WM_CLOSE, w32.PM_NOREMOVE) != 0)
        try testing.expect(duplicate.message != w32.WM_CLOSE);
    _ = w32.DispatchMessageW(&queued);
    try testing.expectEqual(@as(usize, 0), window.tab_count);
    try testing.expectEqual(@as(isize, 0), w32.GetWindowLongPtrW(hwnd, w32.GWLP_USERDATA));
}

/// Test helper: add a tab to `window` whose only pane has no terminal and
/// whose program has exited, so that closing it asks nothing. The pane is
/// registered with the core app like an initialized pane, and releasing it
/// frees it. Surface.deinit leaves the core app's list only for an
/// initialized core surface, so the test removes a released pane itself.
/// `hwnd`, if any, is the pane's window.
fn addExitedPaneTab(window: *Window, hwnd: ?w32.HWND) !*Surface {
    const alloc = std.testing.allocator;
    const Tree = @import("../../datastruct/split_tree.zig").SplitTree(Surface);
    const core_app = window.app.core_app;
    const pane = try alloc.create(Surface);
    pane.* = .{
        .app = window.app,
        .parent_window = window,
        .hwnd = hwnd,
        .core_surface_ready = true,
        // The test windows stay hidden, so a layout pass, as when another
        // tab closes, finds the pane occluded already and leaves the core
        // surface it lacks alone.
        .last_reported_visible = false,
    };
    const cs = &pane.core_surface;
    cs.id = @intFromPtr(pane);
    cs.app = core_app;
    cs.rt_app = window.app;
    cs.rt_surface = pane;
    cs.inspector = null;
    cs.readonly = false;
    cs.child_exited = true;
    core_app.surfaces.append(alloc, pane) catch |err| {
        alloc.destroy(pane);
        return err;
    };
    window.tab_trees[window.tab_count] = Tree.init(alloc, pane) catch |err| {
        _ = core_app.surfaces.pop();
        alloc.destroy(pane);
        return err;
    };
    window.tab_active_surface[window.tab_count] = pane;
    window.tab_count += 1;
    if (hwnd) |h| _ = w32.SetWindowLongPtrW(h, w32.GWLP_USERDATA, @bitCast(@intFromPtr(pane)));
    return pane;
}

/// Test fixture: the KeyBindingTest pane as the only pane of the first tab
/// of a hidden window, with a pane HWND that the real window procedure
/// handles. Further tabs each hold a pane whose program has exited. The
/// fixture keeps its own reference to the key pane, so a close that releases
/// the pane during a key event leaves it allocated for the test to report.
const WindowKeyTest = struct {
    const alloc = std.testing.allocator;
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    const class = wide("GhosttyWindowKeyTest");
    const Tree = @import("../../datastruct/split_tree.zig").SplitTree(Surface);

    keys: KeyBindingTest,
    instance: w32.HINSTANCE,
    parent: w32.HWND,
    hwnd: w32.HWND,

    fn init(self: *WindowKeyTest, keybinds: []const []const u8, tabs: usize) !void {
        try self.keys.init(keybinds);
        errdefer self.keys.deinit();
        const pane = self.keys.surface;
        // Closing a pane or the window asks nothing.
        pane.core_surface.config.confirm_close_surface = .false;
        // Closing a tab updates the tab bar and lays out the tab that
        // remains. The pane fills the window at the size of its screen, and
        // the window stays hidden, so the pane is occluded already. Its
        // renderer, which the fixture lacks, hears nothing.
        self.keys.app.config.@"window-show-tab-bar" = .never;
        pane.last_reported_visible = false;
        // Then it focuses the pane, which has focus already.
        pane.core_surface.focused = true;
        pane.core_surface.renderer_focus_delivered = true;
        // With an HWND, modifier changes read the pointer's cell, so the
        // size matches the 8x2 terminal.
        pane.core_surface.size = .{
            .screen = .{ .width = 64, .height = 32 },
            .cell = .{ .width = 8, .height = 16 },
            .padding = .{},
        };

        self.instance = w32.GetModuleHandleW(null) orelse return error.Win32Error;
        if (w32.RegisterClassExW(&.{
            .cbSize = @sizeOf(w32.WNDCLASSEXW),
            .style = 0,
            .lpfnWndProc = &App.surfaceWndProc,
            .cbClsExtra = 0,
            .cbWndExtra = 0,
            .hInstance = self.instance,
            .hIcon = null,
            .hCursor = null,
            .hbrBackground = null,
            .lpszMenuName = null,
            .lpszClassName = class,
            .hIconSm = null,
        }) == 0) return error.Win32Error;
        errdefer _ = w32.UnregisterClassW(class, self.instance);
        const width: i32 = @intCast(pane.core_surface.size.screen.width);
        const height: i32 = @intCast(pane.core_surface.size.screen.height);
        self.parent = w32.CreateWindowExW(0, wide("STATIC"), wide(""), w32.WS_POPUP, 0, 0, width, height, null, null, self.instance, null) orelse
            return error.Win32Error;
        errdefer _ = w32.DestroyWindow(self.parent);
        self.hwnd = w32.CreateWindowExW(0, class, wide(""), w32.WS_CHILD, 0, 0, width, height, self.parent, null, self.instance, null) orelse
            return error.Win32Error;
        pane.hwnd = self.hwnd;
        _ = w32.SetWindowLongPtrW(self.hwnd, w32.GWLP_USERDATA, @bitCast(@intFromPtr(pane)));
        errdefer _ = w32.SetWindowLongPtrW(self.hwnd, w32.GWLP_USERDATA, 0);

        self.keys.window = .{ .app = &self.keys.app, .hwnd = self.parent };
        const window = &self.keys.window;
        errdefer self.keys.core_app.surfaces.deinit(alloc);
        errdefer self.releaseTabs();
        try self.keys.core_app.surfaces.append(alloc, pane);
        _ = try pane.ref(alloc);
        window.tab_trees[0] = try Tree.init(alloc, pane);
        window.tab_active_surface[0] = pane;
        window.tab_count = 1;
        for (1..tabs) |_| _ = try addExitedPaneTab(window, null);
    }

    /// Release the tabs the window still holds. The key pane stays
    /// allocated through the fixture's reference.
    fn releaseTabs(self: *WindowKeyTest) void {
        const window = &self.keys.window;
        const count = window.tab_count;
        window.tab_count = 0;
        for (window.tab_trees[0..count]) |*tree| tree.deinit();
    }

    fn deinit(self: *WindowKeyTest) void {
        self.releaseTabs();
        _ = w32.SetWindowLongPtrW(self.hwnd, w32.GWLP_USERDATA, 0);
        // Window.close may have destroyed both already.
        _ = w32.DestroyWindow(self.parent);
        _ = w32.UnregisterClassW(class, self.instance);
        self.keys.core_app.surfaces.deinit(alloc);
        self.keys.deinit();
    }

    fn send(self: *WindowKeyTest, events: []const KeyBindingTest.Event) void {
        self.keys.send(events);
    }

    /// Press Ctrl+Shift+V, which the tests bind to the action they check.
    fn pressBinding(self: *WindowKeyTest) void {
        const K = KeyBindingTest;
        self.keys.send(&.{ .{ K.ctrl, .press }, .{ K.shift, .press }, .{ K.v, .press } });
    }
};

test "a key sequence that ends in a closing binding ends while its pane stays open" {
    const testing = std.testing;
    const K = KeyBindingTest;
    const Case = struct { keybind: []const u8, tabs: usize };
    for ([_]Case{
        // Closes the other tab and keeps this pane.
        .{ .keybind = "ctrl+a>n=close_tab:other", .tabs = 2 },
        // Asks to close this pane once the key event ends. Cancelling the
        // close prompt keeps it.
        .{ .keybind = "ctrl+a>n=close_surface", .tabs = 1 },
    }) |case| {
        errdefer std.debug.print("failing keybind: {s}\n", .{case.keybind});
        var t: WindowKeyTest = undefined;
        try t.init(&.{case.keybind}, case.tabs);
        defer t.deinit();
        const pane = t.keys.surface;

        t.send(&.{
            .{ K.ctrl, .press },   .{ K.a, .press }, .{ K.a, .release },
            .{ K.ctrl, .release }, .{ K.n, .press }, .{ K.n, .release },
        });
        try testing.expectEqual(@as(usize, 1), t.keys.window.tab_count);
        try testing.expect(t.keys.window.findTabIndex(pane) == 0);
        // The program never sees the sequence's keys, and the pane status
        // no longer shows it.
        try t.keys.expectInput(K.record(K.ctrl, 0, .press, K.left_ctrl) ++ K.record(K.ctrl, 0, .release, 0));
        try testing.expectEqual(@as(usize, 0), pane.pane_status.sequence.items.len);
        try testing.expect(!pane.core_surface.keySequencePending());
        // The prompt is cancelled.
        var queued: w32.MSG = undefined;
        while (w32.PeekMessageW(&queued, t.hwnd, w32.WM_CLOSE, w32.WM_CLOSE, w32.PM_REMOVE) != 0) {}

        // An abandoned sequence later sends its own leader only.
        t.send(&.{
            .{ K.ctrl, .press },   .{ K.a, .press }, .{ K.a, .release },
            .{ K.ctrl, .release }, .{ K.k, .press }, .{ K.k, .release },
        });
        try t.keys.expectInput(K.record(K.ctrl, 0, .press, K.left_ctrl) ++ K.record(K.ctrl, 0, .release, 0) ++
            K.record(K.a, 1, .press, K.left_ctrl) ++ K.record(K.a, 0, .release, K.left_ctrl) ++
            K.record(K.k, 'k', .press, 0) ++ K.record(K.k, 0, .release, 0));
    }
}

test "Win32 Input Mode writes lock keys without treating them as typing" {
    const testing = std.testing;
    const K = KeyBindingTest;
    const caps_lock: K.Key = .{ .vk = w32.VK_CAPITAL, .scancode = 0x3A };
    const num_lock: K.Key = .{ .vk = w32.VK_NUMLOCK, .scancode = 0x45 };
    const scroll_lock: K.Key = .{ .vk = w32.VK_SCROLL, .scancode = 0x46 };
    // Typing clears the selection, and closes a pane whose program exited
    // (wait-after-command keeps it open). Lock keys type nothing, and the
    // legacy encoding writes nothing for them.
    for ([_]bool{ false, true }) |child_exited| {
        errdefer std.debug.print("failing child_exited: {}\n", .{child_exited});
        var t: WindowKeyTest = undefined;
        try t.init(&.{}, 1);
        defer t.deinit();
        const cs = &t.keys.surface.core_surface;
        cs.config.selection_clear_on_typing = true;
        cs.child_exited = child_exited;
        const screen = cs.io.terminal.screens.active;
        try screen.select(terminal.Selection.init(
            screen.pages.pin(.{ .active = .{ .x = 0, .y = 0 } }).?,
            screen.pages.pin(.{ .active = .{ .x = 3, .y = 0 } }).?,
            false,
        ));

        t.send(&.{
            .{ caps_lock, .press },   .{ caps_lock, .release },
            .{ num_lock, .press },    .{ num_lock, .release },
            .{ scroll_lock, .press }, .{ scroll_lock, .release },
        });
        // The program still receives them.
        try t.keys.expectInput(K.record(caps_lock, 0, .press, 0) ++ K.record(caps_lock, 0, .release, 0) ++
            K.record(num_lock, 0, .press, 0) ++ K.record(num_lock, 0, .release, 0) ++
            K.record(scroll_lock, 0, .press, 0) ++ K.record(scroll_lock, 0, .release, 0));
        try testing.expect(screen.selection != null);
        // A WM_QUIT left pending would match any filter; leave it queued.
        var queued: w32.MSG = undefined;
        if (w32.PeekMessageW(&queued, t.hwnd, w32.WM_CLOSE, w32.WM_CLOSE, w32.PM_NOREMOVE) != 0)
            try testing.expect(queued.message != w32.WM_CLOSE);
        try testing.expectEqual(@as(usize, 1), t.keys.window.tab_count);
    }
}

test "Win32 Input Mode closes an exited pane once for a key and the text a modal loop translated" {
    const testing = std.testing;
    const K = KeyBindingTest;
    var t: WindowKeyTest = undefined;
    try t.init(&.{}, 1);
    defer t.deinit();
    const pane = t.keys.surface;
    // wait-after-command keeps the pane open after its program exited.
    pane.core_surface.child_exited = true;

    // A modal loop other than App.run, like an unowned message box, calls
    // TranslateMessage for the key-down, so its WM_CHAR follows.
    t.send(&.{.{ K.x, .press }});
    pane.handleCharEvent('x');
    try t.keys.expectInput("");

    // The close is queued once, and it closes the tab.
    var queued: w32.MSG = undefined;
    try testing.expect(w32.PeekMessageW(&queued, t.hwnd, w32.WM_CLOSE, w32.WM_CLOSE, w32.PM_REMOVE) != 0);
    try testing.expectEqual(w32.WM_CLOSE, queued.message);
    // A WM_QUIT left pending would match any filter; leave it queued.
    var duplicate: w32.MSG = undefined;
    if (w32.PeekMessageW(&duplicate, t.hwnd, w32.WM_CLOSE, w32.WM_CLOSE, w32.PM_NOREMOVE) != 0)
        try testing.expect(duplicate.message != w32.WM_CLOSE);
    _ = w32.DispatchMessageW(&queued);
    try testing.expectEqual(@as(usize, 0), t.keys.window.tab_count);
}

test "key messages that a binding's modal loop dispatches wait until the key event ends" {
    const testing = std.testing;
    const K = KeyBindingTest;
    const Dialog = struct {
        const a_down: isize = (@as(isize, K.a.scancode) << 16) | 1;
        const a_up: isize = a_down | 0xC0000000;
        var hwnd: w32.HWND = undefined;
        var copy = false;

        fn answer(_: apprt.ClipboardRequest) Clipboard.Decision {
            // The dialog's loop dispatches the messages queued for the pane.
            // A message loop other than App.run that dispatched V translated
            // it into a WM_CHAR copy first.
            if (copy) _ = w32.SendMessageW(hwnd, w32.WM_CHAR, 'v', 1);
            // Text typed after V, and a key that the dialog's loop translated.
            _ = w32.SendMessageW(hwnd, w32.WM_CHAR, 'z', 1);
            _ = w32.SendMessageW(hwnd, w32.WM_KEYDOWN, 'A', a_down);
            _ = w32.SendMessageW(hwnd, w32.WM_CHAR, 'a', a_down);
            _ = w32.SendMessageW(hwnd, w32.WM_KEYUP, 'A', a_up);
            return .{};
        }
    };
    for ([_]bool{ false, true }) |copy| {
        errdefer std.debug.print("failing copy: {}\n", .{copy});
        var t: WindowKeyTest = undefined;
        try t.init(&.{"v=paste_from_selection"}, 1);
        defer t.deinit();
        const app = &t.keys.app;
        app.selection_clipboard = .{};
        defer app.selection_clipboard.deinit();
        // A newline makes the paste unsafe, so the core asks to confirm it.
        try app.selection_clipboard.write(testing.allocator, &.{.{ .mime = "text/plain", .data = "echo hi\n" }});
        Dialog.hwnd = t.hwnd;
        Dialog.copy = copy;
        Clipboard.test_answer = &Dialog.answer;
        defer Clipboard.test_answer = null;

        // The binding consumed V, the paste was cancelled, and nothing was
        // typed meanwhile.
        t.send(&.{.{ K.v, .press }});
        try t.keys.expectInput("");

        // One message replays the rest. No key message is posted again for
        // a message loop to translate a second time.
        var msg: w32.MSG = undefined;
        try testing.expect(w32.PeekMessageW(&msg, t.hwnd, Surface.WM_REPLAY_KEY_MESSAGES, Surface.WM_REPLAY_KEY_MESSAGES, w32.PM_REMOVE) != 0);
        // A WM_QUIT left pending would match any filter; leave it queued.
        if (w32.PeekMessageW(&msg, t.hwnd, w32.WM_KEYDOWN, w32.WM_SYSDEADCHAR, w32.PM_NOREMOVE) != 0)
            try testing.expectEqual(w32.WM_QUIT, msg.message);

        // The modal loop of another key's binding can dispatch the message.
        // The messages wait until that key event ends.
        t.keys.surface.input_event_depth += 1;
        t.keys.surface.replayKeyMessagesWithNative(K.Keyboard);
        try t.keys.expectInput("");
        t.keys.surface.input_event_depth -= 1;

        // In order: z is typed, A is written, and its copy is dropped.
        t.keys.surface.replayKeyMessagesWithNative(K.Keyboard);
        try t.keys.expectInput(K.unit('z') ++ K.record(K.a, 'a', .press, 0) ++ K.record(K.a, 0, .release, 0));
    }
}

test "a full buffer of deferred key messages keeps every key-up" {
    const testing = std.testing;
    var app: App = undefined;
    const surface = try testing.allocator.create(Surface);
    defer testing.allocator.destroy(surface);
    surface.* = .{ .app = &app };
    // A modal loop dispatches messages during an input event.
    surface.input_event_depth = 1;
    const messages = &surface.deferred_key_messages;
    for (0..messages.len) |i| try testing.expect(surface.deferKeyMessage(if (i % 2 == 0) .press else .char, i, 0));

    // A key-up takes the place of the latest key-down or character.
    try testing.expect(surface.deferKeyMessage(.release, 100, 0));
    try testing.expectEqual(messages.len, surface.deferred_key_message_count);
    try testing.expect(messages[messages.len - 1].kind == .release);
    try testing.expectEqual(@as(usize, 100), messages[messages.len - 1].wparam);
    try testing.expectEqual(@as(usize, messages.len - 2), messages[messages.len - 2].wparam);

    // Further key-downs and characters are dropped.
    try testing.expect(surface.deferKeyMessage(.press, 200, 0));
    try testing.expect(surface.deferKeyMessage(.char, 201, 0));
    try testing.expectEqual(@as(usize, 100), messages[messages.len - 1].wparam);

    // Each key-up keeps its place, after the earlier ones.
    try testing.expect(surface.deferKeyMessage(.release, 101, 0));
    try testing.expectEqual(@as(usize, 100), messages[messages.len - 2].wparam);
    try testing.expectEqual(@as(usize, 101), messages[messages.len - 1].wparam);
}

test "a binding that closes its own tab keeps the pane open until the key event ends" {
    const testing = std.testing;
    const K = KeyBindingTest;
    var t: WindowKeyTest = undefined;
    try t.init(&.{ "ctrl+shift+v=close_tab:this", "chain=text:x" }, 1);
    defer t.deinit();
    const window = &t.keys.window;

    // The binding's chain goes on after the close, on the open pane.
    t.pressBinding();
    try testing.expect(window.findTabIndex(t.keys.surface) != null);
    try t.keys.expectInput(K.record(K.ctrl, 0, .press, K.left_ctrl) ++
        K.record(K.shift, 0, .press, K.left_ctrl | K.shift_pressed) ++ "x");

    // Afterwards, the close is queued once, and it closes the tab.
    var queued: w32.MSG = undefined;
    try testing.expect(w32.PeekMessageW(&queued, t.hwnd, w32.WM_CLOSE, w32.WM_CLOSE, w32.PM_REMOVE) != 0);
    try testing.expectEqual(w32.WM_CLOSE, queued.message);
    // A WM_QUIT left pending would match any filter; leave it queued.
    var duplicate: w32.MSG = undefined;
    if (w32.PeekMessageW(&duplicate, t.hwnd, w32.WM_CLOSE, w32.WM_CLOSE, w32.PM_NOREMOVE) != 0)
        try testing.expect(duplicate.message != w32.WM_CLOSE);
    _ = w32.DispatchMessageW(&queued);
    try testing.expectEqual(@as(usize, 0), window.tab_count);
}

test "a binding that closes its window keeps every pane open until the key event ends" {
    const testing = std.testing;
    var t: WindowKeyTest = undefined;
    try t.init(&.{"ctrl+shift+v=close_window"}, 2);
    defer t.deinit();
    const window = &t.keys.window;

    t.pressBinding();
    try testing.expectEqual(@as(usize, 2), window.tab_count);
    try testing.expect(window.findTabIndex(t.keys.surface) == 0);

    // Afterwards, the window procedure is asked to retry the close, which
    // closes both tabs now. The STATIC window stands in for it.
    var queued: w32.MSG = undefined;
    try testing.expect(w32.PeekMessageW(&queued, t.parent, Window.WM_CLOSE_DEFERRED, Window.WM_CLOSE_DEFERRED, w32.PM_REMOVE) != 0);
    try testing.expectEqual(Window.WM_CLOSE_DEFERRED, queued.message);
    try testing.expect(window.close_deferred);
    window.closeOrDefer();
    try testing.expectEqual(@as(usize, 0), window.tab_count);
}

test "an all: close_window closes every window once their panes' input events end" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    var core_app: @import("../../App.zig") = undefined;
    core_app.alloc = alloc;
    core_app.surfaces = .empty;
    defer core_app.surfaces.deinit(alloc);
    var app: App = undefined;
    app.core_app = &core_app;
    app.initCloseStateForTest();
    var windows: [2]Window = undefined;
    for (&windows, 0..) |*window, i| {
        errdefer for (windows[0..i]) |*w| {
            _ = w32.DestroyWindow(w.hwnd.?);
        };
        const hwnd = w32.CreateWindowExW(0, wide("STATIC"), wide(""), 0, 0, 0, 1, 1, null, null, null, null) orelse
            return error.Win32Error;
        window.* = .{ .app = &app, .hwnd = hwnd };
    }
    defer for (&windows) |*window| {
        const count = window.tab_count;
        window.tab_count = 0;
        for (window.tab_trees[0..count]) |*tree| tree.deinit();
        // Window.close may have destroyed it already.
        _ = w32.DestroyWindow(window.hwnd.?);
    };

    // The first window's pane waits in a modal dialog inside an input
    // event, like the unsafe paste confirmation. The second window holds
    // two tabs, so closing it frees two panes while the core loops over
    // its surfaces.
    const waiting = try addExitedPaneTab(&windows[0], null);
    waiting.input_event_depth = 1;
    const closing = [_]*Surface{
        try addExitedPaneTab(&windows[1], null),
        try addExitedPaneTab(&windows[1], null),
    };

    // Released panes leave the core app's list as Window.close destroys
    // their window, before it returns.
    const Removal = struct {
        core_app: *@import("../../App.zig"),
        panes: []const *Surface,
        const Proc = *const fn (w32.HWND, u32, usize, isize, usize, usize) callconv(.winapi) isize;
        extern "comctl32" fn SetWindowSubclass(w32.HWND, Proc, usize, usize) callconv(.winapi) i32;
        extern "comctl32" fn RemoveWindowSubclass(w32.HWND, Proc, usize) callconv(.winapi) i32;
        extern "comctl32" fn DefSubclassProc(w32.HWND, u32, usize, isize) callconv(.winapi) isize;
        fn proc(hwnd: w32.HWND, msg: u32, wp: usize, lp: isize, _: usize, data: usize) callconv(.winapi) isize {
            if (msg == w32.WM_DESTROY) {
                const self: *const @This() = @ptrFromInt(data);
                for (self.panes) |pane| {
                    const i = std.mem.indexOfScalar(*Surface, self.core_app.surfaces.items, pane) orelse continue;
                    _ = self.core_app.surfaces.swapRemove(i);
                }
                _ = RemoveWindowSubclass(hwnd, proc, 1);
            }
            return DefSubclassProc(hwnd, msg, wp, lp);
        }
    };
    const removals = [_]Removal{
        .{ .core_app = &core_app, .panes = &.{waiting} },
        .{ .core_app = &core_app, .panes = &closing },
    };
    for (&windows, &removals) |*window, *removal|
        try testing.expect(Removal.SetWindowSubclass(window.hwnd.?, Removal.proc, 1, @intFromPtr(removal)) != 0);

    // An all: binding typed into another window performs this, and so does
    // a global: one.
    try core_app.performAllAction(&app, .close_window);
    try testing.expectEqual(@as(usize, 0), windows[1].tab_count);
    try testing.expectEqual(@as(usize, 1), windows[0].tab_count);
    try testing.expectEqualSlices(*Surface, &.{waiting}, core_app.surfaces.items);

    // The first window closes once the dialog returns and the event ends.
    try testing.expect(!waiting.endInputEvent());
    var queued: w32.MSG = undefined;
    try testing.expect(w32.PeekMessageW(&queued, windows[0].hwnd.?, Window.WM_CLOSE_DEFERRED, Window.WM_CLOSE_DEFERRED, w32.PM_REMOVE) != 0);
    try testing.expectEqual(Window.WM_CLOSE_DEFERRED, queued.message);
    windows[0].closeOrDefer();
    try testing.expectEqual(@as(usize, 0), windows[0].tab_count);
    try testing.expectEqual(@as(usize, 0), core_app.surfaces.items.len);
}

test "closing a tab whose pane is in an input event waits for the event" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    var core_app: @import("../../App.zig") = undefined;
    core_app.alloc = alloc;
    core_app.surfaces = .empty;
    defer core_app.surfaces.deinit(alloc);
    var app: App = undefined;
    app.core_app = &core_app;
    app.initCloseStateForTest();
    // The surviving tab is selected again, which consults the tab bar.
    app.config.@"window-show-tab-bar" = .never;

    // A pane HWND whose class routes to the real surfaceWndProc.
    const instance = w32.GetModuleHandleW(null) orelse return error.Win32Error;
    const class = wide("GhosttyTabCloseTest");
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
    const parent = w32.CreateWindowExW(0, wide("STATIC"), wide(""), 0, 0, 0, 1, 1, null, null, instance, null) orelse
        return error.Win32Error;
    defer _ = w32.DestroyWindow(parent);
    const hwnd = w32.CreateWindowExW(0, class, wide(""), w32.WS_CHILD, 0, 0, 1, 1, parent, null, instance, null) orelse
        return error.Win32Error;

    var window: Window = .{ .app = &app, .hwnd = parent };
    defer {
        const count = window.tab_count;
        window.tab_count = 0;
        for (window.tab_trees[0..count]) |*tree| tree.deinit();
    }
    const kept = try addExitedPaneTab(&window, null);
    // This pane waits in a modal dialog inside an input event.
    const waiting = try addExitedPaneTab(&window, hwnd);
    waiting.input_event_depth = 1;

    window.closeTabMode(.other, kept);
    try testing.expectEqual(@as(usize, 2), window.tab_count);
    try testing.expect(window.findTabIndex(waiting) == 1);

    // Once the event ends, the pane's window procedure closes the tab.
    try testing.expect(!waiting.endInputEvent());
    var queued: w32.MSG = undefined;
    try testing.expect(w32.PeekMessageW(&queued, hwnd, WM_CLOSE_TAB, WM_CLOSE_TAB, w32.PM_REMOVE) != 0);
    try testing.expectEqual(WM_CLOSE_TAB, queued.message);
    _ = w32.DispatchMessageW(&queued);
    try testing.expectEqual(@as(usize, 1), window.tab_count);
    try testing.expect(window.findTabIndex(kept) == 0);
    // The released pane leaves the core app's list.
    _ = core_app.surfaces.swapRemove(std.mem.indexOfScalar(*Surface, core_app.surfaces.items, waiting).?);
}

/// Test fixture: a Surface in Win32 Input Mode with no window, the given
/// keybinds, and a stand-in keyboard, so that key, character and IME events
/// become terminal input without reading the desktop's keyboard.
const KeyBindingTest = struct {
    const alloc = std.testing.allocator;
    extern "user32" fn GetCursor() callconv(.winapi) ?w32.HCURSOR;

    /// The stand-in keyboard. Letters type themselves, or a control character
    /// with Ctrl. With `dead_grave` set, ` is a dead grave accent, as on the
    /// US-International layout: like Windows, ToUnicode keeps it pending,
    /// composes it with e, and types it before any other character. Flag 4
    /// (Windows 10 1607 and later) leaves that state alone.
    const Keyboard = struct {
        /// The keys held down. Ctrl and Shift are held by side.
        var down: std.bit_set.Static(256) = .empty;
        var dead_grave = false;
        /// The dead key that ToUnicode keeps pending for the thread.
        var dead_key = false;

        fn GetKeyState(vk: i32) i16 {
            const held = switch (vk) {
                w32.VK_CONTROL => down.isSet(w32.VK_LCONTROL) or down.isSet(w32.VK_RCONTROL),
                w32.VK_SHIFT => down.isSet(w32.VK_LSHIFT) or down.isSet(w32.VK_RSHIFT),
                else => down.isSet(@intCast(vk)),
            };
            return if (held) std.math.minInt(i16) else 0;
        }

        fn GetKeyboardState(keys: *[256]u8) i32 {
            for (keys, 0..) |*state, vk| state.* = if (down.isSet(vk)) 0x80 else 0;
            keys[w32.VK_CONTROL] = keys[w32.VK_LCONTROL] | keys[w32.VK_RCONTROL];
            keys[w32.VK_SHIFT] = keys[w32.VK_LSHIFT] | keys[w32.VK_RSHIFT];
            return 1;
        }

        fn ToUnicode(vk: u32, _: u32, keys: *const [256]u8, buf: [*]u16, _: i32, flags: u32) i32 {
            const keep = flags & 4 != 0;
            const ctrl_down = keys[w32.VK_CONTROL] & 0x80 != 0;
            if (dead_grave and vk == w32.VK_OEM_3 and !ctrl_down) {
                buf[0] = '`';
                if (!dead_key) {
                    if (!keep) dead_key = true;
                    return -1;
                }
                buf[1] = '`';
                if (!keep) dead_key = false;
                return 2;
            }
            const char: u16 = switch (vk) {
                'A'...'Z' => @intCast(if (ctrl_down) vk - 'A' + 1 else vk - 'A' + 'a'),
                w32.VK_RETURN => if (ctrl_down) '\n' else '\r',
                w32.VK_ESCAPE => 0x1B,
                w32.VK_SPACE => ' ',
                w32.VK_OEM_3 => '`',
                else => return 0,
            };
            if (!dead_key) {
                buf[0] = char;
                return 1;
            }
            if (!keep) dead_key = false;
            switch (char) {
                'e' => {
                    buf[0] = 0xE8;
                    return 1;
                },
                ' ' => {
                    buf[0] = '`';
                    return 1;
                },
                else => {
                    buf[0] = '`';
                    buf[1] = char;
                    return 2;
                },
            }
        }
    };

    const Key = struct { vk: u16, scancode: u8, extended: bool = false };
    const ctrl: Key = .{ .vk = w32.VK_CONTROL, .scancode = 0x1D };
    const right_ctrl: Key = .{ .vk = w32.VK_CONTROL, .scancode = 0x1D, .extended = true };
    const shift: Key = .{ .vk = w32.VK_SHIFT, .scancode = 0x2A };
    const right_shift: Key = .{ .vk = w32.VK_SHIFT, .scancode = 0x36 };
    const a: Key = .{ .vk = 'A', .scancode = 0x1E };
    const b: Key = .{ .vk = 'B', .scancode = 0x30 };
    const e: Key = .{ .vk = 'E', .scancode = 0x12 };
    const k: Key = .{ .vk = 'K', .scancode = 0x25 };
    const l: Key = .{ .vk = 'L', .scancode = 0x26 };
    const m: Key = .{ .vk = 'M', .scancode = 0x32 };
    const n: Key = .{ .vk = 'N', .scancode = 0x31 };
    const v: Key = .{ .vk = 'V', .scancode = 0x2F };
    const x: Key = .{ .vk = 'X', .scancode = 0x2D };
    const enter: Key = .{ .vk = w32.VK_RETURN, .scancode = 0x1C };
    const escape: Key = .{ .vk = w32.VK_ESCAPE, .scancode = 0x01 };
    const backquote: Key = .{ .vk = w32.VK_OEM_3, .scancode = 0x29 };
    const f1: Key = .{ .vk = w32.VK_F1, .scancode = 0x3B };
    const Event = struct { Key, input.Action };

    /// Control key states in input records.
    const right_ctrl_pressed: u32 = 0x0004;
    const left_ctrl: u32 = 0x0008;
    const shift_pressed: u32 = 0x0010;
    const enhanced_key: u32 = 0x0100;

    /// The input record \x1b[Vk;Sc;Uc;Kd;Cs;Rc_ for a key event.
    inline fn record(comptime key: Key, comptime char: u16, comptime action: input.Action, comptime cs: u32) []const u8 {
        return std.fmt.comptimePrint("\x1b[{d};{d};{d};{d};{d};1_", .{
            key.vk, key.scancode, char, @intFromBool(action != .release), cs,
        });
    }

    /// The records for a UTF-16 unit that no key typed: a key-down and a key-up.
    inline fn unit(comptime char: u16) []const u8 {
        return std.fmt.comptimePrint("\x1b[0;0;{0d};1;0;1_\x1b[0;0;{0d};0;0;1_", .{char});
    }

    arena: std.heap.ArenaAllocator,
    core_app: @import("../../App.zig"),
    app: App,
    window: Window,
    mutex: std.Io.Mutex,
    cursor: ?w32.HCURSOR,
    surface: *Surface,

    fn init(self: *KeyBindingTest, keybinds: []const []const u8) !void {
        Keyboard.down = .empty;
        Keyboard.dead_grave = false;
        Keyboard.dead_key = false;
        self.arena = .init(alloc);
        errdefer self.arena.deinit();
        var config: configpkg.Config = .{};
        for (keybinds) |keybind| try config.keybind.parseCLI(self.arena.allocator(), keybind);

        self.core_app = undefined;
        self.core_app.alloc = alloc;
        self.core_app.surfaces = .empty;
        self.app = undefined;
        self.app.core_app = &self.core_app;
        self.app.initCloseStateForTest();
        // Without an HWND, the pane status that shows a sequence or a key
        // table is not drawn.
        self.window = undefined;
        self.window.hwnd = null;
        self.mutex = .init;
        // Modifier changes set the native cursor shape.
        self.cursor = GetCursor();

        const surface = try alloc.create(Surface);
        errdefer alloc.destroy(surface);
        surface.* = .{ .app = &self.app, .parent_window = &self.window, .core_surface_ready = true };
        const core_surface = &surface.core_surface;
        core_surface.id = 1;
        core_surface.alloc = alloc;
        // App-scoped binding actions such as ignore are performed by the app.
        core_surface.app = &self.core_app;
        core_surface.rt_app = &self.app;
        core_surface.rt_surface = surface;
        core_surface.mouse = .{};
        core_surface.keyboard = .{};
        core_surface.pressed_key = null;
        core_surface.inspector = null;
        core_surface.child_exited = false;
        core_surface.readonly = false;
        core_surface.config = try .init(alloc, &config);
        errdefer core_surface.config.deinit();
        core_surface.io.terminal = try terminal.Terminal.init(global.io(), alloc, .{ .cols = 8, .rows = 2 });
        errdefer core_surface.io.terminal.deinit(alloc);
        // ConPTY requests this mode for its sessions; the core key encoder is
        // silent while it is set.
        core_surface.io.terminal.modes.set(.win32_input, true);
        core_surface.renderer_state = .{ .mutex = &self.mutex, .terminal = &core_surface.io.terminal };
        core_surface.renderer_thread.wakeup = try global.xev.Async.init();
        errdefer core_surface.renderer_thread.wakeup.deinit();
        core_surface.io.mailbox = try termio.Mailbox.initSPSC(alloc);
        self.surface = surface;
    }

    fn deinit(self: *KeyBindingTest) void {
        const core_surface = &self.surface.core_surface;
        while (core_surface.io.mailbox.spsc.queue.pop(global.io())) |msg| msg.deinit();
        core_surface.io.mailbox.deinit(alloc);
        core_surface.renderer_thread.wakeup.deinit();
        core_surface.io.terminal.deinit(alloc);
        core_surface.keyboard.deinit(alloc);
        core_surface.config.deinit();
        self.surface.pane_status.deinit(alloc);
        alloc.destroy(self.surface);
        self.arena.deinit();
        _ = w32.SetCursor(self.cursor);
    }

    /// Deliver key events as the window procedure does. Windows reports a
    /// repeat as a key-down with the previous key state bit set.
    fn send(self: *const KeyBindingTest, events: []const Event) void {
        for (events) |event| {
            const key, const action = event;
            Keyboard.down.setValue(switch (key.vk) {
                w32.VK_CONTROL => if (key.extended) w32.VK_RCONTROL else w32.VK_LCONTROL,
                w32.VK_SHIFT => if (key.scancode == right_shift.scancode) w32.VK_RSHIFT else w32.VK_LSHIFT,
                else => key.vk,
            }, action != .release);
            const previous: isize = if (action == .repeat) 1 << 30 else 0;
            const extended: isize = if (key.extended) 1 << 24 else 0;
            const lparam = previous | extended | (@as(isize, key.scancode) << 16) | 1;
            self.surface.handleKeyEventWithNative(key.vk, lparam, if (action == .repeat) .press else action, Keyboard);
        }
    }

    /// Compare the bytes queued for the terminal program since the last call.
    fn expectInput(self: *const KeyBindingTest, expected: []const u8) !void {
        var actual: std.ArrayList(u8) = .empty;
        defer actual.deinit(alloc);
        while (self.surface.core_surface.io.mailbox.spsc.queue.pop(global.io())) |msg| {
            defer msg.deinit();
            switch (msg) {
                .write_small => |write| try actual.appendSlice(alloc, write.data[0..write.len]),
                .write_alloc => |write| try actual.appendSlice(alloc, write.data),
                else => return error.UnexpectedTerminalMessage,
            }
        }
        try std.testing.expectEqualStrings(expected, actual.items);
    }
};

test "the right Shift key is reported as itself" {
    const K = KeyBindingTest;
    var t: K = undefined;
    try t.init(&.{});
    defer t.deinit();
    // Outside Win32 Input Mode, the kitty keyboard protocol can report
    // modifier keys.
    const term = &t.surface.core_surface.io.terminal;
    term.modes.set(.win32_input, false);
    term.screens.active.kitty_keyboard.push(.{ .disambiguate = true, .report_all = true });
    // Windows sets the extended-key flag for neither Shift key. Their scan
    // codes tell them apart.
    t.send(&.{ .{ K.shift, .press }, .{ K.shift, .release }, .{ K.right_shift, .press }, .{ K.right_shift, .release } });
    try t.expectInput("\x1b[57441;2u\x1b[57447;2u");
}

test "Win32 Input Mode performs bindings on modifier keys" {
    const K = KeyBindingTest;
    {
        var t: K = undefined;
        try t.init(&.{ "shift+left_shift=text:S", "ctrl+physical:right_control=text:R" });
        defer t.deinit();

        // A modifier's own press carries its modifier. A binding that
        // consumes the key consumes its key-up too.
        t.send(&.{ .{ K.shift, .press }, .{ K.shift, .release } });
        try t.expectInput("S");

        // Right Ctrl is bound, Left Ctrl is not, and each key-up follows
        // its own key-down.
        t.send(&.{ .{ K.ctrl, .press }, .{ K.right_ctrl, .press }, .{ K.ctrl, .release }, .{ K.right_ctrl, .release } });
        try t.expectInput(K.record(K.ctrl, 0, .press, K.left_ctrl) ++ "R" ++
            K.record(K.ctrl, 0, .release, K.right_ctrl_pressed));
    }
    {
        var t: K = undefined;
        try t.init(&.{});
        defer t.deinit();

        // Both keys of a pair can be held at once. Windows sends no key-up
        // for the first Shift key released then, only for the second, so
        // both are released with it.
        t.send(&.{ .{ K.right_shift, .press }, .{ K.shift, .press } });
        K.Keyboard.down.unset(w32.VK_RSHIFT);
        t.send(&.{.{ K.shift, .release }});
        try t.expectInput(K.record(K.right_shift, 0, .press, K.shift_pressed) ++
            K.record(K.shift, 0, .press, K.shift_pressed) ++
            K.record(K.shift, 0, .release, 0) ++ K.record(K.right_shift, 0, .release, 0));
    }
}

test "a modifier key pressed during a key sequence leaves the sequence pending" {
    const testing = std.testing;
    const K = KeyBindingTest;
    const leader = [_]K.Event{ .{ K.ctrl, .press }, .{ K.a, .press }, .{ K.a, .release }, .{ K.ctrl, .release } };
    for ([_]bool{ true, false }) |win32_input| {
        errdefer std.debug.print("failing win32_input: {}\n", .{win32_input});
        var t: K = undefined;
        try t.init(&.{"ctrl+a>shift+x=text:X"});
        defer t.deinit();
        t.surface.core_surface.io.terminal.modes.set(.win32_input, win32_input);

        // Shift neither abandons nor flushes the sequence. Its records are
        // written at once, outside the sequence, like Ctrl's.
        t.send(&(leader ++ [_]K.Event{.{ K.shift, .press }}));
        try testing.expect(t.surface.core_surface.keySequencePending());
        t.send(&.{ .{ K.x, .press }, .{ K.x, .release }, .{ K.shift, .release } });
        try testing.expect(!t.surface.core_surface.keySequencePending());
        try t.expectInput(if (win32_input)
            K.record(K.ctrl, 0, .press, K.left_ctrl) ++ K.record(K.ctrl, 0, .release, 0) ++
                K.record(K.shift, 0, .press, K.shift_pressed) ++ "X" ++ K.record(K.shift, 0, .release, 0)
        else
            "X");
    }
}

test "Win32 Input Mode holds the repeats of a key that a pending key sequence holds" {
    const K = KeyBindingTest;
    var t: K = undefined;
    try t.init(&.{"shift+left_shift>x=text:X"});
    defer t.deinit();

    // Shift starts the sequence and repeats while it is held. The binding
    // consumes the sequence, so the program receives none of Shift's
    // records, and does not see it held.
    t.send(&.{ .{ K.shift, .press }, .{ K.shift, .repeat }, .{ K.shift, .release }, .{ K.x, .press }, .{ K.x, .release } });
    try t.expectInput("X");

    // A key outside the sequence writes Shift's records in order first.
    t.send(&.{ .{ K.shift, .press }, .{ K.shift, .repeat }, .{ K.shift, .release }, .{ K.k, .press }, .{ K.k, .release } });
    try t.expectInput(K.record(K.shift, 0, .press, K.shift_pressed) ++ K.record(K.shift, 0, .press, K.shift_pressed) ++
        K.record(K.shift, 0, .release, 0) ++ K.record(K.k, 'k', .press, 0) ++ K.record(K.k, 0, .release, 0));
}

test "Win32 Input Mode updates link hover for a modifier key that a binding drops" {
    const testing = std.testing;
    const K = KeyBindingTest;
    var t: K = undefined;
    try t.init(&.{"catch_all=ignore"});
    defer t.deinit();
    const mouse = &t.surface.core_surface.mouse;

    t.send(&.{.{ K.ctrl, .press }});
    try testing.expect(mouse.mods.ctrl);
    t.send(&.{.{ K.ctrl, .release }});
    try testing.expect(!mouse.mods.ctrl);
    try t.expectInput("");
}

test "Win32 Input Mode records carry Shift after catch_all=ignore dropped its key-down" {
    const K = KeyBindingTest;
    var t: K = undefined;
    // With nothing selected, copy_to_clipboard is not performed, so X reaches
    // the program as if unbound.
    try t.init(&.{ "catch_all=ignore", "performable:shift+x=copy_to_clipboard" });
    defer t.deinit();

    // catch_all=ignore drops Shift's key-down and key-up. ConPTY takes the
    // modifier state from each record, and X's records carry Shift.
    t.send(&.{ .{ K.shift, .press }, .{ K.x, .press }, .{ K.x, .release }, .{ K.shift, .release } });
    try t.expectInput(K.record(K.x, 'x', .press, K.shift_pressed) ++ K.record(K.x, 0, .release, K.shift_pressed));
}

test "a Unicode packet injected while Alt is held is typed" {
    const K = KeyBindingTest;
    var t: WindowKeyTest = undefined;
    try t.init(&.{}, 1);
    defer t.deinit();
    // While Alt is held, TranslateMessage turns the packet's key-down into
    // WM_SYSCHAR instead of WM_CHAR.
    _ = w32.SendMessageW(t.hwnd, w32.WM_SYSKEYDOWN, w32.VK_PACKET, 1);
    _ = w32.SendMessageW(t.hwnd, w32.WM_SYSCHAR, 0xE9, 1);
    _ = w32.SendMessageW(t.hwnd, w32.WM_SYSKEYUP, w32.VK_PACKET, 1);
    try t.keys.expectInput(K.unit(0xE9));

    // Other WM_SYSCHAR messages come from another message loop that
    // translated a key the pane already handled, or from PostMessage.
    _ = w32.SendMessageW(t.hwnd, w32.WM_SYSCHAR, 'e', 1);
    try t.keys.expectInput("");
}

test "Reset Terminal keeps the modes ConPTY requested for its session" {
    const testing = std.testing;
    const K = KeyBindingTest;
    var t: K = undefined;
    try t.init(&.{});
    defer t.deinit();
    const term = &t.surface.core_surface.io.terminal;
    // ConPTY requests Win32 Input Mode and focus reporting once, when its
    // session starts. It never sees a reset made in the terminal, so it
    // does not request them again.
    for ([_]bool{ true, false }) |requested| {
        errdefer std.debug.print("failing requested: {}\n", .{requested});
        term.modes.set(.win32_input, requested);
        term.modes.set(.focus_event, requested);
        // The reset clears the modes the program set.
        term.modes.set(.origin, true);
        try testing.expect(try t.surface.core_surface.performBindingAction(.reset));
        try testing.expectEqual(requested, term.modes.get(.win32_input));
        try testing.expectEqual(requested, term.modes.get(.focus_event));
        try testing.expect(!term.modes.get(.origin));
    }

    // Keys are written as input records again.
    term.modes.set(.win32_input, true);
    try testing.expect(try t.surface.core_surface.performBindingAction(.reset));
    t.send(&.{ .{ K.x, .press }, .{ K.x, .release } });
    try t.expectInput(K.record(K.x, 'x', .press, 0) ++ K.record(K.x, 0, .release, 0));
}

test "Win32 Input Mode holds a leader's key-up after the same key completed a binding" {
    const K = KeyBindingTest;
    var t: K = undefined;
    try t.init(&.{"ctrl+a>ctrl+a=text:\\x01"});
    defer t.deinit();

    // Pressing the prefix twice performs the binding, which consumes both.
    t.send(&.{ .{ K.ctrl, .press }, .{ K.a, .press }, .{ K.a, .release }, .{ K.a, .press }, .{ K.a, .release } });
    try t.expectInput(K.record(K.ctrl, 0, .press, K.left_ctrl) ++ "\x01");

    // The next prefix starts the sequence again. Its key-up is held with its
    // key-down, so a key outside the sequence replays both.
    t.send(&.{ .{ K.a, .press }, .{ K.a, .release }, .{ K.ctrl, .release }, .{ K.x, .press }, .{ K.x, .release } });
    try t.expectInput(K.record(K.ctrl, 0, .release, 0) ++
        K.record(K.a, 1, .press, K.left_ctrl) ++ K.record(K.a, 0, .release, K.left_ctrl) ++
        K.record(K.x, 'x', .press, 0) ++ K.record(K.x, 0, .release, 0));
}

test "Win32 Input Mode writes the key-up of a key that an ended sequence sent, outside the next sequence" {
    const K = KeyBindingTest;
    var t: K = undefined;
    try t.init(&.{ "ctrl+a>n=text:N", "ctrl+b>m=text:M" });
    defer t.deinit();

    // X abandons the first sequence while A is still down, so A's key-down
    // reaches the program. B starts a second sequence before A is released,
    // and M completes it. A's key-up is not part of that sequence.
    t.send(&.{
        .{ K.ctrl, .press }, .{ K.a, .press },   .{ K.x, .press },   .{ K.x, .release },
        .{ K.b, .press },    .{ K.a, .release }, .{ K.b, .release }, .{ K.ctrl, .release },
        .{ K.m, .press },    .{ K.m, .release },
    });
    try t.expectInput(K.record(K.ctrl, 0, .press, K.left_ctrl) ++
        K.record(K.a, 1, .press, K.left_ctrl) ++
        K.record(K.x, 24, .press, K.left_ctrl) ++ K.record(K.x, 0, .release, K.left_ctrl) ++
        K.record(K.a, 0, .release, K.left_ctrl) ++
        K.record(K.ctrl, 0, .release, 0) ++ "M");
}

test "Win32 Input Mode releases an ignored key once its repeat reached the program through a sequence" {
    const K = KeyBindingTest;
    var t: K = undefined;
    try t.init(&.{ "ctrl+a>n=text:N", "ctrl+shift+a=ignore" });
    defer t.deinit();
    const ctrl_shift = K.left_ctrl | K.shift_pressed;
    const modifiers = K.record(K.ctrl, 0, .press, K.left_ctrl) ++
        K.record(K.shift, 0, .press, ctrl_shift) ++ K.record(K.shift, 0, .release, K.left_ctrl);

    // Ctrl+Shift+A is ignored. With Shift released, A repeats as Ctrl+A, the
    // sequence leader. X abandons the sequence, which sends the repeat, so
    // A's key-up follows it.
    t.send(&.{
        .{ K.ctrl, .press },   .{ K.shift, .press }, .{ K.a, .press },   .{ K.shift, .release },
        .{ K.a, .repeat },     .{ K.x, .press },     .{ K.x, .release }, .{ K.a, .release },
        .{ K.ctrl, .release },
    });
    try t.expectInput(modifiers ++ K.record(K.a, 1, .press, K.left_ctrl) ++
        K.record(K.x, 24, .press, K.left_ctrl) ++ K.record(K.x, 0, .release, K.left_ctrl) ++
        K.record(K.a, 0, .release, K.left_ctrl) ++ K.record(K.ctrl, 0, .release, 0));

    // When N completes the sequence instead, the program never sees A
    // pressed, so it does not see A released either.
    t.send(&.{
        .{ K.ctrl, .press }, .{ K.shift, .press },  .{ K.a, .press }, .{ K.shift, .release },
        .{ K.a, .repeat },   .{ K.ctrl, .release }, .{ K.n, .press }, .{ K.n, .release },
        .{ K.a, .release },
    });
    try t.expectInput(modifiers ++ K.record(K.ctrl, 0, .release, 0) ++ "N");
}

test "Win32 Input Mode text ends a pending key sequence before it is sent" {
    const K = KeyBindingTest;
    const leader = [_]K.Event{ .{ K.ctrl, .press }, .{ K.a, .press }, .{ K.a, .release }, .{ K.ctrl, .release } };
    const replayed = K.record(K.ctrl, 0, .press, K.left_ctrl) ++ K.record(K.ctrl, 0, .release, 0) ++
        K.record(K.a, 1, .press, K.left_ctrl) ++ K.record(K.a, 0, .release, K.left_ctrl);
    const typed_n = K.record(K.n, 'n', .press, 0) ++ K.record(K.n, 0, .release, 0);
    inline for ([_]enum { packet, surrogates, ime }{ .packet, .surrogates, .ime }) |source| {
        errdefer std.debug.print("failing text source: {t}\n", .{source});
        var t: K = undefined;
        try t.init(&.{"ctrl+a>n=text:N"});
        defer t.deinit();

        // Text from a Unicode packet (the emoji panel, voice typing,
        // SendInput) or an IME commit abandons the sequence like a typed key
        // outside it: the leader is sent first, and N is typed as usual.
        t.send(&leader);
        switch (source) {
            .packet => t.surface.handleCharEvent(0x4E2D),
            .surrogates => {
                t.surface.handleCharEvent(0xD83D);
                t.surface.handleCharEvent(0xDE00);
            },
            .ime => try std.testing.expect(t.surface.sendText(&.{0x4E2D})),
        }
        t.send(&.{ .{ K.n, .press }, .{ K.n, .release } });
        try t.expectInput(replayed ++ switch (source) {
            .packet, .ime => K.unit(0x4E2D),
            .surrogates => K.unit(0xD83D) ++ K.unit(0xDE00),
        } ++ typed_n);
    }
}

test "Win32 Input Mode holds text that starts a key sequence in the sequence" {
    const K = KeyBindingTest;
    var t: K = undefined;
    try t.init(&.{"z>n=text:N"});
    defer t.deinit();

    // Text that types a leader, such as a WM_CHAR from automation, starts
    // the sequence. The binding that completes the sequence consumes it.
    t.surface.handleCharEvent('z');
    t.send(&.{ .{ K.n, .press }, .{ K.n, .release } });
    try t.expectInput("N");

    // A key outside the sequence sends the text first.
    t.surface.handleCharEvent('z');
    t.send(&.{ .{ K.x, .press }, .{ K.x, .release } });
    try t.expectInput(K.unit('z') ++ K.record(K.x, 'x', .press, 0) ++ K.record(K.x, 0, .release, 0));
}

test "Win32 Input Mode text honors a key table's catch_all ignore" {
    const K = KeyBindingTest;
    var t: K = undefined;
    try t.init(&.{ "ctrl+shift+l=activate_key_table:locked", "locked/catch_all=ignore" });
    defer t.deinit();
    t.send(&.{
        .{ K.ctrl, .press },    .{ K.shift, .press },  .{ K.l, .press }, .{ K.l, .release },
        .{ K.shift, .release }, .{ K.ctrl, .release },
    });
    try t.expectInput(K.record(K.ctrl, 0, .press, K.left_ctrl) ++
        K.record(K.shift, 0, .press, K.left_ctrl | K.shift_pressed) ++
        K.record(K.shift, 0, .release, K.left_ctrl) ++ K.record(K.ctrl, 0, .release, 0));

    // The table drops typed keys, and text from a Unicode packet or an IME
    // commit too, as it does outside Win32 Input Mode.
    t.send(&.{ .{ K.x, .press }, .{ K.x, .release } });
    t.surface.handleCharEvent('z');
    try std.testing.expect(t.surface.sendText(&.{0x4E2D}));
    try t.expectInput("");
}

test "Win32 Input Mode clears a dead key typed as a leader when a binding discards its sequence" {
    const K = KeyBindingTest;
    const dead_down = K.record(K.backquote, 0, .press, 0);
    const dead_up = K.record(K.backquote, 0, .release, 0);
    const typed_e = K.record(K.e, 'e', .press, 0) ++ K.record(K.e, 0, .release, 0);
    const typed_e_grave = K.record(K.e, 0xE8, .press, 0) ++ K.record(K.e, 0, .release, 0);
    const k_typed = [_]K.Event{ .{ K.k, .press }, .{ K.k, .release } };
    const Case = struct {
        keybinds: []const []const u8,
        /// The keys after the leader `, and the input they send.
        keys: []const K.Event,
        expected: []const u8,
        /// Whether the dead key is still pending after those keys.
        dead_key: bool,
        /// The input for typing e next.
        typed: []const u8,
    };
    for ([_]Case{
        // The binding that completes the sequence consumes the dead key too,
        // whether it is performed or ignored.
        .{ .keybinds = &.{"backquote>k=text:K"}, .keys = &k_typed, .expected = "K", .dead_key = false, .typed = typed_e },
        .{ .keybinds = &.{"backquote>k=ignore"}, .keys = &k_typed, .expected = "", .dead_key = false, .typed = typed_e },
        // catch_all=ignore drops the sequence, and e as well.
        .{ .keybinds = &.{ "backquote>n=text:N", "catch_all=ignore" }, .keys = &k_typed, .expected = "", .dead_key = false, .typed = "" },
        // A sequence abandoned by e, or ended with end_key_sequence, sends the
        // dead key, which composes with e as usual.
        .{ .keybinds = &.{"backquote>k=text:K"}, .keys = &.{}, .expected = "", .dead_key = true, .typed = dead_down ++ dead_up ++ typed_e_grave },
        .{
            .keybinds = &.{"backquote>escape=end_key_sequence"},
            .keys = &.{ .{ K.escape, .press }, .{ K.escape, .release } },
            .expected = dead_down ++ dead_up,
            .dead_key = true,
            .typed = typed_e_grave,
        },
    }, 0..) |case, index| {
        errdefer std.debug.print("failing dead key case: {d}\n", .{index});
        var t: K = undefined;
        try t.init(case.keybinds);
        defer t.deinit();
        K.Keyboard.dead_grave = true;

        t.send(&.{ .{ K.backquote, .press }, .{ K.backquote, .release } });
        try t.expectInput("");
        t.send(case.keys);
        try t.expectInput(case.expected);
        try std.testing.expectEqual(case.dead_key, K.Keyboard.dead_key);
        t.send(&.{ .{ K.e, .press }, .{ K.e, .release } });
        try t.expectInput(case.typed);
    }
}

test "the legacy key path drains a dead key that a dropped key sequence held" {
    const testing = std.testing;
    const K = KeyBindingTest;
    // F1 completes the sequence. ToUnicode does not translate it, so the
    // dead key typed as the leader is still pending afterwards.
    for ([_]bool{ true, false }) |leader_win32_input| {
        errdefer std.debug.print("failing leader_win32_input: {}\n", .{leader_win32_input});
        var t: K = undefined;
        try t.init(&.{"backquote>f1=text:F"});
        defer t.deinit();
        K.Keyboard.dead_grave = true;
        const term = &t.surface.core_surface.io.terminal;

        // The leader is typed in Win32 Input Mode, or outside it. Then the
        // mode is off, as after a program turned it off.
        term.modes.set(.win32_input, leader_win32_input);
        t.send(&.{ .{ K.backquote, .press }, .{ K.backquote, .release } });
        term.modes.set(.win32_input, false);
        t.send(&.{ .{ K.f1, .press }, .{ K.f1, .release } });
        try t.expectInput("F");

        // The binding discarded the dead key with the sequence, so e is not
        // accented.
        try testing.expect(!K.Keyboard.dead_key);
        t.send(&.{ .{ K.e, .press }, .{ K.e, .release } });
        try t.expectInput("e");
    }

    // A config reload discards the sequence outside any key event. The dead
    // key is drained before the next key is translated.
    for ([_]bool{ true, false }) |leader_win32_input| {
        errdefer std.debug.print("failing reload with leader_win32_input: {}\n", .{leader_win32_input});
        var t: K = undefined;
        try t.init(&.{"backquote>f1=text:F"});
        defer t.deinit();
        K.Keyboard.dead_grave = true;
        const core_surface = &t.surface.core_surface;
        core_surface.io.terminal.modes.set(.win32_input, leader_win32_input);
        t.send(&.{ .{ K.backquote, .press }, .{ K.backquote, .release } });
        core_surface.io.terminal.modes.set(.win32_input, false);
        // As Surface.updateConfig does through endKeySequence(.drop, .free).
        const keyboard = &core_surface.keyboard;
        keyboard.sequence_set = null;
        keyboard.sequence_active = false;
        for (keyboard.sequence_queued.items) |req| req.deinit();
        keyboard.sequence_queued.clearRetainingCapacity();
        keyboard.sequence_pressed.clearRetainingCapacity();
        t.send(&.{ .{ K.e, .press }, .{ K.e, .release } });
        try t.expectInput("e");
    }
}

test "the legacy key path keeps a dead key that a written key sequence held" {
    const testing = std.testing;
    const K = KeyBindingTest;
    const leader_records = K.record(K.backquote, 0, .press, 0) ++ K.record(K.backquote, 0, .release, 0);
    const f2: K.Key = .{ .vk = w32.VK_F2, .scancode = 0x3C };
    const Case = struct {
        keybind: []const u8,
        /// The keys after the leader `, which write the sequence out.
        keys: []const K.Event,
        /// The input of those keys, after the sequence's.
        written: []const u8,
    };
    // end_key_sequence writes the sequence out, and so does F1, which the
    // sequence does not bind. ToUnicode translates neither F1 nor F2, so
    // the dead key is still pending afterwards. Outside Win32 Input Mode
    // the dead key encodes to nothing, so the sequence holds no input.
    const cases = [_]Case{
        .{
            .keybind = "backquote>f2=end_key_sequence",
            .keys = &.{ .{ f2, .press }, .{ f2, .release } },
            .written = "",
        },
        .{
            .keybind = "backquote>k=text:K",
            .keys = &.{ .{ K.f1, .press }, .{ K.f1, .release } },
            .written = "\x1bOP",
        },
    };
    for (cases, 0..) |case, index| for ([_]bool{ true, false }) |leader_win32_input| {
        errdefer std.debug.print("failing case: {d} leader_win32_input: {}\n", .{ index, leader_win32_input });
        var t: K = undefined;
        try t.init(&.{case.keybind});
        defer t.deinit();
        K.Keyboard.dead_grave = true;
        const term = &t.surface.core_surface.io.terminal;

        // The leader is typed in Win32 Input Mode, or outside it. Then the
        // mode is off, as after a program turned it off.
        term.modes.set(.win32_input, leader_win32_input);
        t.send(&.{ .{ K.backquote, .press }, .{ K.backquote, .release } });
        term.modes.set(.win32_input, false);
        t.send(case.keys);
        var expected: std.ArrayList(u8) = .empty;
        defer expected.deinit(K.alloc);
        if (leader_win32_input) try expected.appendSlice(K.alloc, leader_records);
        try expected.appendSlice(K.alloc, case.written);
        try t.expectInput(expected.items);

        // The program received the sequence, so the dead key applies to the
        // next key.
        try testing.expect(K.Keyboard.dead_key);
        t.send(&.{ .{ K.e, .press }, .{ K.e, .release } });
        try t.expectInput("\u{e8}");
    };
}

test "Win32 Input Mode drops the WM_CHAR copies of keys that a binding consumed or ignored" {
    const K = KeyBindingTest;
    var t: K = undefined;
    try t.init(&.{ "ctrl+enter=text:F", "key_x=ignore" });
    defer t.deinit();

    // A message loop that is not App.run, such as a message box's, passes
    // every key to TranslateMessage, which posts a WM_CHAR copy of the key's
    // text after the key-down.
    t.send(&.{ .{ K.ctrl, .press }, .{ K.enter, .press } });
    t.surface.handleCharEvent('\n');
    t.send(&.{ .{ K.enter, .release }, .{ K.ctrl, .release }, .{ K.x, .press } });
    t.surface.handleCharEvent('x');
    t.send(&.{.{ K.x, .release }});
    try t.expectInput(K.record(K.ctrl, 0, .press, K.left_ctrl) ++ "F" ++ K.record(K.ctrl, 0, .release, 0));
}

test "Win32 Input Mode writes a key-up exactly when the program saw the key pressed" {
    const K = KeyBindingTest;
    {
        var t: K = undefined;
        try t.init(&.{"ctrl+a>k=text:K"});
        defer t.deinit();
        // The binding consumes K. Typed again, K reaches the program, and so
        // does its key-up.
        t.send(&.{
            .{ K.ctrl, .press }, .{ K.a, .press },   .{ K.a, .release }, .{ K.ctrl, .release },
            .{ K.k, .press },    .{ K.k, .release }, .{ K.k, .press },   .{ K.k, .release },
        });
        try t.expectInput(K.record(K.ctrl, 0, .press, K.left_ctrl) ++ K.record(K.ctrl, 0, .release, 0) ++
            "K" ++ K.record(K.k, 'k', .press, 0) ++ K.record(K.k, 0, .release, 0));
    }
    {
        var t: K = undefined;
        try t.init(&.{"ctrl+shift+v=text:V"});
        defer t.deinit();
        // The binding consumes V. Its key-up stays back even when the
        // modifiers are released first.
        t.send(&.{
            .{ K.ctrl, .press },   .{ K.shift, .press },   .{ K.v, .press },
            .{ K.ctrl, .release }, .{ K.shift, .release }, .{ K.v, .release },
        });
        try t.expectInput(K.record(K.ctrl, 0, .press, K.left_ctrl) ++
            K.record(K.shift, 0, .press, K.left_ctrl | K.shift_pressed) ++ "V" ++
            K.record(K.ctrl, 0, .release, K.shift_pressed) ++ K.record(K.shift, 0, .release, 0));
    }
}

test "Win32 Input Mode releases a key that a binding leaves to the program after the focus moved" {
    const testing = std.testing;
    const K = KeyBindingTest;
    const Dialog = struct {
        var surface: *Surface = undefined;

        fn answer(_: apprt.ClipboardRequest) Clipboard.Decision {
            // The dialog takes the keyboard focus (see handleFocus).
            surface.releaseHeldKeys(K.Keyboard);
            return .{};
        }
    };
    var t: WindowKeyTest = undefined;
    try t.init(&.{"unconsumed:ctrl+shift+v=paste_from_selection"}, 1);
    defer t.deinit();
    const app = &t.keys.app;
    app.selection_clipboard = .{};
    defer app.selection_clipboard.deinit();
    // A newline makes the paste unsafe, so the core asks to confirm it.
    try app.selection_clipboard.write(testing.allocator, &.{.{ .mime = "text/plain", .data = "echo hi\n" }});
    Dialog.surface = t.keys.surface;
    Clipboard.test_answer = &Dialog.answer;
    defer Clipboard.test_answer = null;

    // The binding leaves V to the program after the dialog took the focus,
    // and V's key-up goes to the dialog, so V is released at once.
    const ctrl_shift = K.left_ctrl | K.shift_pressed;
    t.pressBinding();
    try t.keys.expectInput(K.record(K.ctrl, 0, .press, K.left_ctrl) ++ K.record(K.shift, 0, .press, ctrl_shift) ++
        K.record(K.shift, 0, .release, K.left_ctrl) ++ K.record(K.ctrl, 0, .release, 0) ++
        K.record(K.v, 0x16, .press, ctrl_shift) ++ K.record(K.v, 0, .release, 0));

    // Key-ups that still reach the pane are not written again.
    t.send(&.{ .{ K.v, .release }, .{ K.shift, .release }, .{ K.ctrl, .release } });
    try t.keys.expectInput("");
}

test "Win32 Input Mode releases the keys still held when the pane loses focus" {
    const K = KeyBindingTest;
    {
        var t: K = undefined;
        try t.init(&.{});
        defer t.deinit();
        const both_ctrl = K.left_ctrl | K.right_ctrl_pressed;
        t.send(&.{ .{ K.ctrl, .press }, .{ K.shift, .press }, .{ K.right_ctrl, .press }, .{ K.x, .press } });
        try t.expectInput(K.record(K.ctrl, 0, .press, K.left_ctrl) ++
            K.record(K.shift, 0, .press, K.left_ctrl | K.shift_pressed) ++
            K.record(K.right_ctrl, 0, .press, both_ctrl | K.shift_pressed | K.enhanced_key) ++
            K.record(K.x, 24, .press, both_ctrl | K.shift_pressed));

        // The focus moves to another window, which gets the keys' key-ups.
        // Windows reports them down until WM_KILLFOCUS returns.
        t.surface.releaseHeldKeys(K.Keyboard);
        try t.expectInput(K.record(K.x, 0, .release, both_ctrl | K.shift_pressed) ++
            K.record(K.shift, 0, .release, both_ctrl) ++ K.record(K.ctrl, 0, .release, K.right_ctrl_pressed) ++
            K.record(K.right_ctrl, 0, .release, K.enhanced_key));

        // If the focus comes back first, the real key-ups are not repeated.
        t.send(&.{ .{ K.x, .release }, .{ K.right_ctrl, .release }, .{ K.shift, .release }, .{ K.ctrl, .release } });
        try t.expectInput("");
    }
    {
        var t: K = undefined;
        try t.init(&.{"ctrl+a>n=text:N"});
        defer t.deinit();
        t.send(&.{ .{ K.ctrl, .press }, .{ K.a, .press } });
        try t.expectInput(K.record(K.ctrl, 0, .press, K.left_ctrl));

        // The sequence holds A's key-up with its key-down.
        t.surface.releaseHeldKeys(K.Keyboard);
        try t.expectInput(K.record(K.ctrl, 0, .release, 0));

        // The keys are released in the other window. Back in the pane, a key
        // outside the sequence writes A's key-down and key-up first.
        K.Keyboard.down = .empty;
        t.send(&.{ .{ K.x, .press }, .{ K.x, .release } });
        try t.expectInput(K.record(K.a, 1, .press, K.left_ctrl) ++ K.record(K.a, 0, .release, K.left_ctrl) ++
            K.record(K.x, 'x', .press, 0) ++ K.record(K.x, 0, .release, 0));
    }
}

test "a key reaches the program once when Win32 Input Mode changes during its key event" {
    const testing = std.testing;
    const K = KeyBindingTest;
    // The IO thread applies the program's mode change after the pane read
    // the mode for a key-down, before the core reads it to encode the key.
    const Racing = struct {
        var term: ?*terminal.Terminal = null;
        fn GetKeyState(vk: i32) i16 {
            if (term) |t| {
                t.modes.set(.win32_input, !t.modes.get(.win32_input));
                term = null;
            }
            return K.Keyboard.GetKeyState(vk);
        }
        const GetKeyboardState = K.Keyboard.GetKeyboardState;
        const ToUnicode = K.Keyboard.ToUnicode;
    };
    for ([_]bool{ true, false }) |win32_input| {
        errdefer std.debug.print("failing win32_input: {}\n", .{win32_input});
        var t: K = undefined;
        try t.init(&.{});
        defer t.deinit();
        const term = &t.surface.core_surface.io.terminal;
        term.modes.set(.win32_input, win32_input);
        K.Keyboard.down.set(K.x.vk);
        Racing.term = term;
        t.surface.handleKeyEventWithNative(K.x.vk, @as(isize, K.x.scancode) << 16 | 1, .press, Racing);
        try testing.expect(Racing.term == null);
        // The key is encoded for the mode the pane read.
        try t.expectInput(if (win32_input) K.record(K.x, 'x', .press, 0) else "x");
        try testing.expectEqual(null, t.surface.core_surface.keyboard.win32_input);
    }
}

test "the core reports a key's release as it reported the key's press after a binding" {
    const K = KeyBindingTest;
    var t: K = undefined;
    try t.init(&.{ "ctrl+a>k=text:K", "ctrl+shift+v=text:V" });
    defer t.deinit();
    // Outside Win32 Input Mode the core encodes keys, and with the kitty
    // keyboard protocol it reports releases.
    const term = &t.surface.core_surface.io.terminal;
    term.modes.set(.win32_input, false);
    term.screens.active.kitty_keyboard.push(.{ .disambiguate = true, .report_events = true });

    // The binding consumes the sequence, including the leader's release.
    // Typed again, K reaches the program, and so does its release.
    t.send(&.{ .{ K.ctrl, .press }, .{ K.a, .press }, .{ K.a, .release }, .{ K.ctrl, .release }, .{ K.k, .press }, .{ K.k, .release } });
    try t.expectInput("K");
    t.send(&.{ .{ K.k, .press }, .{ K.k, .release } });
    try t.expectInput("k\x1b[107;1:3u");

    // The binding consumes V. Its release stays back even when the modifiers
    // are released first.
    t.send(&.{
        .{ K.ctrl, .press },   .{ K.shift, .press },   .{ K.v, .press },
        .{ K.ctrl, .release }, .{ K.shift, .release }, .{ K.v, .release },
    });
    try t.expectInput("V");
}

test "the core reports a key's release only when the program received its press" {
    const K = KeyBindingTest;
    // Ctrl+A, the leader. A sequence that keeps it held writes its press,
    // then its release, as "\x1b[97;5u\x1b[97;5:3u".
    const leader = [_]K.Event{ .{ K.ctrl, .press }, .{ K.a, .press }, .{ K.a, .release }, .{ K.ctrl, .release } };
    const Case = struct { keybinds: []const []const u8, events: []const K.Event, expected: []const u8 };
    for ([_]Case{
        // A key outside the sequence writes the leader first, as if
        // unbound: its press, then its release.
        .{
            .keybinds = &.{"ctrl+a>k=text:K"},
            .events = &(leader ++ [_]K.Event{ .{ K.x, .press }, .{ K.x, .release } }),
            .expected = "\x1b[97;5u\x1b[97;5:3ux\x1b[120;1:3u",
        },
        // A leader still held is released after the press was written.
        .{
            .keybinds = &.{"ctrl+a>k=text:K"},
            .events = &[_]K.Event{
                .{ K.ctrl, .press }, .{ K.a, .press },   .{ K.ctrl, .release },
                .{ K.x, .press },    .{ K.a, .release }, .{ K.x, .release },
            },
            .expected = "\x1b[97;5ux\x1b[97;1:3u\x1b[120;1:3u",
        },
        // A binding that completes the sequence consumes the leader's
        // release, even when the leader is released afterwards.
        .{
            .keybinds = &.{"ctrl+a>k=text:K"},
            .events = &[_]K.Event{
                .{ K.ctrl, .press }, .{ K.a, .press },   .{ K.ctrl, .release },
                .{ K.k, .press },    .{ K.a, .release }, .{ K.k, .release },
            },
            .expected = "K",
        },
        // An ignored key's release is ignored as well.
        .{
            .keybinds = &.{"ctrl+b=ignore"},
            .events = &[_]K.Event{ .{ K.ctrl, .press }, .{ K.b, .press }, .{ K.b, .release }, .{ K.ctrl, .release } },
            .expected = "",
        },
        // So is the release of a sequence that ends in ignore.
        .{
            .keybinds = &.{"ctrl+a>n=ignore"},
            .events = &(leader ++ [_]K.Event{ .{ K.n, .press }, .{ K.n, .release } }),
            .expected = "",
        },
        // A catch-all ignore drops a sequence and the key that left it.
        .{
            .keybinds = &.{ "ctrl+a>k=text:K", "catch_all=ignore" },
            .events = &(leader ++ [_]K.Event{ .{ K.x, .press }, .{ K.x, .release } }),
            .expected = "",
        },
    }, 0..) |case, index| {
        errdefer std.debug.print("failing case: {d}\n", .{index});
        var t: K = undefined;
        try t.init(case.keybinds);
        defer t.deinit();
        // Outside Win32 Input Mode the core encodes keys, and with the kitty
        // keyboard protocol it reports releases.
        const term = &t.surface.core_surface.io.terminal;
        term.modes.set(.win32_input, false);
        term.screens.active.kitty_keyboard.push(.{ .disambiguate = true, .report_events = true });
        t.send(case.events);
        try t.expectInput(case.expected);
    }
}

test "a key is reported once while Win32 Input Mode changes under it" {
    const K = KeyBindingTest;
    var t: K = undefined;
    try t.init(&.{});
    defer t.deinit();
    const core_surface = &t.surface.core_surface;

    // The IO thread applies mode changes, such as ConPTY's CSI ? 9001 l,
    // under the renderer mutex while the UI thread handles keys.
    const Switcher = struct {
        fn run(mutex: *std.Io.Mutex, term: *terminal.Terminal, stop: *std.atomic.Value(bool)) void {
            while (!stop.load(.acquire)) {
                if (!mutex.tryLock()) continue;
                defer mutex.unlock(global.io());
                term.modes.set(.win32_input, !term.modes.get(.win32_input));
            }
        }
    };
    var stop: std.atomic.Value(bool) = .init(false);
    const thread = try std.Thread.spawn(.{}, Switcher.run, .{ &t.mutex, &core_surface.io.terminal, &stop });
    defer {
        stop.store(true, .release);
        thread.join();
    }

    // Each Enter is either written by the core or left for the apprt to
    // encode, never lost between the two.
    for (0..100_000) |_| {
        const effect = try core_surface.keyCallback(.{ .action = .press, .key = .enter, .mods = .{}, .utf8 = "" });
        var written = false;
        while (core_surface.io.mailbox.spsc.queue.pop(global.io())) |msg| {
            msg.deinit();
            written = true;
        }
        if (written == (effect == .unencoded)) {
            std.debug.print("{s} key: effect={t}\n", .{ if (written) "doubled" else "lost", effect });
            return error.TestUnexpectedResult;
        }
    }
}

test "a pane whose program exits during the right-click paste prompt closes after the click" {
    const testing = std.testing;
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;

    // No modifier held, independent of the desktop's keyboard, and a
    // pointer capture that never leaves the test.
    const Native = struct {
        var captured: ?w32.HWND = null;

        fn GetKeyState(_: i32) i16 {
            return 0;
        }

        fn SetCapture(hwnd: w32.HWND) ?w32.HWND {
            captured = hwnd;
            return null;
        }

        fn ReleaseCapture() i32 {
            captured = null;
            return 1;
        }

        fn GetCapture() ?w32.HWND {
            return captured;
        }
    };

    // Stands in for the system clipboard, which the desktop shares. A
    // newline makes the paste unsafe, so the core asks to confirm it.
    const SystemClipboard = struct {
        fn read(arena: Allocator, _: apprt.ClipboardRequest) Allocator.Error!Clipboard.Read {
            var result: Clipboard.Read = .{};
            try result.available.append(arena, "text/plain");
            try result.contents.append(arena, .{ .mime = "text/plain", .data = "echo hi\n" });
            return result;
        }
    };

    // Stands in for the unsafe paste confirmation, whose modal loop
    // dispatches the pane's messages while it is open. The pane's program
    // exits meanwhile: the loop delivers the exit to the core, as App.tick
    // does, and then dispatches whatever that queued for the pane.
    const Dialog = struct {
        var surface: *Surface = undefined;
        var asked: usize = 0;
        var pane_open = false;

        fn answer(_: apprt.ClipboardRequest) Clipboard.Decision {
            asked += 1;
            const window = surface.parent_window;
            const core_app = surface.app.core_app;
            const hwnd = surface.hwnd.?;
            surface.core_surface.handleMessage(.{ .child_exited = .{
                .exit_code = 0,
                .runtime_ms = 60_000,
            } }) catch unreachable;
            var msg: w32.MSG = undefined;
            while (w32.PeekMessageW(&msg, hwnd, 0, 0, w32.PM_REMOVE) != 0) _ = w32.DispatchMessageW(&msg);
            pane_open = window.findTabIndex(surface) != null;
            // A released pane leaves the app, as Surface.deinit does for an
            // initialized core surface, so the click goes on as in the app.
            if (!pane_open) if (std.mem.indexOfScalar(*Surface, core_app.surfaces.items, surface)) |i| {
                _ = core_app.surfaces.swapRemove(i);
            };
            return .{};
        }
    };

    // Hidden pane HWNDs whose class routes to the real surfaceWndProc.
    // Closing a pane leaves its HWND to the parent, so the container
    // destroys them.
    const instance = w32.GetModuleHandleW(null) orelse return error.Win32Error;
    const class = wide("GhosttyClickPasteCloseTest");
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
    const container = w32.CreateWindowExW(0, wide("STATIC"), wide(""), 0, 0, 0, 1, 1, null, null, instance, null) orelse
        return error.Win32Error;
    defer _ = w32.DestroyWindow(container);

    // Each right-click action that pastes: copy-or-paste does when nothing
    // is selected, as here.
    for ([_]configpkg.RightClickAction{ .@"copy-or-paste", .paste }) |action| {
        errdefer std.debug.print("failing right-click action: {t}\n", .{action});
        Dialog.asked = 0;
        Dialog.pane_open = false;
        Native.captured = null;
        const hwnd = w32.CreateWindowExW(0, class, wide(""), w32.WS_CHILD, 0, 0, 1, 1, container, null, instance, null) orelse
            return error.Win32Error;

        var core_app: @import("../../App.zig") = undefined;
        core_app.alloc = testing.allocator;
        core_app.surfaces = .empty;
        defer core_app.surfaces.deinit(testing.allocator);
        var app: App = undefined;
        app.core_app = &core_app;
        app.initCloseStateForTest();
        // Without an HWND, the window draws no pane status.
        var window: Window = .{ .app = &app };
        const surface = try testing.allocator.create(Surface);
        surface.* = .{ .app = &app, .parent_window = &window, .hwnd = hwnd, .core_surface_ready = true };
        const SplitTree = @import("../../datastruct/split_tree.zig").SplitTree(Surface);
        window.tab_trees[0] = SplitTree.init(testing.allocator, surface) catch |err| {
            testing.allocator.destroy(surface);
            return err;
        };
        window.tab_active_surface[0] = surface;
        window.tab_count = 1;
        // Closing the tab releases the pane's last reference, which frees it.
        defer if (window.findTabIndex(surface) != null) window.closeTab(surface);
        _ = w32.SetWindowLongPtrW(hwnd, w32.GWLP_USERDATA, @bitCast(@intFromPtr(surface)));
        try core_app.surfaces.append(testing.allocator, surface);

        {
            var config: configpkg.Config = .{};
            config.@"right-click-action" = action;
            const cs = &surface.core_surface;
            cs.id = 1;
            cs.alloc = testing.allocator;
            cs.app = &core_app;
            cs.rt_app = &app;
            cs.rt_surface = surface;
            cs.mouse = .{};
            cs.inspector = null;
            cs.child_exited = false;
            cs.readonly = false;
            cs.config = try .init(testing.allocator, &config);
            defer cs.config.deinit();
            cs.io.terminal = try terminal.Terminal.init(global.io(), testing.allocator, .{ .cols = 8, .rows = 2 });
            defer cs.io.terminal.deinit(testing.allocator);
            // A grid the size of the terminal, so any pointer position maps to a cell.
            cs.size = .{
                .screen = .{ .width = 80, .height = 40 },
                .cell = .{ .width = 10, .height = 20 },
                .padding = .{},
            };
            var mutex: std.Io.Mutex = .init;
            cs.renderer_state = .{ .mutex = &mutex, .terminal = &cs.io.terminal };
            cs.renderer_thread.wakeup = try global.xev.Async.init();
            defer cs.renderer_thread.wakeup.deinit();
            cs.io.mailbox = try termio.Mailbox.initSPSC(testing.allocator);
            defer cs.io.mailbox.deinit(testing.allocator);
            defer while (cs.io.mailbox.spsc.queue.pop(global.io())) |msg| msg.deinit();

            Dialog.surface = surface;
            Clipboard.test_read = &SystemClipboard.read;
            defer Clipboard.test_read = null;
            Clipboard.test_answer = &Dialog.answer;
            defer Clipboard.test_answer = null;
            surface.handleMouseButtonWithNative(.right, .press, (5 << 16) | 5, Native);

            try testing.expectEqual(@as(usize, 1), Dialog.asked);
            try testing.expect(cs.child_exited);
            // The pane outlives the dialog's loop and the rest of the click.
            try testing.expect(Dialog.pane_open);
            try testing.expect(window.findTabIndex(surface) != null);
            try testing.expectEqual(@as(?w32.HWND, hwnd), Native.captured);
            // The dismissed paste was not sent.
            const written = cs.io.mailbox.spsc.queue.pop(global.io());
            defer if (written) |msg| msg.deinit();
            try testing.expect(written == null);
        }

        // Afterwards, the close the core requested is queued once, and it
        // closes the pane.
        var queued: w32.MSG = undefined;
        try testing.expect(w32.PeekMessageW(&queued, hwnd, w32.WM_CLOSE, w32.WM_CLOSE, w32.PM_REMOVE) != 0);
        try testing.expectEqual(w32.WM_CLOSE, queued.message);
        // A WM_QUIT left pending would match any filter; leave it queued.
        var duplicate: w32.MSG = undefined;
        if (w32.PeekMessageW(&duplicate, hwnd, w32.WM_CLOSE, w32.WM_CLOSE, w32.PM_NOREMOVE) != 0)
            try testing.expect(duplicate.message != w32.WM_CLOSE);
        _ = w32.DispatchMessageW(&queued);
        try testing.expectEqual(@as(usize, 0), window.tab_count);
        try testing.expectEqual(@as(isize, 0), w32.GetWindowLongPtrW(hwnd, w32.GWLP_USERDATA));
    }
}
