// Switchboard — a small floating window that shows every running Claude Code
// session: what it is doing, whether it is waiting for you, or done. Answer
// questions and permission prompts, type a reply or stop a session, without
// switching to the terminal.
//
// Data sources:
//   ~/.claude/sessions/<pid>.json             Claude Code's own live-session registry
//   ~/.claude/projects/*/<id>.jsonl           transcripts (only read for the session title)
//   ~/.claude/switchboard/sessions/<id>.json  written by hooks/switchboard-hook.py
//   ~/.claude/switchboard/responses/<id>.json answers, written by this app
//   ~/.claude/switchboard/commands/<id>.json  focus / reply / interrupt, for the VS Code extension
//   ~/.claude/switchboard/app.alive           heartbeat, so hooks only wait while we run

import AppKit
import Combine
import SwiftUI
import UserNotifications

// MARK: - Paths

let home = FileManager.default.homeDirectoryForCurrentUser
let registryDir = home.appendingPathComponent(".claude/sessions")
let projectsDir = home.appendingPathComponent(".claude/projects")
let hudDir = home.appendingPathComponent(".claude/switchboard")
let hudSessionsDir = hudDir.appendingPathComponent("sessions")
let responsesDir = hudDir.appendingPathComponent("responses")
let commandsDir = hudDir.appendingPathComponent("commands")
let acksDir = hudDir.appendingPathComponent("acks")
let extensionsDir = hudDir.appendingPathComponent("extensions")
let heartbeatFile = hudDir.appendingPathComponent("app.alive")

let panelWidth: CGFloat = 380

// MARK: - Theme

extension Color {
    static let hudBg = Color(red: 0.06, green: 0.06, blue: 0.07)
    static let hudRow = Color(red: 0.11, green: 0.11, blue: 0.12)
    static let hudRowHover = Color(red: 0.15, green: 0.15, blue: 0.16)
    static let hudInset = Color.black.opacity(0.35)
    // Accent (spinner, header, primary buttons) — amber, picked in the first demo.
    static let hudOrange = Color(red: 1.0, green: 0.68, blue: 0.16)
    // "Needs your answer" — coral, so it stands out against the amber accent.
    static let hudAmber = Color(red: 1.0, green: 0.40, blue: 0.32)
    static let hudGreen = Color(red: 0.35, green: 0.85, blue: 0.45)
    static let hudRed = Color(red: 1.0, green: 0.35, blue: 0.35)
    static let hudText = Color(white: 0.93)
    static let hudDim = Color(white: 0.55)
}

// MARK: - Models

struct RegistryEntry: Decodable {
    let pid: Int32
    let sessionId: String
    let cwd: String
    let kind: String?
    let entrypoint: String?
    let name: String?
    let nameSource: String?
    let status: String?
    let statusUpdatedAt: Double?
}

struct HudOption: Decodable, Hashable {
    let label: String
    let description: String?
}

struct HudQuestion: Decodable, Hashable {
    let question: String
    let header: String?
    let multiSelect: Bool?
    let options: [HudOption]
}

struct HudPending: Decodable, Hashable {
    let id: String
    let kind: String          // "permission" | "question" | "terminal"
    let waiting: Bool?        // true while the hook is blocked waiting for us
    let tool_name: String?
    let summary: String?
    let complete: Bool?       // false: request too long to show in full → no Allow
    let questions: [HudQuestion]?
}

struct Step: Decodable, Hashable {
    let id: String?
    let kind: String          // read | edit | run | search | web | agent | skill | task | mcp | other
    let label: String
    let state: String?        // running | ok | failed | denied
    let t: Double?
    let dur: Double?
}

struct TaskItem: Decodable, Hashable {
    let id: String
    let subject: String
    let status: String        // pending | in_progress | completed
    let active: String?
}

struct HudState: Decodable {
    let session_id: String
    let cwd: String?
    let state: String?        // working | needs_input | done | idle
    let tool: String?
    let message: String?
    let last_prompt: String?
    let trigger: String?      // set when Claude Code itself started the turn
    let last_message: String?
    let term_program: String?
    let transcript_path: String?
    let updated_at: Double?
    let turn_started_at: Double?
    let turn_ended_at: Double?
    let pending: HudPending?
    let activity: [Step]?
    let files: [String]?
    let tasks: [TaskItem]?
}

enum Status: Int {
    case needsAnswer = 0, working, shell, done, idle

    var label: String {
        switch self {
        case .needsAnswer: return "Needs your answer"
        case .working: return "Working"
        case .shell: return "Running shell"
        case .done: return "Done"
        case .idle: return "Idle"
        }
    }
}

struct SessionVM: Identifiable {
    let id: String
    let pid: Int32
    let title: String
    let folder: String
    let cwd: String
    let status: Status
    let detail: String
    let lastPrompt: String?
    let trigger: String?
    let lastMessage: String?
    let pending: HudPending?
    let termProgram: String?
    let since: Date
    let turnStart: Date?
    let turnEnd: Date?
    let activity: [Step]
    let files: [String]
    let tasks: [TaskItem]
    let backgroundShell: Bool   // finished, but a background shell is still running

    var tasksDone: Int { tasks.filter { $0.status == "completed" }.count }
    var currentTask: TaskItem? { tasks.first { $0.status == "in_progress" } }
    var canReply: Bool { status != .needsAnswer }
    var canStop: Bool { status == .working || status == .shell }
}

// MARK: - Session titles (from the transcript)

/// Claude writes `{"type":"ai-title","aiTitle":"…"}` lines into the transcript —
/// the same title VS Code shows on the terminal tab. Only the file's tail is
/// read, off the main thread, and at most every 15 s per session.
final class TitleReader: @unchecked Sendable {
    private var paths: [String: URL] = [:]
    private var checked: [String: Date] = [:]
    private var titles: [String: String] = [:]
    private let q = DispatchQueue(label: "titles")
    private let lock = NSLock()

    func title(_ sid: String, transcript: String?, onUpdate: @escaping @Sendable () -> Void) -> String? {
        lock.lock(); defer { lock.unlock() }
        if Date().timeIntervalSince(checked[sid] ?? .distantPast) > 15 {
            checked[sid] = Date()
            q.async { [weak self] in
                guard let self else { return }
                let t = self.read(sid, transcript)
                self.lock.lock()
                let changed = t != nil && self.titles[sid] != t
                if let t { self.titles[sid] = t }
                self.lock.unlock()
                if changed { DispatchQueue.main.async { onUpdate() } }
            }
        }
        return titles[sid]
    }

    private func locate(_ sid: String, _ hint: String?) -> URL? {
        if let hint, FileManager.default.fileExists(atPath: hint) { return URL(fileURLWithPath: hint) }
        lock.lock(); let cached = paths[sid]; lock.unlock()
        if let cached { return cached }
        for dir in (try? FileManager.default.contentsOfDirectory(at: projectsDir, includingPropertiesForKeys: nil)) ?? [] {
            let f = dir.appendingPathComponent("\(sid).jsonl")
            if FileManager.default.fileExists(atPath: f.path) {
                lock.lock(); paths[sid] = f; lock.unlock()
                return f
            }
        }
        return nil
    }

