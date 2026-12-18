# Windows Undo and Redo Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make `undo` and `redo` restore and re-apply window, tab and split operations on Windows for `undo-timeout`, as the macOS app does.

**Architecture:** A generic expiring step stack (`src/apprt/win32/Undo.zig`) holds operations defined in `Window.zig`. A closed pane, tab or window is kept alive and hidden: an operation holds the split tree (which references its panes) or the hidden `Window`. Applying an operation returns its inverse, which goes on the other stack.

**Tech Stack:** Zig 0.17.1 (`/snap/bin/zig`), Win32 API through `src/apprt/win32/win32.zig`, the shared `SplitTree(Surface)` datastruct.

**Spec:** `docs/superpowers/specs/2026-12-18-windows-undo-redo-design.md`

---

## Commands used by every task

Build the Windows unit tests for one file (about 35 s). Run one heavy job at
a time: the `flock` serializes with other sessions.

```bash
flock /tmp/claude-1000/ghostty-build.lock env ZIG=/snap/bin/zig bash dist/windows/build.sh test-build -Dapp-runtime=win32 -Dtarget=x86_64-windows-gnu -Demit-test-exe=true -Dtest-filter=apprt.win32.Undo.test
```

Run the built tests. Never wrap this in a WSL `timeout`.

```bash
flock /tmp/claude-1000/ghostty-build.lock powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$(wslpath -w test/win32/run_unit_tests.ps1)" -TimeoutSeconds 600
```

`-Dtest-filter` is a substring of the qualified test name and can be given
several times, for example `-Dtest-filter=apprt.win32.Window.test`. The Bash
tool runs zsh: use `rc=$?`, never `status=$?`.

Format before each commit: `/snap/bin/zig fmt --exclude zig-pkg src/apprt/win32`.

Commit messages are plain sentences with no trailer.

## File structure

| File                                                     | Change                                                                                                                                               |
| -------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------- |
| `src/apprt/win32/Undo.zig`                               | New. Generic `Stack(Op)`: steps, deadlines, the 32-step limit, grouping, apply, expiry. No window code.                                              |
| `src/apprt/win32/Window.zig`                             | `UndoOp`; recording in the close, create and move paths; `applyUndoOp`, `dropUndoOp`, `validUndoOp`; `keep`/`unkeep` for hidden windows.             |
| `src/apprt/win32/App.zig`                                | `undo` stack, `closed_windows`, the expiry timer, `WM_APP_UNDO`, `performAction` for `.undo`/`.redo`, cleanup at quit, bell and notification gating. |
| `src/apprt/win32/Surface.zig`                            | `isKept()`; the palette stops filtering `undo` and `redo`.                                                                                           |
| `src/config/Config.zig`, `src/input/Binding.zig`         | Windows default bindings; platform notes.                                                                                                            |
| `test/win32/test_undo.ps1`, `test/win32/ghostty_test.sh` | No-input integration case `undo`.                                                                                                                    |
| `README.md`, `ROADMAP.md`, `CHANGELOG.md`                | Documentation.                                                                                                                                       |

## Rules that hold across tasks

These come from the spec. Every task must keep them.

1. **Ownership.** An operation that holds a `SplitTree(Surface)` owns one
   reference to each pane in it. Dropping the operation calls `tree.deinit()`.
2. **Remove before drop.** Dropping an operation can destroy a window, which
   re-enters the stack (`Window.close` drops the steps of that window). The
   stack removes a step from its list before it drops the step's operations,
   and restarts its scan afterwards.
3. **Nothing is hidden while a step is half applied.** Recording and applying
   never hide a pane directly. After a step is recorded or applied,
   `App.undoSweep()` hides every held pane for which `Surface.isKept()` is
   true and lays out every window in `App.windows`.
4. **Adoption.** Installing a tree into a tab, inserting a tab and showing a
   window make each pane a child of that window
   (`Surface.reparentNativeWindows`, then `parent_window = window`).
5. **Destroying a window.** `Window.close()` first drops every step that
   names the window or holds a pane whose `parent_window` is the window.
6. **A kept window ignores pane closes.** `closeSplitSurface` and `closeTab`
   return at once when `self.kept`.
7. **Recording failure.** `App.recordUndo(op)` takes ownership. With a zero
   `undo-timeout` or on allocation failure it drops the operation, which is
   today's behavior (the session ends).
8. **Existing tests.** A test that is not about undo and asserts that a close
   destroys a pane sets `app.config.@"undo-timeout" = .{ .duration = 0 }`.
   Any other test that closes, splits or moves ends with
   `defer app.undo.clear(alloc, &app)` before its tree cleanup.

---

### Task 1: The step stack

**Files:**

- Create: `src/apprt/win32/Undo.zig`
- Modify: `src/apprt/win32/App.zig` (add `pub const Undo = @import("Undo.zig");` beside the other imports so the tests are discovered; check how sibling files such as `Bell.zig` are referenced and follow that)

- [ ] **Step 1: Write the module with its tests**

