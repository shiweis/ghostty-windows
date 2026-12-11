//! Native, searchable tab overview. All state and HWNDs belong to the app
//! thread. Results identify a live surface, never a possibly-stale tab index.
const TabOverview = @This();

const std = @import("std");
const Window = @import("Window.zig");
const Surface = @import("Surface.zig");
const SplitTree = @import("../../datastruct/split_tree.zig").SplitTree;
const w32 = @import("win32.zig");

pub const class_name = std.unicode.utf8ToUtf16LeStringLiteral("GhosttyTabOverview");
pub const search_id = 1001;
pub const list_id = 1002;
const open_id = 1;
const cancel_id = 2;
const close_id = 3;
const merge_vertical_id = 4;
const merge_horizontal_id = 5;
const max_tabs = 64;
const ws_tabstop = 0x00010000;
const ws_sysmenu = 0x00080000;
const lb_addstring = 0x0180;
const lb_resetcontent = 0x0184;
const lb_setcursel = 0x0186;
const lb_getcursel = 0x0188;
const lb_gettopindex = 0x018E;
const lb_settopindex = 0x0197;
const wm_setredraw = 0x000B;
const lb_getselcount = 0x0190;
const lb_getselitems = 0x0191;
const lbs_ownerdrawfixed = 0x0010;
const lbs_hasstrings = 0x0040;
const wm_drawitem = 0x002B;
const od_selected = 0x0001;

const DrawItemStruct = extern struct {
    ctl_type: u32,
    ctl_id: u32,
    item_id: u32,
    item_action: u32,
    item_state: u32,
    hwnd_item: ?w32.HWND,
    hdc: w32.HDC,
    rc_item: w32.RECT,
    item_data: usize,
};

owner: ?*Window = null,
hwnd: ?w32.HWND = null,
edit: ?w32.HWND = null,
list: ?w32.HWND = null,
open_button: ?w32.HWND = null,
close_button: ?w32.HWND = null,
cancel_button: ?w32.HWND = null,
merge_vertical_button: ?w32.HWND = null,
merge_horizontal_button: ?w32.HWND = null,
label: ?w32.HWND = null,
status: ?w32.HWND = null,
font: ?*anyopaque = null,
brush: ?w32.HBRUSH = null,
edit_brush: ?w32.HBRUSH = null,
edit_background: u32 = 0,
background: u32 = 0,
foreground: u32 = 0,
scale: f32 = 1,
active: bool = false,
updating: bool = false,
results: [max_tabs]u64 = undefined,
count: usize = 0,

pub fn registerClass(instance: w32.HINSTANCE) !u16 {
    const atom = w32.RegisterClassExW(&.{
        .cbSize = @sizeOf(w32.WNDCLASSEXW),
        .style = 0,
        .lpfnWndProc = &wndProc,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .hInstance = instance,
        .hIcon = null,
        .hCursor = w32.LoadCursorW(null, w32.IDC_ARROW),
        .hbrBackground = null,
        .lpszMenuName = null,
        .lpszClassName = class_name,
        .hIconSm = null,
    });
    if (atom == 0) return error.Win32Error;
    return atom;
}

pub fn toggle(self: *TabOverview, owner: *Window) !void {
    if (self.active) {
        self.hide(true);
        return;
    }
    if (owner.closing or owner.is_quick_terminal or owner.tab_count == 0) return;
    try self.create(owner);
    // Other popups must not retain focus or float over the overview.
    owner.cancelTabRename();
    if (owner.getActiveSurface()) |surface| {
        if (surface.search_active) surface.setSearchActive(false, "");
        if (surface.palette_active) surface.setCommandPaletteActive(false);
    }
    self.active = true;
    self.count = 0; // Reopening starts on the current tab, not a canceled selection.
    _ = w32.SetWindowTextW(self.edit.?, std.unicode.utf8ToUtf16LeStringLiteral(""));
    self.refresh();
    self.position();
    _ = w32.ShowWindow(self.hwnd.?, w32.SW_SHOW);
    _ = w32.SetFocus(self.edit.?);
}

pub fn hide(self: *TabOverview, restore_focus: bool) void {
    self.active = false;
    if (self.hwnd) |hwnd| _ = w32.ShowWindow(hwnd, w32.SW_HIDE);
    if (restore_focus) {
        const owner = self.owner orelse return;
        if (owner.closing) return;
        if (owner.getActiveSurface()) |surface| {
            if (surface.hwnd) |hwnd| _ = w32.SetFocus(hwnd);
        }
    }
}

pub fn deinit(self: *TabOverview) void {
    self.active = false;
    if (self.hwnd) |hwnd| {
        // DestroyWindow pumps messages; do not expose this object during teardown.
        _ = w32.SetWindowLongPtrW(hwnd, w32.GWLP_USERDATA, 0);
        _ = w32.DestroyWindow(hwnd);
    }
    if (self.font) |font| _ = w32.DeleteObject(font);
    if (self.brush) |brush| _ = w32.DeleteObject(brush);
    if (self.edit_brush) |brush| _ = w32.DeleteObject(brush);
    self.* = .{};
}

