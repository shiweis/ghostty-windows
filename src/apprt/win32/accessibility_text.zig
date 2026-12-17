//! The text rules behind the UI Automation provider (see Accessibility.zig):
//! moving by text unit, keeping a position in place while the text changes,
//! and finding the output to announce. All offsets count codepoints of a
//! snapshot that `a11y/text.zig` built.

const std = @import("std");
const Allocator = std.mem.Allocator;
const a11y = @import("../../a11y/main.zig");
const utf8 = @import("../../unicode/main.zig").utf8;

/// UI Automation's TextUnit, with its values.
pub const Unit = enum(c_int) {
    character = 0,
    format = 1,
    word = 2,
    line = 3,
    paragraph = 4,
    page = 5,
    document = 6,
    _,
};

pub const Range = struct { start: usize, end: usize };
pub const Moved = struct { pos: usize, count: i32 };

/// The text of a snapshot, by codepoint.
pub const Text = struct {
    cps: []const u21,
    /// The columns each codepoint covers, as in `a11y.text.Snapshot.widths`.
    widths: []const u8,

    /// Whether a unit starts at `i`, which is inside the text. Units that a
    /// terminal has no notion of act as the next larger one that it has, as
    /// UI Automation asks: format, paragraph and page as the document.
    fn startsAt(self: Text, i: usize, unit: Unit) bool {
        if (i == 0) return true;
        const cp = self.cps[i];
        const prev = self.cps[i - 1];
        return switch (unit) {
            // A combining mark belongs to the character before it.
            .character => cp == '\n' or self.widths[i] != 0,
            // As in `a11y.offsets.contentsAt`, a word includes the spaces
            // after it and never crosses a row.
            .word => prev == '\n' or (cp != ' ' and cp != '\n' and prev == ' '),
            .line => prev == '\n',
            else => false,
        };
    }

    /// Whether the text ends in a blank row, a line of no characters.
    fn endsInBlankRow(self: Text) bool {
        return self.cps.len == 0 or self.cps[self.cps.len - 1] == '\n';
    }

    /// The start of the first unit after `pos`, or the end of the text.
    fn next(self: Text, pos: usize, unit: Unit) usize {
        var i = pos + 1;
        while (i < self.cps.len) : (i += 1) if (self.startsAt(i, unit)) return i;
        return self.cps.len;
    }

    /// The start of the last unit before `pos`, which is not 0.
    fn previous(self: Text, pos: usize, unit: Unit) usize {
        var i = pos - 1;
        while (!self.startsAt(i, unit)) i -= 1;
        return i;
    }

    /// The unit that contains `pos`. At the end of the text that is the last
    /// word or line, unless it ended in a newline, and no character.
    pub fn enclosing(self: Text, pos: usize, unit: Unit) Range {
        const len = self.cps.len;
        if (pos >= len) return switch (unit) {
            .character => .{ .start = len, .end = len },
            .word, .line => if (self.endsInBlankRow())
                .{ .start = len, .end = len }
            else
                .{ .start = self.previous(len, unit), .end = len },
            else => .{ .start = 0, .end = len },
        };
        const start = if (self.startsAt(pos, unit)) pos else self.previous(pos, unit);
        return .{ .start = start, .end = self.next(pos, unit) };
    }

    /// Move one end of a range by unit boundaries, of which the end of the
    /// text is one.
    pub fn moveEndpoint(self: Text, from: usize, unit: Unit, count: i32) Moved {
        var pos = from;
        var moved: i32 = 0;
        while (moved < count and pos < self.cps.len) : (moved += 1) pos = self.next(pos, unit);
        while (moved > count and pos > 0) : (moved -= 1) pos = self.previous(pos, unit);
        return .{ .pos = pos, .count = moved };
    }

    /// Move a whole range: from the start of the unit at `from` to the start
    /// of another unit. Unlike `moveEndpoint` this does not stop at the end
    /// of the text, where no unit starts, except on a blank last row. A
    /// client that reads unit by unit would take that stop for another unit.
    pub fn moveUnit(self: Text, from: usize, unit: Unit, count: i32) Moved {
        var pos = from;
        var moved: i32 = 0;
        while (moved < count and pos < self.cps.len) : (moved += 1) {
            const to = self.next(pos, unit);
            if (to == self.cps.len and !(unit == .line and self.endsInBlankRow())) break;
            pos = to;
        }
        while (moved > count and pos > 0) : (moved -= 1) pos = self.previous(pos, unit);
        return .{ .pos = pos, .count = moved };
    }

    /// The first, or the last, place in `within` that holds `needle`.
    pub fn find(
        self: Text,
        within: Range,
        needle: []const u21,
        backward: bool,
        comptime fold: ?fn (u21) u21,
    ) ?Range {
        const haystack = self.cps[within.start..within.end];
        if (needle.len == 0 or needle.len > haystack.len) return null;
        const last = haystack.len - needle.len;
        for (0..last + 1) |n| {
            const i = if (backward) last - n else n;
            for (haystack[i..][0..needle.len], needle) |a, b| {
                if (a == b) continue;
                if (fold) |f| if (f(a) == f(b)) continue;
                break;
            } else return .{ .start = within.start + i, .end = within.start + i + needle.len };
        }
        return null;
    }
};