```zig
//! Expiring undo and redo stacks for window, tab and split operations.
//!
//! A step is a list of operations with one deadline. Applying a step applies
//! its operations in reverse order; each returns its inverse, and the
//! inverses form one step on the other stack. The stack knows nothing about
//! windows: the context supplies `valid`, `apply` and `drop`.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Side = enum { undo, redo };

/// `Context` is a pointer type with these methods:
///   fn undoValid(ctx, op: *const Op) bool
///   fn undoApply(ctx, op: Op) ?Op   // consumes op, returns its inverse
///   fn undoDrop(ctx, op: Op) void   // consumes op
pub fn Stack(comptime Op: type) type {
    return struct {
        const Self = @This();

        pub const max_steps = 32;

        pub const Step = struct {
            ops: std.ArrayList(Op) = .empty,
            deadline_ms: u64 = 0,
        };

        undo: std.ArrayList(Step) = .empty,
        redo: std.ArrayList(Step) = .empty,
        /// The step being recorded between begin() and commit().
        open: ?Step = null,
        open_depth: u32 = 0,

        fn list(self: *Self, side: Side) *std.ArrayList(Step) {
            return switch (side) {
                .undo => &self.undo,
                .redo => &self.redo,
            };
        }

        fn dropStep(alloc: Allocator, ctx: anytype, step: Step) void {
            var owned = step;
            // Newest first, the order in which an undo would release them.
            while (owned.ops.pop()) |op| ctx.undoDrop(op);
            owned.ops.deinit(alloc);
        }

        /// Open a step. Calls nest; the step closes with the last commit().
        pub fn begin(self: *Self) void {
            if (self.open == null) self.open = .{};
            self.open_depth += 1;
        }

        /// Add an operation to the open step. Takes ownership of `op`.
        pub fn record(self: *Self, alloc: Allocator, ctx: anytype, op: Op) void {
            if (self.open) |*step| {
                step.ops.append(alloc, op) catch ctx.undoDrop(op);
            } else ctx.undoDrop(op);
        }

        /// Close the open step and push it on the undo stack. A zero timeout
        /// records nothing. A new step clears the redo stack.
        pub fn commit(self: *Self, alloc: Allocator, ctx: anytype, now_ms: u64, timeout_ms: u64) void {
            std.debug.assert(self.open_depth > 0);
            self.open_depth -= 1;
            if (self.open_depth > 0) return;
            const step = self.open.?;
            self.open = null;
            if (step.ops.items.len == 0) {
                var empty = step;
                empty.ops.deinit(alloc);
                return;
            }
            if (timeout_ms == 0) return dropStep(alloc, ctx, step);
            self.clearSide(alloc, ctx, .redo);
            self.push(alloc, ctx, .undo, step, now_ms +| timeout_ms);
        }

        fn push(self: *Self, alloc: Allocator, ctx: anytype, side: Side, step: Step, deadline_ms: u64) void {
            var owned = step;
            owned.deadline_ms = deadline_ms;
            self.list(side).append(alloc, owned) catch return dropStep(alloc, ctx, owned);
            while (self.list(side).items.len > max_steps) {
                const oldest = self.list(side).orderedRemove(0);
                dropStep(alloc, ctx, oldest);
            }
        }

        /// Whether a step is waiting on `side`. Call expire() first.
        pub fn has(self: *Self, side: Side) bool {
            return self.list(side).items.len > 0;
        }

        /// Apply the newest valid step of `side` and return whether one was
        /// applied. A step with an invalid operation is dropped.
        pub fn apply(self: *Self, alloc: Allocator, ctx: anytype, side: Side, now_ms: u64, timeout_ms: u64) bool {
            while (self.list(side).pop()) |popped| {
                var step = popped;
                var valid = true;
                for (step.ops.items) |*op| {
                    if (!ctx.undoValid(op)) {
                        valid = false;
                        break;
                    }
                }
                if (!valid) {
                    dropStep(alloc, ctx, step);
                    continue;
                }
                var inverse: Step = .{};
                while (step.ops.pop()) |op| {
                    const inv = ctx.undoApply(op) orelse continue;
                    inverse.ops.append(alloc, inv) catch ctx.undoDrop(inv);
                }
                step.ops.deinit(alloc);
                const other: Side = if (side == .undo) .redo else .undo;
                if (inverse.ops.items.len == 0) {
                    inverse.ops.deinit(alloc);
                } else if (timeout_ms == 0) {
                    dropStep(alloc, ctx, inverse);
                } else self.push(alloc, ctx, other, inverse, now_ms +| timeout_ms);
                return true;
            }
            return false;
        }

        /// Drop every step whose deadline has passed.
        pub fn expire(self: *Self, alloc: Allocator, ctx: anytype, now_ms: u64) void {
            for ([_]Side{ .undo, .redo }) |side| {
                var i: usize = 0;
                while (i < self.list(side).items.len) {
                    if (self.list(side).items[i].deadline_ms > now_ms) {
                        i += 1;
                        continue;
                    }
                    const step = self.list(side).orderedRemove(i);
                    dropStep(alloc, ctx, step);
                    // Dropping can remove other steps; scan again.
                    i = 0;
                }
            }
        }

        /// The nearest deadline of either stack.
        pub fn nextDeadline(self: *Self) ?u64 {
            var result: ?u64 = null;
            for ([_]Side{ .undo, .redo }) |side| {
                for (self.list(side).items) |step| {
                    if (result == null or step.deadline_ms < result.?) result = step.deadline_ms;
                }
            }
            return result;
        }

        /// Drop every step that has an operation for which `pred` is true.
        pub fn dropIf(self: *Self, alloc: Allocator, ctx: anytype, target: anytype, comptime pred: fn (@TypeOf(target), *const Op) bool) void {
            for ([_]Side{ .undo, .redo }) |side| {
                var i: usize = 0;
                scan: while (i < self.list(side).items.len) {
                    for (self.list(side).items[i].ops.items) |*op| {
                        if (!pred(target, op)) continue;
                        const step = self.list(side).orderedRemove(i);
                        dropStep(alloc, ctx, step);
                        i = 0;
                        continue :scan;
                    }
                    i += 1;
                }
            }
        }

        /// Call `visit` for every recorded operation.
        pub fn each(self: *Self, target: anytype, comptime visit: fn (@TypeOf(target), *const Op) void) void {
            for ([_]Side{ .undo, .redo }) |side| {
                for (self.list(side).items) |step| {
                    for (step.ops.items) |*op| visit(target, op);
                }
            }
            if (self.open) |step| for (step.ops.items) |*op| visit(target, op);
        }

        fn clearSide(self: *Self, alloc: Allocator, ctx: anytype, side: Side) void {
            while (self.list(side).pop()) |step| dropStep(alloc, ctx, step);
        }

        /// Drop everything and release the lists.
        pub fn clear(self: *Self, alloc: Allocator, ctx: anytype) void {
            // Dropping can record nothing, but it can drop other steps.
            while (self.undo.items.len > 0 or self.redo.items.len > 0) {
                self.clearSide(alloc, ctx, .redo);
                self.clearSide(alloc, ctx, .undo);
            }
            if (self.open) |step| {
                self.open = null;
                self.open_depth = 0;
                dropStep(alloc, ctx, step);
            }
            self.undo.deinit(alloc);
            self.redo.deinit(alloc);
            self.undo = .empty;
            self.redo = .empty;
        }
    };
}

const TestCtx = struct {
    dropped: std.ArrayList(i32) = .empty,
    applied: std.ArrayList(i32) = .empty,
    invalid: ?i32 = null,

    fn undoValid(self: *TestCtx, op: *const i32) bool {
        return self.invalid == null or self.invalid.? != op.*;
    }
    fn undoApply(self: *TestCtx, op: i32) ?i32 {
        self.applied.append(std.testing.allocator, op) catch unreachable;
        return -op;
    }
    fn undoDrop(self: *TestCtx, op: i32) void {
        self.dropped.append(std.testing.allocator, op) catch unreachable;
    }
    fn deinit(self: *TestCtx) void {
        self.dropped.deinit(std.testing.allocator);
        self.applied.deinit(std.testing.allocator);
    }
};

fn pushOne(stack: *Stack(i32), ctx: *TestCtx, op: i32, now: u64, timeout: u64) void {
    stack.begin();
    stack.record(std.testing.allocator, ctx, op);
    stack.commit(std.testing.allocator, ctx, now, timeout);
}

test "a step expires at its deadline and is dropped once" {
    const alloc = std.testing.allocator;
    var ctx: TestCtx = .{};
    defer ctx.deinit();
    var stack: Stack(i32) = .{};
    defer stack.clear(alloc, &ctx);

    pushOne(&stack, &ctx, 1, 1000, 5000);
    try std.testing.expectEqual(@as(?u64, 6000), stack.nextDeadline());
    stack.expire(alloc, &ctx, 5999);
    try std.testing.expect(stack.has(.undo));
    stack.expire(alloc, &ctx, 6000);
    try std.testing.expect(!stack.has(.undo));
    try std.testing.expectEqualSlices(i32, &.{1}, ctx.dropped.items);
    try std.testing.expectEqual(@as(?u64, null), stack.nextDeadline());
}

test "a zero timeout records nothing" {
    const alloc = std.testing.allocator;
    var ctx: TestCtx = .{};
    defer ctx.deinit();
    var stack: Stack(i32) = .{};
    defer stack.clear(alloc, &ctx);

    pushOne(&stack, &ctx, 1, 1000, 0);
    try std.testing.expect(!stack.has(.undo));
    try std.testing.expectEqualSlices(i32, &.{1}, ctx.dropped.items);
}

test "the step beyond the limit drops the oldest" {
    const alloc = std.testing.allocator;
    var ctx: TestCtx = .{};
    defer ctx.deinit();
    var stack: Stack(i32) = .{};
    defer stack.clear(alloc, &ctx);

    for (1..Stack(i32).max_steps + 2) |i| pushOne(&stack, &ctx, @intCast(i), 0, 1000);
    try std.testing.expectEqual(@as(usize, Stack(i32).max_steps), stack.undo.items.len);
    try std.testing.expectEqualSlices(i32, &.{1}, ctx.dropped.items);
}

test "applying a grouped step runs in reverse and moves the inverse to the other stack" {
    const alloc = std.testing.allocator;
    var ctx: TestCtx = .{};
    defer ctx.deinit();
    var stack: Stack(i32) = .{};
    defer stack.clear(alloc, &ctx);

    stack.begin();
    stack.begin();
    stack.record(alloc, &ctx, 1);
    stack.commit(alloc, &ctx, 0, 1000);
    stack.record(alloc, &ctx, 2);
    stack.commit(alloc, &ctx, 0, 1000);
    try std.testing.expectEqual(@as(usize, 1), stack.undo.items.len);

    try std.testing.expect(stack.apply(alloc, &ctx, .undo, 500, 1000));
    try std.testing.expectEqualSlices(i32, &.{ 2, 1 }, ctx.applied.items);
    try std.testing.expect(!stack.has(.undo));
    try std.testing.expectEqualSlices(i32, &.{ -2, -1 }, stack.redo.items[0].ops.items);
    try std.testing.expectEqual(@as(u64, 1500), stack.redo.items[0].deadline_ms);

    // Redo applies the original order again and returns to the undo stack.
    try std.testing.expect(stack.apply(alloc, &ctx, .redo, 600, 1000));
    try std.testing.expectEqualSlices(i32, &.{ 2, 1, -1, -2 }, ctx.applied.items);
    try std.testing.expectEqualSlices(i32, &.{ 1, 2 }, stack.undo.items[0].ops.items);
    try std.testing.expect(!stack.apply(alloc, &ctx, .redo, 600, 1000));
}

test "a new step clears the redo stack" {
    const alloc = std.testing.allocator;
    var ctx: TestCtx = .{};
    defer ctx.deinit();
    var stack: Stack(i32) = .{};
    defer stack.clear(alloc, &ctx);

    pushOne(&stack, &ctx, 1, 0, 1000);
    try std.testing.expect(stack.apply(alloc, &ctx, .undo, 0, 1000));
    try std.testing.expect(stack.has(.redo));
    pushOne(&stack, &ctx, 2, 0, 1000);
    try std.testing.expect(!stack.has(.redo));
    try std.testing.expectEqualSlices(i32, &.{-1}, ctx.dropped.items);
}

test "a step with an invalid operation is dropped and the next one applies" {
    const alloc = std.testing.allocator;
    var ctx: TestCtx = .{};
    defer ctx.deinit();
    var stack: Stack(i32) = .{};
    defer stack.clear(alloc, &ctx);

    pushOne(&stack, &ctx, 1, 0, 1000);
    pushOne(&stack, &ctx, 2, 0, 1000);
    ctx.invalid = 2;
    try std.testing.expect(stack.apply(alloc, &ctx, .undo, 0, 1000));
    try std.testing.expectEqualSlices(i32, &.{2}, ctx.dropped.items);
    try std.testing.expectEqualSlices(i32, &.{1}, ctx.applied.items);
}

test "dropIf removes the steps that match" {
    const alloc = std.testing.allocator;
    var ctx: TestCtx = .{};
    defer ctx.deinit();
    var stack: Stack(i32) = .{};
    defer stack.clear(alloc, &ctx);

    pushOne(&stack, &ctx, 1, 0, 1000);
    pushOne(&stack, &ctx, 2, 0, 1000);
    pushOne(&stack, &ctx, 3, 0, 1000);
    const pred = struct {
        fn f(target: i32, op: *const i32) bool {
            return op.* == target;
        }
    }.f;
    stack.dropIf(alloc, &ctx, @as(i32, 2), pred);
    try std.testing.expectEqual(@as(usize, 2), stack.undo.items.len);
    try std.testing.expectEqualSlices(i32, &.{2}, ctx.dropped.items);
}
```

