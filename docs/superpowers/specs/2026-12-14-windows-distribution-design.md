# Windows Distribution — Design

**Status:** Design approved. Phase 1 is done, phase 2 has an implementation
plan (`docs/superpowers/plans/2026-12-16-windows-installer.md`), and phases 3
to 5 have none yet.
**Date:** 2026-12-14
**Author:** Shiwei Song

> **Names.** This design was approved while the project was called Ghostty for
> Windows. It now uses the names from "Naming" in `DEVELOPMENT.md`: GhostWin,
> `ghostwin.exe` and `ghostwin-x64-<version>`. Upstream's identifiers stay,
> such as the configuration directory `%LOCALAPPDATA%\ghostty`. The winget and
> Scoop identifiers are open (see section 6).
>
> **Phase 1.** Sections 1 and 2 record the design. "Releases" in
> `DEVELOPMENT.md` describes the release process as it works today.

## Problem

When this design was written, GhostWin reached users through one channel: a
portable ZIP that a maintainer built by hand in WSL and attached to a
`win-vX.Y.Z` GitHub release. That left five gaps.

1. **Releases have no definition.** Six releases shipped between 2026-03-31
   and 2026-11-24 at irregular intervals, and nothing says when a build is
   ready or what a version number means. Fixes wait on `main` in the
   meantime: 49 commits have landed since win-v1.4.0 and no user can get
   them without building from source.
2. **Releases are hand-built.** Windows CI compiles and checks the release
   payload on every push to `main` but uploads nothing. The published ZIP
   comes from one developer's machine.
3. **Installing is manual.** The user extracts a ZIP and keeps four items
   together. There is no Start menu entry, `PATH` entry, uninstaller or
   package-manager listing.
4. **Nothing is signed.** A downloaded build names no publisher and can
   trigger the Microsoft Defender SmartScreen warning before first launch.
5. **The update check only notifies.** It reads the GitHub REST API, shows a
   tray balloon and opens the releases page. The user then repeats the
   manual install.

## Goals

- Two release channels with written rules: **tip** for every change on
  `main`, **stable** for a tip build that has been promoted.
- Every published file is built, checked and published by CI from a commit
  on GitHub.
- A per-user installer that needs no administrator rights, alongside the
  portable ZIP.
- Updating never closes a running terminal session.
- An in-app updater that follows the user's channel and can install the
  update, not just announce it.
- Listings on winget and Scoop that stay current without manual work.

## Non-goals

- MSIX, Microsoft Store and MSI packages.
- An all-users (administrator) install.
- ARM64 builds. Asset names keep the `x64` part so ARM64 can be added later.
- Delta updates and a self-hosted update server.
- A Chocolatey package. Revisit if users ask for it.
- A title bar or tab bar "update available" indicator. The tray notification
  stays the only prompt.

## Overview

The work is five phases. Each one ships on its own and gets its own
implementation plan. Later phases depend on earlier ones as shown.

| Phase | Delivers                                         | Depends on |
| ----- | ------------------------------------------------ | ---------- |
| 1     | Release model, CI-built tip and stable releases  |            |
| 2     | Per-user installer and the installed layout      | 1          |
| 3     | Code signing in the release workflow             | 1          |
| 4     | Channel-aware updater that can install           | 1, 2       |
| 5     | winget and Scoop listings, README, announcements | 2          |

Phase 3 has an external lead time, so its application starts when phase 1
does.

## 1. Release model

### Channels

| Channel | Published when                                | GitHub release                     |
| ------- | --------------------------------------------- | ---------------------------------- |
| tip     | Windows CI passes on a push to `main`         | One rolling pre-release, tag `tip` |
| stable  | A maintainer pushes an annotated `win-vX.Y.Z` | One release per tag                |

The build already has both channels: `build_config.release_channel` is
`tip` when the version has a pre-release part and `stable` otherwise, and
the version code in `src/build/Config.zig` ignores a tag named `tip`.

### Version numbers

Stable versions follow the release line of Ghostty for macOS. (Changed on
2026-12-15. The first design used the fork's own semantic versions, with a
minor step for every upstream merge or feature. That would have reached 1.5.0
before upstream did.)

