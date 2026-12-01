// Switchboard — a small floating window that shows every running Claude Code
// session, whether it is working, waiting for you, or done, and lets you
// answer permission prompts and multiple-choice questions without switching
// to the terminal.
//
// Data sources:
//   ~/.claude/sessions/<pid>.json   Claude Code's own live-session registry
//   ~/.claude/switchboard/sessions/<id>.json written by hooks/switchboard-hook.py
//   ~/.claude/switchboard/responses/<id>.json written by this app (answers)
//   ~/.claude/switchboard/app.alive          heartbeat, so hooks only wait while we run

import AppKit
import SwiftUI

// MARK: - Paths

let home = FileManager.default.homeDirectoryForCurrentUser
let registryDir = home.appendingPathComponent(".claude/sessions")
let hudDir = home.appendingPathComponent(".claude/switchboard")
let hudSessionsDir = hudDir.appendingPathComponent("sessions")
let responsesDir = hudDir.appendingPathComponent("responses")
let heartbeatFile = hudDir.appendingPathComponent("app.alive")

// MARK: - Theme

extension Color {
    static let hudBg = Color(red: 0.06, green: 0.06, blue: 0.07)
    static let hudRow = Color(red: 0.11, green: 0.11, blue: 0.12)
    static let hudRowHover = Color(red: 0.15, green: 0.15, blue: 0.16)
    // Accent (spinner, header, primary buttons) — amber, picked in the first demo.
    static let hudOrange = Color(red: 1.0, green: 0.68, blue: 0.16)
    // "Needs your answer" — coral, so it stands out against the amber accent.
    static let hudAmber = Color(red: 1.0, green: 0.40, blue: 0.32)
    static let hudGreen = Color(red: 0.35, green: 0.85, blue: 0.45)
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

struct HudState: Decodable {
    let session_id: String
    let cwd: String?
    let state: String?        // working | needs_input | done | idle
    let tool: String?
    let message: String?
    let last_prompt: String?
    let last_message: String?
    let term_program: String?
    let updated_at: Double?
    let pending: HudPending?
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
    let name: String
    let cwd: String
    let status: Status
    let detail: String
    let lastPrompt: String?
    let lastMessage: String?
    let pending: HudPending?
    let termProgram: String?
    let since: Date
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

    private var timer: Timer?
    private var seenNeeds: Set<String> = []
    var onNeedsAttention: (() -> Void)?

