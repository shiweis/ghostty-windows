---
path: /ghostty-windows-ports/
nav: Compare
toc: true
title: "Windows ports of Ghostty compared: Noctty, Wintty, GhostWin"
description: "Ghostty has no Windows app, but several independent ports exist. How GhostWin, Gooztty, murrtty, Noctty and Wintty differ, and which one suits you."
---

# Windows ports of Ghostty compared

Ghostty has no Windows application, and its maintainers have
[closed the discussion](https://github.com/ghostty-org/ghostty/discussions/2563)
about porting it. Several independent projects fill the gap. All of them are
unofficial, and none is affiliated with the Ghostty project.

**This page is written by the {{name}} project, so weigh it with that in
mind.** The facts about the other projects come from their own documentation
and releases, checked on 17 December 2026. We have not tested the other
ports. If something is wrong or out of date,
[open an issue]({{issues_url}}) and we will correct it.

## Which one suits you {#which-one}

- **An installer, winget, Scoop or Chocolatey, or an ARM64 PC:** Noctty. It
  also restores your session, has a settings window and signs its releases.
- **A modern Windows interface:** Wintty, built with WinUI 3. You build it
  from source for free, or sponsor the project for a signed installer.
- **No OpenGL 4.3, as in many virtual machines and remote sessions:**
  murrtty, Gooztty or Noctty, which can draw with Direct3D 11.
- **A screen reader:** murrtty, Noctty or Wintty. {{name}} does not expose the
  terminal text yet.
- **Close to Ghostty's macOS app, current with upstream, and few extras:**
  {{name}}. murrtty and Gooztty also stay close to Ghostty and are worth a
  look.

## Side by side

|                                  | {{name}}                                                      | Gooztty                                               | murrtty                                             | Noctty                                        | Wintty                                                |
| -------------------------------- | ------------------------------------------------------------- | ----------------------------------------------------- | --------------------------------------------------- | --------------------------------------------- | ----------------------------------------------------- |
| Latest release                   | {{latest_version}}, <span class="date">{{latest_date}}</span> | 1.4.1-windows.1, <span class="date">2026-11-01</span> | 0.7.0 preview, <span class="date">2026-11-05</span> | 1.4.102, <span class="date">2026-12-14</span> | 1.0.0-rc.10 tag, <span class="date">2026-12-13</span> |
| Ghostty code up to               | <span class="date">2026-12-14</span>                          | <span class="date">2026-10-30</span>                  | 1.4.0, October 2026                                 | <span class="date">2026-07-20</span>          | <span class="date">2026-11-24</span>                  |
| Interface                        | Win32                                                         | Win32                                                 | Win32                                               | Win32                                         | WinUI 3                                               |
| Renderer                         | OpenGL 4.3                                                    | Direct3D 11                                           | Direct3D 11                                         | OpenGL 4.3, Direct3D 11 fallback (beta)       | Direct3D 12                                           |
| Windows                          | 10 and 11                                                     | 11                                                    | 10 and 11                                           | 10 and 11                                     | 10 and 11                                             |
| ARM64 build                      | No                                                            | No                                                    | Yes                                                 | Yes                                           | Experimental                                          |
| Portable ZIP                     | Yes                                                           | Yes                                                   | Yes                                                 | Yes                                           | No                                                    |
| Installer                        | Planned                                                       | Yes                                                   | Yes                                                 | Yes                                           | For sponsors                                          |
| Package managers                 | Planned                                                       | None                                                  | Scoop                                               | winget, Scoop, Chocolatey                     | None                                                  |
| Code signed                      | Planned                                                       | Yes                                                   | No                                                  | Yes                                           | Yes                                                   |
| Session restore                  | No                                                            | Yes                                                   | Yes                                                 | Yes                                           | Yes                                                   |
| Screen reader access to the text | No                                                            | Not stated                                            | Yes                                                 | Yes                                           | Yes                                                   |
| Price                            | Free                                                          | Free                                                  | Free                                                | Free                                          | Free source; builds for sponsors, paid Pro            |
| License                          | MIT                                                           | MIT                                                   | MIT                                                 | MIT                                           | MIT                                                   |

"Ghostty code up to" is the date of the newest Ghostty code each project
says it includes or, for Wintty, that its repository shows. A port can also
pick up single fixes later than that date.

## The projects

### {{name}}

This project. {{name}} aims to be the Windows application that Ghostty does
not have, and [nothing more](/#goals): upstream changes are merged often, and
additions of its own are few. It has tabs, split panes, a quick terminal and
Ghostty's configuration format.

It is behind several of the others in packaging. There is
[one portable x64 ZIP](/download/), without an installer, a package manager
listing or a code signature. It has no session restore or settings window,
it needs OpenGL 4.3, and screen readers cannot read the terminal text.

### Noctty

[Noctty](https://github.com/amanthanvi/noctty), formerly winghostty, has the
widest choice of downloads: installers and portable ZIPs for x64 and ARM64,
and listings in winget, Scoop and Chocolatey. It has a settings window, a
shell picker, session restore, and tab markers for the state of coding agents.

It describes itself as a hard fork. It takes in Ghostty's changes in
scheduled merges, normally after each Ghostty release, and adds product
behavior of its own.

### Wintty

[Wintty](https://wintty.io) puts a WinUI 3 application written in C# around
Ghostty's core, with a Direct3D 12 renderer, vertical tabs, profiles, a
settings window and Mica and Acrylic backdrops.

The source is free to build. The signed installer with automatic updates is
for sponsors of any amount, and the paid Pro edition adds sessions that keep
running after the window closes. The standard builds need a Direct3D 12
graphics card and do not start without one.

### murrtty

[murrtty](https://murrtty.org) is a Win32 application that looks like
Ghostty's Linux app and draws with Direct3D 11, falling back to software
rendering. It has installers and ZIPs for x64 and ARM64, a settings window,
session restore and undo for closed tabs. Its releases are previews and are
not code signed.

Its author also keeps a [comparison](https://murrtty.org/compare) that covers
more projects and features than this page.

### Gooztty

[Gooztty](https://github.com/fukuyori/ghostty) is a Win32 port with a
Direct3D 11 renderer, session restore and a signed installer, documented in
English and Japanese. It describes itself as a preview, and Windows 10 is not
a support target.

## Other projects

- [phalladar/ghostty-windows](https://github.com/phalladar/ghostty-windows):
  a Win32 port for Windows 11 with an installer and a focus on PowerShell.
  Its last release is from October 2026.
- [GhosttyWin32](https://github.com/i999rri/GhosttyWin32): a WinUI 3
  application around Ghostty's core, published as a self-signed MSIX package.
- [GhostInTheWSL](https://github.com/Codavo/ghostinthewsl): a fork made for
  WSL shells only.
- [WispTerm](https://github.com/xuzhougeng/wispterm),
  [hollow](https://github.com/sudo-tee/hollow) and
  [Mostty](https://github.com/missdeer/mostty): terminals of their own design
  that use Ghostty's terminal library, not ports of the application.

## Trying {{name}}

{{name}} runs from a folder and installs nothing, so you can try it beside
another terminal. [Download the ZIP](/download/), extract it and run
`{{exe}}`.