- **Major and minor** are those of the newest stable Ghostty release that
  has been merged (`1.4.x` to `1.5.0` when `v1.5.0` is merged). The fork
  follows upstream `main`, so a build can already contain commits meant for
  the next line; that does not change them.
- **Patch** (`1.4.0` to `1.4.1`) counts the fork's releases on that line,
  whatever they contain. It is unrelated to upstream's patch number.

Tip versions are derived, never chosen:

```
<stable X.Y.(Z+1)>-tip.<N>+<short commit hash>
```

`X.Y.Z` is the newest `win-v` tag reachable from the commit and `N` is the
number of commits since that tag, both taken from
`git describe --tags --long --match 'win-v*'`. CI passes the result as
`-Dversion-string`. Today's `main` (`win-v1.4.0-49-g51f30742d`) becomes
`1.4.1-tip.49+51f30742d`.

This form gives the ordering the updater needs, using plain semantic-version
precedence:

- Tip builds order by `N`, which is compared as a number.
- Every tip build is older than the next stable release, whether that turns
  out to be `1.4.1` or `1.5.0`.
- After `win-v1.5.0` is tagged, tip continues as `1.5.1-tip.1`, which is
  newer than `1.5.0`.

`ghostwin +version` gains one line, `upstream`, that prints the application
version from `build.zig.zon` (currently `1.4.1-dev`). That file tracks
upstream, so the line tells users which upstream Ghostty the build is based
on.

### Promotion policy

A commit on `main` may be tagged stable when all of these hold:

1. Its tip build, or an earlier tip build that differs from it only by
   fixes, tests and documentation, has been published for at least 7 days.
2. No open issue is labelled `priority: P0` or `priority: P1`.
3. Windows CI passed on the commit.
4. `CHANGELOG.md` has a `## win-vX.Y.Z — YYYY-MM-DD` section for it.

Rule 1 means a new feature or an upstream merge restarts the 7 days, and a
fix does not. The maintainer applies it by reading the changelog; there is
no tooling for it.

Rule 4 means the tagged commit is normally the changelog commit at the head
of `main`. Releasing an older commit uses a release branch (see Hotfixes).

The target cadence is one stable release a month. A month with no
user-visible change gets no release.

### Hotfixes

A serious bug in stable is fixed on `main` first. If `main` then meets the
promotion policy apart from the 7 days for that fix, tag `main`. Otherwise
create `release/X.Y` from the stable tag, cherry-pick the fix, tag the
branch, and merge the tag back into `main` so tip versions move past it.
Release branches are the exception and are deleted after the merge.

## 2. Release pipeline

### Packaging script

Packaging moves into `dist/windows/package.ps1`, which runs natively on
Windows under PowerShell 5.1 and 7. It has three stages:

| Stage      | Reads                 | Writes                                            |
| ---------- | --------------------- | ------------------------------------------------- |
| `stage`    | the build prefix      | the files to ship, checked by `verify-build.ps1`  |
| `pack`     | the staged files      | the ZIP and, from phase 2, the installer          |
| `manifest` | the ZIP and installer | `SHA256SUMS.txt` and `update.json` (next section) |

Run without a stage, it does all three. The stages exist so that the stable
workflow can sign `ghostwin.exe` between `stage` and `pack`, and the
installer between `pack` and `manifest` (phase 3). Hashes are always taken
from the final files.

A release publishes four files:

- `ghostwin-x64-<AssetVersion>.zip`
- `ghostwin-x64-<AssetVersion>-setup.exe` (from phase 2)
- `SHA256SUMS.txt`
- `update.json`

ZIP entries use forward slashes. Today's fallback through `Compress-Archive`
on PowerShell 5.1 writes backslashes, which some extractors mishandle, so
the script builds the archive with `System.IO.Compression` and explicit
entry names, and a test asserts the separator.

`dist/windows/package.sh` keeps its interface (`--release`, `--candidate`)
and becomes a wrapper: it builds, then calls `package.ps1` through
`powershell.exe`. Local packaging and CI share one implementation.

