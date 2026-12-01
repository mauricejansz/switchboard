# Switchboard

**Every Claude Code session, one window.**

A small floating window for macOS that shows every Claude Code session you
have running — **working**, **needs your answer**, **done** or **idle** — and
lets you answer Claude's multiple-choice questions and permission prompts
without hunting for the right terminal.

<!-- screenshot: docs/screenshot.png -->

**See what's happening**
- Sessions listed by their real title — the same one VS Code shows on the
  terminal tab — with the project folder underneath.
- Live status and timing: *Working 4m 12s · Edit invoice.py*, *Done in 6m*.
- Activity timeline of the last steps (read, edit, run, search, agents, MCP
  tools) with failures marked; Claude's task list with a progress bar; the
  files changed this turn; Claude's last reply, formatted.

**Answer and steer without switching windows**
- **Questions**: pick an option, or type your own answer ("Other…").
- **Permission prompts**: see the *full* command or edit, then Allow / Deny.
- **Reply**: type a message into a finished or idle session (or queue one
  while it works). **Stop**: interrupt Claude, like pressing Esc.
- **Open in VS Code / Cursor / iTerm / Terminal**: jumps to the exact terminal
  tab running that session.

**Stays out of your way**
- Always on top; drag it anywhere. ✳︎ menu → **Window** chooses whether it
  shows on **all desktops** or **this desktop only**, and whether it **stays
  where you put it** or **follows the mouse** to your other displays.
- Never steals your keyboard — it only takes focus while you type in it.
- macOS notifications and sounds when a session needs you or finishes (toggle
  them in the ✳︎ menu); the menu-bar icon shows how many are waiting.

Reply, Stop and jump-to-terminal go through the small companion extension, so
they work for sessions in VS Code and Cursor terminals.

## Requirements

- macOS 14 (Sonoma) or newer, Apple silicon or Intel
- Xcode Command Line Tools (`xcode-select --install`) — for `swiftc`
- `python3` (ships with the Command Line Tools)
- Claude Code with hooks support
- Optional: VS Code, VS Code Insiders or Cursor (for jump-to-terminal)

## Install

```bash
git clone https://github.com/mauricejansz/switchboard.git
cd switchboard
./setup.sh            # add --login to start it automatically at login
```

`setup.sh` does the following, and is safe to re-run to upgrade:

1. Builds `Switchboard.app` from source and copies it to `~/Applications`.
2. Copies the hook script to `~/.claude/switchboard/bin/switchboard-hook.py`.
3. Adds the hooks to `~/.claude/settings.json` — a timestamped backup is
   written first, and only Switchboard's own entries are ever touched.
4. Installs the companion extension into VS Code / Insiders / Cursor if found.
5. Starts the app.

Afterwards, in each already-open VS Code / Cursor window run
**Developer: Restart Extension Host** once (this does not touch your terminals).
Running Claude sessions pick up the hooks by themselves.

Only want to see your sessions, never answer from the window?
`./setup.sh --no-hooks`.

### Uninstall

```bash
./uninstall.sh            # hooks, app, login item, extension
./uninstall.sh --purge    # …and ~/.claude/switchboard
```

### Downloaded build (GitHub Releases)

Each tagged release also has a prebuilt `Switchboard-vX.Y.Z.zip` and
`switchboard-companion.vsix`. The app is **not** signed with an Apple Developer
ID, so macOS will refuse to open it at first: right-click → **Open**, or run
`xattr -dr com.apple.quarantine Switchboard.app`. Building from source with
`./setup.sh` avoids this. You still need the hooks — run
`python3 scripts/hooks.py install ~/.claude/switchboard/bin/switchboard-hook.py` after copying
`hooks/switchboard-hook.py` there, or just use `./setup.sh`.

## How it works

```
 Claude Code session ──hooks──▶ ~/.claude/switchboard/sessions/<id>.json ──▶ Switchboard window
        ▲                                                                   │
        └──── hook returns your answer ◀── ~/.claude/switchboard/responses/<id>.json ◀┘
```