fn control(self: *TabOverview, class: [*:0]const u16, text: [*:0]const u16, style: u32, id: usize) !w32.HWND {
    return w32.CreateWindowExW(
        0,
        class,
        text,
        w32.WS_CHILD | w32.WS_VISIBLE_STYLE | style,
        0,
        0,
        1,
        1,
        self.hwnd,
        @ptrFromInt(id),
        self.owner.?.app.hinstance,
        null,
    ) orelse error.Win32Error;
}

fn create(self: *TabOverview, owner: *Window) !void {
    if (self.hwnd != null) return;
    self.owner = owner;
    self.scale = owner.scale;
    self.hwnd = w32.CreateWindowExW(
        w32.WS_EX_TOOLWINDOW,
        class_name,
        std.unicode.utf8ToUtf16LeStringLiteral("Tab overview"),
        w32.WS_POPUP,
        0,
        0,
        self.px(540),
        self.px(440),
        owner.hwnd,
        null,
        owner.app.hinstance,
        null,
    ) orelse return error.Win32Error;
    errdefer self.deinit();
    _ = w32.SetWindowLongPtrW(self.hwnd.?, w32.GWLP_USERDATA, @bitCast(@intFromPtr(self)));
    const static = std.unicode.utf8ToUtf16LeStringLiteral("STATIC");
    const button = std.unicode.utf8ToUtf16LeStringLiteral("BUTTON");
    const empty = std.unicode.utf8ToUtf16LeStringLiteral("");
    self.label = try self.control(static, std.unicode.utf8ToUtf16LeStringLiteral("Search &tabs"), 0, 1003);
    self.edit = try self.control(std.unicode.utf8ToUtf16LeStringLiteral("EDIT"), empty, ws_tabstop | w32.ES_AUTOHSCROLL, search_id);
    _ = w32.SendMessageW(
        self.edit.?,
        0x00D3,
        0x0003,
        @as(isize, 10 | (10 << 16)),
    );
    // Do not sort: list order follows tab order, with native scrolling and accessibility.
    self.list = try self.control(std.unicode.utf8ToUtf16LeStringLiteral("LISTBOX"), empty, w32.WS_BORDER | w32.WS_VSCROLL | ws_tabstop | 0x0010 | 0x0040 | 0x0100 | 0x0800, list_id);
    _ = w32.SendMessageW(self.list.?, 0x01A0, 0, @intCast(self.px(42)));
    self.status = try self.control(static, empty, 0, 1004);
    self.open_button = try self.control(button, std.unicode.utf8ToUtf16LeStringLiteral("&Switch"), ws_tabstop | 0x0001, open_id);
    self.close_button = try self.control(button, std.unicode.utf8ToUtf16LeStringLiteral("&Close tab"), ws_tabstop, close_id);
    self.cancel_button = try self.control(button, std.unicode.utf8ToUtf16LeStringLiteral("Cancel"), ws_tabstop, cancel_id);
    self.merge_vertical_button = try self.control(button, std.unicode.utf8ToUtf16LeStringLiteral("Merge vertical"), ws_tabstop, merge_vertical_id);
    self.merge_horizontal_button = try self.control(button, std.unicode.utf8ToUtf16LeStringLiteral("Merge horizontal"), ws_tabstop, merge_horizontal_id);
    _ = w32.SendMessageW(self.edit.?, 0x00C5, 255, 0); // EM_SETLIMITTEXT
    self.updateAppearance();
    self.layout();
}

fn px(self: *const TabOverview, value: f32) i32 {
    return @intFromFloat(@round(value * self.scale));
}

pub fn updateAppearance(self: *TabOverview) void {
    const owner = self.owner orelse return;
    const hwnd = self.hwnd orelse return;
    const colors = owner.app.chromeColors();
    self.background = colors.mix(0);
    self.foreground = colors.mix(255);
    self.edit_background = colors.mix(7);
    if (w32.CreateSolidBrush(self.edit_background)) |brush| {
        if (self.edit_brush) |old| _ = w32.DeleteObject(old);
        self.edit_brush = brush;
    }
    if (w32.CreateSolidBrush(self.background)) |brush| {
        if (self.brush) |old| _ = w32.DeleteObject(old);
        self.brush = brush;
    }
    const old_font = self.font;
    self.font = w32.CreateFontW(-self.px(16), 0, 0, 0, 400, 0, 0, 0, w32.DEFAULT_CHARSET, 0, 0, 0, 0, std.unicode.utf8ToUtf16LeStringLiteral("Segoe UI")) orelse old_font;
    const dark: u32 = @intFromBool(owner.app.windowThemeIsDark());
    _ = w32.DwmSetWindowAttribute(hwnd, w32.DWMWA_USE_IMMERSIVE_DARK_MODE, @ptrCast(&dark), @sizeOf(u32));
    const theme = Window.controlTheme(dark != 0);
    for ([_]?w32.HWND{
        self.label,
        self.edit,
        self.list,
        self.status,
        self.open_button,
        self.close_button,
        self.merge_vertical_button,
        self.merge_horizontal_button,
        self.cancel_button,
    }) |maybe| {
        const child = maybe orelse continue;
        _ = w32.SetWindowTheme(child, theme, null);
        if (self.font) |font| _ = w32.SendMessageW(child, w32.WM_SETFONT, @intFromPtr(font), 1);
    }
    if (old_font != self.font) {
        if (old_font) |font| _ = w32.DeleteObject(font);
    }
    _ = w32.InvalidateRect(hwnd, null, 1);
}

