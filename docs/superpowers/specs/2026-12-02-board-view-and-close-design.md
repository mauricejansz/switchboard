# Board view, resizable window, End Claude / Close terminal — design

Approved 2026-12-02. Small change; short design.

## Why

Feedback from a teammate after using 0.4.0: with several sessions the small
list is cramped — they want a bigger kanban-style overview by state — and they
want to finish sessions from the window instead of hunting for the terminal.

## Goals

- A **List / Board** view switch (header button + ✳︎ → Window). The window
  changes size with the view.
- The window is **freely resizable** in both views; each view remembers its own
  size (defaults: List ≈ 400×560, Board ≈ 1100×640, clamped to the screen).
  Replaces the fixed Compact / Wide setting.
- Board: one column per session status — Needs your answer · Working ·
  Running shell · Done · Idle. Equal widths with a minimum, each column scrolls,
  empty columns shrink to a slim labelled strip with a 0. Cards look like
  today's collapsed rows; clicking one expands it in place with the same
  details and actions (including answering).
- **End Claude** and **Close terminal** in each session's details and in a
  right-click menu, both views, with an inline two-click confirm (no modal).
  - End (every terminal) = SIGTERM to the Claude pid, after checking the pid
    still belongs to that session in Claude Code's registry. Changed during
    the build from "type `/exit`": tested, Claude Code exits in ~1 s on
    SIGTERM and restores the terminal, with no keystrokes to go wrong.
  - Close: VS Code / Cursor = extension disposes the terminal tab; iTerm =
    AppleScript closes the session by tty; Terminal = end Claude, then
    `do script "exit"` in the tab with that tty (macOS asks once for
    Automation permission).
  - The confirm text mentions `claude --resume`.
- Version 0.5.0. An old extension answering "unknown action" is reported as
  "update the extension", not a silent failure.

## Non-goals

- Dragging cards between columns (status comes from Claude, not the user).
- Any change to hooks.

## Anti-goals

- Clutter: the user asked to keep the UI clean — close actions live in the
  details / context menu, not as extra buttons on every collapsed row.
- Stealing focus: the panel stays non-activating.
- Typing into a terminal whose Claude has already exited.

## Approaches

1. **Mode of the floating window (picked by the user).** Same panel, a view
   setting, resizable, per-view size.
2. Separate normal board window — rejected by the user in favour of one window.

## Left to the builder

Exact column minimum width, header toggle icon, confirm wording.
