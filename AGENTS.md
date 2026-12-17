# Agent Development Guide

A file for [guiding coding agents](https://agents.md/).

## Commands

- **Build:** `zig build`
  - If you're on macOS and don't need to build the macOS app, use
    `-Demit-macos-app=false` to skip building the app bundle and speed up
    compilation.
- **Test (Zig):** `zig build test`
  - Prefer to run targeted tests with `-Dtest-filter` because the full
    test suite is slow to run.
- **Test filter (Zig)**: `zig build test -Dtest-filter=<test name>`
- **Formatting (Zig)**: `zig fmt --exclude zig-pkg .`
  - Check without rewriting: `zig fmt --check --exclude zig-pkg .`
  - `zig-pkg/` holds the fetched, git-ignored package sources; plain
    `zig fmt .` would rewrite them.
- **Formatting (Swift)**: `swiftlint lint --strict --fix`
- **Formatting (other)**: `prettier -w .`

## libghostty-vt

- Build: `zig build -Demit-lib-vt`
- Build WASM: `zig build -Demit-lib-vt -Dtarget=wasm32-freestanding -Doptimize=small`
- Test: `zig build test-lib-vt -Dtest-filter=<filter>`
  - Prefer this when the change is in a libghostty-vt file
- Test on FreeBSD (in a QEMU VM): see `.github/scripts/freebsd-vm/vm.sh help`
- All C enums in `include/ghostty/vt/` must have a `_MAX_VALUE = GHOSTTY_ENUM_MAX_VALUE`
  sentinel as the last entry to force int enum sizing (pre-C23 portability).

## Directory Structure

- Shared Zig core: `src/`
- macOS app: `macos/`
- GTK (Linux and FreeBSD) app: `src/apprt/gtk`
- Native Windows app: `src/apprt/win32/`
- Windows integration tests: `test/win32/`
- Windows resources and packaging: `dist/windows/`
- Project site (ghostwin.dev): `site/`, see `site/README.md`

## Windows Development

- Use the minimum Zig version declared in `build.zig.zon`. The Windows CI
  workflow pins the same version.
- Build on Windows or from Linux/WSL with:
  `zig build -Dapp-runtime=win32 -Dtarget=x86_64-windows-gnu`.
  The explicit GNU ABI avoids requiring Visual Studio and Windows SDK headers
  and is the target exercised by Windows CI.
- Build a release with the same options plus `-Doptimize=fast`.
  Add `-Dwindows-console=true` when release-mode stderr/stdout is needed.
- Run development builds and Zig test commands through
  `bash dist/windows/build.sh` on Linux/WSL or `dist/windows/build.ps1` on
  Windows, followed by the usual `zig build` arguments. These wrappers prune
  stale cache entries before compiling, keep the pruned entries within 6 GiB
  (`GHOSTTY_ZIG_CACHE_LIMIT_MIB`), and hold the cache guard through the
  build. The desktop and packaging helpers use them automatically. Direct
  `zig build` still checks cache size but does not prune during compilation.
- Agents must automatically refresh the **GhostWin Dev** desktop shortcut after
  every successful local Windows application build. From WSL, use
  `bash dist/windows/build-desktop.sh` (set `ZIG=/path/to/zig` when needed)
  for normal builds; it builds and publishes the executable and matching
  resources together. After a custom or native Windows build, run
  `dist/windows/install-dev.ps1` through Windows PowerShell, setting `-BuildDir`
  to the matching install prefix when it differs from `zig-out`. Complete this
  step as part of the build workflow without asking the user to run it. Keep
  existing terminal sessions running; the updated build takes effect on the
  next launch. Each publish keeps the three most recent builds and any older
  build that is still running and removes the rest, so do not delete builds
  by hand.
- Run the Windows compile and Zig tests with
  `zig build test -Dapp-runtime=win32 -Dtarget=x86_64-windows-gnu`.
- From WSL, compile without running with `zig build test-build` and the same
  target options; add `-Demit-test-exe=true` to install the test executable.
- On a shared desktop, run the no-input Win32 case from WSL with
  `bash test/win32/ghostty_test.sh program_window_resize`. Add a focused
  automated test for each new Windows feature instead of relying only on
  manual verification.
- Global-input tests require a dedicated, isolated desktop. Never set
  `GHOSTTY_TEST_ISOLATED_DESKTOP=1` on a shared working desktop. The `all`
  suite and standalone tab and split scripts are for that isolated desktop only.
- Launch automated tests from a local Windows path such as `%TEMP%`, not a
  WSL UNC path. The test harness handles this for the main executable.
- Run standalone Zig test binaries with `test/win32/run_unit_tests.ps1`
  through `powershell.exe`. It stages the binary with the console runtime, the
  snapshot/font fixtures and the stream fuzz corpus in a local `%TEMP%`
  directory and removes that directory afterwards. A test that reads another
  checkout path relative to its working directory needs that path in the
  script's fixture list; otherwise the path is missing from the staging
  directory. Pass `-Keep` only when you will inspect and then delete the
  directory yourself. Bound a run that may hang with `-TimeoutSeconds <n>`
  (exit status 124), not with an outer WSL `timeout`, which leaves the test
  running. `test/win32/test_unit_stage.ps1` tests the script; run it under
  both PowerShell engines.
- Test PowerShell integration without GUI/input using
  `powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File test/win32/test_shell_integration.ps1`;
  repeat with `pwsh.exe`. Keep the integration script compatible with Windows
  PowerShell 5.1: construct ESC as `[char]27`, not a backtick-e escape.
- The Windows config is `%LOCALAPPDATA%\ghostty\config.ghostty`; the legacy
  filename `config` is loaded first when present. `XDG_CONFIG_HOME` overrides
  the configuration directory.

### Windows Resources and Packaging

- Create a local portable ZIP with `bash dist/windows/package.sh`. It builds
  and then runs `dist/windows/package.ps1`, the script CI uses. Published
  files come from CI, never from a local build.
- Keep `ghostwin.exe`, `conpty.dll`, and `OpenConsole.exe` together beside the
  `share/` tree in the packaged relative layout. Copy both console runtime
  files alongside staged Windows test executables too. The pinned Microsoft
  backend avoids query/reply loops in the inbox Windows console host.
  `share/terminfo/ghostty.terminfo` is the resource-directory sentinel;
  omitting it causes bundled themes and shell integration discovery to fail.
- The package script produces
  `dist/windows/ghostwin-x64-<version>.zip` and, when Inno Setup 6 is
  installed or `GHOSTWIN_ISCC` names its `ISCC.exe`,
  `ghostwin-x64-<version>-setup.exe`.
- Never change the `AppGuid` in `dist/windows/installer/ghostwin.iss`: updates
  and the uninstall entry find an installation by it.
- An installer run must not close or damage a running GhostWin. Remove old
  `app-<version>\` directories only after every `ghostwin-*.old.exe` could be
  deleted; Windows lets the directory of a running version be renamed and
  emptied. After changing the installer, run `test/win32/test_installer.ps1`
  under both PowerShell engines.
- winget and Scoop manifests come from the templates in
  `dist/windows/packaging/`. Never change the package names
  (`shiweis.GhostWin`, `ghostwin`). Run `test/win32/test_listings.ps1` without
  arguments after a change; `-PackageDir` installs the real GhostWin and is for
  CI only. Submitting a listing is a maintainer operation.
- Windows release tags use `win-vX.Y.Z` so they do not collide with upstream
  `vX.Y.Z` tags. Local release packaging (`package.sh --release`) must run on the
  exact release tag so the binary and ZIP obtain the intended semantic
  version; CI builds published releases from the tag by itself.
- For a release, follow "Releases" in `DEVELOPMENT.md`. The Windows Promote
  workflow, run on `main`, updates `CHANGELOG.md` and the version fields in
  `dist/windows/ghostty.rc`, commits, pushes the annotated `win-vX.Y.Z` tag
  and starts the Windows Release workflow, which tests the tag and publishes
  the GitHub release, or leaves a draft when asked to. Starting a release is a maintainer operation; keep
  `## Unreleased` in `CHANGELOG.md` current so that it can be cut at any time.
- Every push to `main` that passes Windows CI and changes more than
  documentation, tests, images or the project site is published as the
  rolling `tip` pre-release. Do not move the `tip` tag or edit that release
  by hand.
- A change that touches only `site/` or `.github/workflows/site.yml` does
  not run Windows CI. After changing the site, run `npm run build` and
  `npm run check` in `site/`.

### Win32 Implementation Notes

- Win32 messages can arrive during initialization and destruction API calls.
  Any handler that touches a core surface must respect its readiness/lifetime
  guard.
- A WGL context can be current on only one thread at a time. Release it from
  the main thread before the renderer thread acquires it.
- POSIX types may be unusable on Windows; in particular, do not use
  `posix.pid_t` to represent a Windows process handle.
- When debugging an unexpected message-loop exit, check startup calls to
  `PostQuitMessage`; the quit state persists in the thread message queue until
  consumed.

## Issue and PR Guidelines

- GitHub issues and pull requests are welcome.
- Before opening an issue, search existing issues to avoid duplicates and
  include clear reproduction steps, expected behavior, and relevant system
  details.
- Keep pull requests focused, explain the user-visible impact, and include
  tests for behavioral changes when practical.
