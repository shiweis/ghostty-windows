# Changelog

All notable changes to GhostWin, the unofficial Windows port of Ghostty that
was called Ghostty for Windows up to version 1.4.0. Each release line
includes the underlying upstream commit when known.

## Unreleased

## win-v1.4.2 — 2026-12-18

### Updates

- `auto-update = download` now installs updates without asking. This value
  only notified before, so check your config if you already use it.
- Click the update notification to download and install the new version. Open
  sessions keep running, and the new version is used the next time GhostWin
  starts. This needs a copy that came from the installer; a portable copy opens
  the download page as before.
- Follow tip builds or stable releases with `auto-update-channel`. Tip builds now
  update to newer tip builds.
- Check once a day while GhostWin runs, not only when it starts.
- Tell you the result when you check for updates yourself.
- Keep an icon in the notification area while an update is available, so that
  you can still click it after the notification is gone.
- The update check no longer sends cookies that Windows had stored for GitHub.

### Undo and redo

- Restore a closed tab, split or window with Ctrl+Shift+Z, and close it again
  with Ctrl+Shift+Y. The session comes back as it was, with its running
  program. This works for 5 seconds after the close; `undo-timeout` changes
  that, and 0 turns it off.
- Undo also reverses a new tab, split or window and a pane that was dragged
  to another place.
- The keys reach the terminal program when there is nothing to undo or redo.
- A window that was the last one is not kept, because GhostWin quits. Set
  `quit-after-last-window-closed = false` to keep it.
- Undo and Redo are in the command palette.

### Screen readers

- Let screen readers read the terminal. Each pane gives its visible text, caret
  and selection through UI Automation, the interface that Narrator and NVDA use,
  by character, word and line.
- New output in the focused pane is announced. Text that you type is not
  announced a second time when the program echoes it.
- Moving the focus between panes, tabs and windows is announced.
- The scrollback is readable when you scroll to it. Colors and other text
  styles are not reported, and a screen reader cannot change the selection.

### Responsiveness

- Keep the window responsive while a program changes the title, the folder, the
  progress or the mouse shape without a pause. A loop typed at a `cmd` prompt
  froze the window until it ended, because `cmd` sets a title for each command.
- Run such programs faster. Quick title changes are collected for 75 ms, as in
  the macOS app.
- Close a pane without a delay of two seconds while such a program runs in it.

### Installer

- Install GhostWin with `ghostwin-x64-<version>-setup.exe`. It installs for
  the current user without administrator rights, and adds a Start menu entry,
  a `PATH` entry and "Open GhostWin here" in the folder menu of File Explorer.
  The portable ZIP stays available.
- Update by running a newer installer. Open sessions keep running on the old
  version until you close them.

### PowerShell

- Run the script or command of a PowerShell command line such as
  `ghostwin -e powershell.exe -File script.ps1`. Shell integration put its own
  command first, so a prompt opened instead.
- Switches such as `-NoLogo` and `-NoProfile` in `command` now take effect
  together with shell integration.
- Load shell integration in Windows PowerShell 5.1 under its default execution
  policy, which runs no script files, and in PowerShell 7 when the files are
  marked as downloaded. GhostWin does not change the policy of your session.
- Load shell integration when the path to GhostWin contains an apostrophe, as
  in a user folder named `O'Brien`.

### Upstream

- Merge 17 commits from upstream `main` through `18a63623e` (2026-12-18).
- Report an invalid value for a renamed setting such as `scrollback-limit` as
  an invalid value, not as an unknown setting.
- Do not pass an `OSC7577_TOKEN` that GhostWin inherited from the terminal
  that started it to the programs it runs. Programs take this variable to mean
  that the terminal can resume them, which GhostWin cannot.

## win-v1.4.1 — 2026-12-15

### Renamed to GhostWin

- The project is now called GhostWin. The Ghostty name and icon belong to
  the Ghostty project, which this fork is not part of.
- The executable is `ghostwin.exe`, and the portable package is
  `ghostwin-x64-<version>.zip` with a top-level `ghostwin` folder. Update
  shortcuts, scripts and `PATH` entries that name `ghostty.exe`.
- Window, dialog, notification and tray titles say GhostWin, and
  `ghostwin --version` reports that name.
- Nothing about the terminal changed. The configuration stays at
  `%LOCALAPPDATA%\ghostty\config.ghostty`, programs still see
  `TERM=xterm-ghostty` and `TERM_PROGRAM=ghostty`, and the window class
  names that automation tools match (`GhosttyWindow` and the others) are
  the same.
- Shells now receive `GHOSTTY_BIN_NAME`, the executable's name without an
  extension, so the bundled `ssh` wrappers of every shell find the
  executable.
- GhostWin has its own icon: a pale blue ghost inside a blue window. It
  replaces Ghostty's icon on the executable, the taskbar, the notification
  area and notifications, and adds 20, 40 and 64 pixel sizes so the icon
  stays sharp at 125%, 150% and 250% display scaling.

### Upstream

- Merge 254 commits from upstream `main` through `c390e717d` (2026-12-14).
- Draw a typed character sooner. A key press no longer draws a frame before
  the program has answered, in Win32 Input Mode either.
- Blend color emoji correctly at their edges, and show an emoji with a skin
  tone modifier as an emoji of the right width.
- Fix crashes when a window is resized while its scrollback holds rows with
  many combined characters, and an out-of-bounds read of long ones.
- Clear the screen with `clear` or `clear_screen` without leaving a copy of
  it in the scrollback.
