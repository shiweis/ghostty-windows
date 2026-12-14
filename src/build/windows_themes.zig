//! Install the pinned iTerm2 Ghostty themes under portable Windows filenames.
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const args = try init.minimal.args.toSlice(alloc);
    switch (args.len) {
        3 => try install(init.io, alloc, .cwd(), args[1], null, args[2]),
        4 => try install(init.io, alloc, .cwd(), args[1], args[2], args[3]),
        else => return error.InvalidArguments,
    }
}

/// Fill `output_path` with the themes. Without a checksum `source` is a
/// directory of themes; with one it is the URL of the theme archive.
/// Relative directory paths are relative to `base`.
fn install(
    io: std.Io,
    alloc: std.mem.Allocator,
    base: std.Io.Dir,
    source_path: []const u8,
    checksum: ?[]const u8,
    output_path: []const u8,
) !void {
    // The build runner hands a rerun of this tool the directory of the run
    // before it whenever the step's cache manifest misses while that
    // directory is still there: after a run that failed part way, and after
    // CI has restored the cache from an archive. Both ways of filling the
    // directory refuse to replace a file, so start from an empty one.
    try base.deleteTree(io, output_path);
    var output = try base.createDirPathOpen(io, output_path, .{});
    defer output.close(io);

    // Cross builds can reuse Zig's unpacked and hash-verified package.
    const archive_checksum = checksum orelse {
        var source = try base.openDir(io, source_path, .{ .iterate = true });
        defer source.close(io);
        var iter = source.iterate();
        while (try iter.next(io)) |entry| {
            if (entry.kind != .file) return error.UnexpectedThemeEntry;
            const name = try portableName(alloc, entry.name);
            try source.copyFile(entry.name, output, name, io, .{ .replace = false });
        }
        return;
    };

    // Run the download and checksum check in the same cached build step so
    // retrying after a bad response fetches a fresh copy.
    const download = try std.process.run(alloc, io, .{
        .argv = &.{ "curl.exe", "--fail", "--silent", "--show-error", "--location", source_path },
    });
    if (download.term != .exited or download.term.exited != 0) {
        std.log.err("fetching {s} failed: {s}", .{ source_path, download.stderr });
        return error.ThemeDownloadFailed;
    }
    const archive = download.stdout;
    const expected = std.mem.cutPrefix(u8, archive_checksum, "sha256-") orelse return error.InvalidChecksum;
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(archive, &hash, .{});
    var base64: [std.base64.standard.Encoder.calcSize(hash.len)]u8 = undefined;
    if (!std.mem.eql(u8, expected, std.base64.standard.Encoder.encode(&base64, &hash))) {
        std.log.err("incorrect archive checksum for {s}", .{source_path});
        return error.ThemeChecksumMismatch;
    }

    var reader: std.Io.Reader = .fixed(archive);
    var inflate_buffer: [std.compress.flate.max_window_len]u8 = undefined;
    var gunzip: std.compress.flate.Decompress = .init(&reader, .gzip, &inflate_buffer);
    var name_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var link_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var tar: std.tar.Iterator = .init(&gunzip.reader, .{
        .file_name_buffer = &name_buffer,
        .link_name_buffer = &link_buffer,
    });
    while (try tar.next()) |entry| {
        if (entry.kind == .directory) continue;
        if (entry.kind != .file) return error.UnexpectedThemeEntry;
        const name = std.mem.cutPrefix(u8, entry.name, "ghostty/") orelse return error.InvalidThemeName;
        const portable = try portableName(alloc, name);
        const file = try output.createFile(io, portable, .{ .exclusive = true });
        defer file.close(io);
        var buffer: [4096]u8 = undefined;
        var writer = file.writer(io, &buffer);
        try tar.streamRemaining(entry, &writer.interface);
        try writer.end();
    }
}

fn portableName(alloc: std.mem.Allocator, name: []const u8) ![]const u8 {
    // For example, "Neon Raincheck: After Hours" installs as
    // "Neon Raincheck After Hours". Both copy paths reject collisions.
    const result = try std.mem.replaceOwned(u8, alloc, name, ":", "");
    if (result.len == 0 or std.mem.findAny(u8, result, "/\\<>\"|?*") != null or
        result[result.len - 1] == '.' or result[result.len - 1] == ' ') return error.InvalidThemeName;
    return result;
}

test "a rerun replaces what an earlier run left in the output directory" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "source");
    try tmp.dir.writeFile(io, .{ .sub_path = "source/Night Owl", .data = "new" });
    // Zig reruns the tool into the same output directory when the step's
    // cache manifest misses while the directory is still there, as after
    // CI has restored the cache from an archive.
    try tmp.dir.createDirPath(io, "o/themes");
    try tmp.dir.writeFile(io, .{ .sub_path = "o/themes/Night Owl", .data = "old" });
    try tmp.dir.writeFile(io, .{ .sub_path = "o/themes/No Longer Shipped", .data = "old" });

    for (0..2) |_| {
        try install(io, a, tmp.dir, "source", null, "o/themes");
        try std.testing.expectEqualStrings("new", try tmp.dir.readFileAlloc(io, "o/themes/Night Owl", a, .limited(16)));
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "o/themes/No Longer Shipped", .{}));
    }
}

test "theme names lose the characters Windows cannot store" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("Neon Raincheck After Hours", try portableName(arena.allocator(), "Neon Raincheck: After Hours"));
    try std.testing.expectError(error.InvalidThemeName, portableName(arena.allocator(), "a/b"));
    try std.testing.expectError(error.InvalidThemeName, portableName(arena.allocator(), ":"));
}
