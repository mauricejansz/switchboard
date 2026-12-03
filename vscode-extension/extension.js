// Switchboard companion — runs in every VS Code / Cursor window.
//
// The Switchboard app drops a command into ~/.claude/switchboard/commands/:
//   {id, ts, pid, action: "focus" | "reply" | "interrupt" | "answer" | "close", text?, answer?}
// The one window whose terminal is running that Claude process carries it out
// and answers in ~/.claude/switchboard/acks/<id>.json. Other windows ignore it.
const vscode = require('vscode');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { execFile } = require('child_process');

const ROOT = path.join(os.homedir(), '.claude', 'switchboard');
const COMMANDS = path.join(ROOT, 'commands');
const ACKS = path.join(ROOT, 'acks');
const ALIVE = path.join(ROOT, 'extensions');
const REGISTRY = path.join(os.homedir(), '.claude', 'sessions');
const DOWN = '\u001b[B';
const MAX_TEXT = 10000;
const seen = new Set();

/** pid → {ppid, comm} for every process. */
function processTable() {
  return new Promise((resolve) => {
    execFile('/bin/ps', ['-A', '-o', 'pid=,ppid=,comm='], { maxBuffer: 8 << 20 }, (err, out) => {
      const table = new Map();
      if (!err) {
        for (const line of out.split('\n')) {
          const m = line.match(/^\s*(\d+)\s+(\d+)\s+(.*)$/);
          if (m) table.set(Number(m[1]), { ppid: Number(m[2]), comm: m[3] });
        }
      }
      resolve(table);
    });
  });
}

/**
 * The terminal in this window that is running Claude process `pid`, or null.
 * Refuses unless that pid is alive and really is Claude — so text is never
 * typed into a plain shell prompt after Claude has exited.
 */
async function findTerminal(pid) {
  const table = await processTable();
  const me = table.get(pid);
  if (!me || !/claude/i.test(path.basename(me.comm))) return null;
  const chain = new Set();
  for (let cur = pid; cur > 1 && table.has(cur) && !chain.has(cur); cur = table.get(cur).ppid) {
    chain.add(cur);
  }
  for (const term of vscode.window.terminals) {
    const tpid = await term.processId;
    if (tpid && chain.has(tpid)) return term;
  }
  return null;
}

/** Plain text only: no escape sequences or control characters except newline and tab. */
function clean(text) {
  return String(text || '').replace(/[\u0000-\u0008\u000b-\u001f\u007f-\u009f]/g, '').slice(0, MAX_TEXT);
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

/**
 * True only while Claude Code itself says a prompt is open in that session.
 * Keystrokes meant for a question must never land in the normal input box,
 * where Down recalls history and Enter would send it.
 */
function promptOpen(pid) {
  try {
    const reg = JSON.parse(fs.readFileSync(path.join(REGISTRY, `${pid}.json`), 'utf8'));
    return typeof reg.waitingFor === 'string' && reg.waitingFor !== '';
  } catch { return false; }
}

/** One key at a time, so the terminal UI sees each as its own key press. */
async function keys(term, list) {
  for (const k of list) { term.sendText(k, false); await sleep(70); }
}

/**
 * Answer the question or permission prompt that is open in the terminal by
 * pressing the same keys you would. Supported: a single question picked from
 * the list or typed as "Other", and Allow / Deny on a permission prompt.
 */
async function answer(pid, a, term) {
  if (!a || !promptOpen(pid)) throw new Error('no prompt is open in that terminal');
  if (a.kind === 'permission') {
    // First choice is "Yes"; Esc is "No".
    return keys(term, [a.allow ? '\r' : '\u001b']);
  }
  if (a.kind === 'question') {
    const n = Number(a.optionCount), i = Number(a.index);
    if (!Number.isInteger(n) || n < 1) throw new Error('bad option count');
    if (typeof a.text === 'string') {
      // "Other": the free-text row comes straight after the options.
      const text = clean(a.text).replace(/[\n\t]+/g, ' ').trim();
      if (!text) throw new Error('empty answer');
      await keys(term, Array(n).fill(DOWN));
      term.sendText(text, false);
      await sleep(120);
      return keys(term, ['\r']);
    }
    if (!Number.isInteger(i) || i < 0 || i >= n) throw new Error('bad option');
    return keys(term, [...Array(i).fill(DOWN), '\r']);
  }
  throw new Error(`can't answer a ${a.kind}`);
}

async function run(cmd, term) {
  switch (cmd.action) {
    case 'focus':
      term.show(false);
      return;
    case 'reply': {
      const text = clean(cmd.text).trim();
      if (!text) throw new Error('empty reply');
      // Bracketed paste keeps multi-line replies in one message; then Enter.
      term.sendText(`\u001b[200~${text}\u001b[201~`, false);
      await sleep(120);
      term.sendText('\r', false);
      return;
    }
    case 'answer':
      return answer(Number(cmd.pid), cmd.answer, term);
    case 'interrupt':
      term.sendText('\u001b', false); // Esc — Claude Code stops what it is doing
      return;
    case 'close':
      term.dispose(); // closes the tab; Claude and the shell in it end with it
      return;
    default:
      throw new Error(`unknown action ${cmd.action}`);
  }
}

async function handle(file) {
  if (!file.endsWith('.json') || seen.has(file)) return;
  const full = path.join(COMMANDS, file);
  let cmd;
  try { cmd = JSON.parse(fs.readFileSync(full, 'utf8')); } catch { return; }
  if (!cmd || !cmd.id || !cmd.pid || Date.now() / 1000 - cmd.ts > 5) return;
  seen.add(file);

  const term = await findTerminal(Number(cmd.pid));
  if (!term) { seen.delete(file); return; } // not ours — another window may own it

  let ack = { id: cmd.id, ok: true, window: vscode.workspace.name || '', terminal: term.name };
  try { await run(cmd, term); } catch (e) { ack = { ...ack, ok: false, error: String(e.message || e) }; }
  try { fs.unlinkSync(full); } catch {}
  try { fs.writeFileSync(path.join(ACKS, `${cmd.id}.json`), JSON.stringify(ack), { mode: 0o600 }); } catch {}
}

/** Tell the Switchboard app this window's extension is loaded (refreshed every 10 s). */
function heartbeat(context) {
  const file = path.join(ALIVE, `${process.pid}.json`);
  const beat = () => {
    try {
      fs.writeFileSync(file, JSON.stringify({
        version: context.extension.packageJSON.version, app: vscode.env.appName,
        window: vscode.workspace.name || '', ts: Date.now() / 1000,
      }), { mode: 0o600 });
    } catch {}
  };
  beat();
  const timer = setInterval(beat, 10000);
  context.subscriptions.push({ dispose: () => { clearInterval(timer); try { fs.unlinkSync(file); } catch {} } });
}

function activate(context) {
  for (const dir of [ROOT, COMMANDS, ACKS, ALIVE]) {
    try { fs.mkdirSync(dir, { recursive: true, mode: 0o700 }); } catch {}
  }
  heartbeat(context);
  // Ignore anything already waiting when the window starts.
  try { for (const f of fs.readdirSync(COMMANDS)) seen.add(f); } catch {}
  const watcher = fs.watch(COMMANDS, (_event, name) => {
    if (name) setTimeout(() => handle(name), 30);
  });
  context.subscriptions.push({ dispose: () => watcher.close() });
}

function deactivate() {}
module.exports = { activate, deactivate };
