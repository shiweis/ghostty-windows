//! The runtime of a build without an application: the tests that
//! `zig build test -Dapp-runtime=none` runs. It has no window and performs
//! nothing, so core code that notifies its runtime or asks it something,
//! such as the key handling in Surface.keyCallback, can run in a test
//! without a toolkit or a host application.
const std = @import("std");
const Allocator = std.mem.Allocator;

const internal_os = @import("../os/main.zig");
const apprt = @import("../apprt.zig");
const CoreSurface = @import("../Surface.zig");
pub const resourcesDir = internal_os.resourcesDir;

pub const App = struct {
    /// Always return false as there is no apprt to communicate with.
    pub fn performIpc(
        _: Allocator,
        _: apprt.ipc.Target,
        comptime action: apprt.ipc.Action.Key,
        _: apprt.ipc.Action.Value(action),
    ) !bool {
        return false;
    }

    /// Always return false as there is no apprt to perform the action.
    pub fn performAction(
        _: *App,
        _: apprt.Target,
        comptime action: apprt.Action.Key,
        _: apprt.Action.Value(action),
    ) !bool {
        return false;
    }

    /// There is no event loop to wake up.
    pub fn wakeup(_: *App) void {}
};

pub const Surface = struct {
    /// The core surface this one stands in for a window of.
    core_surface: *CoreSurface,

    /// How often the core asked to close this surface.
    close_requests: usize = 0,

    pub fn core(self: *Surface) *CoreSurface {
        return self.core_surface;
    }

    pub fn close(self: *Surface, _: bool) void {
        self.close_requests += 1;
    }

    pub fn getContentScale(_: *const Surface) !apprt.ContentScale {
        return .{ .x = 1, .y = 1 };
    }

    pub fn getCursorPos(_: *const Surface) !apprt.CursorPos {
        return .{ .x = 0, .y = 0 };
    }

    pub fn clipboardRequest(
        _: *Surface,
        _: apprt.Clipboard,
        _: apprt.ClipboardRequest,
    ) !apprt.ClipboardReadResult {
        return .unsupported;
    }

    pub fn setClipboard(
        _: *const Surface,
        _: apprt.Clipboard,
        _: []const apprt.ClipboardContent,
        _: bool,
    ) !void {}
};