- [ ] **Step 2: Build and run with `-Dtest-filter=apprt.win32.Undo.test`**

Expected: the seven tests pass. A compile error in the Zig 0.17.1 container
API (`pop`, `orderedRemove`, `append`) is fixed here against the usage in
`src/apprt/win32/App.zig`, not by changing the behavior.

- [ ] **Step 3: Commit**

```bash
git add src/apprt/win32/Undo.zig src/apprt/win32/App.zig
git commit -m "Add an expiring step stack for undo and redo on Windows"
```

---

### Task 2: Operations, the App stack and the actions

**Files:**

- Modify: `src/apprt/win32/Window.zig` (new `UndoOp` and its three handlers)
- Modify: `src/apprt/win32/App.zig` (fields, `recordUndo`, `applyUndo`, `expireUndo`, `undoSweep`, timer, message, `performAction`)
- Modify: `src/apprt/win32/Surface.zig` (`isKept`)

- [ ] **Step 1: Write the failing test** in `App.zig`, modeled on the fixture
      of `test "closing the active tab follows window-close-tab-focus"` in
      `Window.zig` (a `STATIC` parent, a core app, `App{ .core_app, .hinstance, .config }`):

```zig
test "undo and redo report nothing to do on empty stacks" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var core: @import("../../App.zig") = undefined;
    try core.init(alloc);
    defer core.deinit();
    var app: App = .{
        .core_app = &core,
        .hinstance = w32.GetModuleHandleW(null) orelse return error.Win32Error,
        .config = try @import("../../config.zig").Config.default(alloc),
    };
    defer app.config.deinit();
    defer app.undo.clear(alloc, &app);
    try testing.expect(!app.requestUndo(.undo));
    try testing.expect(!app.requestUndo(.redo));
    try testing.expect(!app.applyUndo(.undo, 0));
}
```

- [ ] **Step 2: Run it; expect a compile error** (`undo` is not a field).

- [ ] **Step 3: Add the operation type to `Window.zig`**

```zig
/// One reversible change to the windows, tabs and splits (see Undo.zig).
pub const UndoOp = union(enum) {
    /// Swap the split tree of a tab with the held one.
    tree: struct { tab_id: u64, tree: SplitTree(Surface), focus: ?*Surface },
    /// Put a removed tab back.
    tab_insert: struct { window: *Window, index: usize, tree: SplitTree(Surface), active: *Surface, label: TabLabel },
    /// Remove a tab and keep it.
    tab_remove: struct { tab_id: u64 },
    /// Show a window that was closed and kept.
    window_show: *Window,
    /// Hide a window and keep it.
    window_hide: *Window,
};
```

