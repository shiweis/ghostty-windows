# Windows Installer Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Every tip and stable release carries `ghostwin-x64-<version>-setup.exe`, a per-user installer that updates GhostWin without closing a running session.

**Architecture:** `ghostwin.exe` learns to find its console runtime and resources in `app-<its version>\` beside itself, before the portable layout. An Inno Setup script installs that layout and updates it by renaming the old executable aside. `package.ps1` compiles the installer in its `pack` stage from the same staged files as the ZIP, and the two publishing workflows attach it.

**Tech Stack:** Zig 0.17.1, Inno Setup 6.7 (Pascal Script), PowerShell 5.1 and 7, GitHub Actions.

**Spec:** `docs/superpowers/specs/2026-12-14-windows-distribution-design.md`, section 3 and the phase 2 rows of Testing and Files changed.

---

## What the prototype showed

The spec asked for proof that Inno Setup can replace a running executable. On 2026-12-16 a prototype did so on Windows build 26300 with Inno Setup 6.7.1, the version on the `windows-latest` image. The payloads were the published 1.4.1 and tip ZIPs. "Running" meant a suspended `ghostwin.exe`, a suspended `OpenConsole.exe` and a loaded `conpty.dll`.

- Updating while the old version ran exited 0, and the old processes stayed alive. Reinstalling the running version worked too.
- A locked file in the new version directory, a failure after the executable was replaced, and an executable that cannot be renamed each exited 5 and left the old version as it was.
- **The spec's in-use test was wrong.** Windows renames a directory whose executables and DLLs are running, and then lets its other files be deleted. The first prototype destroyed a running version's `share\` this way. What Windows does refuse is deleting a running executable. So old version directories are removed only when every renamed `ghostwin-*.old.exe` could be deleted.
- **An exception in Pascal Script does not fail a silent install.** Setup logs it and carries on. Failures in the tests must come from real locked files.
- **The uninstall log grew by 380 KB with every update**, one record for each of about 1,260 files, and is never trimmed. With `uninsneveruninstall` on the version files it grows by about 10 KB, and the script removes the version directories itself.
- `"%V"` breaks for a drive root: `"C:\"` escapes its closing quote. The folder menu passes `"%V."`, which Windows and Zig's file functions resolve to the same folder.

`ghostwin.iss`, `build-installer.ps1` and `test_installer.ps1` below are the files that ran, under PowerShell 5.1 and 7. Two parts have **not** run: the check that the installed executable uses its own resources, which fails until Task 1 exists, and the `-Live` part. The Zig, `package.ps1` and workflow changes have not been compiled or run either.

## Scope notes

- `GHOSTTY_RESOURCES_DIR` overrides resource detection in release builds, and every GhostWin shell exports it. A new GhostWin started from a shell of an older one would use the old version's directory, which a later update deletes. An installed copy therefore prefers its own version directory over the variable.
- The script is named `ghostwin.iss`, not `ghostty.iss`, to follow the product name.
- The installer is unsigned until phase 3. It does not change the update check (phase 4) or add listings (phase 5).
- Known and accepted: while an old version runs after an update, the taskbar may show it apart from a pinned GhostWin, because its file was renamed.

## Before you start

- Work on a branch named `feat/installer`. Do not commit to `main`.
- Build with `ZIG=/snap/bin/zig`. Wrap every `build.sh`, `build-desktop.sh` and Windows test run in `flock /tmp/claude-1000/ghostty-build.lock <command>`.
- `powershell.exe` is Windows PowerShell 5.1 and `pwsh.exe` is PowerShell 7. Every PowerShell test must pass under both.
- Inno Setup must be available locally. Install the signed 6.7.1 release in portable mode, which registers nothing, and point `GHOSTWIN_ISCC` at it:

  ```bash
  W=$(wslpath "$(powershell.exe -NoProfile -Command '$env:LOCALAPPDATA' | tr -d '\r')")/ghostty-dev
  gh release download is-6_7_1 -R jrsoftware/issrc -p innosetup-6.7.1.exe -D "$W"
  powershell.exe -NoProfile -Command '(Get-AuthenticodeSignature "$env:LOCALAPPDATA\ghostty-dev\innosetup-6.7.1.exe").Status'   # Valid
  powershell.exe -NoProfile -Command 'Start-Process -Wait "$env:LOCALAPPDATA\ghostty-dev\innosetup-6.7.1.exe" -ArgumentList "/VERYSILENT","/CURRENTUSER","/PORTABLE=1","/DIR=$env:LOCALAPPDATA\ghostty-dev\inno-setup"'
  export GHOSTWIN_ISCC="$(wslpath -w "$W/inno-setup/ISCC.exe")" WSLENV="GHOSTWIN_ISCC:${WSLENV:-}"
  ```

- Commit messages are one plain sentence in the imperative, with no trailers.

## File structure

