//! What UI Automation clients, such as screen readers, see of a terminal
//! pane: the text of its viewport, the caret, the selection, and events for
//! changes. The COM objects that serve it are in accessibility.cpp, the rules
//! for text units and announcements in accessibility_text.zig.
//!
//! Client calls and events run on threads of UI Automation and the thread
//! pool. The UI thread only publishes state here and never waits for a
//! client. The provider can outlive its pane: `detach` cuts it off, and the
//! last COM reference frees it.
//!
//! Lock order: `mutex`, the renderer state's mutex, `info_mutex`. The UI
//! thread can hold the renderer state's mutex when it publishes something, so
//! it takes only `info_mutex`, except in `attach` and `detach`.
const Accessibility = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const a11y = @import("../../a11y/main.zig");
const global = @import("../../global.zig");
const renderer = @import("../../renderer.zig");
const terminal = @import("../../terminal/main.zig");
const accessibility_text = @import("accessibility_text.zig");
const w32 = @import("win32.zig");

const Range = accessibility_text.Range;
const Text = accessibility_text.Text;
const Unit = accessibility_text.Unit;

const log = std.log.scoped(.win32_accessibility);

/// The provider can be released after the app is gone.
const alloc = std.heap.c_allocator;

/// How long output collects before its change is announced.
const check_delay_ms = 50;

hwnd: w32.HWND,
/// Set by `create` and valid as long as this is.
provider: *Provider = undefined,

info_mutex: Lock = .{},
geometry: Geometry,
title: std.ArrayList(u16) = .empty,
echo: accessibility_text.Echo = .{},

focused: std.atomic.Value(bool) = .init(false),
/// The renderer draws no frames of a hidden pane, so each read of one takes
/// a new snapshot.
visible: std.atomic.Value(bool) = .init(true),
/// A frame was drawn since the last snapshot.
dirty: std.atomic.Value(bool) = .init(false),
/// A check for changes is scheduled or running.
check_pending: std.atomic.Value(bool) = .init(false),
/// A frame was drawn since the last check started.
check_again: std.atomic.Value(bool) = .init(false),

mutex: Lock = .{},
/// Null before the terminal is ready, when the text is empty, and after the
/// pane closed.
renderer_state: ?*renderer.State = null,
closed: bool = false,
current: Screen = .{},
/// The next snapshot is built here and swapped into `current`.
scratch: Screen = .{},
/// The screen at the last check, which the next one compares with. Null
/// while no client listens.
announced: ?Announced = null,
/// The ranges that clients hold, which follow their text.
ranges: Position = .{},

/// Where the terminal is, in client pixels. From the last frame drawn.
pub const Geometry = struct {
    cell_width: u32 = 0,
    cell_height: u32 = 0,
    left: u32 = 0,
    top: u32 = 0,

    pub fn init(size: renderer.Size) Geometry {
        return .{
            .cell_width = size.cell.width,
            .cell_height = size.cell.height,
            .left = size.padding.left,
            .top = size.padding.top,
        };
    }
};

/// A snapshot of the viewport and what else a client can ask about it.
const Screen = struct {
    built: bool = false,
    snapshot: a11y.text.Snapshot = .{},
    cps: std.ArrayList(u21) = .empty,
    selection: ?Range = null,
    view: View = .{},

    /// What part of which screen the text is. When it changes, rows appear
    /// that are not new output.
    const View = struct {
        cols: usize = 0,
        rows: usize = 0,
        screen: terminal.ScreenSet.Key = .primary,
        scrolled_back: bool = false,
    };

    fn deinit(self: *Screen) void {
        self.snapshot.deinit(alloc);
        self.cps.deinit(alloc);
    }

    fn text(self: *const Screen) Text {
        return .{ .cps = self.cps.items, .widths = self.snapshot.widths.items };
    }

    fn caret(self: *const Screen) usize {
        return @min(self.snapshot.caret, self.cps.items.len);
    }

    /// The selection, or the caret as an empty range.
    fn selectionOrCaret(self: *const Screen) Range {
        return self.selection orelse .{ .start = self.caret(), .end = self.caret() };
    }

    fn build(self: *Screen, t: *const terminal.Terminal) Allocator.Error!void {
        const screen = t.screens.active;
        try a11y.text.build(alloc, &self.snapshot, screen);

        self.cps.clearRetainingCapacity();
        try self.cps.ensureTotalCapacity(alloc, self.snapshot.widths.items.len);
        // The formatter writes valid UTF-8.
        var it: std.unicode.Utf8Iterator = .{ .bytes = self.snapshot.text.items, .i = 0 };
        while (it.nextCodepoint()) |cp| self.cps.appendAssumeCapacity(cp);

        self.selection = self.findSelection(screen);
        self.view = .{
            .cols = t.cols,
            .rows = t.rows,
            .screen = t.screens.active_key,
            .scrolled_back = screen.pages.viewport != .active,
        };
        self.built = true;
    }

    /// The part of the selection that is in the viewport. A rectangular
    /// selection gives the text from its first to its last corner, since a
    /// range cannot leave out parts of rows.
    fn findSelection(self: *const Screen, screen: *const terminal.Screen) ?Range {
        const selected = screen.selection orelse return null;
        const pages = &screen.pages;
        const bytes = self.snapshot.text.items;
        const widths = self.snapshot.cellWidths();

        const last = (pages.pointFromPin(.viewport, selected.bottomRight(screen)) orelse return null).coord();
        const start = if (pages.pointFromPin(.viewport, selected.topLeft(screen))) |point| start: {
            const first = point.coord();
            break :start a11y.offsets.rowColToCp(bytes, widths, first.y, first.x) orelse return null;
        } else 0;

        const len = self.cps.items.len;
        var end = a11y.offsets.rowColToCp(bytes, widths, last.y, last.x) orelse len;
        if (end < len and self.cps.items[end] != '\n') end = self.text().enclosing(end, .character).end;
        return .{ .start = start, .end = @max(start, end) };
    }
};

