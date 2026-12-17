//! Finds a newer release, and installs it when this copy came from the
//! installer. One job runs at a time, on its own thread, and reports to the
//! message window; App.zig shows the result.
//!
//! An install never touches a running GhostWin: Setup puts the new version
//! beside the old one, and it is used from the next start. A process that was
//! running before an update therefore still has the old version number, so
//! "is there something to install" also asks which version Setup registered.
//!
//! The privacy policy (site/content/privacy.md) describes the requests made
//! here. Change it together with them.
const Updater = @This();

const std = @import("std");
const build_config = @import("../../build_config.zig");
const global = @import("../../global.zig");
const windows = @import("../../os/windows.zig");
const product = @import("product.zig");
const w32 = @import("win32.zig");
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const kernel32 = windows.exp.kernel32;
const L = std.unicode.utf8ToUtf16LeStringLiteral;

const log = std.log.scoped(.updater);

pub const Channel = build_config.ReleaseChannel;

/// How often a running GhostWin looks again.
pub const timer_interval_ms: u32 = 24 * std.time.ms_per_hour;

const releases = "https://github.com/" ++ product.repository ++ "/releases";

/// Longer than any version the release scripts produce.
const max_version_len = 96;
const max_manifest_len = 64 * 1024;
/// The installer is about 20 MB.
const max_installer_len = 512 * 1024 * 1024;

/// What started a job.
pub const Trigger = enum {
    /// Startup or the daily timer. Quiet unless there is something to say.
    automatic,
    /// The `check_for_updates` action. Always answers.
    manual,
    /// A click on "Click to install".
    install,
};

/// The answer to a job, posted to the message window. The receiver calls
/// `destroy`.
pub const Event = struct {
    kind: Kind,
    channel: Channel = .stable,
    version_buf: [max_version_len]u8 = undefined,
    version_len: usize = 0,
    manager_buf: [32]u8 = undefined,
    manager_len: usize = 0,

    pub const Kind = enum {
        /// Newer version; the user gets it from the release page.
        available,
        /// Newer version; a click installs it.
        installable,
        /// Newer version; the package manager in `manager` installs it.
        managed,
        /// Asked for by a person; the answer follows when Setup ends.
        installing,
        /// A job of this or another GhostWin is already running.
        in_progress,
        /// The version is on disk and used from the next start.
        installed,
        up_to_date,
        failed,
    };

    pub fn version(self: *const Event) []const u8 {
        return self.version_buf[0..self.version_len];
    }

    pub fn manager(self: *const Event) []const u8 {
        return self.manager_buf[0..self.manager_len];
    }

    pub fn destroy(self: *Event) void {
        std.heap.smp_allocator.destroy(self);
    }
};

pub const Options = struct {
    hwnd: w32.HWND,
    /// Posted with a `*Event` in wparam.
    message: u32,
    trigger: Trigger,
    /// `auto-update = download`: install without asking.
    download: bool,
    channel: Channel,
};

/// The page a person downloads a release from.
pub fn releasePage(channel: Channel) [:0]const u8 {
    return switch (channel) {
        .stable => releases ++ "/latest",
        .tip => releases ++ "/tag/tip",
    };
}

/// A development build, such as GhostWin Dev, has a pre-release version that
/// is not a tip version. It follows the tip channel by default.
fn isDevelopment(version: std.SemanticVersion) bool {
    const pre = version.pre orelse return false;
    return !std.mem.startsWith(u8, pre, "tip.");
}

/// Minimum interval between update checks, in seconds. The check
/// timestamp is persisted in %LOCALAPPDATA%/ghostty/update_check_at.
const check_interval_secs: i64 = 60 * 60;

/// Read the persisted "last checked at" timestamp; return true if
/// it's missing/stale. Updates the file with the current timestamp on
/// the way out so a successful return throttles the next call.
pub fn claimCheck(alloc: Allocator, force: bool) bool {
    const io = global.io();
    const dir = global.environ().getAlloc(alloc, "LOCALAPPDATA") catch return true;
    defer alloc.free(dir);
    const path = checkFile(alloc, dir) catch return true;
    defer alloc.free(path);

    return claimCheckAt(alloc, path, std.Io.Clock.now(.real, io).toSeconds(), force);
}

fn checkFile(alloc: Allocator, local_app_data: []const u8) ![]const u8 {
    return std.fs.path.join(alloc, &.{ local_app_data, "ghostty", "update_check_at" });
}

fn claimCheckAt(alloc: Allocator, path: []const u8, now: i64, force: bool) bool {
    const io = global.io();
    if (std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(32))) |contents| {
        defer alloc.free(contents);
        const text = std.mem.trim(u8, contents, " \t\r\n");
        if (std.fmt.parseInt(i64, text, 10)) |last| {
            // A future timestamp (e.g. after a clock adjustment) must not
            // suppress checks indefinitely. Saturation handles old or
            // malformed extreme timestamps without overflowing in Debug.
            if (!force and last <= now and now -| last < check_interval_secs) return false;
        } else |_| {}
    } else |_| {}

    // Write (or create) the file with the current timestamp.
    std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path) orelse return true) catch {};
    var ts_buf: [32]u8 = undefined;
    const s = std.mem.print(&ts_buf, "{d}", .{now}) catch return true;
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = s }) catch {};
    return true;
}

/// Set while a job runs in this process.
var busy: std.atomic.Value(bool) = .init(false);

/// Start a job. Returns the answer when there will be none from a job.
pub fn start(options: Options) ?Event {
    if (busy.swap(true, .acq_rel)) return .{ .kind = .in_progress, .channel = options.channel };
    const thread = std.Thread.spawn(.{}, run, .{options}) catch |err| {
        log.warn("failed to start the update thread: {}", .{err});
        busy.store(false, .release);
        return .{ .kind = .failed, .channel = options.channel };
    };
    thread.detach();
    return null;
}

/// The thread uses nothing that belongs to App: GhostWin may exit while a
/// download runs, which ends the thread with the process. Setup is a process
/// of its own and finishes.
fn run(options: Options) void {
    defer busy.store(false, .release);
    var arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    defer arena.deinit();

    if (runJob(arena.allocator(), options)) |event| post(options, event);
}

fn post(options: Options, event: Event) void {
    const owned = std.heap.smp_allocator.create(Event) catch return;
    owned.* = event;
    if (w32.PostMessageW(options.hwnd, options.message, @intFromPtr(owned), 0) == 0) owned.destroy();
}

fn runJob(alloc: Allocator, options: Options) ?Event {
    var job = Job.init(alloc, options.channel) catch |err| {
        log.warn("update check could not start err={}", .{err});
        return if (options.trigger == .automatic) null else .{ .kind = .failed, .channel = options.channel };
    };
    job.progress = options;
    return job.perform(options.trigger, options.download);
}