Add `kept: bool = false` and `kept_index: usize = 0` to the `Window` fields
with the comment "Closed and hidden until its undo step expires (see
UndoOp.window_show)."

In this task `Window.applyUndoOp`, `validUndoOp` and `dropUndoOp` exist and
handle every tag, but only `dropUndoOp` has real behavior; tasks 3 to 5 fill
in the others:

```zig
pub fn dropUndoOp(app: *App, op: UndoOp) void {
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
    _ = app;
}

pub fn validUndoOp(app: *App, op: *const UndoOp) bool {
    _ = app;
    _ = op;
    return false;
}

pub fn applyUndoOp(app: *App, op: UndoOp) ?UndoOp {
    dropUndoOp(app, op);
    return null;
}

/// Destroy a window that was kept for undo.
fn destroyKept(self: *Window) void {
    const app = self.app;
    for (app.closed_windows.items, 0..) |window, i| {
        if (window == self) {
            _ = app.closed_windows.orderedRemove(i);
            break;
        }
    }
    self.close();
}
```

- [ ] **Step 4: Add the App side**

Fields, beside `windows`:

```zig
/// Windows that were closed and are hidden until their undo step expires.
closed_windows: std.ArrayList(*Window) = .empty,
/// Undo and redo steps for window, tab and split operations.
undo: Undo.Stack(Window.UndoOp) = .{},
```

Constants: `const UNDO_TIMER_ID: usize = 6;` and
`const WM_APP_UNDO: u32 = w32.WM_APP + 24;`. Check with
`grep -n "WM_APP + " src/apprt/win32/*.zig` that 24 is unused on the App
message window, and with `grep -n "TIMER_ID" src/apprt/win32/App.zig` that 6
is unused; pick the next free value otherwise.

Functions:

```zig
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
/// Takes ownership of `op`.
pub fn recordUndo(self: *App, op: Window.UndoOp) void {
    self.beginUndoStep();
    self.undo.record(self.core_app.alloc, self, op);
    self.endUndoStep();
}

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

/// Handle the `undo` or `redo` action: report whether a step is waiting and
/// apply it from the message loop, because a binding runs inside an input
/// event of a pane that the step may close.
pub fn requestUndo(self: *App, side: Undo.Side) bool {
    self.expireUndo(w32.GetTickCount64());
    if (!self.undo.has(side)) return false;
    const hwnd = self.msg_hwnd orelse return self.applyUndo(side, w32.GetTickCount64());
    return w32.PostMessageW(hwnd, WM_APP_UNDO, @intFromEnum(side), 0) != 0;
}

pub fn applyUndo(self: *App, side: Undo.Side, now_ms: u64) bool {
    self.undo.expire(self.core_app.alloc, self, now_ms);
    const applied = self.undo.apply(self.core_app.alloc, self, side, now_ms, self.undoTimeoutMs());
    self.undoSweep();
    self.armUndoTimer();
    return applied;
}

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
    const now = w32.GetTickCount64();
    const wait: u32 = @intCast(@min(@max(deadline -| now, w32.USER_TIMER_MINIMUM), std.math.maxInt(u32) / 2));
    _ = w32.SetTimer(hwnd, UNDO_TIMER_ID, wait, null);
}

/// Hide every held pane that is in no visible tab, and lay out the windows.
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
                else => {},
            }
        }
    };
    self.undo.each(self, hide.op);
    for (self.windows.items) |window| {
        if (!window.closing) window.layoutSplits();
    }
}
```

In the message-window procedure, beside the `QUIT_TIMER_ID` case:

```zig
if (msg == w32.WM_TIMER and wparam == UNDO_TIMER_ID) {
    app.expireUndo(w32.GetTickCount64());
    return 0;
}
if (msg == WM_APP_UNDO) {
    _ = app.applyUndo(@enumFromInt(wparam), w32.GetTickCount64());
    return 0;
}
```

In `performAction`, remove `.undo` and `.redo` from the "don't apply on
Windows" list and add:

```zig
.undo => return self.requestUndo(.undo),
.redo => return self.requestUndo(.redo),
```

In `App.terminate` (the function that frees `self.windows`), before the
windows are freed: `self.undo.clear(alloc, self);` then free
`closed_windows` the same way as `windows` and deinit the list. `clear` runs
while the message window may be gone; `armUndoTimer` already returns when
`msg_hwnd` is null.

- [ ] **Step 5: Add `Surface.isKept` and `hideKept`** in `Surface.zig`

```zig
/// Whether this pane is closed and waiting for its undo step: it is in no
/// tab of a visible window.
pub fn isKept(self: *Surface) bool {
    const window = self.parent_window;
    return window.kept or window.findTabIndex(self) == null;
}

/// Hide a kept pane and the popups it owns.
pub fn hideKept(self: *Surface) void {
    self.setVisible(false);
    if (self.hwnd) |h| _ = w32.ShowWindow(h, w32.SW_HIDE);
}
```

Read `Window.swapTabVisibility` and `Surface.unref`: a pane that leaves the
screen on a tab switch also hides its search bar, command palette and
scrollbar popup. Make `hideKept` hide the same popups in the same way; if a
helper already does this for a tab switch, call it.

- [ ] **Step 6: Run** `-Dtest-filter=apprt.win32.App.test.undo` and
      `-Dtest-filter=apprt.win32.Undo.test`. Expected: pass.

- [ ] **Step 7: Commit** "Add the undo operations and the undo and redo actions on Windows".

---

### Task 3: Splits

**Files:**

- Modify: `src/apprt/win32/Window.zig` (`newSplit`, `closeSplitSurface`, the `.tree` case of the three handlers, `adoptPanes`)

- [ ] **Step 1: Write the failing test** in `Window.zig`. Build the fixture as
      `test "closed splits and tabs destroy their pane windows while the window stays open"`
      does (registered pane class, `STATIC` parent, `Surface{ .app, .hwnd, .parent_window }`),
      with one tab holding panes A and B split to the right, and
      `window.tab_labels[0] = .{ .id = 7 }`. Append the window to `app.windows`
      and remove it in a `defer`. Assertions:

```zig
window.closeSplitSurface(panes[1]);
try testing.expect(!window.tab_trees[0].isSplit());
// The closed pane is kept: its window still exists and is hidden.
try testing.expect(User32.IsWindow(hwnds[1]) != 0);
try testing.expect(w32.IsWindowVisible_(hwnds[1]) == 0);
try testing.expect(app.undo.has(.undo));

try testing.expect(app.applyUndo(.undo, 0));
try testing.expect(window.tab_trees[0].isSplit());
try testing.expectEqual(panes[1], window.tab_active_surface[0]);
try testing.expect(app.undo.has(.redo));

try testing.expect(app.applyUndo(.redo, 0));
try testing.expect(!window.tab_trees[0].isSplit());
try testing.expectEqual(panes[0], window.tab_active_surface[0]);

// Expiry ends the kept pane.
app.expireUndo(std.math.maxInt(u64));
try testing.expect(!app.undo.has(.undo));
```

Then pump the pane's queue as the existing test does and expect
`IsWindow(hwnds[1]) == 0`. Name the test
`"undo restores a closed split with the same pane window and redo closes it again"`.

