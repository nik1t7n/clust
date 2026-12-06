import AppKit
import Foundation

// MARK: - Composer data and actions
//
// Everything the composer shows comes from a real source, never a list written here:
//   models, efforts, fast mode, auto mode  -> CLI `initialize` response (daemon `get_info`)
//   sections, badges, effort option labels -> claude.ai model catalog, via Claude.app's cache
//                                             (ModelCatalog.swift); absent -> plain CLI list
//   context ring + breakdown               -> control request `get_context_usage`
//   plan usage ring                        -> control request `get_usage` (+ `rate_limit_event`)
//   queue / steer                          -> user message `priority` + `command_lifecycle`
// The only literals are the UI strings Claude.app itself ships (effort and permission labels).

// MARK: Drafts
//
// The text being typed lives here, not in `AppState.tabs`: a write to AppState would wake every view
// that reads it. Each tab's draft is a `DraftBox` (`@Observable`, one property per field), so the
// composer observes exactly its own tab's text and images and a keystroke wakes nothing else.

struct Draft: Equatable, Codable {
    var text = ""
    var images: [ImageAttachmentPayload] = []
}

@MainActor
@Observable
final class DraftBox {
    var text = ""
    var images: [ImageAttachmentPayload] = []
}

@MainActor
final class DraftStore {
    static let shared = DraftStore()
    private var boxes: [String: DraftBox] = [:]

    /// Drafts survive a quit or a crash (2026-12-04: "чтобы при перезагрузке сохранялся контент
    /// в инпут баре"). Kept by tab id, which for an opened session is the session id, so the text
    /// and images come back in the same session's composer. Written a moment after the first edit
    /// of a burst, off the main thread, and once more on quit. A test copy keeps its own file.
    private static let file: URL = TestHooks.enabled
        ? URL(fileURLWithPath: "/private/tmp/claude-native-test/drafts.json")
        : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude-native/drafts.json")
    private static let io = DispatchQueue(label: "clust.drafts", qos: .utility)
    private var savePending = false

    init() {
        if let data = try? Data(contentsOf: Self.file),
           let saved = try? JSONDecoder().decode([String: Draft].self, from: data) {
            for (id, d) in saved { let b = DraftBox(); b.text = d.text; b.images = d.images; boxes[id] = b }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { DraftStore.shared.save(now: true) }
        }
    }

    /// The observable draft of a tab (created empty on first use).
    func box(_ id: String) -> DraftBox {
        if let b = boxes[id] { return b }
        let b = DraftBox()
        boxes[id] = b
        return b
    }

    /// Called after a write to a box: the session is told someone is typing, and the draft is saved.
    func edited(_ id: String) {
        let b = box(id)
        SessionSignals.shared.draftEdited(tabId: id, isEmpty: b.text.isEmpty)
        scheduleSave()
    }

    private func snapshot() -> [String: Draft] {
        var out: [String: Draft] = [:]
        for (id, b) in boxes where !(b.text.isEmpty && b.images.isEmpty) {
            out[id] = Draft(text: b.text, images: b.images)
        }
        return out
    }

    private func scheduleSave() {
        guard !savePending else { return }
        savePending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            MainActor.assumeIsolated { self?.save(now: false) }
        }
    }

    private func save(now: Bool) {
        savePending = false
        let snap = snapshot()
        let write = {
            guard let data = try? JSONEncoder().encode(snap) else { return }
            try? FileManager.default.createDirectory(at: Self.file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: Self.file, options: .atomic)
        }
        if now { Self.io.sync(execute: write) } else { Self.io.async(execute: write) }
    }

    /// Whole-draft access for the callers that set text from elsewhere (rewind, quote, dictation).
    subscript(id: String) -> Draft {
        get {
            guard let b = boxes[id] else { return Draft() }
            return Draft(text: b.text, images: b.images)
        }
        set {
            let b = box(id)
            var changed = false
            if b.text != newValue.text { b.text = newValue.text; changed = true }
            if b.images != newValue.images { b.images = newValue.images; changed = true }
            if changed { edited(id) }
        }
    }

    func move(from old: String, to new: String) {
        guard old != new, let b = boxes.removeValue(forKey: old) else { return }
        boxes[new] = b
        scheduleSave()
    }
}

