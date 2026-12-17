---
path: /shells/
nav: Shells
toc: true
title: "WSL, PowerShell and Git Bash in GhostWin, a Ghostty port"
description: "Run WSL, PowerShell 7, cmd.exe or Git Bash in GhostWin, the unofficial Windows port of Ghostty: set the default shell and turn on shell integration."
---

# WSL, PowerShell, cmd and Git Bash in {{name}}

{{name}} is a native Windows program. It starts console programs through
ConPTY, the pseudoconsole built into Windows, so any shell that runs in a
Windows console runs here. WSL is supported and optional.

## Choose the default shell

Without configuration, {{name}} starts the program named by the `SHELL`
environment variable, or `cmd.exe` when `SHELL` is unset. Set `command` in
the [config file](/configuration/) to choose another shell. Put double quotes
around a path that contains spaces.

```
# PowerShell 7
command = pwsh.exe -NoLogo

# Windows PowerShell 5.1
command = powershell.exe

# WSL, starting in the Linux home directory
command = wsl.exe ~

# Git Bash
command = "C:\Program Files\Git\bin\bash.exe" -i -l

# Command Prompt
command = cmd.exe
```

Only one `command` line takes effect. New tabs and splits start the same
shell.

## PowerShell integration

Windows PowerShell 5.1 (`powershell.exe`) and PowerShell 7 (`pwsh.exe`) load
the bundled integration script automatically. You do not edit your PowerShell
profile or the execution policy, and the script keeps your existing prompt. It
gives the terminal:

- **Prompt marks**, so [[Ctrl+Shift+↑]] and [[Ctrl+Shift+↓]] jump between
  prompts and {{name}} can tell when a command finishes.
- **The working directory**, so a new tab or split can open where you are.
- **Window and tab titles** and the cursor shape at the prompt.
- **`ssh` forwarding**, when the `ssh-env` or `ssh-terminfo` shell
  integration features are enabled.

The script is in the `share\` folder beside `{{exe}}`, which is why that
folder has to stay with the executable. Set `shell-integration = none` to
turn integration off. A `command` that runs a script or a command, such as
`powershell.exe -File script.ps1`, runs without integration.

## WSL

Start a distribution with `wsl.exe`:

```
# The default distribution, in its home directory
command = wsl.exe ~

# A named distribution
command = wsl.exe -d Ubuntu
```

{{name}} passes its terminal metadata and the location of its resources into
WSL through `WSLENV`. To turn on shell integration in zsh inside WSL, add
this to `~/.zshrc`:

```zsh
if [[ ${TERM_PROGRAM-} == ghostty && -n ${GHOSTTY_RESOURCES_DIR-} ]]; then
  source "$GHOSTTY_RESOURCES_DIR/shell-integration/zsh/ghostty-integration"
fi
```

The test is for `ghostty`, not `ghostwin`: the terminal still identifies
itself to programs as Ghostty.

## Git Bash

Git for Windows installs Bash at `C:\Program Files\Git\bin\bash.exe`. Start
it as an interactive login shell so that it reads your profile:

```
command = "C:\Program Files\Git\bin\bash.exe" -i -l
```

## SSH

OpenSSH for Windows runs in any of these shells. Remote machines usually do
not know the `xterm-ghostty` terminal type. `{{cli}} +ssh` wraps `ssh`,
installs the terminfo entry on the remote host the first time, and remembers
that it did. The PowerShell integration uses it for you when `ssh-terminfo`
is enabled.

## If the mouse stops working after a crash

A full-screen program that crashes, or an SSH session that drops, can leave
mouse reporting turned on, so clicks print escape codes instead of selecting
text. The zsh integration clears this at every prompt. In any shell, open
the command palette with [[Ctrl+Shift+P]] and choose **Reset Mouse
Reporting**, or bind the `reset_mouse_reporting` action. Terminal contents
and history are kept.

## What programs see

| Variable                 | Value                                                  |
| ------------------------ | ------------------------------------------------------ |
| `TERM`                   | `xterm-ghostty`                                        |
| `TERM_PROGRAM`           | `ghostty`                                              |
| `GHOSTTY_RESOURCES_DIR`  | The `share\ghostty` folder beside the executable       |
| `GHOSTTY_BIN_DIR`        | The folder that holds `{{exe}}`                        |
| `GHOSTTY_BIN_NAME`       | `{{cli}}`, the executable's name without its extension |
| `GHOSTTY_QUICK_TERMINAL` | `1` in the quick terminal and its splits               |

## How shells are connected

Windows console programs talk to a console host, not to a terminal. {{name}}
ships Microsoft's console host (`conpty.dll` and `OpenConsole.exe`) and uses
it in place of the one built into Windows, so terminal protocols behave the
same on Windows 10 and Windows 11. It also turns on Win32 Input Mode, which
carries full Unicode input and key releases to console programs.

One consequence: ConPTY interprets some escape sequences itself and may not
pass them on. A program that sends an unusual sequence can therefore behave
differently than in Ghostty on macOS or Linux.