/// Where a position in `old` is after the text changed to `new`, so that a
/// client reading a row stays on it while output scrolls the row up. Both
/// texts are UTF-8 snapshots.
pub const Change = struct {
    diff: a11y.offsets.Diff,
    old: []const u8,
    new: []const u8,
    new_len: usize,

    pub fn init(old: []const u8, new: []const u8) Change {
        return .{
            .diff = a11y.offsets.chooseDiff(old, new),
            .old = old,
            .new = new,
            .new_len = utf8.cpCount(new),
        };
    }

    pub fn apply(self: Change, pos: usize) usize {
        return @min(self.new_len, switch (self.diff) {
            .none => pos,
            .shift_up => |k| pos -| utf8.cpCount(self.old[0..k]),
            .shift_down => |j| pos + utf8.cpCount(self.new[0..j]),
            .replace => |d| replace: {
                const suffix = utf8.cpCount(self.old[self.old.len - d.suffix_len ..]);
                const old_end = utf8.cpCount(self.old) - suffix;
                const new_end = self.new_len - suffix;
                // Text after the change moves with it. A position inside the
                // changed text keeps its offset.
                if (pos >= old_end and pos > utf8.cpCount(self.old[0..d.prefix_len]))
                    break :replace pos - old_end + new_end;
                break :replace @min(pos, new_end);
            },
        });
    }
};

/// The text the user typed and the terminal has not echoed yet. A screen
/// reader speaks typed characters itself, so their echo is not announced.
pub const Echo = struct {
    /// Enough for what is typed between two checks for output.
    buf: [64]u21 = undefined,
    len: usize = 0,
    typed_at_ms: u64 = 0,

    /// Text that is not echoed by then, like a password, never will be.
    const lifetime_ms = 1000;

    pub fn typed(self: *Echo, utf16: []const u16, now_ms: u64) void {
        self.expire(now_ms);
        self.typed_at_ms = now_ms;
        var it: std.unicode.Utf16LeIterator = .init(utf16);
        while (it.nextCodepoint() catch null) |cp| {
            if (cp < 0x20 or cp == 0x7f) continue;
            if (self.len == self.buf.len) self.clear();
            self.buf[self.len] = cp;
            self.len += 1;
        }
    }

    pub fn expire(self: *Echo, now_ms: u64) void {
        if (now_ms -| self.typed_at_ms >= lifetime_ms) self.clear();
    }

    /// Also overwrites the text, which can be a password.
    pub fn clear(self: *Echo) void {
        std.crypto.secureZero(u21, &self.buf);
        self.len = 0;
    }

    /// Drop the echo of typed text from the front of `output`. Keys typed
    /// before it that were not echoed yet will not be.
    fn strip(self: *Echo, output: []const u21) []const u21 {
        for (0..self.len) |i| {
            const pending = self.buf[i..self.len];
            const n = @min(pending.len, output.len);
            if (!std.mem.eql(u21, pending[0..n], output[0..n])) continue;
            std.mem.copyForwards(u21, &self.buf, pending[n..]);
            self.len = pending.len - n;
            std.crypto.secureZero(u21, self.buf[self.len..]);
            return output[n..];
        }
        self.clear();
        return output;
    }
};

