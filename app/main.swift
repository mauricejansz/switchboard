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
// SWITCHBOARD_HOME points the app at another state folder (layout checks with made-up sessions).
let hudDir = ProcessInfo.processInfo.environment["SWITCHBOARD_HOME"].map { URL(fileURLWithPath: $0) }
    ?? home.appendingPathComponent(".claude/switchboard")
let hudSessionsDir = hudDir.appendingPathComponent("sessions")
let responsesDir = hudDir.appendingPathComponent("responses")
let commandsDir = hudDir.appendingPathComponent("commands")
let acksDir = hudDir.appendingPathComponent("acks")
let extensionsDir = hudDir.appendingPathComponent("extensions")
let heartbeatFile = hudDir.appendingPathComponent("app.alive")

/// List (one column of sessions) or Board (one column per status). Each view
/// remembers the size you dragged the window to.
enum ViewMode: String {
    case list, board

    var defaultSize: NSSize { self == .list ? NSSize(width: 400, height: 560) : NSSize(width: 1100, height: 640) }
    var minSize: NSSize { self == .list ? NSSize(width: 320, height: 200) : NSSize(width: 640, height: 320) }

    static var saved: ViewMode { ViewMode(rawValue: UserDefaults.standard.string(forKey: "view") ?? "") ?? .list }

    var savedSize: NSSize {
        guard let s = UserDefaults.standard.string(forKey: "size.\(rawValue)") else { return defaultSize }
        let size = NSSizeFromString(s)
        return NSSize(width: max(size.width, minSize.width), height: max(size.height, minSize.height))
    }

    func save(_ size: NSSize) { UserDefaults.standard.set(NSStringFromSize(size), forKey: "size.\(rawValue)") }
}

/// Height of the window when the sessions are hidden: just the header.
let collapsedHeight: CGFloat = 50

// MARK: - Theme

extension Color {
    static let hudBg = Color(red: 0.06, green: 0.06, blue: 0.07)
    static let hudRow = Color(red: 0.115, green: 0.115, blue: 0.125)
    static let hudRowHover = Color(red: 0.145, green: 0.145, blue: 0.155)
    static let hudInset = Color.black.opacity(0.35)
    static let hudBorder = Color.white.opacity(0.07)
    // Accent (spinner, header, primary buttons) — amber, picked in the first demo.
    static let hudOrange = Color(red: 1.0, green: 0.68, blue: 0.16)
    // "Needs your answer" — coral, so it stands out against the amber accent.
    static let hudAmber = Color(red: 1.0, green: 0.40, blue: 0.32)
    static let hudGreen = Color(red: 0.35, green: 0.85, blue: 0.45)
    static let hudRed = Color(red: 1.0, green: 0.35, blue: 0.35)
    static let hudText = Color(white: 0.93)
    // Body copy inside cards (prompts, replies, steps).
    static let hudSecondary = Color(white: 0.80)
    // Metadata and labels: ~6.5:1 on a card, so small text stays readable.
    static let hudDim = Color(white: 0.63)
    static let hudLink = Color(red: 0.56, green: 0.77, blue: 1.0)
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
    let waitingFor: String?   // set by Claude Code while a prompt is open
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
    let since: Double?        // when the prompt appeared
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

    var color: Color {
        switch self {
        case .needsAnswer: return .hudAmber
        case .working, .shell: return .hudOrange
        case .done: return .hudGreen
        case .idle: return .hudDim
        }
    }
}

