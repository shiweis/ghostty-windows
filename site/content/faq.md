---
path: /faq/
nav: FAQ
toc: true
schema: faq
title: "GhostWin FAQ: is there a Ghostty for Windows?"
description: "Answers about GhostWin, the unofficial Windows port of Ghostty: whether Ghostty runs on Windows, the old ghostty.exe name, WSL, config location and updates."
---

# {{name}} frequently asked questions

## Is there a Ghostty for Windows?

Not an official one. The Ghostty project supports macOS and Linux and does
not publish a Windows application. {{name}} is an independent,
community-maintained port: it adds a native Windows application to Ghostty's
code and uses the same terminal core, so terminal behavior and configuration
match Ghostty wherever Windows allows. It regularly merges upstream changes.

## Is {{name}} affiliated with the Ghostty project?

No. {{name}} is not an official Ghostty release and is not affiliated with or
endorsed by the Ghostty project. Report problems with {{name}} in
[its own issue tracker]({{issues_url}}), not to the upstream project.

## Why is it called {{name}}, and what happened to Ghostty for Windows?

They are the same project. It was published as "{{former_name}}" up to
version {{last_former_version}}. The Ghostty name and icon belong to the
Ghostty project, and this port is not part of it, so it now has its own
name and icon.

The terminal did not change. Programs still see `TERM=xterm-ghostty` and
`TERM_PROGRAM=ghostty`, the configuration file is still
`{{config_path}}`, and themes and shell integration work as before. What
changed is the executable, the window and dialog titles, and the names of the
downloads.

## I have ghostty.exe on Windows. What should I do?

Nothing urgent. Versions up to {{last_former_version}} ship `{{former_exe}}`
in `{{former_asset}}` and keep working. In later releases the executable is
`{{exe}}` and the download is `{{asset}}`. When you update, change
shortcuts, scripts and `PATH` entries that name `{{former_exe}}`.
Your configuration stays where it is.

## Does it need WSL?

No. {{name}} is a native Windows program. It runs cmd.exe, PowerShell, Git
Bash and other console programs directly through ConPTY. WSL is optional, and
[one config line](/shells/#wsl) opens a WSL shell by default.

## Which versions of Windows does it support?

64-bit (x64) Windows 10 and Windows 11, with a graphics driver that supports
OpenGL 4.3 or later. Only x64 builds are published.

## Is it free?

Yes. {{name}} is open source under the MIT license, the same license as
Ghostty. The source is on [GitHub]({{repo_url}}).

## How do I install it?

[Download](/download/) the installer and run it. It needs no administrator
rights. Or download the portable ZIP, extract it to any folder, keep its files
together and run `{{exe}}`. Releases up to {{first_setup_after}} have only the
ZIP.

## Can I install it with winget, Scoop or an MSI?

Not yet. winget and Scoop listings are planned. An MSI package is not. Until
then, use the [installer or the portable ZIP](/download/).

## Where is the configuration file?

`{{config_path}}`. Press [[Ctrl+,]] to open it and [[Ctrl+Shift+,]] to
reload it. See [Configuration](/configuration/) for the details.

## Can I reuse my Ghostty config from macOS or Linux?

Yes. {{name}} reads the same configuration format and options. Options that
only apply to GTK or macOS have no effect on Windows.

## How do I change the default shell?

Set `command` in the config file, for example `command = pwsh.exe -NoLogo`
for PowerShell 7 or `command = wsl.exe ~` for WSL. Without it, {{name}}
starts the program named by the `SHELL` environment variable, or `cmd.exe`.
The [shells page](/shells/) has examples for each shell.

## How do I open the quick terminal?

Bind a key to it first; there is no default. Add
`keybind = global:ctrl+grave_accent=toggle_quick_terminal` to the config
file, reload, and press [[Ctrl]] with the backtick key from any application.

## How do I update {{name}}?

{{name}} shows a notification when a newer version is out. If you used the
installer, click it to install the update. Otherwise download the new ZIP and
replace the old folder with its contents. Version {{first_setup_after}} and
earlier only notify. [More about updates](/download/#updates).

## Why does it not start in a virtual machine or a remote session?

{{name}} renders with OpenGL 4.3 or later. Virtual machines and remote
sessions without GPU acceleration often provide only OpenGL 1.1, which is not
enough. Enable GPU acceleration or install the vendor's graphics driver.

## What is missing compared to Ghostty on macOS and Linux?

The `undo` and `redo` actions, and live thumbnails in the tab overview. Version
{{first_setup_after}} and earlier also lack screen reader access to the terminal
text. Secure keyboard entry is a macOS feature. The [home page](/#what-differs-from-ghostty-on-macos-and-linux)
lists the differences and the roadmap tracks them.

## Where do I report a bug or ask for a feature?

In the [{{name}} issue tracker]({{issues_url}}). Search the existing issues
first, and include your Windows version, the {{name}} version and steps to
reproduce the problem.

Feature requests are weighed against the
[project's goals](/#goals). A change to the Windows
application fits. A change to terminal behavior, the configuration format or
anything else that all platforms share belongs
[upstream]({{upstream_url}}), and arrives here with the next merge.