/// Append the output to announce for the change from `old` to `new`: the
/// rows of `new` that are not in `old`, and of a row that changed in part
/// only that part. Rows that moved are not output, so a status line below
/// scrolling output does not make the whole screen new. Rows end in `\n`.
pub fn newOutput(
    alloc: Allocator,
    out: *std.ArrayList(u21),
    old: []const u21,
    new: []const u21,
    echo: *Echo,
) Allocator.Error!void {
    var old_rows: std.ArrayList([]const u21) = .empty;
    defer old_rows.deinit(alloc);
    try splitRows(alloc, &old_rows, old);
    var new_rows: std.ArrayList([]const u21) = .empty;
    defer new_rows.deinit(alloc);
    try splitRows(alloc, &new_rows, new);

    var a = old_rows.items;
    var b = new_rows.items;
    while (a.len > 0 and b.len > 0 and std.mem.eql(u21, a[0], b[0])) {
        a = a[1..];
        b = b[1..];
    }
    while (a.len > 0 and b.len > 0 and std.mem.eql(u21, a[a.len - 1], b[b.len - 1])) {
        a = a[0 .. a.len - 1];
        b = b[0 .. b.len - 1];
    }

    // common[i * stride + j] is the length of the longest common subsequence
    // of rows a[i..] and b[j..].
    const stride = b.len + 1;
    const common = try alloc.alloc(u32, (a.len + 1) * stride);
    defer alloc.free(common);
    @memset(common, 0);
    var i = a.len;
    while (i > 0) {
        i -= 1;
        var j = b.len;
        while (j > 0) {
            j -= 1;
            common[i * stride + j] = if (std.mem.eql(u21, a[i], b[j]))
                common[(i + 1) * stride + j + 1] + 1
            else
                @max(common[(i + 1) * stride + j], common[i * stride + j + 1]);
        }
    }

    i = 0;
    var j: usize = 0;
    // Where the rows of `a` start that a new row can be an edit of: after
    // the last common row and the last edited one.
    var replaced: usize = 0;
    while (j < b.len) {
        if (i < a.len and std.mem.eql(u21, a[i], b[j])) {
            i += 1;
            j += 1;
            replaced = i;
            continue;
        }
        // Take the removed rows first, so that the added rows that follow
        // can be compared with them.
        if (i < a.len and common[(i + 1) * stride + j] >= common[i * stride + j + 1]) {
            i += 1;
            continue;
        }
        const before: []const u21 = for (a[replaced..i], replaced + 1..) |row, after| {
            if (!similar(row, b[j])) continue;
            replaced = after;
            break row;
        } else &.{};
        try appendRowChange(alloc, out, before, b[j], echo);
        j += 1;
    }
}

fn splitRows(alloc: Allocator, rows: *std.ArrayList([]const u21), text: []const u21) Allocator.Error!void {
    var it = std.mem.splitScalar(u21, text, '\n');
    while (it.next()) |row| try rows.append(alloc, row);
}

/// The lengths that `old` and `new` share at their start and end.
fn sharedEnds(old: []const u21, new: []const u21) struct { prefix: usize, suffix: usize } {
    const shorter = @min(old.len, new.len);
    var prefix: usize = 0;
    while (prefix < shorter and old[prefix] == new[prefix]) prefix += 1;
    var suffix: usize = 0;
    while (suffix < shorter - prefix and old[old.len - 1 - suffix] == new[new.len - 1 - suffix]) suffix += 1;
    return .{ .prefix = prefix, .suffix = suffix };
}

