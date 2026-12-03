# Switchboard

**Every Claude Code session, one window.**

A small floating window for macOS that shows every Claude Code session you
have running — **Working**, **Needs your answer**, **Done** or **Idle** — and
lets you answer Claude's questions and permission prompts without hunting for
the right terminal.

<!-- screenshot: docs/screenshot.png  (make one with: Switchboard -snapshot docs/screenshot.png) -->

**See what's happening**
- Two views: a **List**, or a **Board** with one column per status — Needs
  your answer, Working, Running shell, Done, Idle. Switch with the button in
  the header; the window takes the size you last gave that view.
- Sessions listed by their real title — the same one VS Code shows on the
  terminal tab — with the project folder and status underneath. Status is
  always written out, never shown by colour alone.
- Live timing: a running session shows how long the turn has taken
  (*4m 12s*); a finished one shows how long it took (⏱ *9m 24s*) and when it
  finished (*7m ago*).
- Open a session to see your prompt (pasted text and images shown as chips you
  can open), Claude's reply with the question it ended on pulled out on top,
  its task list with a progress bar, an activity timeline (reads, edits,
  commands, searches, agents, MCP tools — failures marked), and the files it
  changed. Long text is previewed with **Show more**.

**Answer and steer without switching windows**
- **Questions and permission prompts appear in the terminal as usual** —
  Switchboard never holds them back. The same prompt shows in the window at
  the same moment, so you can answer in whichever place you're looking.
- **Questions**: click an option, or type your own answer with **Other…**.
- **Permission prompts**: see the *full* command or edit, then **Allow** /
  **Deny**.
- **Reply**: type a message into a finished or idle session (or queue one
  while it works). **Stop**: interrupt Claude, like pressing Esc.
- **Open in VS Code / Cursor / iTerm / Terminal**: jumps to the exact terminal
  tab running that session.
- **End Claude session** / **Close terminal** (the **…** button, or
  right-click a session): ends Claude, or ends it and closes its terminal tab.
  Both ask once inside the window first; `claude --resume` picks the
  conversation up again.

**Stays out of your way**
- Always on top; drag it anywhere by its header, resize it from any edge.
  ✳︎ menu → **Window** chooses **List** or **Board**, whether it shows on **all desktops** or
  **this desktop only**, and whether it **stays where you put it** or
  **follows the mouse** to your other displays.
- Never steals your keyboard — it only takes focus while you type in it.
- macOS notifications and sounds when a session needs you or finishes (toggle
  them in the ✳︎ menu); the menu-bar icon shows how many are waiting.

Answering, Reply, Stop and jump-to-terminal go through the small companion
extension, so they work for sessions running in VS Code and Cursor terminals.
For iTerm and Terminal sessions the window shows everything, takes you to the
session, and can end it or close its tab; you answer in the terminal.

## Install

About five minutes. You need a Mac, and VS Code or Cursor if you want to
answer from the window.

### 1. Check the requirements