/// Where a channel's files come from.
const Endpoint = struct {
    manifest_url: []const u8,
    /// An installer from anywhere else is refused.
    download_prefix: []const u8 = releases ++ "/download/",
    /// Off only for the tests' local server.
    secure: bool = true,

    fn of(channel: Channel) Endpoint {
        return .{ .manifest_url = switch (channel) {
            .stable => releases ++ "/latest/download/update.json",
            .tip => releases ++ "/download/tip/update.json",
        } };
    }
};

/// The parts of `update.json` that are used here. dist/windows/package.ps1
/// writes the file.
const Manifest = struct {
    schema: u32,
    channel: []const u8,
    version: []const u8,
    /// UTC, as `2026-12-17T06:52:06Z`.
    published_at: []const u8 = "",
    assets: struct { installer: ?Asset = null },

    const Asset = struct {
        url: []const u8,
        sha256: []const u8,
        size: u64,
    };

    fn parse(alloc: Allocator, json: []const u8) !Manifest {
        const manifest = try std.json.parseFromSliceLeaky(Manifest, alloc, json, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        });
        if (manifest.schema != 1) return error.UnsupportedManifest;
        // The version also names a directory, so it must be nothing else.
        // parse() allows only letters, digits, dots, hyphens and a plus sign.
        if (manifest.version.len > max_version_len) return error.InvalidVersion;
        _ = try std.SemanticVersion.parse(manifest.version);
        return manifest;
    }
};