pub fn position(self: *TabOverview) void {
    const owner = self.owner orelse return;
    const hwnd = self.hwnd orelse return;

    var rect: w32.RECT = undefined;
    if (w32.GetWindowRect(owner.hwnd.?, &rect) == 0) return;

    var work = rect;
    var monitor: w32.MONITORINFO = undefined;
    monitor.cbSize = @sizeOf(w32.MONITORINFO);

    if (w32.GetMonitorInfoW(
        w32.MonitorFromWindow(owner.hwnd.?, w32.MONITOR_DEFAULTTONEAREST),
        &monitor,
    ) != 0) {
        work = monitor.rcWork;
    }

    const owner_width = rect.right - rect.left;
    const owner_height = rect.bottom - rect.top;

    const width = @min(self.px(540), owner_width);
    const height = @min(self.px(440), owner_height);

    const x = std.math.clamp(
        rect.left + @divTrunc(rect.right - rect.left - width, 2),
        work.left,
        work.right - width,
    );

    const y = std.math.clamp(
        rect.top + @divTrunc(rect.bottom - rect.top - height, 2),
        work.top,
        work.bottom - height,
    );

    _ = w32.SetWindowPos(
        hwnd,
        null,
        x,
        y,
        width,
        height,
        w32.SWP_NOZORDER | w32.SWP_NOACTIVATE,
    );
}

fn layout(self: *TabOverview) void {
    const hwnd = self.hwnd orelse return;
    var rect: w32.RECT = undefined;
    if (w32.GetClientRect(hwnd, &rect) == 0) return;

    const pad = self.px(20);
    const gap = self.px(10);
    const width = @max(1, rect.right - 2 * pad);
    const bottom = rect.bottom - pad;

    const label_height = self.px(24);
    const edit_height = self.px(36);
    const status_height = self.px(24);
    const button_height = self.px(36);
    const section_gap = self.px(12);

    if (self.label) |h|
        _ = w32.MoveWindow(h, pad, pad, width, label_height, 1);

    if (self.edit) |h|
        _ = w32.MoveWindow(h, pad, pad + label_height + gap, width, edit_height, 1);

    const buttons_y = bottom - button_height;
    const status_y = buttons_y - section_gap - status_height;
    const list_y = pad + label_height + gap + edit_height + section_gap;
    const min_list_height = self.px(100);
    const list_height = @max(min_list_height, status_y - section_gap - list_y);

    if (self.list) |h|
        _ = w32.MoveWindow(h, pad, list_y, width, list_height, 1);

    if (self.status) |h|
        _ = w32.MoveWindow(h, pad, status_y, width, status_height, 1);

    const button_widths = [_]i32{
        @divTrunc(width * 14, 100),
        @divTrunc(width * 14, 100),
        @divTrunc(width * 26, 100),
        @divTrunc(width * 26, 100),
        @divTrunc(width * 14, 100),
    };

    const buttons = [_]?w32.HWND{
        self.open_button,
        self.close_button,
        self.merge_vertical_button,
        self.merge_horizontal_button,
        self.cancel_button,
    };

    for (buttons, 0..) |maybe, i| {
        if (maybe) |h| {
            var x = pad;
            for (button_widths[0..i]) |previous_width| {
                x += previous_width + gap;
            }
            _ = w32.MoveWindow(h, x, buttons_y, button_widths[i], button_height, 1);
        }
    }
}

fn selectedID(self: *const TabOverview) ?u64 {
    const list = self.list orelse return null;
    const index = w32.SendMessageW(list, lb_getcursel, 0, 0);
    if (index < 0 or index >= self.count) return null;
    return self.results[@intCast(index)];
}

