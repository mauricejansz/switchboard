#!/usr/bin/env python3
"""Switchboard hook — feeds the floating window.

Usage (from settings.json):  switchboard-hook.py status   (async, every event)

Writes ~/.claude/switchboard/sessions/<session_id>.json for the app to show. It never
holds Claude up: questions and permission prompts appear in the terminal as usual,
and Switchboard only mirrors them. An answer given in Switchboard is typed into that
terminal prompt by the companion extension.
"""
import fcntl
import json
import os
import re
import sys
import time
import uuid

HUD = os.path.expanduser("~/.claude/switchboard")
SESSIONS = os.path.join(HUD, "sessions")
MAX_SHOWN = 20000  # longer than this and the app won't offer "Allow"
MAX_ACTIVITY = 12  # steps kept for the timeline
MAX_FILES = 50
EDIT_TOOLS = {"Edit", "Write", "MultiEdit", "NotebookEdit"}

# Prompts and replies are written here — keep them private to this user.
os.umask(0o077)


class SessionFile:
    """Locked read-modify-write of one session's state file."""

    def __init__(self, sid):
        os.makedirs(SESSIONS, exist_ok=True)
        self.path = os.path.join(SESSIONS, f"{sid}.json")
        self.lock = open(self.path + ".lock", "a")

    def __enter__(self):
        fcntl.flock(self.lock, fcntl.LOCK_EX)
        try:
            with open(self.path) as f:
                self.data = json.load(f)
        except (OSError, ValueError):
            self.data = {}
        return self

    def save(self):
        self.data["updated_at"] = time.time()
        tmp = self.path + ".tmp"
        with open(tmp, "w") as f:
            json.dump(self.data, f)
        os.replace(tmp, self.path)

    def __exit__(self, *exc):
        fcntl.flock(self.lock, fcntl.LOCK_UN)
        self.lock.close()


def base(d, ev):
    d.setdefault("session_id", ev["session_id"])
    d["cwd"] = ev.get("cwd") or d.get("cwd")
    d["term_program"] = os.environ.get("TERM_PROGRAM") or d.get("term_program")
    d["transcript_path"] = ev.get("transcript_path") or d.get("transcript_path")
    d["event"] = ev.get("hook_event_name")


# ------------------------------------------------------------ timeline

def _base(p):
    return os.path.basename(str(p).rstrip("/")) or str(p)


def _short(text, n=90):
    text = " ".join(str(text).split())
    return text if len(text) <= n else text[: n - 1] + "…"


