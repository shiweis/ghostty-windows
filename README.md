<p align="center">
  <img src="images/windows/icon.png" width="128" alt="GhostWin icon: a pale blue ghost inside a blue window">
</p>

<h1 align="center">GhostWin</h1>

<p align="center">
  <strong>An unofficial, native port of <a href="https://github.com/ghostty-org/ghostty">Ghostty</a> for Windows 10 and Windows 11.</strong>
  <br>
  A fast, GPU-accelerated terminal emulator with tabs, split panes and a quick terminal. No WSL, Cygwin or compatibility layer required.
  <br>
  <sub>Formerly Ghostty for Windows. Not affiliated with the Ghostty project.</sub>
</p>

<p align="center">
  <a href="https://github.com/shiweis/ghostwin/releases/latest"><img src="https://img.shields.io/github/v/release/shiweis/ghostwin?label=release" alt="Latest release"></a>
  <a href="https://github.com/shiweis/ghostwin/releases"><img src="https://img.shields.io/github/downloads/shiweis/ghostwin/total" alt="Downloads"></a>
  <a href="https://github.com/shiweis/ghostwin/actions/workflows/windows-ci.yml"><img src="https://github.com/shiweis/ghostwin/actions/workflows/windows-ci.yml/badge.svg?branch=main" alt="Windows CI"></a>
  <img src="https://img.shields.io/badge/platform-Windows%2010%20%7C%2011-0078D6" alt="Platform: Windows 10 and 11">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-green" alt="MIT license"></a>
</p>

<p align="center">
  <a href="https://github.com/shiweis/ghostwin/releases/latest"><strong>Download</strong></a>
  ·
  <a href="#goals">Goals</a>
  ·
  <a href="#features">Features</a>
  ·
  <a href="#keyboard-shortcuts">Shortcuts</a>
  ·
  <a href="#configuration">Configuration</a>
  ·
  <a href="#faq">FAQ</a>
  ·
  <a href="DEVELOPMENT.md">Build from source</a>
</p>

<p align="center">
  <img src="images/windows/screenshot.png" width="900" alt="GhostWin with tabs for Ubuntu (WSL), PowerShell 7 and Command Prompt, and three split panes: a colored git log graph in WSL, PowerShell 7 output, and a showcase of true color, text styles, ligatures, CJK text and emoji">
</p>

## About

Looking for Ghostty for Windows? The Ghostty project ships macOS and Linux
applications and has no Windows application. GhostWin is an independent port
that fills that gap.

