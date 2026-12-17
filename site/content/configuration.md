---
path: /configuration/
nav: Configuration
toc: true
title: "Configure GhostWin: config file location and Windows options"
description: "Where the GhostWin config file lives on Windows (%LOCALAPPDATA%\ghostty\config.ghostty), how to edit and reload it, and the options that matter on Windows."
---

# Configure {{name}} on Windows

{{name}} reads the same configuration file as Ghostty on macOS and Linux: a
plain text file of `key = value` lines. This page covers where that file
lives on Windows, how to edit it, and the options that behave in a
Windows-specific way.

## Where the config file is

```
{{config_path}}
```

On most machines that is
`C:\Users\<you>\AppData\Local\ghostty\config.ghostty`. Note that it is under
`Local`, not `Roaming`.

- The folder is named `ghostty`, not `ghostwin`. The terminal core is
  upstream Ghostty's and keeps its names, so a configuration from before the
  rename needs no migration.
- If the `XDG_CONFIG_HOME` environment variable is set, the file is
  `%XDG_CONFIG_HOME%\ghostty\config.ghostty` instead.
- The legacy file name `config`, without an extension, is still read. When
  both files exist, `config` is loaded first and `config.ghostty` second, so
  `config.ghostty` has the last word.

## Open, edit and reload

| To                           | Do this                                        |
| ---------------------------- | ---------------------------------------------- |
| Open the config file         | Press [[Ctrl+,]]                               |
| Reload it without restarting | Press [[Ctrl+Shift+,]]                         |
| Open it from a command line  | Run `{{cli}} +edit-config`                     |
| Find any action by name      | Press [[Ctrl+Shift+P]] for the command palette |

`{{cli}} +edit-config` uses the editor named by the `VISUAL` environment
variable, or `EDITOR` when `VISUAL` is unset. Quote an editor path that
contains spaces. If neither variable has a value, the command prints the
path of the config file.

## A starter config

```
# Font
font-family = JetBrains Mono
font-size = 14

# Colors
background = #1e1e2e
foreground = #cdd6f4

# Start PowerShell 7 instead of cmd.exe
command = pwsh.exe -NoLogo

# A slightly translucent window with blur behind it
background-opacity = 0.92
background-blur = true

# Drop-down terminal on Ctrl+`, from any application
keybind = global:ctrl+grave_accent=toggle_quick_terminal
```

Comments start with `#` on a line of their own. The
[shells page](/shells/) has more `command` examples, and the
[shortcuts page](/keyboard-shortcuts/#change-a-shortcut) explains `keybind`.

## Options worth knowing on Windows

| Option                                   | What it does on Windows                                                                                                            |
| ---------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------- |
| `command`                                | The shell to start. Without it, {{name}} starts the program named by `SHELL`, or `cmd.exe`.                                        |
| `window-theme`                           | Title bar appearance: `dark`, `light`, `system` or `auto`.                                                                         |
| `window-decoration = none`               | A borderless window.                                                                                                               |
| `window-position-x`, `window-position-y` | Where the first window opens.                                                                                                      |
| `window-show-tab-bar`                    | When the tab strip is shown. Applies on reload.                                                                                    |
| `window-title-font-family`               | The font of tab titles. Applies on reload.                                                                                         |
| `split-divider-color`                    | The color of the line between panes. Applies on reload.                                                                            |
| `scrollbar`                              | `system` follows the Windows accessibility settings. `never` removes the gutter and keeps keyboard and wheel scrolling.            |
| `copy-on-select`                         | `none` is the default. `primary` keeps the latest selection for middle-click paste inside {{name}}. `both` also copies to Windows. |
| `middle-click-action`                    | What the middle mouse button does.                                                                                                 |
| `clipboard-paste-protection`             | Asks before an unsafe or multi-line paste reaches the shell.                                                                       |
| `focus-follows-mouse`                    | Moving the pointer switches panes within the foreground window.                                                                    |
| `resize-overlay`                         | Shows columns × rows while a window is resized.                                                                                    |
| `bell-features`                          | Chooses among the system alert, custom audio and its volume, taskbar attention, title and pane border.                             |
| `notify-on-command-finish`               | A bell, a desktop notification or both when a command finishes, with its duration and exit code.                                   |
| `command-palette-entry`                  | Adds your own entries to the command palette.                                                                                      |
| `vt-window-resize-allowed`               | Lets a program resize the window (CSI 8 t). Off by default; applies to a normal single-tab, unsplit window.                        |
| `shell-integration = none`               | Turns off the automatic [shell integration](/shells/#powershell-integration).                                                      |

## Transparency and blur

`background-opacity` below 1 makes the terminal background translucent. Text,
cursors, images and cells with their own background color stay opaque; set
`background-opacity-cells` to make cell backgrounds translucent too. The tab
strip follows the terminal's opacity, and its labels stay opaque.

`background-blur` blurs what is behind a translucent window. On Windows it is
on or off: `true` or any positive number enables it, and values such as `20`
and `50` do not select different strengths. Windows controls the blur radius,
and accessibility or power settings can suppress the effect.

Transparency needs a graphics driver with the `WGL_NV_DX_interop2` extension.
On a driver without it, {{name}} logs a warning and shows an opaque window.

Bind the `toggle_background_opacity` action to switch a translucent window to
opaque and back.

## Quick terminal

The quick terminal is a terminal that slides in from a screen edge. It has no
default shortcut; bind `toggle_quick_terminal` to a key:

```
keybind = global:ctrl+grave_accent=toggle_quick_terminal
```

The `global:` prefix makes the shortcut work while another application has
focus. Any binding can carry it, not just this one. Shells started in the
quick terminal and its splits receive the environment variable
`GHOSTTY_QUICK_TERMINAL=1`, which a shell profile can test for.

## Updates

{{name}} checks GitHub for a newer version at startup and once a day, at most
once an hour.

- `auto-update = check`, the default, shows a notification. Clicking it installs
  the update in a copy that came from the installer, and opens the download page
  for a portable copy. An icon in the notification area stays until you click it.
- `auto-update = download` installs updates without asking. A portable copy still
  only notifies.
- `auto-update = off` disables the automatic check.
- The `check_for_updates` action checks immediately, even when automatic
  checks are off.
- `auto-update-channel` is `stable` or `tip`. Unset, it follows the kind of build
  that you run. {{name}} never installs an older version, so after a change from
  `tip` to `stable` it waits for the next stable release.

In version {{first_setup_after}} and earlier, `check` and `download` both only
notify, and `auto-update-channel` has no effect.

## What keeps the Ghostty name

Programs and existing setups depend on these, so the rename left them alone:

- `TERM=xterm-ghostty` and `TERM_PROGRAM=ghostty`
- the `GHOSTTY_*` environment variables, such as `GHOSTTY_RESOURCES_DIR`
- the configuration folder `%LOCALAPPDATA%\ghostty` and the file
  `config.ghostty`
- the `share\ghostty` resource folder with themes and shell integration

## Options without effect on Windows

Options that configure the GTK or macOS applications are accepted and do
nothing. Secure keyboard entry is a macOS feature. The `undo` and `redo`
actions are not implemented yet.

## Full option reference

Every other option works as upstream documents it. The complete list is in
the [Ghostty configuration reference]({{upstream_docs}}/config), which the
Ghostty project maintains.