`AssetVersion` is the version for stable (`1.5.0`) and the literal `tip`
for tip, so tip assets have permanent URLs.

### Release manifest

Every release carries `update.json`. It is the only file the updater reads.

```json
{
  "schema": 1,
  "channel": "tip",
  "version": "1.4.1-tip.49+51f30742d",
  "commit": "<40 hex digits>",
  "published_at": "2026-12-14T09:30:00Z",
  "notes_url": "https://github.com/shiweis/ghostwin/releases/tag/tip",
  "assets": {
    "zip": { "url": "<download URL>", "sha256": "<hex>", "size": 19110712 },
    "installer": {
      "url": "<download URL>",
      "sha256": "<hex>",
      "size": 20480000
    }
  }
}
```

`channel` is `stable`, `tip`, or `dev` for a package that is neither, such
as a pull request build or a local one. A `dev` manifest is never published.

`assets.installer` is absent until phase 2. The manifest is fetched from
release download URLs instead of the REST API, which allows an address only
60 unauthenticated requests an hour. A test on 2026-12-14 showed that
download URLs do not use that allowance; GitHub does not document this.

- stable: `https://github.com/shiweis/ghostwin/releases/latest/download/update.json`
- tip: `https://github.com/shiweis/ghostwin/releases/download/tip/update.json`

Versions up to 1.4.0 keep working: they read
`api.github.com/.../releases/latest`, which skips pre-releases and still
returns the newest `win-v` tag.

### Tip publishing

`windows-ci.yml` changes in two places.

- The `release` job computes the tip version on pushes to `main`, passes it
  as `-Dversion-string`, runs `package.ps1` and uploads the output as a
  workflow artifact kept for 30 days. Pull requests build as they do today.
- A new `publish-tip` job runs on pushes to `main` after every other job
  succeeds. It is the only job with `contents: write`.

`publish-tip` does this, in order:

1. Stop if every file changed since the published tip commit matches
   `*.md`, `docs/**`, `test/**` or `images/**`. Tip users are not prompted
   for changes that cannot affect them. Workflow files count as changes:
   they hold the build's flags and the Zig version.
2. Stop if the published `update.json` already has a version that is not
   older than this one. Runs can finish out of order.
3. Move the `tip` tag to the commit, and create the `tip` release if it
   does not exist yet. The tag moves before anything else changes, so a
   refused push leaves the published build untouched.
4. Delete `update.json` from the `tip` release and replace the ZIP,
   installer and `SHA256SUMS.txt`.
5. Rewrite the release body: version, commit, the `Unreleased` section of
   `CHANGELOG.md` and a compare link to the last stable tag.
6. Upload the new `update.json`.

Uploading the manifest last means a client never sees a manifest that
describes files that are not there. During steps 4 to 6 the manifest is
missing, which the updater treats as "no update".

The job has its own concurrency group and does not cancel a run in
progress.

### Stable publishing

A new workflow, `windows-release.yml`, runs when a `win-v*` tag is pushed,
or when `windows-promote.yml` starts it on a tag (see below).

1. Check that the tag is annotated, matches `win-vX.Y.Z`, and that
   `CHANGELOG.md` has its section.
2. Run Windows CI on the tag. `windows-ci.yml` gains `workflow_call` so the
   release workflow reuses the same jobs. Its `release` job takes the
   version from the tag, as the build already does, packages with
   `AssetVersion` set to that version, and uploads the packaged files as
   the `windows-package` artifact. From phase 3 it also uploads the staged
   files, so that signing can sit between staging and packing.
3. With signing off, use the packaged files as they are. With signing on
   (phase 3), sign the staged `ghostwin.exe`, run `pack`, sign the installer
   and run `manifest`. Either way, nothing is compiled a second time.
4. Attest the final files.
5. Create a **draft** release. The notes are the tag's `CHANGELOG.md`
   section. When every file is attached, publish it, unless the run was
   asked to stop at the draft.

A pushed tag always stops at the draft: a maintainer reads it and publishes
it. Because drafts are invisible to `releases/latest`, no client sees a
release before it is complete.