def describe(tool, inp):
    """(kind, label) for one step of the timeline."""
    inp = inp if isinstance(inp, dict) else {}
    if tool == "Read":
        return "read", f"Read {_base(inp.get('file_path', ''))}"
    if tool in ("Edit", "MultiEdit"):
        return "edit", f"Edit {_base(inp.get('file_path', ''))}"
    if tool == "Write":
        return "edit", f"Write {_base(inp.get('file_path', ''))}"
    if tool == "NotebookEdit":
        return "edit", f"Edit {_base(inp.get('notebook_path', ''))}"
    if tool == "Bash":
        return "run", _short(inp.get("description") or inp.get("command", ""))
    if tool == "Grep":
        return "search", f"Search “{_short(inp.get('pattern', ''), 50)}”"
    if tool == "Glob":
        return "search", f"Find {_short(inp.get('pattern', ''), 60)}"
    if tool == "WebFetch":
        url = str(inp.get("url", ""))
        host = url.split("//", 1)[-1].split("/", 1)[0]
        return "web", f"Open {host or url}"
    if tool == "WebSearch":
        return "web", f"Search web “{_short(inp.get('query', ''), 50)}”"
    if tool in ("Agent", "Task"):
        return "agent", f"Agent: {_short(inp.get('description') or inp.get('prompt', ''), 70)}"
    if tool == "Skill":
        return "skill", f"Skill {inp.get('skill') or inp.get('name') or ''}".strip()
    if tool in ("TodoWrite", "TaskCreate", "TaskUpdate", "TaskList", "TaskGet"):
        return "task", "Update task list"
    if tool and tool.startswith("mcp__"):
        parts = tool.split("__")
        server = parts[1] if len(parts) > 1 else "mcp"
        name = parts[2] if len(parts) > 2 else tool
        server = server.replace("plugin_", "").replace("claude_ai_", "")
        half = server.split("_")
        if len(half) % 2 == 0 and half[: len(half) // 2] == half[len(half) // 2:]:
            server = "_".join(half[: len(half) // 2])  # "duodoo_duodoo" → "duodoo"
        return "mcp", f"{server} · {name}"
    return "other", tool or "tool"


TASK_TOOLS = {"TodoWrite", "TaskCreate", "TaskUpdate", "TaskList", "TaskGet"}


def track_start(d, ev):
    tool = ev.get("tool_name")
    if tool in TASK_TOOLS:
        return  # shown in the task list instead
    kind, label = describe(tool, ev.get("tool_input"))
    act = d.setdefault("activity", [])
    act.append({"id": ev.get("tool_use_id"), "kind": kind, "label": label,
                "state": "running", "t": time.time()})
    del act[:-MAX_ACTIVITY]


def track_end(d, ev, state):
    tool = ev.get("tool_name")
    if tool in TASK_TOOLS:
        return
    act = d.setdefault("activity", [])
    tid = ev.get("tool_use_id")
    step = next((a for a in reversed(act) if tid and a.get("id") == tid), None)
    if step is None:  # async hooks can arrive out of order
        kind, label = describe(tool, ev.get("tool_input"))
        step = {"id": tid, "kind": kind, "label": label, "t": time.time()}
        act.append(step)
        del act[:-MAX_ACTIVITY]
    step["state"] = state
    step["dur"] = round(time.time() - step.get("t", time.time()), 1)
    if state == "ok" and tool in EDIT_TOOLS:
        inp = ev.get("tool_input") or {}
        f = inp.get("file_path") or inp.get("notebook_path")
        files = d.setdefault("files", [])
        if f and f not in files:
            files.append(f)
            del files[:-MAX_FILES]


def summarize(tool, inp):
    """One line for the status row."""
    if not isinstance(inp, dict):
        return ""
    if tool == "Bash":
        return inp.get("command", "")
    for k in ("file_path", "notebook_path", "url", "pattern", "query"):
        if k in inp:
            return str(inp[k])
    return json.dumps(inp, ensure_ascii=False)[:400]


def full_request(tool, inp):
    """Everything being approved — never a shortened version.

    Returns (text, complete). If it doesn't fit, complete is False and the app
    only offers Deny / Terminal, so nobody approves something they couldn't see.
    """
    if tool == "Bash" and isinstance(inp, dict) and set(inp) <= {"command", "description", "timeout"}:
        text = inp.get("command", "")
    else:
        text = json.dumps(inp, ensure_ascii=False, indent=2)
    if len(text) > MAX_SHOWN:
        return text[:MAX_SHOWN], False
    return text, True


# -------------------------------------------------------------- prompts

INJECTED = {
    "task-notification": "Background task finished",
    "agent-message": "Message from another agent",
    "system-reminder": "System message",
    "local-command-stdout": "Command output",
    "local-command-caveat": "System message",
}


def classify_prompt(text):
    """(what you typed or None, what else started this turn or None).

    Claude Code also feeds its own messages through UserPromptSubmit — a
    finished background task, a subagent reporting back. Those aren't yours,
    so they don't replace your last prompt; they're shown as the trigger.
    """
    t = text.strip()
    m = re.match(r"<([a-z][a-z0-9-]*)[ >]", t)
    if not m:
        return t, None
    tag = m.group(1)
    if tag == "command-name":  # a slash command you ran: show it as typed
        name = re.search(r"<command-name>\s*(.*?)\s*</command-name>", t, re.S)
        args = re.search(r"<command-args>\s*(.*?)\s*</command-args>", t, re.S)
        typed = " ".join(x for x in [name and name.group(1), args and args.group(1)] if x)
        return (typed or t), None
    return None, INJECTED.get(tag, "System message")


# ----------------------------------------------------------- task list

def track_tasks(d, tool, inp, resp):
    """Mirror Claude's task list: TaskCreate / TaskUpdate, or TodoWrite on older setups."""
    inp = inp if isinstance(inp, dict) else {}
    tasks = d.setdefault("tasks", [])
    if tool == "TodoWrite" and isinstance(inp.get("todos"), list):
        d["tasks"] = [{"id": str(i), "subject": str(t.get("content", "")),
                       "status": t.get("status", "pending"), "active": t.get("activeForm")}
                      for i, t in enumerate(inp["todos"]) if isinstance(t, dict)][:50]
    elif tool == "TaskCreate":
        task = resp.get("task") if isinstance(resp, dict) else None
        tid = str((task or {}).get("id") or inp.get("subject", ""))
        if tid and not any(t["id"] == tid for t in tasks):
            tasks.append({"id": tid, "subject": str(inp.get("subject") or (task or {}).get("subject", "")),
                          "status": "pending", "active": inp.get("activeForm")})
            del tasks[:-50]
    elif tool == "TaskUpdate":
        tid = str(inp.get("taskId") or inp.get("task_id") or inp.get("id") or "")
        status = inp.get("status")
        for t in list(tasks):
            if t["id"] == tid:
                if status == "deleted":
                    tasks.remove(t)
                else:
                    if status:
                        t["status"] = status
                    if inp.get("activeForm"):
                        t["active"] = inp["activeForm"]
                    if inp.get("subject"):
                        t["subject"] = inp["subject"]


# ---------------------------------------------------------------- status

def status(ev):
    name = ev.get("hook_event_name")
    sid = ev["session_id"]

    if name == "SessionEnd":
        for suffix in ("", ".lock"):
            try:
                os.remove(os.path.join(SESSIONS, f"{sid}.json{suffix}"))
            except OSError:
                pass
        return

    with SessionFile(sid) as sf:
        d = sf.data
        base(d, ev)
        tool = ev.get("tool_name")
        tuid = ev.get("tool_use_id")
        pending = d.get("pending") or {}
        # A prompt is answered (here or in the terminal) once its tool moves on.
        settled = not pending.get("tool_use_id") or pending.get("tool_use_id") == tuid

        if name == "SessionStart":
            d["state"] = "idle"
            d["pending"] = None
        elif name == "UserPromptSubmit":
            d["state"] = "working"
            prompt, trigger = classify_prompt(ev.get("prompt") or "")
            if prompt:
                d["last_prompt"] = prompt[:2000]
            d["trigger"] = trigger
            d["tool"] = None
            d["pending"] = None
            d["message"] = None
            d["turn_started_at"] = time.time()
            d["turn_ended_at"] = None
            d["activity"] = []
            d["files"] = []
        elif name == "PreToolUse" and tool == "AskUserQuestion":
            inp = ev.get("tool_input") or {}
            d["state"] = "needs_input"
            d["pending"] = {"id": uuid.uuid4().hex, "kind": "question", "tool_use_id": tuid,
                            "tool_name": tool, "questions": inp.get("questions") or [],
                            "since": time.time()}
        elif name == "PermissionRequest":
            if tool == "AskUserQuestion":
                return  # already showing as a question
            text, complete = full_request(tool, ev.get("tool_input"))
            d["state"] = "needs_input"
            d["pending"] = {"id": uuid.uuid4().hex, "kind": "permission", "tool_use_id": tuid,
                            "tool_name": tool, "summary": text, "complete": complete,
                            "since": time.time()}
        elif name == "PreToolUse":
            if pending.get("kind") not in ("question", "permission"):
                d["state"] = "working"
                d["pending"] = None
            d["tool"] = f"{tool}: {summarize(tool, ev.get('tool_input'))}"[:160]
            d.setdefault("turn_started_at", time.time())
            track_start(d, ev)
        elif name in ("PostToolUse", "PostToolUseFailure", "PermissionDenied"):
            if settled:
                d["state"] = "working"
                d["pending"] = None
            d["tool"] = None
            if tool != "AskUserQuestion":
                track_end(d, ev, {"PostToolUse": "ok", "PostToolUseFailure": "failed",
                                  "PermissionDenied": "denied"}[name])
            if name == "PostToolUse":
                track_tasks(d, tool, ev.get("tool_input"), ev.get("tool_response"))
        elif name == "Notification":
            kind = ev.get("notification_type") or ""
            if kind in ("permission_prompt", "agent_needs_input", "elicitation_dialog",
                        "elicitation_url_dialog"):
                d["state"] = "needs_input"
                d["message"] = ev.get("message") or "Waiting for you"
                if not d.get("pending"):
                    d["pending"] = {"id": uuid.uuid4().hex, "kind": "terminal"}
            else:
                return  # idle_prompt etc. — nothing new to show
        elif name in ("Stop", "StopFailure"):
            d["state"] = "done"
            d["tool"] = None
            d["pending"] = None
            d["message"] = None
            d["turn_ended_at"] = time.time()
            for a in d.get("activity", []):
                if a.get("state") == "running":
                    a["state"] = "ok"
            msg = ev.get("last_assistant_message")
            if isinstance(msg, str) and msg:
                d["last_message"] = msg[:4000]
        else:
            return
        sf.save()


def log(msg):
    try:
        with open(os.path.join(HUD, "hook-errors.log"), "a") as f:
            f.write(f"{time.ctime()} {msg}\n")
    except OSError:
        pass


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else "status"
    try:
        ev = json.load(sys.stdin)
        if not ev.get("session_id"):
            return
        # 'ask' / 'permit' were blocking modes in v0.3; they now just record state.
        if mode in ("status", "ask", "permit"):
            status(ev)
    except Exception as e:  # never break the session because of Switchboard
        log(f"{mode}: {e!r}")


if __name__ == "__main__":
    main()
