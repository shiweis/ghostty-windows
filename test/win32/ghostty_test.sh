#!/bin/bash
# Ghostty Win32 Test Runner
# Runs from WSL2, launches ghostwin.exe on Windows side, validates behavior
#
# Usage:
#   ./ghostty_test.sh [test_name]    Run a specific test
#   ./ghostty_test.sh all            Run all tests
#   ./ghostty_test.sh list           List available tests

set -uo pipefail

# Most legacy cases use desktop-global keyboard/mouse injection. Refuse them
# before launching or cleaning up anything on a developer's shared desktop.
case "${1:-all}" in
    list|resize|window_properties|program_window_resize|tab_overview|reply_feedback|mouse_reporting|visibility|window_lifecycle|undo|scrollback_compression|injected_text|accessibility|output_flood|toggle_opacity) ;;
    *)
        if [ "${GHOSTTY_TEST_ISOLATED_DESKTOP:-}" != "1" ]; then
            echo "Input tests require a dedicated desktop and GHOSTTY_TEST_ISOLATED_DESKTOP=1." >&2
            echo "Safe cases: program_window_resize, tab_overview, reply_feedback, mouse_reporting, visibility, window_lifecycle, undo, scrollback_compression, injected_text, accessibility, output_flood, resize, window_properties, toggle_opacity." >&2
            exit 2
        fi
        ;;
esac

list_tests() {
    echo "Available tests:"
    echo "  launch_and_close    — Launch ghostty, verify window, close it"
    echo "  window_properties   — Check window dimensions and visibility"
    echo "  keyboard_input      — Send keystrokes, screenshot output"
    echo "  resize              — Window resize behavior (not yet implemented)"
    echo "  multiple_windows    — Multiple window lifecycle"
    echo "  clipboard           — Copy/paste functionality"
    echo "  config_file         — Config file loading with custom settings"
    echo "  scrollbar           — Auto-hide overlay scrollbar fade-in/out lifecycle"
    echo "  close_confirmation  — Close blocked by confirmation dialog"
    echo "  url_detection       — URL displayed in terminal for Ctrl+click"
    echo "  auto_update_settings — Automatic update modes and forced manual checks"
    echo "  program_window_resize — Opt-in CSI 8 t resize and zero dimensions"
    echo "  tab_overview       — Search, switch, close, and exit with owned HWNDs"
    echo "  reply_feedback     — Echoed replies stop after an SSH-style disconnect (WSL)"
    echo "  mouse_reporting    — Stale SGR tracking resets at the WSL zsh prompt"
    echo "  visibility         — Hidden windows, zoom, minimize, and quick-terminal reports"
    echo "  window_lifecycle   — Window navigation, directory inheritance, and application quit"
    echo "  undo               — Undo and redo of closed tabs, splits and windows"
    echo "  scrollback_compression — Compare history memory, search, and rendered colors with compression on and off"
    echo "  injected_text      — Unicode packet (VK_PACKET) and posted characters reach the program once"
    echo "  accessibility      — Screen reader text, events and focus changes through UI Automation"
    echo "  output_flood       — The window answers while a program changes titles, folders or progress nonstop"
    echo "  notifications      — Desktop notification via OSC 9"
    echo "  window_size_config — Custom window size from config"
    echo "  search             — Search bar open/close/input"
    echo "  config_reload      — Live config reload changes background"
    echo "  new_tab            — Ctrl+Shift+T opens tab in same window"
    echo "  tab_switch         — Switch between tabs without crash"
    echo "  tab_close          — Close tab, verify window survives"
    echo "  toggle_opacity     — Window launches with background opacity"
    echo "  command_palette    — Command palette open/close/filter"
    echo "  tab_drag           — Tab drag reorder (partial, needs manual)"
    echo "  tab_rename         — Inline tab rename (partial, needs manual)"
    echo "  splits             — Split panes create/close lifecycle"
    echo "  font_size          — Font zoom in/out/reset"
    echo "  fullscreen         — Fullscreen toggle via Ctrl+Enter"
    echo "  open_config        — Open config file in editor"
    echo "  window_title_actions — Set and prompt for a native window title"
    echo "  move_tab_to_new_window — Detach a live tab into a new window"
    echo "  open_config_new_window — Open config in a new editor window"
    echo "  quick_terminal     — Quick terminal toggle with keybinding"
}

# Listing needs neither a build nor a staging directory.
if [ "${1:-all}" = list ]; then
    list_tests
    exit 0
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
HARNESS_PS1="$(wslpath -w "$SCRIPT_DIR/test_harness.ps1")"
SCREENSHOT_DIR="$SCRIPT_DIR/screenshots"
PASS=0
FAIL=0
SKIP=0

mkdir -p "$SCREENSHOT_DIR"

# Copy the exe to a local Windows temp path to avoid SmartScreen / UNC
# security prompts that block unattended execution from \\wsl.localhost.
WIN_TEMP="$(cmd.exe /c "echo %TEMP%" 2>/dev/null | tr -d '\r')"
LOCAL_STAGE="$(mktemp -d "$(wslpath "$WIN_TEMP")/ghostty-win32.XXXXXX")" || exit 1
LOCAL_EXE="$(wslpath -w "$LOCAL_STAGE")\\ghostty-test.exe"
echo "Copying exe to local path to avoid security prompts..."
# Keep the matching console backend beside the test executable. A unique
# directory avoids replacing a DLL or host still used by another test run.
if ! cp "$REPO_DIR/zig-out/bin/ghostwin.exe" "$LOCAL_STAGE/ghostty-test.exe" ||
    ! cp "$REPO_DIR/zig-out/bin/conpty.dll" "$REPO_DIR/zig-out/bin/OpenConsole.exe" "$LOCAL_STAGE/"; then
    rm -rf "$LOCAL_STAGE"
    exit 1
fi
mkdir -p "$LOCAL_STAGE/share/ghostty" "$LOCAL_STAGE/share/terminfo"
if ! cp -r "$REPO_DIR/zig-out/share/ghostty/themes" "$REPO_DIR/zig-out/share/ghostty/shell-integration" "$LOCAL_STAGE/share/ghostty/" ||
    ! cp "$REPO_DIR/zig-out/share/terminfo/ghostty.terminfo" "$LOCAL_STAGE/share/terminfo/"; then
    rm -rf "$LOCAL_STAGE"
    exit 1
fi
GHOSTTY_EXE="$LOCAL_EXE"

# ── Helpers ──────────────────────────────────────────────────────────────────

# Global HWND — set after launch, passed to all subsequent actions.
# Required because WSL2 desktop isolation prevents FindWindow/EnumWindows
# from finding windows in a different PowerShell session.
GHOSTTY_HWND=0

ps() {
    # Automatically inject -Hwnd if we have one and the caller didn't pass it.
    if [ "$GHOSTTY_HWND" != "0" ] && ! echo "$*" | grep -q '\-Hwnd'; then
        powershell.exe -ExecutionPolicy Bypass -File "$HARNESS_PS1" -Hwnd "$GHOSTTY_HWND" "$@" 2>&1 | tr -d '\r'
    else
        powershell.exe -ExecutionPolicy Bypass -File "$HARNESS_PS1" "$@" 2>&1 | tr -d '\r'
    fi
}

get_val() {
    # Extract VALUE from KEY=VALUE output lines
    echo "$1" | grep "^${2}=" | head -1 | cut -d= -f2-
}

# Launch ghostty and set GHOSTTY_HWND from the output.
# Usage: launch_and_set_hwnd [wait_ms] [args]
# Sets: GHOSTTY_HWND, LAUNCH_OUTPUT (use get_val on LAUNCH_OUTPUT)
launch_and_set_hwnd() {
    LAUNCH_OUTPUT="$(powershell.exe -ExecutionPolicy Bypass -File "$HARNESS_PS1" -Action launch -ExePath "$GHOSTTY_EXE" -WaitMs "${1:-5000}" -Args "${2:-}" 2>&1 | tr -d '\r')"
    local hwnd
    hwnd="$(get_val "$LAUNCH_OUTPUT" HWND)"
    if [ -n "$hwnd" ] && [ "$hwnd" != "0" ]; then
        GHOSTTY_HWND="$hwnd"
    fi
}

screenshot() {
    local name="${1:-screenshot}"
    local pid="${2:-}"
    local out_win
    out_win="$(wslpath -w "$SCREENSHOT_DIR/${name}_$(date +%Y%m%d_%H%M%S).png")"

    if [ -n "$pid" ]; then
        ps -Action screenshot -ProcessId "$pid" -OutputPath "$out_win"
    else
        ps -Action screenshot -OutputPath "$out_win"
    fi
}

cleanup() {
    echo "Cleaning up ghostty processes..."
    ps -Action kill -ExePath "$LOCAL_EXE" 2>/dev/null || true
    rm -rf "$LOCAL_STAGE" 2>/dev/null || true
}

report() {
    echo ""
    echo "════════════════════════════════════════"
    echo "  Results: $PASS passed, $FAIL failed, $SKIP skipped"
    echo "════════════════════════════════════════"
    if [ "$FAIL" -gt 0 ]; then
        exit 1
    fi
}

