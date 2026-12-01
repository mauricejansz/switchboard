// Switchboard companion — runs in every VS Code window. The Switchboard app writes
// ~/.claude/switchboard/focus.json {pid, ts}; the window whose terminal is running that
// Claude process shows that terminal (panel or editor tab) and writes focus-ack.json.
const vscode = require('vscode');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { execFile } = require('child_process');

const HUD = path.join(os.homedir(), '.claude', 'switchboard');
const REQ = path.join(HUD, 'focus.json');
const ACK = path.join(HUD, 'focus-ack.json');
let lastTs = 0;

/** pid and all its parent pids, so we match the shell a terminal started. */
function ancestors(pid) {
  return new Promise((resolve) => {
    execFile('/bin/ps', ['-A', '-o', 'pid=,ppid='], (err, out) => {
      const parent = new Map();
      if (!err) {
        for (const line of out.split('\n')) {
          const [p, pp] = line.trim().split(/\s+/).map(Number);
          if (p) parent.set(p, pp);
        }
      }
      const chain = new Set();
      let cur = pid;
      while (cur && cur > 1 && !chain.has(cur)) { chain.add(cur); cur = parent.get(cur); }
      resolve(chain);
    });
  });
}

async function handle() {
  let req;
  try { req = JSON.parse(fs.readFileSync(REQ, 'utf8')); } catch { return; }
  if (!req || !req.pid || req.ts <= lastTs || Date.now() / 1000 - req.ts > 5) return;
  lastTs = req.ts;
  const chain = await ancestors(Number(req.pid));
  for (const term of vscode.window.terminals) {
    const tpid = await term.processId;
    if (tpid && chain.has(tpid)) {
      // Works for panel terminals and terminals opened as editor tabs.
      // The Switchboard app brings VS Code itself to the front.
      term.show(false);
      try {
        fs.writeFileSync(ACK, JSON.stringify({
          ts: req.ts, pid: req.pid, window: vscode.workspace.name || '', terminal: term.name,
        }));
      } catch {}
      return;
    }
  }
}

function activate(context) {
  try { fs.mkdirSync(HUD, { recursive: true }); } catch {}
  // Don't replay an old request when a window starts.
  try { lastTs = JSON.parse(fs.readFileSync(REQ, 'utf8')).ts || 0; } catch {}
  let timer;
  const watcher = fs.watch(HUD, (_event, name) => {
    if (name !== 'focus.json') return;
    clearTimeout(timer);
    timer = setTimeout(handle, 30);
  });
  context.subscriptions.push({ dispose: () => watcher.close() });
}

function deactivate() {}
module.exports = { activate, deactivate };
