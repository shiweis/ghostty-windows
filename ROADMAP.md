# Windows Feature Roadmap

Close the remaining Windows UI and distribution gaps while keeping the shared
terminal core aligned with upstream. The tab overview, the inspector and
session undo and redo have shipped. Keep security restrictions until a tested
replacement is available.

The remaining work comes first. None of it has a release date. The
[1.4 release audit](#14-release-audit) records what was verified for 1.4.0.

## Distribution

Status: phases 1, 2 and 4 are done. Phase 5 is prepared, and phase 3 waits for
the signing service.

The [distribution design](docs/superpowers/specs/2026-12-14-windows-distribution-design.md)
describes each phase. The updater and the package-manager listings need the
installer. Signing needs only phase 1.

- [x] **Phase 1: release channels.** CI builds the rolling `tip` pre-release
  from `main` and the stable releases, with checksums, an update manifest and
  a build attestation. See [Releases](DEVELOPMENT.md#releases).
- [x] **Phase 2: per-user installer.** An Inno Setup installer that needs no
  administrator rights, alongside the portable ZIP. Updating does not close a
  running session, and uninstalling keeps the user's configuration. Tip builds
  have it now, and stable releases after 1.4.1. See
  [Installer](DEVELOPMENT.md#installer).
- [ ] **Phase 3: code signing.** Sign the executable and the installer of
  stable releases. Tip builds stay unsigned. The signing service has to accept
  the project first.
- [x] **Phase 4: updater.** Follow the stable or tip channel, and download,
  verify and install an update for an installed copy. Checking and notifying
  stays the default. Tip builds have it now, and stable releases after 1.4.1.
- [ ] **Phase 5: winget and Scoop.** List stable releases on both and keep the
  listings current. The manifests for `shiweis.GhostWin` and `ghostwin` are
  ready and tested in CI. They can be submitted once a stable release has the
  installer. See [Package managers](DEVELOPMENT.md#package-managers).

MSI, MSIX and Microsoft Store packages are not planned.

## Screen reader access

Status: done on `main`, and in stable releases after 1.4.1. See
[Since 1.4.0](#since-140).

- Check it with Narrator and NVDA, and on a display at 150% scaling. The
  automated test uses its own client, and ran at 100% scaling only. Unit tests
  cover the rectangles at 150%.
- Report text attributes, such as colors, if screen reader users need them.

## Live tab thumbnails

Status: planned. The tab overview shows a searchable list of titles.

- Add live thumbnails to the title list. Verify previews after tab reorder,
  detach and closure, including at different monitor DPIs.

## Window state restoration

Status: planned. `window-save-state` is implemented only in the macOS app.

- Save the windows, tabs, split layouts and working directories at quit and
  restore them at the next launch, as the configuration value asks.
- A restored pane starts a new shell; its earlier process is gone.

## Restricted file links

Status: security design required.

- Design confirmed local-document opening through an explicit viewer before
  considering broader path or `file:` URL support.
- Validate the final target, including shortcuts, reparse points, device and
  network paths, alternate data streams, and replacement races.
- Keep arbitrary shell dispatch blocked; extension checks alone are not a
  safe file classification policy.
- Add adversarial regression coverage before relaxing the current policy.

## Platform constraints

- `secure_input`: do not add a normal-window toggle that promises macOS-style
  keyboard protection. A separate protected input desktop would require its
  own threat model and user-experience design.
- CSI 8 t resizing is already opt-in. Test supported ConPTY versions and
  investigate upstream improvements, but do not promise delivery of requests
  ConPTY consumes before Ghostty receives them.
- CLI window-control IPC and the on-screen keyboard action are GTK-specific.

## Completion requirements

A checked parity item should point to a passing Windows test or a recorded
end-to-end result for its acceptance checks. On each upstream sync, review
changes to shared actions, config options and the GTK/macOS handlers. Trace
each applicable behavior through its Win32 entry point and add any uncovered
work here. Record the tested commit and remaining platform limits in the
compatibility table before declaring release parity.

An item is complete when its behavior is implemented, focused regression
tests pass, Windows debug and stripped release builds pass, and the README
and changelog describe its actual limits. Never run desktop-global input
tests on a shared working desktop. See [Testing](DEVELOPMENT.md#testing).

## 1.4 release audit

The Windows x64 candidate `1.4.0-rc.1+59003a9a6` passed the common
feature checks below. Its release baseline is upstream `v1.4.0`
(`83fb95624`). Merge `2d858569a` includes the 456 subsequent upstream
commits through `167acf0c4`. The
[compatibility table](README.md#ghostty-14-compatibility) describes the
supported behavior.

### Candidate verification

- Commit `59003a9a6` built in Debug and ReleaseFast with Zig 0.17.1.
  The Windows unit suite passed 4,310 tests with 77 skips. The shared
  libghostty-vt suite passed 7,259 with 74 skips. A separate private
  window station exercised the clipboard cases skipped on a shared desktop.
- The extracted portable ZIP passed 108 native UI checks across 48 launches.
  Lifecycle tests verified directory inheritance, pane focus and quit
  confirmation. Windows PowerShell 5.1 and PowerShell 7 each passed 39
  integration checks. Both used the packaged executable for interactive
  loopback OpenSSH sessions and for the configuration editor tests.
  [Native UI checks](test/win32/test_tab_bar.ps1) and
  [shell integration checks](test/win32/test_shell_integration.ps1)
- The ZIP contained 939 entries and 914 themes. The executable reported
  `1.4.0-rc.1+59003a9a6` and its PE file and product versions were
  `1.4.0.0`. ZIP SHA-256 was
  `46af46f1d66a0b989a3f35c862a416f39c753074564d15658b215554a0dfed2b`.
  [Package checks](test/win32/test_package.ps1)

### Clipboard, shell and terminal protocols

- [x] **Rich clipboard and paste events.** Win32 publishes Unicode text, HTML
  and PNG together with MIME-named formats such as JPEG, JSON and arbitrary
  binary data. Native Windows bitmap consumers receive a DIB. Private window
  station tests cover exact binary lengths, rejection of invalid or oversized
  format batches, and a mode 5522 HTML read authorized exactly once.
  [Native clipboard tests](test/win32/test_clipboard.ps1)
- [x] **Clipboard permissions.** The permission dialog shows the requested
  formats, text previews and image thumbnails. Native tests exercised allow,
  deny, cancel and the session grant checkbox. A lifetime regression covers
  the requesting pane closing while the dialog is open.
  [Clipboard implementation and tests](src/apprt/win32/Clipboard.zig)
- [x] **PowerShell shell integration.** Windows PowerShell 5.1 and PowerShell 7
  honor `ssh-env`, `ssh-terminfo` and `path`. Both shells passed the flag,
  argument, input, output, exit-code and PATH checks. The GUI release binary
  also kept interactive OpenSSH sessions attached to the calling console.
  [PowerShell tests](test/win32/test_shell_integration.ps1)
- [x] **Remote terminfo.** A Windows OpenSSH client connected to a disposable
  loopback OpenSSH server. A failed install left the host uncached, a retry
  installed an entry readable by `infocmp xterm-ghostty`, and the next
  connection reused the cache. The server also received the forwarded
  environment variables.
- [x] **Kitty graphics.** WGL captures verified that a child image moved with
  its parent, a client-selected frame changed color, and automatic animation
  cycled twice. The WGL context reported an NVIDIA GeForce RTX 5080,
  OpenGL 4.6.0 and NVIDIA driver 621.24. The bundled console host was
  OpenConsole 1.25.2609.30003. [Native graphics check](test/win32/test_tab_bar.ps1)
- [x] **Scrollback compression.** With a 100×30 grid, 4 MiB history limit
  and 12,000 numbered Git subjects, the compressed and uncompressed Windows
  runs retained the same rows starting at 7,803. Searching found row 11,500
  and no longer found row zero. WGL rendered sampled colors from retained
  history and the live viewport. Nine cold pages compressed from 3,575,808
  to 620,663 bytes. During two idle seconds the debug GUI working set fell
  from 130,895,872 to 127,967,232 bytes with compression, and rose from
  132,411,392 to 132,427,776 bytes without it. The working sets include WGL.
  [Repeatable Windows workload](test/win32/test_scrollback_compression.ps1)

- [x] **Primary selection.** The private Windows station test selected text
  in one window and pasted it in another through the selection binding and
  middle button. It verified that `copy-on-select=primary` preserved the
  system clipboard, `both` updated both destinations, and OSC 52 and Kitty
  honored selection locations and access policy.
  [Selection tests](src/apprt/win32/SelectionClipboard_test.zig)

### Windows, tabs and splits

- [x] **Quick-terminal environment.** PowerShell children reported
  `GHOSTTY_QUICK_TERMINAL=1` on all four edges and in a new split. The
  two split children had distinct `GHOSTTY_SURFACE_ID` values. Normal
  windows opened with the quick-terminal marker unset.
  [Native child environment checks](test/win32/test_tab_bar.ps1)

- [x] **Navigation and focus.** Window navigation wraps in both directions
  and restores the selected tab and pane. Tests verified split navigation
  with zoom preservation enabled and disabled. The live app ignored hover
  in an inactive window. A native fixture supplied foreground ownership
  and verified keyboard focus moved only for a visible pane on pointer
  movement with capture released.
  [Window lifecycle](test/win32/test_window_lifecycle.ps1),
  [live hover checks](test/win32/test_native_settings.ps1) and
  [native focus fixture](src/apprt/win32/Window.zig)
- [x] **Live split drag-and-drop.** Windows tests moved panes within a tab,
  onto an inactive tab and across windows. The original child HWND and PTY
  survived. Escape preserved geometry and focus, empty source windows
  closed, and a child could exit during capture. The tests cover all three
  `drag-handle` settings. [Native drag checks](test/win32/test_tab_bar.ps1)
- [x] **Pane context menu.** The native menu offers all four split directions
  and Close Split, including on the last pane. Windows tests opened splits
  above and to the left, canceled and confirmed a close, and preserved the
  surviving child when the menu's original pane exited.
  [Native pane-menu checks](test/win32/test_pane_menu.ps1)
- [x] **Startup and sizing.** A Windows child received an exact 66×18 grid
  with padding and an always-visible tab strip. New tabs and splits preserved
  the resized window bounds. Maximized and fullscreen startup passed.
  With `initial-window=false`, the process created no normal window and
  dispatched the registered global hotkey notification to open the quick
  terminal on each of the four edges. [Native startup checks](test/win32/test_tab_bar.ps1)
- [x] **Quick-terminal placement.** Native windows centered on each edge of
  the connected display. Geometry tests cover partial pixel and percentage
  sizes, animation endpoints, negative origins and 96, 144 and 192 DPI.
  A monitor fixture switched the same quick terminal from 96 to 144 DPI
  and back. [Placement tests](src/apprt/win32/QuickTerminal.zig) and
  [native launch checks](test/win32/test_tab_bar.ps1)
- [x] **Working-directory inheritance.** Native child processes reported the
  expected directories for windows, tabs and splits under opposing
  inheritance settings, including paths with spaces, percent signs and
  number signs reported by OSC 7. [Native lifecycle tests](test/win32/test_window_lifecycle.ps1)
- [x] **Titles.** Native editors target the pane, tab or window independently.
  Tests switch titled panes, update the OSC title under an override, clear
  the overrides, and verify the clipboard payload for the targeted pane.
  [Native title tests](src/apprt/win32/Window.zig)
- [x] **Application quit.** The native quit action checks the core's policy
  across windows. Windows tests covered a prompt, a running child in a
  background split, and a read-only surface. Canceling kept all four
  child processes alive. [Native lifecycle tests](test/win32/test_window_lifecycle.ps1)

### Native controls and feedback

- [x] **Configuration editor CLI.** Windows tests verified that
  `ghostty +edit-config` preferred `VISUAL`, fell back to `EDITOR`, and
  returned the editor's exit code. A native editor received its quoted
  arguments and the intended Unicode config path under `XDG_CONFIG_HOME`.
  Missing settings printed the config path, and a missing executable
  produced a launch error. [Native CLI tests](test/win32/test_edit_config.ps1)

- [x] **Desktop notifications.** Identical messages replace earlier ones in
  the same pane. Notifications from different panes can be clicked independently
  and clear when their pane gains focus or closes. The Windows test exercised
  stale callbacks, native timers, bounded retention and a rejected replacement
  with a test double for the Explorer notification API.
  [Native notification lifecycle test](src/apprt/win32/App.zig)

- [x] **Key and read-only indicators.** A click-through status control
  follows the selected pane. Native tests verified sequence completion and
  cancellation, table activation and removal, read-only state across reload,
  tab switching, and closing the selected pane.
  [Native indicator checks](test/win32/test_tab_bar.ps1)
- [x] **Bell behavior.** Windows honors the system sound, custom audio,
  volume, taskbar attention, title and border settings. Two panes played
  the same Unicode-named WAV independently. WGL pixel checks verified the
  border and its removal. Native tests cover disabled bells, command
  completion, background panes and clearing alerts on input or activation.
  [Audio tests](src/apprt/win32/Bell.zig) and [native dispatch tests](src/apprt/win32/App.zig)
- [x] **Pane and tab appearance.** Inactive-pane tint followed focus on
  opaque and translucent windows. The live divider changed color on reload,
  disappeared on zoom and returned on unzoom. Changing the tab title font
  changed its rendered glyphs and restoring it reproduced the original pixels.
  An overlong face name rendered the Segoe UI fallback. A missing face
  produced legible text that grew at 96, 144 and 192 DPI. Both splits reclaimed
  and restored the 32-pixel tab strip at fixed outer bounds across changes to
  `window-show-tab-bar`.
  [Windows appearance checks](test/win32/test_tab_bar.ps1) and
  [font, divider and layout checks](test/win32/test_native_settings.ps1)
- [x] **Scrollbar.** In Windows' auto-hide mode the native scrollbar appeared
  while scrolling, faded after the pointer left, and disappeared on reload to
  `scrollbar=never`. Wheel and keyboard input reached the same marked history
  rows under both policies. Reload restored the 88×27 grid. A native
  always-show fixture at 144 DPI released and restored a 21-pixel gutter.
  [Live scrolling check](test/win32/test_native_settings.ps1) and
  [Windows scrollbar fixture](src/apprt/win32/Scrollbar.zig)
- [x] **Command palette.** Windows tests clear defaults, reload without
  duplicates and invoke the 71st configured entry. Live focus commands
  search pane titles and working directories across windows and preserve
  the target identity when another pane closes.
  [Native palette tests](src/apprt/win32/Surface.zig)
- [x] **Tab overview.** A native, searchable list shows the current window's
  tabs, with Unicode titles, keyboard navigation, switching and whole-tab
  closing. Close confirmation covers every split in a selected tab. Actions
  stay on the right tab across reordering and child exits, and a background
  exit refreshes the list without taking focus from the search field. Native
  tests cover filtering, selection, lifecycle and DPI behavior.
  [Native overview tests](src/apprt/win32/TabOverview.zig)
- [x] **Inspector.** The shared Dear ImGui inspector runs in an owned Win32
  window. Hidden native-window tests rendered terminal data, captured PTY and
  keyboard events, handled 144 DPI and restored the previously current WGL
  context. They also cover reopening the inspector and closing the terminal
  during export.
  [Native WGL and lifetime tests](src/apprt/win32/Inspector.zig)

### Changes since the release baseline

- [x] **Session theme switching.** `set_window_theme` supports `light`,
  `dark`, `system` and `config` on Windows. Native tests cover existing and
  new windows, the quick terminal, tab overview and configuration reload.
  All 914 bundled themes were checked against the upstream archive. See the
  [native window tests](src/apprt/win32/TabOverview.zig) and
  [package checks](test/win32/test_package.ps1).
- [x] **Per-tab colors.** The tab context menu opens the Windows color picker
  and clears a chosen color. Native tests followed the marked tab through
  reorder and detach, sampled its indicator in light and dark themes, and
  verified that clearing it preserves the terminal background.
  [Native tab-color tests](src/apprt/win32/Window.zig)

## Since 1.4.0

Completed on `main` after the 1.4.0 release. The
[changelog](CHANGELOG.md) has the full list, and
[Syncing with upstream](DEVELOPMENT.md#syncing-with-upstream) names the latest
merged upstream commit.

- [x] **Tab focus after closing.** `window-close-tab-focus` selects the right
  or left neighbor when the selected tab closes, and the only neighbor at
  either end. Closing another tab keeps the selection.
  [Native window tests](src/apprt/win32/Window.zig)
- [x] **Screen reader access.** Each pane is a UI Automation document with its
  visible text, caret, selection and row rectangles. A client in a separate
  process read it, received the events for output and focus, and stayed
  attached through about 2,300 focus changes between two panes without a hang.
  [Client test](test/win32/test_accessibility.ps1)
- [x] **Undo and redo.** `undo` and `redo` cover new and closed windows, tabs
  and splits and pane moves for `undo-timeout`. A restored session keeps its
  process and its pane window. A window closed when GhostWin then quits is
  not kept. Merging tabs and moving a tab to a new window clear the steps.
  [Step tests](src/apprt/win32/Undo.zig),
  [native window tests](src/apprt/win32/Window.zig) and
  [live process test](test/win32/test_undo.ps1)