const Job = struct {
    alloc: Allocator,
    io: std.Io,
    channel: Channel,
    endpoint: Endpoint,
    /// Where to announce an installation that a person started.
    progress: ?Options = null,
    current: std.SemanticVersion = build_config.version,
    current_string: []const u8 = build_config.version_string,
    /// When the running executable was built, in the manifest's format.
    built_at: [20]u8,
    /// The directory of the running executable, without a final separator.
    exe_dir: []const u8,
    /// Downloads and Setup's log go here.
    download_dir: []const u8,
    /// When the last check was; see `claimCheck`.
    check_file: []const u8,
    uninstall_key: [:0]const u16 = L("Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\{" ++ product.installer_guid ++ "}_is1"),
    mutex_name: [:0]const u16 = L("Local\\" ++ product.name ++ "Update"),

    fn init(alloc: Allocator, channel: Channel) !Job {
        const local = try global.environ().getAlloc(alloc, "LOCALAPPDATA");
        const exe = try executablePath(alloc);
        const stat = try std.Io.Dir.cwd().statFile(global.io(), exe, .{});
        return .{
            .alloc = alloc,
            .io = global.io(),
            .channel = channel,
            .endpoint = .of(channel),
            .built_at = timestamp(@intCast(@max(0, stat.mtime.toSeconds()))),
            .exe_dir = std.fs.path.dirname(exe) orelse return error.NoDirectory,
            .download_dir = try std.fs.path.join(alloc, &.{ local, "ghostty", "updates" }),
            .check_file = try checkFile(alloc, local),
        };
    }

    fn perform(self: *const Job, trigger: Trigger, download: bool) ?Event {
        const quiet = trigger == .automatic;
        var manifest = self.fetchManifest() catch |err| {
            // Being offline is normal, so an automatic check does not say so.
            log.info("update check failed err={}", .{err});
            return if (quiet) null else self.event(.failed, "");
        };
        const registered = self.registeredVersion();
        if (registered) |version| {
            // Updated while this process ran, perhaps on the other channel.
            if (isLater(version, self.current_string) and !isLater(manifest.version, version))
                return if (quiet) null else self.event(.installed, version);
        }
        if (!self.isNewer(manifest)) {
            log.debug("up to date: current={s} latest={s}", .{ self.current_string, manifest.version });
            return if (quiet) null else self.event(.up_to_date, "");
        }
        log.info("update available: current={s} latest={s}", .{ self.current_string, manifest.version });

        if (self.packageManager()) |manager| {
            var result = self.event(.managed, manifest.version);
            result.manager_len = manager.len;
            @memcpy(result.manager_buf[0..manager.len], manager);
            return result;
        }
        if (registered == null) return self.event(.available, manifest.version);

        var retried = false;
        while (true) {
            const installer = manifest.assets.installer orelse
                return self.event(.available, manifest.version);
            if (trigger != .install and !download) return self.event(.installable, manifest.version);

            const err = if (self.install(installer, manifest.version, trigger))
                return self.event(.installed, manifest.version)
            else |err|
                err;
            switch (err) {
                error.UpdateInProgress => return if (quiet) null else self.event(.in_progress, manifest.version),
                // It was reported when it failed.
                error.FailedBefore => return null,
                else => log.warn("installing {s} failed err={}", .{ manifest.version, err }),
            }
            if (isDownloadError(err)) {
                // A new tip build replaces the old one under the same address.
                // That is no failure, and neither is going offline.
                const now = self.fetchManifest() catch
                    return if (quiet) null else self.event(.failed, manifest.version);
                if (!std.mem.eql(u8, now.version, manifest.version)) {
                    if (retried or !self.isNewer(now))
                        return if (quiet) null else self.event(.failed, manifest.version);
                    retried = true;
                    manifest = now;
                    continue;
                }
            }
            switch (err) {
                // Worth another try at the next check.
                error.HttpStatus, error.InternetOpenUrlFailed, error.ReadFailed, error.Incomplete => {},
                else => self.rememberFailure(installer),
            }
            return self.event(.failed, manifest.version);
        }
    }

    fn isDownloadError(err: anyerror) bool {
        return switch (err) {
            error.HttpStatus,
            error.InternetOpenUrlFailed,
            error.ReadFailed,
            error.Incomplete,
            error.WrongSize,
            error.WrongHash,
            => true,
            else => false,
        };
    }

    /// The version number of a development build says nothing about which tip
    /// builds it contains, so there the dates decide.
    fn isNewer(self: *const Job, manifest: Manifest) bool {
        if (self.channel == .tip and isDevelopment(self.current))
            return std.mem.order(u8, manifest.published_at, &self.built_at) == .gt;
        const latest = std.SemanticVersion.parse(manifest.version) catch return false;
        return latest.order(self.current) == .gt;
    }

    fn event(self: *const Job, kind: Event.Kind, version: []const u8) Event {
        var result: Event = .{ .kind = kind, .channel = self.channel, .version_len = version.len };
        @memcpy(result.version_buf[0..version.len], version);
        return result;
    }

    fn fetchManifest(self: *const Job) !Manifest {
        const request: Request = try .open(self.alloc, self.endpoint.manifest_url, self.endpoint.secure);
        defer request.close();
        var json: std.ArrayList(u8) = .empty;
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = try request.read(&buf);
            if (n == 0) break;
            if (json.items.len + n > max_manifest_len) return error.ManifestTooLong;
            try json.appendSlice(self.alloc, buf[0..n]);
        }
        const manifest = try Manifest.parse(self.alloc, json.items);
        if (!std.mem.eql(u8, manifest.channel, @tagName(self.channel))) return error.WrongChannel;
        return manifest;
    }

    /// The package manager that this copy came from. Its manifest writes a
    /// file with the name.
    fn packageManager(self: *const Job) ?[]const u8 {
        const marker = std.fs.path.join(self.alloc, &.{ self.exe_dir, "package-manager" }) catch return null;
        const contents = std.Io.Dir.cwd().readFileAlloc(self.io, marker, self.alloc, .limited(256)) catch return null;
        const name = std.mem.trim(u8, contents, " \t\r\n");
        for (name) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') break;
        } else if (name.len > 0 and name.len <= 32) return name;
        return "your package manager";
    }

    /// The version that Setup registered for the directory of this executable,
    /// or null when this copy did not come from the installer. A failed update
    /// leaves the old version registered, while files of the new one can stay
    /// behind, so those say nothing. An administrator account other than the
    /// one that installed GhostWin has no entry: Setup would register the copy
    /// a second time there.
    fn registeredVersion(self: *const Job) ?[]const u8 {
        const location = registryString(self.alloc, self.uninstall_key, L("InstallLocation")) orelse return null;
        if (!std.ascii.eqlIgnoreCase(
            std.mem.trimEnd(u8, location, "\\"),
            std.mem.trimEnd(u8, self.exe_dir, "\\"),
        )) return null;
        const version = registryString(self.alloc, self.uninstall_key, L("DisplayVersion")) orelse return null;
        if (version.len > max_version_len) return null;
        _ = std.SemanticVersion.parse(version) catch return null;
        return version;
    }

    /// The file that remembers an installer that failed, by its hash, so that
    /// automatic checks of any process do not try it again and again.
    fn failurePath(self: *const Job) ![]const u8 {
        return std.fs.path.join(self.alloc, &.{ self.download_dir, "failed" });
    }

    fn rememberFailure(self: *const Job, asset: Manifest.Asset) void {
        const path = self.failurePath() catch return;
        std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = asset.sha256 }) catch |err|
            log.warn("could not remember the failed update err={}", .{err});
    }

    fn failedBefore(self: *const Job, asset: Manifest.Asset) bool {
        const path = self.failurePath() catch return false;
        const hash = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.alloc, .limited(256)) catch return false;
        return std.mem.eql(u8, hash, asset.sha256);
    }

    fn install(self: *const Job, asset: Manifest.Asset, version: []const u8, trigger: Trigger) !void {
        if (!std.mem.startsWith(u8, asset.url, self.endpoint.download_prefix)) return error.ForeignDownload;
        if (asset.size == 0 or asset.size > max_installer_len) return error.InvalidSize;
        var expected: [Sha256.digest_length]u8 = undefined;
        if (asset.sha256.len != expected.len * 2) return error.InvalidHash;
        _ = try std.fmt.hexToBytes(&expected, asset.sha256);
        // A click is a person asking again, perhaps after a fixed release.
        if (trigger == .automatic and self.failedBefore(asset)) return error.FailedBefore;

        const mutex = CreateMutexW(null, .FALSE, self.mutex_name.ptr) orelse return switch (windows.GetLastError()) {
            // An elevated GhostWin has it.
            .ACCESS_DENIED => error.UpdateInProgress,
            else => error.MutexFailed,
        };
        defer _ = kernel32.CloseHandle(mutex);
        switch (kernel32.WaitForSingleObject(mutex, 0)) {
            // Abandoned: the GhostWin that held it exited.
            WAIT_OBJECT_0, WAIT_ABANDONED => {},
            WAIT_TIMEOUT => return error.UpdateInProgress,
            else => return error.MutexFailed,
        }
        defer _ = ReleaseMutex(mutex);
        // Another GhostWin may have finished since the check above.
        if (self.registeredVersion()) |registered| {
            if (!isLater(version, registered)) return;
        }

        if (trigger != .automatic) {
            if (self.progress) |options| post(options, self.event(.installing, version));
        }

        const cwd = std.Io.Dir.cwd();
        // Closing the last window ends the download with the process. The next
        // start then looks again at once instead of waiting for the hour.
        cwd.deleteFile(self.io, self.check_file) catch {};
        defer _ = claimCheckAt(self.alloc, self.check_file, std.Io.Clock.now(.real, self.io).toSeconds(), true);
        try cwd.createDirPath(self.io, self.download_dir);
        self.deleteDownloads();
        const name = try std.mem.concat(self.alloc, u8, &.{ "setup-", asset.sha256[0..16], ".exe" });
        const path = try std.fs.path.join(self.alloc, &.{ self.download_dir, name });
        defer cwd.deleteFile(self.io, path) catch |err| log.info("download not deleted err={}", .{err});

        try self.fetchInstaller(asset, path);
        const path_w = try std.unicode.wtf8ToWtf16LeAllocZ(self.alloc, path);
        // Holding the file open for reading stops any change to it between
        // the check and the start of Setup.
        const file = kernel32.CreateFileW(
            path_w.ptr,
            windows.GENERIC_READ,
            windows.FILE_SHARE_READ,
            null,
            windows.OPEN_EXISTING,
            windows.FILE_ATTRIBUTE_NORMAL,
            null,
        );
        if (file == windows.INVALID_HANDLE_VALUE) return windows.unexpectedError(windows.GetLastError());
        defer _ = kernel32.CloseHandle(file);
        try verify(file, asset.size, expected);

        const code = try self.runSetup(path, path_w);
        if (code != 0) {
            log.warn("Setup exited with {d}; see install.log in {s}", .{ code, self.download_dir });
            return error.SetupFailed;
        }
    }

    /// Remove what a GhostWin that exited during an update left behind.
    fn deleteDownloads(self: *const Job) void {
        var dir = std.Io.Dir.cwd().openDir(self.io, self.download_dir, .{ .iterate = true }) catch return;
        defer dir.close(self.io);
        var it = dir.iterate();
        while (it.next(self.io) catch null) |entry| {
            if (!std.mem.startsWith(u8, entry.name, "setup-")) continue;
            dir.deleteFile(self.io, entry.name) catch {};
        }
    }

    fn fetchInstaller(self: *const Job, asset: Manifest.Asset, path: []const u8) !void {
        const request: Request = try .open(self.alloc, asset.url, self.endpoint.secure);
        defer request.close();
        const file = try std.Io.Dir.cwd().createFile(self.io, path, .{});
        defer file.close(self.io);
        const buf = try self.alloc.alloc(u8, 64 * 1024);
        var total: u64 = 0;
        while (true) {
            const n = try request.read(buf);
            if (n == 0) break;
            total += n;
            if (total > asset.size) return error.WrongSize;
            try file.writeStreamingAll(self.io, buf[0..n]);
        }
        if (total < asset.size) return error.Incomplete;
    }

    /// Update this copy, wherever it is installed. Setup remembers the options
    /// the user chose.
    fn runSetup(self: *const Job, path: []const u8, path_w: [:0]const u16) !u32 {
        const command = try std.fmt.allocPrint(
            self.alloc,
            "\"{s}\" /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /DIR=\"{s}\" /LOG=\"{s}\\install.log\"",
            .{ path, self.exe_dir, self.download_dir },
        );
        const command_w = try std.unicode.wtf8ToWtf16LeAllocZ(self.alloc, command);
        const dir_w = try std.unicode.wtf8ToWtf16LeAllocZ(self.alloc, self.download_dir);
        var startup: windows.STARTUPINFOW = std.mem.zeroes(windows.STARTUPINFOW);
        startup.cb = @sizeOf(windows.STARTUPINFOW);
        var process: windows.PROCESS_INFORMATION = undefined;
        if (!kernel32.CreateProcessW(
            @constCast(path_w.ptr),
            command_w.ptr,
            null,
            null,
            windows.FALSE,
            0,
            null,
            dir_w.ptr,
            &startup,
            &process,
        ).toBool()) return windows.unexpectedError(windows.GetLastError());
        defer _ = kernel32.CloseHandle(process.hProcess);
        _ = kernel32.CloseHandle(process.hThread);
        if (kernel32.WaitForSingleObject(process.hProcess, windows.INFINITE) != WAIT_OBJECT_0)
            return error.WaitFailed;
        var code: windows.DWORD = undefined;
        if (!kernel32.GetExitCodeProcess(process.hProcess, &code).toBool()) return error.WaitFailed;
        return code;
    }
};