const Announced = struct {
    text: std.ArrayList(u8) = .empty,
    cps: std.ArrayList(u21) = .empty,
    selection: Range = .{ .start = 0, .end = 0 },
    view: Screen.View = .{},

    fn deinit(self: *Announced) void {
        self.text.deinit(alloc);
        self.cps.deinit(alloc);
    }

    fn set(self: *Announced, screen: *const Screen) Allocator.Error!void {
        const text = screen.snapshot.text.items;
        try self.text.ensureTotalCapacity(alloc, text.len);
        try self.cps.ensureTotalCapacity(alloc, screen.cps.items.len);
        self.text.clearRetainingCapacity();
        self.text.appendSliceAssumeCapacity(text);
        self.cps.clearRetainingCapacity();
        self.cps.appendSliceAssumeCapacity(screen.cps.items);
        self.selection = screen.selectionOrCaret();
        self.view = screen.view;
    }
};

const Error = error{ Closed, OutOfMemory };

/// Create the provider for a pane. Called on the UI thread.
pub fn create(hwnd: w32.HWND, title: ?[]const u8, geometry: Geometry, focused: bool, visible: bool) !*Accessibility {
    const self = try alloc.create(Accessibility);
    errdefer alloc.destroy(self);
    self.* = .{
        .hwnd = hwnd,
        .geometry = geometry,
        .focused = .init(focused),
        .visible = .init(visible),
    };
    self.setTitle(title);
    errdefer self.title.deinit(alloc);
    self.provider = ghostty_accessibility_provider_create(self, hwnd) orelse return error.UiAutomationUnavailable;
    return self;
}

/// Let clients read the terminal, once it is initialized.
pub fn attach(self: *Accessibility, state: *renderer.State) void {
    self.mutex.lock();
    defer self.mutex.unlock();
    self.renderer_state = state;
}

/// Stop using the terminal. Must run before it is freed. The renderer thread
/// can still call `frameDrawn` until `release`.
pub fn detach(self: *Accessibility) void {
    {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.renderer_state = null;
        self.closed = true;
    }
    self.focused.store(false, .release);
    ghostty_accessibility_provider_disconnect(self.provider);
}

/// Give up the pane's reference. Nothing of the pane may use it after this.
pub fn release(self: *Accessibility) void {
    ghostty_accessibility_provider_release(self.provider);
}

/// Answer a WM_GETOBJECT for `w32.UiaRootObjectId`.
pub fn getObject(self: *Accessibility, wparam: usize, lparam: isize) isize {
    return ghostty_accessibility_provider_return(self.provider, self.hwnd, wparam, lparam);
}

/// Called when the window of a pane is being destroyed.
pub const windowDestroyed = ghostty_accessibility_window_destroyed;

pub fn setTitle(self: *Accessibility, title: ?[]const u8) void {
    self.info_mutex.lock();
    defer self.info_mutex.unlock();
    self.title.clearRetainingCapacity();
    // The program chooses the title, so it can be invalid UTF-8.
    var it: std.unicode.Utf8Iterator = .{
        .bytes = if (title) |t| (if (std.unicode.utf8ValidateSlice(t)) t else "") else "",
        .i = 0,
    };
    while (it.nextCodepoint()) |cp| {
        var units: [2]u16 = undefined;
        self.title.appendSlice(alloc, encode(cp, &units)) catch return;
    }
}

pub fn setVisible(self: *Accessibility, visible: bool) void {
    self.visible.store(visible, .release);
}

pub fn setFocused(self: *Accessibility, focused: bool) void {
    self.focused.store(focused, .release);
    if (focused) ghostty_accessibility_provider_focus_changed(self.provider);
}

/// Note text that the user typed (see `accessibility_text.Echo`).
pub fn typed(self: *Accessibility, utf16: []const u16) void {
    self.info_mutex.lock();
    defer self.info_mutex.unlock();
    self.echo.typed(utf16, w32.GetTickCount64());
}

/// Called on the renderer thread after each frame.
pub fn frameDrawn(self: *Accessibility, geometry: Geometry) void {
    {
        self.info_mutex.lock();
        defer self.info_mutex.unlock();
        self.geometry = geometry;
    }
    self.dirty.store(true, .release);
    self.check_again.store(true, .seq_cst);
    self.scheduleCheck();
}

fn scheduleCheck(self: *Accessibility) void {
    if (self.check_pending.swap(true, .seq_cst)) return;
    ghostty_accessibility_provider_schedule_check(self.provider, check_delay_ms);
}

/// Bring `current` up to date. `mutex` must be held.
fn refresh(self: *Accessibility) Error!void {
    if (self.closed) return error.Closed;
    const state = self.renderer_state orelse return;

    const dirty = self.dirty.swap(false, .acq_rel);
    if (self.current.built and !dirty and self.visible.load(.acquire)) return;
    errdefer self.dirty.store(true, .release);
    {
        // Output can keep this mutex busy, so ask for it like the renderer.
        state.lockDemand(global.io());
        defer state.unlockDemand(global.io());
        try self.scratch.build(state.terminal);
    }

    const old = self.current.snapshot.text.items;
    const new = self.scratch.snapshot.text.items;
    if (self.ranges.next != null and !std.mem.eql(u8, old, new)) {
        const change: accessibility_text.Change = .init(old, new);
        var next = self.ranges.next;
        while (next) |range| : (next = range.next) {
            range.start = change.apply(range.start);
            range.end = @max(range.start, change.apply(range.end));
        }
    }
    std.mem.swap(Screen, &self.current, &self.scratch);
}