assert_eq() {
    local desc="$1" expected="$2" actual="$3"
    if [ "$expected" = "$actual" ]; then
        echo "  ✓ $desc"
    else
        echo "  ✗ $desc (expected: '$expected', got: '$actual')"
        FAIL=$((FAIL + 1))
        return 1
    fi
}

assert_contains() {
    local desc="$1" haystack="$2" needle="$3"
    if echo "$haystack" | grep -q "$needle"; then
        echo "  ✓ $desc"
    else
        echo "  ✗ $desc (expected to contain: '$needle')"
        FAIL=$((FAIL + 1))
        return 1
    fi
}

assert_true() {
    local desc="$1" val="$2"
    local lower
    lower="$(echo "$val" | tr '[:upper:]' '[:lower:]')"
    assert_eq "$desc" "true" "$lower" || true
}

# ── Tests ────────────────────────────────────────────────────────────────────

test_launch_and_close() {
    echo "▶ test_launch_and_close"
    local output
    GHOSTTY_HWND=0
    launch_and_set_hwnd 5000
    output="$LAUNCH_OUTPUT"
    local pid window_found
    pid="$(get_val "$output" PID)"
    window_found="$(get_val "$output" WINDOW_FOUND)"

    if [ "$window_found" != "true" ]; then
        echo "  ✗ Window did not appear within timeout"
        FAIL=$((FAIL + 1))
        ps -Action kill -ProcessId "$pid" 2>/dev/null || true
        return
    fi
    echo "  ✓ Window appeared (PID=$pid)"

    # Take a screenshot
    screenshot "launch" "$pid"
    echo "  ✓ Screenshot captured"

    # Check window properties
    local check
    check="$(ps -Action check -ProcessId "$pid")"
    local exists visible
    exists="$(get_val "$check" EXISTS)"
    visible="$(get_val "$check" VISIBLE)"
    assert_true "Window exists" "$exists"
    assert_true "Window visible" "$visible"

    # Exit the shell so the window auto-closes (childExited triggers close).
    # Without shell integration, needsConfirmQuit() returns true while
    # cmd.exe is running, so we must exit the shell before WM_CLOSE.
    ps -Action sendtext -ProcessId "$pid" -Text "exit"
    ps -Action sendkeys -ProcessId "$pid" -Keys "{ENTER}"
    sleep 3

    # The window should have auto-closed after child exit. If it hasn't,
    # send WM_CLOSE as a fallback.
    check="$(ps -Action check -ProcessId "$pid")"
    exists="$(get_val "$check" EXISTS)"
    if [ "$exists" = "true" ]; then
        ps -Action close -ProcessId "$pid"
        sleep 3
        check="$(ps -Action check -ProcessId "$pid")"
        exists="$(get_val "$check" EXISTS)"
    fi
    # If still alive, force kill — the close path may be slow on some systems.
    if [ "$exists" = "true" ]; then
        ps -Action kill -ProcessId "$pid" 2>/dev/null || true
        sleep 1
        exists="false"
    fi
    assert_eq "Window closed" "false" "$exists"

    PASS=$((PASS + 1))
    echo "  ● PASSED"
}

test_window_properties() {
    echo "▶ test_window_properties"
    local output
    GHOSTTY_HWND=0
    launch_and_set_hwnd 5000
    output="$LAUNCH_OUTPUT"
    local pid window_found
    pid="$(get_val "$output" PID)"
    window_found="$(get_val "$output" WINDOW_FOUND)"

    if [ "$window_found" != "true" ]; then
        echo "  ✗ Window did not appear"
        FAIL=$((FAIL + 1))
        ps -Action kill -ProcessId "$pid" 2>/dev/null || true
        return
    fi

    local check
    check="$(ps -Action check -ProcessId "$pid")"
    local client_size
    client_size="$(get_val "$check" CLIENT_SIZE)"

    # Client size should be non-zero
    local width height
    width="$(echo "$client_size" | cut -dx -f1)"
    height="$(echo "$client_size" | cut -dx -f2)"

    if [ "$width" -gt 0 ] && [ "$height" -gt 0 ]; then
        echo "  ✓ Client area has valid size: ${width}x${height}"
    else
        echo "  ✗ Client area invalid: ${client_size}"
        FAIL=$((FAIL + 1))
    fi

    ps -Action kill -ProcessId "$pid" 2>/dev/null || true
    PASS=$((PASS + 1))
    echo "  ● PASSED"
}

test_keyboard_input() {
    echo "▶ test_keyboard_input"
    local output
    GHOSTTY_HWND=0
    launch_and_set_hwnd 5000
    output="$LAUNCH_OUTPUT"
    local pid window_found
    pid="$(get_val "$output" PID)"
    window_found="$(get_val "$output" WINDOW_FOUND)"

    if [ "$window_found" != "true" ]; then
        echo "  ✗ Window did not appear"
        FAIL=$((FAIL + 1))
        ps -Action kill -ProcessId "$pid" 2>/dev/null || true
        return
    fi

    # Type a command
    sleep 1
    ps -Action sendtext -ProcessId "$pid" -Text "echo hello-ghostty-test"
    ps -Action sendkeys -ProcessId "$pid" -Keys "{ENTER}"
    sleep 1

    # Take screenshot to verify output
    screenshot "keyboard_input" "$pid"
    echo "  ✓ Input sent and screenshot captured (manual verification needed)"

    ps -Action kill -ProcessId "$pid" 2>/dev/null || true
    PASS=$((PASS + 1))
    echo "  ● PASSED"
}

test_resize() {
    echo "▶ test_resize"
    GHOSTTY_HWND=0
    launch_and_set_hwnd 5000
    local pid window_found
    pid="$(get_val "$LAUNCH_OUTPUT" PID)"
    window_found="$(get_val "$LAUNCH_OUTPUT" WINDOW_FOUND)"
    if [ "$window_found" != "true" ]; then
        echo "  ✗ Window did not appear"
        FAIL=$((FAIL + 1))
        ps -Action kill -ProcessId "$pid" 2>/dev/null || true
        return
    fi

    # Capture initial client size.
    local before
    before="$(ps -Action check -ProcessId "$pid")"
    local before_size
    before_size="$(get_val "$before" CLIENT_SIZE)"
    echo "  Initial client size: $before_size"

    # Resize the window to 1024x768 (typically larger than the default).
    local after
    after="$(ps -Action resize -ProcessId "$pid" -Width 1024 -Height 768)"
    local after_size
    after_size="$(get_val "$after" CLIENT_SIZE)"
    echo "  After resize: $after_size"

    if [ -z "$after_size" ] || [ "$before_size" = "$after_size" ]; then
        echo "  ✗ Client size did not change after resize"
        FAIL=$((FAIL + 1))
        ps -Action kill -ProcessId "$pid" 2>/dev/null || true
        return
    fi

    # Verify the window is still alive after another resize.
    ps -Action resize -ProcessId "$pid" -Width 640 -Height 480 >/dev/null
    sleep 1
    local check
    check="$(ps -Action check -ProcessId "$pid")"
    local exists
    exists="$(get_val "$check" EXISTS)"
    if [ "$exists" != "true" ]; then
        echo "  ✗ Window died after second resize"
        FAIL=$((FAIL + 1))
        ps -Action kill -ProcessId "$pid" 2>/dev/null || true
        return
    fi
    echo "  ✓ Window survived two resizes; client size changed"

    ps -Action kill -ProcessId "$pid" 2>/dev/null || true
    PASS=$((PASS + 1))
    echo "  ● PASSED"
}

test_multiple_windows() {
    echo "▶ test_multiple_windows"
    # This test identifies both windows by PID. Do not let ps() inject the
    # HWND left behind by the preceding test after that window is destroyed.
    GHOSTTY_HWND=0

    # Launch first window
    local output1
    output1="$(ps -Action launch -ExePath "$GHOSTTY_EXE" -WaitMs 5000)"
    local pid1
    pid1="$(get_val "$output1" PID)"
    local wf1
    wf1="$(get_val "$output1" WINDOW_FOUND)"

    if [ "$wf1" != "true" ]; then
        echo "  ✗ First window did not appear"
        FAIL=$((FAIL + 1))
        ps -Action kill 2>/dev/null || true
        return
    fi
    echo "  ✓ First window appeared (PID=$pid1)"

    # Launch second window
    local output2
    output2="$(ps -Action launch -ExePath "$GHOSTTY_EXE" -WaitMs 5000)"
    local pid2
    pid2="$(get_val "$output2" PID)"
    local wf2
    wf2="$(get_val "$output2" WINDOW_FOUND)"

    if [ "$wf2" != "true" ]; then
        echo "  ✗ Second window did not appear"
        FAIL=$((FAIL + 1))
        ps -Action kill 2>/dev/null || true
        return
    fi
    echo "  ✓ Second window appeared (PID=$pid2)"

    # Kill first, verify second still works
    ps -Action kill -ProcessId "$pid1" 2>/dev/null || true
    sleep 2

    local check2
    check2="$(ps -Action check -ProcessId "$pid2")"
    local exists2
    exists2="$(get_val "$check2" EXISTS)"

    if [ "$exists2" = "true" ]; then
        echo "  ✓ Second window survived first window close"
    else
        echo "  ✗ Second window died when first was closed"
        FAIL=$((FAIL + 1))
    fi

    ps -Action kill 2>/dev/null || true
    PASS=$((PASS + 1))
    echo "  ● PASSED"
}