/// False for anything that is not a version.
fn isLater(version: []const u8, than: []const u8) bool {
    const a = std.SemanticVersion.parse(version) catch return false;
    const b = std.SemanticVersion.parse(than) catch return false;
    return a.order(b) == .gt;
}

/// A string value of a key under HKEY_CURRENT_USER.
fn registryString(alloc: Allocator, key: [:0]const u16, name: [:0]const u16) ?[]const u8 {
    var buf: [1024]u16 = undefined;
    var size: windows.DWORD = @sizeOf(@TypeOf(buf));
    const RRF_RT_REG_SZ = 0x2;
    if (RegGetValueW(w32.HKEY_CURRENT_USER, key.ptr, name.ptr, RRF_RT_REG_SZ, null, &buf, &size) != 0) return null;
    return std.unicode.wtf16LeToWtf8Alloc(alloc, std.mem.sliceTo(buf[0 .. size / 2], 0)) catch null;
}

fn verify(file: windows.HANDLE, size: u64, expected: [Sha256.digest_length]u8) !void {
    var hasher: Sha256 = .init(.{});
    var total: u64 = 0;
    var buf: [16 * 1024]u8 = undefined;
    while (true) {
        var n: windows.DWORD = 0;
        if (!kernel32.ReadFile(file, &buf, buf.len, &n, null).toBool())
            return windows.unexpectedError(windows.GetLastError());
        if (n == 0) break;
        total += n;
        hasher.update(buf[0..n]);
    }
    var actual: [Sha256.digest_length]u8 = undefined;
    hasher.final(&actual);
    if (total != size) return error.WrongSize;
    if (!std.mem.eql(u8, &actual, &expected)) return error.WrongHash;
}

fn timestamp(seconds: u64) [20]u8 {
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = seconds };
    const year = epoch.getEpochDay().calculateYearDay();
    const month = year.calculateMonthDay();
    const time = epoch.getDaySeconds();
    var buf: [20]u8 = undefined;
    _ = std.fmt.bufPrint(&buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        year.year,
        month.month.numeric(),
        @as(u8, month.day_index) + 1,
        time.getHoursIntoDay(),
        time.getMinutesIntoHour(),
        time.getSecondsIntoMinute(),
    }) catch unreachable;
    return buf;
}

fn executablePath(alloc: Allocator) ![]const u8 {
    var buf: [std.os.windows.PATH_MAX_WIDE]u16 = undefined;
    const len = GetModuleFileNameW(null, &buf, buf.len);
    if (len == 0 or len >= buf.len) return error.NameTooLong;
    return std.unicode.wtf16LeToWtf8Alloc(alloc, buf[0..len]);
}

/// One HTTP GET that follows redirects. WinINet uses the user's proxy
/// settings and refuses a redirect from HTTPS to HTTP.
const Request = struct {
    session: w32.HINTERNET,
    handle: w32.HINTERNET,

    fn open(alloc: Allocator, url: []const u8, secure: bool) !Request {
        const url_w = try std.unicode.utf8ToUtf16LeAllocZ(alloc, url);
        const session = w32.InternetOpenW(
            L(product.name ++ "-UpdateCheck/1.0"),
            if (secure) w32.INTERNET_OPEN_TYPE_PRECONFIG else w32.INTERNET_OPEN_TYPE_DIRECT,
            null,
            null,
            0,
        ) orelse return error.InternetOpenFailed;
        errdefer _ = w32.InternetCloseHandle(session);
        const flags = w32.INTERNET_FLAG_NO_CACHE_WRITE | w32.INTERNET_FLAG_RELOAD |
            w32.INTERNET_FLAG_NO_COOKIES | if (secure) w32.INTERNET_FLAG_SECURE else 0;
        const handle = w32.InternetOpenUrlW(session, url_w.ptr, null, 0, flags, 0) orelse
            return error.InternetOpenUrlFailed;
        errdefer _ = w32.InternetCloseHandle(handle);
        var status: u32 = 0;
        var status_len: u32 = @sizeOf(u32);
        if (w32.HttpQueryInfoW(
            handle,
            w32.HTTP_QUERY_STATUS_CODE | w32.HTTP_QUERY_FLAG_NUMBER,
            &status,
            &status_len,
            null,
        ) == 0) return error.NoStatus;
        if (status != 200) {
            log.info("HTTP status {d} for {s}", .{ status, url });
            return error.HttpStatus;
        }
        return .{ .session = session, .handle = handle };
    }

    fn close(self: Request) void {
        _ = w32.InternetCloseHandle(self.handle);
        _ = w32.InternetCloseHandle(self.session);
    }

    /// Zero at the end.
    fn read(self: Request, buf: []u8) !usize {
        var n: u32 = 0;
        if (w32.InternetReadFile(self.handle, buf.ptr, @intCast(buf.len), &n) == 0) return error.ReadFailed;
        return n;
    }
};