/// Counters for the test copy (`typebench`, `publishes event`): how often the composer re-evaluated
/// what it observes (`facts`) and how often that changed a view (`applies`).
@MainActor
enum ComposerProbe {
    static var facts = 0
    static var applies = 0
    static var bodies = 0
    static func reset() { facts = 0; applies = 0; bodies = 0 }
    static var summary: String { "composer_bodies=\(bodies) composer_facts=\(facts) composer_applies=\(applies)" }
}

// MARK: Plan usage

struct PlanLimit: Equatable, Sendable {
    let kind: String
    let label: String
    let percent: Double
    let resetsAt: Date?
}

struct PlanUsage: Equatable, Sendable {
    let limits: [PlanLimit]
    /// Fast mode bills usage credits; true when the account has none to spend (`extra_usage`).
    var fastModeNeedsCredits = false
    /// The limit the ring shows: the most used one (Claude.app takes the max utilization).
    var top: PlanLimit? { limits.max(by: { $0.percent < $1.percent }) }
}

// MARK: Context usage

struct ContextCategory: Equatable, Sendable, Identifiable {
    let id: String
    let name: String
    let tokens: Int
    let kind: String
}

struct ContextUsage: Equatable, Sendable {
    let categories: [ContextCategory]
    let totalTokens: Int
    let maxTokens: Int
    let percentage: Double
    let autoCompactThreshold: Int?
    let isAutoCompactEnabled: Bool
}

// MARK: Picker rows

struct PickerModel: Identifiable, Equatable {
    let id: String
    /// What `--model` / `set_model` receive.
    let value: String
    let name: String
    let isMain: Bool
    let badge: CatalogBadge?
    let selectorBadge: CatalogBadge?
    let effortLevels: [String]
    let effortBadges: [String: CatalogBadge]
    let supportsFast: Bool
    let supportsAuto: Bool
    let notice: String?
    /// Why the catalog offers this model but does not allow it now (shown on a disabled row).
    var disabledReason: String? = nil
    /// Every id this entry can be called by (catalog id, CLI value, resolved id).
    let aliases: Set<String>
}

struct PermissionModeOption: Identifiable, Equatable {
    let id: String
    let label: String
    let description: String
    let badge: String?
}

enum ComposerPicker {
    /// Labels of Claude.app's effort picker (renderer const `be`); catalog names ("Extra") are shorter.
    static func effortLabel(_ id: String) -> String {
        switch id {
        case "low": return "Low"
        case "medium": return "Medium"
        case "high": return "High"
        case "xhigh": return "Extra high"
        case "max": return "Max"
        default: return id.prefix(1).uppercased() + id.dropFirst()
        }
    }

    static func models(cli: [ModelInfo], catalog: ModelCatalog?) -> [PickerModel] {
        func cliEntry(for id: String) -> ModelInfo? {
            cli.first(where: { $0.value == id })
                ?? cli.first(where: { $0.resolvedModel == id && $0.value != "default" })
        }
        func aliases(_ id: String, _ c: ModelInfo?) -> Set<String> {
            var s: Set<String> = [id]
            if let c { s.insert(c.value); if !c.resolvedModel.isEmpty { s.insert(c.resolvedModel) } }
            // CLI aliases ("opus") that currently resolve to this id
            for m in cli where m.resolvedModel == id { s.insert(m.value) }
            return s
        }
        if let catalog {
            var out: [PickerModel] = []
            for m in catalog.models where m.section != "deprecated" {
                guard let c = cliEntry(for: m.id) else { continue }
                let levels = m.effortOptions.isEmpty
                    ? c.supportedEffortLevels
                    : m.effortOptions.map(\.id).filter { c.supportedEffortLevels.contains($0) }
                var badges: [String: CatalogBadge] = [:]
                for e in m.effortOptions { if let b = e.badge { badges[e.id] = b } }
                out.append(PickerModel(
                    id: m.id, value: m.id, name: m.name, isMain: m.section == "main",
                    badge: m.badge, selectorBadge: m.selectorBadge,
                    effortLevels: c.supportsEffort ? levels : [],
                    effortBadges: badges, supportsFast: c.supportsFastMode,
                    supportsAuto: c.supportsAutoMode, notice: m.notice, aliases: aliases(m.id, c)))
            }
            if !out.isEmpty { return out }
        }
        // No catalog: the CLI list, one row per concrete model. The CLI marks the models it puts
        // under "More models" (`overflow`); an older CLI without the flag gets the newest of each
        // family up front.
        let cliSaysOverflow = cli.contains(where: \.overflow)
        var seen = Set<String>()
        var families = Set<String>()
        var out: [PickerModel] = []
        for c in cli {
            let key = c.resolvedModel.isEmpty ? c.value : c.resolvedModel
            if c.value == "default", cli.contains(where: { $0.value != "default" && $0.resolvedModel == key }) { continue }
            guard seen.insert(key).inserted else { continue }
            let family = c.displayName.split(separator: " ").first.map(String.init) ?? c.displayName
            out.append(PickerModel(
                id: key, value: c.value, name: c.displayName,
                isMain: cliSaysOverflow ? !c.overflow : families.insert(family).inserted,
                badge: nil, selectorBadge: nil,
                effortLevels: c.supportsEffort ? c.supportedEffortLevels : [], effortBadges: [:],
                supportsFast: c.supportsFastMode, supportsAuto: c.supportsAutoMode, notice: nil,
                aliases: aliases(key, c)))
        }
        return out
    }

