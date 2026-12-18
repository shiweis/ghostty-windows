//! Win32 application runtime for Ghostty on Windows.
//! Uses native Win32 API for windowing, input, and clipboard.

pub const App = @import("win32/App.zig");
pub const Surface = @import("win32/Surface.zig");

test {
    // Discover native runtime tests even when a filter excludes App's tests.
    // A file's tests are compiled only once analyzed code refers to the
    // file, and a test that a filter excludes is not analyzed. So every
    // file here with tests is named, also one that other files' tests
    // reach: under a filter that matches none of those, its own tests
    // would be left out without a warning.
    // test/win32/test_test_discovery.py checks the list.
    _ = App;
    _ = Surface;
    _ = @import("win32/Window.zig");
    _ = @import("win32/Inspector.zig");
    _ = @import("win32/Bell.zig");
    _ = @import("win32/Notifications.zig");
    _ = @import("../renderer/opengl/WindowsPresentation.zig");
    _ = @import("win32/QuickTerminal.zig");
    _ = @import("win32/PaneStatus.zig");
    _ = @import("win32/Scrollbar.zig");
    _ = @import("win32/TabOverview.zig");
    _ = @import("win32/Clipboard.zig");
    _ = @import("win32/ClipboardMime.zig");
    _ = @import("win32/UntrustedUrl.zig");
    _ = @import("win32/Undo.zig");
    _ = @import("win32/Updater.zig");
    _ = @import("win32/Accessibility.zig");
    _ = @import("win32/accessibility_text.zig");
    _ = @import("win32/product.zig");
    _ = @import("win32/win32.zig");
}

const internal_os = @import("../os/main.zig");
pub const resourcesDir = internal_os.resourcesDir;
