#!/usr/bin/env python3
"""Switchboard hook — feeds the floating window.

Usage (from settings.json):  switchboard-hook.py status   (async, every event)
                             switchboard-hook.py ask      (sync, PreToolUse AskUserQuestion)
                             switchboard-hook.py permit   (sync, PermissionRequest)

Writes ~/.claude/switchboard/sessions/<session_id>.json. The blocking modes wait for the
app to drop ~/.claude/switchboard/responses/<id>.json, but only while the app is
running (fresh ~/.claude/switchboard/app.alive); otherwise they return at once and
Claude Code behaves exactly as without the hook.
"""
import fcntl
import glob
import json
import os
import sys
import time
import uuid

HUD = os.path.expanduser("~/.claude/switchboard")
SESSIONS = os.path.join(HUD, "sessions")
RESPONSES = os.path.join(HUD, "responses")
HEARTBEAT = os.path.join(HUD, "app.alive")
MAX_WAIT = 570  # stay under the 600 s hook timeout
MAX_SHOWN = 20000  # longer than this and the app won't offer "Allow"

# Prompts and replies are written here — keep them private to this user.
os.umask(0o077)


def app_alive():
    try:
        return time.time() - os.path.getmtime(HEARTBEAT) < 5
    except OSError:
        return False


def interactive(sid):
    """Only interactive terminal sessions may be answered from Switchboard.

    Background/SDK sessions (e.g. plugins running `claude -p`) are hidden in the
    app, so blocking them would hang them on a question nobody can see.
    """
    ep = os.environ.get("CLAUDE_CODE_ENTRYPOINT")
    if ep is not None:
        return ep == "cli"
    for path in glob.glob(os.path.expanduser("~/.claude/sessions/*.json")):
        try:
            with open(path) as f:
                reg = json.load(f)
        except (OSError, ValueError):
            continue
        if reg.get("sessionId") == sid:
            return (reg.get("entrypoint") or "cli") == "cli"
    return False


def pid_alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except (OSError, TypeError):
        return False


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
    d["event"] = ev.get("hook_event_name")


def waiting_pending(d):
    """A pending answer whose blocking hook is still alive — don't clobber it."""
    p = d.get("pending")
    return p if p and p.get("waiting") and pid_alive(p.get("hook_pid")) else None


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
        keep = waiting_pending(d)
        tool = ev.get("tool_name")

        if name == "SessionStart":
            d["state"] = "idle"
            d["pending"] = None
        elif name == "UserPromptSubmit":
            d["state"] = "working"
            d["last_prompt"] = (ev.get("prompt") or "")[:2000]
            d["tool"] = None
            d["pending"] = None
            d["message"] = None
        elif name == "PreToolUse":
            if tool == "AskUserQuestion":
                return  # the blocking 'ask' hook owns this one
            if not keep:
                d["state"] = "working"
                d["pending"] = None
            d["tool"] = f"{tool}: {summarize(tool, ev.get('tool_input'))}"[:160]
        elif name in ("PostToolUse", "PostToolUseFailure", "PermissionDenied"):
            if not keep:
                d["state"] = "working"
                d["pending"] = None
            d["tool"] = None
        elif name == "Notification":
            kind = ev.get("notification_type") or ""
            if kind in ("permission_prompt", "agent_needs_input", "elicitation_dialog",
                        "elicitation_url_dialog") and not keep:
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
            msg = ev.get("last_assistant_message")
            if isinstance(msg, str) and msg:
                d["last_message"] = msg[:4000]
        else:
            return
        sf.save()


# ------------------------------------------------------------ blocking

def wait_for_answer(ev, pending):
    """Publish a pending question, wait for the app. Returns the response or None."""
    sid = ev["session_id"]
    pending.update(id=uuid.uuid4().hex, waiting=True, hook_pid=os.getpid())
    with SessionFile(sid) as sf:
        base(sf.data, ev)
        sf.data["state"] = "needs_input"
        sf.data["pending"] = pending
        sf.save()

    resp_path = os.path.join(RESPONSES, f"{pending['id']}.json")
    resp = None
    start = time.time()
    try:
        while time.time() - start < MAX_WAIT and app_alive():
            if os.path.exists(resp_path):
                try:
                    with open(resp_path) as f:
                        resp = json.load(f)
                    break
                except ValueError:
                    pass  # half-written, try again
            time.sleep(0.25)
    finally:
        try:
            os.remove(resp_path)
        except OSError:
            pass
        with SessionFile(sid) as sf:
            p = sf.data.get("pending") or {}
            if p.get("id") == pending["id"]:
                if resp and resp.get("decision") != "terminal":
                    sf.data["state"] = "working"
                    sf.data["pending"] = None
                else:
                    # Falls through to the normal terminal UI — still needs you.
                    p["waiting"] = False
                    p["kind"] = "terminal"
                    sf.data["message"] = "Answer in the terminal"
                    sf.data["pending"] = p
                sf.save()
    return resp


def ask(ev):
    if ev.get("tool_name") != "AskUserQuestion" or not app_alive() or not interactive(ev["session_id"]):
        return
    inp = ev.get("tool_input") or {}
    questions = inp.get("questions") or []
    resp = wait_for_answer(ev, {"kind": "question", "tool_name": "AskUserQuestion",
                                "questions": questions})
    if resp and resp.get("decision") == "answer":
        print(json.dumps({"hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "allow",
            "updatedInput": {**inp, "answers": resp.get("answers") or {}},
        }}))


def permit(ev):
    if not app_alive() or not interactive(ev["session_id"]):
        return
    tool = ev.get("tool_name") or "tool"
    text, complete = full_request(tool, ev.get("tool_input"))
    resp = wait_for_answer(ev, {"kind": "permission", "tool_name": tool,
                                "summary": text, "complete": complete})
    if not resp:
        return
    if resp.get("decision") == "allow" and complete:
        decision = {"behavior": "allow"}
    elif resp.get("decision") == "deny":
        decision = {"behavior": "deny", "message": "The user denied this from Switchboard."}
    else:
        return
    print(json.dumps({"hookSpecificOutput": {
        "hookEventName": "PermissionRequest", "decision": decision}}))


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else "status"
    try:
        ev = json.load(sys.stdin)
        if not ev.get("session_id"):
            return
        os.makedirs(RESPONSES, exist_ok=True)
        {"status": status, "ask": ask, "permit": permit}[mode](ev)
    except Exception as e:  # never break the session because of Switchboard
        try:
            with open(os.path.join(HUD, "hook-errors.log"), "a") as f:
                f.write(f"{time.ctime()} {mode}: {e!r}\n")
        except OSError:
            pass


if __name__ == "__main__":
    main()