const WAIT_OBJECT_0 = 0;
const WAIT_ABANDONED = 0x80;
const WAIT_TIMEOUT = 0x102;

extern "kernel32" fn GetModuleFileNameW(module: ?windows.HINSTANCE, filename: [*]u16, size: windows.DWORD) callconv(.winapi) windows.DWORD;
extern "kernel32" fn CreateMutexW(attributes: ?*windows.SECURITY_ATTRIBUTES, initial_owner: windows.BOOL, name: [*:0]const u16) callconv(.winapi) ?windows.HANDLE;
extern "advapi32" fn RegGetValueW(key: w32.HKEY, subkey: [*:0]const u16, value: [*:0]const u16, flags: windows.DWORD, kind: ?*windows.DWORD, data: ?*anyopaque, size: ?*windows.DWORD) callconv(.winapi) c_long;
extern "advapi32" fn RegSetKeyValueW(key: w32.HKEY, subkey: [*:0]const u16, value: [*:0]const u16, kind: windows.DWORD, data: ?*const anyopaque, size: windows.DWORD) callconv(.winapi) c_long;
extern "advapi32" fn RegDeleteTreeW(key: w32.HKEY, subkey: [*:0]const u16) callconv(.winapi) c_long;
extern "kernel32" fn ReleaseMutex(mutex: windows.HANDLE) callconv(.winapi) windows.BOOL;

// ---------------------------------------------------------------------- tests

const testing = std.testing;

test "update versions order tip builds by number and before the next stable" {
    // The release channels rely on this: a tip build is X.Y.(Z+1)-tip.N.
    const parse = std.SemanticVersion.parse;
    const tip9 = try parse("1.4.1-tip.9+aaaaaaaaa");
    const tip10 = try parse("1.4.1-tip.10+bbbbbbbbb");
    try testing.expectEqual(std.math.Order.lt, tip9.order(tip10));
    try testing.expectEqual(std.math.Order.gt, tip9.order(try parse("1.4.0")));
    try testing.expectEqual(std.math.Order.gt, (try parse("1.4.1")).order(tip10));
    try testing.expectEqual(std.math.Order.gt, (try parse("1.5.0")).order(tip10));
    try testing.expectEqual(std.math.Order.gt, (try parse("1.5.1-tip.1+ccccccccc")).order(try parse("1.5.0")));
}

test "update tells development builds from published ones" {
    const parse = std.SemanticVersion.parse;
    for ([_][]const u8{ "1.4.2", "1.4.2-tip.3+aaaaaaaaa" }) |version|
        try testing.expect(!isDevelopment(try parse(version)));
    for ([_][]const u8{ "1.4.2-main+aaaaaaaaa", "1.4.2-tipsy+aaaaaaaaa", "1.4.2-dev" }) |version|
        try testing.expect(isDevelopment(try parse(version)));
}

test "update times compare as published" {
    // The same moments as package.ps1 writes them.
    try testing.expectEqualStrings("1970-01-01T00:00:00Z", &timestamp(0));
    try testing.expectEqualStrings("2026-12-17T06:52:06Z", &timestamp(1797490326));
    try testing.expectEqualStrings("2028-02-29T23:59:59Z", &timestamp(1835481599));
}

test "update manifest accepts what the package script writes and nothing unsafe" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const manifest = try Manifest.parse(alloc,
        \\{
        \\  "schema": 1,
        \\  "channel": "tip",
        \\  "version": "1.4.2-tip.6+8ad58fd83",
        \\  "commit": "8ad58fd832a3491d751ed9f97339e4817047a48a",
        \\  "published_at": "2026-12-17T06:52:06Z",
        \\  "notes_url": "https://github.com/shiweis/ghostwin/releases/tag/tip",
        \\  "assets": {
        \\    "zip": { "url": "https://example.com/a.zip", "sha256": "94", "size": 1 },
        \\    "installer": { "url": "https://example.com/a.exe", "sha256": "c9", "size": 18680406 }
        \\  }
        \\}
    );
    try testing.expectEqualStrings("1.4.2-tip.6+8ad58fd83", manifest.version);
    try testing.expectEqual(@as(u64, 18680406), manifest.assets.installer.?.size);

    const template =
        \\{{"schema":{d},"channel":"stable","version":"{s}","assets":{{}}}}
    ;
    const ok = try Manifest.parse(alloc, try std.fmt.allocPrint(alloc, template, .{ 1, "1.4.2" }));
    try testing.expect(ok.assets.installer == null);
    try testing.expectError(error.UnsupportedManifest, Manifest.parse(alloc, try std.fmt.allocPrint(alloc, template, .{ 2, "1.4.2" })));
    for ([_][]const u8{ "", "1.4", "1.4.2-../../x", "1.4.2+a/b", "1.4.2-a b", "1.4.2+" ++ @as([max_version_len]u8, @splat('a')) }) |version| {
        const json = try std.fmt.allocPrint(alloc, template, .{ 1, version });
        if (Manifest.parse(alloc, json)) |_| return error.TestUnexpectedResult else |_| {}
    }
    if (Manifest.parse(alloc, "<html>Not found</html>")) |_| return error.TestUnexpectedResult else |_| {}
}

test "update check timestamp throttles automatic checks and manual checks refresh" {
    const alloc = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(root);
    const path = try std.fs.path.join(alloc, &.{ root, "ghostty", "update_check_at" });
    defer alloc.free(path);

    const now: i64 = 1_800_000_000;
    try testing.expect(claimCheckAt(alloc, path, now, false));
    try testing.expect(!claimCheckAt(alloc, path, now + 1, false));
    try testing.expect(!claimCheckAt(alloc, path, now + check_interval_secs - 1, false));
    {
        const contents = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(32));
        defer alloc.free(contents);
        try testing.expectEqual(now, try std.fmt.parseInt(i64, contents, 10));
    }
    try testing.expect(claimCheckAt(alloc, path, now + check_interval_secs, false));
    try testing.expect(claimCheckAt(alloc, path, now + check_interval_secs + 1, true));
    {
        const contents = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(32));
        defer alloc.free(contents);
        try testing.expectEqual(now + check_interval_secs + 1, try std.fmt.parseInt(i64, contents, 10));
    }
}

test "update check recovers from invalid and future timestamps" {
    const alloc = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(root);
    const path = try std.fs.path.join(alloc, &.{ root, "update_check_at" });
    defer alloc.free(path);

    const now: i64 = 1_800_000_000;
    for ([_][]const u8{ "", "invalid", "1800000001", "9223372036854775807", "-9223372036854775808" }) |text| {
        try tmp.dir.writeFile(io, .{ .sub_path = "update_check_at", .data = text });
        try testing.expect(claimCheckAt(alloc, path, now, false));
        const contents = try tmp.dir.readFileAlloc(io, "update_check_at", alloc, .limited(32));
        defer alloc.free(contents);
        try testing.expectEqual(now, try std.fmt.parseInt(i64, contents, 10));
    }
}