A second workflow, `windows-promote.yml`, does the manual part in one step.
A maintainer runs it on `main` and picks `patch`, `minor` or `major`. It:

1. Works out the next version from the last `win-v` tag, and stops if it
   would not be newer than every existing release tag.
2. Stops unless `CHANGELOG.md` has entries under `Unreleased`, no issue
   labelled `priority: P0` or `priority: P1` is open, and Windows CI has
   passed on the commit. It warns, without stopping, when the newest change
   to the build was committed less than 7 days ago, since it cannot tell a
   fix from a feature.
3. Moves the `Unreleased` entries under the release heading, updates the
   version fields in `ghostty.rc`, commits, tags, and pushes the commit and
   the tag together.
4. Starts `windows-release.yml` on the tag, and Windows CI on `main` so that
   tip moves past the new release. A push made with a workflow's token
   starts no workflow by itself, which is why these are started explicitly.

Starting a release stays a maintainer decision. A release on a schedule was
considered and left out: it would have to choose the version and judge
readiness without a person, and once releases are signed (phase 3) each one
needs a manual approval anyway.

The release procedure becomes: run Windows Promote. The hand-built ZIP and
`gh release create` steps go away.

### Provenance

Both workflows record a build provenance attestation for each published
file with `actions/attest`. Users can check a download with:

```bash
gh attestation verify <file> -R shiweis/ghostwin
```

## 3. Installer

The installer is built with Inno Setup from
`dist/windows/installer/ghostwin.iss`. It installs for the current user only
(`PrivilegesRequired=lowest`), so it never shows a UAC prompt, and winget
can drive it silently. CI compiles it with the Inno Setup on the
`windows-latest` image (6.7.1 on 2026-12-14) and logs the version.

### Installed layout

```
%LOCALAPPDATA%\Programs\GhostWin\
  ghostwin.exe                stable path: shortcuts, PATH, pins
  unins000.exe, unins000.dat  Inno Setup uninstaller
  app-<version>\
    conpty.dll
    OpenConsole.exe
    share\                    themes, shell integration, terminfo, licenses
```

