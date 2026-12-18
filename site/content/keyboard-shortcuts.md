---
path: /keyboard-shortcuts/
nav: Shortcuts
toc: true
title: "GhostWin keyboard shortcuts: Ghostty keybindings on Windows"
description: "The default keyboard shortcuts of GhostWin, the unofficial Windows port of Ghostty: tabs, split panes, copy and paste, search, font size, and how to rebind."
---

# {{name}} keyboard shortcuts

These are the default shortcuts on Windows. They are Ghostty's defaults for
platforms other than macOS, so they match Ghostty on Linux. Every one of them
can be changed with the `keybind` option.

## Windows and application

| Action                                    | Shortcut         |
| ----------------------------------------- | ---------------- |
| New window                                | [[Ctrl+Shift+N]] |
| Close window                              | [[Alt+F4]]       |
| Quit                                      | [[Ctrl+Shift+Q]] |
| Toggle fullscreen                         | [[Ctrl+Enter]]   |
| Command palette                           | [[Ctrl+Shift+P]] |
| Open the config file                      | [[Ctrl+,]]       |
| Reload the config                         | [[Ctrl+Shift+,]] |
| Toggle the inspector                      | [[Ctrl+Shift+I]] |
| Undo a closed or new window, tab or split | [[Ctrl+Shift+Z]] |
| Redo                                      | [[Ctrl+Shift+Y]] |

## Tabs

| Action                                              | Shortcut                                                 |
| --------------------------------------------------- | -------------------------------------------------------- |
| New tab                                             | [[Ctrl+Shift+T]]                                         |
| Close the pane, or the tab when it is its last pane | [[Ctrl+Shift+W]]                                         |
| Next tab                                            | [[Ctrl+Tab]], [[Ctrl+Page Down]] or [[Ctrl+Shift+→]]     |
| Previous tab                                        | [[Ctrl+Shift+Tab]], [[Ctrl+Page Up]] or [[Ctrl+Shift+←]] |
| Go to tab 1 to 8                                    | [[Alt+1]] to [[Alt+8]]                                   |
| Go to the last tab                                  | [[Alt+9]]                                                |
| Move tab left                                       | [[Ctrl+Shift+Page Up]]                                   |
| Move tab right                                      | [[Ctrl+Shift+Page Down]]                                 |

With the mouse: drag a tab to reorder it or to move it to another window,
double-click it to rename it, middle-click it or click its X to close it,
and right-click it for a menu that also sets the tab's color.

**Tab overview** is a searchable list of the window's tabs. Open it from the
command palette or bind the `toggle_tab_overview` action. Type to filter,
press [[↑]] and [[↓]] to select, [[Enter]] to switch and [[Esc]] to dismiss.

## Split panes

| Action                        | Shortcut                               |
| ----------------------------- | -------------------------------------- |
| Split right                   | [[Ctrl+Shift+O]]                       |
| Split down                    | [[Ctrl+Shift+E]]                       |
| Focus the pane in a direction | [[Ctrl+Alt+←]] [[↑]] [[↓]] [[→]]       |
| Focus the previous pane       | [[Win+Ctrl+[]]                         |
| Focus the next pane           | [[Win+Ctrl+]]]                         |
| Zoom the pane, and back       | [[Ctrl+Shift+Enter]]                   |
| Resize the pane               | [[Win+Ctrl+Shift+←]] [[↑]] [[↓]] [[→]] |

With the mouse: drag a divider to resize, double-click it to equalize the two
sides, and drag a pane by its grip to another pane, tab or window. Right-click
a pane to split it in any of four directions or to close it.

Splitting left or up and equalizing all splits have no default shortcut. Bind
`new_split:left`, `new_split:up` or `equalize_splits` if you want one.

## Copy, paste and search