    private func read(_ sid: String, _ hint: String?) -> String? {
        guard let url = locate(sid, hint), let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        let size = (try? fh.seekToEnd()) ?? 0
        // Tail first; if the title isn't there, scan the start once (titles come early).
        for (offset, length) in [(size > 1_000_000 ? size - 1_000_000 : 0, UInt64(1_000_000)), (0, UInt64(4_000_000))] {
            try? fh.seek(toOffset: offset)
            guard let data = try? fh.read(upToCount: Int(length)),
                  let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .ascii)
            else { continue }
            if let t = lastTitle(in: text) { return t }
            if offset == 0 { break }
        }
        return nil
    }

    private func lastTitle(in text: String) -> String? {
        let key = "\"aiTitle\":\""
        guard let r = text.range(of: key, options: .backwards) else { return nil }
        var out = "\""
        var escaped = false
        for ch in text[r.upperBound...] {
            out.append(ch)
            if escaped { escaped = false; continue }
            if ch == "\\" { escaped = true; continue }
            if ch == "\"" { break }
        }
        guard let d = out.data(using: .utf8),
              let s = try? JSONSerialization.jsonObject(with: d, options: [.fragmentsAllowed]) as? String,
              !s.isEmpty else { return nil }
        return s
    }
}

// MARK: - Store

@MainActor
final class Store: ObservableObject {
    @Published var sessions: [SessionVM] = []
    @Published var expanded: Set<String> = []
    @Published var collapsed = false
    @Published var showBackground = false
    /// Answers chosen per pending id, per question text (multi-select keeps several).
    @Published var picks: [String: [String: Set<String>]] = [:]
    /// Free-text "Other" answers per pending id, per question text.
    @Published var other: [String: [String: String]] = [:]
    /// Short feedback per session after a reply / stop ("Sent", errors).
    @Published var flash: [String: (text: String, ok: Bool)] = [:]
    @Published var composing: String?          // session id whose reply box is open
    @Published var showFiles: Set<String> = []
    @Published var showFull: Set<String> = []

    var notify = UserDefaults.standard.object(forKey: "notify") as? Bool ?? true
    var sound = UserDefaults.standard.object(forKey: "sound") as? Bool ?? true
    /// Asks the window to take (true) or give back (false) the keyboard.
    var wantsKeyboard: ((Bool) -> Void)?
    /// Opens the settings menu (same as the ✳︎ menu-bar icon).
    var showMenu: (() -> Void)?

    private var timer: Timer?
    private var seenNeeds: Set<String> = []
    private var lastStatus: [String: Status] = [:]
    private var firstRefresh = true
    private let titles = TitleReader()