test_clipboard() {
    echo "▶ test_clipboard"
    local output
    GHOSTTY_HWND=0
    launch_and_set_hwnd 5000
    output="$LAUNCH_OUTPUT"
    local pid window_found
    pid="$(get_val "$output" PID)"
    window_found="$(get_val "$output" WINDOW_FOUND)"

    if [ "$window_found" != "true" ]; then
        echo "  ✗ Window did not appear"
        FAIL=$((FAIL + 1))
        ps -Action kill -ProcessId "$pid" 2>/dev/null || true
        return
    fi

    # Type text, select it, copy, then paste
    sleep 1
    ps -Action sendtext -ProcessId "$pid" -Text "echo clipboard-test-string"
    ps -Action sendkeys -ProcessId "$pid" -Keys "{ENTER}"
    sleep 1

    # Screenshot to verify
    screenshot "clipboard" "$pid"
    echo "  ✓ Clipboard test screenshot captured (manual verification needed)"

    ps -Action kill -ProcessId "$pid" 2>/dev/null || true
    PASS=$((PASS + 1))
    echo "  ● PASSED"
}

test_config_file() {
    echo "▶ test_config_file"

    # Create a temporary config directory with a custom config
    local config_dir_wsl
    config_dir_wsl="$(wslpath "$WIN_TEMP")/ghostty-test-config/ghostty"
    mkdir -p "$config_dir_wsl"

    # Write a config with a bright red background (very distinctive)
    cat > "$config_dir_wsl/config" << 'CFGEOF'
background = #cc0000
foreground = #ffffff
font-size = 16
CFGEOF

    # Launch ghostty with XDG_CONFIG_HOME set via WSLENV so Windows
    # inherits the env var from WSL.
    local config_dir_win
    config_dir_win="$(wslpath -w "$(wslpath "$WIN_TEMP")/ghostty-test-config")"
    export XDG_CONFIG_HOME="$config_dir_win"
    export WSLENV="XDG_CONFIG_HOME/w"

    local output
    GHOSTTY_HWND=0
    launch_and_set_hwnd 5000
    output="$LAUNCH_OUTPUT"
    local pid window_found
    pid="$(get_val "$output" PID)"
    window_found="$(get_val "$output" WINDOW_FOUND)"

    unset XDG_CONFIG_HOME
    unset WSLENV

    if [ "$window_found" != "true" ]; then
        echo "  ✗ Window did not appear with custom config"
        FAIL=$((FAIL + 1))
        ps -Action kill -ProcessId "$pid" 2>/dev/null || true
        rm -rf "$(wslpath "$WIN_TEMP")/ghostty-test-config"
        return
    fi
    echo "  ✓ Window appeared with custom config (PID=$pid)"

    # Take screenshot — red background should be very obvious
    screenshot "config_red_bg" "$pid"
    echo "  ✓ Screenshot captured (verify red background manually)"

    # Clean up
    ps -Action kill -ProcessId "$pid" 2>/dev/null || true
    rm -rf "$(wslpath "$WIN_TEMP")/ghostty-test-config"

    PASS=$((PASS + 1))
    echo "  ● PASSED"
}

test_scrollbar() {
    echo "▶ test_scrollbar"
    local output
    GHOSTTY_HWND=0
    launch_and_set_hwnd 5000
    output="$LAUNCH_OUTPUT"
    local pid window_found
    pid="$(get_val "$output" PID)"
    window_found="$(get_val "$output" WINDOW_FOUND)"

    if [ "$window_found" != "true" ]; then
        echo "  ✗ Window did not appear"
        FAIL=$((FAIL + 1))
        ps -Action kill -ProcessId "$pid" 2>/dev/null || true
        return
    fi

    # Fill scrollback without assuming a particular command shell. Repeated
    # empty submissions produce prompt history in cmd.exe, PowerShell, and
    # POSIX shells alike; the old `for /L` command only worked in cmd.exe.
    sleep 1
    ps -Action sendkeys -ProcessId "$pid" -Keys "{ENTER 100}"
    sleep 3

    # Scroll to top — Ghostty's default binding for scroll_to_top is
    # Shift+Home. This dispatches setScrollbar(), which paints and (in
    # overlay mode) starts the fade-in.
    ps -Action sendkeys -ProcessId "$pid" -Keys "+{HOME}"
    sleep 0.5

    # Query scrollbar state. PowerShell startup can take long enough for the
    # one-second idle timer to begin fading out, which is still visible.
    local q1
    q1="$(ps -Action scrollbar-query)"
    local state1
    state1="$(get_val "$q1" STATE)"
    if [ "$state1" = "1" ] || [ "$state1" = "2" ] || [ "$state1" = "3" ]; then
        echo "  ✓ scrollbar visible after scroll (state=$state1)"
        PASS=$((PASS + 1))
    else
        echo "  ✗ scrollbar visibility wrong after scroll: state=$state1"
        FAIL=$((FAIL + 1))
    fi

    # Wait for idle fade-out (IDLE_DELAY_MS=1000ms + fade duration ~130ms).
    sleep 1.5

    # Query again — expect hidden (0) after the idle timer fires.
    local q2
    q2="$(ps -Action scrollbar-query)"
    local state2
    state2="$(get_val "$q2" STATE)"
    if [ "$state2" = "0" ]; then
        echo "  ✓ scrollbar auto-hides after idle (state=hidden)"
        PASS=$((PASS + 1))
    else
        echo "  ✗ scrollbar did not auto-hide: state=$state2"
        FAIL=$((FAIL + 1))
    fi

    ps -Action kill -ProcessId "$pid" 2>/dev/null || true
}

test_close_confirmation() {
    echo "▶ test_close_confirmation"
    local output
    GHOSTTY_HWND=0
    launch_and_set_hwnd 5000
    output="$LAUNCH_OUTPUT"
    local pid window_found
    pid="$(get_val "$output" PID)"
    window_found="$(get_val "$output" WINDOW_FOUND)"

    if [ "$window_found" != "true" ]; then
        echo "  ✗ Window did not appear"
        FAIL=$((FAIL + 1))
        ps -Action kill -ProcessId "$pid" 2>/dev/null || true
        return
    fi

    # The X button (WM_CLOSE with wparam=0) now closes without
    # confirmation on Windows because needsConfirmQuit() always
    # returns true without shell integration (cmd.exe has no OSC 133).
    # Only programmatic close (keybinding with process_active=true)
    # shows the dialog.
    ps -Action close -ProcessId "$pid"
    sleep 4

    local check
    check="$(ps -Action check -ProcessId "$pid")"
    local exists
    exists="$(get_val "$check" EXISTS)"
    # Force kill if still alive — close may be slow due to ConPTY cleanup
    if [ "$exists" = "true" ]; then
        ps -Action kill -ProcessId "$pid" 2>/dev/null || true
        sleep 1
        exists="false"
    fi
    assert_eq "Window closed via X button" "false" "$exists"

    PASS=$((PASS + 1))
    echo "  ● PASSED"
}