/// Whether `new` looks like an edit of `old` and not like another row.
fn similar(old: []const u21, new: []const u21) bool {
    const shared = sharedEnds(old, new);
    return old.len > 0 and (shared.prefix + shared.suffix) * 2 >= @min(old.len, new.len);
}

fn appendRowChange(
    alloc: Allocator,
    out: *std.ArrayList(u21),
    old: []const u21,
    new: []const u21,
    echo: *Echo,
) Allocator.Error!void {
    const shared = sharedEnds(old, new);
    const prefix = shared.prefix;
    const inserted = new[prefix .. new.len - shared.suffix];
    if (inserted.len == 0) return;
    var output = echo.strip(inserted);
    if (output.len == inserted.len and prefix < old.len) {
        // Part of a word says little: a counter that goes from 50% to 51%
        // would be announced as 1.
        var start = prefix;
        while (start > 0 and new[start - 1] != ' ' and new[start] != ' ') start -= 1;
        var end = new.len - shared.suffix;
        while (end < new.len and new[end] != ' ' and new[end - 1] != ' ') end += 1;
        output = new[start..end];
    }
    // Spaces at the end say nothing: a program can clear a row with them.
    output = std.mem.trimEnd(u21, output, &.{' '});
    if (output.len == 0) return;
    try out.appendSlice(alloc, output);
    try out.append(alloc, '\n');
}

const testing = std.testing;

fn TestText(comptime string: []const u8) type {
    return struct {
        const cps = blk: {
            @setEvalBranchQuota(10_000);
            var buf: [std.unicode.utf8CountCodepoints(string) catch unreachable]u21 = undefined;
            var it: std.unicode.Utf8Iterator = .{ .bytes = string, .i = 0 };
            for (&buf) |*cp| cp.* = it.nextCodepoint().?;
            break :blk buf;
        };
        const widths = blk: {
            var buf: [cps.len]u8 = undefined;
            for (&buf, cps) |*w, cp| w.* = if (cp == '\n' or cp == 0x301) 0 else 1;
            break :blk buf;
        };
        const text: Text = .{ .cps = &cps, .widths = &widths };
    };
}

fn expectRange(start: usize, end: usize, actual: Range) !void {
    try testing.expectEqual(Range{ .start = start, .end = end }, actual);
}

test "accessibility text: a position expands to the unit around it" {
    const t = TestText("$ ls  -l\n\ncafe\u{301}s x").text;
    try expectRange(2, 3, t.enclosing(2, .character));
    // The accent belongs to the e.
    try expectRange(13, 15, t.enclosing(14, .character));
    try expectRange(2, 6, t.enclosing(3, .word));
    try expectRange(2, 6, t.enclosing(5, .word));
    try expectRange(6, 9, t.enclosing(8, .word));
    try expectRange(9, 10, t.enclosing(9, .word));
    try expectRange(0, 9, t.enclosing(8, .line));
    try expectRange(9, 10, t.enclosing(9, .line));
    try expectRange(10, 18, t.enclosing(18, .line));
    try expectRange(17, 18, t.enclosing(18, .word));
    try expectRange(18, 18, t.enclosing(18, .character));
    for ([_]Unit{ .format, .paragraph, .page, .document }) |unit|
        try expectRange(0, 18, t.enclosing(4, unit));

    const blank_end = TestText("a\n").text;
    try expectRange(2, 2, blank_end.enclosing(2, .line));
    const empty = TestText("").text;
    for ([_]Unit{ .character, .word, .line, .document }) |unit|
        try expectRange(0, 0, empty.enclosing(0, unit));
}