/// What the inline confirm in a session card is asking about.
enum CloseKind { case end, terminal }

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
    @Published var mode = ViewMode.saved
    @Published var showBackground = false
    /// Answers chosen per pending id, per question text (multi-select keeps several).
    /// Prompts answered from here, until Claude moves on.
    @Published var sent: Set<String> = []
    /// Free-text "Other" answers per pending id, per question text.
    @Published var other: [String: [String: String]] = [:]
    /// Short feedback per session after a reply / stop ("Sent", errors).
    @Published var flash: [String: (text: String, ok: Bool)] = [:]
    @Published var composing: String?          // session id whose reply box is open
    /// Expanded "show more" parts, keyed "<session id>/<part>".
    @Published var disclosed: Set<String> = []
    /// Sessions showing the "End this session?" / "Close this terminal?" confirm.
    @Published var confirming: [String: CloseKind] = [:]

    var notify = UserDefaults.standard.object(forKey: "notify") as? Bool ?? true
    var sound = UserDefaults.standard.object(forKey: "sound") as? Bool ?? true
    /// Asks the window to take (true) or give back (false) the keyboard.
    var wantsKeyboard: ((Bool) -> Void)?
    /// Opens the settings menu (same as the ✳︎ menu-bar icon).
    var showMenu: (() -> Void)?
    /// Switches between List and Board (the window resizes to that view's size).
    var setMode: ((ViewMode) -> Void)?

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
        Store.startHeartbeat()
        refresh()
        // .common: keep refreshing while you scroll, drag the window or have a menu open.
        let t = Timer(timeInterval: 0.7, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// The hooks only hold a prompt while this file is fresh. It is written from a
    /// background queue, so a busy or tracking main thread (scrolling, dragging, an
    /// open menu) can never make a waiting question fall through to the terminal.
    private static var heartbeat: DispatchSourceTimer?
    private static func startHeartbeat() {
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "switchboard.heartbeat"))
        t.schedule(deadline: .now(), repeating: 0.7)
        t.setEventHandler {
            try? "\(Date().timeIntervalSince1970)".write(to: heartbeatFile, atomically: true, encoding: .utf8)
        }
        t.resume()
        heartbeat = t
    }

    func refresh() {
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

        // A prompt dismissed in the terminal (Esc) leaves no hook event behind; Claude
        // Code going idle after it appeared, with no prompt open, means it's gone.
        let gone = h?.pending.map { p in
            p.kind != "terminal" && r.waitingFor == nil && r.status == "idle" && regTime > (p.since ?? 0) + 1
        } ?? false
        if !gone, let p = h?.pending, p.kind != "terminal" || h?.state == "needs_input" {
            status = .needsAnswer
            detail = p.kind == "question" ? (p.questions?.first?.question ?? "Question")
                : p.kind == "permission" ? "Allow \(p.tool_name ?? "tool")?"
                : (h?.message ?? "Answer in the terminal")
        } else if !gone, h?.state == "needs_input" {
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
            lastMessage: h?.last_message, pending: gone ? nil : h?.pending,
            termProgram: h?.term_program,
            since: Date(timeIntervalSince1970: max(regTime, hudTime)),
            turnStart: h?.turn_started_at.map { Date(timeIntervalSince1970: $0) },
            turnEnd: h?.turn_ended_at.map { Date(timeIntervalSince1970: $0) },
            activity: activity, files: h?.files ?? [], tasks: tasks, backgroundShell: backgroundShell)
    }

    // MARK: Answers

    /// Questions and permission prompts stay in the terminal; Switchboard answers them
    /// by pressing the same keys there. That works for one question picked from a list
    /// (or typed as "Other") and for Allow / Deny — anything else is answered in the terminal.
    func canAnswerHere(_ s: SessionVM, _ p: HudPending) -> Bool {
        guard supportsTerminalCommands(s) else { return false }
        if p.kind == "permission" { return true }
        guard p.kind == "question", let qs = p.questions, qs.count == 1 else { return false }
        return qs[0].multiSelect != true
    }

    func pick(_ s: SessionVM, _ p: HudPending, _ q: HudQuestion, index: Int) {
        answer(s, p, ["kind": "question", "index": index, "optionCount": q.options.count],
               label: q.options[index].label)
    }

    func pickOther(_ s: SessionVM, _ p: HudPending, _ q: HudQuestion) {
        let text = (other[p.id]?[q.question] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        answer(s, p, ["kind": "question", "text": text, "optionCount": q.options.count], label: text)
    }

    func permit(_ s: SessionVM, _ p: HudPending, allow: Bool) {
        answer(s, p, ["kind": "permission", "allow": allow], label: allow ? "Allowed" : "Denied")
    }

    private func answer(_ s: SessionVM, _ p: HudPending, _ payload: [String: Any], label: String) {
        guard !sent.contains(p.id) else { return }
        sent.insert(p.id)
        releaseKeyboard()
        command(s, "answer", extra: ["answer": payload]) { [weak self] ok, error in
            guard let self else { return }
            if !ok { self.sent.remove(p.id) }
            let why = error?.contains("no prompt is open") == true
                ? "That prompt isn't open in the terminal any more." : (error ?? self.unreachable(s))
            self.show(s.id, ok ? label : why, ok)
        }
    }

    func setOther(_ pendingId: String, question: HudQuestion, text: String) {
        var forPending = other[pendingId] ?? [:]
        forPending[question.question] = text
        other[pendingId] = forPending
    }

    // MARK: Keyboard (only while you type in the window)

    func takeKeyboard() { wantsKeyboard?(true) }

    func releaseKeyboard() { wantsKeyboard?(false) }

    // MARK: Commands to the session's terminal (via the companion extension)

    /// Sends focus / reply / interrupt to the VS Code or Cursor window running the session.
    func command(_ s: SessionVM, _ action: String, text: String? = nil, extra: [String: Any] = [:],
                 done: ((Bool, String?) -> Void)? = nil) {
        let id = UUID().uuidString
        var payload: [String: Any] = ["id": id, "ts": Date().timeIntervalSince1970,
                                      "pid": Int(s.pid), "action": action]
        if let text { payload["text"] = text }
        payload.merge(extra) { a, _ in a }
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
                    done?(j["ok"] as? Bool ?? false, j["error"] as? String)
                } else if Date().timeIntervalSince(started) > 2 {
                    t.invalidate()
                    try? FileManager.default.removeItem(at: commandsDir.appendingPathComponent("\(id).json"))
                    done?(false, nil)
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
        command(s, "reply", text: text) { [weak self] ok, _ in
            guard let self else { return }
            self.show(s.id, ok ? "Sent" : self.unreachable(s), ok)
        }
    }

    func stop(_ s: SessionVM) {
        command(s, "interrupt") { [weak self] ok, _ in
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
                // "Visual Studio Code" is a wide button label; everyone calls it VS Code.
                let name = bundleURL.deletingPathExtension().lastPathComponent
                    .replacingOccurrences(of: "Visual Studio Code", with: "VS Code")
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

    // MARK: End Claude / Close terminal

    func confirm(_ s: SessionVM, _ kind: CloseKind) {
        confirming[s.id] = kind
        expanded.insert(s.id)
    }

    /// VS Code and Cursor close the tab through the extension; iTerm and Terminal
    /// through AppleScript. Other terminals: End only.
    func canCloseTerminal(_ s: SessionVM) -> Bool {
        guard let h = host(for: s.pid) else { return false }
        return h.isVSCodeFamily || h.isITerm || h.isAppleTerminal
    }

    /// Still the same Claude process? Its pid must belong to this session in Claude
    /// Code's own list — never signal a pid that has since been reused.
    func stillRunning(_ s: SessionVM) -> Bool {
        guard kill(s.pid, 0) == 0 else { return false }
        let dec = JSONDecoder()
        for url in (try? FileManager.default.contentsOfDirectory(at: registryDir, includingPropertiesForKeys: nil)) ?? []
        where url.pathExtension == "json" {
            if let d = try? Data(contentsOf: url), let r = try? dec.decode(RegistryEntry.self, from: d),
               r.pid == s.pid, r.sessionId == s.id { return true }
        }
        return false
    }

    /// Ends Claude the way a terminal closing would: SIGTERM. Claude Code restores
    /// the terminal and exits within about a second; `claude --resume` picks it up again.
    func end(_ s: SessionVM, then: (() -> Void)? = nil) {
        confirming[s.id] = nil
        guard stillRunning(s) else { show(s.id, "This session has already ended.", false); return }
        kill(s.pid, SIGTERM)
        let started = Date()
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { t in
            Task { @MainActor in
                if kill(s.pid, 0) != 0 {
                    t.invalidate()
                    self.refresh()
                    then?()
                } else if Date().timeIntervalSince(started) > 4 {
                    t.invalidate()
                    self.show(s.id, "Claude didn't stop. End it in the terminal.", false)
                }
            }
        }
    }

    func closeTerminal(_ s: SessionVM) {
        confirming[s.id] = nil
        guard let h = host(for: s.pid) else { return }
        if h.isVSCodeFamily {
            command(s, "close") { [weak self] ok, error in
                guard let self, !ok else { return }
                self.show(s.id, error?.contains("unknown action") == true
                          ? "\(h.name) is running an older Switchboard extension. Run ./setup.sh, then \"Developer: Restart Extension Host\" in \(h.name)."
                          : (error ?? self.unreachable(s)), false)
            }
            return
        }
        // iTerm / Terminal: find the tab by its tty, end Claude first, then close it.
        guard let tty = ttyPath(s.pid) else { show(s.id, "Couldn't find this session's terminal tab.", false); return }
        end(s) { [weak self] in
            let script = h.isITerm ? """
                on run argv
                  tell application id "com.googlecode.iterm2"
                    repeat with w in windows
                      repeat with t in tabs of w
                        repeat with s in sessions of t
                          if tty of s is item 1 of argv then
                            close s
                            return "ok"
                          end if
                        end repeat
                      end repeat
                    end repeat
                  end tell
                  return "missing"
                end run
                """ : """
                on run argv
                  tell application id "com.apple.Terminal"
                    repeat with w in windows
                      repeat with t in tabs of w
                        if tty of t is item 1 of argv then
                          do script "exit" in t
                          return "ok"
                        end if
                      end repeat
                    end repeat
                  end tell
                  return "missing"
                end run
                """
            runAppleScript(script, args: [tty]) { out, err in
                Task { @MainActor in
                    guard out != "ok" else { return }
                    let denied = err?.contains("-1743") == true || err?.contains("Not authorized") == true
                    self?.show(s.id, denied
                        ? "Claude ended. To close the tab too, allow Switchboard in System Settings → Privacy & Security → Automation."
                        : "Claude ended, but the terminal tab couldn't be closed.", false)
                }
            }
        }
    }
}

/// The controlling terminal of a process, e.g. "/dev/ttys012".
func ttyPath(_ pid: Int32) -> String? {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
          info.e_tdev != UInt32.max, let name = devname(dev_t(bitPattern: info.e_tdev), S_IFCHR) else { return nil }
    return "/dev/" + String(cString: name)
}

/// Runs AppleScript in osascript, off the main thread (the first run may wait on
/// macOS asking whether Switchboard may control that terminal).
func runAppleScript(_ source: String, args: [String], done: @escaping @Sendable (String?, String?) -> Void) {
    DispatchQueue.global().async {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", source] + args
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        do { try p.run() } catch { done(nil, error.localizedDescription); return }
        p.waitUntilExit()
        let o = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let e = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)
        done(o, e)
    }
}

/// A menu item that runs a closure (for menus popped from SwiftUI buttons).
final class ActionItem: NSMenuItem {
    private let run: () -> Void
    init(_ title: String, enabled: Bool = true, _ run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: enabled ? #selector(fire) : nil, keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @objc func fire() { run() }
}

func popMenu(_ items: [NSMenuItem]) {
    let m = NSMenu()
    m.autoenablesItems = false
    for i in items { i.isEnabled = i.action != nil || i.isSeparatorItem; m.addItem(i) }
    m.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
}

struct HostApp {
    let url: URL
    let bundleId: String
    let name: String
    var isVSCodeFamily: Bool {
        ["com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.todesktop.230313mzl4w4u92"]
            .contains(bundleId) || name == "Cursor"
    }
    var isITerm: Bool { bundleId == "com.googlecode.iterm2" }
    var isAppleTerminal: Bool { bundleId == "com.apple.Terminal" }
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
    // Only a "?" that ends a sentence counts, and never one inside `code` (like `=?`).
    let flat = last.replacingOccurrences(of: "\n", with: " ")
    let fns = flat as NSString
    let ends = (try? NSRegularExpression(pattern: "\\?(?=[*_)\"'”]*(\\s|$))"))?
        .matches(in: flat, range: NSRange(location: 0, length: fns.length)) ?? []
    guard let hit = ends.first(where: {
        fns.substring(to: $0.range.location).filter { $0 == "`" }.count % 2 == 0
    }), let q = Range(hit.range, in: flat) else { return nil }
    // The sentence starts after the last ". " or "! " — not at dots inside "v0.3.0".
    let before = String(flat[..<q.lowerBound])
    let ns = before as NSString
    let breaks = (try? NSRegularExpression(pattern: "[.!]\\s+"))?
        .matches(in: before, range: NSRange(location: 0, length: ns.length)) ?? []
    // Keep closing markers right after the "?" (`**`, `)`, quotes) so formatting stays balanced.
    let closers = String(flat[q.upperBound...].prefix { "*_)\"'”".contains($0) })
    let sentence = ((breaks.last.map { ns.substring(from: $0.range.upperBound) } ?? before) + "?" + closers)
        .trimmingCharacters(in: .whitespaces)
    return sentence.count > 400 ? String(sentence.prefix(400)) + "…" : sentence
}

/// Blank lines removed — for short previews, so they show text, not gaps.
func compactLines(_ s: String) -> String {
    s.components(separatedBy: .newlines)
        .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        .joined(separator: "\n")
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
                Circle().stroke(Color.hudDim, lineWidth: 1.5).frame(width: 8, height: 8)
            }
        }
        .frame(width: 16, height: 16)
    }
}