    init() {
        // Session files hold prompts and replies: private to this user.
        umask(0o077)
        for dir in [hudSessionsDir, responsesDir, commandsDir, acksDir] {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        for dir in [hudDir, hudSessionsDir, responsesDir, commandsDir, acksDir] {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        }
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 0.7, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func beat() {
        let now = "\(Date().timeIntervalSince1970)"
        try? now.write(to: heartbeatFile, atomically: true, encoding: .utf8)
    }

    func refresh() {
        beat()
        let dec = JSONDecoder()
        let fm = FileManager.default

        var hud: [String: HudState] = [:]
        for url in (try? fm.contentsOfDirectory(at: hudSessionsDir, includingPropertiesForKeys: nil)) ?? []
        where url.pathExtension == "json" {
            if let d = try? Data(contentsOf: url), let s = try? dec.decode(HudState.self, from: d) {
                hud[s.session_id] = s
            }
        }

        var out: [SessionVM] = []
        var live: Set<String> = []
        for url in (try? fm.contentsOfDirectory(at: registryDir, includingPropertiesForKeys: nil)) ?? []
        where url.pathExtension == "json" {
            guard let d = try? Data(contentsOf: url),
                  let r = try? dec.decode(RegistryEntry.self, from: d),
                  kill(r.pid, 0) == 0 else { continue }
            live.insert(r.sessionId)
            let isBackground = (r.entrypoint ?? "cli") != "cli"
            if isBackground && !showBackground { continue }
            out.append(makeVM(r, hud[r.sessionId]))
        }

        out.sort { a, b in
            a.status.rawValue != b.status.rawValue ? a.status.rawValue < b.status.rawValue : a.since > b.since
        }

        // Expand a session when something new needs an answer (in place — never steals focus).
        let needs = Set(out.filter { $0.status == .needsAnswer }.map { $0.id + ($0.pending?.id ?? "") })
        let fresh = needs.subtracting(seenNeeds)
        if !fresh.isEmpty {
            collapsed = false
            for s in out where s.status == .needsAnswer { expanded.insert(s.id) }
        }
        seenNeeds = needs

        // `open Switchboard.app --args -expandAll YES` starts with every session open (screenshots).
        if firstRefresh && UserDefaults.standard.bool(forKey: "expandAll") { expanded = Set(out.map(\.id)) }
        if !firstRefresh { announce(out, freshNeeds: fresh) }
        lastStatus = Dictionary(uniqueKeysWithValues: out.map { ($0.id, $0.status) })
        firstRefresh = false

        sessions = out
        sweep(live: live, hud: hud)
    }

    // MARK: Notifications

    private func announce(_ out: [SessionVM], freshNeeds: Set<String>) {
        for s in out {
            let before = lastStatus[s.id]
            if s.status == .needsAnswer, freshNeeds.contains(s.id + (s.pending?.id ?? "")) {
                post(s, title: s.title, body: "Needs your answer — \(s.detail)", sound: "Glass")
            } else if s.status == .done, let before, before == .working || before == .needsAnswer {
                post(s, title: s.title, body: "Done — \(s.detail)", sound: "Tink")
            }
        }
    }

    private func post(_ s: SessionVM, title: String, body: String, sound name: String) {
        if sound { NSSound(named: NSSound.Name(name))?.play() }
        guard notify else { return }
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        c.userInfo = ["sid": s.id]
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    func openSession(id: String) {
        if let s = sessions.first(where: { $0.id == id }) { open(s) }
    }

    private var lastSweep = Date.distantPast

    /// Remove state left behind by sessions that crashed or were killed.
    private func sweep(live: Set<String>, hud: [String: HudState]) {
        guard Date().timeIntervalSince(lastSweep) > 60 else { return }
        lastSweep = Date()
        let fm = FileManager.default
        let now = Date().timeIntervalSince1970
        for (sid, h) in hud where !live.contains(sid) && now - (h.updated_at ?? 0) > 3600 {
            for suffix in ["", ".lock"] {
                try? fm.removeItem(at: hudSessionsDir.appendingPathComponent("\(sid).json\(suffix)"))
            }
        }
        for dir in [responsesDir, commandsDir, acksDir] {
            for url in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
                let m = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                if let m, Date().timeIntervalSince(m) > 600 { try? fm.removeItem(at: url) }
            }
        }
    }

    private func makeVM(_ r: RegistryEntry, _ h: HudState?) -> SessionVM {
        let regTime = (r.statusUpdatedAt ?? 0) / 1000
        let hudTime = h?.updated_at ?? 0
        let tasks = h?.tasks ?? []
        let activity = h?.activity ?? []
        var status: Status
        var detail = ""
        var backgroundShell = false

        if let p = h?.pending, p.kind != "terminal" || h?.state == "needs_input" {
            status = .needsAnswer
            detail = p.kind == "question" ? (p.questions?.first?.question ?? "Question")
                : p.kind == "permission" ? "Allow \(p.tool_name ?? "tool")?"
                : (h?.message ?? "Answer in the terminal")
        } else if h?.state == "needs_input" {
            status = .needsAnswer
            detail = h?.message ?? "Waiting for you"
        } else {
            switch r.status {
            case "busy":
                status = .working
                if let t = tasks.first(where: { $0.status == "in_progress" }) {
                    detail = t.active ?? t.subject
                } else if let step = activity.last(where: { $0.state == "running" }), hudTime >= regTime - 2 {
                    detail = step.label
                } else {
                    detail = "Thinking…"
                }
            case "shell" where h?.state == "done":
                // Claude finished its turn (and may be asking you something);
                // only a background shell is still running.
                status = .done
                detail = firstLine(plain(h?.last_message ?? "")) ?? "Finished"
                backgroundShell = true
            case "shell":
                status = .shell
                detail = "Shell command"
            default:
                if h?.state == "done" {
                    status = .done
                    detail = firstLine(plain(h?.last_message ?? "")) ?? "Finished"
                } else {
                    status = .idle
                    detail = "Waiting for a prompt"
                }
            }
        }

        let folder = URL(fileURLWithPath: r.cwd).lastPathComponent
        var title = folder
        if let n = r.name, !n.isEmpty, (r.nameSource ?? "derived") != "derived" {
            title = n
        } else if let t = titles.title(r.sessionId, transcript: h?.transcript_path, onUpdate: { [weak self] in
            Task { @MainActor in self?.refresh() }
        }) {
            title = t
        }

        return SessionVM(
            id: r.sessionId, pid: r.pid, title: title, folder: folder, cwd: r.cwd,
            status: status, detail: detail,
            lastPrompt: userPrompt(h?.last_prompt), trigger: h?.trigger ?? injectedLabel(h?.last_prompt),
            lastMessage: h?.last_message, pending: h?.pending,
            termProgram: h?.term_program,
            since: Date(timeIntervalSince1970: max(regTime, hudTime)),
            turnStart: h?.turn_started_at.map { Date(timeIntervalSince1970: $0) },
            turnEnd: h?.turn_ended_at.map { Date(timeIntervalSince1970: $0) },
            activity: activity, files: h?.files ?? [], tasks: tasks, backgroundShell: backgroundShell)
    }

    // MARK: Answers

    func respond(_ pendingId: String, _ payload: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        let url = responsesDir.appendingPathComponent("\(pendingId).json")
        let tmp = responsesDir.appendingPathComponent(".\(pendingId).tmp")
        try? data.write(to: tmp)
        _ = try? FileManager.default.replaceItemAt(url, withItemAt: tmp)
        if !FileManager.default.fileExists(atPath: url.path) { try? data.write(to: url) }
    }

    func toggle(_ pendingId: String, question: HudQuestion, label: String) {
        var forPending = picks[pendingId] ?? [:]
        var chosen = forPending[question.question] ?? []
        if question.multiSelect == true {
            if chosen.contains(label) { chosen.remove(label) } else { chosen.insert(label) }
        } else {
            chosen = [label]
        }
        forPending[question.question] = chosen
        picks[pendingId] = forPending
        other[pendingId]?[question.question] = nil
    }

    func setOther(_ pendingId: String, question: HudQuestion, text: String) {
        var forPending = other[pendingId] ?? [:]
        forPending[question.question] = text
        other[pendingId] = forPending
    }

    func submitAnswers(_ p: HudPending) {
        let qs = p.questions ?? []
        var answers: [String: String] = [:]
        for q in qs {
            if let typed = other[p.id]?[q.question]?.trimmingCharacters(in: .whitespacesAndNewlines), !typed.isEmpty {
                answers[q.question] = typed
                continue
            }
            let chosen = picks[p.id]?[q.question] ?? []
            // Keep the option order Claude gave, comma-joined for multi-select.
            answers[q.question] = q.options.map(\.label).filter { chosen.contains($0) }.joined(separator: ", ")
        }
        respond(p.id, ["decision": "answer", "answers": answers])
        releaseKeyboard()
    }

    func canSubmit(_ p: HudPending) -> Bool {
        (p.questions ?? []).allSatisfy { q in
            !(picks[p.id]?[q.question] ?? []).isEmpty
                || !(other[p.id]?[q.question] ?? "").trimmingCharacters(in: .whitespaces).isEmpty
        }
    }

    // MARK: Keyboard (only while you type in the window)

    func takeKeyboard() { wantsKeyboard?(true) }

    func releaseKeyboard() { wantsKeyboard?(false) }

    // MARK: Commands to the session's terminal (via the companion extension)

    /// Sends focus / reply / interrupt to the VS Code or Cursor window running the session.
    func command(_ s: SessionVM, _ action: String, text: String? = nil, done: ((Bool) -> Void)? = nil) {
        let id = UUID().uuidString
        var payload: [String: Any] = ["id": id, "ts": Date().timeIntervalSince1970,
                                      "pid": Int(s.pid), "action": action]
        if let text { payload["text"] = text }
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        try? data.write(to: commandsDir.appendingPathComponent("\(id).json"), options: .atomic)

        let ack = acksDir.appendingPathComponent("\(id).json")
        let started = Date()
        Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { t in
            Task { @MainActor in
                if let d = try? Data(contentsOf: ack),
                   let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                    t.invalidate()
                    try? FileManager.default.removeItem(at: ack)
                    done?(j["ok"] as? Bool ?? false)
                } else if Date().timeIntervalSince(started) > 2 {
                    t.invalidate()
                    try? FileManager.default.removeItem(at: commandsDir.appendingPathComponent("\(id).json"))
                    done?(false)
                }
            }
        }
    }

    /// Is the companion extension loaded in at least one VS Code / Cursor window?
    func companionLoaded() -> Bool {
        let fm = FileManager.default
        for url in (try? fm.contentsOfDirectory(at: extensionsDir, includingPropertiesForKeys: nil)) ?? [] {
            if let d = try? Data(contentsOf: url),
               let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
               let ts = j["ts"] as? Double, Date().timeIntervalSince1970 - ts < 30 { return true }
        }
        return false
    }

    /// Why a command didn't arrive, in words you can act on.
    func unreachable(_ s: SessionVM) -> String {
        let app = host(for: s.pid)?.name ?? "VS Code"
        if !companionLoaded() {
            return "\(app) hasn't loaded the Switchboard extension yet — run \"Developer: Restart Extension Host\" in \(app) once."
        }
        return "Couldn't find this session's terminal in \(app)."
    }

    func reply(_ s: SessionVM, _ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        composing = nil
        releaseKeyboard()
        command(s, "reply", text: text) { [weak self] ok in
            guard let self else { return }
            self.show(s.id, ok ? "Sent" : self.unreachable(s), ok)
        }
    }

    func stop(_ s: SessionVM) {
        command(s, "interrupt") { [weak self] ok in
            guard let self else { return }
            self.show(s.id, ok ? "Stopped" : self.unreachable(s), ok)
        }
    }

    private func show(_ sid: String, _ text: String, _ ok: Bool) {
        flash[sid] = (text, ok)
        DispatchQueue.main.asyncAfter(deadline: .now() + (ok ? 2.5 : 6)) { [weak self] in
            if self?.flash[sid]?.text == text { self?.flash[sid] = nil }
        }
    }

    // MARK: Jump to the session

    private var hostCache: [Int32: HostApp] = [:]

    /// The .app that owns the terminal this Claude process runs in (VS Code, Cursor, iTerm, …).
    func host(for pid: Int32) -> HostApp? {
        if let h = hostCache[pid] { return h }
        var cur = pid
        for _ in 0..<40 {
            guard cur > 1 else { break }
            if let path = processPath(cur), let r = path.range(of: ".app/") {
                let bundleURL = URL(fileURLWithPath: String(path[..<r.lowerBound]) + ".app")
                let b = Bundle(url: bundleURL)
                let name = bundleURL.deletingPathExtension().lastPathComponent
                let h = HostApp(url: bundleURL, bundleId: b?.bundleIdentifier ?? "", name: name)
                hostCache[pid] = h
                return h
            }
            cur = parentPid(cur)
        }
        return nil
    }

    func open(_ s: SessionVM) {
        guard let h = host(for: s.pid) else { return }
        activate(h)
        // In VS Code / Cursor the companion extension also selects the exact terminal tab.
        if h.isVSCodeFamily { command(s, "focus") }
    }

    func supportsTerminalCommands(_ s: SessionVM) -> Bool { host(for: s.pid)?.isVSCodeFamily ?? false }
}

struct HostApp {
    let url: URL
    let bundleId: String
    let name: String
    var isVSCodeFamily: Bool {
        ["com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.todesktop.230313mzl4w4u92"]
            .contains(bundleId) || name == "Cursor"
    }
}

func activate(_ h: HostApp) {
    if let running = NSRunningApplication.runningApplications(withBundleIdentifier: h.bundleId).first {
        running.activate()
    } else {
        NSWorkspace.shared.openApplication(at: h.url, configuration: .init())
    }
}

func processPath(_ pid: Int32) -> String? {
    var buf = [CChar](repeating: 0, count: 4096)
    let n = proc_pidpath(pid, &buf, UInt32(buf.count))
    return n > 0 ? String(cString: buf) : nil
}

func parentPid(_ pid: Int32) -> Int32 {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? Int32(info.pbi_ppid) : 0
}

// MARK: - Text helpers

func firstLine(_ s: String?) -> String? {
    guard let s else { return nil }
    let line = s.split(whereSeparator: \.isNewline).map(String.init)
        .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    return line?.trimmingCharacters(in: .whitespaces)
}

/// Markdown → plain text for one-line previews.
func plain(_ s: String) -> String {
    var t = s
    let rules: [(String, String)] = [
        ("(?m)^```.*$", ""),                      // code fences
        ("!?\\[([^\\]]*)\\]\\([^)]*\\)", "$1"),   // [text](url) → text
        ("https?://", ""),                        // shorten bare links
        ("(\\*\\*|__)(.+?)\\1", "$2"),            // bold
        ("`([^`]*)`", "$1"),                      // inline code
        ("(?m)^\\s{0,3}(#{1,6}|>|[-*+]|\\d+[.)])\\s+", ""), // headings, quotes, list markers
        ("(?m)^\\s*\\|.*\\|\\s*$", ""),           // table rows
    ]
    for (pattern, template) in rules {
        t = t.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
    }
    return t
}

/// Older state may hold a system message as the "prompt"; never show that as yours.
func userPrompt(_ p: String?) -> String? {
    guard let p, !p.isEmpty else { return nil }
    return p.trimmingCharacters(in: .whitespaces).hasPrefix("<") ? nil : p
}

func injectedLabel(_ p: String?) -> String? {
    guard let p, p.trimmingCharacters(in: .whitespaces).hasPrefix("<") else { return nil }
    if p.contains("<task-notification") { return "Background task finished" }
    if p.contains("<agent-message") { return "Message from another agent" }
    return "System message"
}

/// Claude's reply as readable text: headings bold, bullets, code in mono, tables flattened.
func replyText(_ s: String) -> AttributedString {
    var out = AttributedString()
    var inFence = false
    var lastBlank = true
    for raw in s.components(separatedBy: "\n") {
        var line = raw
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("```") { inFence.toggle(); continue }
        if inFence {
            var a = AttributedString(line + "\n")
            a[AttributeScopes.SwiftUIAttributes.FontAttribute.self] = .system(size: 10, design: .monospaced)
            out += a
            continue
        }
        if trimmed.isEmpty {
            if !lastBlank { out += AttributedString("\n") }
            lastBlank = true
            continue
        }
        lastBlank = false
        if trimmed.range(of: "^\\|?\\s*:?-{3,}", options: .regularExpression) != nil { continue } // table rule
        if let r = line.range(of: "^\\s*#{1,6}\\s+", options: .regularExpression) {
            var a = markdown(String(line[r.upperBound...]))
            a[AttributeScopes.SwiftUIAttributes.FontAttribute.self] = .system(size: 11.5, weight: .semibold)
            out += a + AttributedString("\n")
            continue
        }
        line = line.replacingOccurrences(of: "^(\\s*)[-*+]\\s+", with: "$1• ", options: .regularExpression)
        if trimmed.hasPrefix("|") {
            line = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "| "))
                .replacingOccurrences(of: "\\s*\\|\\s*", with: "  ·  ", options: .regularExpression)
        }
        out += markdown(line) + AttributedString("\n")
    }
    return out
}