    static func selected(in models: [PickerModel], raw: String) -> PickerModel? {
        let r = raw.lowercased()
        return models.first(where: { $0.aliases.contains(raw) })
            ?? models.first(where: { $0.aliases.contains(where: { $0.lowercased() == r }) })
    }

    static func permissionModes(current: String, model: PickerModel?, bypassAllowed: Bool) -> [PermissionModeOption] {
        var out: [PermissionModeOption] = []
        if model?.supportsAuto ?? false {
            out.append(.init(id: "auto", label: "Auto", description: "Claude handles permission decisions", badge: "Recommended"))
        }
        out.append(.init(id: "default", label: "Manual", description: "Always ask before making changes", badge: nil))
        out.append(.init(id: "acceptEdits", label: "Accept edits", description: "Automatically accept all file edits", badge: nil))
        out.append(.init(id: "plan", label: "Plan", description: "Create a plan before making changes", badge: nil))
        if bypassAllowed || current == "bypassPermissions" {
            out.append(.init(id: "bypassPermissions", label: "Bypass permissions", description: "Accepts all permissions", badge: nil))
        }
        if current == "dontAsk" {
            out.append(.init(id: "dontAsk", label: "Don\u{2019}t ask", description: "Deny actions that aren\u{2019}t pre-approved, without prompting", badge: nil))
        }
        return out
    }

    /// Bypass is offered unless the user's own Claude settings disable it (managed policy does the same).
    static func bypassAllowed() -> Bool {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/settings.json")
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let perms = obj["permissions"] as? [String: Any] else { return true }
        return (perms["disableBypassPermissionsMode"] as? String) != "disable"
    }
}

// MARK: JSON helpers

private extension JSONValue {
    var number: Double? { if case .number(let n) = self { return n }; return nil }
    var array: [JSONValue]? { if case .array(let a) = self { return a }; return nil }
    var bool: Bool? { if case .bool(let b) = self { return b }; return nil }
}

@MainActor
private enum ComposerFlags {
    static var usageInFlight = false
    static var contextInFlight: Set<String> = []
}

// MARK: AppState: data

extension AppState {
    var pickerModels: [PickerModel] {
        ComposerPicker.models(cli: daemonInfo?.models ?? [], catalog: modelCatalog)
    }

    func selectedPickerModel(for tab: OpenTab) -> PickerModel? {
        ComposerPicker.selected(in: pickerModels, raw: tab.model)
    }

    func loadModelCatalog() {
        Task.detached(priority: .utility) {
            let cat = ModelCatalogLoader.load()
            await MainActor.run { if cat != nil || self.modelCatalog == nil { self.modelCatalog = cat } }
        }
    }

    // MARK: control requests

    private func liveSession(_ tab: OpenTab) -> String? {
        guard tab.sessionId != nil || tab.pid != nil, tab.status != .hibernated else { return nil }
        return tab.sessionId ?? tab.id
    }

