const Ghostty = @This();

const std = @import("std");
const Config = @import("Config.zig");
const SharedDeps = @import("SharedDeps.zig");

/// The primary Ghostty executable.
exe: *std.Build.Step.Compile,

/// The install step for the executable.
install_step: *std.Build.Step.InstallArtifact,

/// The file name of the executable, without an extension. The native
/// Windows application is distributed as GhostWin, so its executable is
/// `ghostwin.exe`. Every other build keeps upstream's name.
///
/// Keep this in step with `exe_name` in `src/apprt/win32/product.zig` and
/// with `OriginalFilename` in `dist/windows/ghostty.rc`.
pub fn exeName(cfg: *const Config) []const u8 {
    return if (cfg.app_runtime == .win32) "ghostwin" else "ghostty";
}

pub fn init(b: *std.Build, cfg: *const Config, deps: *const SharedDeps) !Ghostty {
    const exe: *std.Build.Step.Compile = b.addExecutable(.{
        .name = exeName(cfg),
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = cfg.target,
            .optimize = cfg.optimize,
            .strip = cfg.strip,
            .omit_frame_pointer = cfg.omitFramePointer(),
            // MinGW's CRT and Windows SEH require unwind metadata even
            // when debug symbols are stripped from a release executable.
            .unwind_tables = if (cfg.target.result.os.tag == .windows)
                .async
            else if (cfg.strip)
                .none
            else
                .sync,
        }),
        // Crashes on x86_64 self-hosted on 0.15.1
        .use_llvm = true,
    });
    const install_step = b.addInstallArtifact(exe, .{});

    // Set PIE if requested
    if (cfg.pie) exe.pie = true;

    // Add the shared dependencies. When building only lib-vt we skip
    // heavy deps so cross-compilation doesn't pull in GTK, etc. An
    // explicit -Demit-exe builds the app alongside lib-vt, so it needs them.
    if (!cfg.emit_lib_vt or cfg.emit_exe) _ = try deps.add(exe);

    // Check for possible issues
    try checkNixShell(exe, cfg);

    // Add patchelf step if that option is specified.
    _ = cfg.addPatchElf(exe, &install_step.step);

    // OS-specific
    switch (cfg.target.result.os.tag) {
        .windows => {
            // Subsystem selection:
            // - Debug builds always use Console (visible stderr).
            // - Release builds default to Windows (no console window) but
            //   can opt into Console via -Dwindows-console=true to debug
            //   crashes from end-user reports.
            exe.subsystem = if (cfg.optimize == .debug or cfg.windows_console)
                .console
            else
                .windows;
            cfg.addWindowsResources(exe.root_module);
        },

        else => {},
    }

    return .{
        .exe = exe,
        .install_step = install_step,
    };
}

/// Add the ghostty exe to the install target.
pub fn install(self: *const Ghostty) void {
    const b = self.install_step.step.owner;
    b.getInstallStep().dependOn(&self.install_step.step);

    const target = self.exe.root_module.resolved_target.?;
    if (target.result.os.tag == .windows) {
        // Copy Microsoft's matching runtime pair; loading it dynamically
        // keeps GNU cross-builds independent of MSVC import libraries.
        const conpty = b.lazyDependency("conpty", .{ .target = target }) orelse return;
        b.getInstallStep().dependOn(&b.addInstallBinFile(
            conpty.namedLazyPath("dll"),
            "conpty.dll",
        ).step);
        b.getInstallStep().dependOn(&b.addInstallBinFile(
            conpty.namedLazyPath("host"),
            "OpenConsole.exe",
        ).step);
        b.getInstallStep().dependOn(&b.addInstallFile(
            b.path("dist/windows/conpty-LICENSE.txt"),
            "share/licenses/conpty/LICENSE.txt",
        ).step);
    }
}

/// If we're in NixOS but not in the shell environment then we issue
/// a warning because the rpath may not be setup properly. This doesn't modify
/// our build in any way but addresses a common build-from-source issue
/// for a subset of users.
fn checkNixShell(exe: *std.Build.Step.Compile, cfg: *const Config) !void {
    // Non-Linux doesn't have rpath issues.
    if (cfg.target.result.os.tag != .linux) return;

    // When cross-compiling, we don't need to worry about matching our
    // Nix shell rpath since the resulting binary will be run on a
    // separate system.
    if (!cfg.target.query.isNativeCpu()) return;
    if (!cfg.target.query.isNativeOs()) return;

    // Verify we're in NixOS
    std.Io.Dir.accessAbsolute(exe.step.owner.graph.io, "/etc/NIXOS", .{}) catch return;

    // If we're in a nix shell, not a problem
    if (cfg.env.get("IN_NIX_SHELL") != null) return;

    std.log.warn(
        "\x1b[" ++ color_map.get("yellow").? ++
            "\x1b[" ++ color_map.get("d").? ++
            \\Detected building on and for NixOS outside of the Nix shell environment.
            \\
            \\The resulting ghostty binary will likely fail on launch because it is
            \\unable to dynamically load the windowing libs (X11, Wayland, etc.).
            \\We highly recommend running only within the Nix build environment
            \\and the resulting binary will be portable across your system.
            \\
            \\To run in the Nix build environment, use the following command.
            \\Append any additional options like (`-Doptimize` flags). The resulting
            \\binary will be in zig-out as usual.
            \\
            \\  nix develop -c zig build
            \\
        ++
            "\x1b[0m",
        .{},
    );
}

/// ANSI escape codes for colored log output
const color_map = std.StaticStringMap([]const u8).initComptime(.{
    &.{ "black", "30m" },
    &.{ "blue", "34m" },
    &.{ "b", "1m" },
    &.{ "d", "2m" },
    &.{ "cyan", "36m" },
    &.{ "green", "32m" },
    &.{ "magenta", "35m" },
    &.{ "red", "31m" },
    &.{ "white", "37m" },
    &.{ "yellow", "33m" },
});