const Changes = struct {
    text: bool = false,
    caret: bool = false,
    output: ?BSTR = null,
};

/// What changed since the last call. The first call only notes the screen.
fn takeChanges(self: *Accessibility) Error!Changes {
    self.mutex.lock();
    defer self.mutex.unlock();
    try self.refresh();

    const screen = &self.current;
    const announced = if (self.announced) |*v| v else {
        self.announced = .{};
        errdefer self.announced = null;
        try self.announced.?.set(screen);
        return .{};
    };

    const change: accessibility_text.Change = .init(announced.text.items, screen.snapshot.text.items);
    const selection = screen.selectionOrCaret();
    var changes: Changes = .{
        .text = change.diff != .none,
        // Output can scroll the screen and leave the caret at the same offset
        // in other text.
        .caret = change.apply(announced.selection.start) != selection.start or
            change.apply(announced.selection.end) != selection.end,
    };
    // Output of other panes would interrupt the one being read.
    if (changes.text and self.focused.load(.acquire) and
        !screen.view.scrolled_back and std.meta.eql(announced.view, screen.view))
        changes.output = try self.newOutput(announced.cps.items);
    errdefer SysFreeString(changes.output);
    if (changes.text or changes.caret or !std.meta.eql(announced.view, screen.view))
        try announced.set(screen);
    return changes;
}

fn newOutput(self: *Accessibility, old: []const u21) Allocator.Error!?BSTR {
    var output: std.ArrayList(u21) = .empty;
    defer output.deinit(alloc);
    {
        self.info_mutex.lock();
        defer self.info_mutex.unlock();
        try accessibility_text.newOutput(alloc, &output, old, self.current.cps.items, &self.echo);
    }
    return if (output.items.len == 0) null else try toBstr(output.items, null);
}

/// Forget the announced screen, so that a client that starts to listen later
/// is not told about everything that changed in between.
fn stopAnnouncing(self: *Accessibility) void {
    self.mutex.lock();
    defer self.mutex.unlock();
    if (self.announced) |*announced| announced.deinit();
    self.announced = null;
}

/// Run `body` on an up-to-date screen and return an HRESULT for it.
fn read(
    self: *Accessibility,
    context: anytype,
    comptime body: fn (*Accessibility, @TypeOf(context)) Error!i32,
) i32 {
    self.mutex.lock();
    defer self.mutex.unlock();
    self.refresh() catch |err| return hresult(err);
    return body(self, context) catch |err| hresult(err);
}

fn hresult(err: Error) i32 {
    return switch (err) {
        error.Closed => UIA_E_ELEMENTNOTAVAILABLE,
        error.OutOfMemory => E_OUTOFMEMORY,
    };
}

/// The rectangles of a range, one for each row, in client pixels.
fn rects(screen: *const Screen, range: Range, geometry: Geometry, out: *std.ArrayList([4]f64)) Allocator.Error!void {
    const cps = screen.cps.items;
    var row: u32 = 0;
    var col: u32 = 0;
    var i: usize = 0;
    while (i < range.end) {
        const row_start = i >= range.start;
        if (!row_start and cps[i] != '\n') {
            col += screen.snapshot.widths.items[i];
            i += 1;
            continue;
        }
        if (row_start) {
            var width: u32 = 0;
            while (i < range.end and cps[i] != '\n') : (i += 1) width += screen.snapshot.widths.items[i];
            try out.append(alloc, .{
                @floatFromInt(geometry.left + col * geometry.cell_width),
                @floatFromInt(geometry.top + row * geometry.cell_height),
                // A blank row still has a place to point at.
                @floatFromInt(@max(width, 1) * geometry.cell_width),
                @floatFromInt(geometry.cell_height),
            });
        }
        // Past the newline, if the range includes it.
        i += 1;
        row += 1;
        col = 0;
    }
}

fn encode(cp: u21, buf: *[2]u16) []const u16 {
    if (cp < 0x10000) {
        buf[0] = @intCast(cp);
        return buf[0..1];
    }
    buf.* = .{ @intCast(0xD800 + ((cp - 0x10000) >> 10)), @intCast(0xDC00 + ((cp - 0x10000) & 0x3FF)) };
    return buf;
}

/// At most `max` UTF-16 units of `cps`, without half of a surrogate pair.
fn toBstr(cps: []const u21, max: ?usize) Allocator.Error!BSTR {
    var units: usize = 0;
    var count: usize = 0;
    for (cps) |cp| {
        const len: usize = if (cp < 0x10000) 1 else 2;
        if (max) |m| if (units + len > m) break;
        units += len;
        count += 1;
    }
    const result = SysAllocStringLen(null, std.math.cast(u32, units) orelse return error.OutOfMemory) orelse
        return error.OutOfMemory;
    var out = result[0..units];
    for (cps[0..count]) |cp| {
        var buf: [2]u16 = undefined;
        const encoded = encode(cp, &buf);
        @memcpy(out[0..encoded.len], encoded);
        out = out[encoded.len..];
    }
    return result;
}

fn foldCase(cp: u21) u21 {
    // With a single character in the low word, CharLowerW returns that
    // character in lower case.
    return if (cp < 0x10000) @truncate(CharLowerW(cp)) else cp;
}

/// A range that a client holds. The layout matches accessibility.cpp.
const Position = extern struct {
    start: usize = 0,
    end: usize = 0,
    previous: ?*Position = null,
    next: ?*Position = null,

    fn range(self: *const Position) Range {
        return .{ .start = self.start, .end = self.end };
    }

    fn set(self: *Position, value: Range) void {
        self.start = value.start;
        self.end = value.end;
    }

    fn endpoint(self: *const Position, end: c_int) usize {
        return if (end != 0) self.end else self.start;
    }

    /// Set one endpoint. The other one goes along if it would be passed.
    fn setEndpoint(self: *Position, end: c_int, pos: usize) void {
        if (end != 0) {
            self.end = pos;
            self.start = @min(self.start, pos);
        } else {
            self.start = pos;
            self.end = @max(self.end, pos);
        }
    }
};