    // MARK: model / effort / fast mode / permission mode

    /// A composer change on a live session goes through clauded, which applies it to the process,
    /// waits for the CLI's answer and only then remembers it for the session's next process. A
    /// change the CLI refuses goes back to what it was (unless the user changed it again since)
    /// with a toast, instead of the composer showing a value the session does not run with.
    private func applySetting(tabId: String, sid: String, field: String, value: Any, label: String,
                              current: @escaping (OpenTab) -> Bool, revert: @escaping (inout OpenTab) -> Void) {
        nonisolated(unsafe) let req: [String: Any] = ["op": "set_session_settings", "session_id": sid, field: value]
        Task {
            do {
                _ = try await client.request(req, as: JSONValue.self, timeoutSeconds: 45)
            } catch {
                if let i = tabs.firstIndex(where: { $0.id == tabId }), current(tabs[i]) { revert(&tabs[i]) }
                ToastCenter.shared.show("Couldn\u{2019}t change the \(label): \(error.localizedDescription)", error: true)
            }
        }
    }

    func setModelForActiveTab(_ value: String) {
        guard let idx = activeTabIndex else { return }
        let old = tabs[idx].model
        tabs[idx].model = value
        if let sid = liveSession(tabs[idx]) {
            applySetting(tabId: tabs[idx].id, sid: sid, field: "model", value: value, label: "model",
                         current: { $0.model == value }, revert: { $0.model = old })
        }
        // keep the effort valid for the new model
        if let m = selectedPickerModel(for: tabs[idx]), !m.effortLevels.isEmpty,
           !m.effortLevels.contains(tabs[idx].effort), let fallback = m.effortLevels.contains("high") ? "high" : m.effortLevels.last {
            setEffortForActiveTab(fallback)
        }
        if let m = selectedPickerModel(for: tabs[idx]), !m.supportsFast, tabs[idx].fastMode {
            setFastModeForActiveTab(false)
        }
    }

    func setEffortForActiveTab(_ effort: String) {
        guard let idx = activeTabIndex else { return }
        let old = tabs[idx].effort
        tabs[idx].effort = effort
        if let sid = liveSession(tabs[idx]) {
            applySetting(tabId: tabs[idx].id, sid: sid, field: "effort", value: effort, label: "effort",
                         current: { $0.effort == effort }, revert: { $0.effort = old })
        }
    }

    func setFastModeForActiveTab(_ on: Bool) {
        guard let idx = activeTabIndex else { return }
        tabs[idx].fastMode = on
        if let sid = liveSession(tabs[idx]) {
            applySetting(tabId: tabs[idx].id, sid: sid, field: "fast_mode", value: on, label: "fast mode",
                         current: { $0.fastMode == on }, revert: { $0.fastMode = !on })
        }
    }

    func setPermissionModeForActiveTab(_ mode: String) {
        guard let idx = activeTabIndex else { return }
        let old = tabs[idx].permissionMode
        tabs[idx].permissionMode = mode
        if let sid = liveSession(tabs[idx]) {
            applySetting(tabId: tabs[idx].id, sid: sid, field: "permission_mode", value: mode, label: "permission mode",
                         current: { $0.permissionMode == mode }, revert: { $0.permissionMode = old })
        }
    }

    // MARK: queue and steer

    /// Enter while a turn runs queues (`priority: later`); Cmd+Enter sends now (`priority: next`).
    func sendCurrentDraft(steerNow: Bool = false) {
        guard let idx = activeTabIndex else { return }
        let text = DraftStore.shared[tabs[idx].id].text.trimmingCharacters(in: .whitespacesAndNewlines)
        let images = DraftStore.shared[tabs[idx].id].images
        guard !text.isEmpty || !images.isEmpty else { return }
        DraftStore.shared[tabs[idx].id].text = ""
        DraftStore.shared[tabs[idx].id].images = []
        send(text: text, images: images, tabIndex: idx, steerNow: steerNow)
    }

    /// Text that does not come from the composer (a wrap-up reply, a widget's prompt): sent the
    /// same way, and the draft being typed stays as it is.
    func sendQuickPrompt(_ text: String) {
        guard let idx = activeTabIndex else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        send(text: trimmed, images: [], tabIndex: idx, steerNow: false)
    }