| Action                            | Shortcut                            |
| --------------------------------- | ----------------------------------- |
| Copy                              | [[Ctrl+Shift+C]] or [[Ctrl+Insert]] |
| Paste                             | [[Ctrl+Shift+V]]                    |
| Paste the latest selection        | [[Shift+Insert]]                    |
| Select all                        | [[Ctrl+Shift+A]]                    |
| Extend the selection              | [[Shift+←]] [[↑]] [[↓]] [[→]]       |
| Find                              | [[Ctrl+Shift+F]]                    |
| Next match, in the search bar     | [[Enter]]                           |
| Previous match, in the search bar | [[Shift+Enter]]                     |
| Close the search bar              | [[Esc]]                             |

[[Ctrl+C]] and [[Ctrl+V]] are left to the shell, where [[Ctrl+C]] interrupts
the running program.

[[Shift+Insert]] pastes the selection that `copy-on-select = primary` keeps
inside {{name}}, the same one a middle click pastes.

## Scrolling

| Action                      | Shortcut            |
| --------------------------- | ------------------- |
| Scroll one page up          | [[Shift+Page Up]]   |
| Scroll one page down        | [[Shift+Page Down]] |
| Scroll to the top           | [[Shift+Home]]      |
| Scroll to the bottom        | [[Shift+End]]       |
| Jump to the previous prompt | [[Ctrl+Shift+↑]]    |
| Jump to the next prompt     | [[Ctrl+Shift+↓]]    |

Jumping between prompts needs [shell integration](/shells/), which marks
where each prompt is.

## Font size

| Action  | Shortcut                 |
| ------- | ------------------------ |
| Larger  | [[Ctrl+=]] or [[Ctrl++]] |
| Smaller | [[Ctrl+-]]               |
| Reset   | [[Ctrl+0]]               |

## Mouse

| Action              | Gesture                                                                   |
| ------------------- | ------------------------------------------------------------------------- |
| Select text         | Drag with the left button                                                 |
| Open a link         | [[Ctrl]]+click, or [[Ctrl+Shift]]+click when a program captures the mouse |
| Paste               | Middle button (set by `middle-click-action`)                              |
| Paste a file's path | Drag the file from Explorer onto the terminal                             |
| Scroll sideways     | Horizontal wheel or trackpad swipe                                        |
| Pane menu           | Right-click: copy, paste, select all, split, close, reset                 |

## Quick terminal

The quick terminal has no default shortcut. Add one to the
[config file](/configuration/#quick-terminal):

```
keybind = global:ctrl+grave_accent=toggle_quick_terminal
```

## Change a shortcut

A binding is a `keybind` line in the config file: the keys, an equals sign,
and the action.

```
# Zoom the current pane with Alt+Shift+Z
keybind = alt+shift+z=toggle_split_zoom

# Move between panes without the Win key
keybind = alt+bracket_left=goto_split:previous
keybind = alt+bracket_right=goto_split:next

# Open the tab overview
keybind = ctrl+shift+backslash=toggle_tab_overview

# Remove a default
keybind = ctrl+shift+q=unbind
```

Reload the config with [[Ctrl+Shift+,]] to apply a change. In a binding the
Win key is called `super`. Windows and other tools reserve some Win-key
combinations; if a default with the Win key does not reach {{name}}, bind the
action to other keys as above.

These actions have no default shortcut and are worth a binding if you use
them:

| Action                      | What it does                                           |
| --------------------------- | ------------------------------------------------------ |
| `toggle_quick_terminal`     | Shows or hides the quick terminal                      |
| `toggle_tab_overview`       | Opens the searchable tab list                          |
| `equalize_splits`           | Gives every pane in the tab the same share             |
| `goto_window:next`          | Switches to the next {{name}} window                   |
| `toggle_background_opacity` | Switches a translucent window to opaque and back       |
| `reset_mouse_reporting`     | Recovers the mouse after a crashed full-screen program |
| `check_for_updates`         | Looks for a newer release now                          |

The full list of actions and the binding syntax are in the
[Ghostty keybinding reference]({{upstream_docs}}/config/keybind), which
the Ghostty project maintains.