- [ ] **Step 2: Run** `-Dtest-filter=apprt.win32.Window.test.undo`; expect it
      to fail at `IsWindow(hwnds[1]) != 0`.

- [ ] **Step 3: Record in `closeSplitSurface`.** Replace
      `var old_tree = self.tab_trees[tab]; defer old_tree.deinit();` with:

```zig
const old_tree = self.tab_trees[tab];
const tab_id = self.tab_labels[tab].id;
```

and, as the last statement of the `if (next_surface) |ns|` branch, after the
existing focus and repaint code:

```zig
self.app.recordUndo(.{ .tree = .{ .tab_id = tab_id, .tree = old_tree, .focus = surface } });
```

In the `else` branch (no next pane) keep `var doomed = old_tree; doomed.deinit();`
before `closeTabByIndex`. `recordUndo` can free `surface`; nothing may touch
it afterwards.

- [ ] **Step 4: Record in `newSplit`.** Replace `old_tree.deinit();` with
      nothing, and after the final `SetFocus` add:

```zig
self.app.recordUndo(.{ .tree = .{ .tab_id = self.tab_labels[tab].id, .tree = old_tree, .focus = active_surface } });
```

- [ ] **Step 5: Implement the `.tree` case.**

```zig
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
```

`validUndoOp`, `.tree`: `tabById(app, held.tab_id) != null`.

`applyUndoOp`, `.tree`:

```zig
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
    // The displayed and the pending pane can have left the tab.
    if (idx == window.active_tab) {
        window.cancelPendingTabReveal(null);
        window.displayed_tab = focus.hwnd;
    }
    window.refreshTabTitle(idx);
    if (idx == window.active_tab and !window.tab_overview.active) {
        if (focus.hwnd) |h| _ = w32.SetFocus(h);
    }
    window.invalidateTabBar();
    return .{ .tree = .{ .tab_id = held.tab_id, .tree = replaced, .focus = replaced_focus } };
},
```

Read `cancelPendingTabReveal` before using it; if its argument does not mean
"cancel whatever is pending", use the call that does.

- [ ] **Step 6: Run the test; expect it to pass.** Then run
      `-Dtest-filter=apprt.win32.Window.test -Dtest-filter=apprt.win32.Surface.test -Dtest-filter=apprt.win32.App.test -Dtest-filter=apprt.win32.TabOverview.test`
      and fix the existing tests by rule 8.

- [ ] **Step 7: Add the test for a new split**
      `"undo removes a new split and redo brings back the same pane"`. `newSplit`
      creates a real surface, which the bare fixture cannot do, so the test
      performs the tree change by hand and records the operation the same way
      `newSplit` does: build tree `[A]`, split it to `[A, B]`, install it, call
      `app.recordUndo(.{ .tree = .{ .tab_id = 7, .tree = old, .focus = panes[0] } })`,
      then assert that undo leaves `[A]` with B alive and hidden, and redo
      returns `[A, B]` with `tab_active_surface[0] == panes[1]`.

- [ ] **Step 8: Commit** "Undo and redo new and closed splits on Windows".

---

### Task 4: Tabs

**Files:**

- Modify: `src/apprt/win32/Window.zig` (`closeTabByIndex`, `addTabWithOptions`, `closeTabMode`, the `.tab_insert` and `.tab_remove` cases)

- [ ] **Step 1: Write the failing tests**, with the four-tab fixture of
      `test "closing the active tab follows window-close-tab-focus"` (labels
      `.id = 10 + i`, tab 2 with `.color = 0x112233`, the window in `app.windows`):

`"undo restores a closed tab at its index with its label"`:

```zig
window.active_tab = 2;
const closed = window.tab_active_surface[2];
try testing.expect(window.closeTabByIndex(2));
try testing.expectEqual(@as(usize, 3), window.tab_count);
try testing.expect(app.applyUndo(.undo, 0));
try testing.expectEqual(@as(usize, 4), window.tab_count);
try testing.expectEqual(@as(u64, 12), window.tab_labels[2].id);
try testing.expectEqual(@as(?u32, 0x112233), window.tab_labels[2].color);
try testing.expectEqual(closed, window.tab_active_surface[2]);
try testing.expectEqual(@as(usize, 2), window.active_tab);
try testing.expect(app.applyUndo(.redo, 0));
try testing.expectEqual(@as(usize, 3), window.tab_count);
```

`"close other tabs is undone in one step"`:

```zig
window.active_tab = 1;
window.closeTabMode(.other, window.tab_active_surface[1]);
try testing.expectEqual(@as(usize, 1), window.tab_count);
try testing.expectEqual(@as(usize, 1), app.undo.undo.items.len);
try testing.expect(app.applyUndo(.undo, 0));
try testing.expectEqual(@as(usize, 4), window.tab_count);
for (0..4) |i| try testing.expectEqual(@as(u64, 10 + i), window.tab_labels[i].id);
try testing.expectEqual(@as(u64, 11), window.tab_labels[window.active_tab].id);
```

- [ ] **Step 2: Run; expect both to fail** (the tab count stays 3 and 1).

- [ ] **Step 3: Split `closeTabByIndex`.** Move the array shifting and the
      active-tab adjustment into a helper that returns what was removed:

```zig
const RemovedTab = struct { tree: SplitTree(Surface), active: *Surface, label: TabLabel };

/// Take the tab at `idx` out of the window. The caller owns the result.
/// The window must have another tab.
fn takeTab(self: *Window, idx: usize) RemovedTab {
    std.debug.assert(self.tab_count > 1 and idx < self.tab_count);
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
        const left = self.app.config.@"window-close-tab-focus" == .left;
        if (idx == self.tab_count or (left and idx > 0)) self.active_tab = idx - 1;
    }
    self.selectTabIndex(self.active_tab);
    self.updateTabBarVisibility();
    return removed;
}
```

`closeTabByIndex` keeps its deferral check and its last-tab branch (task 5
changes that branch). For `tab_count > 1` it becomes:

```zig
const removed = self.takeTab(idx);
self.app.recordUndo(.{ .tab_insert = .{
    .window = self,
    .index = idx,
    .tree = removed.tree,
    .active = removed.active,
    .label = removed.label,
} });
return true;
```

The comment about publishing the surviving tabs before releasing a pane
stays true: `takeTab` publishes first and `recordUndo` releases last.

- [ ] **Step 4: Record a new tab.** In `addTabWithOptions`, as the last
      statement before `return surface;`:

```zig
if (self.tab_count > 1) self.app.recordUndo(.{ .tab_remove = .{ .tab_id = self.tab_labels[pos].id } });
```

- [ ] **Step 5: Group `closeTabMode`.** Wrap the `.other` and `.right` loops:

```zig
self.app.beginUndoStep();
defer self.app.endUndoStep();
```

`endUndoStep` can free `self` only through a dropped `window_show`, which
these loops never record.

- [ ] **Step 6: Implement the two cases.**

`validUndoOp`:

- `.tab_insert`: the window is in `app.windows` or `app.closed_windows`, is
  not `closing`, and `tab_count < MAX_TABS`.
- `.tab_remove`: `tabById(app, id)` finds it; when its window has one tab,
  the result of `validUndoOp(app, &.{ .window_hide = window })`.

