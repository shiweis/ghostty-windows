const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const arch = switch (target.result.cpu.arch) {
        .x86 => "x86",
        .x86_64 => "x64",
        .aarch64 => "arm64",
        else => @panic("Microsoft ConPTY is available only for x86, x86_64, and aarch64 Windows targets"),
    };

    // NuGet serves application/octet-stream with a .nupkg filename, which
    // Zig's package fetcher cannot identify as ZIP. This native build tool
    // verifies the pinned archive before extracting it, without MSVC tools.
    // It honours https_proxy/HTTPS_PROXY/all_proxy/ALL_PROXY when they name
    // an http:// proxy. Setting GHOSTTY_CONPTY_NUPKG to the absolute path of
    // a copy of the pinned .nupkg skips the download; that copy must pass the
    // same SHA-256 check, so the cached output is the same either way.
    const helper = b.addExecutable(.{
        .name = "fetch-conpty",
        .root_module = b.createModule(.{
            .root_source_file = b.path("fetch.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
        }),
    });
    const fetch = b.addRunArtifact(helper);
    const package = fetch.addOutputDirectoryArg("package");
    // Declaring the extracted directory as a run output caches the download
    // across builds. Changing the pinned URL/hash in fetch.zig invalidates it.
    b.addNamedLazyPath("dll", package.path(b, b.fmt("runtimes/win-{s}/native/conpty.dll", .{arch})));
    b.addNamedLazyPath("host", package.path(b, b.fmt("build/native/runtimes/{s}/OpenConsole.exe", .{arch})));
    b.getInstallStep().dependOn(&fetch.step);

    // Offline tests of the helper's proxy, HTTP and redirect handling:
    // `zig build test` in this directory.
    const tests = b.addTest(.{ .root_module = helper.root_module });
    b.step("test", "Test the ConPTY download helper").dependOn(&b.addRunArtifact(tests).step);
}
