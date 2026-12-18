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