test "accessibility text: moving a range visits each unit once" {
    const t = TestText("ab cd\n\nef").text;
    const Expected = struct { unit: Unit, starts: []const usize };
    for ([_]Expected{
        .{ .unit = .character, .starts = &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8 } },
        .{ .unit = .word, .starts = &.{ 0, 3, 6, 7 } },
        .{ .unit = .line, .starts = &.{ 0, 6, 7 } },
        .{ .unit = .document, .starts = &.{0} },
    }) |expected| {
        var pos: usize = 0;
        for (expected.starts[1..]) |start| {
            const moved = t.moveUnit(pos, expected.unit, 1);
            try testing.expectEqual(Moved{ .pos = start, .count = 1 }, moved);
            pos = start;
        }
        try testing.expectEqual(Moved{ .pos = pos, .count = 0 }, t.moveUnit(pos, expected.unit, 1));
        const steps: i32 = @intCast(expected.starts.len - 1);
        try testing.expectEqual(Moved{ .pos = 0, .count = -steps }, t.moveUnit(pos, expected.unit, -100));
        try testing.expectEqual(Moved{ .pos = pos, .count = steps }, t.moveUnit(0, expected.unit, 100));
    }

    // A blank last row is a line too.
    const blank_end = TestText("ab\n").text;
    try testing.expectEqual(Moved{ .pos = 3, .count = 1 }, blank_end.moveUnit(0, .line, 5));
    try testing.expectEqual(Moved{ .pos = 0, .count = -1 }, blank_end.moveUnit(3, .line, -5));
}

test "accessibility text: an endpoint stops at the end of the text" {
    const t = TestText("ab cd\nef").text;
    try testing.expectEqual(Moved{ .pos = 8, .count = 2 }, t.moveEndpoint(0, .line, 9));
    try testing.expectEqual(Moved{ .pos = 8, .count = 1 }, t.moveEndpoint(3, .document, 1));
    try testing.expectEqual(Moved{ .pos = 6, .count = -1 }, t.moveEndpoint(8, .line, -1));
    try testing.expectEqual(Moved{ .pos = 0, .count = -2 }, t.moveEndpoint(4, .word, -9));
    try testing.expectEqual(Moved{ .pos = 4, .count = 0 }, t.moveEndpoint(4, .word, 0));
}

test "accessibility text: find" {
    const t = TestText("one Two one").text;
    const lower = struct {
        fn f(cp: u21) u21 {
            return if (cp < 128) std.ascii.toLower(@intCast(cp)) else cp;
        }
    }.f;
    const all: Range = .{ .start = 0, .end = 11 };
    try expectRange(0, 3, t.find(all, &.{ 'o', 'n', 'e' }, false, null).?);
    try expectRange(8, 11, t.find(all, &.{ 'o', 'n', 'e' }, true, null).?);
    try testing.expectEqual(null, t.find(all, &.{ 't', 'w', 'o' }, false, null));
    try expectRange(4, 7, t.find(all, &.{ 't', 'w', 'o' }, false, lower).?);
    try testing.expectEqual(null, t.find(.{ .start = 1, .end = 10 }, &.{ 'o', 'n', 'e' }, false, null));
    try testing.expectEqual(null, t.find(all, &.{}, false, null));
}

test "accessibility text: positions follow their text" {
    // "two" scrolls up by one row.
    const scrolled: Change = .init("one\ntwo\nthree", "two\nthree\nfour");
    try testing.expectEqual(0, scrolled.apply(4));
    try testing.expectEqual(5, scrolled.apply(9));
    try testing.expectEqual(0, scrolled.apply(2));

    const back: Change = .init("two\nthree\nfour", "one\ntwo\nthree");
    try testing.expectEqual(4, back.apply(0));
    try testing.expectEqual(13, back.apply(14));

    // A row above grows. Non-ASCII text counts codepoints.
    const grown: Change = .init("é\nrow", "ééé\nrow");
    try testing.expectEqual(0, grown.apply(0));
    try testing.expectEqual(5, grown.apply(3));
    try testing.expectEqual(7, grown.apply(5));

    // A position stays in front of text that is inserted at it.
    const typed: Change = .init("$ l", "$ ls");
    try testing.expectEqual(2, typed.apply(2));
    try testing.expectEqual(3, typed.apply(3));

    const cleared: Change = .init("some text", "");
    try testing.expectEqual(0, cleared.apply(5));
}