| You need | Check with | If it's missing |
|---|---|---|
| macOS 14 (Sonoma) or newer | `sw_vers -productVersion` | — |
| Xcode Command Line Tools | `swiftc --version` | `xcode-select --install` |
| python3 | `python3 --version` | comes with the Command Line Tools |
| Claude Code | `claude --version` | [install Claude Code](https://docs.claude.com/en/docs/claude-code) |
| VS Code, VS Code Insiders or Cursor *(optional)* | — | without it the window still lists every session, but you answer in the terminal |

### 2. Clone and run the installer

```bash
git clone https://github.com/mauricejansz/switchboard.git
cd switchboard
./setup.sh --login      # --login: start Switchboard automatically when you log in
```

The installer:

1. builds `Switchboard.app` from source and copies it to `~/Applications`;
2. copies the hook script to `~/.claude/switchboard/bin/` (outside the clone,
   so moving or deleting the clone doesn't break Claude);
3. adds Switchboard's hooks to `~/.claude/settings.json` — **a timestamped
   backup is written first**, and hooks you already have are left alone;
4. builds the companion extension and installs it into every VS Code,
   VS Code Insiders and Cursor it finds in `/Applications`;
5. starts the app. The window appears at the top right of your main display.

macOS asks once whether Switchboard may send notifications — allow it if you
want a ping when a session needs you or finishes.

### 3. Load the extension in editor windows that were already open

Windows that were open during the install still run the old extension (or
none). In **each** open VS Code / Cursor window:

1. Cmd+Shift+P → **Developer: Restart Extension Host**. Your terminals and
   running Claude sessions are not affected.
2. Still not working (see step 4)? Cmd+Shift+P → **Extensions: Install from
   VSIX…** → pick `build/switchboard-companion.vsix` in the clone →
   **Restart Extensions**.

Claude sessions that are already running pick up the hooks by themselves —
no need to restart them.

### 4. Check it works

1. Start (or type into) a Claude session. It appears in the window within a
   second, with its title, folder and status.
2. Ask Claude: *"Ask me a multiple-choice question."* The question shows in
   the terminal **and** in the window. Click an option in the window — the
   terminal answers it.
3. If clicking does nothing, check which extension version each editor
   window has loaded (one line per window, refreshed every 10 seconds):
   ```bash
   cat ~/.claude/switchboard/extensions/*.json
   ```
   Every window should show the version in the repo's `VERSION` file. If one
   doesn't, repeat step 3 in that window.

### Using it

- **Drag** the window by its header; **resize** it from any edge or corner.
  The header button switches between **List** and **Board**, and each view
  keeps its own size.
- **✳︎ menu-bar icon** → Show / Hide, notifications, sounds, and **Window** →
  List / Board, all desktops or this desktop only, follow the mouse, reset
  position.
- Click a session to open it. Click **VS Code** (or Cursor, iTerm, Terminal)
  to jump to its terminal tab. **…** (or right-click) → **End Claude
  session** or **Close terminal**.
- Closing an iTerm or Terminal tab: macOS asks once whether Switchboard may
  control that app — allow it, or only Claude is ended and the tab stays.
- Can't find the window? Menu-bar icon → **Show / Hide** brings it to the
  desktop you're on; ✳︎ → Window → **Reset position** puts it back at the top
  right.

### Updating

```bash
cd switchboard
git pull
./setup.sh               # add --login again if you used it
```

The installer quits the running Switchboard, replaces the app, hooks and
extension in place and starts the new version; your settings and window
position are kept. Then do [step 3](#3-load-the-extension-in-editor-windows-that-were-already-open)
again in every open VS Code / Cursor window, so they run the new extension.

### Uninstall

```bash
./uninstall.sh            # removes the hooks, app, login item and extension
./uninstall.sh --purge    # …and deletes ~/.claude/switchboard as well
```

Only Switchboard's own entries are removed from `settings.json`. The backups
stay as `~/.claude/settings.json.bak-switchboard-*`.

### Prebuilt download (without building)

Each release on the GitHub Releases page has `Switchboard-vX.Y.Z.zip` and
`switchboard-companion.vsix`. The app is **not** signed with an Apple
Developer ID, so macOS blocks it at first: right-click → **Open**, or run
`xattr -dr com.apple.quarantine Switchboard.app`. You still need the hooks,
so `./setup.sh` from a clone is the easier route.

## How it works

```
 Claude Code session ──hooks──▶ ~/.claude/switchboard/sessions/<id>.json ──▶ Switchboard window
        ▲                                                                        │
        └── keys typed into that terminal ◀── companion extension ◀── commands/<id>.json
```

| Piece | What it does |
|---|---|
| `~/.claude/sessions/<pid>.json` | Claude Code's own list of running sessions (folder, busy/idle, whether a prompt is open). The window works from this even without hooks. |
| `switchboard-hook.py status` (async, every event) | Last prompt, current step, questions and permission prompts, Claude's last reply, tasks, files changed. It only records — it never makes Claude wait. |
| Companion extension | Watches `~/.claude/switchboard/commands/`. The editor window whose terminal is running that Claude process shows it, types a reply, sends Esc, or answers the open prompt — and confirms in `acks/`. |

**Answering a prompt from the window** presses the same keys you would in the
terminal: the arrow keys and Enter to pick an option, the *Type something*
row for **Other…**, Enter for **Allow**, Esc for **Deny**. Before pressing
anything, the extension checks Claude Code's own session file that a prompt
is open right now; if it was already answered in the terminal, nothing is
typed and the window says so.

Supported from the window today: a single question (pick an option or type
your own), and Allow / Deny. Multi-select questions and several questions at
once show their options read-only with **Open terminal**.

The editor for "Open in …" is found by walking up from the Claude process to
the `.app` that owns it, so a `code` command that points at Cursor doesn't
confuse it.

## Security

Read this before installing — the window can answer permission prompts.

- **You answer, the window presses the key.** Nothing is ever approved
  automatically. The window shows the *complete* request (the whole command,
  or the full tool input for edits and other tools) in a scrollable box. If a
  request is too long to show in full (> 20 000 characters), **Allow is not
  offered** — review it in the terminal.
- **Typing into terminals is fenced in.** Answers, Reply and Stop only ever go
  to the terminal whose Claude process is alive right now — never to a plain
  shell prompt after Claude has exited. Answers are only typed while Claude
  Code reports an open prompt in that session. Replies are sent as plain
  pasted text (control characters and escape sequences are stripped, max
  10 000 characters).
- **Ending and closing.** *End Claude session* sends the Claude process the
  same signal a closing terminal would (SIGTERM), only after checking that the
  process still belongs to that session in Claude Code's own list — never a
  reused process id. *Close terminal* closes the VS Code / Cursor terminal
  tab through the extension; in iTerm it closes the session with the matching
  tty, in Terminal it types `exit` into the matching tab only after Claude has
  exited there. Both ask for a second click first.
- **Claude is never held up.** The hooks only record what happens; if the app
  isn't running, nothing changes about how Claude Code behaves.
- **Local files, private to you.** Session state (which includes your recent
  prompts and Claude's replies) lives in `~/.claude/switchboard`, created with
  owner-only permissions (`0700`). Leftovers from crashed sessions are cleaned
  up after an hour. Nothing is sent over the network.
- **Same-user trust.** Any program running as *your* user account could write
  a command file and have the extension answer an open prompt. Such a program
  could already do far more as you, so this adds no new access — but it is a
  reason not to run Switchboard on a shared account.
- **Undocumented input.** `~/.claude/sessions/*.json` and the keys of Claude
  Code's question picker are internal to Claude Code, not a public API; an
  update may change them and break the session list or answering until
  Switchboard is updated. The safety check fails closed: if the session file
  changes shape, nothing is typed.
- **Uninstall is clean.** `./uninstall.sh` removes only Switchboard's entries
  from `settings.json`; backups are kept as `settings.json.bak-switchboard-*`.

## Platform support

| Piece | macOS | Linux | Windows |
|---|---|---|---|
| Floating window | ✅ | — | — |
| Hook script | ✅ | ✅ (works, nothing to show it) | — |
| VS Code extension | ✅ | ✅ | — |

The window is native AppKit/SwiftUI, so it is macOS only. A cross-platform
version would show the session list as a panel inside the VS Code extension.

## Troubleshooting

| Problem | Fix |
|---|---|
| No sessions listed | Start a Claude session; background `claude -p` sessions are hidden (✳︎ menu → *Show background sessions*). |
| Questions or permission prompts don't show in the window | Check the hooks are in `~/.claude/settings.json` (`./setup.sh` again) and look at `~/.claude/switchboard/hook-errors.log`. |
| "…hasn't loaded the Switchboard extension yet" | Run **Developer: Restart Extension Host** in that editor window. |
| Answering does nothing / the window says the extension is old | The editor is still running an older extension. Install it with **Extensions: Install from VSIX…** (Install, step 3). |
| "That prompt isn't open in the terminal any more" | It was already answered or dismissed in the terminal — nothing was typed. |
| "Open in VS Code" doesn't select the terminal | Restart the extension host in that window. |
| With several VS Code windows the wrong one comes forward | Known limit: the right terminal tab is selected, but macOS raises the last-used window. |
| Close terminal in iTerm / Terminal only ends Claude | Allow Switchboard in System Settings → Privacy & Security → **Automation**. Terminal only closes the tab if its profile closes on a clean exit (Settings → Profiles → Shell → *When the shell exits*). |
| "…is running an older Switchboard extension" | Run `./setup.sh`, then **Developer: Restart Extension Host** (Install, step 3). |
| The window is off-screen | ✳︎ menu → Window → **Reset position** (also happens by itself when its display is unplugged). |
| It's missing on another desktop | ✳︎ menu → Window → **On all desktops**, or Show / Hide to bring it to the current one. |

## Development

```bash
scripts/build-app.sh          # → build/Switchboard.app (universal)
scripts/package-extension.sh  # → build/switchboard-companion.vsix
open build/Switchboard.app
```

Checking layouts without putting the window on screen:

```bash
# draw the window into a PNG and quit (works while the screen is locked)
build/Switchboard.app/Contents/MacOS/Switchboard -snapshot out.png -expandAll YES -view board
# …against a copy of the state folder, e.g. with made-up questions
SWITCHBOARD_HOME=/path/to/test-state build/Switchboard.app/Contents/MacOS/Switchboard -snapshot out.png
```

Bump `VERSION`, commit, tag `vX.Y.Z` and push the tag: the `release` workflow
builds both and attaches them to a GitHub Release.

## Licence

MIT © Maurice Jansz

Switchboard is an independent project and is not affiliated with or endorsed
by Anthropic. Claude and Claude Code are trademarks of Anthropic.