/// The question Claude ends its reply with, if it does: the last paragraph,
/// when it contains a "?". Shown on its own so it isn't lost below the fold.
func closingQuestion(_ s: String) -> String? {
    let paragraphs = s.components(separatedBy: "\n\n")
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
    guard let last = paragraphs.last, last.contains("?"), !last.hasPrefix("```") else { return nil }
    // Keep it short: from the sentence that holds the first "?" in the last paragraph.
    let flat = last.replacingOccurrences(of: "\n", with: " ")
    guard let q = flat.range(of: "?") else { return nil }
    // The sentence starts after the last ". " or "! " — not at dots inside "v0.3.0".
    let before = String(flat[..<q.lowerBound])
    let ns = before as NSString
    let breaks = (try? NSRegularExpression(pattern: "[.!]\\s+"))?
        .matches(in: before, range: NSRange(location: 0, length: ns.length)) ?? []
    let sentence = ((breaks.last.map { ns.substring(from: $0.range.upperBound) } ?? before) + "?")
        .trimmingCharacters(in: .whitespaces)
    return sentence.count > 400 ? String(sentence.prefix(400)) + "…" : sentence
}

func markdown(_ s: String) -> AttributedString {
    (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
        ?? AttributedString(s)
}

func ago(_ d: Date) -> String {
    let s = Int(Date().timeIntervalSince(d))
    if s < 60 { return "now" }
    if s < 3600 { return "\(s / 60)m" }
    if s < 86400 { return "\(s / 3600)h" }
    return "\(s / 86400)d"
}

func duration(_ seconds: Double) -> String {
    let s = max(0, Int(seconds))
    if s < 60 { return "\(s)s" }
    if s < 3600 { return "\(s / 60)m \(s % 60)s" }
    return "\(s / 3600)h \((s % 3600) / 60)m"
}

// MARK: - Dragging

/// SwiftUI swallows mouse-downs in a borderless panel, so drag explicitly.
final class DragNSView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
}

struct DragHandle: NSViewRepresentable {
    func makeNSView(context: Context) -> DragNSView { DragNSView() }
    func updateNSView(_ nsView: DragNSView, context: Context) {}
}

// MARK: - Indicators

struct Spinner: View {
    var size: CGFloat = 13
    @State private var spin = false
    var body: some View {
        Circle()
            .trim(from: 0.08, to: 0.78)
            .stroke(Color.hudOrange, style: StrokeStyle(lineWidth: size > 10 ? 2.2 : 1.6, lineCap: .round))
            .frame(width: size, height: size)
            .rotationEffect(.degrees(spin ? 360 : 0))
            .animation(.linear(duration: 0.9).repeatForever(autoreverses: false), value: spin)
            .onAppear { spin = true }
    }
}

struct Pulse: View {
    @State private var on = false
    var body: some View {
        ZStack {
            Circle().fill(Color.hudAmber.opacity(0.35))
                .frame(width: 16, height: 16)
                .scaleEffect(on ? 1.25 : 0.6)
                .opacity(on ? 0 : 1)
            Circle().fill(Color.hudAmber).frame(width: 9, height: 9)
        }
        .frame(width: 16, height: 16)
        .animation(.easeOut(duration: 1.1).repeatForever(autoreverses: false), value: on)
        .onAppear { on = true }
    }
}