fn expectOutput(
    comptime old: []const u8,
    comptime new: []const u8,
    typed: []const u16,
    comptime expected: []const u8,
) !void {
    const alloc = testing.allocator;
    var echo: Echo = .{};
    echo.typed(typed, 5000);
    var out: std.ArrayList(u21) = .empty;
    defer out.deinit(alloc);
    try newOutput(alloc, &out, &TestText(old).cps, &TestText(new).cps, &echo);
    try testing.expectEqualSlices(u21, &TestText(expected).cps, out.items);
}

test "accessibility text: only new output is announced" {
    try expectOutput("a\nb\n\n", "a\nb\n\n", &.{}, "");
    try expectOutput("$ \n\n\n", "$ \nout 1\nout 2\n$ ", &.{}, "out 1\nout 2\n$\n");
    // Output that scrolls the rows.
    try expectOutput("1\n2\n3", "2\n3\n4", &.{}, "4\n");
    // The same with a status line that stays at the bottom.
    try expectOutput("1\n2\n3\n50% done", "2\n3\n4\n51% done", &.{}, "4\n51%\n");
    // Two rows that change far apart leave the rows between them alone.
    try expectOutput("12:00\nx\ny\nidle", "12:01\nx\ny\nbusy", &.{}, "12:01\nbusy\n");
    // A row that grows announces what was added to it.
    try expectOutput("Hello", "Hello world", &.{}, " world\n");
    // Erased text and blanks are no output.
    try expectOutput("$ lsx\nold", "$ ls\n   ", &.{}, "");
    try expectOutput("", "", &.{}, "");
}

test "accessibility text: the echo of typed text is not announced" {
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    try expectOutput("$ ", "$ l", wide("l"), "");
    try expectOutput("$ ab", "$ axb", wide("x"), "");
    try expectOutput("$ ", "$ 日", wide("日"), "");
    // A typed space, and what is typed after it.
    try expectOutput("$ ls", "$ ls ", wide(" "), "");
    try expectOutput("$ ls", "$ ls x", wide(" x"), "");
    // Output that follows the echo in the same change.
    try expectOutput("$ l\n\n", "$ ls\nfile\n$ ", wide("s"), "file\n$\n");
    // Keys before it that a program did not echo, such as commands of vim.
    try expectOutput("", "new", wide("jjinew"), "");
    try expectOutput("$ ", "$ echo", wide(" echo"), "");
    // A completion adds more than was typed.
    try expectOutput("$ ", "$ status", wide("s"), "tatus\n");
    try expectOutput("$ ", "$ other", wide("l"), "other\n");
}

test "accessibility text: typed text that is never echoed is forgotten" {
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    var echo: Echo = .{};
    echo.typed(wide("secret\r"), 1000);
    try testing.expectEqual(6, echo.len);
    echo.expire(1500);
    try testing.expectEqual(6, echo.len);
    echo.expire(2000);
    try testing.expectEqual(0, echo.len);
    for (echo.buf) |cp| try testing.expectEqual(0, cp);

    // Echoed in parts.
    echo.typed(wide("abc"), 3000);
    try testing.expectEqual(0, echo.strip(&.{'a'}).len);
    try testing.expectEqual(0, echo.strip(&.{ 'b', 'c' }).len);
    try testing.expectEqual(1, echo.strip(&.{'a'}).len);

    // More than it holds.
    echo.typed(&@as([65]u16, @splat('a')), 3000);
    try testing.expectEqual(1, echo.len);
}