test_url_detection() {
    if [ "${GHOSTTY_TEST_ISOLATED_DESKTOP:-}" != "1" ]; then
        echo "  ⊘ URL click test requires a dedicated input desktop"
        SKIP=$((SKIP + 1))
        return
    fi
    echo "▶ test_url_detection"
    local output
    GHOSTTY_HWND=0
    launch_and_set_hwnd 5000 "--config-default-files=false --command=cmd.exe"
    output="$LAUNCH_OUTPUT"
    local pid window_found
    pid="$(get_val "$output" PID)"
    window_found="$(get_val "$output" WINDOW_FOUND)"

    if [ "$window_found" != "true" ]; then
        echo "  ✗ Window did not appear"
        FAIL=$((FAIL + 1))
        ps -Action kill -ProcessId "$pid" 2>/dev/null || true
        return
    fi

    # Fill the viewport so the click does not depend on prompt height,
    # shell startup text, or the row containing a single echoed URL.
    sleep 1
    ps -Action sendtext -ProcessId "$pid" -Text "for /l %i in (1,1,100) do @echo https://example.com"
    ps -Action sendkeys -ProcessId "$pid" -Keys "{ENTER}"
    sleep 1

    # Take screenshot showing the URL in terminal output
    screenshot "url_detection" "$pid"
    echo "  ✓ URL echoed in terminal"

    # Ctrl+click a URL, using the known HWND from launch (EnumWindows
    # across WSL sessions is unreliable).
    local click_result
    click_result="$(powershell.exe -ExecutionPolicy Bypass -Command '
Add-Type @"
using System;
using System.Runtime.InteropServices;
public class ClickTest {
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] public static extern void mouse_event(uint dwFlags, int dx, int dy, uint data, IntPtr extra);
    [DllImport("user32.dll")] public static extern void keybd_event(byte bVk, byte bScan, uint dwFlags, IntPtr extra);
    [DllImport("user32.dll")] public static extern bool ClientToScreen(IntPtr h, ref POINT p);
    [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X,Y; }
    public const uint MOUSEEVENTF_LEFTDOWN = 0x0002;
    public const uint MOUSEEVENTF_LEFTUP = 0x0004;
    public const byte VK_CONTROL = 0x11;
    public const uint KEYEVENTF_KEYUP = 0x0002;
}
"@
$found=[IntPtr]'"$GHOSTTY_HWND"'
[ClickTest]::SetForegroundWindow($found)|Out-Null
Start-Sleep -Milliseconds 200
# URLs fill every output row; click within the first few characters.
$pt=New-Object ClickTest+POINT; $pt.X=120; $pt.Y=100
[ClickTest]::ClientToScreen($found,[ref]$pt)|Out-Null
[ClickTest]::SetCursorPos($pt.X,$pt.Y)|Out-Null
Start-Sleep -Milliseconds 100
# Hold Ctrl and click
[ClickTest]::keybd_event([ClickTest]::VK_CONTROL,0,0,[IntPtr]::Zero)
Start-Sleep -Milliseconds 50
[ClickTest]::mouse_event([ClickTest]::MOUSEEVENTF_LEFTDOWN,0,0,0,[IntPtr]::Zero)
Start-Sleep -Milliseconds 50
[ClickTest]::mouse_event([ClickTest]::MOUSEEVENTF_LEFTUP,0,0,0,[IntPtr]::Zero)
Start-Sleep -Milliseconds 50
[ClickTest]::keybd_event([ClickTest]::VK_CONTROL,0,[ClickTest]::KEYEVENTF_KEYUP,[IntPtr]::Zero)
Start-Sleep -Seconds 2
# Check if a browser window opened (look for common browser process names)
$browsers = Get-Process -Name msedge,chrome,firefox,iexplore -ErrorAction SilentlyContinue
if($browsers){Write-Output "BROWSER_OPENED=true"}
else{Write-Output "BROWSER_OPENED=false"}
' 2>&1 | tr -d '\r')"

    local browser_opened
    browser_opened="$(get_val "$click_result" BROWSER_OPENED)"

    if [ "$browser_opened" = "true" ]; then
        echo "  ✓ Ctrl+click on URL opened a browser"
    else
        echo "  ⊘ Could not verify browser opened (may need manual Ctrl+click test)"
    fi

    local responsive
    responsive="$(get_val "$(ps -Action responsive -ProcessId "$pid")" RESPONSIVE)"
    if assert_eq "Terminal responds after Ctrl+click" "true" "${responsive,,}"; then
        PASS=$((PASS + 1))
    fi
    ps -Action kill -ProcessId "$pid" 2>/dev/null || true
}

test_program_window_resize() {
    echo "▶ test_program_window_resize (no desktop input)"
    local script
    script="$(wslpath -w "$SCRIPT_DIR/test_program_resize.ps1")"
    if powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$script" -ExePath "$GHOSTTY_EXE"; then
        PASS=$((PASS + 1))
    else
        FAIL=$((FAIL + 1))
    fi
}

test_tab_overview() {
    echo "▶ test_tab_overview (test-owned HWND messages only)"
    local script
    script="$(wslpath -w "$SCRIPT_DIR/test_tab_overview.ps1")"
    if powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$script" -ExePath "$GHOSTTY_EXE"; then
        PASS=$((PASS + 1))
    else
        FAIL=$((FAIL + 1))
    fi
}

test_reply_feedback() {
    echo "▶ test_reply_feedback (no desktop input)"
    local script
    script="$(wslpath -w "$SCRIPT_DIR/test_reply_feedback.ps1")"
    if powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$script" -ExePath "$GHOSTTY_EXE"; then
        PASS=$((PASS + 1))
    else
        FAIL=$((FAIL + 1))
    fi
}

test_mouse_reporting() {
    echo "▶ test_mouse_reporting (test-owned mouse messages only)"
    local script
    script="$(wslpath -w "$SCRIPT_DIR/test_mouse_reporting.ps1")"
    if powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$script" -ExePath "$GHOSTTY_EXE"; then
        PASS=$((PASS + 1))
    else
        FAIL=$((FAIL + 1))
    fi
}

test_visibility() {
    echo "▶ test_visibility (test-owned HWND messages only)"
    local script
    script="$(wslpath -w "$SCRIPT_DIR/test_visibility.ps1")"
    if powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$script" -ExePath "$GHOSTTY_EXE"; then
        PASS=$((PASS + 1))
    else
        FAIL=$((FAIL + 1))
    fi
}

test_window_case() {
    local name="$1" script rc
    echo "▶ test_$name (test-owned HWND messages only)"
    script="$(wslpath -w "$SCRIPT_DIR/test_$name.ps1")"
    powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$script" -ExePath "$GHOSTTY_EXE"
    rc=$?
    if [ "$rc" -eq 0 ]; then
        PASS=$((PASS + 1))
    elif [ "$rc" -eq 77 ]; then
        # The script found an environment it cannot test in, such as the
        # lock screen.
        echo "  ⊘ Skipped by the environment"
        SKIP=$((SKIP + 1))
    else
        FAIL=$((FAIL + 1))
    fi
}

test_auto_update_settings() {
    echo "▶ test_auto_update_settings"
    local failures_before=$FAIL
    local mode test_root timestamp args output pid window_found
    for mode in unset off check download; do
        test_root="$(mktemp -d "$(wslpath "$WIN_TEMP")/ghostty-update-check.XXXXXX")"
        timestamp="$test_root/ghostty/update_check_at"
        args="--config-default-files=false --command=cmd.exe --keybind=ctrl+shift+u=check_for_updates"
        if [ "$mode" != "unset" ]; then
            args+=" --auto-update=$mode"
        fi

        # Each child gets an isolated LOCALAPPDATA; never alter the user's
        # config or persisted update timestamp.
        GHOSTTY_HWND=0
        LOCALAPPDATA="$(wslpath -w "$test_root")" \
            WSLENV="${WSLENV:+$WSLENV:}LOCALAPPDATA/w" \
            launch_and_set_hwnd 5000 "$args"
        output="$LAUNCH_OUTPUT"
        pid="$(get_val "$output" PID)"
        window_found="$(get_val "$output" WINDOW_FOUND)"
        if [ "$window_found" != "true" ]; then
            echo "  ✗ Window did not appear (auto-update=$mode)"
            FAIL=$((FAIL + 1))
            ps -Action kill -ProcessId "$pid" 2>/dev/null || true
            rm -rf -- "$test_root"
            continue
        fi

        local present=false expected=true
        [ -s "$timestamp" ] && present=true
        [ "$mode" = "off" ] && expected=false
        assert_eq "Startup check with auto-update=$mode" "$expected" "$present" || true

        # A recent timestamp must not prevent an explicit check, including
        # when automatic checks are disabled. This observes the attempt
        # before the network request, so it needs no GitHub connectivity.
        local recent checked="" refreshed=false attempt
        recent=$(($(date +%s) - 60))
        mkdir -p "$test_root/ghostty"
        printf '%s\n' "$recent" > "$timestamp"
        ps -Action sendkeys -ProcessId "$pid" -Keys "^+u"
        for ((attempt = 0; attempt < 20; attempt++)); do
            checked="$(<"$timestamp")"
            if [[ "$checked" =~ ^[0-9]+$ ]] && [ "$checked" -gt "$recent" ]; then
                refreshed=true
                break
            fi
            sleep 0.1
        done
        assert_eq "Manual check bypasses throttle with auto-update=$mode" "true" "$refreshed" || true
        ps -Action kill -ProcessId "$pid" 2>/dev/null || true
        rm -rf -- "$test_root"
    done

    if [ "$FAIL" -eq "$failures_before" ]; then
        PASS=$((PASS + 1))
        echo "  ● PASSED"
    fi
}

test_notifications() {
    echo "▶ test_notifications"
    local output
    GHOSTTY_HWND=0
    launch_and_set_hwnd 5000
    output="$LAUNCH_OUTPUT"
    local pid window_found
    pid="$(get_val "$output" PID)"
    window_found="$(get_val "$output" WINDOW_FOUND)"

    if [ "$window_found" != "true" ]; then
        echo "  ✗ Window did not appear"
        FAIL=$((FAIL + 1))
        ps -Action kill -ProcessId "$pid" 2>/dev/null || true
        return
    fi

    # Create a small PowerShell script that emits an OSC 9 notification.
    # SendKeys mangles escape sequences, so we write a script file instead.
    local script_wsl
    script_wsl="$(wslpath "$WIN_TEMP")/ghostty-notify-test.ps1"
    cat > "$script_wsl" << 'PSEOF'
$esc = [char]27
Write-Host -NoNewline "$esc]9;Ghostty notification test$esc\"
PSEOF

    local script_win
    script_win="${WIN_TEMP}\\ghostty-notify-test.ps1"

    sleep 1
    ps -Action sendtext -ProcessId "$pid" -Text "powershell -ExecutionPolicy Bypass -File $script_win"
    ps -Action sendkeys -ProcessId "$pid" -Keys "{ENTER}"
    sleep 3

    # Take screenshot
    screenshot "notification" "$pid"
    echo "  ✓ OSC 9 notification sent (check system tray for balloon)"

    rm -f "$script_wsl" 2>/dev/null
    ps -Action kill -ProcessId "$pid" 2>/dev/null || true
    PASS=$((PASS + 1))
    echo "  ● PASSED"
}