`ghostwin.exe` looks for its console runtime and resources in
`app-<its own version>\` beside itself first, then beside itself. The second
location is today's portable layout, which the ZIP keeps. Two places change:

- `src/os/Conpty.zig`: `siblingPath` callers try the versioned directory
  first.
- `src/os/resourcesdir.zig`: the Windows sentinel search adds
  `app-<version>\share\terminfo\ghostty.terminfo`. This comes before
  `GHOSTTY_RESOURCES_DIR`, which every GhostWin shell exports: a new version
  started from a shell of an old one must not use the old one's directory.

### Updating while GhostWin runs

Windows cannot overwrite a running executable but can rename it. The
installer uses that, in this order:

1. Write the complete `app-<new version>\` directory.
2. Rename the existing `ghostwin.exe` to `ghostwin-<n>.old.exe`.
3. Write the new `ghostwin.exe`.
4. Delete every `.old.exe` file. Windows refuses while one is running. Only
   when all of them are gone, remove the older `app-*` directories; otherwise
   leave them for the next run.

(Step 4 changed on 2026-12-16. The first design took a failed rename of the
directory as the in-use test. The phase 2 prototype showed that Windows
renames a directory whose executables and DLLs are running, and then lets its
other files be deleted.)

A running GhostWin keeps its executable image and its own `app-<version>\`,
so open sessions and any new tabs in that process keep a matching console
runtime and resources. The next start uses the new version. If the
installer fails at any step, it puts the old executable back.

The versioned directory is what keeps `conpty.dll` and `OpenConsole.exe`
paired. Renaming all three binaries aside in one flat directory would be
simpler, but an old process would then start the new `OpenConsole.exe` from
its already-loaded old `conpty.dll`.

`CloseApplications` is set to `no`. With the default, a silent Inno Setup
run closes every application that holds one of its files, and silent runs
are what winget and the updater use. If a file is locked all the same, a
silent run aborts with exit code 5, which the updater reports as a failure.

### Installer options

| Option                           | Default |
| -------------------------------- | ------- |
| Start menu shortcut              | always  |
| Add GhostWin to `PATH` (user)    | on      |
| "Open GhostWin here" for folders | on      |
| Desktop shortcut                 | off     |

"Open GhostWin here" registers under `HKCU\Software\Classes\Directory` and
`Directory\Background` and runs
`ghostwin.exe --working-directory="%V."`. The dot keeps the closing quote
intact for a drive root, where `%V` ends in a backslash; the entry is also
registered under `Drive`. An update keeps the choices made at
first install.

The uninstall entry shows the full version string. The `AppId` is a GUID
fixed in `ghostwin.iss` and never changed, so updates and winget recognise
the install.

### Uninstall

The uninstaller refuses to run while GhostWin is running and says so. It
removes the install directory, shortcuts, `PATH` entry and registry keys.
It leaves `%LOCALAPPDATA%\ghostty` (configuration and state) in place.

## 4. Code signing

Stable releases are signed: `ghostwin.exe` first, then the installer built
around it. Tip builds are not signed, because the signing service has a
person approve every request.

`conpty.dll` and `OpenConsole.exe` are Microsoft's binaries and ship exactly
as Microsoft built them. The service's terms forbid signing another
project's binaries and allow shipping them inside a signed installer.

The service is SignPath Foundation's programme for open-source projects. It
is free and signs from GitHub Actions. Its terms, read on 2026-12-14, mean:

- The certificate names "SignPath Foundation" as the publisher, not the
  project.
- Acceptance is at the Foundation's discretion and asks for "a certain
  verifiable reputation". No lead time is published.
- The README needs a "Code signing policy" section with the team roles and
  a privacy statement.
- Every account with access needs multi-factor authentication, on SignPath
  and on GitHub.
- Each signing request is approved by hand. A stable release has two: one
  for `ghostwin.exe` and one for the installer.
- The build must run on GitHub-hosted runners and hand over the unsigned
  files as workflow artifacts. Phase 1 already works that way.

Applying is a maintainer action and starts with phase 1. The signing steps
sit behind a repository variable. While it is off, releases are unsigned
and everything else works, so phases 1, 2 and 4 can ship before a
certificate exists.

Signing does not remove the SmartScreen warning at once. Microsoft says
reputation still has to accumulate, which can take several weeks and
hundreds of clean installs, whatever the certificate. What signing gives
from the first day is a named publisher and a way for Windows and the
updater to detect a tampered file. Until reputation builds, and for tip
builds, the README explains the prompt and points to
`gh attestation verify`.

If the Foundation declines, the alternatives cost money. Microsoft's
Artifact Signing is USD 9.99 a month but accepts individual developers only
in the United States and Canada. Otherwise it is a code-signing certificate
from a certificate authority. Only the signing steps would change.

## 5. Updater

The update code moves out of `src/apprt/win32/App.zig` (3,750 lines) into
`src/apprt/win32/Updater.zig`. `App.zig` keeps the message handling and the
tray balloon.

### Configuration

Both existing options apply to Windows; no option is added.

- `auto-update-channel`: `stable` or `tip`. Unset means the channel of the
  running build, which is already how the default is computed. Its
  documentation drops "macOS only".
- `auto-update`:
  - `off`: no automatic check.
  - `check`: check and notify. This stays the default.
  - `download`: check, download, verify and install in the background, then
    notify. Because an install never touches running sessions, this is
    safe to do unattended.

The `check_for_updates` action still forces a check in every mode.

### Install kinds

The updater acts according to how GhostWin was installed, decided at each
check:

| Kind      | Detected by                                    | On a newer version                                          |
| --------- | ---------------------------------------------- | ----------------------------------------------------------- |
| installed | Setup's uninstall entry names this directory   | Offer or perform the install                                |
| managed   | a `package-manager` file beside `ghostwin.exe` | Notify and name the manager's update command                |
| portable  | neither                                        | Notify; clicking opens the release page (today's behaviour) |

`package-manager` is a one-word text file that a package manager's manifest
writes. Scoop writes `scoop`. A winget install uses the installer, so it is
the `installed` kind; winget reads the new version from the uninstall entry
after an in-app update.

### Flow

1. At startup and every 24 hours while GhostWin runs, fetch the channel's
   `update.json`. The existing limit of one check an hour across all
   GhostWin processes stays.
2. Stop unless its version is newer than the running version by
   semantic-version precedence. The updater never installs an older or
   equal version. A development build on the tip channel compares the
   manifest's `published_at` with its own build time instead, because its
   version number always sorts before a tip version.
   Stop too if the version that Setup registered for this directory is the
   same or newer: a GhostWin that was running during an update still has the
   old version number. Version directories do not count, because an
   interrupted update can leave one behind.
3. `check`, or any kind other than installed: show the balloon. For the
   installed kind the text is "Click to install" and a click continues at
   step 4.
4. Download `assets.installer` to `%LOCALAPPDATA%\ghostty\updates\`.
5. Verify it (below).
6. Run it with
   `/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /DIR=<this copy> /LOG=<file>`.
7. On exit code 0, show "GhostWin <version> is installed and will be used the
   next time GhostWin starts", and delete the download.

### Verification

The updater installs a download only if all of these hold:

- The manifest's asset URL starts with
  `https://github.com/shiweis/ghostwin/releases/download/`.