fn selectedTabIndices(
    self: *TabOverview,
    indices: *[max_tabs]usize,
) usize {
    const owner = self.owner orelse return 0;
    const list = self.list orelse return 0;

    const raw_count = w32.SendMessageW(list, lb_getselcount, 0, 0);
    if (raw_count <= 0) return 0;

    const count: usize = @intCast(raw_count);
    var positions: [max_tabs]i32 = undefined;

    const found = w32.SendMessageW(
        list,
        lb_getselitems,
        count,
        @bitCast(@intFromPtr(&positions)),
    );

    if (found <= 0) return 0;

    var result: usize = 0;
    for (positions[0..@intCast(found)]) |list_position| {
        if (list_position < 0) continue;

        const list_index: usize = @intCast(list_position);
        if (list_index >= self.count) continue;

        if (findTab(owner, self.results[list_index])) |tab_index| {
            indices[result] = tab_index;
            result += 1;
        }
    }

    return result;
}

fn updateSelectionStatus(self: *TabOverview) void {
    const status = self.status orelse return;

    var indices: [max_tabs]usize = undefined;
    const selected_count = self.selectedTabIndices(&indices);

    var text: [96:0]u16 = undefined;
    var buffer: [96]u8 = undefined;

    const message = std.mem.print(
        &buffer,
        "{d} selected of {d} tabs.",
        .{ selected_count, self.count },
    ) catch return;

    const len = std.unicode.utf8ToUtf16Le(&text, message) catch return;
    text[len] = 0;

    _ = w32.SetWindowTextW(status, &text);
}

fn mergeSelection(self: *TabOverview, direction: SplitTree(Surface).Split.Direction) void {
    const owner = self.owner orelse return;
    var indices: [max_tabs]usize = undefined;
    const count = self.selectedTabIndices(&indices);

    if (count < 2) {
        if (self.status) |status| {
            _ = w32.SetWindowTextW(
                status,
                std.unicode.utf8ToUtf16LeStringLiteral("Select at least two tabs to merge."),
            );
        }
        return;
    }

    const merged = owner.mergeTabs(indices[0..count], direction) catch {
        if (self.status) |status| {
            _ = w32.SetWindowTextW(
                status,
                std.unicode.utf8ToUtf16LeStringLiteral("Could not merge selected tabs."),
            );
        }
        return;
    };

    self.hide(true);
    if (!merged) return;
}

/// Find a current tab from its snapshot identity without dereferencing a stale pointer.
pub fn findTab(owner: *Window, id: u64) ?usize {
    for (0..owner.tab_count) |i| {
        var it = owner.tab_trees[i].iterator();
        while (it.next()) |entry| {
            if (entry.view.core_surface.id == id) return i;
        }
    }
    return null;
}

pub fn matches(title: []const u16, query: []const u16) bool {
    if (query.len == 0) return true;
    if (query.len > title.len) return false;
    for (0..title.len - query.len + 1) |i| {
        if (w32.CompareStringOrdinal(title[i..].ptr, @intCast(query.len), query.ptr, @intCast(query.len), 1) == 2) return true;
    }
    return false;
}

pub fn refresh(self: *TabOverview) void {
    if (!self.active or self.updating) return;
    const owner = self.owner orelse return;
    if (owner.closing or owner.tab_count == 0) {
        self.hide(false);
        return;
    }
    const list = self.list orelse return;
    const previous = self.selectedID();
    const previous_index = w32.SendMessageW(list, lb_getcursel, 0, 0);
    const top = w32.SendMessageW(list, lb_gettopindex, 0, 0);
    var query: [256]u16 = undefined;
    const query_len: usize = @intCast(w32.GetWindowTextW(self.edit.?, &query, query.len));
    self.updating = true;
    defer self.updating = false;
    _ = w32.SendMessageW(list, wm_setredraw, 0, 0);
    defer {
        _ = w32.SendMessageW(list, wm_setredraw, 1, 0);
        _ = w32.InvalidateRect(list, null, 1);
    }
    _ = w32.SendMessageW(list, lb_resetcontent, 0, 0);
    self.count = 0;
    var selected: usize = 0;
    for (0..@min(owner.tab_count, max_tabs)) |i| {
        var caption_buf: [260]u16 = undefined;
        const title = owner.displayCaption(i, &owner.tab_labels[i].caption, &caption_buf);
        if (!matches(title, query[0..query_len])) continue;
        var text: [288:0]u16 = undefined;
        var prefix_buf: [24]u8 = undefined;
        const prefix = std.mem.print(&prefix_buf, "{s}{d}. ", .{ if (i == owner.active_tab) "* " else "  ", i + 1 }) catch continue;
        const prefix_len = std.unicode.utf8ToUtf16Le(&text, prefix) catch continue;
        @memcpy(text[prefix_len..][0..title.len], title);
        text[prefix_len + title.len] = 0;
        if (w32.SendMessageW(list, lb_addstring, 0, @bitCast(@intFromPtr(&text))) < 0) continue;
        const id = owner.tab_active_surface[i].core_surface.id;
        self.results[self.count] = id;
        if (previous) |old| {
            if (id == old) selected = self.count;
        } else if (i == owner.active_tab) selected = self.count;
        self.count += 1;
    }
    if (self.count > 0) {
        _ = w32.SendMessageW(list, lb_setcursel, selected, 0);
        // Preserve manual scrolling on title-only updates. After reordering
        // or filtering, let LB_SETCURSEL keep the new selection in view.
        if (previous_index >= 0 and selected == previous_index and top > 0 and top < self.count)
            _ = w32.SendMessageW(list, lb_settopindex, @intCast(top), 0);
    }
    self.updateSelectionStatus();
    _ = w32.EnableWindow(self.open_button.?, if (self.count > 0) 1 else 0);
    _ = w32.EnableWindow(self.close_button.?, if (self.count > 0) 1 else 0);
}