/// A local server and directories that stand in for GitHub and an installed
/// copy of version 1.0.0.
const Harness = struct {
    arena: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    root: []const u8,
    server: std.Io.net.Server,
    thread: std.Thread,
    base: []const u8,
    manifest: []const u8 = "",
    payload: []const u8 = "",
    downloads: usize = 0,
    /// Offered from the first download on, as when a tip build is published.
    next_manifest: ?[]const u8 = null,
    key: [:0]const u16 = undefined,

    fn create() !*Harness {
        const self = try testing.allocator.create(Harness);
        errdefer testing.allocator.destroy(self);
        self.* = .{
            .arena = .init(testing.allocator),
            .tmp = testing.tmpDir(.{}),
            .root = undefined,
            .server = undefined,
            .thread = undefined,
            .base = undefined,
        };
        errdefer self.arena.deinit();
        errdefer self.tmp.cleanup();
        const alloc = self.arena.allocator();
        const io = testing.io;
        self.root = try self.tmp.dir.realPathFileAlloc(io, ".", alloc);
        try self.tmp.dir.createDirPath(io, "app");
        self.key = try std.unicode.utf8ToUtf16LeAllocZ(alloc, try std.fmt.allocPrint(
            alloc,
            "Software\\GhostWinUpdaterTest-{d}-{x}",
            .{ windows.GetCurrentProcessId(), @intFromPtr(self) },
        ));
        errdefer _ = RegDeleteTreeW(w32.HKEY_CURRENT_USER, self.key.ptr);
        // Setup writes a final separator, and Windows ignores case.
        const location = try std.ascii.allocUpperString(alloc, try std.mem.concat(alloc, u8, &.{ self.root, "\\app\\" }));
        try self.register("InstallLocation", location);
        try self.register("DisplayVersion", "1.0.0");
        const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        self.server = try address.listen(io, .{});
        errdefer self.server.deinit(io);
        self.base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/", .{self.server.socket.address.getPort()});
        self.thread = try .spawn(.{}, serve, .{self});
        return self;
    }

    fn register(self: *Harness, comptime name: []const u8, value: []const u8) !void {
        const wide = try std.unicode.utf8ToUtf16LeAllocZ(self.arena.allocator(), value);
        const REG_SZ = 1;
        if (RegSetKeyValueW(w32.HKEY_CURRENT_USER, self.key.ptr, L(name), REG_SZ, wide.ptr, @intCast((wide.len + 1) * 2)) != 0)
            return error.RegistryFailed;
    }

    /// A virus scanner can hold a new program for a moment after it ran.
    fn expectNoDownloads(self: *Harness) !void {
        for (0..50) |_| {
            var dir = try self.tmp.dir.openDir(testing.io, "up dates", .{ .iterate = true });
            defer dir.close(testing.io);
            var it = dir.iterate();
            while (try it.next(testing.io)) |entry| {
                if (std.mem.startsWith(u8, entry.name, "setup-")) break;
            } else return;
            testing.io.sleep(.fromMilliseconds(100), .awake) catch {};
        }
        return error.DownloadLeftBehind;
    }

    fn destroy(self: *Harness) void {
        const io = testing.io;
        // One last request ends the server loop.
        const quit = std.fmt.allocPrint(self.arena.allocator(), "{s}quit", .{self.base}) catch unreachable;
        if (Request.open(self.arena.allocator(), quit, false)) |request| request.close() else |_| {}
        self.thread.join();
        self.server.deinit(io);
        _ = RegDeleteTreeW(w32.HKEY_CURRENT_USER, self.key.ptr);
        self.tmp.cleanup();
        self.arena.deinit();
        testing.allocator.destroy(self);
    }

    fn serve(self: *Harness) void {
        const io = testing.io;
        while (true) {
            const stream = self.server.accept(io) catch return;
            defer stream.close(io);
            var read_buf: [4096]u8 = undefined;
            var reader = stream.reader(io, &read_buf);
            const line = reader.interface.takeDelimiterInclusive('\n') catch continue;
            const path = path: {
                var it = std.mem.tokenizeScalar(u8, line, ' ');
                _ = it.next() orelse continue;
                break :path testing.allocator.dupe(u8, it.next() orelse continue) catch return;
            };
            defer testing.allocator.free(path);
            while (true) {
                const header = reader.interface.takeDelimiterInclusive('\n') catch break;
                if (std.mem.trim(u8, header, "\r\n").len == 0) break;
            }
            const body: ?[]const u8 = if (std.mem.eql(u8, path, "/update.json"))
                self.manifest
            else if (std.mem.eql(u8, path, "/download/setup.exe"))
                self.payload
            else
                null;
            if (body != null and body.?.ptr == self.payload.ptr) {
                self.downloads += 1;
                if (self.next_manifest) |next| self.manifest = next;
                self.next_manifest = null;
            }
            var write_buf: [4096]u8 = undefined;
            var writer = stream.writer(io, &write_buf);
            const out = &writer.interface;
            out.print("HTTP/1.1 {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{
                if (body == null) "404 Not Found" else "200 OK",
                if (body) |b| b.len else 0,
            }) catch continue;
            if (body) |b| out.writeAll(b) catch continue;
            out.flush() catch continue;
            if (std.mem.eql(u8, path, "/quit")) return;
        }
    }

    fn job(self: *Harness) !Job {
        const alloc = self.arena.allocator();
        return .{
            .alloc = alloc,
            .io = testing.io,
            .channel = .tip,
            .endpoint = .{
                .manifest_url = try std.mem.concat(alloc, u8, &.{ self.base, "update.json" }),
                .download_prefix = try std.mem.concat(alloc, u8, &.{ self.base, "download/" }),
                .secure = false,
            },
            .current = try .parse("1.0.0"),
            .current_string = "1.0.0",
            .built_at = timestamp(0),
            .exe_dir = try std.fs.path.join(alloc, &.{ self.root, "app" }),
            .download_dir = try std.fs.path.join(alloc, &.{ self.root, "up dates" }),
            .check_file = try std.fs.path.join(alloc, &.{ self.root, "update_check_at" }),
            .uninstall_key = self.key,
            .mutex_name = try std.unicode.utf8ToUtf16LeAllocZ(
                alloc,
                try std.fmt.allocPrint(alloc, "Local\\GhostWinUpdateTest-{d}-{x}", .{ windows.GetCurrentProcessId(), @intFromPtr(self) }),
            ),
        };
    }

    /// Offer `payload` as `version`, with an optional wrong hash or size.
    fn offer(self: *Harness, version: []const u8, options: struct {
        url: ?[]const u8 = null,
        size: ?u64 = null,
        hash_of: ?[]const u8 = null,
    }) !void {
        const alloc = self.arena.allocator();
        var hash: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(options.hash_of orelse self.payload, &hash, .{});
        self.manifest = try std.fmt.allocPrint(
            alloc,
            \\{{"schema":1,"channel":"tip","version":"{s}","assets":{{"installer":{{"url":"{s}","sha256":"{x}","size":{d}}}}}}}
        ,
            .{
                version,
                options.url orelse try std.mem.concat(alloc, u8, &.{ self.base, "download/setup.exe" }),
                &hash,
                options.size orelse self.payload.len,
            },
        );
    }

    /// A program that acts as Setup: it records its arguments, registers the
    /// version if `code` is zero and exits with `code`. Compiled by the C#
    /// compiler that is part of Windows.
    fn compileSetup(self: *Harness, name: []const u8, version: []const u8, code: u8) ![]const u8 {
        const alloc = self.arena.allocator();
        const io = testing.io;
        const root = global.environ().getAlloc(alloc, "SystemRoot") catch return error.SkipZigTest;
        const csc = try std.fs.path.join(alloc, &.{ root, "Microsoft.NET\\Framework64\\v4.0.30319\\csc.exe" });
        std.Io.Dir.cwd().access(io, csc, .{}) catch return error.SkipZigTest;
        const source = try std.fmt.allocPrint(alloc,
            \\using System; using System.IO;
            \\class Setup {{ static int Main(string[] args) {{
            \\  File.WriteAllLines(Path.Combine("..", "arguments.txt"), args);
            \\  int code = {d};
            \\  if (code == 0) Microsoft.Win32.Registry.SetValue(@"HKEY_CURRENT_USER\{s}", "DisplayVersion", "{s}");
            \\  if (File.Exists(@"{s}")) return 99;
            \\  return code;
            \\}} }}
        , .{ code, try std.unicode.utf16LeToUtf8Alloc(alloc, self.key), version, try std.fs.path.join(alloc, &.{ self.root, "update_check_at" }) });
        const source_name = try std.mem.concat(alloc, u8, &.{ name, ".cs" });
        const exe_name = try std.mem.concat(alloc, u8, &.{ name, ".exe" });
        try self.tmp.dir.writeFile(io, .{ .sub_path = source_name, .data = source });
        const result = try std.process.run(alloc, io, .{
            .argv = &.{
                csc,
                "/nologo",
                "/target:winexe",
                try std.mem.concat(alloc, u8, &.{ "/out:", self.root, "\\", exe_name }),
                try std.fs.path.join(alloc, &.{ self.root, source_name }),
            },
        });
        if (result.term != .exited or result.term.exited != 0) {
            std.debug.print("csc: {s}\n", .{result.stdout});
            return error.CompileFailed;
        }
        return try self.tmp.dir.readFileAlloc(io, exe_name, alloc, .limited(1024 * 1024));
    }
};