- Select the whole line with a triple-click, including its leading and
  trailing whitespace, and move the cursor to the right place when a click
  at a prompt crosses wide characters.
- Skip the `ghostwin +ssh` terminfo install when ssh opens no remote
  terminal, as with `ssh host command` or `ssh -N`, and keep port forwards
  and a configured `RemoteCommand` out of the install connection.
- Answer more status queries from programs: `modifyOtherKeys` state and the
  DEC printer, keyboard, locator, macro and session reports.
- Link only `http`, `https`, `mailto` and `file` addresses in HTML output.
- Reset the pointer shape when a modifier key was released outside the
  window.
- Refresh the bundled color themes.

### Windows Features

- Choose the tab that is selected after the current one closes with
  `window-close-tab-focus`: `right` (the default) or `left`.
- Merge tabs from the tab overview. Select two or more tabs with Ctrl+click
  or Shift+click, then choose **Merge side by side** or **Merge stacked** to
  combine them into one tab with splits. The sessions keep running, and the
  splits inside each tab keep their sizes. (#53)

### Windows Fixes

- Paste dropped files as a paste instead of typing them, so their paths
  reach ConPTY sessions, use bracketed paste when the program asked for it
  and go through paste protection.
- Release every file drop handle, including drops that arrive before a pane
  is ready, drops queued for a closing pane and drops still queued when the
  last window closes. A pending quit is kept.
- Paste Unicode clipboard text whose allocation ends in a stray byte.
- In ConPTY sessions, which use Win32 Input Mode:
  - Send an abandoned key-sequence leader ahead of the key that ended the
    sequence.
  - Deliver text injected by the emoji panel, voice typing, on-screen and
    touch keyboards and automation tools.
  - Keep keys bound to `ignore` out of the program.
  - Clear the selection when typing, and close a pane whose program has
    exited on the next key. Caps Lock, Num Lock and Scroll Lock do neither.
    (#26)
  - Keep key-ups, text and dead keys in step with key sequences.
  - Honor `mouse-hide-while-typing`.
  - Keep Win32 Input Mode and focus reporting after Reset Terminal. (#43)
  - Report Right Shift as the right Shift key, and type Unicode text that is
    injected while Alt is held.
  - Perform bindings on modifier keys, such as `shift+left_shift`. A
    `catch_all` binding now matches modifier presses too, as on other
    platforms. (#44)
  - Send key-ups for the keys still held when a pane loses focus. (#44)
  - Encode a key once when the program turns Win32 Input Mode on or off while
    the key is handled. (#44)
  - Hold key and text messages that a binding's dialog dispatches until the
    binding has finished. (#44)
- Count `goto_tab:N` from 1, so Alt+1 selects the first tab, and select the
  last tab for a number past it. (#49)
- Settle key sequences outside Win32 Input Mode too. A dead key used as a
  sequence leader is released when a binding discards the sequence, and
  still applies to the next key when the sequence is written out, including
  by `end_key_sequence`. (#44, #56)
- Copy text to the Windows clipboard with CRLF line endings, so classic edit
  controls and CRLF-splitting tools keep its line breaks. Kitty clipboard reads
  still return the text with LF. (#41)
- Resolve clicks, selections and scrolling at the position of their mouse
  message, not where the pointer is when Ghostty handles them. (#28)
- Report the back and forward side buttons of a mouse as those buttons, not as
  wheel steps, so programs that read the mouse no longer scroll. (#59)
- Keep the pointer hidden while typing when Windows sends a mouse move without
  movement, for example when a window appears or resizes under it. (#40)
- Release a mouse button whose button-up a paste confirmation took, so the
  selection and drag reports stop following the pointer. (#39)
- Keep clicks on the search bar outside its text box, and right, middle and
  side-button clicks on the command palette, out of the terminal. They no
  longer start a selection or send a mouse report near the top-left cell,
  and a click on the search bar's padding or match count keeps the search
  open. (#50)
- Destroy the window of a closed split or tab once its renderer has stopped,
  instead of keeping it hidden until the whole window closes. A window kept
  open for days no longer accumulates hidden pane windows against the
  per-process window and GDI handle limits. (#51)
- Report a key release under the kitty keyboard protocol only when the
  program received the key's press, including the keys of a key sequence and
  keys that an `ignore` binding drops. (#42)
- Keep a pane, tab or window open until the key, click or IME commit
  delivered to it has been handled. A close requested by a binding, or by a
  program that exits while a dialog such as the unsafe-paste confirmation is
  open, no longer uses freed panes. (#22, #24, #25, #27, #37, #38)

### Testing and Development

- Build and publish releases in CI. Every change on `main` that passes
  Windows CI is published as the rolling `tip` pre-release. The Windows
  Promote workflow turns the newest `main` into a stable release in one
  step, and a `win-vX.Y.Z` tag pushed by hand still creates a draft for a
  maintainer to publish. Each release carries `SHA256SUMS.txt` and an
  `update.json` manifest, and its files have a build provenance attestation
  that `gh attestation verify` checks.
- Write ZIP entry names with forward slashes on every packaging host.
- Keep LF line endings in the shell integration scripts of packages built in
  CI. The first tip builds had CRLF, which bash and zsh in WSL cannot read.
- Fix builds that failed with `PathAlreadyExists` in the theme and ConPTY
  download steps after the Zig cache had been restored from an archive, as
  CI does. This had failed the release build on `main` twice.
- Stop the cache guard from failing with `InvalidProcessAncestry` when
  Windows has given the process ID of an exited parent to a later process.
  The guard's own test failed this way on a hosted runner, and a build in
  such a shell skipped cache pruning.
- Print the upstream Ghostty version a build is based on in `ghostwin +version`.
- Keep pruned Zig cache entries within 6 GiB (`GHOSTTY_ZIG_CACHE_LIMIT_MIB`).
  `install-dev.ps1` keeps the three most recent builds, and
  `test/win32/run_unit_tests.ps1` stages unit-test runs in `%TEMP%` and
  removes them afterwards.
- Skip the inspector test without OpenGL 3 and the bell test without an audio
  device, so Windows CI passes on hosted runners again.
- Retake composition captures when the foreground changes, read scrollback
  exports only after Ghostty closes them, publish visibility-test requests
  with an atomic rename, and bypass the execution policy for the opacity
  test script.
- Test ordinary clipboard pastes, including producers that offer only
  `CF_TEXT`.
- Download the pinned ConPTY package through an `http://` proxy, which always
  failed with HTTP 400, or take a local copy named by `GHOSTTY_CONPTY_NUPKG`.
  Both are checked against the pinned SHA-256. (#29)
- Run the private-station clipboard tests in Windows CI, and test pasting
  copied files and releasing queued drops while a quit is pending. (#33)
- Remove the `%TEMP%` directories of passing app tests; a failing test keeps
  its directory and prints its path. (#30)
- Bound unit-test runs with `run_unit_tests.ps1 -TimeoutSeconds`, end a test
  that is still running when the script stops, and remove stages older than a
  day. (#32)
- Skip the focus and clipboard tests at the lock screen, check for held
  modifiers before the tab-overview test posts its keys, and remove
  `test_ime.ps1`, which could not reach the terminal. (#45)
- Load `test/win32/owned_windows.ps1`, which the window lifecycle and
  scrollback compression tests share, under PowerShell 7 as well as Windows
  PowerShell 5.1. A `-Dtest-filter` for a test in `Clipboard.zig`,
  `ClipboardMime.zig` or `UntrustedUrl.zig` now builds that test instead of
  an executable without it. (#52)
- Test the core key handling without a window: bindings, key sequences,
  kitty key release reports and the key that closes an exited pane. The
  tests run in the Windows unit suite and, with the stub runtime of
  `-Dapp-runtime=none`, natively on Linux. (#33)
- Format with `zig fmt --exclude zig-pkg`, so fetched package sources stay
  untouched, and list the harness cases without a build. (#35)

## win-v1.4.0 — 2026-11-24

Ghostty for Windows 1.4.0 ships as a portable x64 ZIP. It is based on
upstream Ghostty `v1.4.0` (`83fb95624`) and includes 456 subsequent
upstream commits through `167acf0c4`. The Windows release adds rich
clipboard support, live pane dragging, the native inspector and
PowerShell SSH integration. [Windows verification](ROADMAP.md#candidate-verification)

### Upstream

- Merge 456 commits from upstream `main` through `167acf0c4` after the
  1.4.0 release. The development tree now tracks `1.4.1-dev` and requires
  Zig 0.17.1.
- Add DEC column insertion/deletion and horizontal index operations. Pull in
  fixes for soft wraps, prompt marks, Kitty graphics and snapshot restoration,
  plus the independently versioned libghostty-vt C API.
- Merge the final 73 upstream commits after `f54340ad7`, including fixes for
  zero-sized and oversized tmux panes, scrollback cursor style/hyperlink
  lifetime, erased-history image placements, C1 sequence continuations,
  canceled graphics commands, and shell working-directory injection.
- Update z2d to 0.13.0 and refresh the bundled theme collection.
- Sync 733 upstream commits through `f54340ad7` (2026-10-21), including terminal,
  Kitty graphics/render-state, snapshot, paste-protection, and libghostty-vt updates.
- Add opt-in program-requested resizing (CSI 8 t), DECSTR soft reset,
  screen-size and DEC/xterm checksum reporting, and additional keyboard encodings.
- Preserve Kitty images, placements, and pixel data in snapshots; expand
  graphics render-state, animation, and libghostty-vt APIs, including `vt_write_until`.
- Fix wide-character selection/resize behavior, scrollback pruning and search,
  and initialization cleanup. Treat carriage returns as unsafe paste content
  and harden image file loading and memory limits.
- Migrate the shared code to Zig 0.17.0 and update Unicode data to version 18.

### Windows Fixes and Adaptations

- Open the config file in a native Windows editor with `ghostty +edit-config`.
  Honor `VISUAL` and `EDITOR`, preserve quoted arguments, and return the
  editor process's exit code.

- Route notification clicks to the pane that sent the message. Replace
  repeats within each pane and withdraw its notifications on focus or close.

- Honor bell settings for system and custom audio, per-pane volume, taskbar
  attention, titles and borders. Clear visual alerts on focus and input.

- Set or clear a tab color from its context menu. Colored tabs keep their
  indicator across reordering, detaching and changes of theme.

- Add Split Left, Split Up, and Close Split to the terminal pane context
  menu. Closing a pane follows its running-process and read-only policy.

- Add a native WGL window for the shared terminal inspector, including
  input, redraw, DPI changes and terminal shutdown.
- Populate the command palette from each pane's configured entries and
  searchable live sessions. Edit and clear pane, tab and window titles
  independently.
- Apply the configured fill and opacity to inactive split panes in the
  Windows presenter, including transparent windows.
- Honor the configured grid and initial fullscreen or maximized state on
  new windows. Keep the outer window size when adding a tab or split.
- Center partial-width and partial-height quick terminals on their selected
  monitor edge. Set `GHOSTTY_QUICK_TERMINAL=1` in their child shells.
  Honor `scrollbar=never` at startup and on reload.
- Restore the selected pane when cycling normal windows. Honor split zoom
  during navigation, and confirm app-wide quit across running sessions.
- Forward SSH environment variables, install remote terminfo, and add the
  Ghostty binary directory to PATH when the corresponding PowerShell shell
  integration features are enabled. Preserve console attachment and exit
  codes when invoking CLI actions from the GUI subsystem build.
- Switch the session appearance from the command palette or a
  `set_window_theme` key binding. The override applies to existing and new
  windows and survives configuration reloads until reset with `config`.
- Include the updated upstream themes on Windows. Use the displayed names
  without a colon for Analog Heartbeat Phosphor, Neon Raincheck After Hours,
  and Paper Crane Midnight Ink.
- Close a tab and all its splits with a middle-button press on the tab strip,
  without selecting inactive tabs first. Use the existing split-aware close
  confirmation for both middle-click and the tab's X button.
- Restyle the standalone tab strip with equal-width tabs, centered Segoe UI
  titles, theme-derived selection colors, and right-side hover close buttons.
  Keep the native Windows caption and separate tab row.
- Publish Unicode text, CF_HTML and PNG together with MIME-named formats
  such as JSON, JPEG and custom binary data. Preserve exact byte lengths,
  including trailing zero bytes, and supply a bitmap for native image consumers.
  Rejected transactions preserve the previous clipboard.
- Share primary selection across the app's panes and windows. Selection
  paste, middle-click and explicit OSC selection requests use this buffer.
- Enable Kitty mode 5522 paste events with one-time reads. Clipboard
  permission dialogs show text previews and image thumbnails and support
  remembered grants for applications that supply a session password.
- Bound Unicode clipboard reads to the allocation size and reject malformed
  or unterminated text before converting it.
- Resolve surface identity again after close confirmation so a child exit
  during the dialog cannot leave a stale surface pointer.
- Report hidden and restored window visibility to the terminal core, including
  quick terminals and split zoom, without waking panes that remain hidden.
- Discard canceled or aborted graphics/glyph commands in the application
  stream handler as well as the terminal library.
- Strip control characters from PowerShell working-directory and title
  reports, including provider and PSDrive names, while preserving Unicode.
- Honor the core's `cursor:blink` and `cursor:steady` shell feature values
  in PowerShell, including cursor restoration when accepting a command.
- Parse native OpenSSH CRLF destination reports correctly and omit Unix
  socket multiplexing options on Windows during terminfo installation.
- Update all Windows executable version resources to 1.4.0.0.
- Apply background opacity through GPU-backed DirectComposition, preserving
  opaque text, cursors, explicit cell backgrounds, dividers, and title editors.
- Propagate opacity reloads and forced-opaque toggles across hidden tabs,
  splits, detached tabs, new windows, and the quick terminal.
- Share terminal opacity and blur with the tab strip while keeping labels and
  controls opaque; hide and move the strip with its owning window.
- Prefer untinted Windows blur-behind so dark themes avoid Desktop Acrylic's
  added wash. Check API failures and retain OS-tinted Acrylic as a fallback.
  Positive numeric blur values request the same OS-controlled blur radius.
- Retain outgoing tab content until the incoming GPU frame is presented at
  its final client extent, then switch child-window visibility together.
- Recover failed composition frames through the existing bounded WGL
  context-recovery path, with an opaque fallback for unsupported interop.
- Honor read-only mode for Win32 keyboard and IME input packets.
- Preserve search, command-palette, and link-preview window ownership when
  detaching tabs, and keep popup destruction from invalidating a live terminal.
- Retain fractional movement during precision scrolling and honor disabled
  mouse reporting when deciding whether links can be hovered.
- Ignore echoed Glyph Protocol and Kitty clipboard status replies, preventing
  reply loops, accidental glyph clearing, and clipboard transaction replacement.
- Refresh link hover when Ctrl/Shift change, including Win32 input mode, so
  releasing a link-opening shortcut restores the cursor and clears its preview.
- Reset stale mouse tracking at the integrated zsh prompt after an SSH
  disconnect or crashed application. Share shell integration metadata with WSL
  and add a history-preserving **Reset Mouse Reporting** command for recovery.
- Ignore echoed device-attribute and keyboard-protocol responses instead of
  answering them repeatedly, preventing escape-sequence input loops when an
  SSH disconnect leaves terminal echo enabled.
- Bundle the pinned Microsoft ConPTY console host so Windows' older built-in
  host cannot generate its own query/reply loop before Ghostty sees the data.
- Add a native searchable tab overview through `toggle_tab_overview` and the
  command palette, with Unicode filtering, keyboard switching, DPI scaling,
  and whole-tab closing that confirms running processes across all splits.
- Validate popup parent classes before reading Surface userdata, preventing
  terminal keyboard events from interpreting a Window pointer as a Surface.
- Signal and close Windows reader quit pipes with native handle APIs, avoiding
  stalled session shutdown and the resulting final-window cleanup failure.
- Migrate Windows-specific code, CI, and packaging to Zig 0.17.0
  (`-Doptimize=fast` for releases).
- Retain Windows SEH unwind metadata in stripped releases so MinGW's runtime
  remains buildable.
- Adapt Windows WGL to upstream's shared-device and render-thread resource
  lifecycle while retaining bounded shutdown and GPU-context recovery.
- Avoid holding the terminal lock while synchronously resizing ConPTY, which
  otherwise prevents its output reader from draining a resize repaint.
- Support opt-in CSI 8 t window resizing with DPI scaling, zero-dimension
  preservation, monitor limits, and fullscreen/tab/split guards.
- Validate untrusted terminal links before dispatch: allow HTTP(S)/mailto,
  confirm custom schemes, and block untrusted paths/file URLs.
- Fix URL-opening freezes by deferring shell dispatch until the click handler
  releases the renderer lock; free queued requests during shutdown (PR #12).
- Honor `auto-update=off` for startup checks while keeping explicit manual
  checks available. Harden persisted timestamps against invalid, future, and
  overflowing values without bypassing the automatic-check rate limit (PR #11).
- Fix Windows PowerShell 5.1 integration emitting literal `e` instead of ESC
  in prompt, title, working-directory, and cursor control sequences.

### Testing and Development

- Add an HWND-scoped tab-strip regression covering opaque, translucent, and
  light windows without desktop-global input.
- Require a clean annotated `win-vX.Y.Z` tag for production packages. Validate
  the executable version, all PE version fields, required resources, and the
  flattened portable layout; include the project MIT license in the ZIP.
- Add packaging regression checks to Windows CI and exercise payload
  validation under both Windows PowerShell 5.1 and PowerShell 7.
- Add clipboard ownership/failure and modal-lifetime regressions without
  replacing the desktop clipboard, plus canceled-command, OpenSSH CRLF, and
  PowerShell prompt-injection coverage.
- Automatically prune stale development cache entries before compilation
  under a build guard, and warn about local cache growth on development builds.
- Add an HWND-scoped native composition regression using desktop pixel
  captures for opacity, blur, tab transitions, and window lifecycle behavior.
- Add focused input and popup-lifetime regressions, and extend the bounded
  reply-feedback test to glyph and clipboard replies without clipboard access.
- Add the phased Windows feature roadmap with explicit completion criteria
  and security gates for file links and protected input.
- Add native tab-overview tests and an end-to-end test limited to validated,
  test-owned HWNDs; no desktop-global input is needed.
- Verify both debug and stripped release builds in Windows CI.
- Add a no-input PowerShell integration regression test under Windows
  PowerShell 5.1 and PowerShell 7, capturing actual VT output in memory.
- Add `test-build` to compile Zig tests without executing a foreign-target
  runner; document local Windows test staging with reference fixtures.
- Disable global-input integration tests on shared desktops by default; the
  program-resize test uses a controlled child/file handshake without keyboard input.
- Refresh configuration paths, shortcuts, portable integration instructions,
  Zig optimization names, and the shared-code upstream-merge checklist.

## win-v1.3.0 — 2026-09-01

Upstream sync (1,248 commits from `ghostty-org/ghostty` main, through
`20abdb50a`) plus new Win32 actions and a stability pass focused on GPU,
thread, and sleep/resume failure modes.

### Added
- Files copied in Explorer can be pasted into the terminal as space-separated,
  quoted paths. File drops and clipboard paste share the same hardened path
  conversion.
- Win32 support for editing the configuration, exporting terminal I/O, setting
  surface/tab/window title overrides, moving tabs, and moving live tab trees
  into new windows.
- Automatic WGL context recovery after a GPU driver reset, driver update, or
  context loss during sleep/resume. Terminal and background images are
  re-uploaded from CPU-side state after recovery.
- Windows virtual-memory discard support for upstream scrollback compression,
  allowing inactive pages to release physical memory.

### Changed
- The shared core now follows upstream through `20abdb50a` and requires Zig
  0.16.0 for development and release builds.
- Clipboard completion uses the upstream MIME-aware API, including support for
  the new clipboard and terminal snapshot modes.
- Portable packaging now fails fast on missing resources, stages files within
  the repository, and verifies the bundled resource sentinel.

### Fixed
- Renderer, terminal I/O, and search mailbox writes are bounded so a wedged GPU
  call cannot freeze every Ghostty window. Closing a wedged surface also uses
  bounded joins and preserves state still reachable by detached threads.
- Windows read threads exit cleanly on broken pipes and other ConPTY shutdown
  errors instead of reaching undefined behavior in release builds.
- Surfaces repaint after system resume, and renderer occlusion updates are
  deduplicated so resize activity cannot fill the renderer mailbox.
- Toggling from transparent to opaque repaints immediately instead of waiting
  for a later focus or expose event.
- The Win32 integration harness only cleans up its dedicated `ghostty-test`
  executable and validates owned window handles, preventing tests from closing
  a developer's running Ghostty session.

## win-v1.2.0 — 2026-07-02

Upstream sync (264 commits from `ghostty-org/ghostty` main, through
`e1d31deaa`) plus a macOS-parity feature batch driven by a full audit of the
Windows apprt against the macOS app, hardened by an adversarial review pass.

### Fixed
- **CJK IME input works again.** The message loop's `TranslateMessage` skip
  (a dead-key fix) also swallowed `VK_PROCESSKEY`, so the IME never received
  its keys and Chinese/Japanese/Korean composition never started. IME-claimed
  keys are now exempt from the skip.
- **Clipboard security guards were silently bypassed.** Paste-protection and
  OSC 52 read/write authorization now actually prompt: `clipboardRequest`
  completes with `confirmed=false` first and shows a confirmation dialog on
  `UnsafePaste`/`UnauthorizedPaste`; `setClipboard` honors the confirm flag.
  The dialog no longer holds the system clipboard open, and the surface is
  re-resolved by id after the modal loop (a child exiting mid-dialog could
  otherwise use freed memory).
- AltGr layouts (German `@`, `[`, …) no longer encode as C0/CSIu control
  sequences: the synthesized Ctrl+Alt is stripped from the encoded mods when
  AltGr produced printable text.
- Whole-window close (title-bar X, Alt+F4, `close_window`) now shows one
  aggregate confirmation when any tab still has a running process.
- `window-position-x/y` is honored only when both are set (a partial config
  previously created the window off-screen).
- libghostty-vt: selection gesture click-repeat timing was broken on Windows
  (raw nanoseconds stored as QPC ticks); double/triple-click detection via
  the C API now works. Regression test added.
- Right-click context menu no longer leaves the core's right-button state
  stuck pressed; minimized windows actually stop rendering; IME preedit is
  cleared on focus loss and survives commit+recompose messages; search-bar
  DPI changes no longer leave a deleted font on the match-count label.

### Added
- Inline IME preedit: the composition renders underlined at the cursor (the
  default floating composition box is suppressed); candidate window follows
  the cursor.
- Taskbar progress for OSC 9;4 progress reports via `ITaskbarList3`
  (remove/set/error/indeterminate/pause, gated on `progress-style`).
- Surface right-click context menu (Copy / Paste / Select All / Split
  Right / Split Down / Reset Terminal).
- Command-finished notifications honoring `notify-on-command-finish`,
  `-after`, and `-action` (bell and/or desktop notification with duration
  and exit code).
- Search bar match counter ("3/17") driven by `search_total` /
  `search_selected`.
- Desktop notifications are click-to-focus: clicking the balloon raises and
  focuses the originating tab.
- `window-theme` honored for the title bar (dark / light / system / auto),
  with the caption tint reserved for the luminance-derived themes.
- Global hotkeys generalized to every `global:`-flagged keybind, re-registered
  on config reload.
- `background-blur`: acrylic-style DWM blur behind translucent windows.
- Resize overlay (columns × rows) honoring `resize-overlay`, `-position`,
  and `-duration`.
- Hovered-URL preview bubble at the bottom-left of the surface.
- User-defined `command-palette-entry` commands in the command palette.
- X1/X2 (back/forward) mouse buttons delivered to the terminal.
- `window-decoration = none` creates a borderless (still resizable) window.
- Renderer occlusion wired to tab switches, split zoom, and window
  minimize/restore — hidden surfaces stop rebuilding frames.
- A warning notification when the renderer reports an unhealthy state.

## win-v1.1.0 — 2026-05-17

Upstream sync (63 commits from `ghostty-org/ghostty` main, through
`e90b7c9fa`) plus a batch of Win32 input/UX fixes that surfaced during
parity testing against the macOS app.

### Added
- Themed scrollbar replaces the native white `WS_VSCROLL`. Painted in the
  terminal's foreground/background colors via a layered popup overlay
  (`UpdateLayeredWindow` with per-pixel alpha) composited above the OpenGL
  surface. Honors the OS "Always show scrollbars" accessibility setting:
  overlay (auto-hide on idle) by default, always-visible when the OS prefers
  it; mode switches live without a Ghostty restart. Mouse drag, hover, and
  page-click work; clicks fall through to the terminal when the scrollbar
  is hidden.

### Fixed
- Alt-modified keybindings (`Alt+-`, `Alt+\`, `Alt+letter`, …) no longer
  ring the system bell on press. `TranslateMessage` synthesizes a
  `WM_SYSCHAR` after every `WM_SYSKEYDOWN` with a printable character,
  and forwarding `WM_SYSCHAR` to `DefWindowProc` was treating it as an
  unmatched menu accelerator and triggering `MessageBeep`. The keystroke
  itself is dispatched in `WM_SYSKEYDOWN`, so the new `WM_SYSCHAR`
  handler simply consumes the message.
- JIS keyboard layout no longer drifts to a US-like mapping inside
  applications that use Win32 Input Mode (notably Claude Code's prompt
  via ConPTY): `@` becoming `` ` ``, `[` becoming `]`, `]` becoming `\`,
  etc. The trigger was `ToUnicode` returning -1 for a dead key and
  ghostty leaving the buffered dead character in the kernel's per-thread
  keyboard state. Subsequent `ToUnicode` calls then composed against
  that residue, producing wrong characters until ghostty exited — the
  damage even survived a `claude -c` restart because the state lives in
  ghostty's process, not Claude's. The fix drains the dead-key state
  after detecting it (mirroring wezterm's
  `KeyboardLayoutInfo::clear_key_state`) and surfaces the dead character
  itself as the `Uc` field so the application still sees the keystroke.
  Both `ToUnicode` call sites now also skip modifier-only VKs (Shift,
  Ctrl, Alt, Win, lock keys), which never produce a character on their
  own and are another way to perturb the per-thread state.
- Ghostty no longer freezes after extended use under heavy ConPTY output
  (notably while a long Claude Code task streamed through the terminal).
  The UI thread was deadlocking inside `oleacc!CAccessible::QueryInterface
  -> SleepConditionVariableSRW`: every cross-pane focus transition caused
  oleacc to destroy the outgoing surface's MSAA AccWrap synchronously
  inside `DefWindowProc`, the destructor re-entered our WindowProc via
  `SetFocus` -> `user32!ImeSystemHandler` -> `oleacc!CreateClient`, and
  the resulting COM marshaling waited for a reply that the same UI thread
  needed to pump. Each split being its own `WS_CHILD` HWND (vs.
  wezterm/rio's single-HWND model) is what wedged the round-trip. Both
  `surfaceWndProc` and `windowWndProc` now return `0` from
  `WM_GETOBJECT` for `OBJID_CLIENT`, opting out of the default oleacc
  proxy entirely. We don't expose terminal-cell-level accessibility
  today, so the only thing this disables is the generic window-frame
  proxy a screen reader would otherwise see; once a proper IAccessible
  / UI Automation provider lands, it can be returned here via
  `LresultFromObject` instead.
- Dead-key composition now works correctly on pt-BR ABNT2 and other
  layouts with dead keys (`~`+`a` → `ã`, `´`+`e` → `é`, `^`+`o` →
  `ô`). The root cause was `TranslateMessage` being called before
  `DispatchMessage` for terminal surface windows: its internal
  `ToUnicodeEx` mutated the thread's per-queue dead-key state before
  `handleKeyEvent`'s own `ToUnicode` call, so dead keys composed with
  themselves instead of the following character. The fix skips
  `TranslateMessage` for surface windows (discriminated by class atom);
  `ToUnicode` in `handleKeyEvent` is now the sole consumer of the
  dead-key state. The same race in the Win32 Input Mode path (used by
  PowerShell + PSReadLine) is fixed by the same change: `~`+`a` in a
  PowerShell prompt now correctly produces `ã`. Edit controls (search
  bar, command palette, tab rename) are unaffected and still receive
  `TranslateMessage`.
- `shift+5`, `ctrl+u`, `ctrl+d`, `ctrl+f`, arrow keys, and `enter` no
  longer drop their effective character when typed into applications
  that use Win32 Input Mode (notably Claude Code's prompt via ConPTY):
  on a JIS layout `shift+5` was arriving as `5` instead of `%`. The
  trigger was Claude enabling kitty-keyboard / modifyOtherKeys on top
  of Win32 Input Mode, after which `core_surface.keyCallback` would
  encode the keystroke through the legacy/kitty path *and* return
  `.consumed` — the apprt then suppressed its own
  `\x1b[Vk;Sc;Uc;Kd;Cs;Rc_` sequence, so the receiving app only ever
  saw the core encoding (a kitty-kbd CSI for `shift+5` that Claude
  rendered as `5`). Win32 Input Mode is the apprt's exclusive wire
  format, so `Surface.encodeKey` now short-circuits whenever DEC mode
  9001 is active. Bindings still fire (binding lookup runs before
  `encodeKey`); modifier release tracking still works.
- `toggle_background_opacity` state now propagates to newly created
  windows. Toggling a window to opaque and then opening a new window
  via `new_window` no longer drops the new window back to the
  configured `background-opacity`. Mirrors macOS behavior from upstream
  `#11583`.
- Global keybindings now fire from inside the inline tab rename / search
  bar / command palette Edit controls. Previously the Edit ate
  Ctrl-modified keystrokes so e.g. `Ctrl+Shift+P` while renaming did
  nothing; now those bubble up to the surface (the popup is dismissed
  first, the action then runs). `Ctrl+A/C/V/X/Y/Z` without Shift still
  stay with the Edit as text-editing shortcuts.
- Inline tab rename now commits on focus loss (clicking on the
  terminal, Alt+Tab, etc.) instead of silently reverting — matches
  Win32 inline-edit convention used by Explorer file rename and the
  Edge tab rename. `Enter` still commits explicitly, `Esc` cancels.
- Inline tab rename Edit displays the real tab title cleanly. It was
  showing trailing box glyphs because the Edit was given a pointer to
  the raw 256-`u16` buffer and `CreateWindowExW` read uninitialized
  memory past the title looking for a NUL terminator.
- Clicking on the terminal now actually takes keyboard focus.
  `WS_CHILD` surface windows don't auto-focus the way top-level
  windows do, so without an explicit `SetFocus(hwnd)` on
  `WM_LBUTTONDOWN`/`WM_RBUTTONDOWN`/`WM_MBUTTONDOWN` a sibling popup
  edit (rename, palette, search) kept focus and the click did nothing
  visible.
- Command palette and search bar now auto-dismiss when their Edit
  loses focus — clicking elsewhere in the terminal, switching to
  another app via Alt+Tab. Matches popup UX in VS Code (command
  palette) and Edge/Chrome (find bar). `Esc` still dismisses
  explicitly. Clicking a palette item still executes it normally;
  the popup doesn't take focus on click, so the Edit retains focus
  through item selection.

## win-v1.0.1 — 2026-04-29

### Added
- Horizontal scroll support via WM_MOUSEHWHEEL.
- File drag-and-drop onto a terminal pastes the file path(s), quoting if
  whitespace is present.
- `present_terminal` action now restores+focuses the window.
- `mouse_visibility` action toggles the cursor via SetCursor(NULL).
- `command_finished` flashes the taskbar button on non-zero exit when the
  window is unfocused.
- `float_window` action sets/clears WS_EX_TOPMOST.
- `toggle_visibility` hides/shows all top-level windows.
- `size_limit` action enforces minimum/maximum window dimensions via
  WM_GETMINMAXINFO.
- `color_change` (OSC 10/11) updates the class background brush so the
  resize-flash matches.
- `ring_bell` now also flashes the taskbar when the window is unfocused.
- Confirm-close dialog when programmatically closing a tab while a shell
  command is running.
- Built-in `ghostty.ico` is used for the window icon and tray notifications
  (was the generic Windows app icon).
- New windows cascade 30px from the most recently created window.
- Build option `-Dwindows-console=true` keeps stderr visible in release
  builds for debugging.
- Title-bar color tracks the configured background on Windows 11 22H2+
  (DWMWA_CAPTION_COLOR), and dark/light chrome is chosen by background
  luminance instead of being hardcoded dark.
- Title-bar chrome refreshes on config reload.
- Clicking the update-available balloon opens the GitHub releases page
  in the user's default browser.
- Update-check requests are rate-limited to once per hour via a
  persisted timestamp at `%LOCALAPPDATA%/ghostty/update_check_at`.
- VS_VERSION_INFO resource is filled in (Explorer → Properties → Details
  shows real values; signtool tooling has version metadata to attach).
- Application manifest declares UTF-8 active codepage, longPathAware,
  and supportedOS GUIDs for Windows 7 through 11.
- `test_window_size_config` now hard-fails (was non-blocking) if the
  configured window width didn't take effect.
- `test_resize` is a real test (was permanently SKIPPED).
- `ghostty_test.sh` pre-kills leftover processes and retries the exe
  copy once, eliminating intermittent EBUSY in batch runs.

### Changed
- Update-check version source is now `build_config.version` (set by the
  win-v git tag at build time) instead of a hardcoded constant that drifted
  every release.
- Build accepts `win-vX.Y.Z` tags as a separate version namespace from
  upstream's `vX.Y.Z` (which still must match `build.zig.zon`).
- Manifest declares UTF-8 active codepage, longPathAware, and supportedOS
  for Windows 7-11.
- All Win32 bindings use `callconv(.winapi)` instead of `callconv(.c)`.
  Identical ABI on x64 today; correct WNDPROC type, future-proof for x86.
- DirectWrite locale fallback chain widened: en-US, en-us, en-GB, en before
  index 0.
- DragDropFiles, FlashWindowEx, ShowCursor, GetSystemMetrics,
  SetClassLongPtrW, SIF_TRACKPOS bindings added.
- DrawTextW binding moved from `gdi32` to `user32` (correct DLL).

### Fixed
- C1: `cleanupAllSurfaces` was deinit'ing a local copy of each SplitTree,
  leaving stale arena pointers; now deinits in place and resets the slot
  to `.empty`.
- C2: A `closing` flag is now set before posting WM_CLOSE for the last
  tab; queued mouse/keyboard events are dropped while it's set so they
  can't allocate into a window about to be freed.
- C6: Packaging now includes `share/terminfo/ghostty.terminfo` (the
  resourcesDir sentinel on Windows). Without it, fresh ZIP installs
  silently failed to load themes.
- C7: Update-check version is now passed via heap pointer through
  WPARAM/LPARAM instead of a static buffer with no fence.
- DirectWrite no longer panics when the factory or system font collection
  is unavailable (Wine, restricted SKUs); discovery returns empty and
  callers fall back to bundled JetBrains Mono.
- ToUnicode scancode mask was 0x1FF; including bit 24 (extended-key flag)
  produced wrong translations for AltGr layouts.
- Palette `scroll_offset @intCast` could panic when the popup was too
  small to render any items.
- IME `ImmGetCompositionStringW` byte length now uses `@divTrunc` with
  parity check instead of `@divExact` (which would panic on odd input).
- `high_surrogate` buffer is cleared on focus loss and IME composition
  start so a stray surrogate can't pair with the next character key.
- `selectTab(_)` clamps the discriminant non-negative before `@intCast`.
- `tab_rects` is zero-initialized so input handlers reading it before
  the first WM_PAINT see a no-match instead of stack garbage.
- `moveTabTo` now cancels any in-progress tab rename.
- `paintTabBar` brush failures no longer skip the geometry update at the
  bottom of the loop (was piling subsequent tabs on top of the failed
  one).
- `QuickTerminal.onWindowDestroyed` unconditionally KillTimers the
  animation timer.
- Search/palette popup fonts are rebuilt on DPI change.
- Multi-button mouse capture: SetCapture/ReleaseCapture only run on the
  0→nonzero and nonzero→0 transitions of a button-mask.
- `show_child_exited` MessageBoxW now actually formats the exit code
  into the body text instead of building it and discarding.
- Desktop and update notifications use distinct (uID, timer-id) pairs so
  one's auto-cleanup doesn't NIM_DELETE the other's icon.
- `paintPalette` font and bg brush are cached for the popup lifetime
  instead of allocated per repaint.
- Process HANDLE in `Command.zig` is now `CloseHandle`d on deinit.
- Several upstream features that had been dropped during past merges
  (R1-R9 in the audit) were restored: `GHOSTTY_SURFACE_ID` env var, the
  `processLinks` renderer-state mutex, `semantic_prompt_boundary` in
  link detection, `middle-click-action` config option, default `move_tab`
  keybinding, DECBKM mode 67, macOS-only scroll magnitude flooring,
  `freetype_windows` backend variant, the `GHOSTTY_ENUM_TYPED` macro and
  `GHOSTTY_MODE_REPORT_MAX_VALUE` sentinel.

## win-v1.0.0 — 2026-03-31

Initial public release.
