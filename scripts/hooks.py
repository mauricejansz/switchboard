#!/usr/bin/env python3
"""Add or remove the Switchboard hooks in ~/.claude/settings.json.

    hooks.py install <path-to-switchboard-hook.py>
    hooks.py uninstall

Only entries whose command contains "switchboard-hook.py" are touched; everything else
in settings.json is left as it is. A timestamped backup is written first and the
file is replaced atomically, so a crash can't leave half a settings file.
"""
import json
import os
import shlex
import shutil
import sys
import tempfile
import time

SETTINGS = os.path.expanduser("~/.claude/settings.json")
TAG = "switchboard-hook.py"


def load():
    if not os.path.exists(SETTINGS):
        return {}
    with open(SETTINGS) as f:
        return json.load(f)  # refuse to touch a file we can't parse


def save(data):
    if os.path.exists(SETTINGS):
        stem = f"{SETTINGS}.bak-switchboard-{time.strftime('%Y%m%d-%H%M%S')}"
        backup, n = stem, 1
        while os.path.exists(backup):  # never overwrite an earlier backup
            backup, n = f"{stem}-{n}", n + 1
        shutil.copy2(SETTINGS, backup)
        print(f"  backup: {backup}")
    os.makedirs(os.path.dirname(SETTINGS), exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(SETTINGS), prefix=".settings-")
    with os.fdopen(fd, "w") as f:
        json.dump(data, f, indent=2)
        f.write("\n")
    if os.path.exists(SETTINGS):
        shutil.copymode(SETTINGS, tmp)
    os.replace(tmp, SETTINGS)


def strip(hooks):
    for ev in list(hooks):
        groups = [g for g in hooks[ev]
                  if not any(TAG in h.get("command", "") for h in g.get("hooks", []))]
        if groups:
            hooks[ev] = groups
        else:
            del hooks[ev]


def install(hook_path):
    # A stable interpreter path: Homebrew's versioned path would break on upgrade.
    python = "/usr/bin/python3" if os.path.exists("/usr/bin/python3") else (
        shutil.which("python3") or sys.executable)
    hook_path = os.path.abspath(hook_path)

    def cmd(mode, **extra):
        # shlex.quote: paths with spaces or quotes can't break out of the command.
        return {"type": "command",
                "command": f"{shlex.quote(python)} {shlex.quote(hook_path)} {mode}", **extra}

    status = cmd("status", **{"async": True})
    wanted = {
        "SessionStart": [{"hooks": [status]}],
        "UserPromptSubmit": [{"hooks": [status]}],
        "PreToolUse": [{"matcher": "*", "hooks": [status]},
                       {"matcher": "AskUserQuestion", "hooks": [cmd("ask", timeout=600)]}],
        "PostToolUse": [{"matcher": "*", "hooks": [status]}],
        "PostToolUseFailure": [{"matcher": "*", "hooks": [status]}],
        "PermissionRequest": [{"matcher": "*", "hooks": [cmd("permit", timeout=600)]}],
        "PermissionDenied": [{"matcher": "*", "hooks": [status]}],
        "Notification": [{"hooks": [status]}],
        "Stop": [{"hooks": [status]}],
        "StopFailure": [{"hooks": [status]}],
        "SessionEnd": [{"hooks": [cmd("status")]}],
    }
    data = load()
    hooks = data.setdefault("hooks", {})
    strip(hooks)
    for ev, groups in wanted.items():
        hooks[ev] = hooks.get(ev, []) + groups
    save(data)
    print(f"  hooks installed into {SETTINGS}")


def uninstall():
    data = load()
    if "hooks" not in data:
        print("  no hooks to remove")
        return
    strip(data["hooks"])
    if not data["hooks"]:
        del data["hooks"]
    save(data)
    print(f"  hooks removed from {SETTINGS}")


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "install":
        install(sys.argv[2])
    elif len(sys.argv) == 2 and sys.argv[1] == "uninstall":
        uninstall()
    else:
        sys.exit(__doc__)