struct Indicator: View {
    let status: Status
    var body: some View {
        Group {
            switch status {
            case .working: Spinner()
            case .needsAnswer: Pulse()
            case .shell:
                Image(systemName: "terminal").font(.system(size: 10, weight: .bold)).foregroundColor(.hudOrange)
            case .done:
                Image(systemName: "checkmark.circle.fill").font(.system(size: 13)).foregroundColor(.hudGreen)
            case .idle:
                Circle().fill(Color.hudDim.opacity(0.6)).frame(width: 7, height: 7)
            }
        }
        .frame(width: 16, height: 16)
    }
}

// MARK: - Controls

struct HudButton: View {
    let title: String
    var icon: String? = nil
    var primary = false
    var enabled = true
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let icon { Image(systemName: icon).font(.system(size: 9.5, weight: .bold)) }
                Text(title).font(.system(size: 11, weight: .semibold))
            }
            .foregroundColor(primary ? .black : .hudText)
            .padding(.horizontal, 9).padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(primary ? Color.hudOrange.opacity(hover ? 0.85 : 1) : Color.white.opacity(hover ? 0.14 : 0.08)))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
        .onHover { hover = $0 }
    }
}

struct OptionChip: View {
    let option: HudOption
    let selected: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 2) {
                Text(option.label).font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(selected ? .black : .hudText)
                if let d = option.description, !d.isEmpty {
                    Text(d).font(.system(size: 10.5))
                        .foregroundColor(selected ? .black.opacity(0.7) : .hudDim)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 9).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 7).fill(
                selected ? Color.hudOrange : Color.white.opacity(hover ? 0.12 : 0.06)))
            .overlay(RoundedRectangle(cornerRadius: 7)
                .stroke(selected ? Color.clear : Color.white.opacity(0.08), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

/// A text field that takes the keyboard only while you are typing in it.
struct InputField: View {
    @EnvironmentObject var store: Store
    let placeholder: String
    @Binding var text: String
    let onSubmit: () -> Void
    let onCancel: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        TextField(placeholder, text: $text, axis: .vertical)
            .textFieldStyle(.plain)
            .font(.system(size: 11.5))
            .foregroundColor(.hudText)
            .lineLimit(1...5)
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.hudInset))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.hudOrange.opacity(focused ? 0.6 : 0.2), lineWidth: 1))
            .focused($focused)
            .onSubmit(onSubmit)
            .onExitCommand(perform: onCancel)
            .simultaneousGesture(TapGesture().onEnded { store.takeKeyboard(); focused = true })
            .onAppear {
                store.takeKeyboard()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { focused = true }
            }
    }
}

// MARK: - Pending answers

struct PendingView: View {
    @EnvironmentObject var store: Store
    let session: SessionVM
    let pending: HudPending
    @State private var typingOther: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if pending.kind == "question", let qs = pending.questions {
                ForEach(qs, id: \.self) { q in question(q, single: qs.count == 1) }
                HStack(spacing: 6) {
                    if qs.count > 1 || qs.contains(where: { $0.multiSelect == true }) || !typingOther.isEmpty {
                        HudButton(title: "Send", primary: true, enabled: store.canSubmit(pending)) {
                            store.submitAnswers(pending)
                        }
                    }
                    HudButton(title: "Answer in terminal") {
                        store.respond(pending.id, ["decision": "terminal"]); store.open(session)
                    }
                }
            } else if pending.kind == "permission" {
                Text("Claude wants to use \(pending.tool_name ?? "a tool")")
                    .font(.system(size: 12)).foregroundColor(.hudText)
                if let s = pending.summary, !s.isEmpty {
                    // The whole request, scrollable — never a clipped preview of what you approve.
                    ScrollView(.vertical) {
                        Text(verbatim: s).font(.system(size: 10.5, design: .monospaced))
                            .foregroundColor(.hudText.opacity(0.9))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(7)
                    }
                    .frame(maxHeight: 220)
                    .fixedSize(horizontal: false, vertical: true)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.hudInset))
                }
                if pending.complete == false {
                    Text("Too long to show in full here — review it in the terminal.")
                        .font(.system(size: 10.5)).foregroundColor(.hudAmber)
                }
                HStack(spacing: 6) {
                    if pending.complete != false {
                        HudButton(title: "Allow", primary: true) { store.respond(pending.id, ["decision": "allow"]) }
                    }
                    HudButton(title: "Deny") { store.respond(pending.id, ["decision": "deny"]) }
                    HudButton(title: "Terminal") {
                        store.respond(pending.id, ["decision": "terminal"]); store.open(session)
                    }
                }
            } else {
                Text(session.detail).font(.system(size: 12)).foregroundColor(.hudText)
            }
        }
    }

    func question(_ q: HudQuestion, single: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                if let h = q.header, !h.isEmpty {
                    Text(h.uppercased()).font(.system(size: 9, weight: .bold))
                        .foregroundColor(.hudOrange)
                        .padding(.horizontal, 5).padding(.vertical, 1.5)
                        .background(Capsule().fill(Color.hudOrange.opacity(0.15)))
                }
                if q.multiSelect == true {
                    Text("pick any").font(.system(size: 9.5)).foregroundColor(.hudDim)
                }
            }
            Text(q.question).font(.system(size: 12, weight: .medium)).foregroundColor(.hudText)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(q.options, id: \.self) { o in
                OptionChip(option: o, selected: store.picks[pending.id]?[q.question]?.contains(o.label) ?? false) {
                    typingOther.remove(q.question)
                    store.toggle(pending.id, question: q, label: o.label)
                    // A single single-select question answers on one click.
                    if single && q.multiSelect != true { store.submitAnswers(pending) }
                }
            }
            if typingOther.contains(q.question) {
                InputField(placeholder: "Your own answer…",
                           text: Binding(get: { store.other[pending.id]?[q.question] ?? "" },
                                         set: { store.setOther(pending.id, question: q, text: $0) }),
                           onSubmit: { if store.canSubmit(pending) { store.submitAnswers(pending) } },
                           onCancel: { typingOther.remove(q.question); store.releaseKeyboard() })
            } else {
                OptionChip(option: HudOption(label: "Other…", description: "Type your own answer"), selected: false) {
                    typingOther.insert(q.question)
                    store.picks[pending.id]?[q.question] = nil
                }
            }
        }
    }
}

// MARK: - Session details

struct StepRow: View {
    let step: Step

    var icon: String {
        switch step.kind {
        case "read": return "doc.text"
        case "edit": return "pencil"
        case "run": return "terminal"
        case "search": return "magnifyingglass"
        case "web": return "globe"
        case "agent": return "person.2"
        case "skill": return "sparkles"
        case "task": return "checklist"
        case "mcp": return "puzzlepiece.extension"
        default: return "wrench.and.screwdriver"
        }
    }

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: icon).font(.system(size: 9.5)).foregroundColor(.hudDim).frame(width: 13)
            Text(step.label).font(.system(size: 10.5))
                .foregroundColor(step.state == "failed" || step.state == "denied" ? .hudRed : .hudText.opacity(0.85))
                .lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            switch step.state {
            case "running": Spinner(size: 9)
            case "failed": Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundColor(.hudRed)
            case "denied": Text("denied").font(.system(size: 9.5)).foregroundColor(.hudRed)
            default:
                if let d = step.dur, d >= 1 {
                    Text(duration(d)).font(.system(size: 9.5, design: .monospaced)).foregroundColor(.hudDim)
                } else {
                    Image(systemName: "checkmark").font(.system(size: 8.5, weight: .bold)).foregroundColor(.hudGreen.opacity(0.8))
                }
            }
        }
    }
}

struct TaskBar: View {
    let done: Int
    let total: Int
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.08))
                Capsule().fill(Color.hudOrange).frame(width: g.size.width * CGFloat(done) / CGFloat(max(total, 1)))
            }
        }
        .frame(height: 3)
    }
}