fn insertRange(self: *Accessibility, range: *Position, value: Range) void {
    range.* = .{ .start = value.start, .end = value.end, .previous = &self.ranges, .next = self.ranges.next };
    if (self.ranges.next) |next| next.previous = range;
    self.ranges.next = range;
}

/// A slim reader/writer lock, used as a mutex. Unlike `std.Io.Mutex` it works
/// after the app's `Io` is gone.
const Lock = struct {
    srw: ?*anyopaque = null,

    fn lock(self: *Lock) void {
        AcquireSRWLockExclusive(&self.srw);
    }

    fn unlock(self: *Lock) void {
        ReleaseSRWLockExclusive(&self.srw);
    }
};

const S_OK: i32 = 0;
const S_FALSE: i32 = 1;
const E_OUTOFMEMORY: i32 = @bitCast(@as(u32, 0x8007000E));
const UIA_E_ELEMENTNOTAVAILABLE: i32 = @bitCast(@as(u32, 0x80040201));

const Provider = opaque {};
const BSTR = [*:0]u16;
const SAFEARRAY = opaque {};
const VT_R8: u16 = 5;

extern "kernel32" fn AcquireSRWLockExclusive(*?*anyopaque) callconv(.winapi) void;
extern "kernel32" fn ReleaseSRWLockExclusive(*?*anyopaque) callconv(.winapi) void;
extern "user32" fn CharLowerW(usize) callconv(.winapi) usize;
extern "oleaut32" fn SysAllocStringLen(?[*]const u16, u32) callconv(.winapi) ?BSTR;
extern "oleaut32" fn SysStringLen(BSTR) callconv(.winapi) u32;
extern "oleaut32" fn SysFreeString(?BSTR) callconv(.winapi) void;
extern "oleaut32" fn SafeArrayCreateVector(u16, i32, u32) callconv(.winapi) ?*SAFEARRAY;
extern "oleaut32" fn SafeArrayDestroy(*SAFEARRAY) callconv(.winapi) i32;
extern "oleaut32" fn SafeArrayAccessData(*SAFEARRAY, *[*]f64) callconv(.winapi) i32;
extern "oleaut32" fn SafeArrayUnaccessData(*SAFEARRAY) callconv(.winapi) i32;

extern fn ghostty_accessibility_provider_create(*Accessibility, w32.HWND) ?*Provider;
extern fn ghostty_accessibility_provider_release(*Provider) void;
extern fn ghostty_accessibility_provider_return(*Provider, w32.HWND, usize, isize) isize;
extern fn ghostty_accessibility_window_destroyed(w32.HWND) void;
extern fn ghostty_accessibility_provider_schedule_check(*Provider, u32) void;
extern fn ghostty_accessibility_provider_focus_changed(*Provider) void;
extern fn ghostty_accessibility_provider_disconnect(*Provider) void;
extern fn ghostty_accessibility_provider_raise(*Provider, text: i32, caret: i32, output: ?BSTR) void;
extern fn ghostty_accessibility_clients_listening() i32;

comptime {
    // Referenced only from accessibility.cpp.
    _ = exports;
}