| File                                                                                          | Responsibility                                                     |
| --------------------------------------------------------------------------------------------- | ------------------------------------------------------------------ |
| `src/os/Conpty.zig`                                                                           | Find `conpty.dll` and `OpenConsole.exe` in `app-<version>\` first  |
| `src/os/resourcesdir.zig`                                                                     | Find `share\` in `app-<version>\` first                            |
| `dist/windows/installer/ghostwin.iss` (new)                                                   | What is installed, updated and removed                             |
| `dist/windows/installer/build-installer.ps1` (new)                                            | Find Inno Setup and compile the script                             |
| `test/win32/test_installer.ps1` (new)                                                         | Install, failed update, update while running, reinstall, uninstall |
| `dist/windows/package.ps1`, `test/win32/test_package.ps1`                                     | Build the installer in `pack`; list it in the manifest and hashes  |
| `.github/workflows/windows-ci.yml`, `windows-release.yml`                                     | Test, require and publish the installer                            |
| `dist/windows/release-lib.ps1`, `test/win32/test_release_scripts.ps1`                         | Tip release notes                                                  |
| `README.md`, `DEVELOPMENT.md`, `AGENTS.md`, `ROADMAP.md`, `CHANGELOG.md`, `site/content/*.md` | Documentation                                                      |

`verify-build.ps1` keeps its two layouts. The installer is built from files it has already checked, and `test_installer.ps1` checks the installed layout.

---

### Task 1: Find the console runtime and resources in the version directory

**Files:**

- Modify: `src/os/Conpty.zig`
- Modify: `src/os/resourcesdir.zig`

- [ ] **Step 1: Write the failing tests**

In `src/os/Conpty.zig`, replace both existing tests, since `siblingPath` becomes `directoryLen` and `joinPath`:

```zig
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
```

At the end of `src/os/resourcesdir.zig`:

```zig
test "installed share directory is named after the version" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPathFile(io, ".", &root_buf)];
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;

    try tmp.dir.createDirPath(io, "app-0.0.0-other/share/terminfo");
    try tmp.dir.writeFile(io, .{ .sub_path = "app-0.0.0-other/share/terminfo/ghostty.terminfo", .data = "" });
    try testing.expectEqual(null, try installedShare(&buf, root));

    const own = "app-" ++ build_config.version_string;
    try tmp.dir.createDirPath(io, own ++ "/share/terminfo");
    try tmp.dir.writeFile(io, .{ .sub_path = own ++ "/share/terminfo/ghostty.terminfo", .data = "" });
    const share = (try installedShare(&buf, root)).?;
    try testing.expect(std.mem.endsWith(u8, share, "/" ++ own ++ "/share"));
}
```

- [ ] **Step 2: Run them to see them fail**

```bash
ZIG=/snap/bin/zig flock /tmp/claude-1000/ghostty-build.lock bash dist/windows/build.sh test-build -Dapp-runtime=win32 -Dtarget=x86_64-windows-gnu -Demit-test-exe=true -Dtest-filter="Conpty" -Dtest-filter="installed share"
```

Expected: compile errors naming `directoryLen`, `findRuntimeDir` and `installedShare`.

- [ ] **Step 3: Implement the lookup in `src/os/Conpty.zig`**

Add below the `windows` import:

```zig
const build_config = @import("../build_config.zig");
```

Add above `init`:

```zig
/// Installed copies keep the console runtime in a directory named after the
/// version. An update replaces the executable and leaves a running version's
/// directory alone, so each process keeps the conpty.dll and OpenConsole.exe
/// it started with. The portable layout has both beside the executable.
const version_dir: []const u16 = std.unicode.utf8ToUtf16LeStringLiteral("app-" ++ build_config.version_string ++ "\\");
const dll_name: []const u16 = std.unicode.utf8ToUtf16LeStringLiteral("conpty.dll");
const host_name: []const u16 = std.unicode.utf8ToUtf16LeStringLiteral("OpenConsole.exe");
```

In `init`, replace everything from `var path = try siblingPath` through the last `path = try siblingPath` line with:

```zig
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
```

Replace `siblingPath` with:

```zig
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
```

- [ ] **Step 4: Implement the lookup in `src/os/resourcesdir.zig`**

Add below the `global` import:

```zig
const build_config = @import("../build_config.zig");
```

At the start of `resourcesDir`, before the environment variable is read:

```zig
    // An installed Windows copy has its resources in a directory named after
    // its version. This comes before GHOSTTY_RESOURCES_DIR: every shell we
    // start exports that, so a newer GhostWin started from an older one would
    // use the older one's directory, which the next update removes.
    if (comptime builtin.target.os.tag == .windows) installed: {
        var exe_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const exe = exe_buf[0 .. std.process.executablePath(global.io(), &exe_buf) catch break :installed];
        var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const share = try installedShare(&dir_buf, std.fs.path.dirname(exe) orelse break :installed) orelse break :installed;
        return .{ .app_path = try std.fs.path.join(alloc, &.{ share, "ghostty" }) };
    }

```

Above `maybeDir`:

```zig
/// The share directory of an installed Windows copy whose executable is in
/// `exe_dir`, if there is one for this version.
fn installedShare(buf: []u8, exe_dir: []const u8) !?[]const u8 {
    return maybeDir(
        buf,
        exe_dir,
        "app-" ++ build_config.version_string ++ "/share",
        "terminfo/ghostty.terminfo",
    );
}

```

- [ ] **Step 5: Run the tests**

Repeat the command of step 2, then:

```bash
flock /tmp/claude-1000/ghostty-build.lock powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$(wslpath -w test/win32/run_unit_tests.ps1)" -TestExe "$(wslpath -w zig-out/bin/ghostty-test.exe)"
```

`test-build` installs no console runtime; pass `-RuntimeDir` if the script asks for it. Expected: all selected tests pass, none of the four skipped. If `global.io()` is not usable in the `installedShare` test, use the setup that other tests in `src/os` use for it.

- [ ] **Step 6: Check that other targets still compile**

```bash
ZIG=/snap/bin/zig flock /tmp/claude-1000/ghostty-build.lock bash dist/windows/build.sh test -Dapp-runtime=none -Dtest-filter="installed share"
```

Expected: PASS, with the test skipped.

- [ ] **Step 7: Commit**

```bash
zig fmt --check src/os/Conpty.zig src/os/resourcesdir.zig
git add src/os/Conpty.zig src/os/resourcesdir.zig
git commit -m "Look for the console runtime and resources in a version directory"
```

---

### Task 2: The installer script and its test

**Files:**

- Create: `test/win32/test_installer.ps1`
- Create: `dist/windows/installer/build-installer.ps1`
- Create: `dist/windows/installer/ghostwin.iss`

- [ ] **Step 1: Write the test**

`test/win32/test_installer.ps1`:

```powershell
param(
    [string]$BuildDir = (Join-Path $PSScriptRoot '..\..\zig-out'),
    # Staged portable files to use instead of staging -BuildDir.
    [string]$StageDir = '',
    [string]$Iscc = '',
    # Also update under a real GhostWin window. Needs a desktop and a GPU;
    # sends no input.
    [switch]$Live
)

# Installs, updates and uninstalls a test edition of the installer in a
# temporary directory. It has its own AppId, shortcut name and registry keys,
# so a real GhostWin, the user's PATH and the real folder menu are untouched.
$ErrorActionPreference = 'Stop'
$windowsDir = Join-Path $PSScriptRoot '..\..\dist\windows'
$compile = Join-Path $windowsDir 'installer\build-installer.ps1'
$root = Join-Path ([System.IO.Path]::GetTempPath()) ('ghostwin-installer-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$app = Join-Path $root 'installed app'
$title = 'GhostWin Installer Test'
$guid = '5B0D3F0A-9C39-4B0B-A6E4-3D1C7F2E8A10'
$testKey = 'HKCU:\Software\GhostWinInstallerTest'
$uninstallKey = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\{$guid}_is1"
$startLink = Join-Path ([Environment]::GetFolderPath('Programs')) "$title.lnk"
$desktopLink = Join-Path ([Environment]::GetFolderPath('Desktop')) "$title.lnk"
$define = @{
    AppGuid = $guid; DisplayName = $title
    EnvironmentKey = 'Software\GhostWinInstallerTest\Environment'
    ClassesKey = 'Software\GhostWinInstallerTest\Classes'
}
$oldVersion = '0.0.1-old.1+abc'

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class InstallerTestProcess {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct StartupInfo { public int cb; public string a, b, c; public int x, y, xs, ys, xc, yc, fill, flags; public short show, r; public IntPtr r2, i, o, e; }
    [StructLayout(LayoutKind.Sequential)]
    public struct Info { public IntPtr Process, Thread; public int Pid, Tid; }
    [DllImport("kernel32", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool CreateProcess(string app, StringBuilder cmd, IntPtr pa, IntPtr ta, bool inherit, uint flags, IntPtr env, string dir, ref StartupInfo si, out Info pi);
    [DllImport("kernel32")] static extern bool TerminateProcess(IntPtr h, uint code);
    [DllImport("kernel32")] static extern uint WaitForSingleObject(IntPtr h, uint ms);
    [DllImport("kernel32")] static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern IntPtr LoadLibraryEx(string path, IntPtr file, uint flags);
    [DllImport("kernel32")] public static extern bool FreeLibrary(IntPtr h);
    // A suspended process maps its executable exactly as a running one does
    // and needs no window.
    public static Info StartSuspended(string path) {
        var si = new StartupInfo(); si.cb = Marshal.SizeOf(si); Info pi;
        if (!CreateProcess(path, new StringBuilder("\"" + path + "\""), IntPtr.Zero, IntPtr.Zero, false, 0x08000004, IntPtr.Zero, null, ref si, out pi))
            throw new System.ComponentModel.Win32Exception();
        return pi;
    }
    public static bool IsAlive(Info p) { return WaitForSingleObject(p.Process, 0) == 258; }
    public static void Stop(Info p) { TerminateProcess(p.Process, 0); WaitForSingleObject(p.Process, 5000); CloseHandle(p.Thread); CloseHandle(p.Process); }
}
'@

$held = New-Object System.Collections.ArrayList
$modules = New-Object System.Collections.ArrayList
function Use-Version([string]$Version) {
    # What a running GhostWin of this version holds.
    [void]$held.Add([InstallerTestProcess]::StartSuspended("$app\ghostwin.exe"))
    [void]$held.Add([InstallerTestProcess]::StartSuspended("$app\app-$Version\OpenConsole.exe"))
    $module = [InstallerTestProcess]::LoadLibraryEx("$app\app-$Version\conpty.dll", [IntPtr]::Zero, 0x900)
    if ($module -eq [IntPtr]::Zero) { throw "Could not load conpty.dll of $Version." }
    [void]$modules.Add($module)
}
function Stop-Held {
    foreach ($process in $held) { [InstallerTestProcess]::Stop($process) }
    foreach ($module in $modules) { [void][InstallerTestProcess]::FreeLibrary($module) }
    $held.Clear(); $modules.Clear()
}
function Assert-True($Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
function Assert-Equal($Expected, $Actual, [string]$Message) {
    if ("$Expected" -cne "$Actual") { throw "${Message}: expected '$Expected', got '$Actual'" }
}
function Invoke-Setup([string]$Path, [int]$ExitCode, [string[]]$Extra = @()) {
    $log = Join-Path $root 'setup.log'
    $arguments = @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', "/LOG=`"$log`"") + $Extra
    $process = Start-Process -FilePath $Path -ArgumentList $arguments -PassThru
    $null = $process.Handle
    if (-not $process.WaitForExit(180000)) { $process.Kill(); throw "$Path timed out." }
    if ($process.ExitCode -ne $ExitCode) {
        throw "$(Split-Path -Leaf $Path) exited with $($process.ExitCode), expected ${ExitCode}:`n$(Get-Content -LiteralPath $log -Tail 40 | Out-String)"
    }
}
function Get-Hash([string]$Path) { (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash }
function Get-TestPath { (Get-Item -LiteralPath "$testKey\Environment").GetValue('Path', $null, 'DoNotExpandEnvironmentNames') }
function Get-VersionDirs { (Get-ChildItem -LiteralPath $app -Directory -Filter 'app-*' | Sort-Object Name | ForEach-Object Name) -join ',' }
function Get-OldExecutables { @(Get-ChildItem -LiteralPath $app -Filter 'ghostwin-*.old.exe').Count }
function Get-MenuCommands {
    foreach ($parent in 'Directory', 'Directory\Background', 'Drive') {
        $key = Get-Item -LiteralPath "$testKey\Classes\$parent\shell\GhostWin\command" -ErrorAction SilentlyContinue
        if ($key) { $key.GetValue('') }
    }
}
function Assert-Unchanged([string]$Hash, [string]$What) {
    Assert-Equal $Hash (Get-Hash "$app\ghostwin.exe") "$What replaced the executable"
    Assert-Equal "app-$oldVersion" (Get-VersionDirs) "$What changed the version directories"
    Assert-Equal 0 (Get-OldExecutables) "$What left a renamed executable"
}

try {
    New-Item -ItemType Directory -Path $root | Out-Null
    if (-not $StageDir) {
        & (Join-Path $windowsDir 'package.ps1') -BuildDir $BuildDir -OutDir "$root\package" -WorkDir "$root\work" -Stage stage | Out-Null
        $StageDir = "$root\work\ghostwin"
    }
    $reported = & (Join-Path $StageDir 'ghostwin.exe') --version | Out-String
    $version = [regex]::Match($reported, '(?m)^GhostWin ([^\r\n]+)').Groups[1].Value
    Assert-True $version 'The staged executable reports no version.'

    # The older version is the same build under another name, with a byte
    # added to the executable so that the two can be told apart.
    $oldStage = Join-Path $root 'old-stage'
    Copy-Item -LiteralPath $StageDir -Destination $oldStage -Recurse
    $stream = [System.IO.File]::Open("$oldStage\ghostwin.exe", 'Append')
    try { $stream.WriteByte(0) } finally { $stream.Dispose() }
    $oldHash = Get-Hash "$oldStage\ghostwin.exe"
    $newHash = Get-Hash "$StageDir\ghostwin.exe"

    $common = @{ OutDir = "$root\setup"; Iscc = $Iscc; Required = $true }
    $oldSetup = & $compile @common -SourceDir $oldStage -Version $oldVersion -FileName old -Define $define
    $newSetup = & $compile @common -SourceDir $StageDir -Version $version -FileName new -Define $define
    $lockedSetup = & $compile @common -SourceDir $StageDir -Version $version -FileName locked -Define ($define + @{ TestLockedFile = 1 })

    New-Item -Path "$testKey\Environment" -Force | Out-Null
    New-ItemProperty -LiteralPath "$testKey\Environment" -Name Path -PropertyType String -Value 'C:\Foo;C:\Bar;' | Out-Null

    # First install, with the default options.
    Invoke-Setup $oldSetup 0 @("/DIR=`"$app`"")
    Assert-Equal $oldHash (Get-Hash "$app\ghostwin.exe") 'Installed executable'
    Assert-Equal "app-$oldVersion" (Get-VersionDirs) 'Version directories after the first install'
    foreach ($name in 'conpty.dll', 'OpenConsole.exe', 'LICENSE', 'share\terminfo\ghostty.terminfo', 'share\licenses\conpty\LICENSE.txt') {
        Assert-Equal (Get-Hash "$StageDir\$name") (Get-Hash "$app\app-$oldVersion\$name") "Installed $name"
    }
    Assert-Equal "C:\Foo;C:\Bar;$app" (Get-TestPath) 'PATH after the first install'
    $commands = @(Get-MenuCommands)
    Assert-Equal 3 $commands.Count 'Folder menu entries'
    Assert-Equal "`"$app\ghostwin.exe`" --working-directory=`"%V.`"" $commands[0] 'Folder menu command'
    Assert-True (Test-Path -LiteralPath $startLink) 'No Start menu shortcut.'
    Assert-True (-not (Test-Path -LiteralPath $desktopLink)) 'A desktop shortcut was made without being asked for.'
    Assert-Equal $oldVersion (Get-ItemProperty -LiteralPath $uninstallKey).DisplayVersion 'Version in the uninstall entry'

    Use-Version $oldVersion

    # A failed update leaves the old version as it was.
    New-Item -ItemType Directory -Path "$app\app-$version" | Out-Null
    $lock = [System.IO.File]::Open("$app\app-$version\OpenConsole.exe", 'Create', 'ReadWrite', 'None')
    try { Invoke-Setup $newSetup 5 } finally { $lock.Dispose() }
    Remove-Item -LiteralPath "$app\app-$version" -Recurse -Force -ErrorAction SilentlyContinue
    Assert-Unchanged $oldHash 'A failure while writing the new version'

    New-Item -ItemType Directory -Path "$app\locked" | Out-Null
    $lock = [System.IO.File]::Open("$app\locked\LICENSE", 'Create', 'ReadWrite', 'None')
    try { Invoke-Setup $lockedSetup 5 } finally { $lock.Dispose() }
    Remove-Item -LiteralPath "$app\locked" -Recurse -Force -ErrorAction SilentlyContinue
    Assert-Unchanged $oldHash 'A failure after the executable was replaced'

    $lock = [System.IO.File]::Open("$app\ghostwin.exe", 'Open', 'Read', 'Read')
    try { Invoke-Setup $newSetup 5 } finally { $lock.Dispose() }
    Assert-Unchanged $oldHash 'A failure to rename the executable'

    # Update while the old version runs.
    Invoke-Setup $newSetup 0
    Assert-Equal $newHash (Get-Hash "$app\ghostwin.exe") 'Executable after the update'
    Assert-Equal 1 (Get-OldExecutables) 'Renamed executables while the old version runs'
    Assert-Equal "app-$oldVersion,app-$version" (Get-VersionDirs) 'Version directories while the old version runs'
    Assert-Equal @(Get-ChildItem -LiteralPath $StageDir\share -Recurse -File).Count `
        @(Get-ChildItem -LiteralPath "$app\app-$oldVersion\share" -Recurse -File).Count 'Files of the running version'
    Assert-Equal "C:\Foo;C:\Bar;$app" (Get-TestPath) 'PATH after the update'

    # The installed executable uses its own version directory, even when a
    # shell of another copy passes on that copy's resources.
    $env:GHOSTTY_RESOURCES_DIR = "$app\app-$oldVersion\share\ghostty"
    try { $themes = & "$app\ghostwin.exe" +list-themes --plain --path | Out-String }
    finally { Remove-Item Env:GHOSTTY_RESOURCES_DIR }
    Assert-True ($themes.Replace('/', '\').Contains("app-$version\share\ghostty\themes")) 'The installed executable does not use its own resources.'

    # Reinstall the running version, with options turned off.
    Use-Version $version
    Invoke-Setup $newSetup 0 @('/TASKS=desktopicon')
    Assert-Equal 2 (Get-OldExecutables) 'Renamed executables after a reinstall'
    Assert-Equal 'C:\Foo;C:\Bar' (Get-TestPath) 'PATH after turning it off'
    Assert-Equal 0 @(Get-MenuCommands).Count 'Folder menu entries after turning them off'
    Assert-True (Test-Path -LiteralPath $desktopLink) 'No desktop shortcut.'
    foreach ($process in $held) { Assert-True ([InstallerTestProcess]::IsAlive($process)) 'An installer run ended a running process.' }

    # No uninstall while any version runs.
    Invoke-Setup "$app\unins000.exe" 1
    Assert-Equal $newHash (Get-Hash "$app\ghostwin.exe") 'Executable after a refused uninstall'

    # The next run cleans up, and keeps the options chosen last.
    Stop-Held
    Invoke-Setup $newSetup 0
    Assert-Equal 0 (Get-OldExecutables) 'Renamed executables after the cleanup'
    Assert-Equal "app-$version" (Get-VersionDirs) 'Version directories after the cleanup'
    Assert-Equal 'C:\Foo;C:\Bar' (Get-TestPath) 'PATH option after an update'
    # Every update adds to the uninstall log, so it must not list each file.
    Assert-True ((Get-Item -LiteralPath "$app\unins000.dat").Length -lt 200KB) 'The uninstall log lists the version files.'

    if ($Live) {
        $beat = Join-Path $root 'beat.txt'
        $script = Join-Path $root 'beat.ps1'
        Set-Content -LiteralPath $script "while (`$true) { [IO.File]::WriteAllText('$beat', [DateTime]::UtcNow.Ticks); Start-Sleep -Milliseconds 200 }"
        $terminal = Start-Process -FilePath "$app\ghostwin.exe" -PassThru -ArgumentList @(
            '--config-default-files=false', '-e', 'powershell.exe', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script)
        try {
            $deadline = [DateTime]::UtcNow.AddSeconds(30)
            while (-not (Test-Path -LiteralPath $beat)) {
                Assert-True ([DateTime]::UtcNow -lt $deadline) 'The session did not start.'
                Start-Sleep -Milliseconds 200
            }
            $console = ($terminal.Modules | Where-Object ModuleName -eq 'conpty.dll').FileName
            Assert-Equal "$app\app-$version\conpty.dll" $console 'Console runtime of the installed GhostWin'
            Invoke-Setup $oldSetup 0
            $after = [DateTime]::UtcNow.Ticks
            Start-Sleep -Seconds 2
            Assert-True (-not $terminal.HasExited) 'The update closed GhostWin.'
            Assert-True ([long][System.IO.File]::ReadAllText($beat) -gt $after) 'The session stopped during the update.'
            Assert-True (Test-Path -LiteralPath $console) 'The update removed the running console runtime.'
        } finally {
            if (-not $terminal.HasExited) { $terminal.Kill(); $terminal.WaitForExit() }
        }
    }

    # Uninstall.
    Invoke-Setup "$app\unins000.exe" 0
    $deadline = [DateTime]::UtcNow.AddSeconds(15)
    while ((Test-Path -LiteralPath $app) -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 200 }
    Assert-True (-not (Test-Path -LiteralPath $app)) 'The uninstaller left files behind.'
    Assert-Equal 'C:\Foo;C:\Bar' (Get-TestPath) 'PATH after the uninstall'
    Assert-True (-not (Test-Path -LiteralPath $startLink) -and -not (Test-Path -LiteralPath $desktopLink)) 'The uninstaller left a shortcut.'
    Assert-True (-not (Test-Path -LiteralPath $uninstallKey)) 'The uninstaller left its registry entry.'
    Write-Output "PASS: installer $version"
} finally {
    Stop-Held
    if (Test-Path -LiteralPath "$app\unins000.exe") {
        Start-Process -FilePath "$app\unins000.exe" -ArgumentList '/VERYSILENT', '/SUPPRESSMSGBOXES' -Wait
    }
    Remove-Item -LiteralPath $testKey -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
```

- [ ] **Step 2: Build the application and run the test to see it fail**

```bash
ZIG=/snap/bin/zig flock /tmp/claude-1000/ghostty-build.lock bash dist/windows/build.sh -Dapp-runtime=win32 -Dtarget=x86_64-windows-gnu -Doptimize=fast
flock /tmp/claude-1000/ghostty-build.lock powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$(wslpath -w test/win32/test_installer.ps1)"
```

Expected: FAIL, `build-installer.ps1` is not recognized. If staging refuses to run without `-Commit`, check that Task 3's `package.ps1` still only asks for it in the `manifest` stage.

- [ ] **Step 3: Write the build helper**

`dist/windows/installer/build-installer.ps1`:

```powershell
<#
.SYNOPSIS
Compiles ghostwin.iss with Inno Setup.

.DESCRIPTION
Looks for ISCC.exe in -Iscc, then GHOSTWIN_ISCC, then Inno Setup's usual
directories. Prints the path of the installer, or nothing when Inno Setup is
not installed and -Required is not given.
#>
param(
    # The staged portable files.
    [Parameter(Mandatory = $true)][string]$SourceDir,
    [Parameter(Mandatory = $true)][string]$Version,
    # A local Windows directory.
    [Parameter(Mandatory = $true)][string]$OutDir,
    [Parameter(Mandatory = $true)][string]$FileName,
    [string]$Iscc = '',
    [switch]$Required,
    # Extra preprocessor defines, for tests.
    [hashtable]$Define = @{}
)

$ErrorActionPreference = 'Stop'
$candidates = if ($Iscc) { @($Iscc) } elseif ($env:GHOSTWIN_ISCC) { @($env:GHOSTWIN_ISCC) } else {
    foreach ($base in ${env:ProgramFiles(x86)}, $env:ProgramFiles, "$env:LOCALAPPDATA\Programs") {
        if ($base) { Join-Path $base 'Inno Setup 6\ISCC.exe' }
    }
}
$compiler = $candidates | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
if (-not $compiler) {
    if ($Required -or $Iscc -or $env:GHOSTWIN_ISCC) { throw "Inno Setup was not found in: $($candidates -join '; ')" }
    return
}
$match = [regex]::Match($Version, '^(\d+)\.(\d+)\.(\d+)(?:[-+][0-9A-Za-z.+-]+)?$')
if (-not $match.Success) { throw "Invalid version: $Version" }
$numeric = '{0}.{1}.{2}.0' -f $match.Groups[1].Value, $match.Groups[2].Value, $match.Groups[3].Value

# The checkout may be a WSL path. Compile from a local directory.
$work = Join-Path ([System.IO.Path]::GetTempPath()) ('ghostwin-iscc-' + [guid]::NewGuid().ToString('N'))
try {
    New-Item -ItemType Directory -Path $work | Out-Null
    New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'ghostwin.iss'), (Join-Path $PSScriptRoot '..\ghostty.ico') -Destination $work
    $arguments = @(
        "/O$((Get-Item -LiteralPath $OutDir).FullName)", "/F$FileName",
        "/DAppVersion=$Version", "/DNumericVersion=$numeric",
        "/DSourceDir=$((Get-Item -LiteralPath $SourceDir).FullName)", "/DIconFile=$work\ghostty.ico"
    )
    foreach ($name in $Define.Keys) { $arguments += "/D$name=$($Define[$name])" }
    $log = & $compiler @arguments (Join-Path $work 'ghostwin.iss') 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "Inno Setup failed (exit $LASTEXITCODE): $log" }
    # ISCC.exe has no version resource; it prints the version.
    $engine = [regex]::Match($log, 'Compiler engine version: ([^\r\n]+)').Groups[1].Value
    Write-Host "Compiled $FileName.exe with $engine"
    Join-Path (Get-Item -LiteralPath $OutDir).FullName "$FileName.exe"
} finally {
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}
```

- [ ] **Step 4: Write the installer script**

`dist/windows/installer/ghostwin.iss`. The `AppGuid` is the product's permanent identity: copy it exactly.

```ini
; The per-user GhostWin installer, compiled by dist/windows/package.ps1.
;
; Installed layout:
;   ghostwin.exe       the stable path for shortcuts, PATH and taskbar pins
;   app-<version>\     conpty.dll, OpenConsole.exe, share\ and LICENSE
;
; Windows cannot overwrite a running executable but can rename it. Setup
; writes the new app-<version>\ first, renames the old ghostwin.exe aside and
; then writes the new one, so an update never closes a terminal session.
;
; build-installer.ps1 passes the required defines: AppVersion (full),
; NumericVersion (X.Y.Z.0), SourceDir (the staged portable files) and IconFile.
; The optional ones let tests install beside a real GhostWin without touching
; its registration.

#ifndef AppVersion
  #error AppVersion is not defined
#endif
#ifndef NumericVersion
  #error NumericVersion is not defined
#endif
#ifndef SourceDir
  #error SourceDir is not defined
#endif
; Never change this: updates, winget and the uninstall entry find the
; installation by it.
#ifndef AppGuid
  #define AppGuid "5AE9D390-71CC-4D51-9D5B-29D1AE546650"
#endif
#ifndef DisplayName
  #define DisplayName "GhostWin"
#endif
#ifndef EnvironmentKey
  #define EnvironmentKey "Environment"
#endif
#ifndef ClassesKey
  #define ClassesKey "Software\Classes"
#endif

[Setup]
AppId={{{#AppGuid}}
AppName={#DisplayName}
AppVersion={#AppVersion}
AppVerName={#DisplayName} {#AppVersion}
AppPublisher=GhostWin
AppPublisherURL=https://ghostwin.dev
AppSupportURL=https://github.com/shiweis/ghostwin/issues
AppUpdatesURL=https://github.com/shiweis/ghostwin/releases
VersionInfoVersion={#NumericVersion}
VersionInfoProductTextVersion={#AppVersion}
DefaultDirName={localappdata}\Programs\{#DisplayName}
DisableDirPage=yes
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0.17763
; With the default, a silent run closes every application that has one of its
; files open, which would end terminal sessions.
CloseApplications=no
RestartApplications=no
SetupMutex=GhostWinSetup-{#AppGuid}
ChangesEnvironment=yes
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern dynamic
SetupIconFile={#IconFile}
UninstallDisplayIcon={app}\ghostwin.exe

[Tasks]
Name: addtopath; Description: "Add GhostWin to PATH"
Name: contextmenu; Description: "Add ""Open GhostWin here"" to the folder menu in File Explorer"
Name: desktopicon; Description: "Create a desktop shortcut"; Flags: unchecked

; Order matters: the executable comes last, once everything it needs is there.
; replacesameversion leaves an identical file alone, so that reinstalling the
; running version does not try to replace its loaded console runtime.
[Files]
Source: "{#SourceDir}\conpty.dll"; DestDir: "{app}\app-{#AppVersion}"; Flags: replacesameversion uninsneveruninstall; BeforeInstall: NoteVersionDir
Source: "{#SourceDir}\OpenConsole.exe"; DestDir: "{app}\app-{#AppVersion}"; Flags: replacesameversion uninsneveruninstall
Source: "{#SourceDir}\LICENSE"; DestDir: "{app}\app-{#AppVersion}"; Flags: ignoreversion uninsneveruninstall
Source: "{#SourceDir}\share\*"; DestDir: "{app}\app-{#AppVersion}\share"; Flags: ignoreversion recursesubdirs uninsneveruninstall
Source: "{#SourceDir}\ghostwin.exe"; DestDir: "{app}"; Flags: ignoreversion; BeforeInstall: MoveOldExecutable
; Lets the test make an update fail after the executable was replaced.
#ifdef TestLockedFile
Source: "{#SourceDir}\LICENSE"; DestDir: "{app}\locked"; Flags: ignoreversion
#endif

[Icons]
Name: "{autoprograms}\{#DisplayName}"; Filename: "{app}\ghostwin.exe"; WorkingDir: "{%USERPROFILE}"
Name: "{autodesktop}\{#DisplayName}"; Filename: "{app}\ghostwin.exe"; WorkingDir: "{%USERPROFILE}"; Tasks: desktopicon

; "%V." instead of "%V": for a drive root %V ends in a backslash, which would
; escape the closing quote. Windows ignores the trailing dot.
[Registry]
#define MenuEntry(str Parent) \
  'Root: HKCU; Subkey: "' + ClassesKey + '\' + Parent + '\shell\GhostWin"; ValueType: string; ValueData: "Open GhostWin here"; Flags: uninsdeletekey; Tasks: contextmenu' + NewLine + \
  'Root: HKCU; Subkey: "' + ClassesKey + '\' + Parent + '\shell\GhostWin"; ValueType: string; ValueName: "Icon"; ValueData: "{app}\ghostwin.exe"; Tasks: contextmenu' + NewLine + \
  'Root: HKCU; Subkey: "' + ClassesKey + '\' + Parent + '\shell\GhostWin\command"; ValueType: string; ValueData: """{app}\ghostwin.exe"" --working-directory=""%V."""; Tasks: contextmenu' + NewLine + \
  'Root: HKCU; Subkey: "' + ClassesKey + '\' + Parent + '\shell\GhostWin"; Flags: deletekey dontcreatekey; Tasks: not contextmenu'
#emit MenuEntry("Directory")
#emit MenuEntry("Directory\Background")
#emit MenuEntry("Drive")

[Run]
Filename: "{app}\ghostwin.exe"; WorkingDir: "{%USERPROFILE}"; Description: "Start GhostWin"; Flags: nowait postinstall skipifsilent

[Code]
var
  MovedTo: String;
  Installed: Boolean;
  CreatedVersionDir: Boolean;

{ Runs before the first file is written. Setup's own rollback skips files that
  are marked uninsneveruninstall, so DeinitializeSetup removes a new version
  directory itself; one that was already there must stay. }
procedure NoteVersionDir;
begin
  if not FileExists(ExpandConstant('{app}\app-{#AppVersion}\share\terminfo\ghostty.terminfo')) then
    CreatedVersionDir := True;
end;

procedure MoveOldExecutable;
var
  Current, Target: String;
  N: Integer;
begin
  Current := ExpandConstant('{app}\ghostwin.exe');
  if not FileExists(Current) then
    exit;
  N := 0;
  repeat
    N := N + 1;
    Target := ExpandConstant('{app}\ghostwin-') + IntToStr(N) + '.old.exe';
  until not FileExists(Target);
  if RenameFile(Current, Target) then begin
    MovedTo := Target;
    Log('Moved the old executable to ' + Target);
  end else
    { Setup then tries to replace the file itself and reports the failure. }
    Log('Could not rename the old executable');
end;

{ Deletes renamed executables. Windows refuses to delete one that is running,
  so False means an older GhostWin is still open. }
function DeleteOldExecutables: Boolean;
var
  Find: TFindRec;
  Dir: String;
begin
  Result := True;
  Dir := ExpandConstant('{app}\');
  if FindFirst(Dir + 'ghostwin-*.old.exe', Find) then
    try
      repeat
        if not DeleteFile(Dir + Find.Name) then begin
          Log('Still running: ' + Find.Name);
          Result := False;
        end;
      until not FindNext(Find);
    finally
      FindClose(Find);
    end;
end;

{ Removes every app-* directory except Keep. Only call this when no older
  GhostWin runs: a directory can be renamed and its files deleted while a
  process still needs them. }
procedure DeleteVersionDirs(const Keep: String);
var
  Find: TFindRec;
  Dir: String;
begin
  Dir := ExpandConstant('{app}\');
  if FindFirst(Dir + 'app-*', Find) then
    try
      repeat
        if (Find.Attributes and FILE_ATTRIBUTE_DIRECTORY <> 0) and
           (CompareText(Find.Name, Keep) <> 0) then begin
          if DelTree(Dir + Find.Name, True, True, True) then
            Log('Removed ' + Find.Name)
          else
            Log('Could not remove all of ' + Find.Name);
        end;
      until not FindNext(Find);
    finally
      FindClose(Find);
    end;
end;

{ Adds the install directory to the user's PATH once, or removes it. }
procedure UpdatePath(const Add: Boolean);
var
  Old, New, App: String;
  Parts: TArrayOfString;
  I: Integer;
begin
  App := ExpandConstant('{app}');
  if not RegQueryStringValue(HKEY_CURRENT_USER, '{#EnvironmentKey}', 'Path', Old) then
    Old := '';
  New := '';
  Parts := StringSplit(Old, [';'], stExcludeEmpty);
  for I := 0 to GetArrayLength(Parts) - 1 do
    if CompareText(RemoveBackslashUnlessRoot(Parts[I]), App) <> 0 then
      New := New + Parts[I] + ';'
    else if Add then
      exit;
  if Add then
    New := New + App
  else if Pos(';' + Lowercase(App), ';' + Lowercase(Old)) = 0 then
    exit
  else if New <> '' then
    Delete(New, Length(New), 1);
  if not RegWriteExpandStringValue(HKEY_CURRENT_USER, '{#EnvironmentKey}', 'Path', New) then
    Log('Could not update PATH');
end;

procedure CurStepChanged(CurStep: TSetupStep);
begin
  if CurStep <> ssPostInstall then
    exit;
  Installed := True;
  UpdatePath(WizardIsTaskSelected('addtopath'));
  if DeleteOldExecutables then
    DeleteVersionDirs('app-{#AppVersion}');
end;

{ Runs after any rollback. A failed update must leave the old version usable. }
procedure DeinitializeSetup;
var
  Current: String;
begin
  if Installed then
    exit;
  if CreatedVersionDir then
    DelTree(ExpandConstant('{app}\app-{#AppVersion}'), True, True, True);
  if MovedTo = '' then
    exit;
  Current := ExpandConstant('{app}\ghostwin.exe');
  if FileExists(Current) then
    DeleteFile(Current);
  if RenameFile(MovedTo, Current) then
    Log('Put the old executable back')
  else
    Log('Could not put the old executable back');
end;

{ Windows refuses to open a running executable for writing. }
function IsRunning(const Path: String): Boolean;
var
  Attempt: Integer;
  Stream: TFileStream;
begin
  Result := False;
  for Attempt := 1 to 5 do begin
    try
      Stream := TFileStream.Create(Path, fmOpenReadWrite or fmShareDenyNone);
      Stream.Free;
      Result := False;
      exit;
    except
      Result := True;
      Sleep(200);
    end;
  end;
end;

function InitializeUninstall: Boolean;
var
  Find: TFindRec;
  Dir: String;
begin
  Result := True;
  Dir := ExpandConstant('{app}\');
  if FindFirst(Dir + 'ghostwin*.exe', Find) then
    try
      repeat
        if IsRunning(Dir + Find.Name) then begin
          Log('Running: ' + Find.Name);
          Result := False;
        end;
      until not FindNext(Find);
    finally
      FindClose(Find);
    end;
  if not Result then
    SuppressibleMsgBox('GhostWin is running. Close all of its windows, then uninstall it again.',
      mbError, MB_OK, IDOK);
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
begin
  if CurUninstallStep <> usUninstall then
    exit;
  UpdatePath(False);
  if DeleteOldExecutables then
    DeleteVersionDirs('');
end;
```

- [ ] **Step 5: Run the test under both engines, and once with a real window**

```bash
for engine in powershell.exe pwsh.exe; do
  flock /tmp/claude-1000/ghostty-build.lock $engine -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$(wslpath -w test/win32/test_installer.ps1)"
done
flock /tmp/claude-1000/ghostty-build.lock powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$(wslpath -w test/win32/test_installer.ps1)" -Live
```

Expected: `PASS: installer <version>` three times, about a minute each. `-Live` opens one GhostWin window for a few seconds and sends no input.

- [ ] **Step 6: Look at the installer's pages**

Compile a test edition (with the `$define` values of the test) and run it without `/VERYSILENT`. Check the three options and their defaults, the icon, and the light and dark appearance. Cancel before installing.

- [ ] **Step 7: Refresh the development shortcut and commit**

```bash
ZIG=/snap/bin/zig flock /tmp/claude-1000/ghostty-build.lock bash dist/windows/build-desktop.sh
git add dist/windows/installer test/win32/test_installer.ps1
git commit -m "Add a per-user installer that updates without closing sessions"
```

---

### Task 3: Package the installer

**Files:**

- Modify: `dist/windows/package.ps1`
- Modify: `test/win32/test_package.ps1`

- [ ] **Step 1: Change the test first**

In `test/win32/test_package.ps1`, add a parameter so that CI can insist on the installer:

```powershell
param(
    [string]$BuildDir = (Join-Path $PSScriptRoot '..\..\zig-out'),
    # Fail when Inno Setup is missing instead of checking the ZIP alone.
    [switch]$RequireInstaller
)
```

Pass `-RequireInstaller:$RequireInstaller` to the first `& $package` call. Replace the two lines from `if ($manifest.assets.PSObject.Properties.Name -contains 'installer')` to the `SHA256SUMS.txt` check with:

```powershell
    $setupPath = Join-Path $out 'ghostwin-x64-tip-setup.exe'
    $hasInstaller = Test-Path -LiteralPath $setupPath -PathType Leaf
    if ($RequireInstaller -and -not $hasInstaller) { throw 'No installer was packaged.' }
    $expectedSums = "$zipHash  ghostwin-x64-tip.zip`n"
    if ($hasInstaller) {
        $setupHash = (Get-FileHash -LiteralPath $setupPath -Algorithm SHA256).Hash.ToLowerInvariant()
        $expectedSums += "$setupHash  ghostwin-x64-tip-setup.exe`n"
        if ($manifest.assets.installer.url -cne "$releases/download/$tag/ghostwin-x64-tip-setup.exe" -or
            $manifest.assets.installer.sha256 -cne $setupHash -or
            $manifest.assets.installer.size -ne (Get-Item -LiteralPath $setupPath).Length) {
            throw 'update.json does not describe the installer.'
        }
        $product = (Get-Item -LiteralPath $setupPath).VersionInfo.ProductVersion.Trim()
        if ($product -cne $version) { throw "The installer's version is '$product', expected $version." }
    } elseif ($manifest.assets.PSObject.Properties.Name -contains 'installer') {
        throw 'update.json lists an installer that was not built.'
    }
    $sums = [System.IO.File]::ReadAllText((Join-Path $out 'SHA256SUMS.txt'))
    if ($sums -cne $expectedSums) { throw 'SHA256SUMS.txt does not match the files.' }
```

After the `staged-out` manifest checks, add:

```powershell
    # An installer left by an earlier run must not be listed as this one's.
    $stale = Join-Path $stagedOut "ghostwin-x64-$version-setup.exe"
    [System.IO.File]::WriteAllText($stale, 'stale')
    & $package -OutDir $stagedOut -WorkDir $work -Stage pack -Commit $commit | Out-Null
    if ((Test-Path -LiteralPath $stale) -and (Get-Item -LiteralPath $stale).Length -lt 1MB) { throw 'pack kept a stale installer.' }
```

- [ ] **Step 2: Run it to see it fail**

```bash
powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$(wslpath -w test/win32/test_package.ps1)" -RequireInstaller
```

Expected: FAIL, `package.ps1` has no parameter `RequireInstaller`.

- [ ] **Step 3: Implement**

In `package.ps1`, add to the parameters:

```powershell
    # Fail when Inno Setup is not installed. Without it, `pack` then writes
    # only the ZIP.
    [switch]$RequireInstaller
```

At the end of `Invoke-Pack`:

```powershell
    $setupPath = Join-Path $OutDir "$setupName.exe"
    if (Test-Path -LiteralPath $setupPath) { Remove-Item -LiteralPath $setupPath -Force }
    $setup = & (Join-Path $PSScriptRoot 'installer\build-installer.ps1') -SourceDir $stageDir -Version $version `
        -OutDir (Join-Path $WorkDir 'setup') -FileName $setupName -Required:$RequireInstaller
    if ($setup) { Copy-Item -LiteralPath $setup -Destination $setupPath }
    else { Write-Warning 'Inno Setup was not found; only the ZIP was packaged.' }
```

In `Invoke-Manifest`, replace the code from `$zip = Get-Item` through the end of the function with:

```powershell
    $assets = [ordered]@{}
    $sums = ''
    foreach ($entry in @('zip', $zipName), @('installer', "$setupName.exe")) {
        $path = Join-Path $OutDir $entry[1]
        if ($entry[0] -eq 'installer' -and -not (Test-Path -LiteralPath $path)) { continue }
        $file = Get-Item -LiteralPath $path
        $hash = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
        $assets[$entry[0]] = [ordered]@{ url = "$releases/download/$releaseTag/$($entry[1])"; sha256 = $hash; size = $file.Length }
        # Two spaces: the format `sha256sum --check` reads.
        $sums += "$hash  $($entry[1])`n"
    }
    $manifest = [ordered]@{
        schema       = 1
        channel      = $channel
        version      = $version
        commit       = $Commit
        published_at = $published
        notes_url    = "$releases/tag/$releaseTag"
        assets       = $assets
    }
    [System.IO.File]::WriteAllText((Join-Path $OutDir 'update.json'), (($manifest | ConvertTo-Json -Depth 5) + "`n"), $utf8)
    [System.IO.File]::WriteAllText((Join-Path $OutDir 'SHA256SUMS.txt'), $sums, $utf8)
```

Replace the `$zipName` line near the end with:

```powershell
        $baseName = 'ghostwin-x64-{0}' -f $(if ($AssetVersion) { $AssetVersion } else { $version })
        $zipName = "$baseName.zip"
        $setupName = "$baseName-setup"
```

Update the `.DESCRIPTION`: `pack` writes the ZIP and `ghostwin-x64-<AssetVersion>-setup.exe`.

- [ ] **Step 4: Run the tests**

Run `test_package.ps1 -RequireInstaller` under both engines; then once with `GHOSTWIN_ISCC` unset and without the switch, which must pass with a ZIP alone. Run `python3 test/win32/test_package.py`.

- [ ] **Step 5: Commit**

```bash
git add dist/windows/package.ps1 test/win32/test_package.ps1
git commit -m "Package the installer beside the ZIP"
```

---

### Task 4: Test and publish the installer in CI

**Files:**

- Modify: `.github/workflows/windows-ci.yml` (`release` and `publish-tip` jobs)
- Modify: `.github/workflows/windows-release.yml` ("Check package")
- Modify: `dist/windows/release-lib.ps1`, `test/win32/test_release_scripts.ps1`

- [ ] **Step 1: Change the expected tip notes in `test_release_scripts.ps1`**

```powershell
    'Run `ghostwin-x64-tip-setup.exe` to install, or extract `ghostwin-x64-tip.zip` and run `ghostwin.exe`.',
```

Run the test: it fails on "tip release notes without changelog text". Make the same change in `New-TipReleaseNotes`, and run it again under both engines.

- [ ] **Step 2: Require and test the installer in the `release` job**

Pass `-RequireInstaller` to `test_package.ps1` and to `package.ps1`. After "Verify portable payload", add:

```yaml
# Compiles with the Inno Setup of the runner image.
- name: Test the installer (5.1 and 7)
  shell: pwsh
  run: |
    foreach ($engine in @("powershell.exe", "pwsh.exe")) {
      & $engine -NoProfile -NonInteractive -ExecutionPolicy Bypass -File test/win32/test_installer.ps1
      if ($LASTEXITCODE -ne 0) {
        throw "Installer test failed under $engine"
      }
    }
```

After "Package", add a check of the file that will be published. The test above uses a test edition with its own identity:

```yaml
# The published installer, with its real identity. Only safe on a
# disposable machine: it changes the user's PATH and folder menu.
- name: Install and remove the packaged installer
  shell: pwsh
  run: |
    $setup = (Get-Item package\*-setup.exe).FullName
    $app = "$env:LOCALAPPDATA\Programs\GhostWin"
    $silent = '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART'
    $install = Start-Process $setup -ArgumentList $silent -Wait -PassThru
    if ($install.ExitCode -ne 0) { throw "Setup exited with $($install.ExitCode)" }
    $expected = (Get-Content package\update.json -Raw | ConvertFrom-Json).version
    $about = & "$app\ghostwin.exe" --version | Out-String
    if (-not $about.StartsWith("GhostWin $expected")) { throw "Installed: $about" }
    if (-not (Test-Path "$app\app-$expected\conpty.dll")) { throw 'No version directory.' }
    $path = [Environment]::GetEnvironmentVariable('Path', 'User')
    if ($path -split ';' -notcontains $app) { throw 'Not on PATH.' }
    if (-not (Test-Path 'HKCU:\Software\Classes\Directory\shell\GhostWin\command')) { throw 'No folder menu.' }
    $remove = Start-Process "$app\unins000.exe" -ArgumentList $silent -Wait -PassThru
    if ($remove.ExitCode -ne 0) { throw "The uninstaller exited with $($remove.ExitCode)" }
    for ($i = 0; (Test-Path $app) -and $i -lt 50; $i++) { Start-Sleep -Milliseconds 200 }
    if (Test-Path $app) { throw 'The uninstaller left files behind.' }
    $path = [Environment]::GetEnvironmentVariable('Path', 'User')
    if ("$path" -split ';' -contains $app) { throw 'Still on PATH.' }
```

- [ ] **Step 3: Publish it**

In `publish-tip`, upload both packages:

```powershell
          $packages = @((Get-Item package/*.zip, package/*-setup.exe).FullName)
          if ($packages.Count -ne 2) { throw "Expected a ZIP and an installer, found: $packages" }
          Invoke-Gh release upload tip $packages[0] $packages[1] package/SHA256SUMS.txt --clobber
```

Put the first two lines before the tag is moved, so that an incomplete package changes nothing.

In `windows-release.yml`, replace the ZIP check in "Check package":

```powershell
          foreach ($name in "ghostwin-x64-$version.zip", "ghostwin-x64-$version-setup.exe") {
            if (-not (Test-Path "package/$name")) { throw "The package has no $name" }
          }
```

"Create release" already uploads every file in `package`, and both attest steps already cover `package/*`.

- [ ] **Step 4: Commit**

```bash
git add .github/workflows dist/windows/release-lib.ps1 test/win32/test_release_scripts.ps1
git commit -m "Test and publish the installer in CI"
```

---

### Task 5: Documentation

Stable 1.4.1 has no installer and the next stable release will. Word everything so that it is true before and after that release: "releases after 1.4.1".

- [ ] **Step 1: `README.md`**

Replace the numbered list under "Download and install" with:

```markdown
**Installer** (releases after 1.4.1, and tip builds): download
`ghostwin-x64-<version>-setup.exe` from the
[latest release](https://github.com/shiweis/ghostwin/releases/latest) and run
it. It installs for your user only and needs no administrator rights. It adds a
Start menu entry and, unless you turn them off, a `PATH` entry and "Open
GhostWin here" in the folder menu of File Explorer. Running a newer installer
updates GhostWin without closing open sessions; they keep the old version until
you close them.

**Portable ZIP:** download `ghostwin-x64-<version>.zip`, extract it to any
folder and run `ghostwin.exe`. Keep `ghostwin.exe`, `conpty.dll`,
`OpenConsole.exe` and the `share\` folder together.

The files are not code-signed yet, so Windows may show a SmartScreen warning.
Choose "More info", then "Run anyway", or check the file first with
`gh attestation verify <file> -R shiweis/ghostwin`.
```

Add `ghostwin-x64-tip-setup.exe` to the tip paragraph. Correct every sentence that calls the ZIP the only distribution: `grep -n -i 'portable\|installer' README.md`.

- [ ] **Step 2: The site**

Make the same changes in `site/content/download.md` (intro, Install, What is in the ZIP, Updates, Remove, Installers and package managers), `site/content/faq.md` ("How do I install it?", "Can I install it with winget, Scoop or an MSI?", updates) and `site/content/index.md`. To remove an installed copy: Settings, Apps, GhostWin. Then run `npm run build` and `npm run check` in `site/`.

- [ ] **Step 3: Developer documentation**

- `DEVELOPMENT.md`: under "Portable packaging", say that `package.ps1` also writes the installer when Inno Setup 6 is installed or `GHOSTWIN_ISCC` names `ISCC.exe`; describe the installed layout, the update order and `test_installer.ps1` with `-Live`; add the installer to the release contents.
- `AGENTS.md`: in "Windows Resources and Packaging", add that the `AppGuid` in `ghostwin.iss` never changes, and that version directories may be removed only once every `ghostwin-*.old.exe` could be deleted, because Windows lets a running version's directory be renamed and emptied.
- `ROADMAP.md`: mark phase 2 done.

- [ ] **Step 4: `CHANGELOG.md`**, under `## Unreleased`:

```markdown
### Installer

- Install GhostWin with `ghostwin-x64-<version>-setup.exe`. It installs for
  the current user without administrator rights, and adds a Start menu entry,
  a `PATH` entry and "Open GhostWin here" in the folder menu. The portable ZIP
  stays available.
- Running a newer installer updates GhostWin without closing open sessions.
```

- [ ] **Step 5: Format and commit**

```bash
prettier --check README.md DEVELOPMENT.md AGENTS.md ROADMAP.md CHANGELOG.md docs/superpowers
git add -A README.md DEVELOPMENT.md AGENTS.md ROADMAP.md CHANGELOG.md docs/superpowers site
git commit -m "Document the installer"
```

---

### Task 6: Verify the whole

- [ ] Run the full Windows unit tests, `test_package.ps1`, `test_installer.ps1` and `test_release_scripts.ps1` once more on the final commit.
- [ ] Open a pull request. Its CI builds a `dev` package with an installer. Download that artifact and check `update.json` and `SHA256SUMS.txt` against the files.
- [ ] After the merge, check the first tip with an installer: both files, the hashes and the attestation. Install it on a real desktop, open a folder and a drive root (`C:\`) with "Open GhostWin here", and install the next tip while a session runs.
- [ ] Check the time of the CI `release` job. The installer tests add about three minutes.

---

## Changes during execution

- **Task 1:** `src/os/main.zig` now names `resourcesdir.zig` in its test block. Without that its test was never compiled.
- **Task 2:** the `-Live` session runs with `--shell-integration=none`. The PowerShell integration puts its own `-Command` before the arguments of a configured `powershell.exe -File <script>`, so the script never ran. That bug is older than the installer and has its own issue.
- **Task 3:** `.gitignore` covers a locally built `*-setup.exe`.
- **After review:** the listings above are no longer the final files.
  - Choosing "Skip this file" for the executable counted as success, and the cleanup then removed the version still in use. The script now compares the installed executable with the packaged one, keeps the old version and its entry in Windows Settings if they differ, and exits 5. A second review found that the first fix restored the old executable and then deleted it; the test now covers that with nothing running, because Windows hides the mistake while the old version runs.
  - The cleanup removes only `app-*` directories that hold a console runtime or our resources, because `/DIR` can name any directory.
  - Shortcuts, `PATH` and the folder menu are written in `ssPostInstall`, after Setup can no longer roll back. Setup's rollback would delete the old version's entries.
  - The uninstaller checks for a running GhostWin again after its confirmation, and for a running installer.
  - Known limit: if Setup fails while it writes its own uninstall data, the entry in Windows Settings is lost until the installer runs again.
