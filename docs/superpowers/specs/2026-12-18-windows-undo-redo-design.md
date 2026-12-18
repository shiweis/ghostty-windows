# Windows Undo and Redo — Design

**Status:** Design approved, ready for an implementation plan
**Date:** 2026-12-18
**Author:** Shiwei Song

## Problem

The `undo` and `redo` actions do nothing on Windows. The Win32 runtime
accepts them and returns (`src/apprt/win32/App.zig`, "macOS NSUndoManager"),
and the command palette leaves them out. A tab, split or window that is
closed by mistake is gone together with its process and its scrollback.

The macOS app restores it. For `undo-timeout` (5 seconds by default) after a
window, tab or split is closed or created, `undo` reverses the operation and
`redo` applies it again. The closed session is not recreated: it stays alive
until the timeout, so it comes back with the same process and contents.

## Goal

Match the macOS app. The reference is
`macos/Sources/Features/Terminal/BaseTerminalController.swift`,
`TerminalController.swift` and `macos/Sources/Helpers/ExpiringUndoManager.swift`.

- `undo` and `redo` cover these operations: new window, close window, new
  tab, close tab, new split, close split, and moving a split by dragging it.
- An operation can be undone for `undo-timeout` after it happened. An undone
  operation can be redone for `undo-timeout` after the undo. A timeout of
  zero records nothing.
- A restored session is the same session: the same child process, the same
  pane window, the same scrollback.
- "Close other tabs", "close tabs to the right" and a pane move each undo as
  one step. `close_all_windows` quits GhostWin on Windows, as `quit` does, so
  it records nothing.
- Undo returns the focus to the pane that had it before the operation.

## Non-goals

- Undo inside the terminal program or the shell. `undo` never claims to undo
  a command that has run.
- Restoring a session after its timeout, or after GhostWin has quit. Session
  restoration across launches (`window-save-state`) is a separate feature.
- Undo for detaching a tab into a new window and for merging tabs from the
  tab overview. macOS has no such undo steps. Both operations clear the undo
  and redo stacks (see "Unrecorded changes").
- A menu entry that names the step ("Undo Close Tab"). Windows has no menu
  bar. The command palette shows "Undo" and "Redo".
- The macOS binding Cmd+Shift+T. Its Windows translation, Ctrl+Shift+T, is
  the default for `new_tab`.

## Behavior

### What is kept, and for how long

Closing keeps the session instead of ending it:

- A closed split stays in the tree that the tab had before the close. Its
  pane window is hidden and stays a child of the same top-level window.
- A closed tab leaves the tab bar. Its split tree, title, color and position
  are kept, and its pane windows are hidden.
- A closed window is hidden instead of destroyed, with all its tabs in place.
  Closing the last tab or the last pane of a window is a window close.

The quick terminal window is never hidden or shown by a step, because it
has its own show and hide. Splits inside it are recorded like any others.

When the step expires, the kept sessions that no live tab uses any more are
ended as a close ends them today.

The close prompts do not change. A pane with a running process still asks
before it closes, as on macOS. Undoing "new tab", "new split" or "new
window" closes what was created without a prompt, because redo restores it.

### The last window

Closing a window is undoable when GhostWin keeps running afterwards: another
window or the quick terminal is open, `quit-after-last-window-closed` is
false, or `quit-after-last-window-closed-delay` is set. Undo within the delay
cancels the pending quit.

When the close makes GhostWin quit at once, nothing is kept. This is the
macOS behavior for the same configuration. The default differs between the
platforms: Windows quits after the last window, macOS does not.

### A process that has exited

A close is recorded whether or not the process is still running, as on
macOS. A restored pane whose process is gone, including one that exited
while the pane was kept, shows its last output and closes on the next key
press. The shared core already behaves this way (`child_exited` in
`src/Surface.zig`). A close request that such a pane sends while it is kept
is ignored, because the pane is in no tab.

### Keys and the command palette

Windows gets two default bindings, both `performable`:

| Key          | Action |
| ------------ | ------ |
| Ctrl+Shift+Z | `undo` |
| Ctrl+Shift+Y | `redo` |

A performable binding takes the key only when the action did something. With
nothing to undo or redo, the key goes to the terminal program. The command
palette lists "Undo" and "Redo" at all times.

### Limits

- Each stack holds at most 32 steps. A step beyond that drops the oldest one
  early. macOS has no such limit; with the default timeout it is never
  reached, and it bounds the resources that a very long `undo-timeout` can
  hold.
- A new recorded operation clears the redo stack, as in `NSUndoManager`.
- Quitting GhostWin ends every kept session. Quit confirmation counts only
  the panes in visible tabs, since the user already confirmed the others.

## Architecture

### Steps and operations

`src/apprt/win32/Undo.zig` holds two stacks of steps. A step is a list of
operations with one deadline. Each operation, when applied, returns its
inverse; applying a step applies its operations in reverse order and pushes
the inverses as one step on the other stack with a new deadline.

There are five operations:

| Operation     | Holds                                         | Applying it                            | Inverse                                |
| ------------- | --------------------------------------------- | -------------------------------------- | -------------------------------------- |
| `tree`        | tab id, a split tree, the pane to focus       | Swaps the tab's tree with the held one | `tree` with the tree that was replaced |
| `tab_insert`  | window, index, split tree, active pane, label | Inserts the tab at the index           | `tab_remove`                           |
| `tab_remove`  | tab id                                        | Removes the tab and keeps it           | `tab_insert`                           |
| `window_show` | window                                        | Shows the hidden window                | `window_hide`                          |
| `window_hide` | window                                        | Hides the window and keeps it          | `window_show`                          |

A split tree holds a reference to each of its panes (`SplitTree(Surface)`
calls `Surface.ref` and `unref`), so an operation that holds a tree keeps its
panes alive. This is the mechanism of the macOS app, which keeps the old
`SplitTree` in the undo closure.

The recorded operations map to steps like this:

| User operation                            | Step pushed on the undo stack                                                                                         |
| ----------------------------------------- | --------------------------------------------------------------------------------------------------------------------- |
| New split, close split                    | `tree` with the tab's tree before the change                                                                          |
| New tab                                   | `tab_remove`                                                                                                          |
| Close tab                                 | `tab_insert`                                                                                                          |
| New window                                | `window_hide`                                                                                                         |
| Close window                              | `window_show`                                                                                                         |
| Close other tabs, close tabs to the right | One step with a `tab_insert` per closed tab                                                                           |
| Move split                                | One step: a `tree` per changed tab, plus `tab_insert` or `window_show` when the move emptied the source tab or window |

`tab_insert` and `tab_remove` also carry a `select` flag. The tabs that
"close other tabs" and "close tabs to the right" close are restored without
being selected, so the tab that stayed open stays selected after the undo.

Dropping an operation releases what it holds. `tree` and `tab_insert`
release their tree; a pane that no other tree references is then destroyed.
`window_show` destroys the hidden window. `tab_remove` and `window_hide` hold
nothing.

`Undo.zig` does not know windows. It is generic over the operation type and
takes the current time and a drop callback, so its stack logic (deadlines,
the limit, grouping, clearing redo) is tested without a window. The
operations and their apply functions live in `Window.zig` and `App.zig`.

### Window changes

- `closeSplitSurface`, `closeTabByIndex`, `newSplit`, `addTabWithOptions` and
  `movePane` record a step instead of releasing the tree they replace. Each
  gets a matching restore path used when a step is applied. A recording
  failure (out of memory) falls back to today's behavior: the close happens
  and is not undoable.
- A step is opened and closed around the loops of `closeTabMode` and around
  `movePane` so that their operations share one step.
- Installing a tree into a tab makes every pane in it a child of that tab's
  window (`Surface.reparentNativeWindows`). After the whole step is applied,
  each affected window is laid out again, a pane that is then in no visible
  tab is hidden, and the focus moves. A pane can be in two trees while a
  step is half applied, so nothing is hidden before the step ends.