    private func send(text: String, images: [ImageAttachmentPayload], tabIndex idx: Int, steerNow: Bool) {
        let running = tabs[idx].status == .running || tabs[idx].status == .starting
        if images.isEmpty, runHostSlash(text, tabIndex: idx) { return }
        guard running else {
            dispatchMessage(tabIndex: idx, text: text, images: images)
            return
        }
        let uuid = UUID().uuidString.lowercased()
        if steerNow {
            appendLocalUserMessage(tabIndex: idx, text: text, images: images)
            postPrioritized(tabIndex: idx, text: text, images: images, priority: "next", uuid: uuid)
        } else {
            tabs[idx].queuedMessages.append(QueuedMessage(id: uuid, text: text, images: images, createdAt: Date()))
            postPrioritized(tabIndex: idx, text: text, images: images, priority: "later", uuid: uuid)
        }
    }

    /// "Send now" on a queued row: withdraw the queued copy and send it again as `next`.
    func sendQueuedNow(tabId: String, queuedId: String) {
        guard let idx = tabs.firstIndex(where: { $0.id == tabId }),
              let q = tabs[idx].queuedMessages.first(where: { $0.id == queuedId }) else { return }
        let sid = tabs[idx].sessionId ?? tabs[idx].id
        tabs[idx].queuedMessages.removeAll { $0.id == queuedId }
        let running = tabs[idx].status == .running || tabs[idx].status == .starting
        Task {
            _ = await cliTry(.cancelAsyncMessage, session: sid, body: ["message_uuid": queuedId])
            guard let i = self.tabs.firstIndex(where: { $0.id == tabId }) else { return }
            if running {
                self.appendLocalUserMessage(tabIndex: i, text: q.text, images: q.images)
                self.postPrioritized(tabIndex: i, text: q.text, images: q.images, priority: "next", uuid: UUID().uuidString.lowercased())
            } else {
                self.dispatchMessage(tabIndex: i, text: q.text, images: q.images)
            }
        }
    }

    /// Withdraw a queued message (`cancel_async_message`).
    func removeQueuedMessage(tabId: String, queuedId: String) {
        guard let idx = tabs.firstIndex(where: { $0.id == tabId }) else { return }
        let sid = tabs[idx].sessionId ?? tabs[idx].id
        tabs[idx].queuedMessages.removeAll { $0.id == queuedId }
        Task { _ = await cliTry(.cancelAsyncMessage, session: sid, body: ["message_uuid": queuedId]) }
    }

    func handleCommandLifecycle(sessionId: String, commandUuid: String, state: String) {
        guard let idx = tabs.firstIndex(where: { $0.sessionId == sessionId || $0.id == sessionId }),
              let q = tabs[idx].queuedMessages.first(where: { $0.id == commandUuid }) else { return }
        switch state {
        case "started":
            tabs[idx].queuedMessages.removeAll { $0.id == commandUuid }
            appendLocalUserMessage(tabIndex: idx, text: q.text, images: q.images)
        case "cancelled", "dropped", "failed":
            tabs[idx].queuedMessages.removeAll { $0.id == commandUuid }
        default:
            break
        }
    }

    private func appendLocalUserMessage(tabIndex idx: Int, text: String, images: [ImageAttachmentPayload]) {
        // The CLI's echo of this message (--replay-user-messages) may have come first.
        let want = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if tabs[idx].messages.suffix(8).contains(where: { $0.role == "user" && !$0.id.hasPrefix("local-") && Self.userText($0) == want }) { return }
        var blocks: [ContentBlock] = images.map { .image(mediaType: $0.mediaType, data: $0.data) }
        if !text.isEmpty { blocks.append(.text(text)) }
        tabs[idx].messages.append(TranscriptMessage(
            id: "local-\(UUID().uuidString)", role: "user",
            timestamp: ISO8601DateFormatter().string(from: Date()),
            model: nil, parentToolUseId: nil, blocks: blocks))
    }