// MARK: - Controls

/// Pressed and keyboard-focus states shared by every control in the window.
struct HudPress: ButtonStyle {
    var radius: CGFloat = 6
    func makeBody(configuration: Configuration) -> some View {
        PressBody(configuration: configuration, radius: radius)
    }
    private struct PressBody: View {
        let configuration: Configuration
        let radius: CGFloat
        @Environment(\.isFocused) private var focused
        var body: some View {
            configuration.label
                .opacity(configuration.isPressed ? 0.7 : 1)
                .overlay(RoundedRectangle(cornerRadius: radius + 2)
                    .stroke(Color.hudOrange, lineWidth: 2).padding(-2)
                    .opacity(focused ? 1 : 0))
        }
    }
}

struct HudButton: View {
    let title: String
    var icon: String? = nil
    var primary = false
    var destructive = false
    var enabled = true
    let action: () -> Void
    @State private var hover = false

    var fill: Color {
        if destructive { return Color.hudRed.opacity(hover ? 0.85 : 0.95) }
        if primary { return Color.hudOrange.opacity(hover ? 0.88 : 1) }
        return Color.white.opacity(hover ? 0.13 : 0.075)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let icon { Image(systemName: icon).font(.system(size: 10.5, weight: .semibold)) }
                if !title.isEmpty { Text(title).font(.system(size: 12, weight: .semibold)).lineLimit(1) }
            }
            .foregroundColor(primary || destructive ? .black : .hudText)
            .padding(.horizontal, title.isEmpty ? 8 : 11)
            .frame(minHeight: 28)
            .background(RoundedRectangle(cornerRadius: 6).fill(fill))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(primary || destructive ? Color.clear : Color.white.opacity(0.09), lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(HudPress())
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
        .onHover { hover = $0 }
    }
}

/// A text-only action ("Show more", "Show all 12") — light, but clearly clickable.
struct LinkButton: View {
    let title: String
    var icon: String? = nil
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Text(title)
                if let icon { Image(systemName: icon).font(.system(size: 8, weight: .bold)) }
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(.hudOrange)
            .underline(hover)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(HudPress(radius: 3))
        .onHover { hover = $0 }
    }
}