const exports = struct {
    export fn ghostty_accessibility_destroy(self: *Accessibility) void {
        self.current.deinit();
        self.scratch.deinit();
        if (self.announced) |*announced| announced.deinit();
        self.title.deinit(alloc);
        self.echo.clear();
        alloc.destroy(self);
    }

    export fn ghostty_accessibility_check(self: *Accessibility) void {
        self.check_again.store(false, .seq_cst);
        {
            self.info_mutex.lock();
            defer self.info_mutex.unlock();
            self.echo.expire(w32.GetTickCount64());
        }
        if (ghostty_accessibility_clients_listening() == 0) {
            self.stopAnnouncing();
        } else if (self.takeChanges()) |changes| {
            defer SysFreeString(changes.output);
            ghostty_accessibility_provider_raise(
                self.provider,
                @intFromBool(changes.text),
                @intFromBool(changes.caret),
                changes.output,
            );
        } else |err| switch (err) {
            error.Closed => {},
            error.OutOfMemory => log.warn("out of memory while checking for accessibility changes", .{}),
        }
        // A client can keep the events above waiting, and frames drawn
        // meanwhile did not schedule another check.
        self.check_pending.store(false, .seq_cst);
        if (self.check_again.load(.seq_cst)) self.scheduleCheck();
    }

    export fn ghostty_accessibility_name(self: *Accessibility) ?BSTR {
        self.info_mutex.lock();
        defer self.info_mutex.unlock();
        const fallback = std.unicode.utf8ToUtf16LeStringLiteral("Terminal");
        const title: []const u16 = if (self.title.items.len > 0) self.title.items else fallback;
        return SysAllocStringLen(title.ptr, @intCast(title.len));
    }

    export fn ghostty_accessibility_focused(self: *Accessibility) i32 {
        return @intFromBool(self.focused.load(.acquire));
    }

    const Kind = enum(c_int) { document, selection, caret };

    export fn ghostty_accessibility_range(self: *Accessibility, range: *Position, kind: Kind) i32 {
        const Context = struct { range: *Position, kind: Kind };
        return self.read(Context{ .range = range, .kind = kind }, struct {
            fn f(a: *Accessibility, c: Context) Error!i32 {
                const screen = &a.current;
                a.insertRange(c.range, switch (c.kind) {
                    .document => .{ .start = 0, .end = screen.cps.items.len },
                    .selection => screen.selectionOrCaret(),
                    .caret => .{ .start = screen.caret(), .end = screen.caret() },
                });
                return S_OK;
            }
        }.f);
    }

    export fn ghostty_accessibility_range_from_point(self: *Accessibility, range: *Position, x: f64, y: f64) i32 {
        var origin: w32.POINT = .{ .x = 0, .y = 0 };
        if (w32.ClientToScreen(self.hwnd, &origin) == 0) return UIA_E_ELEMENTNOTAVAILABLE;
        const Context = struct { range: *Position, x: f64, y: f64 };
        return self.read(Context{
            .range = range,
            .x = x - @as(f64, @floatFromInt(origin.x)),
            .y = y - @as(f64, @floatFromInt(origin.y)),
        }, struct {
            fn f(a: *Accessibility, c: Context) Error!i32 {
                const pos = a.positionAt(c.x, c.y);
                a.insertRange(c.range, .{ .start = pos, .end = pos });
                return S_OK;
            }
        }.f);
    }

    export fn ghostty_accessibility_range_clone(self: *Accessibility, range: *Position, from: *const Position) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.insertRange(range, from.range());
    }

    export fn ghostty_accessibility_range_remove(self: *Accessibility, range: *Position) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        // Null for a range that could not be created.
        const previous = range.previous orelse return;
        previous.next = range.next;
        if (range.next) |next| next.previous = previous;
    }

    export fn ghostty_accessibility_range_compare(
        self: *Accessibility,
        a: *const Position,
        a_end: c_int,
        b: *const Position,
        b_end: c_int,
        result: *c_int,
    ) i32 {
        self.mutex.lock();
        defer self.mutex.unlock();
        result.* = switch (std.math.order(a.endpoint(a_end), b.endpoint(b_end))) {
            .lt => -1,
            .eq => 0,
            .gt => 1,
        };
        return S_OK;
    }

    export fn ghostty_accessibility_range_expand(self: *Accessibility, range: *Position, unit: Unit) i32 {
        const Context = struct { range: *Position, unit: Unit };
        return self.read(Context{ .range = range, .unit = unit }, struct {
            fn f(a: *Accessibility, c: Context) Error!i32 {
                c.range.set(a.current.text().enclosing(c.range.start, c.unit));
                return S_OK;
            }
        }.f);
    }

    export fn ghostty_accessibility_range_move(
        self: *Accessibility,
        range: *Position,
        unit: Unit,
        count: c_int,
        moved: *c_int,
    ) i32 {
        moved.* = 0;
        if (count == 0) return S_OK;
        const Context = struct { range: *Position, unit: Unit, count: c_int, moved: *c_int };
        return self.read(Context{ .range = range, .unit = unit, .count = count, .moved = moved }, struct {
            fn f(a: *Accessibility, c: Context) Error!i32 {
                const text = a.current.text();
                const empty = c.range.start == c.range.end;
                const from = if (empty) c.range.start else text.enclosing(c.range.start, c.unit).start;
                const to = text.moveUnit(from, c.unit, c.count);
                c.moved.* = to.count;
                c.range.set(if (empty)
                    .{ .start = to.pos, .end = to.pos }
                else
                    text.enclosing(to.pos, c.unit));
                return S_OK;
            }
        }.f);
    }

    export fn ghostty_accessibility_range_move_endpoint(
        self: *Accessibility,
        range: *Position,
        end: c_int,
        unit: Unit,
        count: c_int,
        moved: *c_int,
    ) i32 {
        moved.* = 0;
        const Context = struct { range: *Position, end: c_int, unit: Unit, count: c_int, moved: *c_int };
        return self.read(Context{
            .range = range,
            .end = end,
            .unit = unit,
            .count = count,
            .moved = moved,
        }, struct {
            fn f(a: *Accessibility, c: Context) Error!i32 {
                const to = a.current.text().moveEndpoint(c.range.endpoint(c.end), c.unit, c.count);
                c.moved.* = to.count;
                c.range.setEndpoint(c.end, to.pos);
                return S_OK;
            }
        }.f);
    }

    export fn ghostty_accessibility_range_set_endpoint(
        self: *Accessibility,
        range: *Position,
        end: c_int,
        from: *const Position,
        from_end: c_int,
    ) i32 {
        self.mutex.lock();
        defer self.mutex.unlock();
        range.setEndpoint(end, from.endpoint(from_end));
        return S_OK;
    }

    /// `max` is in UTF-16 units, and -1 for all of the text.
    export fn ghostty_accessibility_range_text(
        self: *Accessibility,
        range: *const Position,
        max: c_int,
        result: *?BSTR,
    ) i32 {
        const Context = struct { range: *const Position, max: c_int, result: *?BSTR };
        return self.read(Context{ .range = range, .max = max, .result = result }, struct {
            fn f(a: *Accessibility, c: Context) Error!i32 {
                c.result.* = try toBstr(
                    a.current.cps.items[c.range.start..c.range.end],
                    if (c.max < 0) null else @intCast(c.max),
                );
                return S_OK;
            }
        }.f);
    }

    /// Returns S_FALSE, and does not set `found`, without a match.
    export fn ghostty_accessibility_range_find(
        self: *Accessibility,
        range: *const Position,
        utf16: [*]const u16,
        len: usize,
        backward: i32,
        ignore_case: i32,
        found: *Position,
    ) i32 {
        const needle = alloc.alloc(u21, len) catch return E_OUTOFMEMORY;
        defer alloc.free(needle);
        var needle_len: usize = 0;
        var it: std.unicode.Utf16LeIterator = .init(utf16[0..len]);
        // The terminal text has no unpaired surrogates to find.
        while (it.nextCodepoint() catch return S_FALSE) |cp| : (needle_len += 1) needle[needle_len] = cp;

        const Context = struct { range: Range, needle: []const u21, backward: bool, ignore_case: bool, found: *Position };
        return self.read(Context{
            .range = range.range(),
            .needle = needle[0..needle_len],
            .backward = backward != 0,
            .ignore_case = ignore_case != 0,
            .found = found,
        }, struct {
            fn f(a: *Accessibility, c: Context) Error!i32 {
                const text = a.current.text();
                const match = (if (c.ignore_case)
                    text.find(c.range, c.needle, c.backward, foldCase)
                else
                    text.find(c.range, c.needle, c.backward, null)) orelse return S_FALSE;
                a.insertRange(c.found, match);
                return S_OK;
            }
        }.f);
    }

    /// Screen rectangles as a vector of left, top, width and height.
    export fn ghostty_accessibility_range_rects(
        self: *Accessibility,
        range: *const Position,
        result: *?*SAFEARRAY,
    ) i32 {
        var origin: w32.POINT = .{ .x = 0, .y = 0 };
        if (w32.ClientToScreen(self.hwnd, &origin) == 0) return UIA_E_ELEMENTNOTAVAILABLE;
        const Context = struct { range: *const Position, origin: w32.POINT, result: *?*SAFEARRAY };
        return self.read(Context{ .range = range, .origin = origin, .result = result }, struct {
            fn f(a: *Accessibility, c: Context) Error!i32 {
                var list: std.ArrayList([4]f64) = .empty;
                defer list.deinit(alloc);
                a.info_mutex.lock();
                const geometry = a.geometry;
                a.info_mutex.unlock();
                try rects(&a.current, c.range.range(), geometry, &list);

                const array = SafeArrayCreateVector(VT_R8, 0, @intCast(list.items.len * 4)) orelse
                    return error.OutOfMemory;
                var data: [*]f64 = undefined;
                const hr = SafeArrayAccessData(array, &data);
                if (hr < 0) {
                    _ = SafeArrayDestroy(array);
                    return hr;
                }
                for (list.items, 0..) |rect, i| data[i * 4 ..][0..4].* = .{
                    rect[0] + @as(f64, @floatFromInt(c.origin.x)),
                    rect[1] + @as(f64, @floatFromInt(c.origin.y)),
                    rect[2],
                    rect[3],
                };
                _ = SafeArrayUnaccessData(array);
                c.result.* = array;
                return S_OK;
            }
        }.f);
    }
};