    private func postPrioritized(tabIndex idx: Int, text: String, images: [ImageAttachmentPayload], priority: String, uuid: String) {
        let tab = tabs[idx]
        var req: [String: Any] = [
            "op": "send_message", "cwd": tab.cwd, "text": text,
            "images": images.map { ["media_type": $0.mediaType, "data": $0.data] },
            "model": tab.model, "effort": tab.effort, "permission_mode": tab.permissionMode,
            "fast_mode": tab.fastMode, "priority": priority, "message_uuid": uuid,
        ]
        if let sid = tab.sessionId { req["session_id"] = sid } else { req["client_tab_id"] = tab.id }
        let tabId = tab.id
        Task {
            do { _ = try await client.request(req, as: JSONValue.self) } catch {
                if let i = self.tabs.firstIndex(where: { $0.id == tabId }) {
                    self.tabs[i].queuedMessages.removeAll { $0.id == uuid }
                    self.tabs[i].errorBanner = error.localizedDescription
                }
            }
        }
    }

    // MARK: context and plan usage

    func afterTurnRefresh(tabId: String) {
        refreshContextUsage(tabId: tabId, allowProbe: false)
        refreshPlanUsage()
        HostWatch.shared.check(self)
    }

    /// `get_context_usage`. A hibernated session is answered by a short-lived resume process, so
    /// that only runs when the user asks (`allowProbe`, on ring hover or click).
    func refreshContextUsage(tabId: String, allowProbe: Bool) {
        guard let idx = tabs.firstIndex(where: { $0.id == tabId }) else { return }
        let tab = tabs[idx]
        let live = liveSession(tab)
        guard live != nil || (allowProbe && tab.sessionId != nil) else { return }
        guard !ComposerFlags.contextInFlight.contains(tabId) else { return }
        ComposerFlags.contextInFlight.insert(tabId)
        Task {
            defer { ComposerFlags.contextInFlight.remove(tabId) }
            guard let v = await cliTry(.getContextUsage, session: live ?? tab.sessionId, cwd: tab.cwd),
                  let usage = Self.parseContext(v) else { return }
            self.contextUsage[tabId] = usage
            if let i = self.tabs.firstIndex(where: { $0.id == tabId }) {
                self.tabs[i].contextTokens = UInt64(max(0, usage.totalTokens))
            }
        }
    }

    static func parseContext(_ v: JSONValue) -> ContextUsage? {
        guard let cats = v["categories"]?.array, let total = v["totalTokens"]?.number,
              let maxT = (v["rawMaxTokens"] ?? v["maxTokens"])?.number else { return nil }
        let categories = cats.compactMap { c -> ContextCategory? in
            guard let name = c["name"]?.stringValue, let t = c["tokens"]?.number else { return nil }
            return ContextCategory(id: c["id"]?.stringValue ?? name, name: name, tokens: Int(t), kind: c["kind"]?.stringValue ?? "used")
        }
        return ContextUsage(
            categories: categories, totalTokens: Int(total), maxTokens: Int(maxT),
            percentage: v["percentage"]?.number ?? (maxT > 0 ? total / maxT * 100 : 0),
            autoCompactThreshold: v["autoCompactThreshold"]?.number.map(Int.init),
            isAutoCompactEnabled: v["isAutoCompactEnabled"]?.bool ?? false)
    }

    /// `get_usage`: plan windows (5-hour, weekly...). Account level, so any process answers it.
    ///
    /// With no live session the daemon answers by starting a whole CLI process (measured
    /// 2026-12-03: 8 s and a node process at every app start). So the last answer is kept on disk:
    /// at start it is shown at once, and the process is only started when that answer is older
    /// than ten minutes, three seconds after the first paint instead of inside it. A live session
    /// answers in milliseconds and keeps the number current through rate-limit events.
    func refreshPlanUsage(startup: Bool = false) {
        guard !ComposerFlags.usageInFlight else { return }
        if startup, let c = Self.cachedPlanUsage() {
            if planUsage == nil { planUsage = c.usage }
            if c.age < 600 { return }
        }
        ComposerFlags.usageInFlight = true
        let live = tabs.first(where: { liveSession($0) != nil }).flatMap { liveSession($0) }
        Task {
            defer { ComposerFlags.usageInFlight = false }
            if startup && live == nil { try? await Task.sleep(nanoseconds: 3_000_000_000) }
            guard let v = await cliTry(.getUsage, session: live),
                  let usage = Self.parsePlanUsage(v) else { return }
            self.planUsage = usage
            if let data = try? JSONEncoder().encode(v) {
                Prefs.store.set(data, forKey: "planUsageRaw.v1")
                Prefs.store.set(Date().timeIntervalSince1970, forKey: "planUsageAt.v1")
            }
        }
    }