/// A small square icon button for the window header.
struct IconButton: View {
    let icon: String
    let help: String
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundColor(hover ? .hudText : .hudDim)
                .frame(width: 26, height: 26)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(hover ? 0.09 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(HudPress())
        .onHover { hover = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

struct OptionChip: View {
    let option: HudOption
    let selected: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 1) {
                Text(option.label).font(.system(size: 12, weight: .semibold))
                    .foregroundColor(selected ? .black : .hudText)
                    .lineLimit(2)
                if let d = option.description, !d.isEmpty {
                    // One line keeps a long list of choices compact; the full text is on hover.
                    WordFitText(text: d, size: 11, color: selected ? .black.opacity(0.7) : .hudDim)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 7).fill(
                selected ? Color.hudOrange : Color.white.opacity(hover ? 0.11 : 0.05)))
            .overlay(RoundedRectangle(cornerRadius: 7)
                .stroke(selected ? Color.clear : Color.white.opacity(hover ? 0.16 : 0.09), lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(HudPress(radius: 7))
        .onHover { hover = $0 }
        .help(option.description.map { "\(option.label): \($0)" } ?? option.label)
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
            .padding(.horizontal, 9).padding(.vertical, 7)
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
    @State private var typingOther = false

    var here: Bool { store.canAnswerHere(session, pending) }
    var sent: Bool { store.sent.contains(pending.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if pending.kind == "question", let qs = pending.questions {
                ForEach(qs, id: \.self) { q in question(q, live: here && !sent) }
                footer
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
                    Text("Too long to show in full here. Review it in the terminal.")
                        .font(.system(size: 10.5)).foregroundColor(.hudAmber)
                }
                if here && !sent {
                    HStack(spacing: 6) {
                        if pending.complete != false {
                            HudButton(title: "Allow", primary: true) { store.permit(session, pending, allow: true) }
                        }
                        HudButton(title: "Deny") { store.permit(session, pending, allow: false) }
                    }
                }
                footer
            } else {
                Text(session.detail).font(.system(size: 12)).foregroundColor(.hudText)
            }
        }
    }

    /// The prompt is in the terminal too; say where it can be answered.
    var footer: some View {
        HStack(spacing: 6) {
            Image(systemName: sent ? "paperplane.fill" : "terminal")
                .font(.system(size: 9.5)).foregroundColor(.hudDim)
            Text(sent ? "Sent. Waiting for Claude to continue…"
                 : here ? "Also open in the terminal. Answer in either place."
                 : "Answer this one in the terminal.")
                .font(.system(size: 11)).foregroundColor(.hudDim)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if !here {
                HudButton(title: "Open terminal", icon: "arrow.up.forward.app") { store.open(session) }
            }
        }
    }

    func question(_ q: HudQuestion, live: Bool) -> some View {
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
            ForEach(Array(q.options.enumerated()), id: \.offset) { i, o in
                OptionChip(option: o, selected: false) {
                    typingOther = false
                    store.pick(session, pending, q, index: i)
                }
                .allowsHitTesting(live)
            }
            if live {
                if typingOther {
                    InputField(placeholder: "Your own answer…",
                               text: Binding(get: { store.other[pending.id]?[q.question] ?? "" },
                                             set: { store.setOther(pending.id, question: q, text: $0) }),
                               onSubmit: { store.pickOther(session, pending, q) },
                               onCancel: { typingOther = false; store.releaseKeyboard() })
                } else {
                    OptionChip(option: HudOption(label: "Other…", description: "Type your own answer"), selected: false) {
                        typingOther = true
                    }
                }
            }
        }
        .opacity(live || !here ? 1 : 0.55)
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
            Image(systemName: icon).font(.system(size: 10.5)).foregroundColor(.hudDim).frame(width: 15)
            Text(step.label).font(.system(size: 11.5))
                .foregroundColor(step.state == "failed" || step.state == "denied" ? .hudRed : .hudSecondary)
                .lineLimit(1).truncationMode(.middle)
                .help(step.label)
            Spacer(minLength: 6)
            Group {
                switch step.state {
                case "running": Spinner(size: 9)
                case "failed":
                    Label("Failed", systemImage: "xmark").labelStyle(.titleAndIcon)
                        .font(.system(size: 10, weight: .medium)).foregroundColor(.hudRed)
                case "denied":
                    Label("Denied", systemImage: "hand.raised").labelStyle(.titleAndIcon)
                        .font(.system(size: 10, weight: .medium)).foregroundColor(.hudRed)
                default:
                    if let d = step.dur, d >= 1 {
                        Text(duration(d)).font(.system(size: 10.5)).monospacedDigit().foregroundColor(.hudDim)
                    } else {
                        Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundColor(.hudGreen)
                    }
                }
            }
            .frame(minWidth: 16, alignment: .trailing)
        }
        .frame(minHeight: 18)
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

/// Section heading (sentence case), with an optional count or action on the right.
struct SectionLabel: View {
    let text: String
    var trailing: String? = nil
    var color: Color = .hudDim
    var action: (title: String, run: () -> Void)? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(text).font(.system(size: 11, weight: .semibold)).foregroundColor(color)
            if let trailing {
                Text(trailing).font(.system(size: 10.5)).monospacedDigit().foregroundColor(.hudDim)
            }
            Spacer(minLength: 4)
            if let action { LinkButton(title: action.title, action: action.run) }
        }
        .frame(minHeight: 16)
    }
}

/// One line of text cut at a word boundary (never mid-word), filling the width it is given.
struct WordFitText: View {
    let text: String
    var size: CGFloat = 11
    var color: Color = .hudDim
    /// Shown before the text (e.g. "  ·  ") — and dropped with it when nothing fits.
    var prefix = ""

    var body: some View {
        GeometryReader { g in
            let font = NSFont.systemFont(ofSize: size)
            let pw = (prefix as NSString).size(withAttributes: [.font: font]).width
            let fitted = Self.fit(text, width: g.size.width - pw, size: size)
            Text(fitted.isEmpty ? "" : prefix + fitted)
                .font(.system(size: size)).foregroundColor(color).lineLimit(1)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .frame(height: ceil(size * 1.3))
        .help(text)
    }

    static func fit(_ text: String, width: CGFloat, size: CGFloat) -> String {
        let font = NSFont.systemFont(ofSize: size)
        func w(_ s: String) -> CGFloat { (s as NSString).size(withAttributes: [.font: font]).width }
        let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        if w(flat) <= width { return flat }
        var out = ""
        for word in flat.split(separator: " ") {
            let next = out.isEmpty ? String(word) : out + " " + word
            if w(next + "…") > width { break }
            out = next
        }
        while let last = out.last, ",;:-–—(".contains(last) { out.removeLast() }
        return out.isEmpty ? "" : out + "…"
    }
}

/// A prompt split into what you typed, attached images and pasted blocks — so the
/// preview reads like your words, not like `<pasted_content …>` markup.
struct PromptParts {
    var text = ""
    var images: [String] = []
    var pastes: [String] = []

    init(_ raw: String) {
        let ns = raw as NSString
        var typed = ""
        var last = 0
        let paste = try? NSRegularExpression(pattern: "<pasted_content[^>]*>([\\s\\S]*?)(?:</pasted_content[^>]*>|$)")
        for m in paste?.matches(in: raw, range: NSRange(location: 0, length: ns.length)) ?? [] {
            typed += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            let body = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty { pastes.append(body) }
            last = m.range.location + m.range.length
        }
        typed += ns.substring(from: last)
        let tns = typed as NSString
        let image = try? NSRegularExpression(pattern: "\\[Image #(\\d+)\\]")
        for m in image?.matches(in: typed, range: NSRange(location: 0, length: tns.length)) ?? [] {
            images.append("Image #" + tns.substring(with: m.range(at: 1)))
        }
        text = (image?.stringByReplacingMatches(in: typed, range: NSRange(location: 0, length: tns.length),
                                                withTemplate: "") ?? typed)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Lays chips out left to right, wrapping onto new lines.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0, widest: CGFloat = 0
        for v in subviews {
            let sz = v.sizeThatFits(.unspecified)
            if x > 0 && x + sz.width > maxW { y += rowH + spacing; x = 0; rowH = 0 }
            x += sz.width + spacing
            rowH = max(rowH, sz.height)
            widest = max(widest, x - spacing)
        }
        return CGSize(width: min(widest, maxW), height: y + rowH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowH: CGFloat = 0
        for v in subviews {
            let sz = v.sizeThatFits(.unspecified)
            if x > bounds.minX && x + sz.width > bounds.maxX { y += rowH + spacing; x = bounds.minX; rowH = 0 }
            v.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(sz))
            x += sz.width + spacing
            rowH = max(rowH, sz.height)
        }
    }
}

/// An attachment in a prompt: an image, or pasted text you can open.
struct AttachmentChip: View {
    let icon: String
    let title: String
    var open: Bool? = nil

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(.system(size: 10))
            Text(title).font(.system(size: 11, weight: .medium)).lineLimit(1)
            if let open { Image(systemName: open ? "chevron.up" : "chevron.down").font(.system(size: 8, weight: .bold)) }
        }
        .foregroundColor(.hudSecondary)
        .padding(.horizontal, 7)
        .frame(minHeight: 22)
        .background(RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(0.07)))
        .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.white.opacity(0.1), lineWidth: 1))
    }
}