/// The character nearest to a point in client pixels.
fn positionAt(self: *Accessibility, x: f64, y: f64) usize {
    self.info_mutex.lock();
    const geometry = self.geometry;
    self.info_mutex.unlock();
    const grid = a11y.offsets.pointToGrid(
        @floatCast(x - @as(f64, @floatFromInt(geometry.left))),
        @floatCast(y - @as(f64, @floatFromInt(geometry.top))),
        @floatFromInt(geometry.cell_width),
        @floatFromInt(geometry.cell_height),
    );
    return a11y.offsets.offsetAtGrid(
        self.current.snapshot.text.items,
        self.current.snapshot.cellWidths(),
        grid.row,
        grid.col,
    );
}

const testing = std.testing;

/// A terminal and the state that reads it, without a window or COM objects.
const TestPane = struct {
    term: terminal.Terminal,
    stream: terminal.TerminalStream,
    mutex: std.Io.Mutex,
    state: renderer.State,
    accessibility: *Accessibility,

    fn init(self: *TestPane, cols: u16, rows: u16) !void {
        self.term = try .init(testing.io, testing.allocator, .{ .cols = cols, .rows = rows });
        errdefer self.term.deinit(testing.allocator);
        self.stream = self.term.vtStream();
        self.mutex = .init;
        self.state = .{ .mutex = &self.mutex, .terminal = &self.term };
        self.accessibility = try alloc.create(Accessibility);
        self.accessibility.* = .{ .hwnd = undefined, .geometry = .{} };
        self.accessibility.attach(&self.state);
    }

    fn deinit(self: *TestPane) void {
        exports.ghostty_accessibility_destroy(self.accessibility);
        self.stream.deinit();
        self.term.deinit(testing.allocator);
    }

    /// Write output and draw a frame of it.
    fn write(self: *TestPane, output: []const u8) void {
        self.stream.nextSlice(output);
        self.accessibility.dirty.store(true, .release);
    }

    fn expectText(self: *TestPane, range: *const Position, expected: []const u8) !void {
        var bstr: ?BSTR = null;
        try testing.expectEqual(S_OK, exports.ghostty_accessibility_range_text(self.accessibility, range, -1, &bstr));
        try expectBstr(bstr, expected);
    }

    fn expectBstr(bstr: ?BSTR, expected: []const u8) !void {
        defer SysFreeString(bstr);
        const text = try std.unicode.utf16LeToUtf8Alloc(testing.allocator, bstr.?[0..SysStringLen(bstr.?)]);
        defer testing.allocator.free(text);
        try testing.expectEqualStrings(expected, text);
    }

    const ExpectedChanges = struct { text: bool = false, caret: bool = false, output: ?[]const u8 = null };

    fn expectChanges(self: *TestPane, expected: ExpectedChanges) !void {
        const changes = try self.accessibility.takeChanges();
        errdefer SysFreeString(changes.output);
        try testing.expectEqual(expected.text, changes.text);
        try testing.expectEqual(expected.caret, changes.caret);
        try testing.expectEqual(expected.output != null, changes.output != null);
        if (expected.output) |output| try expectBstr(changes.output, output);
    }
};