| Piece | What it does |
|---|---|
| `~/.claude/sessions/<pid>.json` | Claude Code's own list of running sessions (folder, busy/idle). The window works from this even without hooks. |
| `switchboard-hook.py status` (async, every event) | Last prompt, current tool, "needs input", Claude's last reply. |
| `switchboard-hook.py ask` (`PreToolUse` on `AskUserQuestion`) | Shows the question and options; returns your pick via `updatedInput.answers`. |
| `switchboard-hook.py permit` (`PermissionRequest`) | Shows the full request; returns Allow or Deny. |
| Companion extension | Watches `~/.claude/switchboard/commands/`; the window whose terminal is running that Claude process shows it, types a reply into it, or sends Esc to stop it, and answers in `acks/`. |

The two answering hooks only wait while the app is running (it refreshes
`~/.claude/switchboard/app.alive` every 0.7 s). Quit the app and they return
immediately — Claude Code behaves exactly as if Switchboard weren't installed.
**Terminal** / **Answer in terminal** hands the prompt back to the normal
terminal UI. A hook never waits longer than ~9.5 minutes.

The editor for "Open in …" is found by walking up from the Claude process to
the `.app` that owns it, so a `code` command that points at Cursor doesn't
confuse it.

## Security

Read this before installing — the hooks can approve permission prompts.

- **You approve, the window carries it.** Nothing is ever approved
  automatically. The window shows the *complete* request (the whole command, or
  the full tool input for edits and other tools) in a scrollable box. If a
  request is too long to show in full (> 20 000 characters), **Allow is not
  offered** — you must review it in the terminal.
- **Typing into terminals is fenced in.** Reply and Stop only ever type into
  the terminal whose Claude process is alive right now — never into a plain
  shell prompt after Claude has exited. Replies are sent as plain pasted text
  (control characters and escape sequences are stripped, max 10 000
  characters).
- **Only interactive sessions.** Background / SDK sessions (e.g. plugins
  running `claude -p`) are never held or answered by the window.
- **Local files, private to you.** Session state (which includes your recent
  prompts and Claude's replies) lives in `~/.claude/switchboard`, created with
  owner-only permissions (`0700`). Leftovers from crashed sessions are cleaned
  up after an hour. Nothing is sent over the network.
- **Same-user trust.** While the app is running, any program running as *your*
  user account could write an answer file and approve a pending prompt. Such a
  program could already do far more as you, so this adds no new access — but
  it is a reason not to run Switchboard on a shared account.
- **Undocumented input.** `~/.claude/sessions/*.json` is an internal Claude
  Code file, not a public API; a Claude Code update may change it and break the
  session list until Switchboard is updated. The hooks themselves are the
  documented, stable part.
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
| "Needs your answer" never shows | Check the hooks are in `~/.claude/settings.json` (`./setup.sh` again) and look at `~/.claude/switchboard/hook-errors.log`. |
| "Open in VS Code" doesn't select the terminal | Run **Developer: Restart Extension Host** in that window. |
| With several VS Code windows the wrong one comes forward | Known limit: the right terminal tab is selected, but macOS raises the last-used window. |
| The window is off-screen | ✳︎ menu → Window → **Reset position** (also happens by itself when its display is unplugged). |
| It's missing on another desktop | ✳︎ menu → Window → **On all desktops**, or Show / Hide to bring it to the current one. |

## Development

```bash
scripts/build-app.sh          # → build/Switchboard.app (universal)
scripts/package-extension.sh  # → build/switchboard-companion.vsix
open build/Switchboard.app
```

Bump `VERSION`, commit, tag `vX.Y.Z` and push the tag: the `release` workflow
builds both and attaches them to a GitHub Release.

## Licence

MIT © Maurice Jansz

Switchboard is an independent project and is not affiliated with or endorsed
by Anthropic. Claude and Claude Code are trademarks of Anthropic.
