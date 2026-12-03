# Board view, resizable window, End / Close — Implementation Plan

> Executed inline (the user said "start"). Steps use checkbox syntax.

**Goal:** List / Board views in one resizable window, plus End Claude and Close terminal.

**Architecture:** `app/main.swift` stays one file (project pattern). The window
stops sizing itself to content: AppDelegate owns its frame (per-view size,
collapsed height). A `BoardView` lays out one column per `Status` and reuses
`SessionRow` for cards. End = SIGTERM from the app (tested: Claude Code exits
in ~1 s and restores the terminal). Close = extension `close` action in VS Code /
Cursor, AppleScript in iTerm / Terminal.

**Tech stack:** Swift 5 / SwiftUI + AppKit, swiftc only; VS Code extension JS.

**Spec:** `docs/superpowers/specs/2026-12-02-board-view-and-close-design.md`

## Global constraints

- macOS 14+, panel stays non-activating; no modal dialogs.
- Status words and headings as in 0.4.0 (capitalised, sentence case).
- Version 0.5.0 (VERSION, extension package.json).

## Review focus

1. Window larger than a small display (Board default 1100×640 on a laptop) — must clamp on screen.
2. Session ended in the terminal between confirm and click — End must not signal a reused pid (re-check registry pid + session id).
3. Terminal.app: never type `exit` while Claude is still running in that tab.
4. Old extension (0.4.0) receiving `close` — show "update the extension", not silence.
5. Dragging the window's top edge must not be yanked back by the top-pin logic.

---

### Task 1: Window sizing and the view switch
- [ ] `enum ViewMode: String { list, board }`; `Store.mode` (UserDefaults "view"); drop `wide`/`panelWidth`.
- [ ] Panel `.resizable`; host `sizingOptions = []`; root fills the window.
- [ ] AppDelegate `size(for:)` / `applyFrame()` keep the top-left, clamp to the visible frame; collapsed = header height, vertical resize locked; `windowDidEndLiveResize` saves the size per view.
- [ ] Header toggle button + ✳︎ → Window → List / Board (replaces Compact / Wide).
- [ ] Verify: snapshots of both views.

### Task 2: Board
- [ ] `BoardView`: five columns, empty = slim strip (rotated name + 0), equal widths ≥ 260 pt, horizontal scroll when narrower.
- [ ] Session actions wrap (FlowLayout) so cards fit a column.
- [ ] Verify: board snapshot with mock sessions.

### Task 3: End Claude / Close terminal
- [ ] Store `end(_:)`, `closeTerminal(_:)`, `confirming[sid]`; registry re-check before signalling.
- [ ] Extension `close` → `term.dispose()`; old extension → "update" message.
- [ ] iTerm: AppleScript `close` session by tty; Terminal: SIGTERM, wait for exit, `do script "exit" in` tab.
- [ ] `NSAppleEventsUsageDescription` in Info.plist.
- [ ] UI: "…" menu in actions + context menu → inline confirm.
- [ ] Verify: End on a throwaway session; README + version bump.