fn expectEvent(kind: ?Event.Kind, version: []const u8, event: ?Event) !void {
    if (kind == null) return testing.expect(event == null);
    try testing.expect(event != null);
    try testing.expectEqual(kind.?, event.?.kind);
    try testing.expectEqualStrings(version, event.?.version());
}

test "update check answers by install kind and trigger" {
    const h = try Harness.create();
    defer h.destroy();
    const job = try h.job();
    h.payload = "not a program";

    // Nothing newer: only a person who asked hears about it.
    for ([_][]const u8{ "1.0.0", "0.9.0", "1.0.0-tip.4+aaaaaaaaa" }) |version| {
        try h.offer(version, .{});
        try expectEvent(null, "", job.perform(.automatic, true));
        try expectEvent(.up_to_date, "", job.perform(.manual, false));
    }

    try h.offer("1.0.1", .{});
    try expectEvent(.installable, "1.0.1", job.perform(.automatic, false));
    try expectEvent(.installable, "1.0.1", job.perform(.manual, false));

    // Files of an update that was interrupted do not count as installed.
    try h.tmp.dir.createDirPath(testing.io, "app/app-1.0.1");
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "app/app-1.0.1/conpty.dll", .data = "" });
    try expectEvent(.installable, "1.0.1", job.perform(.automatic, false));

    // Updated by another process; this one still runs the old version. The
    // second one is of the other channel and newer than what is offered.
    for ([_][]const u8{ "1.0.1", "1.0.2-tip.3+aaaaaaaaa" }) |version| {
        try h.register("DisplayVersion", version);
        try expectEvent(null, "", job.perform(.automatic, true));
        try expectEvent(.installed, version, job.perform(.manual, false));
        try expectEvent(.installed, version, job.perform(.install, true));
    }
    // Between the check and its turn to install.
    try job.install((try job.fetchManifest()).assets.installer.?, "1.0.1", .install);
    try testing.expectEqual(@as(usize, 0), h.downloads);

    // Neither kind below is ever installed over, whatever the settings.
    try h.register("DisplayVersion", "1.0.0");
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "app/package-manager", .data = "scoop\r\n" });
    const managed = job.perform(.automatic, true);
    try expectEvent(.managed, "1.0.1", managed);
    try testing.expectEqualStrings("scoop", managed.?.manager());
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "app/package-manager", .data = "a b\x00" });
    try testing.expectEqualStrings("your package manager", job.perform(.automatic, true).?.manager());
    try h.tmp.dir.deleteFile(testing.io, "app/package-manager");
    // A copy of an installed directory, or one that another account installed.
    try h.register("InstallLocation", "C:\\Elsewhere\\");
    try expectEvent(.available, "1.0.1", job.perform(.install, true));
    try testing.expectEqual(@as(usize, 0), h.downloads);

    // The wrong channel's manifest, an error page and a missing file.
    h.manifest = try std.mem.replaceOwned(u8, h.arena.allocator(), h.manifest, "\"tip\"", "\"stable\"");
    try expectEvent(null, "", job.perform(.automatic, true));
    try expectEvent(.failed, "", job.perform(.manual, false));
    var missing = job;
    missing.endpoint.manifest_url = try std.mem.concat(h.arena.allocator(), u8, &.{ h.base, "nothing" });
    try expectEvent(.failed, "", missing.perform(.manual, false));
}