test "accessibility: a client reads the text, the caret and units of the text" {
    var pane: TestPane = undefined;
    try pane.init(12, 4);
    defer pane.deinit();
    const a = pane.accessibility;
    pane.write("one two\r\n日本 😀\r\n$ ");

    var document: Position = .{};
    try testing.expectEqual(S_OK, exports.ghostty_accessibility_range(a, &document, .document));
    defer exports.ghostty_accessibility_range_remove(a, &document);
    try pane.expectText(&document, "one two\n日本 😀\n$ \n");

    // A limit does not split the emoji, which takes two UTF-16 units.
    var bstr: ?BSTR = null;
    try testing.expectEqual(S_OK, exports.ghostty_accessibility_range_text(a, &document, 12, &bstr));
    try TestPane.expectBstr(bstr, "one two\n日本 ");

    var caret: Position = .{};
    try testing.expectEqual(S_OK, exports.ghostty_accessibility_range(a, &caret, .selection));
    defer exports.ghostty_accessibility_range_remove(a, &caret);
    try testing.expectEqual(Range{ .start = 15, .end = 15 }, caret.range());
    try testing.expectEqual(S_OK, exports.ghostty_accessibility_range_expand(a, &caret, .line));
    try pane.expectText(&caret, "$ \n");
    var moved: c_int = 0;
    try testing.expectEqual(S_OK, exports.ghostty_accessibility_range_move(a, &caret, .line, -2, &moved));
    try testing.expectEqual(-2, moved);
    try pane.expectText(&caret, "one two\n");
    try testing.expectEqual(S_OK, exports.ghostty_accessibility_range_move(a, &caret, .word, 1, &moved));
    try pane.expectText(&caret, "two\n");
    // The end goes along when the start passes it.
    try testing.expectEqual(S_OK, exports.ghostty_accessibility_range_move_endpoint(a, &caret, 0, .line, 2, &moved));
    try testing.expectEqual(Range{ .start = 13, .end = 13 }, caret.range());

    var found: Position = .{};
    const needle = std.unicode.utf8ToUtf16LeStringLiteral("TWO");
    try testing.expectEqual(S_FALSE, exports.ghostty_accessibility_range_find(a, &document, needle, 3, 0, 0, &found));
    try testing.expectEqual(S_OK, exports.ghostty_accessibility_range_find(a, &document, needle, 3, 0, 1, &found));
    defer exports.ghostty_accessibility_range_remove(a, &found);
    try pane.expectText(&found, "two");
}

test "accessibility: the selection, as far as it is in view" {
    var pane: TestPane = undefined;
    try pane.init(10, 3);
    defer pane.deinit();
    const a = pane.accessibility;
    pane.write("one\r\ntwo 日本\r\nthree");

    const screen = pane.term.screens.active;
    const pages = &screen.pages;
    try screen.select(.init(
        pages.pin(.{ .active = .{ .x = 0, .y = 1 } }).?,
        pages.pin(.{ .active = .{ .x = 4, .y = 1 } }).?,
        false,
    ));
    a.dirty.store(true, .release);
    var range: Position = .{};
    try testing.expectEqual(S_OK, exports.ghostty_accessibility_range(a, &range, .selection));
    try pane.expectText(&range, "two 日");
    exports.ghostty_accessibility_range_remove(a, &range);

    // Its first row scrolls out of view, and then all of it.
    try screen.select(.init(
        pages.pin(.{ .active = .{ .x = 1, .y = 0 } }).?,
        pages.pin(.{ .active = .{ .x = 2, .y = 1 } }).?,
        false,
    ));
    pane.write("\r\nfour");
    try testing.expectEqual(S_OK, exports.ghostty_accessibility_range(a, &range, .selection));
    try pane.expectText(&range, "two");
    exports.ghostty_accessibility_range_remove(a, &range);
    pane.write("\r\nfive");
    try testing.expectEqual(S_OK, exports.ghostty_accessibility_range(a, &range, .selection));
    defer exports.ghostty_accessibility_range_remove(a, &range);
    try testing.expectEqual(a.current.caret(), range.start);
    try testing.expectEqual(a.current.caret(), range.end);
}

test "accessibility: each row of a range has a rectangle" {
    var pane: TestPane = undefined;
    try pane.init(10, 4);
    defer pane.deinit();
    const a = pane.accessibility;
    pane.write("ab日c\r\n\r\nxyz");
    try a.refresh();

    // A 10 by 20 pixel cell with 4 pixels of padding, at 100% and 150%.
    for ([_]Geometry{
        .{ .cell_width = 10, .cell_height = 20, .left = 4, .top = 4 },
        .{ .cell_width = 15, .cell_height = 30, .left = 6, .top = 6 },
    }) |geometry| {
        a.geometry = geometry;
        const w: f64 = @floatFromInt(geometry.cell_width);
        const h: f64 = @floatFromInt(geometry.cell_height);
        const left: f64 = @floatFromInt(geometry.left);
        const top: f64 = @floatFromInt(geometry.top);
        var list: std.ArrayList([4]f64) = .empty;
        defer list.deinit(alloc);

        try rects(&a.current, .{ .start = 2, .end = 8 }, geometry, &list);
        try testing.expectEqualSlices([4]f64, &.{
            .{ left + 2 * w, top, 3 * w, h },
            .{ left, top + h, w, h },
            .{ left, top + 2 * h, 2 * w, h },
        }, list.items);

        list.clearRetainingCapacity();
        try rects(&a.current, .{ .start = 3, .end = 3 }, geometry, &list);
        try testing.expectEqual(0, list.items.len);

        // The inverse: the second column of the wide character, the space
        // right of a row, and points outside the text.
        try testing.expectEqual(2, a.positionAt(left + 3.5 * w, top + 1));
        try testing.expectEqual(4, a.positionAt(left + 9 * w, top + 1));
        try testing.expectEqual(7, a.positionAt(left + 1.5 * w, top + 2.5 * h));
        try testing.expectEqual(0, a.positionAt(-50, -50));
        try testing.expectEqual(a.current.cps.items.len, a.positionAt(9999, 9999));
    }
}

