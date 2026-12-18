---
path: /
layout: home
schema: software
title: "GhostWin: an unofficial Ghostty terminal port for Windows"
description: "GhostWin brings the Ghostty terminal to Windows 10 and 11 as a native, GPU-accelerated app with tabs, split panes and a quick terminal. An unofficial port."
---

<div class="hero">
<div class="title">
<img class="icon" src="/assets/icon.svg" width="112" height="112" alt="">
<h1>{{name}}<span class="cursor" aria-hidden="true"></span></h1>
</div>
<p class="lede">{{name}} brings the Ghostty terminal to Windows 10 and Windows 11: a native, GPU-accelerated <code>{{exe}}</code> with tabs, split panes and a drop-down quick terminal. No WSL, Cygwin or compatibility layer required.</p>
<p class="port">An unofficial Windows port of <a href="{{upstream_url}}">Ghostty</a>. Formerly {{former_name}}. Not affiliated with the Ghostty project.</p>
<p class="actions"><a class="button" href="/download/">Download for Windows</a> <a class="button quiet" href="{{repo_url}}">Source on GitHub</a></p>
<p class="meta">Latest release {{latest_version}} ({{latest_date}}) · 64-bit Windows 10 and 11 · MIT license</p>
</div>

<figure class="shot">
<img src="/assets/screenshot.png" width="{{screenshot_width}}" height="{{screenshot_height}}" alt="{{screenshot_alt}}" fetchpriority="high">
<figcaption>Tabs for WSL, PowerShell 7 and Command Prompt with three split panes.</figcaption>
</figure>

## Looking for Ghostty for Windows?

Ghostty officially supports macOS and Linux and has no Windows app of its own.
{{name}} is an independent, community-maintained port that fills that gap. It
adds a native Win32 application to Ghostty's code and shares the terminal
emulation, renderer and font system with the macOS and Linux apps, so the
terminal behaves the same and reads the same configuration file. The port
regularly merges upstream changes.

Until version {{last_former_version}} the project was published as
"{{former_name}}". The Ghostty name and icon belong to the Ghostty project, so
the port now has a name and an icon of its own. [The FAQ](/faq/) has the details.

## What {{name}} aims to be {#goals}

{{name}} exists to fill one gap: Ghostty has no Windows application. It aims
to be what such an application would be, and nothing more.

- **Current with upstream.** The terminal emulation, renderer, font system
  and configuration are Ghostty's, and upstream changes are merged regularly.
  When upstream ships something the port did differently, upstream's version
  replaces the port's.
- **No bloat.** {{name}} is not a different terminal built on Ghostty. The
  reference is Ghostty's macOS application, and additions of the port's own
  are few and small.
- **Native on Windows.** A Win32 application with native tabs, split panes,
  IME input and a ConPTY backend. No WSL, Cygwin, Electron or compatibility
  layer underneath.

## What you get

<ul class="panes">
<li><strong>A native Win32 app</strong> One <code>{{exe}}</code>, as an installer that updates itself or as a portable ZIP. No WSL, Cygwin, MSYS2 or Electron underneath.</li>
<li><strong>GPU rendering</strong> OpenGL with DirectComposition, including translucent windows with an acrylic-style blur behind them.</li>
<li><strong>Tabs and split panes</strong> Drag tabs and panes between windows, rename and color tabs, zoom or equalize splits, merge tabs into splits, and undo a close.</li>
<li><strong>Quick terminal</strong> A drop-down terminal that slides in from a screen edge on a global hotkey, whichever application has focus.</li>
<li><strong>Every Windows shell</strong> PowerShell 7, Windows PowerShell 5.1, cmd.exe, WSL distributions, Git Bash and SSH, all through ConPTY.</li>
<li><strong>Modern terminal protocols</strong> Kitty graphics, Kitty clipboard (OSC 5522), OSC 52, desktop notifications and taskbar progress.</li>
<li><strong>International input</strong> Inline IME composition for Japanese, Chinese and Korean, and AltGr layouts that encode correctly.</li>
<li><strong>Fonts and themes</strong> HarfBuzz text shaping, Windows system font discovery and hundreds of bundled color themes.</li>
<li><strong>Ghostty's configuration</strong> The same <code>config.ghostty</code> format, hot reload, command palette and keybindings as on macOS and Linux.</li>
</ul>

## Start in three steps

1. [Download](/download/) {{name}} from GitHub: the installer or the portable
   ZIP.
2. Run the installer, or extract the ZIP to any folder.
3. Start {{name}} from the Start menu, or run `{{exe}}`.

{{name}} needs 64-bit (x64) Windows 10 or Windows 11 and a graphics driver
with OpenGL 4.3 or later. It opens `cmd.exe` until you
[choose another shell](/shells/).

## Your shells, unchanged

{{name}} starts console programs directly through ConPTY, the pseudoconsole
that Windows provides, and ships Microsoft's console host beside the
executable so terminal protocols behave the same on every Windows version.
PowerShell gets prompt marks, working-directory tracking and window titles
without a profile edit. One line of configuration opens WSL, PowerShell 7 or
Git Bash by default:

```
command = wsl.exe ~
```

[Set up PowerShell, WSL, cmd and Git Bash](/shells/)

## Bring your Ghostty config

The configuration file is `{{config_path}}`. It uses Ghostty's format and
options, so a file from macOS or Linux works as it is; options that only apply
to GTK or macOS have no effect. Press [[Ctrl+,]] to open the file and
[[Ctrl+Shift+,]] to reload it.

[Configuration on Windows](/configuration/) ·
[Keyboard shortcuts](/keyboard-shortcuts/)

## What differs from Ghostty on macOS and Linux

The port aims to match upstream wherever Windows allows. These are the gaps
today:

- The tab overview is a searchable list of titles. Live thumbnails are planned.
- Secure keyboard entry is a macOS feature and has no Windows counterpart.
- Screen readers read the visible terminal text. Colors and other text styles
  are not reported.
- Undo cannot bring back a window that was the last one, because {{name}}
  quits when it closes. Set `quit-after-last-window-closed = false` to keep it.
- Releases are not code-signed yet, so Windows may show a warning before the
  first start. The [code signing policy](/code-signing/) describes the plan.
- Updates install from the notification only in a copy that came from the
  installer. The portable ZIP is replaced by hand.
- ConPTY sits between the shell and the terminal and can consume some escape
  sequences before they reach {{name}}.

The [roadmap]({{source_url}}/ROADMAP.md) tracks the remaining work, and the
[changelog](/changelog/) lists what each release changed.