test "update check compares a development build with tip by date" {
    const h = try Harness.create();
    defer h.destroy();
    var job = try h.job();
    job.current = try .parse("1.0.2-main+aaaaaaaaa");
    job.built_at = "2026-12-17T06:52:06Z".*;
    try h.offer("1.0.2-tip.6+bbbbbbbbb", .{});
    const template = h.manifest;
    for ([_]struct { []const u8, Event.Kind }{
        .{ "2026-12-17T06:52:05Z", .up_to_date },
        .{ "2026-12-17T06:52:06Z", .up_to_date },
        .{ "2026-12-17T06:52:07Z", .installable },
        .{ "2027-01-01T00:00:00Z", .installable },
    }) |case| {
        h.manifest = try std.mem.replaceOwned(u8, h.arena.allocator(), template, "\"channel\"", try std.fmt.allocPrint(
            h.arena.allocator(),
            "\"published_at\":\"{s}\",\"channel\"",
            .{case[0]},
        ));
        try testing.expectEqual(case[1], job.perform(.manual, false).?.kind);
    }

    // Asked to follow stable, it goes by the version like any other build.
    job.channel = .stable;
    try h.offer("1.0.2", .{});
    h.manifest = try std.mem.replaceOwned(u8, h.arena.allocator(), h.manifest, "\"tip\"", "\"stable\"");
    try testing.expectEqual(Event.Kind.installable, job.perform(.manual, false).?.kind);
}

test "update refuses a download that does not match its manifest" {
    const h = try Harness.create();
    defer h.destroy();
    const job = try h.job();
    h.payload = "not a program";

    try h.offer("1.0.1", .{ .url = "https://example.com/setup.exe" });
    try testing.expectError(error.ForeignDownload, job.install((try job.fetchManifest()).assets.installer.?, "1.0.1", .install));
    for ([_]u64{ 0, max_installer_len + 1 }) |size| {
        try h.offer("1.0.1", .{ .size = size });
        try testing.expectError(error.InvalidSize, job.install((try job.fetchManifest()).assets.installer.?, "1.0.1", .install));
    }
    try testing.expectEqual(@as(usize, 0), h.downloads);

    // A download that ended early can be tried again at the next check.
    try h.offer("1.0.1", .{ .size = h.payload.len + 1 });
    try expectEvent(.failed, "1.0.1", job.perform(.automatic, true));
    try expectEvent(.failed, "1.0.1", job.perform(.automatic, true));
    try testing.expectEqual(@as(usize, 2), h.downloads);

    // A wrong file is left alone by automatic checks, also of later
    // processes. A person can try again.
    for ([_]bool{ true, false }) |wrong_size| {
        h.downloads = 0;
        if (wrong_size)
            try h.offer("1.0.1", .{ .size = h.payload.len - 1 })
        else
            try h.offer("1.0.1", .{ .hash_of = "something else" });
        try expectEvent(.failed, "1.0.1", job.perform(.automatic, true));
        try expectEvent(null, "", (try h.job()).perform(.automatic, true));
        try testing.expectEqual(@as(usize, 1), h.downloads);
        try expectEvent(.failed, "1.0.1", job.perform(.install, false));
        try testing.expectEqual(@as(usize, 2), h.downloads);
    }
    try h.expectNoDownloads();
}

test "update is quiet when a newer build replaces the one it downloads" {
    const h = try Harness.create();
    defer h.destroy();
    const job = try h.job();
    h.payload = try h.compileSetup("setup", "1.0.1-tip.3", 0);

    // Two builds in a row were published: give up until the next check.
    try h.offer("1.0.1-tip.3", .{ .hash_of = "gone too" });
    const third = h.manifest;
    try h.offer("1.0.1-tip.2", .{ .hash_of = "gone" });
    h.next_manifest = third;
    const event = job.perform(.automatic, true);
    try expectEvent(.failed, "1.0.1-tip.3", event);
    try testing.expectEqual(@as(usize, 2), h.downloads);

    // One was published: install that one.
    try h.offer("1.0.1-tip.3", .{});
    h.next_manifest = h.manifest;
    try h.offer("1.0.1-tip.2", .{ .hash_of = "gone" });
    try expectEvent(.installed, "1.0.1-tip.3", job.perform(.automatic, true));

    // The manifest is missing while a build is published.
    try h.register("DisplayVersion", "1.0.0");
    h.next_manifest = "";
    try h.offer("1.0.1-tip.4", .{ .hash_of = "gone" });
    try expectEvent(null, "", job.perform(.automatic, true));
}

test "update downloads and runs the installer once" {
    const h = try Harness.create();
    defer h.destroy();
    const job = try h.job();

    // An installer that fails is not run again and again.
    h.payload = try h.compileSetup("broken", "1.0.1", 5);
    try h.offer("1.0.1", .{});
    try expectEvent(.failed, "1.0.1", job.perform(.automatic, true));
    try expectEvent(null, "", job.perform(.automatic, true));
    try testing.expectEqual(@as(usize, 1), h.downloads);

    h.payload = try h.compileSetup("setup", "1.0.1", 0);
    try h.offer("1.0.1", .{});
    h.downloads = 0;
    {
        // Another GhostWin is installing. Windows ties a mutex to a thread,
        // so it takes one to hold it.
        const Holder = struct {
            fn hold(name: [:0]const u16, held: *std.Io.Event, done: *std.Io.Event) void {
                const mutex = CreateMutexW(null, .TRUE, name.ptr).?;
                held.set(testing.io);
                done.waitUncancelable(testing.io);
                _ = ReleaseMutex(mutex);
                _ = kernel32.CloseHandle(mutex);
            }
        };
        var held: std.Io.Event = .unset;
        var done: std.Io.Event = .unset;
        const thread = try std.Thread.spawn(.{}, Holder.hold, .{ job.mutex_name, &held, &done });
        held.waitUncancelable(testing.io);
        const automatic = job.perform(.automatic, true);
        const clicked = job.perform(.install, true);
        done.set(testing.io);
        thread.join();
        try expectEvent(null, "", automatic);
        try expectEvent(.in_progress, "1.0.1", clicked);
        try testing.expectEqual(@as(usize, 0), h.downloads);
    }
    // A leftover of an update that never finished, and a recent check. The
    // stand-in fails if the check is still on record while it runs.
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "up dates/setup-0000.exe", .data = "" });
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "update_check_at", .data = "1800000000" });
    try expectEvent(.installed, "1.0.1", job.perform(.automatic, true));
    try testing.expectEqual(@as(usize, 1), h.downloads);
    try h.tmp.dir.access(testing.io, "update_check_at", .{});

    const arguments = try h.tmp.dir.readFileAlloc(testing.io, "arguments.txt", h.arena.allocator(), .limited(4096));
    const expected = try std.fmt.allocPrint(
        h.arena.allocator(),
        "/VERYSILENT\r\n/SUPPRESSMSGBOXES\r\n/NORESTART\r\n/DIR={s}\r\n/LOG={s}\\install.log\r\n",
        .{ job.exe_dir, job.download_dir },
    );
    try testing.expectEqualStrings(expected, arguments);

    // This process still runs 1.0.0, and does not install 1.0.1 again.
    try expectEvent(null, "", job.perform(.automatic, true));
    try testing.expectEqual(@as(usize, 1), h.downloads);
    try h.expectNoDownloads();
}