test "accessibility: a range follows its text while output scrolls" {
    var pane: TestPane = undefined;
    try pane.init(10, 3);
    defer pane.deinit();
    const a = pane.accessibility;
    pane.write("one\r\ntwo\r\nthree");

    var range: Position = .{};
    try testing.expectEqual(S_OK, exports.ghostty_accessibility_range(a, &range, .caret));
    defer exports.ghostty_accessibility_range_remove(a, &range);
    var moved: c_int = 0;
    _ = exports.ghostty_accessibility_range_move(a, &range, .line, -1, &moved);
    _ = exports.ghostty_accessibility_range_expand(a, &range, .line);
    var clone: Position = .{};
    exports.ghostty_accessibility_range_clone(a, &clone, &range);
    try pane.expectText(&range, "three");
    _ = exports.ghostty_accessibility_range_move(a, &range, .line, -1, &moved);
    try pane.expectText(&range, "two\n");

    pane.write("\r\nfour");
    try pane.expectText(&range, "two\n");
    try pane.expectText(&clone, "three");
    exports.ghostty_accessibility_range_remove(a, &clone);
    // Out of view, it is empty and still valid.
    pane.write("\r\nfive\r\nsix");
    try pane.expectText(&range, "");
    try testing.expectEqual(0, range.start);
}

test "accessibility: changes and new output" {
    var pane: TestPane = undefined;
    try pane.init(20, 4);
    defer pane.deinit();
    const a = pane.accessibility;
    a.focused.store(true, .release);
    pane.write("$ ");

    // What is there when a client starts to listen is not new.
    try pane.expectChanges(.{});
    try pane.expectChanges(.{});

    a.typed(std.unicode.utf8ToUtf16LeStringLiteral("ls"));
    pane.write("ls");
    try pane.expectChanges(.{ .text = true, .caret = true });
    pane.write("\r\nfile\r\n$ ");
    try pane.expectChanges(.{ .text = true, .caret = true, .output = "file\n$\n" });
    pane.write("\x1b[D");
    try pane.expectChanges(.{ .caret = true });

    // Only the focused pane speaks.
    a.focused.store(false, .release);
    pane.write("\r\nquiet");
    try pane.expectChanges(.{ .text = true, .caret = true });
    a.focused.store(true, .release);
    pane.write("\r\nloud");
    try pane.expectChanges(.{ .text = true, .caret = true, .output = "loud\n" });

    // Rows that scrolling back or a new size brings into view are old.
    pane.term.scrollViewport(.{ .delta = -1 });
    a.dirty.store(true, .release);
    try testing.expectEqual(null, (try a.takeChanges()).output);
    pane.term.scrollViewport(.bottom);
    a.dirty.store(true, .release);
    try testing.expectEqual(null, (try a.takeChanges()).output);
    try pane.term.resize(testing.allocator, .{ .cols = 20, .rows = 5 });
    a.dirty.store(true, .release);
    try testing.expectEqual(null, (try a.takeChanges()).output);

    // And so is what appeared while no client listened.
    a.stopAnnouncing();
    pane.write("\r\nmissed");
    try pane.expectChanges(.{});
}

test "accessibility: the snapshot is kept until a frame, unless the pane is hidden" {
    var pane: TestPane = undefined;
    try pane.init(10, 1);
    defer pane.deinit();
    const a = pane.accessibility;
    pane.write("a");
    var document: Position = .{};
    try testing.expectEqual(S_OK, exports.ghostty_accessibility_range(a, &document, .document));
    defer exports.ghostty_accessibility_range_remove(a, &document);

    pane.stream.nextSlice("b");
    try pane.expectText(&document, "a");
    a.setVisible(false);
    var hidden: Position = .{};
    try testing.expectEqual(S_OK, exports.ghostty_accessibility_range(a, &hidden, .document));
    defer exports.ghostty_accessibility_range_remove(a, &hidden);
    try pane.expectText(&hidden, "ab");
}

test "accessibility: a closed pane fails requests, and its ranges stay valid" {
    var pane: TestPane = undefined;
    try pane.init(10, 2);
    defer pane.deinit();
    const a = pane.accessibility;
    pane.write("text");
    var range: Position = .{};
    try testing.expectEqual(S_OK, exports.ghostty_accessibility_range(a, &range, .document));

    a.closed = true;
    a.renderer_state = null;
    var bstr: ?BSTR = null;
    try testing.expectEqual(
        UIA_E_ELEMENTNOTAVAILABLE,
        exports.ghostty_accessibility_range_text(a, &range, -1, &bstr),
    );
    try testing.expectEqual(null, bstr);
    var late: Position = .{};
    try testing.expectEqual(UIA_E_ELEMENTNOTAVAILABLE, exports.ghostty_accessibility_range(a, &late, .document));
    exports.ghostty_accessibility_range_remove(a, &late);
    exports.ghostty_accessibility_range_remove(a, &range);
    try testing.expectEqual(null, a.ranges.next);
    try testing.expectError(error.Closed, a.takeChanges());
}

test "accessibility: the name is the title, or Terminal without one" {
    var pane: TestPane = undefined;
    try pane.init(10, 2);
    defer pane.deinit();
    const a = pane.accessibility;
    try TestPane.expectBstr(exports.ghostty_accessibility_name(a), "Terminal");
    a.setTitle("vim — 日本 😀");
    try TestPane.expectBstr(exports.ghostty_accessibility_name(a), "vim — 日本 😀");
    a.setTitle("bad \xff title");
    try TestPane.expectBstr(exports.ghostty_accessibility_name(a), "Terminal");
    a.setTitle(null);
    try TestPane.expectBstr(exports.ghostty_accessibility_name(a), "Terminal");
}
