#!/bin/bash
# Build and package GhostWin as a portable ZIP and, when Inno Setup 6 is
# installed, an installer.
#
# Usage:
#   ./dist/windows/package.sh              # fast, x86_64
#   ./dist/windows/package.sh debug        # Debug build (Console subsystem)
#   ./dist/windows/package.sh --candidate 1.4.0-rc.1  # local prerelease + commit
#   ./dist/windows/package.sh --release    # exact, clean annotated win-vX.Y.Z
#
# Output: dist/windows/ghostwin-x64-<version>.zip and -setup.exe, with
# SHA256SUMS.txt and update.json beside them. Both describe only the latest
# package and are not for publishing: published releases are built by CI, and this script is for
# local builds and release candidates.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
OPTIMIZE=fast
RELEASE=false
CANDIDATE=""
usage() {
    echo 'Usage: bash dist/windows/package.sh [fast|debug|safe|small] [--release | --candidate X.Y.Z-PRERELEASE]' >&2
    exit 2
}
while [ "$#" -gt 0 ]; do
    case "$1" in
        fast|debug|safe|small) OPTIMIZE="$1" ;;
        --release) RELEASE=true ;;
        --candidate)
            if [ "$#" -lt 2 ] || [ -z "$2" ] || [ -n "$CANDIDATE" ]; then usage; fi
            CANDIDATE="$2"
            shift
            ;;
        *) usage ;;
    esac
    shift
done

cd "$REPO_DIR"

valid_candidate() {
    local LC_ALL=C
    local number='(0|[1-9][0-9]*)'
    # Numeric prerelease identifiers follow the core's leading-zero rule.
    local identifier="($number|[0-9]*[A-Za-z-][0-9A-Za-z-]*)"
    local metadata='([+][0-9A-Za-z-]+([.][0-9A-Za-z-]+)*)?'
    local pattern="^${number}[.]${number}[.]${number}-${identifier}([.]${identifier})*${metadata}$"
    [[ "$1" =~ $pattern ]]
}

RELEASE_VERSION=""
CANDIDATE_VERSION=""
BUILD_ARGS=(-Dapp-runtime=win32 -Dtarget=x86_64-windows-gnu "-Doptimize=$OPTIMIZE")
if [ -n "$CANDIDATE" ]; then
    if [ "$RELEASE" = true ]; then usage; fi
    if ! valid_candidate "$CANDIDATE"; then
        echo "Invalid candidate prerelease version: $CANDIDATE" >&2
        exit 2
    fi
    COMMIT="$(git rev-parse --short HEAD)"
    if [[ "$CANDIDATE" == *+* ]]; then
        CANDIDATE_VERSION="$CANDIDATE.$COMMIT"
    else
        CANDIDATE_VERSION="$CANDIDATE+$COMMIT"
    fi
    BUILD_ARGS+=("-Dversion-string=$CANDIDATE_VERSION")