struct SectionLabel: View {
    let text: String
    var trailing: String? = nil
    var body: some View {
        HStack {
            Text(text).font(.system(size: 8.5, weight: .bold)).foregroundColor(.hudDim)
            Spacer()
            if let trailing { Text(trailing).font(.system(size: 9, design: .monospaced)).foregroundColor(.hudDim) }
        }
    }
}

struct SessionRow: View {
    @EnvironmentObject var store: Store
    let s: SessionVM
    @State private var hover = false
    @State private var draft = ""

    var isOpen: Bool { store.expanded.contains(s.id) }

    var timeLabel: String {
        switch s.status {
        case .working, .shell, .needsAnswer:
            if let start = s.turnStart, s.turnEnd == nil { return duration(Date().timeIntervalSince(start)) }
            return ago(s.since)
        default:
            return ago(s.turnEnd ?? s.since)
        }
    }

    var subtitle: String {
        var parts = [s.folder]
        if s.status == .done, let a = s.turnStart, let b = s.turnEnd, b > a {
            parts.append("Done in \(duration(b.timeIntervalSince(a)))")
        } else if s.status != .needsAnswer {
            parts.append(s.status.label)
        }
        if s.backgroundShell { parts.append("shell running") }
        if !s.tasks.isEmpty && s.tasksDone < s.tasks.count { parts.append("\(s.tasksDone)/\(s.tasks.count)") }
        parts.append(s.detail)
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if isOpen { details }
        }
        .background(RoundedRectangle(cornerRadius: 9).fill(hover ? Color.hudRowHover : Color.hudRow))
        .overlay(RoundedRectangle(cornerRadius: 9)
            .stroke(s.status == .needsAnswer ? Color.hudAmber.opacity(0.55) : Color.clear, lineWidth: 1))
        .onHover { hover = $0 }
    }

    var header: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 9) {
                Indicator(status: s.status)
                VStack(alignment: .leading, spacing: 1.5) {
                    Text(s.title).font(.system(size: 12, weight: .semibold)).foregroundColor(.hudText).lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: 10.5))
                        .foregroundColor(s.status == .needsAnswer ? .hudAmber : .hudDim)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Text(timeLabel).font(.system(size: 10, design: .monospaced))
                    .foregroundColor(s.status == .working ? .hudOrange.opacity(0.9) : .hudDim)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .bold)).foregroundColor(.hudDim)
                    .rotationEffect(.degrees(isOpen ? 90 : 0))
            }
            if !s.tasks.isEmpty && s.tasksDone < s.tasks.count {
                TaskBar(done: s.tasksDone, total: s.tasks.count).padding(.leading, 25)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.15)) {
                if isOpen { store.expanded.remove(s.id) } else { store.expanded.insert(s.id) }
            }
        }
    }

    /// Same sections, same order, for every session.
    var details: some View {
        VStack(alignment: .leading, spacing: 10) {
            you
            now
            if !s.tasks.isEmpty { tasks }
            activity
            if !s.files.isEmpty { files }
            if store.composing == s.id { composer }
            if let f = store.flash[s.id] {
                Text(f.text).font(.system(size: 10.5)).foregroundColor(f.ok ? .hudGreen : .hudAmber)
                    .fixedSize(horizontal: false, vertical: true)
            }
            actions
        }
        .padding(.horizontal, 10).padding(.bottom, 10)
    }

    var you: some View {
        VStack(alignment: .leading, spacing: 3) {
            SectionLabel(text: "YOU")
            if let p = s.lastPrompt {
                Text(p).font(.system(size: 11)).foregroundColor(.hudText.opacity(0.9))
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("No prompt yet").font(.system(size: 11)).foregroundColor(.hudDim)
            }
            if let t = s.trigger {
                Label(t, systemImage: "arrow.triangle.2.circlepath")
                    .font(.system(size: 10)).foregroundColor(.hudDim)
            }
        }
    }

    @ViewBuilder var now: some View {
        switch s.status {
        case .needsAnswer:
            VStack(alignment: .leading, spacing: 4) {
                SectionLabel(text: "NEEDS YOU")
                if let p = s.pending { PendingView(session: s, pending: p) } else {
                    Text(s.detail).font(.system(size: 11)).foregroundColor(.hudText)
                }
            }
        case .working, .shell:
            VStack(alignment: .leading, spacing: 3) {
                SectionLabel(text: "NOW")
                HStack(spacing: 7) {
                    Spinner(size: 9)
                    Text(s.detail).font(.system(size: 11)).foregroundColor(.hudText.opacity(0.9)).lineLimit(2)
                }
            }
            // What you'd be replying to.
            if let m = s.lastMessage, !m.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    SectionLabel(text: "CLAUDE'S LAST REPLY")
                    lastReply(m, lines: store.composing == s.id ? 7 : 3)
                }
            }
        case .done, .idle:
            VStack(alignment: .leading, spacing: 3) {
                SectionLabel(text: "RESULT")
                if let m = s.lastMessage, !m.isEmpty {
                    lastReply(m, lines: 7)
                } else {
                    Text("Waiting for a prompt").font(.system(size: 11)).foregroundColor(.hudDim)
                }
            }
        }
    }

    /// Claude's reply, formatted; the first `lines` lines with "Show more".
    /// A question at the end — what you'd reply to — is pulled out on top.
    @ViewBuilder func lastReply(_ m: String, lines: Int) -> some View {
        if let q = closingQuestion(m) {
            HStack(alignment: .top, spacing: 7) {
                Image(systemName: "questionmark.bubble.fill").font(.system(size: 11)).foregroundColor(.hudOrange)
                Text(markdown(q)).font(.system(size: 11.5, weight: .medium)).foregroundColor(.hudText)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.hudOrange.opacity(0.10)))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.hudOrange.opacity(0.35), lineWidth: 1))
        }
        let full = store.showFull.contains(s.id)
        let long = m.count > lines * 60 || m.filter { $0 == "\n" }.count >= lines
        Text(replyText(m)).font(.system(size: 11)).foregroundColor(.hudText.opacity(0.9))
            .textSelection(.enabled)
            .lineLimit(full ? nil : lines)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        if long {
            Button(full ? "Show less" : "Show more") {
                if full { store.showFull.remove(s.id) } else { store.showFull.insert(s.id) }
            }
            .buttonStyle(.plain).font(.system(size: 10, weight: .semibold)).foregroundColor(.hudOrange)
        }
    }

    var tasks: some View {
        VStack(alignment: .leading, spacing: 4) {
            SectionLabel(text: "TASKS", trailing: "\(s.tasksDone)/\(s.tasks.count)")
            ForEach(s.tasks.prefix(10), id: \.self) { t in
                HStack(spacing: 7) {
                    Group {
                        switch t.status {
                        case "completed": Image(systemName: "checkmark.circle.fill").foregroundColor(.hudGreen)
                        case "in_progress": Image(systemName: "circle.dotted").foregroundColor(.hudOrange)
                        default: Image(systemName: "circle").foregroundColor(.hudDim)
                        }
                    }
                    .font(.system(size: 10)).frame(width: 13)
                    Text(t.status == "in_progress" ? (t.active ?? t.subject) : t.subject)
                        .font(.system(size: 10.5))
                        .foregroundColor(t.status == "completed" ? .hudDim : .hudText.opacity(0.9))
                        .strikethrough(t.status == "completed", color: .hudDim)
                        .lineLimit(1)
                }
            }
            if s.tasks.count > 10 {
                Text("+ \(s.tasks.count - 10) more").font(.system(size: 9.5)).foregroundColor(.hudDim)
            }
        }
    }

    var activity: some View {
        VStack(alignment: .leading, spacing: 4) {
            SectionLabel(text: "ACTIVITY", trailing: s.activity.count > 5 ? "last 5 of \(s.activity.count)" : nil)
            if s.activity.isEmpty {
                Text("No steps yet this turn").font(.system(size: 10.5)).foregroundColor(.hudDim)
            } else {
                ForEach(Array(s.activity.suffix(5).enumerated()), id: \.offset) { _, step in StepRow(step: step) }
            }
        }
    }

    var files: some View {
        VStack(alignment: .leading, spacing: 3) {
            Button {
                if store.showFiles.contains(s.id) { store.showFiles.remove(s.id) } else { store.showFiles.insert(s.id) }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "doc.on.doc").font(.system(size: 9.5))
                    Text("\(s.files.count) file\(s.files.count == 1 ? "" : "s") changed").font(.system(size: 10.5))
                    Image(systemName: store.showFiles.contains(s.id) ? "chevron.up" : "chevron.down").font(.system(size: 8))
                }
                .foregroundColor(.hudDim)
            }
            .buttonStyle(.plain)
            if store.showFiles.contains(s.id) {
                ForEach(s.files, id: \.self) { f in
                    Text(f.hasPrefix(s.cwd + "/") ? String(f.dropFirst(s.cwd.count + 1)) : f.replacingOccurrences(of: home.path, with: "~"))
                        .font(.system(size: 10, design: .monospaced)).foregroundColor(.hudText.opacity(0.8))
                        .lineLimit(1).truncationMode(.head)
                }
            }
        }
    }

    var composer: some View {
        VStack(alignment: .leading, spacing: 5) {
            InputField(placeholder: s.status == .working ? "Message (queued until Claude is ready)…" : "Reply to Claude…",
                       text: $draft,
                       onSubmit: { store.reply(s, draft); draft = "" },
                       onCancel: { store.composing = nil; store.releaseKeyboard() })
            HStack(spacing: 6) {
                HudButton(title: "Send", primary: true, enabled: !draft.trimmingCharacters(in: .whitespaces).isEmpty) {
                    store.reply(s, draft); draft = ""
                }
                HudButton(title: "Cancel") { store.composing = nil; store.releaseKeyboard() }
                Spacer()
                Text("↩ send · esc cancel").font(.system(size: 9)).foregroundColor(.hudDim)
            }
        }
    }

    var actions: some View {
        let terminalOK = store.supportsTerminalCommands(s)
        return HStack(spacing: 6) {
            if s.canReply && store.composing != s.id {
                HudButton(title: "Reply", icon: "arrowshape.turn.up.left", enabled: terminalOK) {
                    store.composing = s.id
                }
                .help(terminalOK ? "Type a message into this session" : "Replying needs VS Code or Cursor with the companion extension")
            }
            if s.canStop {
                HudButton(title: "Stop", icon: "stop.fill", enabled: terminalOK) { store.stop(s) }
                    .help("Interrupt Claude (like pressing Esc)")
            }
            HudButton(title: store.host(for: s.pid)?.name ?? "Terminal", icon: "arrow.up.forward.app") { store.open(s) }
                .help("Open the terminal running this session")
            Spacer()
        }
    }
}