func agoLabel(_ d: Date) -> String {
    let a = ago(d)
    return a == "now" ? "just now" : "\(a) ago"
}

struct SessionRow: View {
    @EnvironmentObject var store: Store
    let s: SessionVM
    @State private var hover = false
    @State private var draft = ""

    /// Details line up under the title, past the status indicator.
    static let indent: CGFloat = 26

    var isOpen: Bool { store.expanded.contains(s.id) }

    func shown(_ part: String) -> Bool { store.disclosed.contains("\(s.id)/\(part)") }
    func flip(_ part: String) {
        let k = "\(s.id)/\(part)"
        if store.disclosed.contains(k) { store.disclosed.remove(k) } else { store.disclosed.insert(k) }
    }

    /// Running: how long this turn has taken so far. Otherwise: how long ago it last did something.
    var running: Bool {
        (s.status == .working || s.status == .shell || s.status == .needsAnswer) && s.turnStart != nil && s.turnEnd == nil
    }

    var timeLabel: String {
        if running, let start = s.turnStart { return duration(Date().timeIntervalSince(start)) }
        return agoLabel(s.turnEnd ?? s.since)
    }

    var timeHelp: String {
        running ? "Running for \(timeLabel)" : "Last activity \(timeLabel)"
    }

    var statusText: String { s.status.label }

    /// How long the finished turn took.
    var took: String? {
        guard s.status == .done, let a = s.turnStart, let b = s.turnEnd, b > a else { return nil }
        return duration(b.timeIntervalSince(a))
    }

    var statusColor: Color { s.status.color }

    static let dot = Text("  ·  ").foregroundColor(.hudDim.opacity(0.7))

    /// Folder · status (in words and colour) · how long it took · extras.
    var facts: Text {
        var t = Text(s.folder).foregroundColor(.hudDim)
            + Self.dot + Text(statusText).foregroundColor(statusColor).fontWeight(.medium)
        if let took {
            t = t + Self.dot + Text(Image(systemName: "stopwatch")).foregroundColor(.hudDim)
                + Text(" \(took)").foregroundColor(.hudDim)
        }
        if s.backgroundShell { t = t + Self.dot + Text("Shell running").foregroundColor(.hudDim) }
        if !s.tasks.isEmpty && s.tasksDone < s.tasks.count {
            t = t + Self.dot + Text("\(s.tasksDone)/\(s.tasks.count) tasks").foregroundColor(.hudDim)
        }
        return t
    }