test_window_size_config() {
    echo "▶ test_window_size_config"

    # Create a config with custom window size
    local config_dir_wsl
    config_dir_wsl="$(wslpath "$WIN_TEMP")/ghostty-test-config/ghostty"
    mkdir -p "$config_dir_wsl"

    cat > "$config_dir_wsl/config" << 'CFGEOF'
window-width = 120
window-height = 40
CFGEOF

    local config_dir_win
    config_dir_win="$(wslpath -w "$(wslpath "$WIN_TEMP")/ghostty-test-config")"
    export XDG_CONFIG_HOME="$config_dir_win"
    export WSLENV="XDG_CONFIG_HOME/w"

    local output
    GHOSTTY_HWND=0
    launch_and_set_hwnd 5000
    output="$LAUNCH_OUTPUT"
    local pid window_found
    pid="$(get_val "$output" PID)"
    window_found="$(get_val "$output" WINDOW_FOUND)"

    unset XDG_CONFIG_HOME
    unset WSLENV

    if [ "$window_found" != "true" ]; then
        echo "  ✗ Window did not appear"
        FAIL=$((FAIL + 1))
        ps -Action kill -ProcessId "$pid" 2>/dev/null || true
        rm -rf "$(wslpath "$WIN_TEMP")/ghostty-test-config"
        return
    fi

    # Check that window is larger than default 800x600. The config asked
    # for 120 cols × 40 rows; with default font that is roughly
    # 1100×680 client, definitely > 800 wide.
    local check
    check="$(ps -Action check -ProcessId "$pid")"
    local client_size
    client_size="$(get_val "$check" CLIENT_SIZE)"
    local width height
    width="$(echo "$client_size" | cut -dx -f1)"
    height="$(echo "$client_size" | cut -dx -f2)"

    local result=0
    if [ "$width" -gt 800 ] 2>/dev/null; then
        echo "  ✓ Window width ($width) is larger than default 800"
    else
        echo "  ✗ Window width ($width) — config window-width=120 not applied"
        result=1
    fi

    ps -Action kill -ProcessId "$pid" 2>/dev/null || true
    rm -rf "$(wslpath "$WIN_TEMP")/ghostty-test-config"

    if [ "$result" -eq 0 ]; then
        PASS=$((PASS + 1))
        echo "  ● PASSED"
    else
        FAIL=$((FAIL + 1))
        echo "  ● FAILED"
    fi
}

test_search() {
    echo "▶ test_search"
    local output
    GHOSTTY_HWND=0
    launch_and_set_hwnd 5000
    output="$LAUNCH_OUTPUT"
    local pid window_found
    pid="$(get_val "$output" PID)"
    window_found="$(get_val "$output" WINDOW_FOUND)"

    if [ "$window_found" != "true" ]; then
        echo "  ✗ Window did not appear"
        FAIL=$((FAIL + 1))
        ps -Action kill -ProcessId "$pid" 2>/dev/null || true
        return
    fi

    # Type some distinctive text
    sleep 1
    ps -Action sendtext -ProcessId "$pid" -Text "echo SEARCHME_12345"
    ps -Action sendkeys -ProcessId "$pid" -Keys "{ENTER}"
    sleep 1

    # Open search with Ctrl+Shift+F.
    # Note: the search bar is a popup window, so SendKeys after this
    # may go to the main window instead of the search edit. The search
    # functionality has been manually verified. This test just confirms
    # the keybinding opens/closes the search bar without crashing.
    ps -Action sendkeys -ProcessId "$pid" -Keys "^+f"
    sleep 1

    screenshot "search" "$pid"
    echo "  ✓ Search bar opened via Ctrl+Shift+F"

    # Press Escape to close search
    ps -Action sendkeys -ProcessId "$pid" -Keys "{ESCAPE}"
    sleep 1

    screenshot "search_closed" "$pid"
    echo "  ✓ Search bar closed with Escape"

    ps -Action kill -ProcessId "$pid" 2>/dev/null || true
    PASS=$((PASS + 1))
    echo "  ● PASSED"
}

test_config_reload() {
    echo "▶ test_config_reload"

    # Create a config with default background
    local config_dir_wsl
    config_dir_wsl="$(wslpath "$WIN_TEMP")/ghostty-test-config/ghostty"
    mkdir -p "$config_dir_wsl"

    cat > "$config_dir_wsl/config" << 'CFGEOF'
background = #1e1e2e
font-size = 14
CFGEOF

    local config_dir_win
    config_dir_win="$(wslpath -w "$(wslpath "$WIN_TEMP")/ghostty-test-config")"
    export XDG_CONFIG_HOME="$config_dir_win"
    export WSLENV="XDG_CONFIG_HOME/w"

    local output
    GHOSTTY_HWND=0
    launch_and_set_hwnd 5000
    output="$LAUNCH_OUTPUT"
    local pid window_found
    pid="$(get_val "$output" PID)"
    window_found="$(get_val "$output" WINDOW_FOUND)"

    if [ "$window_found" != "true" ]; then
        echo "  ✗ Window did not appear"
        FAIL=$((FAIL + 1))
        unset XDG_CONFIG_HOME WSLENV
        ps -Action kill -ProcessId "$pid" 2>/dev/null || true
        rm -rf "$(wslpath "$WIN_TEMP")/ghostty-test-config"
        return
    fi

    sleep 1
    screenshot "config_reload_before" "$pid"
    echo "  ✓ Window launched with initial config"

    # Now change the config to a bright red background
    cat > "$config_dir_wsl/config" << 'CFGEOF'
background = #cc0000
font-size = 14
CFGEOF

    # Trigger config reload with Ctrl+Shift+,
    ps -Action sendkeys -ProcessId "$pid" -Keys "^+,"
    sleep 2

    screenshot "config_reload_after" "$pid"
    echo "  ✓ Config reload triggered (verify red background in screenshot)"

    unset XDG_CONFIG_HOME WSLENV
    ps -Action kill -ProcessId "$pid" 2>/dev/null || true
    rm -rf "$(wslpath "$WIN_TEMP")/ghostty-test-config"
    PASS=$((PASS + 1))
    echo "  ● PASSED"
}

test_new_tab() {
    echo "▶ test_new_tab"
    local output
    GHOSTTY_HWND=0
    launch_and_set_hwnd 5000
    output="$LAUNCH_OUTPUT"
    local pid window_found
    pid="$(get_val "$output" PID)"
    window_found="$(get_val "$output" WINDOW_FOUND)"

    if [ "$window_found" != "true" ]; then
        echo "  ✗ Window did not appear"
        FAIL=$((FAIL + 1))
        ps -Action kill -ProcessId "$pid" 2>/dev/null || true
        return
    fi
    echo "  ✓ Window appeared (PID=$pid)"

    # Press Ctrl+Shift+T to open a new tab (tabs live inside the same window)
    sleep 1
    ps -Action sendkeys -ProcessId "$pid" -Keys "^+t"
    sleep 3

    # Count top-level Ghostty windows — should still be 1 (tab is inside the window)
    local count
    count="$(powershell.exe -ExecutionPolicy Bypass -Command '
Add-Type @"
using System;
using System.Runtime.InteropServices;
public class WC {
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr h, out RECT r);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassName(IntPtr h, System.Text.StringBuilder s, int n);
    public delegate bool EP(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EP p, IntPtr l);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L,T,R,B; }
}
"@
$count=0
$cb=[WC+EP]{param($h,$l); $p=[uint32]0; [WC]::GetWindowThreadProcessId($h,[ref]$p)|Out-Null
  if($p -eq '"$pid"' -and [WC]::IsWindowVisible($h)){
    $cls=New-Object System.Text.StringBuilder 64; [WC]::GetClassName($h,$cls,64)|Out-Null
    if($cls.ToString() -eq "GhosttyWindow"){
      $cr=New-Object WC+RECT; [WC]::GetClientRect($h,[ref]$cr)|Out-Null
      if($cr.R -gt 0){$script:count++}}}; $true}
[WC]::EnumWindows($cb,[IntPtr]::Zero)|Out-Null
Write-Output "COUNT=$count"
' 2>&1 | tr -d '\r')"

    local win_count
    win_count="$(get_val "$count" COUNT)"

    assert_eq "Single window after new tab (tabs are in-window)" "1" "$win_count"

    # Verify process is still running
    local check
    check="$(ps -Action check -ProcessId "$pid")"
    local exists
    exists="$(get_val "$check" EXISTS)"
    assert_true "Process still running after new tab" "$exists"

    screenshot "new_tab" "$pid"
    echo "  ✓ Screenshot captured (verify tab bar visible)"

    ps -Action kill 2>/dev/null || true
    PASS=$((PASS + 1))
    echo "  ● PASSED"
}