struct HudView: View {
    @EnvironmentObject var store: Store

    var counts: (working: Int, needs: Int, done: Int) {
        (store.sessions.filter { $0.status == .working || $0.status == .shell }.count,
         store.sessions.filter { $0.status == .needsAnswer }.count,
         store.sessions.filter { $0.status == .done }.count)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            if !store.collapsed {
                if store.sessions.isEmpty {
                    Text("No Claude sessions running")
                        .font(.system(size: 11)).foregroundColor(.hudDim)
                        .frame(maxWidth: .infinity).padding(.vertical, 14)
                } else {
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(spacing: 6) {
                            ForEach(store.sessions) { SessionRow(s: $0) }
                        }
                    }
                    .frame(maxHeight: 620)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(10)
        .frame(width: panelWidth)
        .background(DragHandle())
        .background(
            RoundedRectangle(cornerRadius: 14).fill(Color.hudBg)
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.hudOrange.opacity(0.35), lineWidth: 1)))
        .environment(\.colorScheme, .dark)
    }

    var header: some View {
        let c = counts
        return HStack(spacing: 8) {
            Image(systemName: "asterisk").font(.system(size: 12, weight: .heavy)).foregroundColor(.hudOrange)
            Text("SWITCHBOARD").font(.system(size: 11, weight: .heavy)).tracking(1.5).foregroundColor(.hudText)
            Spacer()
            if c.needs > 0 { pill("\(c.needs) waiting", .hudAmber) }
            if c.working > 0 { pill("\(c.working) working", .hudOrange) }
            if c.done > 0 { pill("\(c.done) done", .hudGreen) }
            Button { store.showMenu?() } label: {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 10.5)).foregroundColor(.hudDim)
                    .frame(width: 18, height: 18).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Settings")
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { store.collapsed.toggle() }
            } label: {
                Image(systemName: store.collapsed ? "chevron.down" : "chevron.up")
                    .font(.system(size: 10, weight: .bold)).foregroundColor(.hudDim)
                    .frame(width: 18, height: 18).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 4).padding(.vertical, 4)
        .background(DragHandle())
        .help("Drag to move")
    }

    func pill(_ t: String, _ c: Color) -> some View {
        Text(t).font(.system(size: 9.5, weight: .bold)).foregroundColor(c)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Capsule().fill(c.opacity(0.14)))
    }
}

// MARK: - Window

/// Takes the keyboard only while you are typing in one of its text fields —
/// otherwise clicks work but whatever you are typing in elsewhere keeps focus.
final class HudPanel: NSPanel {
    var allowsKey = false
    override var canBecomeKey: Bool { allowsKey }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, UNUserNotificationCenterDelegate {
    var panel: HudPanel!
    var statusItem: NSStatusItem!
    let store = Store()
    var topLeft: NSPoint?
    var badge: AnyCancellable?

    // Window settings (✳︎ menu → Window), remembered between launches.
    var allDesktops: Bool {
        get { UserDefaults.standard.object(forKey: "allDesktops") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "allDesktops") }
    }
    var followMouse: Bool {
        get { UserDefaults.standard.bool(forKey: "followMouse") }
        set { UserDefaults.standard.set(newValue, forKey: "followMouse") }
    }
    private var followTimer: Timer?
    private var candidate: (frame: NSRect, since: Date)?