    /// The facts, then — only while collapsed, since the open card shows it in full —
    /// what it's on, cut at a word boundary to fit.
    var subtitle: some View {
        // Whole facts if they fit (then the preview gets what's left); otherwise just
        // folder and status — never a fact cut in half.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                facts.font(.system(size: 11)).lineLimit(1).fixedSize()
                if !isOpen && !s.detail.isEmpty && s.detail != statusText {
                    WordFitText(text: s.detail, size: 11, prefix: "  ·  ")
                }
            }
            (Text(s.folder).foregroundColor(.hudDim) + Self.dot
                + Text(statusText).foregroundColor(statusColor).fontWeight(.medium))
                .font(.system(size: 11)).lineLimit(1)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if isOpen { details }
        }
        .background(RoundedRectangle(cornerRadius: 10).fill(hover && !isOpen ? Color.hudRowHover : Color.hudRow))
        .overlay(RoundedRectangle(cornerRadius: 10)
            .stroke(s.status == .needsAnswer ? Color.hudAmber.opacity(0.6) : Color.hudBorder, lineWidth: 1))
        .onHover { hover = $0 }
        .contextMenu {
            Button("Open \(store.host(for: s.pid)?.name ?? "terminal")") { store.open(s) }
            Divider()
            Button("End Claude session…") { store.confirm(s, .end) }
            Button("Close terminal…") { store.confirm(s, .terminal) }
                .disabled(!store.canCloseTerminal(s))
        }
    }

    var header: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.15)) {
                if isOpen { store.expanded.remove(s.id) } else { store.expanded.insert(s.id) }
            }
        } label: {
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .center, spacing: 10) {
                    Indicator(status: s.status)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(s.title).font(.system(size: 13, weight: .semibold)).foregroundColor(.hudText)
                            .lineLimit(1)
                        subtitle
                    }
                    Spacer(minLength: 6)
                    Text(timeLabel).font(.system(size: 11)).monospacedDigit()
                        .foregroundColor(running && s.status != .needsAnswer ? .hudOrange : .hudDim)
                        .fixedSize()
                        .help(timeHelp)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold)).foregroundColor(.hudDim)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                        .frame(width: 10)
                }
                if !s.tasks.isEmpty && s.tasksDone < s.tasks.count {
                    TaskBar(done: s.tasksDone, total: s.tasks.count).padding(.leading, Self.indent)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(HudPress(radius: 10))
        .help(isOpen ? "Collapse" : "Expand")
        .accessibilityLabel("\(s.title), \(statusText), \(timeHelp)")
    }

    /// Same sections, same order, for every session.
    var details: some View {
        VStack(alignment: .leading, spacing: 14) {
            you
            now
            if !s.tasks.isEmpty { tasks }
            activity
            if !s.files.isEmpty { files }
            if store.composing == s.id { composer }
            if let f = store.flash[s.id] {
                Label(f.text, systemImage: f.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 11)).foregroundColor(f.ok ? .hudGreen : .hudAmber)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let kind = store.confirming[s.id] { confirmBox(kind) }
            actions
        }
        .padding(.leading, 12 + Self.indent).padding(.trailing, 12)
        .padding(.top, 10).padding(.bottom, 12)
        .overlay(alignment: .top) {
            Rectangle().fill(Color.hudBorder).frame(height: 1).padding(.horizontal, 12)
        }
    }

    var you: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let p = s.lastPrompt {
                let parts = PromptParts(p)
                let full = shown("prompt")
                let long = parts.text.count > 160 || parts.text.filter { $0 == "\n" }.count >= 3
                SectionLabel(text: "Your prompt")
                if !parts.text.isEmpty {
                    // Collapsed, blank lines would eat the preview; expanded, it's exactly as typed.
                    Text(full ? parts.text : compactLines(parts.text)).font(.system(size: 12)).foregroundColor(.hudSecondary)
                        .textSelection(.enabled)
                        .lineLimit(full ? nil : 3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                    if long {
                        LinkButton(title: full ? "Show less" : "Show more", icon: full ? "chevron.up" : "chevron.down") {
                            flip("prompt")
                        }
                    }
                }
                if !parts.images.isEmpty || !parts.pastes.isEmpty {
                    FlowLayout(spacing: 6) {
                        ForEach(parts.images, id: \.self) { name in
                            AttachmentChip(icon: "photo", title: name)
                                .help("Attached image. Open the terminal to see it.")
                        }
                        ForEach(Array(parts.pastes.enumerated()), id: \.offset) { n, text in
                            let lines = text.split(whereSeparator: \.isNewline).count
                            Button { flip("paste\(n)") } label: {
                                AttachmentChip(icon: "doc.on.clipboard",
                                               title: "Pasted text · \(lines) line\(lines == 1 ? "" : "s")",
                                               open: shown("paste\(n)"))
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(HudPress(radius: 5))
                            .help(shown("paste\(n)") ? "Hide the pasted text" : "Show the pasted text")
                        }
                    }
                    ForEach(Array(parts.pastes.enumerated()), id: \.offset) { n, text in
                        if shown("paste\(n)") {
                            ScrollView(.vertical) {
                                Text(text).font(.system(size: 12)).foregroundColor(.hudSecondary)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .padding(8)
                            }
                            .frame(maxHeight: 220)
                            .fixedSize(horizontal: false, vertical: true)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Color.hudInset))
                        }
                    }
                }
            } else {
                SectionLabel(text: "Your prompt")
                Text("No prompt yet").font(.system(size: 12)).foregroundColor(.hudDim)
            }
            if let t = s.trigger {
                Label(t, systemImage: "arrow.triangle.2.circlepath")
                    .font(.system(size: 11)).foregroundColor(.hudDim)
            }
        }
    }

    @ViewBuilder var now: some View {
        switch s.status {
        case .needsAnswer:
            VStack(alignment: .leading, spacing: 6) {
                SectionLabel(text: "Needs your answer", color: .hudAmber)
                if let p = s.pending { PendingView(session: s, pending: p) } else {
                    Text(s.detail).font(.system(size: 12)).foregroundColor(.hudText)
                }
            }
        case .working, .shell:
            VStack(alignment: .leading, spacing: 4) {
                SectionLabel(text: "Now")
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Spinner(size: 9)
                    Text(s.detail).font(.system(size: 12)).foregroundColor(.hudSecondary)
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
            }
            // What you'd be replying to.
            if let m = s.lastMessage, !m.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    lastReplyLabel(m, lines: store.composing == s.id ? 7 : 3, title: "Last reply")
                    lastReply(m, lines: store.composing == s.id ? 7 : 3)
                }
            }
        case .done, .idle:
            VStack(alignment: .leading, spacing: 5) {
                if let m = s.lastMessage, !m.isEmpty {
                    lastReplyLabel(m, lines: 7, title: "Result")
                    lastReply(m, lines: 7)
                } else {
                    SectionLabel(text: "Result")
                    Text("Waiting for a prompt").font(.system(size: 12)).foregroundColor(.hudDim)
                }
            }
        }
    }

    func isLong(_ m: String, lines: Int) -> Bool {
        m.count > lines * 60 || m.filter { $0 == "\n" }.count >= lines
    }

    func lastReplyLabel(_ m: String, lines: Int, title: String) -> some View {
        SectionLabel(text: title)
    }

    /// Claude's reply, formatted; the first `lines` lines unless expanded.
    /// A question at the end — what you'd reply to — is pulled out on top.
    @ViewBuilder func lastReply(_ m: String, lines: Int) -> some View {
        if let q = closingQuestion(m) {
            HStack(alignment: .top, spacing: 7) {
                Image(systemName: "questionmark.bubble.fill").font(.system(size: 11)).foregroundColor(.hudOrange)
                Text(markdown(q)).font(.system(size: 12, weight: .medium)).foregroundColor(.hudText)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 9).padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.hudOrange.opacity(0.09)))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.hudOrange.opacity(0.3), lineWidth: 1))
        }
        let full = shown("reply")
        Text(replyText(m)).font(.system(size: 12)).foregroundColor(.hudSecondary)
            .lineSpacing(1.5)
            .textSelection(.enabled)
            .tint(.hudLink)
            .lineLimit(full ? nil : lines)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        if isLong(m, lines: lines) {
            LinkButton(title: full ? "Show less" : "Show more", icon: full ? "chevron.up" : "chevron.down") {
                flip("reply")
            }
        }
    }

    var tasks: some View {
        let all = shown("tasks")
        let list = all ? Array(s.tasks) : Array(s.tasks.prefix(6))
        return VStack(alignment: .leading, spacing: 5) {
            SectionLabel(text: "Tasks", trailing: "\(s.tasksDone)/\(s.tasks.count)",
                         action: s.tasks.count > 6 ? (all ? "Show fewer" : "Show all \(s.tasks.count)", { flip("tasks") }) : nil)
            ForEach(list, id: \.self) { t in
                HStack(spacing: 7) {
                    Group {
                        switch t.status {
                        case "completed": Image(systemName: "checkmark.circle.fill").foregroundColor(.hudGreen)
                        case "in_progress": Image(systemName: "circle.dotted").foregroundColor(.hudOrange)
                        default: Image(systemName: "circle").foregroundColor(.hudDim)
                        }
                    }
                    .font(.system(size: 10.5)).frame(width: 14)
                    Text(t.status == "in_progress" ? (t.active ?? t.subject) : t.subject)
                        .font(.system(size: 11.5))
                        .foregroundColor(t.status == "completed" ? .hudDim : .hudSecondary)
                        .strikethrough(t.status == "completed", color: .hudDim)
                        .lineLimit(1)
                        .help(t.subject)
                }
                .frame(minHeight: 18)
            }
        }
    }

    var activity: some View {
        let all = shown("activity")
        let steps = all ? s.activity : Array(s.activity.suffix(5))
        return VStack(alignment: .leading, spacing: 3) {
            SectionLabel(text: "Activity",
                         trailing: s.activity.count > 5 && !all ? "Last 5 of \(s.activity.count)" : nil,
                         action: s.activity.count > 5 ? (all ? "Show fewer" : "Show all", { flip("activity") }) : nil)
            if s.activity.isEmpty {
                Text("No steps yet this turn").font(.system(size: 11.5)).foregroundColor(.hudDim)
            } else {
                ForEach(Array(steps.enumerated()), id: \.offset) { _, step in StepRow(step: step) }
            }
        }
    }

    var files: some View {
        let open = shown("files")
        return VStack(alignment: .leading, spacing: 4) {
            SectionLabel(text: "Files changed", trailing: "\(s.files.count)",
                         action: (open ? "Hide" : "Show", { flip("files") }))
            if open {
                ForEach(s.files, id: \.self) { f in
                    Text(f.hasPrefix(s.cwd + "/") ? String(f.dropFirst(s.cwd.count + 1)) : f.replacingOccurrences(of: home.path, with: "~"))
                        .font(.system(size: 11, design: .monospaced)).foregroundColor(.hudSecondary)
                        .lineLimit(1).truncationMode(.head)
                        .help(f)
                }
            }
        }
    }

    var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            InputField(placeholder: s.status == .working ? "Message (sent when Claude is ready)…" : "Reply to Claude…",
                       text: $draft,
                       onSubmit: { store.reply(s, draft); draft = "" },
                       onCancel: { store.composing = nil; store.releaseKeyboard() })
            HStack(spacing: 6) {
                HudButton(title: "Send", primary: true, enabled: !draft.trimmingCharacters(in: .whitespaces).isEmpty) {
                    store.reply(s, draft); draft = ""
                }
                HudButton(title: "Cancel") { store.composing = nil; store.releaseKeyboard() }
                Spacer(minLength: 4)
                Text("Return to send · Esc to cancel").font(.system(size: 10.5)).foregroundColor(.hudDim)
                    .lineLimit(1).minimumScaleFactor(0.85)
            }
        }
    }

    var actions: some View {
        let terminalOK = store.supportsTerminalCommands(s)
        // Wraps onto a second line in a narrow board column.
        return FlowLayout(spacing: 6) {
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
            HudButton(title: "", icon: "ellipsis") {
                popMenu([
                    ActionItem("End Claude session…") { store.confirm(s, .end) },
                    ActionItem("Close terminal…", enabled: store.canCloseTerminal(s)) { store.confirm(s, .terminal) },
                ])
            }
            .help("End the session or close its terminal")
            .accessibilityLabel("More actions")
        }
    }

    func confirmBox(_ kind: CloseKind) -> some View {
        let end = kind == .end
        return VStack(alignment: .leading, spacing: 8) {
            Text(end ? "End this Claude session?" : "Close this terminal?")
                .font(.system(size: 12, weight: .semibold)).foregroundColor(.hudText)
            Text(end ? "Claude stops right away, even in the middle of a task."
                     : "Claude stops and the terminal tab closes, with anything else running in it.")
                .font(.system(size: 11)).foregroundColor(.hudSecondary)
                .fixedSize(horizontal: false, vertical: true)
            (Text("Pick the conversation up again later with ") + Text("claude --resume").font(.system(size: 11, design: .monospaced)))
                .font(.system(size: 11)).foregroundColor(.hudDim)
                .fixedSize(horizontal: false, vertical: true)
            FlowLayout(spacing: 6) {
                HudButton(title: end ? "End session" : "Close terminal", destructive: true) {
                    if end { store.end(s) } else { store.closeTerminal(s) }
                }
                HudButton(title: "Cancel") { store.confirming[s.id] = nil }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.hudRed.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.hudRed.opacity(0.35), lineWidth: 1))
    }
}