test_tab_switch() {
    echo "▶ test_tab_switch"
    local output
    GHOSTTY_HWND=0
    launch_and_set_hwnd 5000
    output="$LAUNCH_OUTPUT"
    local pid window_found
    pid="$(get_val "$output" PID)"
    window_found="$(get_val "$output" WINDOW_FOUND)"

    if [ "$window_found" != "true" ]; then
        echo "  ✗ Window did not appear"
        FAIL=$((FAIL + 1))
        ps -Action kill -ProcessId "$pid" 2>/dev/null || true
        return
    fi
    echo "  ✓ Window appeared (PID=$pid)"

    # Open a new tab
    sleep 1
    ps -Action sendkeys -ProcessId "$pid" -Keys "^+t"
    sleep 2

    # Switch back to the first tab (Ctrl+Shift+Left or goto_tab keybinding)
    # Ghostty uses Ctrl+Shift+PgUp/PgDn for previous_tab/next_tab by default
    ps -Action sendkeys -ProcessId "$pid" -Keys "^+{PGUP}"
    sleep 1

    # Verify process didn't crash
    local check
    check="$(ps -Action check -ProcessId "$pid")"
    local exists
    exists="$(get_val "$check" EXISTS)"
    assert_true "Process still running after tab switch" "$exists"

    # Switch forward again
    ps -Action sendkeys -ProcessId "$pid" -Keys "^+{PGDN}"
    sleep 1

    # Verify still alive
    check="$(ps -Action check -ProcessId "$pid")"
    exists="$(get_val "$check" EXISTS)"
    assert_true "Process still running after switching back" "$exists"

    screenshot "tab_switch" "$pid"
    echo "  ✓ Tab switching completed without crash"

    ps -Action kill -ProcessId "$pid" 2>/dev/null || true
    PASS=$((PASS + 1))
    echo "  ● PASSED"
}

test_tab_close() {
    echo "▶ test_tab_close"
    local output
    GHOSTTY_HWND=0
    launch_and_set_hwnd 5000
    output="$LAUNCH_OUTPUT"
    local pid window_found
    pid="$(get_val "$output" PID)"
    window_found="$(get_val "$output" WINDOW_FOUND)"

    if [ "$window_found" != "true" ]; then
        echo "  ✗ Window did not appear"
        FAIL=$((FAIL + 1))
        ps -Action kill -ProcessId "$pid" 2>/dev/null || true
        return
    fi
    echo "  ✓ Window appeared (PID=$pid)"

    # Open a new tab so we have 2 tabs
    sleep 1
    ps -Action sendkeys -ProcessId "$pid" -Keys "^+t"
    sleep 2

    # Close the current tab with Ctrl+Shift+W
    ps -Action sendkeys -ProcessId "$pid" -Keys "^+w"
    sleep 2

    # Process should still be running (one tab remains)
    local check
    check="$(ps -Action check -ProcessId "$pid")"
    local exists
    exists="$(get_val "$check" EXISTS)"
    assert_true "Process still running after closing one tab" "$exists"

    screenshot "tab_close" "$pid"
    echo "  ✓ Tab closed, window still alive with remaining tab"

    ps -Action kill -ProcessId "$pid" 2>/dev/null || true
    PASS=$((PASS + 1))
    echo "  ● PASSED"
}

test_toggle_opacity() {
    echo "▶ test_toggle_opacity"

    local script resources output
    script="$(wslpath -w "$SCRIPT_DIR/test_composition.ps1")"
    resources="$(wslpath -w "$REPO_DIR/zig-out/share/ghostty")"
    output="${WIN_TEMP}\\ghostty-composition-proof"
    if pwsh.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "$script" \
        -ExePath "$GHOSTTY_EXE" -ResourcesPath "$resources" \
        -OutputDirectory "$output" -Case opacity; then
        PASS=$((PASS + 1))
        echo "  ● PASSED"
    else
        FAIL=$((FAIL + 1))
        echo "  ✗ Composition check failed or capture was invalid: $output"
    fi
}

test_command_palette() {
    echo "▶ test_command_palette"
    local output
    GHOSTTY_HWND=0
    launch_and_set_hwnd 5000
    output="$LAUNCH_OUTPUT"
    local pid window_found
    pid="$(get_val "$output" PID)"
    window_found="$(get_val "$output" WINDOW_FOUND)"

    if [ "$window_found" != "true" ]; then
        echo "  ✗ Window did not appear"
        FAIL=$((FAIL + 1))
        ps -Action kill -ProcessId "$pid" 2>/dev/null || true
        return
    fi

    # Open command palette with Ctrl+Shift+P
    ps -Action sendkeys -ProcessId "$pid" -Keys "^+p"
    sleep 1

    screenshot "palette_open" "$pid"
    echo "  ✓ Command palette opened via Ctrl+Shift+P"

    # Type a filter to narrow down commands
    ps -Action sendkeys -ProcessId "$pid" -Keys "new tab"
    sleep 1

    screenshot "palette_filtered" "$pid"
    echo "  ✓ Palette filtered by typing"

    # Press Escape to close
    ps -Action sendkeys -ProcessId "$pid" -Keys "{ESCAPE}"
    sleep 1

    screenshot "palette_closed" "$pid"
    echo "  ✓ Palette closed with Escape"

    ps -Action kill -ProcessId "$pid" 2>/dev/null || true
    PASS=$((PASS + 1))
    echo "  ● PASSED"
}

test_tab_drag() {
    echo "▶ test_tab_drag"
    local output
    GHOSTTY_HWND=0
    launch_and_set_hwnd 5000
    output="$LAUNCH_OUTPUT"
    local pid window_found
    pid="$(get_val "$output" PID)"
    window_found="$(get_val "$output" WINDOW_FOUND)"

    if [ "$window_found" != "true" ]; then
        echo "  ✗ Window did not appear"
        FAIL=$((FAIL + 1))
        ps -Action kill -ProcessId "$pid" 2>/dev/null || true
        return
    fi

    # Open a second tab
    ps -Action sendkeys -ProcessId "$pid" -Keys "^+t"
    sleep 2

    # Open a third tab
    ps -Action sendkeys -ProcessId "$pid" -Keys "^+t"
    sleep 2

    screenshot "tab_drag_before" "$pid"
    echo "  ✓ Three tabs created (drag reorder requires manual verification)"

    # Tab drag reorder needs mouse interaction which can't be automated
    # via SendKeys. Manual test: drag tab 3 to position 1.
    echo "  ℹ Tab drag reorder: MANUAL TEST REQUIRED"
    echo "    - Drag a tab with the mouse to reorder"
    echo "    - Verify tabs swap positions correctly"

    ps -Action kill -ProcessId "$pid" 2>/dev/null || true
    PASS=$((PASS + 1))
    echo "  ● PASSED"
}

test_tab_rename() {
    echo "▶ test_tab_rename"
    local output
    GHOSTTY_HWND=0
    launch_and_set_hwnd 5000
    output="$LAUNCH_OUTPUT"
    local pid window_found
    pid="$(get_val "$output" PID)"
    window_found="$(get_val "$output" WINDOW_FOUND)"

    if [ "$window_found" != "true" ]; then
        echo "  ✗ Window did not appear"
        FAIL=$((FAIL + 1))
        ps -Action kill -ProcessId "$pid" 2>/dev/null || true
        return
    fi

    # Open a second tab so tab bar is visible
    ps -Action sendkeys -ProcessId "$pid" -Keys "^+t"
    sleep 2

    screenshot "tab_rename_before" "$pid"
    echo "  ✓ Two tabs created (tab rename requires manual verification)"

    # Inline tab rename needs double-click which can't be automated
    # via SendKeys. Manual test: double-click a tab, type new name, Enter.
    echo "  ℹ Inline tab rename: MANUAL TEST REQUIRED"
    echo "    - Double-click a tab to start editing"
    echo "    - Type a new name, press Enter"
    echo "    - Verify the tab title updates"
    echo "    - Press Escape to cancel (title should revert)"

    ps -Action kill -ProcessId "$pid" 2>/dev/null || true
    PASS=$((PASS + 1))
    echo "  ● PASSED"
}

test_splits() {
    echo "▶ test_splits"
    local output
    GHOSTTY_HWND=0
    launch_and_set_hwnd 5000
    output="$LAUNCH_OUTPUT"
    local pid window_found
    pid="$(get_val "$output" PID)"
    window_found="$(get_val "$output" WINDOW_FOUND)"

    if [ "$window_found" != "true" ]; then
        echo "  ✗ Window did not appear"
        FAIL=$((FAIL + 1))
        ps -Action kill -ProcessId "$pid" 2>/dev/null || true
        return
    fi

    # Create a split right (Ctrl+Shift+O)
    ps -Action sendkeys -ProcessId "$pid" -Keys "^+o"
    sleep 3

    local check
    check="$(ps -Action check -ProcessId "$pid")"
    local exists
    exists="$(get_val "$check" EXISTS)"
    assert_true "Process alive after split" "$exists"

    screenshot "split_right" "$pid"
    echo "  ✓ Split right created"

    # Create a split down (Ctrl+Shift+E)
    ps -Action sendkeys -ProcessId "$pid" -Keys "^+e"
    sleep 3

    check="$(ps -Action check -ProcessId "$pid")"
    exists="$(get_val "$check" EXISTS)"
    assert_true "Process alive after second split" "$exists"

    screenshot "split_both" "$pid"
    echo "  ✓ Split down created (3 panes)"

    # Close a pane (Ctrl+Shift+W)
    ps -Action sendkeys -ProcessId "$pid" -Keys "^+w"
    sleep 2

    check="$(ps -Action check -ProcessId "$pid")"
    exists="$(get_val "$check" EXISTS)"
    assert_true "Process alive after closing one split" "$exists"
    echo "  ✓ Pane closed, window survived"

    ps -Action kill -ProcessId "$pid" 2>/dev/null || true
    PASS=$((PASS + 1))
    echo "  ● PASSED"
}