    func applicationDidFinishLaunching(_ note: Notification) {
        NSApp.setActivationPolicy(.accessory)

        let host = NSHostingController(rootView: HudView().environmentObject(store))
        host.sizingOptions = [.preferredContentSize]

        panel = HudPanel(contentRect: NSRect(x: 0, y: 0, width: panelWidth, height: 120),
                         styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
                         backing: .buffered, defer: false)
        panel.contentViewController = host
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.delegate = self
        applyDesktops(reshow: false)
        applyFollow()

        if let screen = NSScreen.main?.visibleFrame {
            topLeft = NSPoint(x: screen.maxX - panelWidth - 16, y: screen.maxY - 12)
        }
        if let s = UserDefaults.standard.string(forKey: "topLeft") {
            let p = NSPointFromString(s)
            if NSScreen.screens.contains(where: { $0.frame.contains(p) }) { topLeft = p }
        }
        pinTop()
        panel.orderFrontRegardless()

        store.wantsKeyboard = { [weak self] want in self?.keyboard(want) }
        store.showMenu = { [weak self] in
            guard let self else { return }
            self.buildMenu().popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        }

        // The panel is always on top already, so a waiting session only expands
        // and pulses in place — it never pulls itself forward. If you hid the
        // window, it stays hidden and the menu-bar icon shows the count.
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "✳︎"
        badge = store.$sessions.sink { [weak self] sessions in
            let waiting = sessions.filter { $0.status == .needsAnswer }.count
            self?.statusItem.button?.title = waiting > 0 ? "✳︎ \(waiting)" : "✳︎"
        }
        statusItem.menu = buildMenu()

        // A display was plugged in or out: refresh the menu, and rescue the
        // window if the display it was on is gone.
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.statusItem.menu = self.buildMenu()
                if let tl = self.topLeft, !NSScreen.screens.contains(where: { $0.frame.contains(tl) }) {
                    self.resetPosition()
                }
            }
        }

        let center = UNUserNotificationCenter.current()
        center.delegate = self
        if store.notify { center.requestAuthorization(options: [.alert]) { _, _ in } }
    }

    func buildMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(withTitle: "Show / Hide", action: #selector(toggleWindow), keyEquivalent: "h")
        menu.addItem(.separator())
        let n = NSMenuItem(title: "Notifications", action: #selector(toggleNotify), keyEquivalent: "")
        n.state = store.notify ? .on : .off
        menu.addItem(n)
        let s = NSMenuItem(title: "Sounds", action: #selector(toggleSound), keyEquivalent: "")
        s.state = store.sound ? .on : .off
        menu.addItem(s)
        let bg = NSMenuItem(title: "Show background sessions", action: #selector(toggleBackground), keyEquivalent: "")
        bg.state = store.showBackground ? .on : .off
        menu.addItem(bg)
        menu.addItem(.separator())
        let window = NSMenuItem(title: "Window", action: nil, keyEquivalent: "")
        window.submenu = windowMenu()
        menu.addItem(window)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Switchboard", action: #selector(quit), keyEquivalent: "q")
        return menu
    }

    func windowMenu() -> NSMenu {
        let m = NSMenu()
        func item(_ title: String, _ on: Bool, _ action: Selector, enabled: Bool = true) {
            let i = NSMenuItem(title: title, action: enabled ? action : nil, keyEquivalent: "")
            i.state = on ? .on : .off
            m.addItem(i)
        }
        m.addItem(.sectionHeader(title: "Desktops"))
        item("On all desktops", allDesktops, #selector(setAllDesktops))
        item("On this desktop only", !allDesktops, #selector(setOneDesktop))
        m.addItem(.sectionHeader(title: "Displays"))
        let several = NSScreen.screens.count > 1
        item("Stay where I put it", !followMouse, #selector(setStay))
        item(several ? "Follow the mouse to other displays" : "Follow the mouse (needs a 2nd display)",
             followMouse, #selector(setFollow), enabled: several || followMouse)
        m.addItem(.separator())
        m.addItem(withTitle: "Reset position", action: #selector(resetPosition), keyEquivalent: "")
        return m
    }

    /// All desktops: visible on every Space and over full-screen apps.
    /// One desktop: stays on the Space it is shown on (Show / Hide brings it to the current one).
    func applyDesktops(reshow: Bool = true) {
        panel.collectionBehavior = allDesktops
            ? [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            : [.fullScreenAuxiliary]
        if reshow && panel.isVisible {
            panel.orderOut(nil)
            panel.orderFrontRegardless() // re-attach to the desktop you are on now
        }
    }

    func applyFollow() {
        followTimer?.invalidate()
        followTimer = nil
        candidate = nil
        guard followMouse else { return }
        followTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.followTick() }
        }
    }

    /// Move to the display the mouse has rested on for a moment, keeping the
    /// same distance from that display's top-right corner.
    func followTick() {
        guard panel.isVisible, NSScreen.screens.count > 1, NSEvent.pressedMouseButtons == 0,
              let tl = topLeft else { return }
        let mouse = NSEvent.mouseLocation
        guard let target = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }),
              let current = NSScreen.screens.first(where: { $0.frame.contains(tl) })
                ?? NSScreen.screens.first(where: { $0.frame.intersects(panel.frame) })
        else { return }
        if target.frame == current.frame { candidate = nil; return }
        if candidate?.frame != target.frame { candidate = (target.frame, Date()); return }
        guard let c = candidate, Date().timeIntervalSince(c.since) > 0.8 else { return }
        candidate = nil
        let from = current.visibleFrame, to = target.visibleFrame
        let x = min(max(to.maxX - (from.maxX - tl.x), to.minX), to.maxX - panelWidth)
        let y = min(max(to.maxY - (from.maxY - tl.y), to.minY + 120), to.maxY)
        topLeft = NSPoint(x: x, y: y)
        pinTop()
    }

    @objc func setAllDesktops() { allDesktops = true; applyDesktops(); statusItem.menu = buildMenu() }
    @objc func setOneDesktop() { allDesktops = false; applyDesktops(); statusItem.menu = buildMenu() }
    @objc func setStay() { followMouse = false; applyFollow(); statusItem.menu = buildMenu() }
    @objc func setFollow() { followMouse = true; applyFollow(); statusItem.menu = buildMenu() }

    @objc func resetPosition() {
        guard let screen = (NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
                            ?? NSScreen.main)?.visibleFrame else { return }
        topLeft = NSPoint(x: screen.maxX - panelWidth - 16, y: screen.maxY - 12)
        pinTop()
        panel.orderFrontRegardless()
    }

    /// Take the keyboard while a text field is in use; give it back afterwards.
    func keyboard(_ want: Bool) {
        if want {
            panel.allowsKey = true
            panel.makeKey()
        } else if panel.allowsKey {
            panel.allowsKey = false
            // We never activated our app, so the app you were in is still frontmost:
            // re-activating it hands its window the keyboard back.
            NSWorkspace.shared.frontmostApplication?.activate()
        }
    }

    func windowDidResignKey(_ note: Notification) {
        // You clicked somewhere else: stop holding on to the keyboard.
        panel.allowsKey = false
    }

    func pinTop() {
        guard let tl = topLeft else { return }
        let size = panel.frame.size
        panel.setFrameOrigin(NSPoint(x: tl.x, y: tl.y - size.height))
    }

    // Keep the top edge fixed while the content grows and shrinks.
    func windowDidResize(_ note: Notification) { pinTop() }

    func windowDidMove(_ note: Notification) {
        let f = panel.frame
        topLeft = NSPoint(x: f.minX, y: f.maxY)
        UserDefaults.standard.set(NSStringFromPoint(topLeft!), forKey: "topLeft")
    }

    @objc func toggleWindow() {
        if panel.isVisible { panel.orderOut(nil) } else { panel.orderFrontRegardless() }
    }

    @objc func toggleNotify(_ sender: NSMenuItem) {
        store.notify.toggle()
        UserDefaults.standard.set(store.notify, forKey: "notify")
        sender.state = store.notify ? .on : .off
        if store.notify { UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in } }
    }

    @objc func toggleSound(_ sender: NSMenuItem) {
        store.sound.toggle()
        UserDefaults.standard.set(store.sound, forKey: "sound")
        sender.state = store.sound ? .on : .off
    }

    @objc func toggleBackground(_ sender: NSMenuItem) {
        store.showBackground.toggle()
        sender.state = store.showBackground ? .on : .off
        store.refresh()
    }

    @objc func quit() {
        try? FileManager.default.removeItem(at: heartbeatFile)
        NSApp.terminate(nil)
    }

    func applicationWillTerminate(_ note: Notification) {
        try? FileManager.default.removeItem(at: heartbeatFile)
    }

    // Clicking a notification opens that session's terminal.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let sid = response.notification.request.content.userInfo["sid"] as? String
        Task { @MainActor in
            if let sid { self.store.openSession(id: sid) }
            completionHandler()
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner])
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