`applyUndoOp`, `.tab_insert`:

```zig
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
    window.selectTabIndex(pos);
    window.updateTabBarVisibility();
    window.invalidateTabBar();
    return .{ .tab_remove = .{ .tab_id = held.label.id } };
},
```

`applyUndoOp`, `.tab_remove`:

```zig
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
    } };
},
```

`tabById` skips `closing` windows and walks `app.windows`; a tab in a kept
window is not found, which is correct, because its step is older than the
window's and cannot apply before it.

- [ ] **Step 7: Run both tests; expect them to pass.** Run the four-file
      filter of task 3 again and fix by rule 8.

- [ ] **Step 8: Commit** "Undo and redo new and closed tabs on Windows".

---

### Task 5: Windows

**Files:**

- Modify: `src/apprt/win32/Window.zig` (`keepForUndo`, `keep`, `unkeep`, `close`, `closeOrDefer`, `closeTabByIndex`, `closeSplitSurface`, `closeTab`, `onDestroy`, the two window cases)
- Modify: `src/apprt/win32/App.zig` (`keepsRunningWithout`, `.new_window`, configuration and theme reload over `closed_windows`)

- [ ] **Step 1: Write the failing tests** in `Window.zig`. The fixture
      allocates two `Window`s with `alloc.create`, each with its own top-level
      `STATIC` parent created with `WS_POPUP`, one tab each, both in
      `app.windows`. The windows are heap allocated because `close` frees them
      through `onDestroy` only for windows whose class runs `windowWndProc`; with
      `STATIC` parents the test frees them itself, so the fixture sets
      `app.config.@"undo-timeout"` to 5 s and ends with
      `app.undo.clear(alloc, &app)` followed by manual cleanup of whatever is
      left in `app.windows` and `app.closed_windows`. If `Window.close` cannot
      run against a `STATIC` parent, register a test class whose procedure is
      `Window.windowWndProc`, as the pane test does for `surfaceWndProc`.

`"undo shows a closed window again with its tabs"`:

```zig
_ = w32.ShowWindow(first.hwnd.?, w32.SW_SHOWNA);
first.closeOrDefer();
try testing.expectEqual(@as(usize, 1), app.windows.items.len);
try testing.expectEqual(@as(usize, 1), app.closed_windows.items.len);
try testing.expect(first.kept);
try testing.expect(w32.IsWindowVisible_(first.hwnd.?) == 0);
try testing.expectEqual(@as(usize, 1), first.tab_count);

try testing.expect(app.applyUndo(.undo, 0));
try testing.expect(!first.kept);
try testing.expectEqual(first, app.windows.items[0]);
try testing.expect(w32.IsWindowVisible_(first.hwnd.?) != 0);

try testing.expect(app.applyUndo(.redo, 0));
try testing.expect(first.kept);
```

`"the last window is not kept when closing it quits"`: one window,
`quit-after-last-window-closed = true`, no delay; `keepForUndo()` returns
false and `app.undo.has(.undo)` is false. Then set
`app.config.@"quit-after-last-window-closed" = false` and expect
`keepForUndo()` to return true.

`"closing the last tab keeps the window"`: two windows; `closeTabByIndex(0)`
on the first returns true, `first.kept` is true and `first.tab_count == 1`.

`"a kept window ignores a pane that asks to close"`: after keeping,
`first.closeSplitSurface(pane)` leaves `first.tab_count == 1` and records
nothing new.

`"destroying a window drops the steps that hold its panes"`: close a split
in the second window (a `tree` step), then call the real close path of the
second window with `undo-timeout` unchanged but
`app.keepsRunningWithout` false for it (make it the only window by keeping
the first one out of `app.windows`); expect `app.undo.has(.undo)` to be
false afterwards and no leak.

- [ ] **Step 2: Run; expect compile errors** (`keepForUndo`, `closed_windows` use).

- [ ] **Step 3: Implement keeping.**

In `App.zig`:

```zig
/// Whether GhostWin keeps running once `window` is closed, so that a kept
/// window can still be restored.
pub fn keepsRunningWithout(self: *const App, window: *const Window) bool {
    for (self.windows.items) |other| {
        if (other != window and !other.closing) return true;
    }
    if (self.quick_terminal != null) return true;
    if (!self.config.@"quit-after-last-window-closed") return true;
    return self.config.@"quit-after-last-window-closed-delay" != null;
}
```

In `Window.zig`:

```zig
/// Close this window by hiding it and recording an undo step. Returns false
/// when the close must happen for real instead.
pub fn keepForUndo(self: *Window) bool {
    const app = self.app;
    if (self.kept or self.closing or self.is_quick_terminal or self.tab_count == 0) return false;
    if (app.config.@"undo-timeout".asMilliseconds() == 0) return false;
    if (!app.keepsRunningWithout(self)) return false;
    if (!self.keep()) return false;
    // Can destroy this window when the step cannot be stored.
    app.recordUndo(.{ .window_show = self });
    return true;
}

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
    if (app.windows.items.len == 0 and app.quick_terminal == null) app.startQuitTimer();
    return true;
}

fn unkeep(self: *Window) void {
    const app = self.app;
    for (app.closed_windows.items, 0..) |window, i| {
        if (window == self) {
            _ = app.closed_windows.orderedRemove(i);
            break;
        }
    }
    const index = @min(self.kept_index, app.windows.items.len);
    app.windows.insert(app.core_app.alloc, index, self) catch {
        // Without a slot in the list the window cannot be shown again.
        app.closed_windows.append(app.core_app.alloc, self) catch {};
        return;
    };
    self.kept = false;
    app.stopQuitTimer();
    for (self.tab_trees[0..self.tab_count]) |*tree| {
        self.adoptPanes(tree) catch |err| log.err("could not restore a window pane: {}", .{err});
    }
    if (self.hwnd) |hwnd| {
        _ = w32.ShowWindow(hwnd, w32.SW_SHOW);
        _ = w32.SetForegroundWindow(hwnd);
    }
    self.layoutSplits();
    self.selectTabIndex(self.active_tab);
}
```

Read how `toggle_visibility` in `App.performAction` hides and shows a window
and its owned popups (scrollbar, search bar); `keep` and `unkeep` must hide
and show the same things. If `unkeep`'s `insert` failure path leaves the
window in neither list, fix that so it is always in exactly one.

The two cases:

```zig
.window_show => |window| {
    if (!window.kept) return null;
    window.unkeep();
    return if (window.kept) null else .{ .window_hide = window };
},
.window_hide => |window| {
    if (!window.keep()) return null;
    return .{ .window_show = window };
},
```

`validUndoOp`:

- `.window_show`: the window is in `app.closed_windows`.
- `.window_hide`: the window is in `app.windows`, is not `closing`, is not
  the quick terminal, and `app.keepsRunningWithout(window)`.

- [ ] **Step 4: Hook the close paths.**

- `closeOrDefer`: replace the final `self.close();` with
  `if (!self.keepForUndo()) self.close();`.
- `closeTabByIndex`: after the deferral check add
  `if (self.tab_count == 1 and self.keepForUndo()) return true;`.