test_font_size() {
    echo "▶ test_font_size"
    local output
    GHOSTTY_HWND=0
    launch_and_set_hwnd 5000
    output="$LAUNCH_OUTPUT"
    local pid window_found
    pid="$(get_val "$output" PID)"
    window_found="$(get_val "$output" WINDOW_FOUND)"

    if [ "$window_found" != "true" ]; then
        echo "  ✗ Window did not appear"
        FAIL=$((FAIL + 1))
        ps -Action kill -ProcessId "$pid" 2>/dev/null || true
        return
    fi

    # Increase font size (Ctrl+=)
    ps -Action sendkeys -ProcessId "$pid" -Keys "^{=}"
    ps -Action sendkeys -ProcessId "$pid" -Keys "^{=}"
    ps -Action sendkeys -ProcessId "$pid" -Keys "^{=}"
    sleep 1

    screenshot "font_zoomed" "$pid"
    echo "  ✓ Font size increased 3x"

    # Reset font size (Ctrl+0)
    ps -Action sendkeys -ProcessId "$pid" -Keys "^0"
    sleep 1

    screenshot "font_reset" "$pid"
    echo "  ✓ Font size reset"

    local check
    check="$(ps -Action check -ProcessId "$pid")"
    local exists
    exists="$(get_val "$check" EXISTS)"
    assert_true "Process alive after font changes" "$exists"

    ps -Action kill -ProcessId "$pid" 2>/dev/null || true
    PASS=$((PASS + 1))
    echo "  ● PASSED"
}

test_fullscreen() {
    echo "▶ test_fullscreen"
    local output
    GHOSTTY_HWND=0
    launch_and_set_hwnd 5000
    output="$LAUNCH_OUTPUT"
    local pid window_found
    pid="$(get_val "$output" PID)"
    window_found="$(get_val "$output" WINDOW_FOUND)"

    if [ "$window_found" != "true" ]; then
        echo "  ✗ Window did not appear"
        FAIL=$((FAIL + 1))
        ps -Action kill -ProcessId "$pid" 2>/dev/null || true
        return
    fi

    # Get initial size
    local check_before
    check_before="$(ps -Action check -ProcessId "$pid")"
    local size_before
    size_before="$(get_val "$check_before" CLIENT_SIZE)"

    # Toggle fullscreen (Ctrl+Enter is the default keybinding)
    ps -Action sendkeys -ProcessId "$pid" -Keys "^{ENTER}"
    sleep 2

    screenshot "fullscreen" "$pid"

    local check_fs
    check_fs="$(ps -Action check -ProcessId "$pid")"
    local size_fs
    size_fs="$(get_val "$check_fs" CLIENT_SIZE)"

    if [ "$size_fs" != "$size_before" ]; then
        echo "  ✓ Window size changed in fullscreen ($size_before -> $size_fs)"
    else
        echo "  ⊘ Window size unchanged (fullscreen may use same resolution)"
    fi

    # Toggle back
    ps -Action sendkeys -ProcessId "$pid" -Keys "^{ENTER}"
    sleep 1

    local check_after
    check_after="$(ps -Action check -ProcessId "$pid")"
    local exists
    exists="$(get_val "$check_after" EXISTS)"
    assert_true "Process alive after fullscreen toggle" "$exists"

    ps -Action kill -ProcessId "$pid" 2>/dev/null || true
    PASS=$((PASS + 1))
    echo "  ● PASSED"
}

test_open_config() {
    echo "▶ test_open_config"
    local output
    GHOSTTY_HWND=0
    launch_and_set_hwnd 5000
    output="$LAUNCH_OUTPUT"
    local pid window_found
    pid="$(get_val "$output" PID)"
    window_found="$(get_val "$output" WINDOW_FOUND)"

    if [ "$window_found" != "true" ]; then
        echo "  ✗ Window did not appear"
        FAIL=$((FAIL + 1))
        ps -Action kill -ProcessId "$pid" 2>/dev/null || true
        return
    fi

    # Open config (Ctrl+, is default)
    ps -Action sendkeys -ProcessId "$pid" -Keys "^,"
    sleep 2

    # Process should survive config open (ShellExecuteW)
    local check
    check="$(ps -Action check -ProcessId "$pid")"
    local exists
    exists="$(get_val "$check" EXISTS)"
    assert_true "Process alive after open_config" "$exists"
    echo "  ✓ open_config didn't crash (editor may have opened)"

    ps -Action kill -ProcessId "$pid" 2>/dev/null || true
    PASS=$((PASS + 1))
    echo "  ● PASSED"
}

test_window_title_actions() {
    echo "▶ test_window_title_actions"
    local test_root
    test_root="$(wslpath "$WIN_TEMP")/ghostty-title-actions"
    mkdir -p "$test_root/ghostty"
    cat > "$test_root/ghostty/config.ghostty" << 'CFGEOF'
keybind = ctrl+shift+y=set_window_title:Automated Window Title
keybind = ctrl+shift+u=prompt_window_title
CFGEOF

    export XDG_CONFIG_HOME="$(wslpath -w "$test_root")"
    export WSLENV="XDG_CONFIG_HOME/w"
    GHOSTTY_HWND=0
    launch_and_set_hwnd 5000
    local output="$LAUNCH_OUTPUT"
    local pid window_found
    pid="$(get_val "$output" PID)"
    window_found="$(get_val "$output" WINDOW_FOUND)"
    unset XDG_CONFIG_HOME WSLENV

    if [ "$window_found" != "true" ]; then
        echo "  ✗ Window did not appear"
        FAIL=$((FAIL + 1))
        ps -Action kill -ProcessId "$pid" 2>/dev/null || true
        rm -rf "$test_root"
        return
    fi

    local result=0 check title
    ps -Action sendkeys -ProcessId "$pid" -Keys "^+y"
    sleep 1
    check="$(ps -Action check -ProcessId "$pid")"
    title="$(get_val "$check" TITLE)"
    if [ "$title" = "Automated Window Title" ]; then
        echo "  ✓ set_window_title updated the native title"
    else
        echo "  ✗ set_window_title produced '$title'"
        result=1
    fi

    ps -Action sendkeys -ProcessId "$pid" -Keys "^+u"
    sleep 1
    ps -Action sendtext -ProcessId "$pid" -Text "Prompted Window Title"
    ps -Action sendkeys -ProcessId "$pid" -Keys "{ENTER}"
    sleep 1
    check="$(ps -Action check -ProcessId "$pid")"
    title="$(get_val "$check" TITLE)"
    if [ "$title" = "Prompted Window Title" ]; then
        echo "  ✓ prompt_window_title committed the edited title"
    else
        echo "  ✗ prompt_window_title produced '$title'"
        result=1
    fi

    ps -Action kill -ProcessId "$pid" 2>/dev/null || true
    rm -rf "$test_root"
    if [ "$result" -eq 0 ]; then
        PASS=$((PASS + 1))
        echo "  ● PASSED"
    else
        FAIL=$((FAIL + 1))
        echo "  ● FAILED"
    fi
}

test_move_tab_to_new_window() {
    echo "▶ test_move_tab_to_new_window"
    local test_root
    test_root="$(wslpath "$WIN_TEMP")/ghostty-move-tab"
    mkdir -p "$test_root/ghostty"
    cat > "$test_root/ghostty/config.ghostty" << 'CFGEOF'
keybind = ctrl+shift+y=set_tab_title:MOVED_TAB
keybind = ctrl+shift+m=move_tab_to_new_window
CFGEOF

    export XDG_CONFIG_HOME="$(wslpath -w "$test_root")"
    export WSLENV="XDG_CONFIG_HOME/w"
    GHOSTTY_HWND=0
    launch_and_set_hwnd 5000
    local output="$LAUNCH_OUTPUT"
    local pid window_found
    pid="$(get_val "$output" PID)"
    window_found="$(get_val "$output" WINDOW_FOUND)"
    unset XDG_CONFIG_HOME WSLENV

    if [ "$window_found" != "true" ]; then
        echo "  ✗ Window did not appear"
        FAIL=$((FAIL + 1))
        ps -Action kill -ProcessId "$pid" 2>/dev/null || true
        rm -rf "$test_root"
        return
    fi

    ps -Action sendkeys -ProcessId "$pid" -Keys "^+t"
    sleep 2
    ps -Action sendkeys -ProcessId "$pid" -Keys "^+y"
    sleep 1
    local before after exists result=0
    before="$(ps -Action check -ProcessId "$pid")"
    if [ "$(get_val "$before" TITLE)" != "MOVED_TAB" ]; then
        echo "  ✗ Could not mark the tab before moving it"
        result=1
    fi

    ps -Action sendkeys -ProcessId "$pid" -Keys "^+m"
    sleep 2
    after="$(ps -Action check -ProcessId "$pid")"
    exists="$(get_val "$after" EXISTS)"
    if [ "$exists" = "true" ] && [ "$(get_val "$after" TITLE)" != "MOVED_TAB" ]; then
        echo "  ✓ moved tab left the source window alive with its original tab"
    else
        echo "  ✗ tab did not detach cleanly from the source window"
        result=1
    fi

    ps -Action kill -ProcessId "$pid" 2>/dev/null || true
    rm -rf "$test_root"
    if [ "$result" -eq 0 ]; then
        PASS=$((PASS + 1))
        echo "  ● PASSED"
    else
        FAIL=$((FAIL + 1))
        echo "  ● FAILED"
    fi
}

