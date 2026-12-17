---
path: /privacy/
title: "Privacy policy of GhostWin"
description: "GhostWin has no telemetry, crash reporting or accounts. It asks GitHub for the latest version, which you can turn off. See every connection it makes."
---

# Privacy policy

{{name}} has no telemetry, no crash reporting, no advertising and no accounts.
The project receives no information about you or about what you do in the
terminal.

## Update check

When {{name}} starts, at most once an hour, it asks GitHub for the version
number of the latest release. "Check for updates" does the same when you choose
it.

The request goes to `api.github.com`. It contains the name of the program and
no version, identifier or cookie. Like any web server, GitHub sees your IP
address; the
[GitHub privacy statement](https://docs.github.com/en/site-policy/privacy-policies/github-general-privacy-statement)
applies. In version 1.4.1 and earlier, Windows can add cookies that it already
stored for GitHub. {{name}} compares the versions on your computer and keeps the time of
the last check in `%LOCALAPPDATA%\ghostty`.

To turn the automatic check off, add this to the
[config file](/configuration/):

```
auto-update = off
```

## What you start yourself

Programs that you run in the terminal use the network on their own terms.
{{name}} opens a web page only when you click a link, a notification or a menu
entry, and your browser then loads it.

With the `ssh-terminfo` or `ssh-env` shell integration feature, both off unless
you set them, `ssh` also passes terminal settings to the server you connect to.

## The installer

The installer makes no network connection. Uninstalling keeps your
configuration in `%LOCALAPPDATA%\ghostty`; delete that folder to remove it.

## This website

This site uses no cookies, scripts or analytics. Cloudflare hosts it and
processes requests for it. Downloads come from GitHub.