pub fn activateSelection(self: *TabOverview) void {
    const id = self.selectedID() orelse return;
    const owner = self.owner orelse return;
    const index = findTab(owner, id) orelse {
        self.refresh();
        return;
    };
    self.hide(false);
    owner.selectTabIndex(index);
}

fn closeSelection(self: *TabOverview) void {
    const id = self.selectedID() orelse return;
    const owner = self.owner orelse return;
    self.hide(true);
    // Confirmation pumps messages and may destroy owner/self. Do not access
    // either after handing off; Window re-resolves the surface after a dialog.
    owner.requestCloseTab(id);
}

pub fn ownsInput(self: *const TabOverview, hwnd: w32.HWND) bool {
    return hwnd == self.hwnd or hwnd == self.edit or hwnd == self.list or
        hwnd == self.open_button or hwnd == self.close_button or hwnd == self.cancel_button;
}

/// Called before the app's surface-edit routing: our controls have a Window
/// owner, not a Surface pointer in the parent's GWLP_USERDATA.
pub fn handleKey(self: *TabOverview, hwnd: w32.HWND, vk: u16) bool {
    switch (vk) {
        w32.VK_ESCAPE => self.hide(true),
        w32.VK_RETURN => {
            if (hwnd == self.close_button) self.closeSelection() else if (hwnd == self.cancel_button) self.hide(true) else self.activateSelection();
        },
        w32.VK_UP, w32.VK_DOWN => {
            if (hwnd != self.edit) return false;
            if (self.count == 0) return true;
            const current = w32.SendMessageW(self.list.?, lb_getcursel, 0, 0);
            const selected: usize = if (current < 0) 0 else @intCast(current);
            const next = if (vk == w32.VK_UP) selected -| 1 else @min(selected + 1, self.count - 1);
            _ = w32.SendMessageW(self.list.?, lb_setcursel, next, 0);
        },
        else => return false,
    }
    return true;
}