- The file's size and SHA-256 match the manifest.
- From phase 3 on, when signed builds exist: on the stable channel, if the running `ghostwin.exe` has a valid
  Authenticode signature, the installer has a valid signature from the same
  subject. A signed stable build therefore never replaces itself with an
  unsigned one. Tip builds are unsigned, so the tip channel relies on the
  first two checks.

Steps 4 to 7 run under a named mutex. A second GhostWin process that finds
it held skips its own download, so two processes never run the installer at
once.

### Failures

Any failure (network, missing manifest, mismatch, non-zero installer exit)
is logged. It is shown as a balloon that links to the release page if the user
asked for the check or the update, or if an update failed in `download` mode.
An automatic check that cannot reach GitHub says nothing. Automatic checks do
not try an installer again that failed its verification or its run; they know it
by its hash, in the `failed` file of the `updates` folder. Nothing retries in a
loop. If a tip build was replaced during its download, the updater continues
with the new one.

### Channel changes

Setting `auto-update-channel = tip` on a stable build moves it to tip at the
next check, because every tip version is newer than the stable it follows.
Setting `stable` on a tip build keeps that build until a newer stable
release exists. The updater does not downgrade.

### Privacy

The updater makes unauthenticated `GET` requests to `github.com` and its
download hosts and sends nothing else. The `auto-update` documentation
keeps its existing privacy statement.

## 6. Listings

Listings are stable-only.

**Open, for the maintainer to decide:** the winget package identifier and
moniker, and the Scoop package name. The first design named them after Ghostty
for Windows, which no longer applies. They have to be chosen before anything
is submitted, because users and the package managers refer to them from then
on.

- **winget:** uses the installer (`InstallerType: inno`, `Scope: user`)
  instead of the draft's portable ZIP. That removes the draft's open question
  about `conpty.dll` and symbolic links. winget supplies Inno Setup's silent
  switches itself. The first version is a hand-made pull request to
  `microsoft/winget-pkgs`, which asks the submitter to sign Microsoft's
  contributor agreement. After that, a job in `windows-release.yml` runs
  `wingetcreate update --submit` when a release is published. It needs a
  GitHub token in a repository secret, which the maintainer creates.
- **Scoop:** uses the ZIP and is proposed directly to the Extras bucket.
  Extras asks for 100 stars or 50 forks, and the repository has 101 stars. The manifest sets `checkver` to the regex
  `win-v([\d.]+)`, because Scoop's default does not match the tag prefix;
  the bucket's automation then follows new releases. The manifest also
  writes the `package-manager` file. If Extras declines, the same manifest
  goes into a bucket repository under the maintainer's account.

The drafts on the local branch `packaging/winget-scoop` are the starting
point. That branch is rebased and reworked in phase 5, not merged as is.

## 7. README and announcements

The README's install section lists, in this order: the installer, winget,
Scoop, the portable ZIP, and tip builds with their permanent links. An
install command appears only once its listing is live.

