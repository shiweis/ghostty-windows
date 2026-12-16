//! Keep each pseudoconsole on one backend for its entire lifetime. Packaged
//! builds use the current Microsoft redistributable beside the executable;
//! standalone test executables can fall back to the Windows inbox backend.
const Conpty = @This();

const std = @import("std");
const windows = @import("windows.zig");
const build_config = @import("../build_config.zig");

const log = std.log.scoped(.conpty);
const HMODULE = std.os.windows.HMODULE;
const Create = *const @TypeOf(windows.exp.kernel32.CreatePseudoConsole);
const Resize = *const @TypeOf(windows.exp.kernel32.ResizePseudoConsole);
const Close = *const @TypeOf(windows.exp.kernel32.ClosePseudoConsole);

module: ?HMODULE = null,
create: Create = &windows.exp.kernel32.CreatePseudoConsole,
resize: Resize = &windows.exp.kernel32.ResizePseudoConsole,
close: Close = &windows.exp.kernel32.ClosePseudoConsole,

pub const Error = error{
    Unexpected,
    NameTooLong,
    ConptyLoadFailed,
    ConptyMissingExport,
    ConptyHostMissing,
};

/// Installed copies keep the console runtime in a directory named after the
/// version. An update replaces the executable and leaves a running version's
/// directory alone, so each process keeps the conpty.dll and OpenConsole.exe
/// it started with. The portable layout has both beside the executable.
const version_dir: []const u16 = std.unicode.utf8ToUtf16LeStringLiteral("app-" ++ build_config.version_string ++ "\\");
const dll_name: []const u16 = std.unicode.utf8ToUtf16LeStringLiteral("conpty.dll");
const host_name: []const u16 = std.unicode.utf8ToUtf16LeStringLiteral("OpenConsole.exe");

pub fn init() Error!Conpty {
    var path_buf: [std.os.windows.PATH_MAX_WIDE]u16 = undefined;
    const exe_len = GetModuleFileNameW(null, &path_buf, path_buf.len);
    if (exe_len == 0) return windows.unexpectedError(windows.GetLastError());
    if (exe_len >= path_buf.len) return error.NameTooLong;
    const dir_len = try directoryLen(path_buf[0..exe_len]);
    const runtime_dir = try findRuntimeDir(&path_buf, dir_len) orelse return .{};

    // The redistributable itself can silently launch the inbox conhost when
    // its matching OpenConsole.exe is missing. Reject a partial package so
    // that it cannot bring back the old console's reply/echo loop.
    const host = try joinPath(&path_buf, dir_len, runtime_dir, host_name);
    const host_attributes = GetFileAttributesW(host.ptr);
    if (host_attributes == 0xFFFFFFFF) {
        log.err("bundled conpty.dll requires sibling OpenConsole.exe err={}", .{windows.GetLastError()});
        return error.ConptyHostMissing;
    }
    if (host_attributes & 0x10 != 0) {
        log.err("bundled OpenConsole.exe is a directory", .{});
        return error.ConptyHostMissing;
    }
    const path = try joinPath(&path_buf, dir_len, runtime_dir, dll_name);

    // An absolute filename and these flags exclude the working directory and
    // PATH, including when loading dependencies of the redistributable DLL.
    const module = LoadLibraryExW(path.ptr, null, 0x00000100 | 0x00000800) orelse {
        log.err("loading bundled conpty.dll failed err={}", .{windows.GetLastError()});
        return error.ConptyLoadFailed;
    };
    errdefer _ = FreeLibrary(module);

    return .{
        .module = module,
        .create = try resolve(module, Create, "ConptyCreatePseudoConsole"),
        .resize = try resolve(module, Resize, "ConptyResizePseudoConsole"),
        .close = try resolve(module, Close, "ConptyClosePseudoConsole"),
    };
}

pub fn deinit(self: *Conpty) void {
    if (self.module) |module| _ = FreeLibrary(module);
    self.* = undefined;
}

fn resolve(module: HMODULE, comptime T: type, name: [:0]const u8) Error!T {
    const address = GetProcAddress(module, name.ptr) orelse {
        log.err("bundled conpty.dll is missing export {s} err={}", .{ name, windows.GetLastError() });
        return error.ConptyMissingExport;
    };
    return @ptrCast(address);
}

/// The directory, relative to the executable's, that has conpty.dll. Null
/// when neither layout has it. Only its absence permits a fallback: a present
/// DLL with a missing dependency, invalid image, or inaccessible path must
/// fail.
fn findRuntimeDir(buf: []u16, dir_len: usize) Error!?[]const u16 {
    for ([_][]const u16{ version_dir, &.{} }) |dir| {
        const path = try joinPath(buf, dir_len, dir, dll_name);
        if (GetFileAttributesW(path.ptr) != 0xFFFFFFFF) return dir;
        const err = windows.GetLastError();
        switch (err) {
            .FILE_NOT_FOUND, .PATH_NOT_FOUND => {},
            else => return windows.unexpectedError(err),
        }
    }
    return null;
}