fn wndProc(hwnd: w32.HWND, msg: u32, wparam: usize, lparam: isize) callconv(.winapi) isize {
    const userdata = w32.GetWindowLongPtrW(hwnd, w32.GWLP_USERDATA);
    if (userdata == 0) return w32.DefWindowProcW(hwnd, msg, wparam, lparam);
    const self: *TabOverview = @ptrFromInt(@as(usize, @bitCast(userdata)));
    switch (msg) {
        wm_drawitem => {
            if (wparam != list_id) return 0;

            const draw: *const DrawItemStruct = @ptrFromInt(
                @as(usize, @bitCast(lparam)),
            );
            const item = draw.*;

            if (item.item_id == std.math.maxInt(u32)) return 1;

            const selected = (item.item_state & od_selected) != 0;
            const owner = self.owner orelse return 1;
            const colors = owner.app.chromeColors();
            const bg = if (selected) colors.mix(25) else self.background;
            const fg = self.foreground;

            const brush = w32.CreateSolidBrush(bg) orelse return 1;
            defer _ = w32.DeleteObject(brush);

            var item_rect = item.rc_item;
            item_rect.top += self.px(3);
            item_rect.bottom -= self.px(3);
            _ = w32.FillRect(item.hdc, &item_rect, brush);
            _ = w32.SetBkMode(item.hdc, 1);
            _ = w32.SetTextColor(item.hdc, fg);

            const length = w32.SendMessageW(
                item.hwnd_item.?,
                0x018A,
                item.item_id,
                0,
            );
            if (length <= 0) return 1;

            var text: [288]u16 = undefined;
            const copied = w32.SendMessageW(
                item.hwnd_item.?,
                0x0189,
                item.item_id,
                @bitCast(@intFromPtr(&text)),
            );
            if (copied <= 0) return 1;

            var rect = item.rc_item;
            rect.left += self.px(12);
            rect.right -= self.px(8);

            _ = w32.DrawTextW(
                item.hdc,
                &text,
                @intCast(copied),
                &rect,
                0x0024 | 0x8000,
            );

            return 1;
        },
        w32.WM_PAINT => {
            var ps: w32.PAINTSTRUCT = undefined;
            const dc = w32.BeginPaint(hwnd, &ps) orelse return 0;
            defer _ = w32.EndPaint(hwnd, &ps);

            var rect: w32.RECT = undefined;
            _ = w32.GetClientRect(hwnd, &rect);

            if (self.brush) |brush| {
                _ = w32.FillRect(dc, &rect, brush);
            }

            return 0;
        },
        w32.WM_CLOSE => {
            self.hide(true);
            return 0;
        },
        w32.WM_COMMAND => {
            const id: u16 = @truncate(wparam);
            const notification: u16 = @truncate(wparam >> 16);
            if (id == search_id and notification == w32.EN_CHANGE) self.refresh();
            if (id == list_id and notification == 1) self.updateSelectionStatus();
            if (id == list_id and notification == 2) self.activateSelection();
            if (notification == 0) switch (id) {
                open_id => self.activateSelection(),
                cancel_id => self.hide(true),
                close_id => self.closeSelection(),
                merge_vertical_id => self.mergeSelection(.right),
                merge_horizontal_id => self.mergeSelection(.down),
                else => {},
            };
            return 0;
        },
        w32.WM_SIZE => {
            self.layout();
            return 0;
        },
        w32.WM_SETFOCUS => {
            if (self.edit) |edit| _ = w32.SetFocus(edit);
            return 0;
        },
        w32.WM_ACTIVATE => {
            return 0;
        },
        w32.WM_DPICHANGED => {
            self.scale = @as(f32, @floatFromInt(@as(u16, @truncate(wparam)))) / 96;
            self.updateAppearance();
            if (lparam != 0) {
                const rect: *const w32.RECT = @ptrFromInt(@as(usize, @bitCast(lparam)));
                _ = w32.SetWindowPos(hwnd, null, rect.left, rect.top, rect.right - rect.left, rect.bottom - rect.top, w32.SWP_NOZORDER | w32.SWP_NOACTIVATE);
            }
            self.layout();
            return 0;
        },
        w32.WM_CTLCOLOREDIT => {
            const dc: w32.HDC = @ptrFromInt(wparam);
            _ = w32.SetTextColor(dc, self.foreground);
            _ = w32.SetBkColor(dc, self.edit_background);
            if (self.edit_brush) |brush| return @bitCast(@intFromPtr(brush));
        },
        w32.WM_CTLCOLORLISTBOX, w32.WM_CTLCOLORSTATIC => {
            const dc: w32.HDC = @ptrFromInt(wparam);
            _ = w32.SetTextColor(dc, self.foreground);
            _ = w32.SetBkColor(dc, self.background);
            if (self.brush) |brush| return @bitCast(@intFromPtr(brush));
        },
        w32.WM_ERASEBKGND => {
            var rect: w32.RECT = undefined;
            if (self.brush) |brush| {
                if (w32.GetClientRect(hwnd, &rect) != 0) _ = w32.FillRect(@ptrFromInt(wparam), &rect, brush);
                return 1;
            }
        },
        w32.WM_GETMINMAXINFO => {
            const limits: *w32.MINMAXINFO = @ptrFromInt(@as(usize, @bitCast(lparam)));
            limits.ptMinTrackSize = .{ .x = self.px(320), .y = self.px(240) };
            return 0;
        },
        else => {},
    }
    return w32.DefWindowProcW(hwnd, msg, wparam, lparam);
}

test "tab overview Unicode title filtering" {
    const testing = std.testing;
    const title = std.unicode.utf8ToUtf16LeStringLiteral("Build CAFÉ 日本語 🚀");
    try testing.expect(matches(title, std.unicode.utf8ToUtf16LeStringLiteral("café")));
    try testing.expect(matches(title, std.unicode.utf8ToUtf16LeStringLiteral("日本")));
    try testing.expect(matches(title, std.unicode.utf8ToUtf16LeStringLiteral("🚀")));
    try testing.expect(matches(title, &.{}));
    try testing.expect(!matches(title, std.unicode.utf8ToUtf16LeStringLiteral("missing")));
    try testing.expect(!matches(&.{}, title));
}