- `closeSplitSurface` and `closeTab`: first statement `if (self.kept) return;`.
- `close`: first statements

```zig
// Pane windows die with this window: release the undo steps that hold them.
self.app.dropUndoFor(self);
```

with, in `App.zig`:

```zig
/// Drop every step that names `window` or holds a pane that is its child.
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
                .window_show, .window_hide => |w| w == target,
            };
        }
    };
    self.undo.dropIf(self.core_app.alloc, self, window, touches.op);
}
```

A `window_show` step for the window being closed matches too; its drop
calls `destroyKept`, which calls `close` again. Guard `destroyKept` with
`if (self.closing) return; self.closing = true;` and make `close` tolerate
`closing` being set already, so the second entry is a no-op.

- `onDestroy`: do not call `app.startQuitTimer()` when the window was kept
  (`self.kept`); the timer started when it was hidden.
- `App.terminate` already clears the stacks before freeing the windows
  (task 2). A kept window left in `closed_windows` after the clear is a bug;
  assert the list is empty there.

- [ ] **Step 5: Record a new window.** In the `.new_window` case of
      `performAction`, after the first tab was added successfully:
      `self.recordUndo(.{ .window_hide = window });`.

- [ ] **Step 6: Reloads.** In the configuration-change and theme-change
      loops over `self.windows.items` (`w.onConfigChange()`, `window.updateTheme()`),
      run the same call over `self.closed_windows.items`.

- [ ] **Step 7: Run the five tests; expect them to pass.** Run the four-file
      filter and fix by rule 8.

- [ ] **Step 8: Commit** "Undo and redo new and closed windows on Windows".

---

### Task 6: Unrecorded changes and kept panes

**Files:**

- Modify: `src/apprt/win32/Window.zig` (`moveTabToNewWindow`, `mergeTabs`)
- Modify: `src/apprt/win32/App.zig` (bell and notification gating)

- [ ] **Step 1: Write the failing test**
      `"detaching or merging tabs clears the undo steps"`: with the four-tab
      fixture, close a tab, then call `window.mergeTabs(&.{ 0, 1 }, .right)`;
      expect `!app.undo.has(.undo)`.

- [ ] **Step 2: Run; expect it to fail.**

- [ ] **Step 3: Clear in both functions.** As the first statement after the
      early returns of `moveTabToNewWindow` and `mergeTabs`:

```zig
// These change which panes a tab holds without an undo step.
self.app.undo.clear(self.app.core_app.alloc, self.app);
```

`clear` can destroy kept windows but never `self`, which is visible.

- [ ] **Step 4: Gate the bell and notifications.** In `performAction`, at the
      top of the `.ring_bell` and `.desktop_notification` cases:

```zig
if (target == .surface and target.surface.rt_surface.isKept()) return true;
```

Add the test `"a kept pane does not ring the bell"` next to the existing
bell dispatch tests in `App.zig`, using their fixture: keep the pane's tab
with `closeTabByIndex`, perform `.ring_bell` for it, and expect the test
double to have recorded no bell.

- [ ] **Step 5: Run; expect both to pass. Commit** "Keep undo steps consistent with tab moves and silence kept panes".

---

### Task 7: Moving a pane

**Files:**

- Modify: `src/apprt/win32/Window.zig` (`movePane`)

- [ ] **Step 1: Write the failing tests**, with a fixture of two windows as
      in task 5:

`"undo returns a moved pane within a tab"`: tab `[A | B]`, move A to the
bottom of B; undo; the tree has its old layout (compare the split layout of
the root node before and after) and `tab_active_surface` is what it was.

`"undo returns a pane that moved to another window and reopens its tab"`:
window 1 has tabs `[A]` and `[C]`, window 2 has `[B]`. Move A onto B. Expect
window 1 to have one tab, one undo step, `A.parent_window == second`. Undo:
window 1 has two tabs with A at index 0, `A.parent_window == first`,
`GetParent(A.hwnd) == first.hwnd`, window 2 has `[B]` only. Redo: A is back
in window 2.

- [ ] **Step 2: Run; expect them to fail** (no step is recorded).

- [ ] **Step 3: Record in `movePane`.** Open a step around the mutation:

```zig
const app = from.app;
app.beginUndoStep();
defer app.endUndoStep();
```

Replace `dst.deinit(); dst.* = inserted;` with:

```zig
const dst_id = to.tab_labels[dst_idx].id;
const dst_old = dst.*;
const dst_focus = to.tab_active_surface[dst_idx];
dst.* = inserted;
```

In the `src != dst` branch, replace `src.deinit(); src.* = remaining; remaining = .empty;`
and the `if (src.isEmpty())` split with:

```zig
if (remaining.isEmpty()) {
    // The source tab keeps its tree and leaves as a whole, so that undo
    // can put it back.
    _ = from.closeTabByIndex(src_idx);
} else {
    const src_old = src.*;
    const src_focus = from.tab_active_surface[src_idx];
    src.* = remaining;
    remaining = .empty;
    app.recordUndo(.{ .tree = .{ .tab_id = from.tab_labels[src_idx].id, .tree = src_old, .focus = src_focus } });
    // (the existing active-surface, title and layout code stays here)
}
```

and after the branch, for both cases:

```zig
app.recordUndo(.{ .tree = .{ .tab_id = dst_id, .tree = dst_old, .focus = dst_focus } });
```

The order of the records matters: the source side first, the destination
last, so that undo restores the destination tree before it puts the source
tab or tree back, and the pane's final parent is the source window. Keep the
existing statements that hide the moved pane's window and fix
`displayed_tab` and `pending_tab_reveal`.

`closeTabByIndex` on the emptied source records `tab_insert` or, for the
last tab, keeps the window. A kept or removed tab whose tree holds a pane
that now lives in the destination is the reason for rule 3: the sweep at the
end of the step does not hide it, because `isKept()` is false for it.

When the same-tab case (`src == dst`) applies, only the destination record
is made.

- [ ] **Step 4: Run both tests; expect them to pass.** Run
      `-Dtest-filter=apprt.win32.PaneDrag.test` and the four-file filter.

- [ ] **Step 5: Commit** "Undo and redo a pane move on Windows".

---

### Task 8: Keys, the palette and the shared documentation

**Files:**

- Modify: `src/config/Config.zig` (default bindings; `undo-timeout` note)
- Modify: `src/input/Binding.zig` (`undo`, `redo` notes)
- Modify: `src/apprt/win32/Surface.zig` (palette filter near `fn init(owner: *Surface) !Palette`)

- [ ] **Step 1: Write the failing test** at the end of the keybind tests in
      `Config.zig`:

```zig
test "Windows binds undo and redo by default" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    var cfg = try Config.default(testing.allocator);
    defer cfg.deinit();
    const undo = cfg.keybind.set.getTrigger(.{ .undo = {} }) orelse return error.TestExpectedBinding;
    try testing.expect(undo.mods.ctrl and undo.mods.shift);
    try testing.expectEqual(@as(u21, 'z'), undo.key.unicode);
    const redo = cfg.keybind.set.getTrigger(.{ .redo = {} }) orelse return error.TestExpectedBinding;
    try testing.expectEqual(@as(u21, 'y'), redo.key.unicode);
}
```