- A window close that is kept hides the top-level window and its owned
  popups, and moves the `Window` from `App.windows` to a new list
  `App.closed_windows`. Code that walks `App.windows` (window navigation,
  the last-window check, pane-drag targets, `toggle_visibility`, the window
  cascade) then skips it without a change. Configuration and theme reloads
  walk both lists. Showing the window again puts it back at its old index.

### Lifetime rules

- **Expiry.** One Win32 timer on the App message window fires at the nearest
  deadline and drops the expired steps of both stacks.
- **Destroying a window.** A pane window is a child of its top-level window
  and dies with it. Before a window is destroyed for real, every step that
  holds a pane parented to it, or that names it, is dropped.
- **Unrecorded changes.** Detaching a tab into a new window and merging tabs
  change which panes belong to which tab without a step. Both clear the two
  stacks first. Resizing, equalizing and zooming splits keep the panes of a
  tab and need no rule.
- **Stale steps.** Applying an operation checks its target first: the tab id
  or the window must still exist, and a tab must fit (64 per window). A step
  with a stale operation is dropped, and the next step is tried.
- **Re-entrancy.** A key binding runs inside an input event of the focused
  pane, and applying a step can close that pane or move the focus. `undo` and
  `redo` therefore check whether a step exists, post a message to the App
  message window, and return true; the step is applied from the message loop.
  This is the pattern of `Surface.deferClose` and `requestToggleTabOverview`.
- **Kept panes.** A kept pane is in no visible tab. Its bell, notifications
  and title changes must not surface while it is kept. A flag on `Surface`,
  set when the pane leaves its last visible tab and cleared on restore, gates
  those paths.

### Shared files

- `src/config/Config.zig`: the two default bindings in a Windows-only block,
  and the platform note of `undo-timeout`.
- `src/input/Binding.zig`: the platform note of `undo` and `redo`.
- `src/apprt/win32/Surface.zig`: the command palette no longer filters out
  `undo` and `redo`.

## Error handling

- Out of memory while recording: the operation completes without a step.
- A failed reparent while applying a step: the step is dropped, the tab keeps
  its current tree, and the failure is logged.
- A step whose target is gone: dropped, as described under "Stale steps".
- `undo` or `redo` with an empty stack returns false, so a performable
  binding passes the key through.

## Testing

Unit tests in `Undo.zig`, with a fake operation type:

- A step expires at its deadline and not before; expiry calls drop once.
- The 33rd step drops the oldest.
- Applying a step moves its inverse to the other stack with a new deadline.
- A new step clears the redo stack and drops its operations.
- A grouped step applies its operations in reverse order.

Native tests beside the existing window fixtures in `Window.zig` and
`App.zig`:

- Close a split, undo: the pane has the same window handle and the tree has
  its old shape and ratio. Redo closes it again.
- Close a tab, undo: the tab is back at its index with its title and color.
- Close a window, undo: the same top-level window is visible again at its
  frame, with its tabs and the selected tab.
- New split, new tab and new window: undo removes them without a prompt,
  redo brings back the same pane.
- Close other tabs, undo: all tabs return in one step and the focus is where
  it was.
- Move a pane within a tab, to another tab and to another window; undo
  restores both sides.
- Expiry ends the kept pane. A window destroyed with steps pending drops
  them without touching freed panes.
- A kept pane that asks to close stays kept and is restored.
- Detaching a tab clears both stacks.
- `undo` with an empty stack returns false.

One no-input integration case in `test/win32/` drives a real child process:
close a tab through the action, undo, and check that the same process ID
still owns the pane. It runs on a shared desktop.

## Documentation

- `README.md`: the compatibility table and the platform notes.
- `ROADMAP.md`: move "Undo and redo" to "Since 1.4.0" with its test links,
  and add `window-save-state` as a planned item.
- `CHANGELOG.md`: an entry under "Unreleased".