test "tab overview native controls filtering stable selection DPI and teardown" {
    // Hidden test-owned HWNDs only: no foreground activation or global input.
    const testing = std.testing;
    const App = @import("App.zig");
    const Tree = @import("../../datastruct/split_tree.zig").SplitTree(Surface);
    const instance = w32.GetModuleHandleW(null) orelse return error.Win32Error;
    _ = try registerClass(instance);
    defer _ = w32.UnregisterClassW(class_name, instance);
    const owner_hwnd = w32.CreateWindowExW(
        0,
        std.unicode.utf8ToUtf16LeStringLiteral("STATIC"),
        std.unicode.utf8ToUtf16LeStringLiteral("overview test owner"),
        w32.WS_OVERLAPPEDWINDOW,
        0,
        0,
        800,
        600,
        null,
        null,
        instance,
        null,
    ) orelse return error.Win32Error;
    defer _ = w32.DestroyWindow(owner_hwnd);
    var app: App = .{ .core_app = undefined, .config = undefined, .hinstance = instance };
    app.config.background = .{ .r = 20, .g = 20, .b = 20 };
    app.config.foreground = .{ .r = 240, .g = 240, .b = 240 };
    app.config.@"window-theme" = .dark;
    var owner: Window = .{ .app = &app, .hwnd = owner_hwnd, .tab_count = 3 };
    var surfaces: [3]Surface = undefined;
    var nodes: [3][1]Tree.Node = undefined;
    const titles = [_][]const u16{
        std.unicode.utf8ToUtf16LeStringLiteral("Build CAFÉ"),
        std.unicode.utf8ToUtf16LeStringLiteral("日本語 🚀"),
        std.unicode.utf8ToUtf16LeStringLiteral("Logs"),
    };
    for (&surfaces, 0..) |*surface, i| {
        surface.* = .{ .app = &app, .parent_window = &owner };
        surface.core_surface.id = i + 11;
        nodes[i][0] = .{ .leaf = surface };
        owner.tab_trees[i] = .{ .arena = undefined, .nodes = &nodes[i], .zoomed = null };
        owner.tab_active_surface[i] = surface;
        @memcpy(owner.tab_labels[i].caption.text[0..titles[i].len], titles[i]);
    }
    // These are borrowed stack trees, not ref-counted live sessions. Never
    // call Window.deinit/close on this fixture.
    const overview = &owner.tab_overview;
    try overview.create(&owner);
    defer overview.deinit();
    overview.active = true;
    overview.refresh();
    try testing.expectEqual(@as(usize, 3), overview.count);
    try testing.expectEqual(@as(?u64, 11), overview.selectedID());
    try testing.expectEqual(@as(isize, 3), w32.SendMessageW(overview.list.?, 0x018B, 0, 0)); // LB_GETCOUNT

    _ = w32.SetWindowTextW(overview.edit.?, std.unicode.utf8ToUtf16LeStringLiteral("café"));
    try testing.expectEqual(@as(usize, 1), overview.count);
    try testing.expectEqual(@as(?u64, 11), overview.selectedID());
    _ = w32.SetWindowTextW(overview.edit.?, std.unicode.utf8ToUtf16LeStringLiteral("日本"));
    try testing.expectEqual(@as(usize, 1), overview.count);
    try testing.expectEqual(@as(?u64, 12), overview.selectedID());

    // Reorder without refreshing the snapshot: activation must find the
    // same surface at its new index, not select the old numeric position.
    std.mem.swap(Tree, &owner.tab_trees[1], &owner.tab_trees[2]);
    std.mem.swap(*Surface, &owner.tab_active_surface[1], &owner.tab_active_surface[2]);
    std.mem.swap(Window.TabLabel, &owner.tab_labels[1], &owner.tab_labels[2]);
    overview.activateSelection();
    try testing.expectEqual(@as(usize, 2), owner.active_tab);
    try testing.expect(!overview.active);

    overview.active = true;
    _ = w32.SetWindowTextW(overview.edit.?, std.unicode.utf8ToUtf16LeStringLiteral(""));
    overview.refresh();
    try testing.expectEqual(@as(?u64, 12), overview.selectedID());
    _ = w32.SendMessageW(overview.list.?, lb_setcursel, 1, 0);
    const selected = overview.selectedID();
    // A title update must preserve selection by identity.
    owner.tab_labels[1].caption.text[0] = 'l';
    overview.refresh();
    try testing.expectEqual(selected, overview.selectedID());
    try testing.expect(overview.handleKey(overview.edit.?, w32.VK_DOWN));
    try testing.expectEqual(@as(?u64, 12), overview.selectedID());
    try testing.expect(overview.handleKey(overview.edit.?, w32.VK_DOWN));
    try testing.expectEqual(@as(?u64, 12), overview.selectedID());

    // Remove the selected session before activation. It must not activate
    // whichever tab later occupies its stale list position.
    owner.tab_count = 2;
    owner.active_tab = 0;
    overview.activateSelection();
    try testing.expect(overview.active);
    try testing.expectEqual(@as(usize, 0), owner.active_tab);
    try testing.expectEqual(@as(usize, 2), overview.count);
    _ = w32.SetWindowTextW(overview.edit.?, std.unicode.utf8ToUtf16LeStringLiteral("no matches"));
    try testing.expectEqual(@as(usize, 0), overview.count);
    try testing.expectEqual(@as(?u64, null), overview.selectedID());
    try testing.expect(overview.handleKey(overview.edit.?, w32.VK_DOWN));
    overview.activateSelection();
    try testing.expectEqual(@as(usize, 0), owner.active_tab);

    const suggested: w32.RECT = .{ .left = 0, .top = 0, .right = 1080, .bottom = 880 };
    _ = w32.SendMessageW(overview.hwnd.?, w32.WM_DPICHANGED, 192 | (192 << 16), @bitCast(@intFromPtr(&suggested)));
    try testing.expectEqual(@as(f32, 2), overview.scale);
    var rect: w32.RECT = undefined;
    try testing.expect(w32.GetWindowRect(overview.edit.?, &rect) != 0);
    try testing.expectEqual(@as(i32, 56), rect.bottom - rect.top);
    owner.closing = true;
    overview.refresh();
    try testing.expect(!overview.active);
    overview.deinit();
    try testing.expectEqual(@as(?w32.HWND, null), overview.hwnd);
    try testing.expectEqual(@as(?*anyopaque, null), overview.font);
}