/// The length of the directory part of a path, with its final separator.
fn directoryLen(path: []const u16) Error!usize {
    var len = path.len;
    while (len > 0 and path[len - 1] != '\\' and path[len - 1] != '/') : (len -= 1) {}
    if (len == 0) return error.Unexpected;
    return len;
}

/// Append a directory and a filename to the first `dir_len` units of `buf`
/// without allocating or converting away from the original Windows UTF-16
/// representation.
fn joinPath(buf: []u16, dir_len: usize, dir: []const u16, name: []const u16) Error![:0]const u16 {
    const len = dir_len + dir.len + name.len;
    if (len >= buf.len) return error.NameTooLong;
    @memcpy(buf[dir_len..][0..dir.len], dir);
    @memcpy(buf[dir_len + dir.len ..][0..name.len], name);
    buf[len] = 0;
    return buf[0..len :0];
}

extern "kernel32" fn GetModuleFileNameW(module: ?HMODULE, filename: [*]u16, size: windows.DWORD) callconv(.winapi) windows.DWORD;
extern "kernel32" fn GetFileAttributesW(filename: [*:0]const u16) callconv(.winapi) windows.DWORD;
extern "kernel32" fn LoadLibraryExW(filename: [*:0]const u16, file: ?windows.HANDLE, flags: windows.DWORD) callconv(.winapi) ?HMODULE;
extern "kernel32" fn GetProcAddress(module: HMODULE, name: [*:0]const u8) callconv(.winapi) ?*const anyopaque;
extern "kernel32" fn FreeLibrary(module: HMODULE) callconv(.winapi) windows.BOOL;

test "Conpty path stays beside executable" {
    const testing = std.testing;
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    const cases = .{
        .{ "C:\\Program Files\\GhostWin\\ghostwin.exe", "C:\\Program Files\\GhostWin\\app-1.2.3\\conpty.dll" },
        .{ "C:/GhostWin/ghostwin.exe", "C:/GhostWin/app-1.2.3\\conpty.dll" },
        .{ "\\\\server\\share\\ghostwin.exe", "\\\\server\\share\\app-1.2.3\\conpty.dll" },
    };
    inline for (cases) |case| {
        var buf: [128]u16 = undefined;
        const exe = L(case[0]);
        @memcpy(buf[0..exe.len], exe);
        const path = try joinPath(&buf, try directoryLen(buf[0..exe.len]), L("app-1.2.3\\"), L("conpty.dll"));
        try testing.expectEqualSlices(u16, L(case[1]), path);
        try testing.expectEqual(@as(u16, 0), path.ptr[path.len]);
    }
}

test "Conpty path rejects missing directory and truncation" {
    const testing = std.testing;
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    try testing.expectError(error.Unexpected, directoryLen(L("ghostwin.exe")));

    var buf: [16]u16 = undefined;
    const absolute = L("C:\\bin\\g.exe");
    @memcpy(buf[0..absolute.len], absolute);
    const dir_len = try directoryLen(buf[0..absolute.len]);
    try testing.expectError(error.NameTooLong, joinPath(&buf, dir_len, &.{}, L("conpty.dll")));
}

test "Conpty runtime prefers the version directory" {
    if (comptime @import("builtin").target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var utf8_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = utf8_buf[0..try tmp.dir.realPathFile(io, ".", &utf8_buf)];
    var buf: [std.os.windows.PATH_MAX_WIDE]u16 = undefined;
    const root_len = try std.unicode.utf8ToUtf16Le(&buf, root);
    buf[root_len] = '\\';
    const dir_len = root_len + 1;

    // Neither layout: the caller falls back to the inbox console host.
    try testing.expectEqual(null, try findRuntimeDir(&buf, dir_len));

    // The portable layout.
    try tmp.dir.writeFile(io, .{ .sub_path = "conpty.dll", .data = "" });
    try testing.expectEqual(0, (try findRuntimeDir(&buf, dir_len)).?.len);

    // Another version's directory is not ours.
    try tmp.dir.createDirPath(io, "app-0.0.0-other");
    try tmp.dir.writeFile(io, .{ .sub_path = "app-0.0.0-other/conpty.dll", .data = "" });
    try testing.expectEqual(0, (try findRuntimeDir(&buf, dir_len)).?.len);

    // The installed layout.
    const own = "app-" ++ build_config.version_string;
    try tmp.dir.createDirPath(io, own);
    try tmp.dir.writeFile(io, .{ .sub_path = own ++ "/conpty.dll", .data = "" });
    try testing.expectEqualSlices(u16, version_dir, (try findRuntimeDir(&buf, dir_len)).?);
}