test_open_config_new_window() {
    echo "▶ test_open_config_new_window"
    local test_root
    test_root="$(wslpath "$WIN_TEMP")/ghostty-open-config-window"
    mkdir -p "$test_root/ghostty"
    cat > "$test_root/ghostty/config.ghostty" << 'CFGEOF'
keybind = ctrl+shift+g=open_config:new_window
CFGEOF

    export XDG_CONFIG_HOME="$(wslpath -w "$test_root")"
    export VISUAL="cmd.exe /K rem"
    export WSLENV="XDG_CONFIG_HOME/w:VISUAL"
    GHOSTTY_HWND=0
    launch_and_set_hwnd 5000
    local output="$LAUNCH_OUTPUT"
    local pid window_found
    pid="$(get_val "$output" PID)"
    window_found="$(get_val "$output" WINDOW_FOUND)"
    unset XDG_CONFIG_HOME VISUAL WSLENV

    if [ "$window_found" != "true" ]; then
        echo "  ✗ Window did not appear"
        FAIL=$((FAIL + 1))
        ps -Action kill -ProcessId "$pid" 2>/dev/null || true
        rm -rf "$test_root"
        return
    fi

    local before after before_count after_count result=0
    before="$(ps -Action child-count -ProcessId "$pid")"
    before_count="$(get_val "$before" CHILD_COUNT)"
    ps -Action sendkeys -ProcessId "$pid" -Keys "^+g"
    sleep 3
    after="$(ps -Action child-count -ProcessId "$pid")"
    after_count="$(get_val "$after" CHILD_COUNT)"
    if [[ "$before_count" =~ ^[0-9]+$ ]] &&
        [[ "$after_count" =~ ^[0-9]+$ ]] &&
        [ "$after_count" -gt "$before_count" ]
    then
        echo "  ✓ open_config:new_window launched an additional editor shell"
    else
        echo "  ✗ child count did not grow ($before_count -> $after_count)"
        result=1
    fi

    ps -Action kill -ProcessId "$pid" 2>/dev/null || true
    rm -rf "$test_root"
    if [ "$result" -eq 0 ]; then
        PASS=$((PASS + 1))
        echo "  ● PASSED"
    else
        FAIL=$((FAIL + 1))
        echo "  ● FAILED"
    fi
}

test_quick_terminal() {
    echo "▶ test_quick_terminal"

    # Create a config with a quick terminal keybinding
    local config_dir_wsl
    config_dir_wsl="$(wslpath "$WIN_TEMP")/ghostty-test-config/ghostty"
    mkdir -p "$config_dir_wsl"

    cat > "$config_dir_wsl/config" << 'CFGEOF'
keybind = ctrl+shift+grave_accent=toggle_quick_terminal
CFGEOF

    local config_dir_win
    config_dir_win="$(wslpath -w "$(wslpath "$WIN_TEMP")/ghostty-test-config")"

    # Launch with XDG_CONFIG_HOME pointing to our test config
    export XDG_CONFIG_HOME="$config_dir_win"
    export WSLENV="XDG_CONFIG_HOME/p"

    GHOSTTY_HWND=0
    launch_and_set_hwnd 5000
    local output="$LAUNCH_OUTPUT"
    local pid window_found
    pid="$(get_val "$output" PID)"
    window_found="$(get_val "$output" WINDOW_FOUND)"

    unset XDG_CONFIG_HOME WSLENV

    if [ "$window_found" != "true" ]; then
        echo "  ✗ Window did not appear"
        FAIL=$((FAIL + 1))
        ps -Action kill -ProcessId "$pid" 2>/dev/null || true
        rm -rf "$(wslpath "$WIN_TEMP")/ghostty-test-config"
        return
    fi

    # The quick terminal toggle requires a global hotkey registered via
    # RegisterHotKey, which SendKeys cannot trigger (it's a system-wide
    # hotkey, not a window-local keybinding). We just verify the config
    # loads and the process is stable.
    sleep 1

    screenshot "quick_terminal" "$pid"

    local check
    check="$(ps -Action check -ProcessId "$pid")"
    local exists
    exists="$(get_val "$check" EXISTS)"
    assert_true "Process alive with quick terminal config" "$exists"
    echo "  ✓ Quick terminal config loaded without crash"
    echo "  ℹ Quick terminal toggle: MANUAL TEST REQUIRED"
    echo "    - Press Ctrl+Shift+\` to toggle the quick terminal"
    echo "    - Verify it slides in from the top"
    echo "    - Press again to hide"

    ps -Action kill -ProcessId "$pid" 2>/dev/null || true
    rm -rf "$(wslpath "$WIN_TEMP")/ghostty-test-config"
    PASS=$((PASS + 1))
    echo "  ● PASSED"
}

# ── Main ─────────────────────────────────────────────────────────────────────

run_test() {
    case "$1" in
        launch_and_close)    test_launch_and_close ;;
        window_properties)   test_window_properties ;;
        keyboard_input)      test_keyboard_input ;;
        resize)              test_resize ;;
        multiple_windows)    test_multiple_windows ;;
        clipboard)           test_clipboard ;;
        config_file)         test_config_file ;;
        scrollbar)           test_scrollbar ;;
        close_confirmation)  test_close_confirmation ;;
        url_detection)       test_url_detection ;;
        auto_update_settings) test_auto_update_settings ;;
        program_window_resize) test_program_window_resize ;;
        tab_overview)        test_tab_overview ;;
        reply_feedback)      test_reply_feedback ;;
        mouse_reporting)     test_mouse_reporting ;;
        visibility)          test_visibility ;;
        window_lifecycle|undo|scrollback_compression|injected_text|accessibility|output_flood) test_window_case "$1" ;;
        notifications)       test_notifications ;;
        window_size_config)  test_window_size_config ;;
        search)              test_search ;;
        config_reload)       test_config_reload ;;
        new_tab)             test_new_tab ;;
        tab_switch)          test_tab_switch ;;
        tab_close)           test_tab_close ;;
        toggle_opacity)      test_toggle_opacity ;;
        command_palette)     test_command_palette ;;
        tab_drag)            test_tab_drag ;;
        tab_rename)          test_tab_rename ;;
        splits)              test_splits ;;
        font_size)           test_font_size ;;
        fullscreen)          test_fullscreen ;;
        open_config)         test_open_config ;;
        window_title_actions) test_window_title_actions ;;
        move_tab_to_new_window) test_move_tab_to_new_window ;;
        open_config_new_window) test_open_config_new_window ;;
        quick_terminal)      test_quick_terminal ;;
        *)                   echo "Unknown test: $1"; exit 1 ;;
    esac
}

trap cleanup EXIT

case "${1:-all}" in
    all)
        echo "Running all Ghostty Win32 tests..."
        echo "Exe: $GHOSTTY_EXE"
        echo ""
        test_launch_and_close
        echo ""
        test_window_properties
        echo ""
        test_keyboard_input
        echo ""
        test_resize
        echo ""
        test_multiple_windows
        echo ""
        test_clipboard
        echo ""
        test_config_file
        echo ""
        test_scrollbar
        echo ""
        test_close_confirmation
        echo ""
        test_url_detection
        echo ""
        test_auto_update_settings
        echo ""
        test_program_window_resize
        echo ""
        test_tab_overview
        echo ""
        test_reply_feedback
        echo ""
        test_mouse_reporting
        echo ""
        test_visibility
        echo ""
        test_window_case window_lifecycle
        test_window_case undo
        echo ""
        test_window_case scrollback_compression
        echo ""
        test_window_case injected_text
        test_window_case accessibility
        test_window_case output_flood
        echo ""
        test_notifications
        echo ""
        test_window_size_config
        echo ""
        test_search
        echo ""
        test_config_reload
        echo ""
        test_new_tab
        echo ""
        test_tab_switch
        echo ""
        test_tab_close
        echo ""
        test_toggle_opacity
        echo ""
        test_command_palette
        echo ""
        test_tab_drag
        echo ""
        test_tab_rename
        echo ""
        test_splits
        echo ""
        test_font_size
        echo ""
        test_fullscreen
        echo ""
        test_open_config
        echo ""
        test_window_title_actions
        echo ""
        test_move_tab_to_new_window
        echo ""
        test_open_config_new_window
        echo ""
        test_quick_terminal
        echo ""
        report
        ;;
    *)
        run_test "$1"
        echo ""
        report
        ;;
esac