    init() {
        // Session files hold prompts and replies: private to this user.
        umask(0o077)
        for dir in [hudSessionsDir, responsesDir] {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        for dir in [hudDir, hudSessionsDir, responsesDir] {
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

        // Pop the window open when something new needs an answer.
        let needs = Set(out.filter { $0.status == .needsAnswer }.map { $0.id + ($0.pending?.id ?? "") })
        if !needs.subtracting(seenNeeds).isEmpty {
            collapsed = false
            for s in out where s.status == .needsAnswer { expanded.insert(s.id) }
            onNeedsAttention?()
        }
        seenNeeds = needs
        sessions = out
        sweep(live: live, hud: hud)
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
        for url in (try? fm.contentsOfDirectory(at: responsesDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            let m = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let m, Date().timeIntervalSince(m) > 600 { try? fm.removeItem(at: url) }
        }
    }

    private func makeVM(_ r: RegistryEntry, _ h: HudState?) -> SessionVM {
        let regTime = (r.statusUpdatedAt ?? 0) / 1000
        let hudTime = h?.updated_at ?? 0
        var status: Status
        var detail = ""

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
                if let t = h?.tool, hudTime >= regTime - 2 { detail = t } else { detail = "Thinking…" }
            case "shell":
                status = .shell
                detail = "Shell command"
            default:
                if h?.state == "done" {
                    status = .done
                    detail = firstLine(h?.last_message) ?? "Finished"
                } else {
                    status = .idle
                    detail = "Waiting for a prompt"
                }
            }
        }

        let folder = URL(fileURLWithPath: r.cwd).lastPathComponent
        let name = (r.name?.isEmpty == false && !(r.name!.hasPrefix(folder + "-") && r.name!.count <= folder.count + 3))
            ? "\(folder) · \(r.name!)" : folder
        return SessionVM(
            id: r.sessionId, pid: r.pid, name: name, cwd: r.cwd, status: status, detail: detail,
            lastPrompt: h?.last_prompt, lastMessage: h?.last_message, pending: h?.pending,
            termProgram: h?.term_program,
            since: Date(timeIntervalSince1970: max(regTime, hudTime)))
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
    }

    func submitAnswers(_ p: HudPending) {
        let qs = p.questions ?? []
        var answers: [String: String] = [:]
        for q in qs {
            let chosen = picks[p.id]?[q.question] ?? []
            // Keep the option order Claude gave, comma-joined for multi-select.
            answers[q.question] = q.options.map(\.label).filter { chosen.contains($0) }.joined(separator: ", ")
        }
        respond(p.id, ["decision": "answer", "answers": answers])
    }

    func canSubmit(_ p: HudPending) -> Bool {
        (p.questions ?? []).allSatisfy { !(picks[p.id]?[$0.question] ?? []).isEmpty }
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
        let h = host(for: s.pid)
        guard let h else { return }
        if h.isVSCodeFamily {
            // Bring the editor forward, then ask the companion extension to show the exact terminal.
            activate(h)
            let req: [String: Any] = ["pid": Int(s.pid), "ts": Date().timeIntervalSince1970]
            if let d = try? JSONSerialization.data(withJSONObject: req) {
                try? d.write(to: focusFile, options: .atomic)
            }
        } else {
            activate(h)
        }
    }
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

let focusFile = hudDir.appendingPathComponent("focus.json")
let focusAckFile = hudDir.appendingPathComponent("focus-ack.json")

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

func firstLine(_ s: String?) -> String? {
    guard let s else { return nil }
    let line = s.split(whereSeparator: \.isNewline).map(String.init)
        .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    return line?.trimmingCharacters(in: .whitespaces)
}

func ago(_ d: Date) -> String {
    let s = Int(Date().timeIntervalSince(d))
    if s < 60 { return "now" }
    if s < 3600 { return "\(s / 60)m" }
    if s < 86400 { return "\(s / 3600)h" }
    return "\(s / 86400)d"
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
    @State private var spin = false
    var body: some View {
        Circle()
            .trim(from: 0.08, to: 0.78)
            .stroke(Color.hudOrange, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
            .frame(width: 13, height: 13)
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

// MARK: - Views

struct HudButton: View {
    let title: String
    var primary = false
    var enabled = true
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(primary ? .black : .hudText)
                .padding(.horizontal, 10).padding(.vertical, 5)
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

struct PendingView: View {
    @EnvironmentObject var store: Store
    let session: SessionVM
    let pending: HudPending

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if pending.kind == "question", let qs = pending.questions {
                ForEach(qs, id: \.self) { q in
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
                            OptionChip(option: o,
                                       selected: store.picks[pending.id]?[q.question]?.contains(o.label) ?? false) {
                                store.toggle(pending.id, question: q, label: o.label)
                                // A single single-select question answers on one click.
                                if qs.count == 1 && q.multiSelect != true { store.submitAnswers(pending) }
                            }
                        }
                    }
                }
                HStack(spacing: 6) {
                    if qs.count > 1 || qs.contains(where: { $0.multiSelect == true }) {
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
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.45)))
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
}

struct SessionRow: View {
    @EnvironmentObject var store: Store
    let s: SessionVM
    @State private var hover = false

    var isOpen: Bool { store.expanded.contains(s.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                Indicator(status: s.status)
                VStack(alignment: .leading, spacing: 1.5) {
                    Text(s.name).font(.system(size: 12, weight: .semibold)).foregroundColor(.hudText).lineLimit(1)
                    Text(s.status == .needsAnswer ? s.detail : "\(s.status.label) · \(s.detail)")
                        .font(.system(size: 10.5))
                        .foregroundColor(s.status == .needsAnswer ? .hudAmber : .hudDim)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Text(ago(s.since)).font(.system(size: 10, design: .monospaced)).foregroundColor(.hudDim)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .bold)).foregroundColor(.hudDim)
                    .rotationEffect(.degrees(isOpen ? 90 : 0))
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation(.easeInOut(duration: 0.15)) {
                    if isOpen { store.expanded.remove(s.id) } else { store.expanded.insert(s.id) }
                }
            }

            if isOpen {
                VStack(alignment: .leading, spacing: 8) {
                    if let p = s.lastPrompt, !p.isEmpty {
                        label("YOU", p, lines: 3)
                    }
                    if s.status == .needsAnswer, let p = s.pending {
                        PendingView(session: s, pending: p)
                    } else if let m = s.lastMessage, !m.isEmpty {
                        label("CLAUDE", m, lines: 6)
                    }
                    HStack(spacing: 6) {
                        HudButton(title: "Open in \(store.host(for: s.pid)?.name ?? "terminal")") {
                            store.open(s)
                        }
                        Spacer()
                        Text(s.cwd.replacingOccurrences(of: home.path, with: "~"))
                            .font(.system(size: 9.5, design: .monospaced)).foregroundColor(.hudDim)
                            .lineLimit(1).truncationMode(.head)
                    }
                }
                .padding(.horizontal, 10).padding(.bottom, 10)
            }
        }
        .background(RoundedRectangle(cornerRadius: 9).fill(hover ? Color.hudRowHover : Color.hudRow))
        .overlay(RoundedRectangle(cornerRadius: 9)
            .stroke(s.status == .needsAnswer ? Color.hudAmber.opacity(0.55) : Color.clear, lineWidth: 1))
        .onHover { hover = $0 }
    }

    func label(_ who: String, _ text: String, lines: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(who).font(.system(size: 8.5, weight: .bold)).foregroundColor(.hudDim)
            Text(text).font(.system(size: 11)).foregroundColor(.hudText.opacity(0.9))
                .lineLimit(lines).fixedSize(horizontal: false, vertical: true)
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
                    .frame(maxHeight: 560)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(10)
        .frame(width: 360)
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

final class HudPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var panel: HudPanel!
    var statusItem: NSStatusItem!
    let store = Store()
    var topLeft: NSPoint?

    func applicationDidFinishLaunching(_ note: Notification) {
        NSApp.setActivationPolicy(.accessory)

        let host = NSHostingController(rootView: HudView().environmentObject(store))
        host.sizingOptions = [.preferredContentSize]

        panel = HudPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 120),
                         styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
                         backing: .buffered, defer: false)
        panel.contentViewController = host
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.delegate = self

        if let screen = NSScreen.main?.visibleFrame {
            topLeft = NSPoint(x: screen.maxX - 360 - 16, y: screen.maxY - 12)
        }
        if let s = UserDefaults.standard.string(forKey: "topLeft") {
            let p = NSPointFromString(s)
            if NSScreen.screens.contains(where: { $0.frame.contains(p) }) { topLeft = p }
        }
        pinTop()
        panel.orderFrontRegardless()

        store.onNeedsAttention = { [weak self] in self?.panel.orderFrontRegardless() }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "✳︎"
        let menu = NSMenu()
        menu.addItem(withTitle: "Show / Hide", action: #selector(toggleWindow), keyEquivalent: "h")
        let bg = NSMenuItem(title: "Show background sessions", action: #selector(toggleBackground), keyEquivalent: "")
        menu.addItem(bg)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Switchboard", action: #selector(quit), keyEquivalent: "q")
        statusItem.menu = menu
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
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