GhostWin brings [Ghostty](https://ghostty.org), the fast and
feature-rich GPU-accelerated terminal emulator, to Windows as a native
`ghostwin.exe`. It adds a Win32 application runtime alongside upstream's macOS
and Linux (GTK) apps and shares their terminal emulation, renderer and font
system. You get Ghostty's behavior and configuration with Windows-native tabs
and split panes, a drop-down quick terminal, IME input, acrylic blur, and
PowerShell, cmd.exe and WSL shells through ConPTY.

> [!NOTE]
> GhostWin is an independent community fork. It is not an official Ghostty
> release and is not affiliated with or endorsed by the Ghostty project.
> Upstream Ghostty supports macOS and Linux; this fork regularly merges
> upstream `main`. Please report problems in
> [this repository's issues](https://github.com/shiweis/ghostwin/issues),
> not to the upstream project.
>
> The project was called Ghostty for Windows up to version 1.4.0. The
> executable is now `ghostwin.exe`; your configuration stays where it was.

## Goals

GhostWin exists to fill one gap: Ghostty has no Windows application. It aims
to be what a Windows application from the Ghostty project would be, and
nothing more.

- **Stay current with upstream.** The terminal emulation, renderer, font
  system and configuration are Ghostty's, and upstream `main` is merged
  regularly. When upstream ships something this fork did differently,
  upstream's version replaces the fork's.
- **No bloat.** GhostWin is not a different terminal built on Ghostty. The
  reference is Ghostty's macOS application: the aim is that experience on
  Windows, so changes stay in the Windows application and additions of the
  fork's own are few and small.
- **Native on Windows.** A Win32 application with native tabs, split panes,
  IME input and a ConPTY backend for PowerShell, cmd.exe and WSL. No WSL,
  Cygwin, Electron or compatibility layer underneath.

## Download and install

**Installer** (version 1.4.2 and later, and tip builds): download
`ghostwin-x64-<version>-setup.exe` from the
[latest release](https://github.com/shiweis/ghostwin/releases/latest) and run
it. It installs for your user only and needs no administrator rights. It adds
a Start menu entry and, unless you turn them off, a `PATH` entry and "Open
GhostWin here" in the folder menu of File Explorer. Running a newer installer
updates GhostWin without closing open sessions; they keep the old version
until you close them.

**Portable ZIP:** download `ghostwin-x64-<version>.zip`, extract it to any
folder and run `ghostwin.exe`. Keep `ghostwin.exe`, `conpty.dll`,
`OpenConsole.exe` and the `share\` folder together. GhostWin loads its console
host, color themes and shell integration from beside the executable.

The files are not code-signed yet, so Windows may show a SmartScreen warning
the first time. To continue, choose "More info", then "Run anyway". To check
first that a file was built by this repository's CI, run
`gh attestation verify <file> -R shiweis/ghostwin`.

**Requirements:** 64-bit (x64) Windows 10 or Windows 11 and a graphics driver
that supports OpenGL 4.3 or later.

**Tip builds:** every change on `main` that passes CI is published as a
pre-release, as an installer,
[`ghostwin-x64-tip-setup.exe`](https://github.com/shiweis/ghostwin/releases/download/tip/ghostwin-x64-tip-setup.exe),
and as a ZIP,
[`ghostwin-x64-tip.zip`](https://github.com/shiweis/ghostwin/releases/download/tip/ghostwin-x64-tip.zip)
([details](https://github.com/shiweis/ghostwin/releases/tag/tip)). A
tip build has the newest fixes and has had less testing, and updates to newer
tip builds.

**Updates:** GhostWin looks for a newer version on GitHub when it starts and
once a day. With the installer version, click the notification to install it;
open sessions keep running. For the portable ZIP, the notification opens the
download page. Version 1.4.1 and earlier only notify. See
[Windows updates](#windows-updates) for the settings.

Code signing and winget and Scoop listings are
[planned](ROADMAP.md#distribution); none of them is available yet.

### Code signing policy

Releases are not signed yet. GhostWin is applying to the
[SignPath Foundation](https://signpath.org/) for code signing of stable
releases. The [code signing policy](https://ghostwin.dev/code-signing/) says
what will be signed and who approves it.

GhostWin has no telemetry and collects no data about you. The
[privacy policy](https://ghostwin.dev/privacy/) lists when it uses the network.

## Highlights

- **Native Win32 app**: one `ghostwin.exe`, with no WSL, Cygwin,
  MSYS2 or Electron.
- **GPU-accelerated rendering** with OpenGL and DirectComposition, including
  translucent windows with acrylic-style background blur.
- **Tabs and split panes**: drag tabs and panes between windows, rename and
  color tabs, and zoom or equalize splits. Undo brings back a tab, split or
  window that you closed, with its running program.
- **Quick terminal**: a Quake-style drop-down terminal on a global hotkey.
- **Any shell**: PowerShell 7, Windows PowerShell 5.1, cmd.exe, WSL
  distributions and SSH through ConPTY, with shell integration for PowerShell
  and WSL zsh.
- **Modern terminal protocols**: Kitty graphics, Kitty clipboard (OSC 5522),
  OSC 52 clipboard, desktop notifications (OSC 9 and OSC 777) and taskbar
  progress (OSC 9;4).
- **International input**: inline IME composition for Japanese, Chinese and
  Korean, and correct AltGr keyboard layouts.
- **Fonts and themes**: HarfBuzz text shaping, Windows system font discovery
  and hundreds of bundled color themes.
- **Same configuration as Ghostty on macOS and Linux**: the familiar
  `config.ghostty` format, hot reload, command palette and keybindings.
- **Installer and updates**: a per-user installer that needs no administrator
  rights, and updates that install with one click while open sessions keep
  running.
- **Screen reader access**: each pane gives its text, caret and selection
  through UI Automation, the interface that Narrator and NVDA use.

## Features

**Terminal**
- Shared upstream terminal emulation with OpenGL 4.3+ rendering (WGL)
- FreeType + HarfBuzz fonts with DirectWrite system font discovery
- ConPTY shell spawning (cmd.exe, PowerShell, WSL) using the bundled Microsoft
  console host to keep terminal protocol handling consistent across Windows versions
- Win32 Input Mode (mode 9001) for full Unicode through ConPTY
- IME support for CJK input (Japanese, Chinese, Korean) with the
  composition (preedit) rendered inline at the cursor and the candidate
  window anchored to it
- AltGr layouts (German, Polish, …) encode correctly
- Per-monitor DPI awareness, window resize with grid reflow
- Bundled upstream color themes

**Windows & Tabs**
- Multiple windows, tabbed interface with custom GDI tab bar
- Standalone theme-colored tab strip with centered titles and hover close buttons on the right
- Change `window-title-font-family`, `window-show-tab-bar`, and `split-divider-color` on reload
- Tab drag-and-drop reorder, inline rename (double-click), right-click context menu
- Close tab modes: current, all others, all to the right
- Searchable native tab overview with keyboard switching and whole-tab closing
- Merge selected tabs into one tab with splits from the tab overview
- Undo and redo (`Ctrl+Shift+Z`, `Ctrl+Shift+Y`) for closed and new windows,
  tabs and splits and for pane moves. A closed session comes back with its
  running program for 5 seconds; `undo-timeout` changes that

**Split Panes**
- Split right/down/left/up, navigate between panes
- Mouse drag to resize dividers, double-click to equalize
- Toggle split zoom, equalize all splits
- Independent split tree per tab
- Drag a pane by its grip to another pane, tab or window

**Security**
- Paste protection: unsafe/multi-line pastes prompt before reaching the
  shell (`clipboard-paste-protection`)
- OSC 52 and Kitty clipboard authorization prompts show the requested formats,
  a bounded text preview and a thumbnail for images. A Kitty client can ask
  for a remembered grant for reads or writes. Unsupported formats leave the
  current clipboard intact.

**Extras**
- Command palette with filterable actions, keybinding hints, and
  user-defined entries (`command-palette-entry`)
- Right-click a terminal pane to copy, paste, select all, split in any of
  four directions, close that pane, or reset the terminal. **Close Split**
  uses the same confirmation policy as the keyboard action.
- Taskbar progress for OSC 9;4 progress reports (`ITaskbarList3`)
- Global hotkeys for any `global:`-flagged keybind (not just the quick
  terminal)
- `window-theme` honored for the title bar (dark / light / system / auto)
- Background blur (acrylic-style) behind translucent windows
  (`background-blur` with `background-opacity < 1`)
- Resize overlay showing columns × rows while resizing (`resize-overlay`)
- Hovered-URL preview bubble (browser-style, bottom-left)
- Search bar match counter ("3/17")
- Command-finished notifications (`notify-on-command-finish*`): bell
  and/or a desktop notification with duration and exit code
- Desktop notifications (OSC 9 and OSC 777) raise the originating pane when
  clicked. Repeated messages replace earlier ones in that pane. Focusing or
  closing a pane clears its notifications.
- X1/X2 (back/forward) mouse buttons delivered to the terminal
- `window-decoration = none` (borderless) and `window-position-x/y`
- Renderer occlusion: hidden tabs, zoomed-out splits, and minimized
  windows stop rendering (saves GPU/CPU/battery)
- Quick terminal (slide-in/out from screen edge with global hotkey)
- Find-in-terminal search bar
- URL detection with Ctrl+click to open in browser
- Background opacity, fullscreen, window decorations toggle
- Font size zoom with inheritance to new tabs/splits
- Config hot-reload, scrollbar
- DWM dark/light chrome and Win11 22H2+ caption color matching the
  configured background
- Shell integration for PowerShell (prompt marking, CWD, title)
- Drag a file from Explorer onto the terminal to paste its path
- Visual bell (taskbar flash) when BEL fires on an unfocused window
- Taskbar flash when a command exits non-zero in an unfocused window
- Confirm-close dialogs for running commands, including tab-strip X and
  middle-click closes; a tab close checks every split and confirms once
- Updates from GitHub releases on a stable or a tip channel; an installed copy
  updates with one click, or by itself if you turn that on, without closing
  open sessions
- Horizontal scroll wheels / trackpad gestures (`WM_MOUSEHWHEEL`)
- Screen reader access through UI Automation: the visible text, caret and
  selection of each pane, announcements of new output and of focus changes
- Native terminal inspector for terminal state, input and PTY events
- Per-user installer with a Start menu entry, a `PATH` entry and "Open
  GhostWin here" in File Explorer

### Ghostty 1.4 compatibility

Version 1.4.0, released under the project's former name, is available as a portable x64 ZIP.
It is based on upstream `v1.4.0` (`83fb95624`, October 27, 2026)
and includes 456 subsequent upstream commits through `167acf0c4` in
the `1.4.1-dev` series.

Later releases merge upstream `main`. Version 1.4.2 contains upstream through
`18a63623e` (December 18, 2026), 271 commits more than 1.4.0. Tip builds are
made from `main`. The [changelog](CHANGELOG.md) lists what changed after 1.4.0.

[Windows 1.4.0 release and download](https://github.com/shiweis/ghostwin/releases/tag/win-v1.4.0),
[Candidate verification](ROADMAP.md#candidate-verification) and
[upstream 1.4.0 release notes](https://ghostty.org/docs/install/release-notes/1-4-0)

| Area | Windows status |
|------|----------------|
| Terminal parsing, reset, checksums, snapshots, and security fixes | Integrated from 1.4.0; focused core and Windows tests cover the shared behavior. ConPTY can consume some sequences before they reach Ghostty. |
| Kitty graphics animation and relative placements | With the bundled ConPTY host, WGL capture tests verified frame selection, automatic animation, and a child image following its parent placement. |
| Scrollback compression and memory reclamation | Native Windows tests verified pruning, search and rendering. With a 4 MiB history limit and 12,000 Git subjects, nine cold pages compressed from 3.41 MiB to 0.59 MiB. |
| `ghostwin +ssh` | Windows OpenSSH installed a usable `xterm-ghostty` entry on a live loopback server, retried a failed install, and reused the cached result. |
| Kitty clipboard (OSC 5522) | Reads and writes multiple MIME representations together, including JSON, JPEG and custom binary formats. Plain text, HTML and PNG also interoperate with native Windows text, rich-text and bitmap consumers. Mode 5522 lists clipboard targets and authorizes one follow-up read. Permission dialogs preview the content and can remember a client’s grant. |
| Splits | Create, resize, zoom or equalize panes. Drag a pane by its grip to another pane, tab or window while its child keeps running. `split-preserve-zoom=navigation` moves zoom to the destination pane. |
| Window navigation and state indicators | `goto_window:next` and `goto_window:previous` restore each window’s selected pane. `focus-follows-mouse` switches panes within the foreground window. A click-through status control shows active key sequences, key tables and read-only state. |
| Window sizing and scrolling | Normal windows honor the configured grid, maximize, and fullscreen at launch. Opening another tab or split preserves the window bounds. `scrollbar=system` follows Windows accessibility settings. `scrollbar=never` releases the gutter and keeps keyboard and wheel scrolling available. |
| Bell and inactive-pane appearance | Inactive panes honor the configured fill and opacity on opaque and transparent windows. `bell-features` controls the system alert, custom audio and volume, taskbar attention, title and pane border. |
| PowerShell shell features | Prompt marks, directory/title reports, cursor features, `ssh-env`, `ssh-terminfo`, and `path` work in Windows PowerShell 5.1 and PowerShell 7. Interactive OpenSSH keeps the calling console. |
| Window theme | The `set_window_theme` action accepts `light`, `dark`, `system`, or `config`. Use `config` to restore the configured `window-theme`. |
| Tab overview and colors | The native overview lists searchable titles. Right-click a tab to set or clear its color. The color follows the tab when reordered or moved to a new window. Live thumbnails remain planned. |
| Inspector and session undo/redo | The native WGL inspector shows shared terminal state, input and PTY events. Since 1.4.2, `undo` and `redo` restore closed windows, tabs and splits with their running programs for `undo-timeout`, and reverse new ones and pane moves. |
| Distribution | Portable x64 ZIP and, since 1.4.2, a per-user installer. |

The Windows audit also covers clipboard ownership and malformed text,
surface destruction during close confirmation, canceled graphics commands,
PowerShell prompt injection, and hidden-window visibility. See the
[roadmap](ROADMAP.md) for the remaining product work and the
[testing guide](DEVELOPMENT.md#testing) for the checks behind these claims.

### Platform-specific notes

- Planned Windows work and completion criteria are tracked in the [roadmap](ROADMAP.md).
- `undo`/`redo` — a window closed when GhostWin then quits cannot be restored;
  the default `quit-after-last-window-closed` is true on Windows
- `secure_input` — macOS EnableSecureEventInput only
- Tab overview uses a searchable title list; live thumbnails are not implemented
- Screen readers can read the visible terminal text since 1.4.2. Colors and
  other text styles are not reported
- The installer and the portable ZIP are not code-signed; signing and winget and
  Scoop listings are planned
- Terminal-supplied HTTP(S)/mailto links open directly; custom protocols require
  confirmation. Untrusted paths and `file:` URLs are blocked until Windows has
  safe canonical-file classification. GhostWin-generated text/HTML exports still open.
- Program-requested window resizing (CSI 8 t) is disabled by default; enable
  `vt-window-resize-allowed` to allow it for a normal single-tab, unsplit window.
  Zero dimensions are preserved and oversized requests are clamped to the monitor.
  ConPTY versions can consume subsequent or zero-valued resize requests before
  forwarding them, so Windows cannot guarantee that every CSI 8 t reaches GhostWin.

## Keyboard Shortcuts

All keybindings are configurable via the `keybind` config option. These are the defaults:

### General

| Action | Shortcut |
|--------|----------|
| New window | `Ctrl+Shift+N` |
| Close surface (tab/pane) | `Ctrl+Shift+W` |
| Close window | `Alt+F4` |
| Toggle fullscreen | `Ctrl+Enter` |
| Command palette | `Ctrl+Shift+P` |
| Open config file | `Ctrl+,` |
| Reload config | `Ctrl+Shift+,` |
| Undo a closed or new window, tab or split | `Ctrl+Shift+Z` |
| Redo | `Ctrl+Shift+Y` |
| Quit | `Ctrl+Shift+Q` |

### Tabs

| Action | Shortcut |
|--------|----------|
| New tab | `Ctrl+Shift+T` |
| Next tab | `Ctrl+Tab` or `Ctrl+Page Down` |
| Previous tab | `Ctrl+Shift+Tab` or `Ctrl+Page Up` |
| Go to tab 1–8 | `Alt+1` – `Alt+8` |
| Go to last tab | `Alt+9` |
| Move tab left | `Ctrl+Shift+Page Up` |
| Move tab right | `Ctrl+Shift+Page Down` |
| Drag reorder | Mouse drag on tab |
| Close tab and its splits | Middle-click tab or click its X button |
| Rename tab | Double-click tab |
| Tab context menu | Right-click tab |

Open **Tab Overview** from the command palette, or bind the
`toggle_tab_overview` action to a key. Type to filter titles, use Up/Down to
select, Enter to switch, and Escape to dismiss. Tab moves focus between the
search field, list, and buttons. **Close tab** closes every split in the
selected tab, with one confirmation if any split requires it. The overview
shows tabs in the current normal window, not the quick terminal.

To combine tabs into one tab with splits, select two or more tabs in the
overview with Ctrl+click or Shift+click (or Shift+Up/Down in the list), then
choose **Merge side by side** or **Merge stacked**. The sessions keep running.
The current tab stays in place when it is selected, otherwise the first
selected tab does, and the other tabs' panes follow in tab order. The panes
share the merge direction equally, and splits inside each tab keep their sizes.

### Split Panes

| Action | Shortcut |
|--------|----------|
| Split right | `Ctrl+Shift+O` |
| Split down | `Ctrl+Shift+E` |
| Focus pane in a direction | `Ctrl+Alt+Arrow` |
| Focus next pane | `Win+Ctrl+]` |
| Focus previous pane | `Win+Ctrl+[` |
| Toggle split zoom | `Ctrl+Shift+Enter` |
| Resize split | `Win+Ctrl+Shift+Arrow`, or mouse drag on divider |
| Equalize splits | Configurable (`equalize_splits`) |
| Equalize split | Double-click divider |

### Text & Clipboard

| Action | Shortcut |
|--------|----------|
| Copy | `Ctrl+Shift+C` |
| Paste | `Ctrl+Shift+V` |
| Select all | `Ctrl+Shift+A` |
| Find | `Ctrl+Shift+F` |
| Find next | `Enter` (in search bar) |
| Find previous | `Shift+Enter` (in search bar) |
| Close search | `Escape` |

Set `copy-on-select=primary` to keep the most recent selection available to
every pane and window in this GhostWin process. Middle-click and
`paste_from_selection` paste that selection. The default is
`copy-on-select=none`. Use `copy-on-select=both` to also copy to Windows.
OSC 52's selection and primary locations and Kitty's `loc=primary` use the
same private selection and honor clipboard permissions.

Kitty OSC 5522 exposes MIME-named Windows clipboard formats. GhostWin records
the byte length of each custom format it writes, preserving empty payloads and
trailing zero bytes. For data from other applications, GhostWin uses the length
of an OLE stream when available. A native memory block with no length metadata
exposes its full allocation, which can include alignment padding.

A transaction can contain up to 128 representations and 256 MiB of data.
Windows keeps registered format names for the lifetime of its window station.
GhostWin creates up to 64 new MIME names per process and stops creating names
when the station reaches 4,096 registered formats. Existing names remain usable.
An invalid or over-limit write leaves the previous clipboard contents intact.

### Font Size

| Action | Shortcut |
|--------|----------|
| Increase font size | `Ctrl+=` |
| Decrease font size | `Ctrl+-` |
| Reset font size | `Ctrl+0` |

### Mouse

| Action | Gesture |
|--------|---------|
| Vertical scroll | Mouse wheel |
| Horizontal scroll | Trackpad swipe / horizontal wheel |
| Drag-select | Left-click drag |
| Open URL | `Ctrl+Click`; use `Ctrl+Shift+Click` when a TUI captures the mouse |
| Middle-click paste | Middle button (configurable via `middle-click-action`) |
| Drop file | Drag a file from Explorer onto the terminal — its path is pasted |

### Quick Terminal

The quick terminal requires a keybinding in your config:

```
keybind = global:ctrl+grave_accent=toggle_quick_terminal
```

The `global:` prefix makes the shortcut work when another application has focus.
Shells in the quick terminal and its splits receive `GHOSTTY_QUICK_TERMINAL=1`.

## Configuration

The preferred config file is `%LOCALAPPDATA%\ghostty\config.ghostty`.
If `XDG_CONFIG_HOME` is set, use `%XDG_CONFIG_HOME%\ghostty\config.ghostty`
instead. The legacy filename `config` is also supported. When both files
exist, GhostWin loads `config` first, then `config.ghostty`.

Run `ghostwin +edit-config` to open the preferred config file. Set
`VISUAL` or `EDITOR` to the editor command, quoting an executable path
that contains spaces. GhostWin uses `VISUAL` first, passes any editor options
before the config path, and returns the editor's exit code. If neither
variable has a value, it prints the config path.

Example:

```
# Font
font-family = JetBrains Mono
font-size = 14

# Colors
background = #1e1e2e
foreground = #cdd6f4

# Shell
command = powershell.exe

# Behavior
quit-after-last-window-closed = true

# Quick terminal (global hotkey)
keybind = global:ctrl+grave_accent=toggle_quick_terminal
```

See the [upstream documentation](https://ghostty.org/docs/config) for the full list of config options. Most settings work on Windows — the exceptions are platform-specific options (GTK, macOS).

### Windows updates

Automatic checks run at startup and once a day, at most once per hour.

- `auto-update = check`, the default, shows a notification. Clicking it installs
  the update if GhostWin came from the installer, and opens the download page
  if it came from the ZIP. An icon in the notification area stays until you
  click it.
- `auto-update = download` installs updates without asking. A copy from the ZIP
  still only notifies.
- `auto-update = off` turns automatic checks off. The `check_for_updates` action
  still checks, whatever the setting.
- `auto-update-channel = stable` or `tip` chooses the releases to follow. By
  default, stable releases follow `stable`, and tip and development builds
  follow `tip`. GhostWin never installs an older version, so after a change from
  `tip` to `stable` it waits for the next stable release.

An update replaces nothing that a running GhostWin uses. The new version starts
with the next GhostWin process. The download must match the size and SHA-256
hash in the release's `update.json`.

### PowerShell integration

Windows PowerShell 5.1 (`powershell.exe`) and PowerShell 7 (`pwsh.exe`) load
the bundled integration automatically when shell integration is enabled.
No PowerShell profile edit or fixed installation path is required. Keep the
portable `share/` tree beside `ghostwin.exe`; use `shell-integration = none`
to disable integration. See the [implementation notes](src/shell-integration/README.md#powershell)
for prompt markers, working-directory reporting, title, and cursor behavior.

### WSL shell integration and mouse recovery

The Windows app exports its terminal metadata and translated resource path
through `WSLENV`. To enable integration in WSL zsh, add this to `~/.zshrc`:

```zsh
if [[ ${TERM_PROGRAM-} == ghostty && -n ${GHOSTTY_RESOURCES_DIR-} ]]; then
  source "$GHOSTTY_RESOURCES_DIR/shell-integration/zsh/ghostty-integration"
fi
```

The zsh prompt disables mouse tracking left behind by crashed programs or SSH
disconnects. Running applications can still enable mouse support normally.
For immediate recovery, open the command palette with `Ctrl+Shift+P` and select
**Reset Mouse Reporting**, or bind the `reset_mouse_reporting` action. This
preserves terminal contents and history.

### Windows transparency

`background-opacity` changes the terminal background, not text, cursors, images,
or explicit cell backgrounds. Enable `background-opacity-cells` separately to
make cell backgrounds translucent. `toggle_background_opacity` forces an opaque
background until toggled back. Reload still updates the configured value while
forced-opaque mode remains set.

Transparency uses DirectComposition with hardware `WGL_NV_DX_interop2` support.
The GPU presentation pass writes a stable shared texture, then copies it into
the DXGI backbuffer; terminal frames are never copied through CPU memory.
Unsupported presentation drivers emit an explicit transparency-unavailable
warning and switch to an opaque WGL terminal.
The tab strip follows the terminal's effective opacity and shares its blurred
backdrop. Labels and button glyphs stay opaque. Its cached GDI pixel buffers are
updated only when the strip changes, independently of terminal frames.
Dividers and native title editors remain opaque on a separate GDI surface.
The native title bar retains its existing caption color and Windows controls.

`background-blur` requests untinted blur-behind when configured opacity is below
1, leaving the theme's background color and `background-opacity` to supply the
tint. This uses the checked, undocumented Windows accent API. If that request
fails, GhostWin warns and tries Desktop Acrylic, whose additional tint is
OS-controlled and can look brighter.
`false` or `0` disables blur. `true` or any positive integer enables it; values
such as `20` and `50` do not select different blur strengths on Windows.
Windows controls the blur radius, and accessibility or power policy can
suppress the effect. Unavailable blur APIs produce a warning rather than a
software substitute.

## FAQ

### Is there a Ghostty for Windows?

Not from the Ghostty project: it publishes applications for macOS and Linux
only. GhostWin is an unofficial port that runs Ghostty's terminal core,
renderer and configuration in a native Windows 10 and Windows 11 application.
Download it from the
[latest release](https://github.com/shiweis/ghostwin/releases/latest). WSL is
not required.

### Is this the official Ghostty for Windows?

No. Upstream Ghostty officially supports macOS and Linux. GhostWin
is a community-maintained fork that adds a native Windows application runtime
and regularly merges upstream changes. It uses the same terminal core, so
terminal behavior and configuration match upstream Ghostty wherever Windows
allows.

### Why is it called GhostWin?

The Ghostty name and icon belong to the Ghostty project, and this fork is not
part of it, so it has its own name. The terminal is still Ghostty's: programs
see `TERM=xterm-ghostty` and `TERM_PROGRAM=ghostty`, the configuration file is
still `%LOCALAPPDATA%\ghostty\config.ghostty`, and shell integration and
themes work as before. What changed is the executable (`ghostwin.exe`), the
window and dialog titles, and the names of the downloads.

### Does it need WSL?

No. GhostWin is a native Windows program. It runs cmd.exe,
PowerShell, Git Bash and other console programs directly through ConPTY. WSL
is optional; see the next question to open a WSL shell by default.

### How do I change the default shell?

GhostWin starts the program named by the `SHELL` environment variable, or
`cmd.exe` when it is unset. Set `command` in your config to use another shell.
Double-quote paths that contain spaces:

```
# PowerShell 7
command = pwsh.exe -NoLogo

# WSL, starting in the Linux home directory
command = wsl.exe ~

# Git Bash
command = "C:\Program Files\Git\bin\bash.exe" -i -l
```

### Where is the configuration file?

`%LOCALAPPDATA%\ghostty\config.ghostty`. Press `Ctrl+,` or run
`ghostwin +edit-config` to open it, and `Ctrl+Shift+,` to reload it. See
[Configuration](#configuration) for details.

### Can I reuse my Ghostty config from macOS or Linux?

Yes. GhostWin reads the same configuration format and options.
Options that only apply to GTK or macOS have no effect on Windows.

### GhostWin does not start in a virtual machine or remote session. Why?

GhostWin renders with OpenGL 4.3 or later. Virtual machines and remote
sessions without GPU acceleration often provide only OpenGL 1.1, which is not
enough. Enable GPU acceleration or install the vendor graphics driver.

## Building from source

GhostWin builds with [Zig](https://ziglang.org/download/) 0.17.1,
natively on Windows or cross-compiled from Linux or WSL:

```powershell
.\dist\windows\build.ps1 -Dapp-runtime=win32 -Dtarget=x86_64-windows-gnu
```

The executable is written to `zig-out\bin\ghostwin.exe`. See
[DEVELOPMENT.md](DEVELOPMENT.md) for cross-compiling, release builds,
packaging, the architecture, the test suites and merging upstream changes.

## Contributing

Bug reports and pull requests are welcome. Search the
[existing issues](https://github.com/shiweis/ghostwin/issues) first,
and include your Windows version, GhostWin version and steps to reproduce.
Keep pull requests focused and add a test for behavioral changes when
practical.

Feature requests are weighed against the [goals](#goals). A change to the
Windows application, or one that brings it closer to Ghostty's macOS
application, fits. A change to terminal behavior, the configuration format or
anything else the platforms share belongs
[upstream](https://github.com/ghostty-org/ghostty), and arrives here with the
next merge.

## License

MIT, the same as upstream Ghostty. See [LICENSE](LICENSE).