Announcing is a maintainer action, done once a signed installer and the
winget listing exist, since those are the first impression: a release post
with screenshots, and posts to the communities where terminal users
already look. Each one states that this is an unofficial community fork.

## Testing

Every phase adds automated tests that run in Windows CI without a GPU or
input.

| Phase | Test                                                                                                 |
| ----- | ---------------------------------------------------------------------------------------------------- |
| 1     | Tip version derivation from `git describe` output, including a tag on the commit itself              |
| 1     | `std.SemanticVersion` orders `tip.9` before `tip.10`, and any tip before the next stable (unit test) |
| 1     | `test_package.ps1`: ZIP entry separators, `update.json` fields, `SHA256SUMS.txt` matches the files   |
| 1     | Changelog section extraction for release notes                                                       |
| 2     | Silent install to a temporary directory, layout check, `ghostwin.exe +version` runs                  |
| 2     | Install a second version over the first while a suspended `ghostwin.exe` process holds the old files |
| 2     | Unit tests for the versioned-directory lookup in `Conpty.zig` and `resourcesdir.zig`                 |
| 2     | Uninstall removes files, `PATH` entry and registry keys, and keeps `%LOCALAPPDATA%\ghostty`          |
| 3     | Release workflow fails if signing is on and `ghostwin.exe` or the installer lacks a valid signature  |
| 4     | Unit tests: manifest parsing, version comparison, install kind, URL prefix, size and hash check      |
| 4     | Unit test: the whole flow against a local web server and a fixture installer                         |
| 5     | `winget validate` on the manifest and Scoop's manifest checks                                        |

The second phase 2 test creates the process with `CREATE_SUSPENDED`. That
maps the executable exactly as a running GhostWin does and needs no window,
so it runs on hosted runners.

## Files changed

| Phase | File                                                                                        |
| ----- | ------------------------------------------------------------------------------------------- |
| 1     | `.github/workflows/windows-ci.yml`: tip version, artifact, `publish-tip`, `workflow_call`   |
| 1     | `.github/workflows/windows-release.yml`: new                                                |
| 1     | `dist/windows/package.ps1`: new; `dist/windows/package.sh`: becomes a wrapper               |
| 1     | `test/win32/test_package.ps1`, `src/cli/version.zig`                                        |
| 1     | `DEVELOPMENT.md`, `AGENTS.md`, `CHANGELOG.md`: release policy and procedure                 |
| 2     | `dist/windows/installer/ghostwin.iss`: new; `src/os/Conpty.zig`, `src/os/resourcesdir.zig`  |
| 2     | `test/win32/test_installer.ps1`: new; `dist/windows/verify-build.ps1`: installed layout     |
| 3     | `.github/workflows/windows-release.yml`: signing requests; `README.md`: code signing policy |
| 4     | `src/apprt/win32/Updater.zig`: new; `src/apprt/win32/App.zig`, `src/config/Config.zig`      |
| 5     | `dist/windows/packaging/`: manifests; `README.md`                                           |

## Risks

- **Renaming a running executable inside Inno Setup.** The rename is done
  in the script's code section before files are copied. If that proves
  unreliable, the fallback is to stage the download and run the installer
  the next time GhostWin starts with no other instance running. A prototype
  proved the rename on 2026-12-16; the phase 2 plan records the results.
- **Signing approval.** SignPath Foundation may decline or take weeks.
  Nothing else waits on it; section 4 lists the paid alternatives.
- **A different certificate later.** Signed stable builds refuse an
  installer from another publisher. After a change of certificate, their
  users get one failure notice that links to the release page and install
  by hand once.
- **The generated uninstaller.** Inno Setup signs its uninstaller only when
  signing runs during compilation, which a remote service may not allow.
  The phase 3 plan checks this; an unsigned uninstaller is acceptable.
- **A broken tip build.** Tip users get it within the hour. The fix is the
  next commit on `main`; a tip build is never withdrawn by hand. The
  promotion policy keeps it away from stable.
- **Moving the `tip` tag.** Anything that pins the tag's commit breaks.
  Nothing does: winget and Scoop list stable only.