/// One column per session status. Columns share the width; an empty one shrinks
/// to a slim strip; too narrow for all of them, the board scrolls sideways.
struct BoardView: View {
    @EnvironmentObject var store: Store
    static let order: [Status] = [.needsAnswer, .working, .shell, .done, .idle]
    static let minColumn: CGFloat = 260
    static let strip: CGFloat = 34
    static let gap: CGFloat = 8

    var body: some View {
        GeometryReader { geo in
            let groups = Self.order.map { st in (st, store.sessions.filter { $0.status == st }) }
            let filled = groups.filter { !$0.1.isEmpty }.count
            let free = geo.size.width - CGFloat(groups.count - filled) * Self.strip - CGFloat(groups.count - 1) * Self.gap
            let width = max(Self.minColumn, free / CGFloat(max(filled, 1)))
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: Self.gap) {
                    ForEach(groups, id: \.0) { st, list in
                        if list.isEmpty { strip(st) } else { column(st, list).frame(width: width) }
                    }
                }
                .frame(height: geo.size.height)
            }
        }
    }

    func column(_ st: Status, _ list: [SessionVM]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Circle().fill(st.color).frame(width: 7, height: 7)
                Text(st.label).font(.system(size: 12, weight: .semibold)).foregroundColor(.hudText).lineLimit(1)
                Spacer(minLength: 4)
                Text("\(list.count)").font(.system(size: 11, weight: .semibold)).monospacedDigit().foregroundColor(.hudDim)
            }
            .padding(.horizontal, 4).padding(.top, 2)
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 6) { ForEach(list) { SessionRow(s: $0) } }
            }
        }
        .padding(8)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.025)))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.hudBorder, lineWidth: 1))
    }

    func strip(_ st: Status) -> some View {
        VStack(spacing: 12) {
            Text("0").font(.system(size: 11, weight: .semibold)).monospacedDigit().foregroundColor(.hudDim)
            Text(st.label).font(.system(size: 11, weight: .medium)).foregroundColor(.hudDim)
                .fixedSize()
                .rotationEffect(.degrees(90))
                .frame(width: 14, height: 130)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 10)
        .frame(width: Self.strip)
        .frame(maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.015)))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.hudBorder, lineWidth: 1))
        .help("\(st.label): none")
        .accessibilityLabel("\(st.label), no sessions")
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
                    VStack(spacing: 4) {
                        Text("No Claude sessions running").font(.system(size: 12, weight: .medium)).foregroundColor(.hudSecondary)
                        Text("Start Claude Code in a terminal and it shows up here.")
                            .font(.system(size: 11)).foregroundColor(.hudDim)
                    }
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if store.mode == .board {
                    BoardView()
                } else {
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(spacing: 6) {
                            ForEach(store.sessions) { SessionRow(s: $0) }
                        }
                    }
                }
            }
        }
        .padding(10)
        // The window decides the size (you can drag its edges); the content fills it.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(DragHandle())
        .background(
            RoundedRectangle(cornerRadius: 14).fill(Color.hudBg)
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.hudOrange.opacity(0.3), lineWidth: 1)))
        .environment(\.colorScheme, .dark)
    }

    var header: some View {
        let c = counts
        return HStack(spacing: 6) {
            // Labels let clicks through to the drag handle behind them, so the whole
            // header (not just the gaps) moves the window.
            Group {
                Image(systemName: "asterisk").font(.system(size: 12, weight: .heavy)).foregroundColor(.hudOrange)
                Text("SWITCHBOARD").font(.system(size: 11, weight: .heavy)).tracking(1.5).foregroundColor(.hudText)
                    .lineLimit(1).fixedSize()
                    .padding(.leading, 2)
                Spacer(minLength: 6)
                // Full words when they fit; icon + number when all three are showing.
                // The board's columns already show the counts.
                if store.mode == .list || store.collapsed {
                    ViewThatFits(in: .horizontal) {
                        pills(c, compact: false)
                        pills(c, compact: true)
                    }
                }
            }
            .allowsHitTesting(false)
            IconButton(icon: store.mode == .list ? "rectangle.split.3x1" : "list.bullet",
                       help: store.mode == .list ? "Board view" : "List view") {
                store.setMode?(store.mode == .list ? .board : .list)
            }
            IconButton(icon: "gearshape.fill", help: "Settings") { store.showMenu?() }
            IconButton(icon: store.collapsed ? "chevron.down" : "chevron.up",
                       help: store.collapsed ? "Show sessions" : "Hide sessions") {
                withAnimation(.easeInOut(duration: 0.15)) { store.collapsed.toggle() }
            }
        }
        .padding(.leading, 6).padding(.trailing, 2).padding(.vertical, 2)
        .background(DragHandle())
        .help("Drag to move")
    }

    func pills(_ c: (working: Int, needs: Int, done: Int), compact: Bool) -> some View {
        HStack(spacing: 5) {
            if c.needs > 0 { pill(c.needs, "Waiting", "hand.raised.fill", .hudAmber, compact) }
            if c.working > 0 { pill(c.working, "Working", "arrow.triangle.2.circlepath", .hudOrange, compact) }
            if c.done > 0 { pill(c.done, "Done", "checkmark", .hudGreen, compact) }
        }
        .fixedSize()
    }

    func pill(_ n: Int, _ word: String, _ icon: String, _ c: Color, _ compact: Bool) -> some View {
        HStack(spacing: 3) {
            if compact { Image(systemName: icon).font(.system(size: 8.5, weight: .bold)) }
            Text(compact ? "\(n)" : "\(n) \(word)")
        }
        .font(.system(size: 10.5, weight: .semibold)).monospacedDigit().foregroundColor(c)
        .padding(.horizontal, 7).padding(.vertical, 2.5)
        .background(Capsule().fill(c.opacity(0.14)))
        .overlay(Capsule().stroke(c.opacity(0.25), lineWidth: 0.5))
        .help("\(n) \(word)")
        .accessibilityLabel("\(n) \(word)")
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
    var collapseSink: AnyCancellable?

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
        if let out = UserDefaults.standard.string(forKey: "snapshot") { snapshot(to: out); return }

        let host = NSHostingController(rootView: HudView().environmentObject(store))
        host.sizingOptions = []   // the window sets the size; you can drag its edges

        let size = store.mode.savedSize
        panel = HudPanel(contentRect: NSRect(origin: .zero, size: size),
                         styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView, .resizable],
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
            topLeft = NSPoint(x: screen.maxX - size.width - 16, y: screen.maxY - 12)
        }
        if let s = UserDefaults.standard.string(forKey: "topLeft") {
            let p = NSPointFromString(s)
            if NSScreen.screens.contains(where: { $0.frame.contains(p) }) { topLeft = p }
        }
        applyFrame()
        panel.orderFrontRegardless()

        // Hiding the sessions shrinks the window to its header; showing them restores the size.
        collapseSink = store.$collapsed.dropFirst().removeDuplicates().sink { [weak self] _ in
            DispatchQueue.main.async { self?.applyFrame(animate: true) }
        }
        store.setMode = { [weak self] m in self?.setMode(m) }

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
        m.addItem(.sectionHeader(title: "View"))
        item("List", store.mode == .list, #selector(setList))
        item("Board", store.mode == .board, #selector(setBoard))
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
        let x = min(max(to.maxX - (from.maxX - tl.x), to.minX), to.maxX - panel.frame.width)
        let y = min(max(to.maxY - (from.maxY - tl.y), to.minY + 120), to.maxY)
        topLeft = NSPoint(x: x, y: y)
        applyFrame()
    }

    @objc func setAllDesktops() { allDesktops = true; applyDesktops(); statusItem.menu = buildMenu() }
    @objc func setOneDesktop() { allDesktops = false; applyDesktops(); statusItem.menu = buildMenu() }
    @objc func setList() { setMode(.list) }
    @objc func setBoard() { setMode(.board) }

    /// Switch view; the window takes that view's size, keeping its top-left corner.
    func setMode(_ m: ViewMode) {
        UserDefaults.standard.set(m.rawValue, forKey: "view")
        store.mode = m
        statusItem?.menu = buildMenu()
        applyFrame(animate: true)
    }

    @objc func setStay() { followMouse = false; applyFollow(); statusItem.menu = buildMenu() }
    @objc func setFollow() { followMouse = true; applyFollow(); statusItem.menu = buildMenu() }

    @objc func resetPosition() {
        guard let screen = (NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
                            ?? NSScreen.main)?.visibleFrame else { return }
        topLeft = NSPoint(x: screen.maxX - panel.frame.width - 16, y: screen.maxY - 12)
        applyFrame()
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

    /// `Switchboard -snapshot out.png [-expandAll YES]` draws the window into a PNG
    /// without putting it on screen (README screenshots, layout checks), then quits.
    func snapshot(to path: String) {
        let view = NSHostingView(rootView: HudView().environmentObject(store))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: store.mode.defaultSize),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = view
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {   // titles load in the background
            view.layoutSubtreeIfNeeded()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                    view.cacheDisplay(in: view.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                }
                exit(0)   // not terminate: that would remove the running app's heartbeat
            }
        }
    }

    /// Size the window for the current view (or just its header while the sessions
    /// are hidden), keeping its top-left corner where you put it and the whole
    /// window on the display it is on.
    func applyFrame(animate: Bool = false) {
        guard let tl = topLeft else { return }
        let mode = store.mode
        var size = mode.savedSize
        if store.collapsed { size.height = collapsedHeight }
        var x = tl.x, top = tl.y
        if let vis = (NSScreen.screens.first { $0.frame.contains(tl) } ?? NSScreen.main)?.visibleFrame {
            size.width = min(size.width, vis.width - 16)
            size.height = min(size.height, vis.height - 16)
            x = min(max(x, vis.minX + 8), vis.maxX - size.width - 8)
            top = min(max(top, vis.minY + size.height + 8), vis.maxY)
        }
        // Hidden sessions: only the width can be dragged.
        panel.minSize = NSSize(width: mode.minSize.width, height: store.collapsed ? collapsedHeight : mode.minSize.height)
        panel.maxSize = NSSize(width: 10_000, height: store.collapsed ? collapsedHeight : 10_000)
        panel.setFrame(NSRect(x: x, y: top - size.height, width: size.width, height: size.height),
                       display: true, animate: animate && panel.isVisible)
        topLeft = NSPoint(x: x, y: top)
    }

    /// A borderless window ignores minSize while you drag, so clamp here.
    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        let m = store.mode.minSize
        return NSSize(width: max(frameSize.width, m.width),
                      height: store.collapsed ? collapsedHeight : max(frameSize.height, m.height))
    }

    /// You dragged an edge: remember that size for this view.
    func windowDidEndLiveResize(_ note: Notification) {
        var size = panel.frame.size
        if store.collapsed { size.height = store.mode.savedSize.height }
        store.mode.save(size)
        windowDidMove(note)   // dragging the top edge moves the top-left corner
    }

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
