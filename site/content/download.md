---
path: /download/
nav: Download
toc: true
title: "Download GhostWin, a Ghostty port for Windows 10 and 11"
description: "Download GhostWin, the unofficial Windows port of the Ghostty terminal, as an installer or a portable x64 ZIP. Install steps, requirements and checksums."
---

# Download {{name}}

{{name}} runs on 64-bit Windows 10 and Windows 11. It comes as an installer
and as a portable ZIP. The files are published on GitHub Releases; this site
hosts no binaries.

<p class="actions"><a class="button" href="{{latest_url}}">Get the latest release on GitHub</a> <a class="button quiet" href="{{releases_url}}">All releases</a></p>

<p class="meta">Latest stable release: {{latest_version}}, published {{latest_date}}</p>

## Install

### With the installer

Releases after {{first_setup_after}} and tip builds have an installer.

1. Open the [latest release]({{latest_url}}) and download
   `{{setup_asset}}`.
2. Run it and choose the options you want: a `PATH` entry, "Open {{name}}
   here" in the folder menu of File Explorer, and a desktop shortcut.
3. Start {{name}} from the Start menu.

It installs for your user only, in `%LOCALAPPDATA%\Programs\{{name}}`, and
needs no administrator rights. If you extracted the portable ZIP into that
folder before, delete those files first: the installer leaves them there.

The files are [not code-signed yet](#code-signing-policy), so Windows may show
a SmartScreen warning the first time. To continue, choose "More info", then
"Run anyway".
[Check the download](#check-a-download) first if you want to know where it was
built.

### With the portable ZIP

1. Open the [latest release]({{latest_url}}) and download
   `{{asset}}`.
2. Extract the ZIP to any folder.
3. Run `{{exe}}`.

Keep `{{exe}}`, `conpty.dll`, `OpenConsole.exe` and the `share\` folder
together. {{name}} loads its console host, color themes and shell integration
from beside the executable, so moving the executable alone breaks them.

> **Version {{last_former_version}} and earlier** were published under the
> project's former name, {{former_name}}. Their download is
> `{{former_asset}}` and the program inside is `{{former_exe}}`. Everything
> else on this page applies to them unchanged, and so does your
> configuration.

## Requirements

- 64-bit (x64) Windows 10 or Windows 11.
- A graphics driver that supports OpenGL 4.3 or later.

Nothing else has to be installed. {{name}} does not need WSL, Cygwin or MSYS2.

Virtual machines and remote sessions without GPU acceleration often provide
only OpenGL 1.1, and {{name}} does not start there. Enable GPU acceleration
for the machine or install the vendor's graphics driver.

## What is in the ZIP

| File                            | Purpose                                                                                                     |
| ------------------------------- | ----------------------------------------------------------------------------------------------------------- |
| `{{exe}}`                       | The terminal.                                                                                               |
| `conpty.dll`, `OpenConsole.exe` | Microsoft's console host, bundled so terminal protocols behave the same on every supported Windows version. |
| `share\`                        | Color themes, shell integration scripts and the terminfo entry.                                             |

## Tip builds

Every change on the `main` branch that passes CI is published as a
pre-release named [tip]({{tip_url}}), with the files `{{tip_setup_asset}}` and
`{{tip_asset}}`. A tip build has the newest fixes and has had less testing than
a stable release.

A tip build does not announce newer tip builds yet. Download it again to
update. Its version reads `X.Y.Z-tip.N+commit`: newer than the last stable
release, older than the next one.

## Check a download

Tip builds and releases after {{last_former_version}} come with
`SHA256SUMS.txt`. Compare it with the hash of the file you downloaded, in
PowerShell:

```powershell
Get-FileHash .\{{tip_asset}} -Algorithm SHA256
```

They also carry a build attestation, which proves that the file was built by
this repository's CI. With the [GitHub CLI](https://cli.github.com/):

```powershell
gh attestation verify .\{{tip_asset}} -R {{repository}}
```

## Updates

{{name}} looks for a newer release on GitHub when it starts, at most once an
hour. If there is one it shows a notification, and clicking the notification
opens the releases page in your browser. It never downloads or installs an
update itself.

To update an installed copy, run the new installer. Open sessions keep running
on the old version until you close them, and your options are kept. To update a
portable copy, download the new ZIP and replace the old folder with its
contents. Your configuration is stored elsewhere, so it is kept. Set
`auto-update = off` in the [configuration](/configuration/#update-checks) to
stop the automatic checks.

## Remove {{name}}

Close {{name}}. If you used the installer, open Settings, Apps, Installed apps
and uninstall {{name}} there. Otherwise delete the folder you extracted. The
configuration stays in `%LOCALAPPDATA%\ghostty` until you delete that folder
too.

## Code signing policy

{{name}} is applying to use the [SignPath Foundation](https://signpath.org/)
for code signing of stable releases. Until it is accepted, releases are not
signed. The [code signing policy](/code-signing/) says what will be signed and
who approves it, and the [privacy policy](/privacy/) when {{name}} uses the
network.

## Updater and package managers

These are planned, and none of them is available yet:

- an updater that can install an update, not just announce it
- winget and Scoop listings

The [roadmap]({{source_url}}/ROADMAP.md#distribution) tracks them.

## Build from source

{{name}} builds with [Zig](https://ziglang.org/download/) 0.17.1, natively on
Windows or cross-compiled from Linux or WSL:

```powershell
.\dist\windows\build.ps1 -Dapp-runtime=win32 -Dtarget=x86_64-windows-gnu
```

The executable is written to `zig-out\bin\{{exe}}`. The
[development guide]({{source_url}}/DEVELOPMENT.md) covers cross-compiling,
release builds, packaging and the test suites.