test "window theme session action updates existing and new native windows and overview across reload" {
    const App = @import("App.zig");
    const CoreApp = @import("../../App.zig");
    const Config = @import("../../config.zig").Config;
    const testing = std.testing;
    const alloc = testing.allocator;
    const instance = w32.GetModuleHandleW(null) orelse return error.Win32Error;

    // Only register the classes required by the hidden windows. No shell,
    // global hotkeys, network checks, or foreground activation are needed.
    const classes = [_][*:0]const u16{ App.WINDOW_CLASS_NAME, App.CHROME_CLASS_NAME };
    var registered: usize = 0;
    defer for (classes[0..registered]) |name| {
        _ = w32.UnregisterClassW(name, instance);
    };
    for (classes) |name| {
        if (w32.RegisterClassExW(&.{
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
        }) == 0) return error.Win32Error;
        registered += 1;
    }
    _ = try registerClass(instance);
    defer _ = w32.UnregisterClassW(class_name, instance);

    var core: CoreApp = undefined;
    try core.init(alloc);
    defer core.deinit();
    var app: App = .{ .core_app = &core, .config = try Config.default(alloc), .hinstance = instance };
    defer app.config.deinit();
    defer app.windows.deinit(alloc);
    defer if (app.bg_brush) |brush| {
        _ = w32.DeleteObject(@ptrCast(brush));
    };
    app.config.@"window-theme" = .light;
    var first: Window = undefined;
    try first.init(&app, .{});
    defer first.deinit();
    try app.windows.append(alloc, &first);
    try first.tab_overview.create(&first);

    const expectDark = struct {
        fn check(hwnd: w32.HWND, expected: bool) !void {
            var dark: u32 = undefined;
            try testing.expect(w32.DwmGetWindowAttribute(hwnd, w32.DWMWA_USE_IMMERSIVE_DARK_MODE, &dark, @sizeOf(u32)) >= 0);
            try testing.expectEqual(expected, dark != 0);
        }
    }.check;
    try expectDark(first.hwnd.?, false);
    try core.performAction(&app, .{ .set_window_theme = .dark });
    try expectDark(first.hwnd.?, true);
    try expectDark(first.tab_overview.hwnd.?, true);
    try testing.expectEqual(app.chromeColors().mix(0), first.tab_overview.background);

    var second: Window = undefined;
    try second.init(&app, .{});
    defer second.deinit();
    try app.windows.append(alloc, &second);
    try expectDark(second.hwnd.?, true);

    var quick_window: Window = undefined;
    try quick_window.init(&app, .{ .is_quick_terminal = true });
    defer quick_window.deinit();
    var quick: @import("QuickTerminal.zig") = .{ .app = &app, .window = &quick_window };
    app.quick_terminal = &quick;
    try expectDark(quick_window.hwnd.?, true);

    var changed = try Config.default(alloc);
    defer changed.deinit();
    changed.@"window-theme" = .system;
    try core.updateConfig(&app, &changed);
    try testing.expectEqual(.dark, app.effectiveWindowTheme());
    try expectDark(second.hwnd.?, true);
    try core.performAction(&app, .{ .set_window_theme = .light });
    try expectDark(first.tab_overview.hwnd.?, false);
    try expectDark(second.hwnd.?, false);
    try expectDark(quick_window.hwnd.?, false);
    try core.performAction(&app, .{ .set_window_theme = .system });
    try expectDark(first.hwnd.?, !Window.systemUsesLightTheme());
    try core.performAction(&app, .{ .set_window_theme = .config });
    try testing.expectEqual(.system, app.effectiveWindowTheme());
    changed.@"window-theme" = .dark;
    try core.updateConfig(&app, &changed);
    try expectDark(first.hwnd.?, true);
    try expectDark(second.hwnd.?, true);
    try expectDark(first.tab_overview.hwnd.?, true);
}
