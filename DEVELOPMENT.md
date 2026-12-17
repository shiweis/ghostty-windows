# Developing GhostWin

How to build, test, package and maintain the native Windows port of
[Ghostty](https://github.com/ghostty-org/ghostty). For installing and using
the terminal, see the [README](README.md).

- [Naming](#naming)
- [Building](#building)
- [Architecture](#architecture)
- [Testing](#testing)
- [Syncing with upstream](#syncing-with-upstream)

## Naming

The application is distributed as GhostWin. The Ghostty name and icon belong
to the Ghostty project, so nothing a person reads as this application's own
name may say Ghostty: the executable, window and dialog titles, package and
release names, shortcuts and the documentation's name for the project.
Describing the project as a Windows port of Ghostty is fine.

The terminal itself is upstream's and keeps upstream's identifiers, because
programs and existing setups depend on them and because changing them would
make every upstream merge harder:

- `TERM=xterm-ghostty`, `TERM_PROGRAM=ghostty` and the `GHOSTTY_*`
  environment variables
- the configuration directory `%LOCALAPPDATA%\ghostty` and `config.ghostty`
- the `share\ghostty` resource directory and the shell integration scripts
- the window class names (`GhosttyWindow`, `GhosttyTerminal` and the others),
  which automation tools match
- the test executable `ghostty-test.exe`, build variables and file names in
  the source tree such as `dist/windows/ghostty.rc`

The name is set in these places, which must change together:

- `src/apprt/win32/product.zig`: the name shown by the application, the
  executable name and the repository that publishes releases
- `exeName` in `src/build/GhosttyExe.zig`: the executable's file name
- `dist/windows/ghostty.rc`: the file properties Explorer shows
- the scripts under `dist/windows/` and the Windows workflows: package,
  folder, shortcut and release names

Shells learn the executable's name from `GHOSTTY_BIN_NAME`, which
`src/termio/Exec.zig` sets from the running executable.

The icon is GhostWin's own and is drawn in `dist/windows/icon/`:
`ghostwin.svg` is the full drawing and `ghostwin-small.svg` a simplified
one for sizes up to 32 pixels. After changing either, run
`dist/windows/icon/build-icon.mjs` (its header says how) and commit what it
writes: `dist/windows/ghostty.ico`, `images/windows/icon.png` and
`site/assets/favicon.svg`. `test/win32/test_icon.py` checks that these files
have the expected sizes and that the favicon matches its source. The icon
must stay clearly different from Ghostty's: no `>_` face, no dot-matrix
screen and no metal bezel. The images under `images/` other than
`images/windows/` are upstream's and belong to the other platforms' builds.

## Building

Requires [Zig](https://ziglang.org/download/) 0.17.1.

### Native build on Windows (recommended)

```powershell
.\dist\windows\build.ps1 -Dapp-runtime=win32 -Dtarget=x86_64-windows-gnu
```

The executable is at `zig-out/bin/ghostwin.exe`. Building with the native
Windows Zig toolchain is the most reliable path and is also the
authoritative compile check.

The `-Dtarget=x86_64-windows-gnu` flag matters even on Windows: with the
GNU ABI Zig provides its own bundled libc (MinGW), whereas omitting the
target selects the MSVC ABI, which requires an installed Visual Studio /
Windows SDK and otherwise fails every C dependency with
`error: failed to find libc installation: WindowsSdkNotFound`.

To replace a `ghostwin.exe` that is currently running, rename the old file
aside first — Windows write-locks a running executable against overwrite
but still allows it to be renamed.

### Cross-compile from Linux/WSL2

Use `bash dist/windows/build.sh -Dapp-runtime=win32 -Dtarget=x86_64-windows-gnu`
from Linux with the GNU ABI target
(`x86_64-windows-gnu` — the plain `x86_64-windows` target selects the MSVC
ABI, which cannot cross-compile from Linux because it lacks the MSVC
headers).

The wrapper excludes unreadable Windows `PATH` entries from Zig's compiler
probes while leaving the calling shell's `PATH` unchanged, so `powershell.exe`,
`cmd.exe`, and other Windows test tools remain available. It prefers the pinned
Zig version under `~/.local/zig-versions`; set `ZIG` to select another compiler.
Cross-compiling is not the same as running the native tests: use
`test-build` to compile them, then run from a local Windows directory with their
fixtures as described under [Testing](#testing).

The first application build in a new build cache downloads the pinned
Microsoft ConPTY package from nuget.org and checks its SHA-256. It uses an
`http://` proxy named by `https_proxy`, `HTTPS_PROXY`, `all_proxy` or
`ALL_PROXY`; SOCKS and `https://` proxies are not supported, and the download
then connects directly. Without network access, download the package URL
printed by a failed build yourself and set `GHOSTTY_CONPTY_NUPKG` to the
absolute path of the `.nupkg`. The build checks the file against the same
SHA-256.

### Keep the desktop development build current

For local development from WSL, use this command after changing the code:

```bash
bash dist/windows/build-desktop.sh
```

It builds the current working tree in release mode and, only after a successful
build, refreshes **GhostWin Dev** on the Windows desktop. Use that shortcut for
development instead of manually copied executables. Set `ZIG=/path/to/zig` if
Zig 0.17.1 is not on your `PATH` or under `~/.local/zig-versions`. Pass `debug`,
`safe`, or `small` as the optional argument to select another optimization mode.

The executable, console host, themes, and shell integration are installed together under
`%LOCALAPPDATA%\ghostty-dev\builds`. Each distinct build gets its own directory,
including resource-only changes. Existing terminal windows keep running from
their own build; launch the shortcut again to use the new build. Each publish
keeps the three most recent builds and any older build that is still running,
and removes the rest, along with staging directories left by interrupted
publishes. Pass `-KeepBuilds <count>` to `install-dev.ps1` to keep a different
number. This follows local builds, without pulling remote changes or
downloading releases.

To publish an existing `zig-out` build from Windows PowerShell instead:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File dist/windows/install-dev.ps1
```

### Build cache

The desktop and packaging scripts automatically prune stale cache entries
before building. For other builds and tests, use `bash dist/windows/build.sh`
on Linux/WSL or `.\dist\windows\build.ps1` on Windows, followed by the usual
`zig build` arguments (for example, `test-build -Dtest-filter=Screen`).

Pruning retains entries accessed or modified within 30 days, the newest producer
of each artifact name, and all cache entries referenced by those roots. It
understands both object and build-configuration manifest outputs, so retained
metadata cannot refer to deleted artifacts. Downloaded packages, compiler IR
caches, temporary files, and installed development builds stay available.

Pruning also keeps the pruned entries within 6 GiB in total. Above that size it
removes the least recently used entries first, even within the 30-day window.
It always keeps the newest producer of each artifact name and the entries that
it references, so the latest build of each output can exceed the limit. Set
`GHOSTTY_ZIG_CACHE_LIMIT_MIB` to a whole number of MiB to change the limit; an
invalid value skips pruning, and the build still runs.

The wrapper holds `.zig-cache.lock` through pruning and the complete build.
Other wrappers wait for that lock. A wrapped `run` holds it until the launched
app exits; use the desktop shortcut for sessions that stay open during later
builds. Pruning is deferred when another Zig process
is running or metadata cannot be interpreted. Use the wrappers for concurrent
development; direct Zig invocations do not participate in this lock. Custom
cache directories selected with `--cache-dir` or `ZIG_LOCAL_CACHE_DIR` are
measured but left untouched because they may be shared with other projects.

Regular `zig build` commands also run a native size check, including cached
builds, and warn above 20 GiB. That check measures the whole cache directory,
including what pruning leaves alone, and direct builds do not prune. Prefer
a consistent Zig version and optimization mode and use `-Dtest-filter` for
focused tests to limit compiled variants.

### Release build

```bash
bash dist/windows/build.sh -Dapp-runtime=win32 -Dtarget=x86_64-windows-gnu -Doptimize=fast
```

To debug a release build with stderr visible, add `-Dwindows-console=true`
— it links against `/SUBSYSTEM:CONSOLE` instead of the default Windows
GUI subsystem so the process gets a console attached.

### Packaging

From WSL with Zig 0.17.1 and Windows interop available:

```bash
bash dist/windows/package.sh
```

To build a local release candidate from the working tree, pass an explicit
Semantic Versioning prerelease such as `bash dist/windows/package.sh --candidate 1.4.0-rc.1`.
The script appends the short Git commit to the build metadata. The executable
and ZIP use `1.4.0-rc.1+<commit>`, and Explorer reports `1.4.0.0`.

`bash dist/windows/package.sh --release` packages a clean checkout of an
annotated release tag and checks the tag, executable version, and
numeric/string PE versions. Published releases do not come from it: CI builds
them (see [Releases](#releases)). Both development and release packaging
reject incomplete resources and validate the portable layout.

The ZIP is written to `dist/windows/ghostwin-x64-<version>.zip`, with
`SHA256SUMS.txt` and `update.json` beside it. `package.sh` builds and then
calls `dist/windows/package.ps1`, the script CI runs. With Inno Setup 6
installed it also writes `ghostwin-x64-<version>-setup.exe` (see
[Installer](#installer)).
Extract the ZIP anywhere, keeping `ghostwin.exe`, `conpty.dll`, and `OpenConsole.exe`
together beside the bundled `share/` tree. The pinned Microsoft ConPTY backend
is downloaded automatically when building the Windows app; its MIT license is
included under `share/licenses/conpty/`.
`share/terminfo/ghostty.terminfo` is the resource-directory sentinel; themes
and automatic shell integration depend on that layout. Packaging does not
install files under `%LOCALAPPDATA%`; that directory is used for configuration.
Publishing is described under [Releases](#releases).

### Installer

`dist/windows/installer/ghostwin.iss` describes a per-user installer built
with [Inno Setup](https://jrsoftware.org/isinfo.php) 6. `build-installer.ps1`
beside it finds `ISCC.exe` in Inno Setup's usual directories, or where the
environment variable `GHOSTWIN_ISCC` says. CI uses the Inno Setup of the runner
image, 6.7.1 on 2026-12-17, and refuses to publish without an installer.

```
%LOCALAPPDATA%\Programs\GhostWin\
  ghostwin.exe          stable path for shortcuts, PATH and taskbar pins
  unins000.exe, .dat    the uninstaller
  app-<version>\        conpty.dll, OpenConsole.exe, share\ and LICENSE
```

`ghostwin.exe` looks for its console runtime (`src/os/Conpty.zig`) and
resources (`src/os/resourcesdir.zig`) in `app-<its own version>\` first, then
beside itself, which is the portable layout.

An update must not close a session. Windows cannot overwrite a running
executable but can rename it, so Setup writes the new `app-<version>\`, renames
the old `ghostwin.exe` to `ghostwin-<n>.old.exe` and writes the new one. A
failed update puts the old executable back. Old versions are removed only once
every `.old.exe` could be deleted, which Windows refuses while one runs. Do not
test for use by renaming the version directory: Windows allows that while its
programs run, and then lets its other files be deleted.

Shortcuts, `PATH` and the folder menu are written by the script's code after
Setup can no longer roll back. From `[Icons]` and `[Registry]`, a failed update
would delete the old version's entries.

Test it with `test/win32/test_installer.ps1` after a release build, under
`powershell.exe` and `pwsh.exe`. It installs a test edition with its own
identity, shortcut name and registry keys in `%TEMP%`, so it is safe beside a
real GhostWin. `-Live` adds an update under a real GhostWin window; it needs a
desktop and sends no input.

## Releases

CI builds every release and publishes tip builds. A stable release starts
with one run of the Windows Promote workflow, which a maintainer starts; a
tag pushed by hand also works and stops at a draft for a maintainer to
publish. Nothing is built or attached by hand.

### Channels

| Channel | Published when                                                                                   | GitHub release                     |
| ------- | ------------------------------------------------------------------------------------------------ | ---------------------------------- |
| tip     | Windows CI passes on a push to `main`                                                            | One rolling pre-release, tag `tip` |
| stable  | A maintainer runs Windows Promote, or publishes the draft that a pushed `win-vX.Y.Z` tag creates | One release per tag                |

A tip publish is skipped when a push changes only documentation, tests,
images or the project site in `site/`. A push that touches nothing but the
site and its workflow does not run Windows CI at all. Running the Windows CI
workflow by hand on `main` publishes even then, unless that commit is already
the published tip. Windows Promote
starts such a run after it has tagged a release, so that tip moves past the
new stable version. Do not move the `tip` tag or edit that release by hand.

### Version numbers

Stable versions follow the release line of Ghostty for macOS, so that GhostWin
1.4.x means Ghostty 1.4 plus the fork's own work:

- **Major and minor** are those of the newest stable Ghostty release that has
  been merged. They change only when a release such as `v1.5.0` is merged, and
  the GhostWin release that first contains it is `1.5.0`. Merging commits from
  upstream `main` that lead up to 1.5.0 does not change them.
- **Patch** counts the fork's releases on that line. Every release between two
  upstream lines is a patch, whether it brings fixes, Windows features or an
  upstream merge. It is unrelated to upstream's patch number: GhostWin 1.4.3
  and Ghostty 1.4.3 share only the 1.4.

The version therefore does not say how large a release is, so its changelog
section must: name the last upstream commit merged, and put a change that needs
the user's attention first.

Tip versions are derived: `X.Y.(Z+1)-tip.N+<commit>`, where `X.Y.Z` is the
nearest `win-v` tag reachable from the commit and `N` is the number of commits
since it. Every tip build is therefore older than the next stable release and
newer than the last one. `ghostwin +version` prints the upstream version the
build is based on.

### When to release

Promote a commit on `main` when all of these hold:

1. Its tip build, or an earlier tip build that differs from it only by fixes,
   tests and documentation, has been published for at least 7 days. A new
   feature or an upstream merge restarts the 7 days; a fix does not.
2. No open issue is labelled `priority: P0` or `priority: P1`.
3. Windows CI passed on the commit.
4. `CHANGELOG.md` describes it under `## Unreleased`. Those entries become
   the release's section.

Windows Promote checks rules 2 to 4 and stops when one fails. It cannot tell
a fix from a feature, so for rule 1 it only warns when the newest change to
the build was committed less than 7 days ago. It also stops when the new
version would not be newer than every existing release tag.

Aim for one stable release a month, and skip a month with no user-visible
change.

### Procedure

1. On GitHub, open Actions, choose **Windows Promote** and run it on `main`.
   Pick the version step: `patch`, or `minor` or `major` for the first
   release that contains a new upstream release line. Tick **draft** to read
   the release before anyone else sees it. From a shell:

   ```bash
   gh workflow run windows-promote.yml --ref main -f bump=patch
   ```

2. The workflow checks the rules above, moves the `## Unreleased` entries of
   `CHANGELOG.md` under `## win-vX.Y.Z — YYYY-MM-DD`, updates the version
   fields in `dist/windows/ghostty.rc`, commits that to `main`, tags the
   commit and starts the Windows Release workflow on the tag.
3. Windows Release checks the tag and the changelog section, runs Windows CI
   on the tag and publishes the release with the installer, the ZIP,
   `SHA256SUMS.txt` and `update.json`. With **draft** ticked it stops at a draft: read it and
   publish it. Until then no user sees it.
4. Publishing the release, either way, deploys <https://ghostwin.dev> again
   so that it names the new version.

A run of Windows Promote that fails before its last step has changed
nothing: fix the cause and start a new run. Do not use Re-run, which keeps
the old commit. If it fails in its last step, "Start the release", the commit
and the tag are already on `main`; start the release yourself:

```bash
gh workflow run windows-release.yml --ref win-vX.Y.Z -f draft=false
```

If Windows Release fails, run its failed jobs again. If the failure is real,
take the release back before fixing it: delete the draft if there is one and
the tag (`git push origin :refs/tags/win-vX.Y.Z`), and on `main` move the
entries of `## win-vX.Y.Z` back under `## Unreleased` and remove that
heading, together with the fix and its entry. When Windows CI has passed, run
Windows Promote again with the same version step.

To do the same by hand, make the changes of step 2 yourself, wait for Windows
CI to pass on that commit, then tag it and push the tag:

```bash
git tag -a win-vX.Y.Z -m "GhostWin X.Y.Z"
git push origin win-vX.Y.Z
```

A pushed tag always stops at a draft.

### Hotfixes

Fix a serious bug in stable on `main` first. If `main` then meets the rules
above apart from the 7 days for that fix, run Windows Promote. Otherwise create
`release/X.Y` from the stable tag, cherry-pick the fix, add the changelog
section, run the Windows CI workflow by hand on the branch, tag the branch, and
merge the tag back into `main` so that tip versions move past it. Delete the
branch after the merge.

### Package managers

Stable releases are to be listed as `shiweis.GhostWin` on winget and as
`ghostwin` on Scoop. Neither is submitted yet. The README and the site name an
install command only once it works.

`dist/windows/packaging/` has the templates and `build-manifests.ps1`, which
fills them from a release's `update.json`. The **Windows Listings** workflow does
that for a published release and keeps the result as the artifact
`package-manifests`. Check a template change without installing anything:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File test/win32/test_listings.ps1
```

CI also runs it with `-PackageDir`, which installs the real GhostWin and changes
the user's `PATH`. Do not do that on your own machine.

To list GhostWin for the first time, after a stable release with an installer:

1. **winget:** create a classic GitHub token with the `public_repo` scope and
   store it as the repository secret `WINGET_TOKEN`. Run Windows Listings on the
   release tag with `submit`. Sign Microsoft's contributor agreement when the
   pull request asks for it. Once the package is accepted, set the repository
   variable `WINGET_SUBMIT` to `true`, and later releases are submitted by
   themselves.
2. **Scoop:** open a package request in `ScoopInstaller/Extras`. Once it is
   accepted, open a pull request that adds `ghostwin.json` from the artifact as
   `bucket/ghostwin.json`, titled `ghostwin: Add version X.Y.Z`. The bucket finds
   later releases by itself.

A published ZIP or installer must never be replaced: both listings pin its hash.

### Checking a download

```bash
gh attestation verify ghostwin-x64-X.Y.Z.zip -R shiweis/ghostwin
```

## Architecture

The Windows port adds a `win32` application runtime (`src/apprt/win32/`) alongside the existing GTK (Linux) and AppKit (macOS) runtimes. It reuses Ghostty's cross-platform core:

- **Terminal emulation**: Shared VT parser, screen, scrollback (`src/terminal/`)
- **Rendering**: OpenGL 4.3+ with WGL context management and hardware DirectComposition presentation (`src/renderer/`)
- **Fonts**: FreeType rasterization + HarfBuzz shaping + DirectWrite discovery (`src/font/`)
- **PTY**: Windows ConPTY via `CreatePseudoConsole` (`src/pty.zig`)
- **I/O**: libxev with IOCP backend (`src/termio/`)

### Key files

```
src/apprt/win32/
  App.zig             — Win32 message loop, window classes, action dispatch
  Window.zig          — Top-level container HWND, tab bar, splits, tab lifecycle
  Surface.zig         — WS_CHILD HWND, WGL context, input, clipboard, search, command palette
  QuickTerminal.zig   — Quick terminal popup with slide animation
  UntrustedUrl.zig    — Terminal-supplied URL validation and confirmation policy
  win32.zig           — Win32 API type definitions and extern declarations

src/renderer/opengl/
  WGLDevice.zig       — Windows adapter for the shared renderer device API

src/shell-integration/powershell/
  ghostty-shell-integration.ps1  — PowerShell prompt marking, CWD, title
```

## Testing

The December 15, 2026 upstream merge used Zig 0.17.1. The Windows unit suite
passed 4,555 tests and skipped 81, and the tab-strip suite, the eight no-input
GUI cases and the PowerShell checks passed on a stripped fast build.

The November 24, 2026 upstream audit used Zig 0.17.1. On Linux, the
libghostty-vt suite passed 7,259 tests and skipped 74. Both debug and
stripped fast Windows application builds passed. The Windows
integration checks passed for program-requested resize, tab overview,
terminal reply handling, mouse reporting and visibility. The tab-strip suite
passed 69 checks across 31 test runs. Shell integration,
portable payload validation and development installation passed under
Windows PowerShell 5.1 and PowerShell 7.

### Zig unit tests

From a local Windows checkout:

```powershell
.\dist\windows\build.ps1 test -Dapp-runtime=win32 -Dtarget=x86_64-windows-gnu
# Prefer a filter for focused changes:
.\dist\windows\build.ps1 test -Dapp-runtime=win32 -Dtarget=x86_64-windows-gnu -Dtest-filter="program resize"
```

From WSL, compile without executing the Windows test runner:

```bash
bash dist/windows/build.sh test-build -Dapp-runtime=win32 -Dtarget=x86_64-windows-gnu -Demit-test-exe=true
```

Add `-Dtest-filter="program resize"` or `-Dtest-filter="tab overview"` to compile
a focused test executable.
A filter keeps the named tests whose qualified name contains it, and every
unnamed `test {}` block. Zig compiles a file's tests only once analyzed code refers to
the file, so `src/apprt/win32.zig` names each Win32 runtime file with tests in
an unnamed block; otherwise a filter for one of that file's own tests could
build an executable without it and still report success. Name a new file with
tests there. `python3 test/win32/test_test_discovery.py` checks the list.
The installed test binary is `zig-out/bin/ghostty-test.exe`.

The `keyCallback` tests in `src/Surface.zig` cover the key handling that every
runtime shares: bindings, key sequences and kitty key release reports. They
need no window. Besides the Windows test executable, they run natively on
Linux with the stub runtime in `src/apprt/none.zig`:

```bash
bash dist/windows/build.sh test -Dapp-runtime=none -Dtest-filter=keyCallback
```

When key handling calls a new function of its runtime, add a do-nothing
counterpart to that file.

To run that binary from a WSL checkout, build the application first so
`zig-out\bin` also holds the matching console runtime, then run:

```bash
powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$(wslpath -w test/win32/run_unit_tests.ps1)"
```

The script copies the test binary and its program database, `conpty.dll`,
`OpenConsole.exe`, and the snapshot and font reference fixtures into a new
directory under `%TEMP%`. It runs the tests there, removes the directory
afterwards even when tests fail, and exits with the test status. Arguments that
are not its own parameters go to the test binary; for example, `--shard=0/4`
runs every fourth test, starting with the first. Pass `-Keep` to leave the
directory for inspection, and `-TestExe`, `-RuntimeDir`, or `-RepoDir` to stage
another build or checkout.

To bound a run that may hang, pass `-TimeoutSeconds <n>`: at the limit the
script ends the test and its child processes, removes the directory and exits
with status 124. Do not wrap the script in an outer WSL `timeout`, which ends
only PowerShell and leaves the test running. Each run also removes
`ghostty-unit-*` directories that earlier interrupted or `-Keep` runs left in
`%TEMP%` more than a day ago.

The local working directory matters: file-loading security tests reject UNC
paths. Snapshot and font reference tests also need the fixtures above. Do not
weaken security checks or assume a test is broken because its launch directory
or reference files are wrong.

### Tests without desktop input

After building the app, the WSL harness can run these focused GUI tests:

```bash
bash test/win32/ghostty_test.sh program_window_resize
bash test/win32/ghostty_test.sh tab_overview
bash test/win32/ghostty_test.sh reply_feedback
bash test/win32/ghostty_test.sh mouse_reporting
bash test/win32/ghostty_test.sh visibility
bash test/win32/ghostty_test.sh injected_text
bash test/win32/ghostty_test.sh accessibility
bash test/win32/ghostty_test.sh output_flood
```

The resize test uses a file handshake. The overview test sends messages only
to window handles validated against its own process; it covers Unicode
filtering, switching, close confirmation, split-tab closing, and child exits.
The reply-feedback test uses a WSL Python 3 child to echo terminal responses,
simulating an SSH disconnect without sleeping the desktop or using a server.
It covers device attributes, keyboard flags, glyph support/coverage/clearing,
and clipboard status replies; clipboard access is denied for the test.
The mouse-reporting test uses WSL Python 3 and zsh to check reporting before a
disconnect, prompt cleanup, and re-enabling reports for the next application.
The visibility test uses controlled WSL children and test-owned HWNDs to verify
mode 2033 across hiding, hidden resizes, tab changes, split zoom,
minimize/restore, and quick-terminal animation.
The injected-text test posts Unicode packets (`VK_PACKET` with `WM_CHAR`) and
bare characters to a test-owned terminal and checks that a stand-in program
receives each one once, and none in read-only mode. Posted messages cannot
carry the character that real `SendInput` stores, so this test does not cover
text typed with the emoji panel, voice typing, or a touch keyboard.
The accessibility test is a UI Automation client in its own process. It reads a
test-owned window the way a screen reader does, checks the events for output,
typing and focus, and moves the focus between two panes while it reads them.
It does not replace a check with Narrator or NVDA.
The output-flood test runs programs that change the title, folder, progress or
mouse shape without a pause. It checks that the window keeps answering, closes
promptly and ends up with the last title.
These tests use no desktop-global keyboard/mouse injection. The harness stages the
app under Windows `%TEMP%`. The `resize` and `window_properties` cases also
avoid global input. Each test removes its working directory under `%TEMP%`
after a passing run; a failing run keeps it and prints
`Kept for diagnostics: <path>`. While the workstation is locked,
`test_window_lifecycle.ps1` and `test_clipboard.ps1` exit with status 77, which
the harness reports as a skip, instead of failing on focus or clipboard access.
`bash test/win32/ghostty_test.sh list` prints the available cases without a
build.

The standalone tab-strip regression test runs directly under PowerShell 7:

```powershell
pwsh.exe -NoProfile -ExecutionPolicy Bypass -File test/win32/test_tab_bar.ps1 `
  -ExePath "$PWD/zig-out/bin/ghostwin.exe" `
  -ResourcesPath "$PWD/zig-out/share" `
  -OutputDirectory "$env:TEMP/ghostty-tab-bar-proof" -Case all
```

It validates every target HWND against its own app process before sending
messages, without global input injection or foreground requests. Dark opaque,
dark translucent, and light fixtures exercise tab creation, keyboard and mouse
selection, independent PTY input, right-side closing, and inline title editing.
Use `-Case native-settings` to check scrollbar reload, wheel and keyboard
scrolling, tab font rendering, divider color, and split focus. On a shared
desktop the focus check uses whichever window Windows already put in front.
JSON results, app logs, and native window captures are saved in the output
directory. Blur is disabled in these fixtures; this is not a compositing test.
The native composition regression uses PowerShell 7 and an idle interactive
desktop. It sends input messages only to validated test-owned HWNDs, without
global keyboard/mouse injection or foreground requests. Its non-activating
backdrop and app windows form an owned capture scene; screenshots are actual
desktop-composited pixels, not PrintWindow output.

```powershell
pwsh.exe -NoProfile -ExecutionPolicy Bypass -File test/win32/test_composition.ps1 `
  -ExePath "$PWD/zig-out/bin/ghostwin.exe" `
  -ResourcesPath "$PWD/zig-out/share/ghostty" `
  -OutputDirectory "$env:TEMP/ghostty-composition-proof" -Case all
```

Use `-Case opacity`, `blur`, `chrome`, `creation`, or `lifecycle` for focused checks.
The harness `toggle_opacity` case invokes the same native opacity regression.
The fixtures disable resize overlays and update notifications, preserve the
personal configuration, and reject obscured captures. A capture during which
the foreground window changes is taken again, up to three attempts in all.
The `chrome` case checks translucent tab backgrounds, opaque labels and title
editing, dark/light reloads, and live tab-strip blur. Creation traces cover the
incoming frame's actual reveal, with terminal-edge, interior, stable tab-chrome,
and independent-session input assertions.
PNG/JSON evidence and app logs are saved in the output directory.

The clipboard regression tests run against a private Windows window station.
Build a focused test executable and stage it together with the ConPTY runtime
files in a local Windows directory as described above. From the repository
root, run the harness with the path to that staged executable.

```bash
bash dist/windows/build.sh test-build -Dapp-runtime=win32 -Dtarget=x86_64-windows-gnu -Demit-test-exe=true '-Dtest-filter=Windows clipboard'
```

```powershell
powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File test/win32/test_clipboard.ps1 -TestExe (Join-Path $testDir 'ghostty-unit.exe')
```

The harness checks native text, HTML and bitmap formats, MIME-named formats
with exact binary lengths, Kitty paste events, and the permission dialog’s
three responses. It also checks one-time and persistent read grants and
cross-window selection pastes with the system clipboard held separately.
The normal test suite skips the private-station case on the working desktop.
Windows CI builds the same focused executable and runs this harness.

The PowerShell integration regression test captures VT output in memory and
needs neither a GUI nor the app binary. Run from the repository root in Windows:

```powershell
powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File test/win32/test_shell_integration.ps1
pwsh.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File test/win32/test_shell_integration.ps1
```

Windows CI runs it under both Windows PowerShell 5.1 and PowerShell 7.

`test/win32/owned_windows.ps1` is the helper that the window lifecycle and
scrollback compression tests share to find, read and post to the windows of
the process they started. It compiles under both engines; check a change to
it the same way, with `test/win32/test_owned_windows.ps1`. That test shows a
system control off screen without activating it and sends no input.

### Global-input tests: isolated desktop only

The full GUI suite and the tab and split scripts inject desktop-global
input. They refuse to run unless `GHOSTTY_TEST_ISOLATED_DESKTOP=1` is explicitly
set for a dedicated, isolated desktop. Never enable this on the desktop where
you are working: Windows focus requests can fail or race. From WSL, the flag
must be set in its environment and listed in `WSLENV` so Windows children also
receive it.

Only on that isolated desktop:

```bash
bash test/win32/ghostty_test.sh all
```

The standalone tab and split scripts have the same guard. Run from Windows
PowerShell with an app executable on a local Windows path:

```powershell
powershell.exe -ExecutionPolicy Bypass -File test/win32/test_tabs.ps1 -ExePath path\to\ghostwin.exe
powershell.exe -ExecutionPolicy Bypass -File test/win32/test_splits.ps1 -ExePath path\to\ghostwin.exe
```

## Syncing with upstream

This fork tracks `ghostty-org/ghostty` main branch.

The latest merged upstream commit is `c390e717d` (December 14, 2026 UTC).
The 710 commits since `v1.4.0` include DEC column and index operations,
scrollback and snapshot fixes, faster text rendering, SSH terminfo setup
updates, and independent versioning of libghostty-vt. Upstream accepts Zig
0.17.0; `build.zig.zon` keeps 0.17.1 here, the version the app build and
Windows CI use. See the [libghostty-vt packaging guide](PACKAGING-LIBGHOSTTY.md)
for the library’s separate version and build instructions.

Configure the `upstream` remote once if it is missing:

```bash
git remote add upstream https://github.com/ghostty-org/ghostty.git
```

Start from an up-to-date, clean `main`, and merge on a review branch:

```bash
git fetch upstream
git switch -c sync/upstream-YYYY-MM-DD main
git merge upstream/main
```

For a versioned release, merge its exact upstream tag (as for `v1.4.0`) to keep
the release baseline separate from subsequent development on upstream main.

Optionally enable reusable conflict resolutions in your checkout with
`git config rerere.enabled true`. Always review reused resolutions too.

Do not resolve shared files by blindly taking upstream. Windows-specific
adaptations live outside `src/apprt/win32/`, `dist/windows/`, and `test/win32/`
as well. Preserve and re-audit these contracts:

- `.win32` switch arms, Windows config defaults, font discovery, and ConPTY
  handle types in shared code.
- WGL device selection and render-thread GPU resource ownership, context
  recovery, and bounded shutdown in `src/renderer/` and `src/Surface.zig`.
- Synchronous ConPTY resize outside the renderer-state lock in
  `src/termio/Termio.zig`, plus PowerShell command construction and integration.
- Windows-targeted C translations, system libraries, resources, GNU ABI,
  and SEH unwind tables in stripped releases in `src/build/` and `build.zig`.
- Deferred URL opening outside core locks, untrusted-target checks, and
  shutdown cleanup of queued requests.
- Win32 Input Mode encoding. The Win32 runtime encodes each key from its
  native message in `src/apprt/win32/Surface.zig`. Upstream has an encoder for
  the same protocol in `src/input/win32.zig`, which libghostty-vt offers and no
  application uses.
- Fork CI/toolchain pins, shared-desktop input guards, and packaging layout.
  Do not reactivate upstream publishing workflows as a merge side effect.

Before merging, run targeted native tests, both debug and stripped release
builds, the no-input integration checks, and formatting checks. Use an isolated
desktop for any global-input suite; compilation alone does not establish UI
feature parity.

Files most likely to conflict on upstream merges:
- `src/Surface.zig`, `src/config/Config.zig`, `src/font/discovery.zig`,
  `src/font/DeferredFace.zig`, `src/font/backend.zig`
- Switch-arm files: `src/apprt/runtime.zig`, `src/apprt.zig`,
  `src/datastruct/split_tree.zig`, `src/input/Binding.zig`,
  `src/font/face.zig`, `src/terminal/mouse.zig`
- Renderer and build files: `src/renderer/OpenGL.zig`, `src/renderer/Thread.zig`,
  `src/renderer/generic.zig`, `src/termio/Termio.zig`, `src/termio/Exec.zig`,
  `src/termio/shell_integration.zig`, `src/build/GhosttyExe.zig`,
  `src/build/SharedDeps.zig`, and `.github/workflows/windows-ci.yml`

### Features upstream does not have

Most of this fork implements upstream features for Windows. The features
below exist only here. Keep such a feature when it is a real quality-of-life
gain. When an upstream merge brings the same capability with different
behavior or names, adopt upstream's version and retire the fork's.

Each entry names the code and what users can come to depend on, because a
binding action or config value in someone's config is what makes a feature
costly to retire.

- **Merge tabs from the tab overview.** Combines selected tabs into one tab
  with splits while the sessions keep running.
  Code: `mergeTabs` in `src/apprt/win32/Window.zig`, selection and buttons in
  `src/apprt/win32/TabOverview.zig`.
  Users depend on: the overview buttons only. No action or config option.
- **`reset_mouse_reporting`.** Clears mouse tracking that an application left
  behind, keeping the screen and scrollback.
  Code: `src/input/Binding.zig`, `src/input/command.zig`, `src/Surface.zig`.
  Users depend on: the binding action name and the **Reset Mouse Reporting**
  command palette entry.
- **Mouse tracking reset at the zsh prompt.** The zsh integration turns off
  leftover mouse tracking before each prompt.
  Code: `src/shell-integration/zsh/ghostty-integration`.
  Users depend on: behavior only. The script is shared, so this applies
  wherever it is sourced, including WSL.
- **PowerShell shell integration.** Prompt marks, directory and title reports,
  cursor features and the SSH wrappers for Windows PowerShell 5.1 and
  PowerShell 7.
  Code: `src/shell-integration/powershell/`, `setupPowershell` in
  `src/termio/shell_integration.zig`.
  Users depend on: the `shell-integration = powershell` config value.
- **Terminal metadata shared with WSL.** Exports `TERM_PROGRAM`,
  `TERM_PROGRAM_VERSION`, `GHOSTTY_RESOURCES_DIR` and `GHOSTTY_SHELL_FEATURES`
  through `WSLENV`.
  Code: `src/termio/wsl.zig`.
  Users depend on: those variables inside WSL, for example to source the
  integration script from `~/.zshrc`.

Add an entry when a change introduces a capability that upstream lacks on
every platform. A Windows implementation of an upstream feature, such as the
tab overview itself, the quick terminal or the update check, does not belong
here.

The list was last checked against upstream `167acf0c4` on December 14, 2026.
To repeat the check, compare the files that define what users can bind or
configure, then search `macos/` and `src/apprt/gtk/` for each Windows-only
UI feature:

```bash
git diff <upstream-commit> HEAD -- src/input/Binding.zig src/input/command.zig \
    src/config/Config.zig src/shell-integration
```