Check the name of the reverse lookup on the binding set
(`grep -n "pub fn getTrigger" src/input/Binding.zig`) and use the one that
exists.

- [ ] **Step 2: Run** `-Dtest-filter="Windows binds undo"`; expect it to fail.

- [ ] **Step 3: Add the bindings** in the default-keybind function, after
      the block that binds Ctrl+Shift+T to `new_tab`:

```zig
// Undo and redo exist only in the macOS and Windows applications. The
// bindings are performable so that the keys reach the terminal program
// when there is nothing to undo or redo.
if (comptime builtin.target.os.tag == .windows) {
    try self.set.putFlags(
        alloc,
        .{ .key = .{ .unicode = 'z' }, .mods = .{ .ctrl = true, .shift = true } },
        .{ .undo = {} },
        .{ .performable = true },
    );
    try self.set.putFlags(
        alloc,
        .{ .key = .{ .unicode = 'y' }, .mods = .{ .ctrl = true, .shift = true } },
        .{ .redo = {} },
        .{ .performable = true },
    );
}
```

- [ ] **Step 4: Update the notes.** In `Config.zig`, replace the last
      paragraph of the `undo-timeout` comment with:

```zig
/// This configuration is supported on macOS and Windows. Linux doesn't
/// support undo operations at all so this configuration has no
/// effect.
```

In `Binding.zig`, replace "Only implemented on macOS." above `undo,` with
"Only implemented on macOS and Windows." (the `redo` comment refers to it).

- [ ] **Step 5: Palette.** Remove `.undo, .redo` from the `continue` list in
      `Palette.init`, and update any palette test that counts entries.

- [ ] **Step 6: Run** the Config test, `-Dtest-filter=apprt.win32.Surface.test`,
      and on Linux `flock /tmp/claude-1000/ghostty-build.lock /snap/bin/zig build test -Dtest-filter="default keybinds"`
      to check that the shared default-keybind tests still pass.

- [ ] **Step 7: Commit** "Bind undo and redo on Windows and list them in the command palette".

---

### Task 9: Integration test with a real process

**Files:**

- Create: `test/win32/test_undo.ps1`
- Modify: `test/win32/ghostty_test.sh` (register the safe case `undo`)

- [ ] **Step 1: Build the application** with `bash dist/windows/build-desktop.sh`
      (`ZIG=/snap/bin/zig`), which also refreshes the GhostWin Dev shortcut.

- [ ] **Step 2: Write `test_undo.ps1`** on the model of
      `test/win32/test_window_lifecycle.ps1`: the same `param` block, `support.ps1`
      import, `Wait-For`, `Windows`, `Panes` helpers, and the same way of posting
      a bound function key to a pane without global input. Launch with
      `--keybind=f2=new_tab --keybind=f3=new_split:right --keybind=f8=close_surface --keybind=f9=undo --keybind=f10=redo --undo-timeout=30s --confirm-close-surface=false`.
      The checks:

  1. Open a second tab (F2). Record the pane handle and the child process ID
     of the new tab, the way `Check-Child` reads the child.
  2. F8 closes the tab: the window has one tab, the pane handle still exists
     (`IsWindow`), and the child process is still running.
  3. F9: the pane is visible again with the same handle, and the same process
     ID owns it.
  4. F10: the tab is closed again and the process still runs.
  5. Relaunch with `--undo-timeout=1s`, close a tab, wait 3 s: the child
     process has exited and the pane handle is gone.
  6. Split (F3), close the split (F8), F9: two visible panes, the second with
     its original handle.

- [ ] **Step 3: Register the case** in `ghostty_test.sh`: add `undo` to the
      safe-case list, the help text ("undo — Undo and redo of closed tabs and
      splits") and the `test_window_case` dispatch line that already carries
      `window_lifecycle`.

- [ ] **Step 4: Run** `bash test/win32/ghostty_test.sh undo`. Expected: all
      checks pass. The desktop must be unlocked.

- [ ] **Step 5: Commit** "Test undo and redo against a live process on Windows".

---

### Task 10: Documentation and the full suite

**Files:**

- Modify: `README.md`, `ROADMAP.md`, `CHANGELOG.md`

- [ ] **Step 1: README.** In the compatibility table, change the row
      "Inspector and session undo/redo" to end with: "`undo` and `redo` restore
      closed windows, tabs and splits with their running processes for
      `undo-timeout`, on Ctrl+Shift+Z and Ctrl+Shift+Y." In "Platform-specific
      notes", replace the `undo`/`redo` line with: "`undo`/`redo` — a window
      closed when GhostWin then quits cannot be restored; the default
      `quit-after-last-window-closed` is true on Windows."

- [ ] **Step 2: ROADMAP.** Remove the "Undo and redo" section and the undo
      sentence in the introduction and in "Platform constraints". Add under
      "Since 1.4.0":

```markdown
- [x] **Undo and redo.** `undo` and `redo` cover new and closed windows, tabs
      and splits and pane moves for `undo-timeout`. A restored session keeps its
      process and its pane window. A window closed when GhostWin then quits is
      not kept.
      [Step tests](src/apprt/win32/Undo.zig),
      [native window tests](src/apprt/win32/Window.zig) and
      [live process test](test/win32/test_undo.ps1)
```

Add a planned section after "Live tab thumbnails":

```markdown
## Window state restoration

Status: planned. `window-save-state` is implemented only in the macOS app.

- Save the windows, tabs, split layouts and working directories at quit and
  restore them at the next launch, as the configuration value asks.
- A restored pane starts a new shell; its earlier process is gone.
```

- [ ] **Step 3: CHANGELOG.** Under "Unreleased" add:

```markdown
### Undo and redo

- Restore a closed tab, split or window with Ctrl+Shift+Z, and close it again
  with Ctrl+Shift+Y. The session comes back as it was, with its running
  program. This works for 5 seconds after the close; `undo-timeout` changes
  that.
- Undo also reverses a new tab, split or window and a pane that was dragged
  to another place.
- The keys reach the terminal program when there is nothing to undo or redo.
- A window that was the last one is not kept, because GhostWin quits. Set
  `quit-after-last-window-closed = false` to keep it.
```

- [ ] **Step 4: Format.** `/snap/bin/zig fmt --check --exclude zig-pkg .` and
      `npx --no-install prettier --check README.md ROADMAP.md CHANGELOG.md docs/superpowers`.

- [ ] **Step 5: Full Windows suite.** Build without a filter
      (`test-build ... -Demit-test-exe=true`, about 3 minutes) and run
      `run_unit_tests.ps1 -TimeoutSeconds 1200` (about 5 minutes). Expected: no
      failure and no leak report. Then the Linux check of the shared files:
      `flock /tmp/claude-1000/ghostty-build.lock /snap/bin/zig build test -Dtest-filter=Config -Dtest-filter=Binding`.

- [ ] **Step 6: Release build and the desktop shortcut.**
      `ZIG=/snap/bin/zig bash dist/windows/build-desktop.sh`, then
      `bash test/win32/ghostty_test.sh undo` and
      `bash test/win32/ghostty_test.sh window_lifecycle` once more against it.

- [ ] **Step 7: Commit** "Document undo and redo on Windows".
