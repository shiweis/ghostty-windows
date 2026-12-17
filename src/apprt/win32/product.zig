//! The name the native Windows application is distributed under.
//!
//! The terminal core, its configuration and the identifiers that programs
//! rely on (TERM, TERM_PROGRAM, the GHOSTTY_* environment, the `ghostty`
//! configuration directory, the window class names) are upstream Ghostty's
//! and keep its name. Only what a person reads as the application's own
//! name comes from here.
//!
//! Three places outside Zig source repeat these values and must change
//! with them: `exeName` in `src/build/GhosttyExe.zig`, the version block in
//! `dist/windows/ghostty.rc`, and the scripts under `dist/windows/`.

const std = @import("std");

/// Shown in window titles, dialogs, notifications and the tray.
pub const name = "GhostWin";

/// `name` for Win32 wide-string parameters.
pub const name_w = std.unicode.utf8ToUtf16LeStringLiteral(name);

/// The executable's file name without an extension.
pub const exe_name = "ghostwin";

/// The GitHub repository that publishes releases, as `owner/name`.
pub const repository = "shiweis/ghostwin";

/// `AppGuid` in `dist/windows/installer/ghostwin.iss`, which names the
/// uninstall entry of an installed copy. Neither ever changes.
pub const installer_guid = "5AE9D390-71CC-4D51-9D5B-29D1AE546650";

test "the product name does not carry the upstream mark" {
    const testing = std.testing;
    inline for (.{ name, exe_name, repository }) |value| {
        try testing.expect(std.ascii.findIgnoreCase(value, "ghostty") == null);
    }
    try testing.expectEqual(name.len, name_w.len);
}