fi
if [ "$RELEASE" = true ]; then
    if [ "$OPTIMIZE" != fast ]; then
        echo 'Release packages require fast optimization.' >&2
        exit 1
    fi
    RELEASE_TAG="$(git describe --exact-match --tags --match 'win-v*' 2>/dev/null)" || {
        echo 'Release packages require an exact annotated win-vX.Y.Z tag.' >&2
        exit 1
    }
    if [[ ! "$RELEASE_TAG" =~ ^win-v[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
        [ "$(git cat-file -t "$RELEASE_TAG")" != tag ]; then
        echo 'Release packages require an exact annotated win-vX.Y.Z tag.' >&2
        exit 1
    fi
    if [ -n "$(git status --porcelain --untracked-files=normal)" ]; then
        echo 'Release packages require a clean working tree.' >&2
        exit 1
    fi
    RELEASE_VERSION="${RELEASE_TAG#win-v}"
fi

if ! command -v powershell.exe >/dev/null; then
    echo 'Packaging requires Windows PowerShell to validate the executable and PE version resources.' >&2
    exit 1
fi
windows_path() {
    if command -v wslpath >/dev/null; then wslpath -w "$1"
    elif command -v cygpath >/dev/null; then cygpath -w "$1"
    else printf '%s\n' "$1"
    fi
}

echo "Building GhostWin (optimize=$OPTIMIZE)..."
bash "$SCRIPT_DIR/build.sh" "${BUILD_ARGS[@]}"

for resource in bin/ghostwin.exe bin/conpty.dll bin/OpenConsole.exe share/terminfo/ghostty.terminfo share/licenses/conpty/LICENSE.txt share/ghostty/shell-integration/powershell/ghostty-shell-integration.ps1; do
    if [ ! -f "zig-out/$resource" ]; then
        echo "ERROR: Incomplete Windows build — zig-out/$resource not found" >&2
        exit 1
    fi
done
for resource in share/ghostty/themes share/ghostty/shell-integration; do
    if [ ! -d "zig-out/$resource" ] || [ -z "$(find "zig-out/$resource" -type f -print -quit)" ]; then
        echo "ERROR: Incomplete Windows build — zig-out/$resource missing or empty" >&2
        exit 1
    fi
done

# package.ps1 checks the executable, stages the portable layout and writes
# the ZIP, SHA256SUMS.txt and update.json beside this script. It prints the
# executable's version, so nothing here guesses it from nearby tags.
PACKAGE_ARGS=(
    -BuildDir "$(windows_path "$REPO_DIR/zig-out")"
    -OutDir "$(windows_path "$SCRIPT_DIR")"
    -Commit "$(git rev-parse HEAD)"
)
if [ -n "$RELEASE_VERSION" ]; then PACKAGE_ARGS+=(-ExpectedVersion "$RELEASE_VERSION"); fi
if [ -n "$CANDIDATE_VERSION" ]; then PACKAGE_ARGS+=(-ExpectedVersion "$CANDIDATE_VERSION"); fi
# WSL passes on only the variables that WSLENV names.
export WSLENV="GHOSTWIN_ISCC:${WSLENV:-}"
VERSION="$(powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass \
    -File "$(windows_path "$SCRIPT_DIR/package.ps1")" "${PACKAGE_ARGS[@]}" | tr -d '\r' | tail -n 1)"
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.+-]+)?$ ]]; then
    echo 'ERROR: Packaging did not return a semantic executable version.' >&2
    exit 1
fi
if [ "$RELEASE" = true ] && [ "$VERSION" != "$RELEASE_VERSION" ]; then
    echo "ERROR: Executable version $VERSION does not match release tag $RELEASE_TAG." >&2
    exit 1
fi
if [ -n "$CANDIDATE_VERSION" ] && [ "$VERSION" != "$CANDIDATE_VERSION" ]; then
    echo "ERROR: Executable version $VERSION does not match requested candidate $CANDIDATE_VERSION." >&2
    exit 1
fi

ZIP_NAME="ghostwin-x64-${VERSION}.zip"
if [ ! -f "$SCRIPT_DIR/$ZIP_NAME" ]; then
    echo 'ERROR: Failed to create ZIP' >&2
    exit 1
fi
echo "Version: $VERSION"
echo "Package created: dist/windows/$ZIP_NAME ($(du -h "$SCRIPT_DIR/$ZIP_NAME" | cut -f1))"
SETUP_NAME="ghostwin-x64-${VERSION}-setup.exe"
if [ -f "$SCRIPT_DIR/$SETUP_NAME" ]; then
    echo "Installer created: dist/windows/$SETUP_NAME ($(du -h "$SCRIPT_DIR/$SETUP_NAME" | cut -f1))"
else
    echo 'No installer: Inno Setup 6 was not found. Install it or set GHOSTWIN_ISCC to its ISCC.exe.'
fi