    /// The last `get_usage` answer, if it is younger than six hours (the longest window shown).
    private static func cachedPlanUsage() -> (usage: PlanUsage, age: TimeInterval)? {
        let at = Prefs.store.double(forKey: "planUsageAt.v1")
        guard at > 0, let data = Prefs.store.data(forKey: "planUsageRaw.v1"),
              let v = try? JSONDecoder().decode(JSONValue.self, from: data),
              let usage = parsePlanUsage(v) else { return nil }
        let age = Date().timeIntervalSince1970 - at
        return age < 6 * 3600 ? (usage, age) : nil
    }

    static func parsePlanUsage(_ v: JSONValue) -> PlanUsage? {
        guard let rl = v["rate_limits"], case .object = rl else { return nil }
        func date(_ s: String?) -> Date? {
            guard let s else { return nil }
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return f.date(from: s) ?? ISO8601DateFormatter().date(from: s)
        }
        var limits: [PlanLimit] = []
        for l in rl["limits"]?.array ?? [] {
            guard let kind = l["kind"]?.stringValue, let pct = (l["percent_precise"] ?? l["percent"])?.number else { continue }
            let label: String
            switch kind {
            case "session": label = "5-hour limit"
            case "weekly_all": label = "Weekly \u{00B7} all models"
            default:
                let product = l["scope"]?["model"]?["display_name"]?.stringValue
                    ?? l["scope"]?["surface"]?["display_name"]?.stringValue
                label = product.map { l["group"]?.stringValue == "weekly" ? "Weekly \u{00B7} \($0)" : $0 } ?? "Usage"
            }
            limits.append(PlanLimit(kind: kind, label: label, percent: pct, resetsAt: date(l["resets_at"]?.stringValue)))
        }
        if limits.isEmpty {
            for (key, kind, label) in [("five_hour", "session", "5-hour limit"), ("seven_day", "weekly_all", "Weekly \u{00B7} all models")] {
                if let w = rl[key], let pct = w["utilization"]?.number {
                    limits.append(PlanLimit(kind: kind, label: label, percent: pct, resetsAt: date(w["resets_at"]?.stringValue)))
                }
            }
        }
        let extra = rl["extra_usage"]
        let needsCredits = extra != nil && extra?["is_enabled"]?.bool != true
            && (extra?["credits_can_pay"]?.stringValue ?? "no") == "no"
        return limits.isEmpty ? nil : PlanUsage(limits: limits, fastModeNeedsCredits: needsCredits)
    }

    /// `rate_limit_event` after a turn (or synthetic rate-limit error record): updates plan windows
    /// and notifies `AutoResumeStore` when `status == "rejected"`.
    func handleRateLimitEvent(_ info: JSONValue, sessionId: String? = nil) {
        if case .object(let windows)? = info["unifiedWindows"] {
            var limits = planUsage?.limits ?? []
            for (name, w) in windows {
                guard let u = w["utilization"]?.number else { continue }
                let kind = name == "five_hour" ? "session" : (name == "seven_day" ? "weekly_all" : nil)
                guard let kind else { continue }
                let label = kind == "session" ? "5-hour limit" : "Weekly \u{00B7} all models"
                let reset = w["resetsAt"]?.number.map { Date(timeIntervalSince1970: $0) }
                let updated = PlanLimit(kind: kind, label: label, percent: u * 100, resetsAt: reset)
                if let i = limits.firstIndex(where: { $0.kind == kind }) { limits[i] = updated } else { limits.append(updated) }
            }
            if !limits.isEmpty { planUsage = PlanUsage(limits: limits, fastModeNeedsCredits: planUsage?.fastModeNeedsCredits ?? false) }
        }
        if let sid = sessionId, !sid.isEmpty {
            AutoResumeStore.shared.recordRateLimit(sessionId: sid, info: info, fallbackResetsAt: nextKnownResetDate(for: sid))
        }
    }
}
