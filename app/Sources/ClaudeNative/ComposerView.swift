import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

// MARK: - The composer on AppKit
//
// The message input at the bottom of a chat: text view, attachments, + menu, slash and @ menus, the
// model / mode / usage controls, mic, send and stop. It used to be a SwiftUI view around one NSTextView
// and every keystroke re-evaluated all of it (docs/perf/appkit-composer.md has the numbers). Now it is
// one NSView that observes exactly what it draws, each piece through `Observe.values`:
//   the open tab's model, effort, mode, status, cwd   -> `readTabFacts` (compared, applied if changed)
//   plan and context usage for the ring               -> `readRing`
//   the model list the pickers show                   -> daemonInfo, modelCatalog
//   this tab's draft text and images                  -> `DraftBox` (a typed key writes it, so the
//                                                        echo is recognised and ignored)
//   the files of an `@` query                         -> autocompleteFiles
// A keystroke touches the text view, the draft box, and the few views whose content depends on the
// text (placeholder, send button, popup list); nothing else is re-evaluated.

/// SwiftUI's side: one representable, sized by the AppKit view.
struct ComposerView: View {
    @Environment(AppState.self) private var state
    let tabId: String
    /// Bumped when the composer's height changes, so the layout asks for the new size.
    @State private var revision = 0

    var body: some View {
        ComposerRepresentable(state: state, tabId: tabId, revision: revision) { revision &+= 1 }
    }
}

private struct ComposerRepresentable: NSViewRepresentable {
    let state: AppState
    let tabId: String
    let revision: Int
    let onHeight: () -> Void

    func makeNSView(context: Context) -> ComposerHostView {
        let v = ComposerHostView(state: state, tabId: tabId)
        v.onHeightChange = onHeight
        return v
    }

    func updateNSView(_ v: ComposerHostView, context: Context) {
        v.onHeightChange = onHeight
        v.bind(tabId: tabId)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ComposerHostView, context: Context) -> CGSize? {
        let w = proposal.width.map { $0.isFinite ? $0 : 600 } ?? 600
        return CGSize(width: w, height: nsView.height(forWidth: w))
    }

    static func dismantleNSView(_ v: ComposerHostView, coordinator: ()) { v.teardown() }
}

/// The two keys of the queue-vs-steer pair while a turn runs.
enum ComposerKeys {
    /// Claude.app's "Enter starts a new line" preference (`cmdEnterSends`): Enter inserts a newline
    /// and Cmd+Enter sends. UserDefaults key `composer.cmdEnterSends`.
    static var cmdEnterSends: Bool { Prefs.store.bool(forKey: "composer.cmdEnterSends") }
    /// Queue for later (`priority: later`).
    static var queue: String { cmdEnterSends ? "\u{2318}\u{21B5}" : "\u{21B5}" }
    /// Send now, into the running turn (`priority: next`).
    static let send = "\u{2318}\u{21B5}"
}

// MARK: - Facts the composer draws

private struct TabFacts: Equatable {
    var exists = false
    var isEmptyNewSession = false
    var hasMessages = false
    var running = false
    var cwd = ""
    var model = ""
    var effort = ""
    var fast = false
    var permission = ""
}

private struct PickerFacts: Equatable {
    var modelName = ""
    var effortLabel: String?
    var fastLabel = false
    var badge: String?
    var badgeWarning = false
    var permissionLabel = ""
    var plan = false
}

private struct RingFacts: Equatable {
    var percent = 0.0
    var title = "Usage"
    var sub: String?
}

// MARK: - Host view

@MainActor
final class ComposerHostView: CView, ComposerMenuContext, NSTextViewDelegate, NSPopoverDelegate {
    let state: AppState
    private(set) var tabId: String
    var onHeightChange: (() -> Void)?
    var currentTab: OpenTab? { state.tabs.first { $0.id == tabId } }

    // Draft
    private var box: DraftBox
    private var gen = 0
    private var lastWritten = ""
    private var historyIndex: Int?
    private let auto = ComposerAutocomplete()

    // Facts
    private var tabFacts = TabFacts()
    private var picker = PickerFacts()
    private var ringFacts = RingFacts()
    private var hasContent = false
    private var isFocused = false { didSet { if oldValue != isFocused { styleCard() } } }
    private var cardHovering = false { didSet { if oldValue != cardHovering { styleCard() } } }
    private var textH: CGFloat = 26 // zoom:raw
    private var cancellables = Set<AnyCancellable>()

    // Views: card
    private let card = CView()
    private let ringView = CView()
    private let strip = NSScrollView()
    private let stripDoc = CView()
    private let plus = CButton()
    private let scroll = NSScrollView()
    private let tv = NativeComposerNSTextView()
    private let hint = CLabel("", role: .caption, color: ClaudeTheme.textSecondaryNS)
    private let action = CButton()
    private let actionIcon = CIcon(glyph: .arrowReturn, px: 20, fallback: "return.left", color: ClaudeTheme.textPrimaryNS)
    private let mic = CButton()
    // Ghost buttons ink their icon text-primary in Claude.app (`chat-input-attach`, the dictate button).
    private let micIcon = CIcon(glyph: .microphone, px: 16, fallback: "mic", color: ClaudeTheme.textPrimaryNS)
    private let spinner = NSProgressIndicator()
    private var parityProbe: ProbeNSView?

    // Views: popups (above the card)
    private let popup = CSurface(radius: 12.z, shadowRadius: 18.z, shadowY: -4.z)
    private let popupScroll = NSScrollView()
    private let popupList = CListView()
    private let descCard = CSurface(radius: 10.z, shadowRadius: 14.z, shadowY: -2.z)
    private let descLabel = CLabel("", role: .footnote, color: ClaudeTheme.textBodyNS)

    // Views: footer
    private let envLeft = CView()
    private let envFolder = CButton()
    private let envFolderLabel = CLabel("", role: .footnote, color: ClaudeTheme.textSecondaryNS)
    private let envComputerLabel = CLabel("This computer", role: .footnote, color: ClaudeTheme.textSecondaryNS)
    private let meter = CMeter()
    private let modelTrigger = CButton()
    private let modelName = CLabel("", role: .footnote, color: ClaudeTheme.textPrimaryNS)
    private let effortLabel = CLabel("", role: .footnote, color: ClaudeTheme.textSecondaryNS)
    private let fastLabel = CLabel("Fast", role: .footnote, color: ClaudeTheme.textSecondaryNS)
    private var badgeView: CBadge?
    private let permTrigger = CButton()
    private let permLabel = CLabel("", role: .footnote, color: ClaudeTheme.textPrimaryNS)
    private let ringButton = CButton()
    private let usageRing = CUsageRing()

    // Menus
    private var openedMenu: (kind: ComposerMenuKind, view: ComposerMenuView, trigger: CButton)?
    private var monitor: Any?
    private var plusPopover: NSPopover?
    enum ComposerMenuKind { case model, permission, ring }
    private var wantRefocus = false
    private static var refocusNext = false

    private var dictationId: String { "composer:\(tabId)" }

    // MARK: Init

    init(state: AppState, tabId: String) {
        self.state = state
        self.tabId = tabId
        self.box = DraftStore.shared.box(tabId)
        super.init(frame: .zero)
        buildViews()
        startObservers()
        bindDraft()
        applyTab(readTabFacts(), force: true)
        applyRing(readRing())
        ParityProbeHook.install(on: self, card: card, set: { [weak self] p in self?.parityProbe = p })
        applyTestOpen()
    }
    required init?(coder: NSCoder) { fatalError() }

    /// A tab switch: same view, another draft.
    func bind(tabId new: String) {
        guard new != tabId else { return }
        closeMenu()
        closePlus()
        tabId = new
        box = DraftStore.shared.box(new)
        historyIndex = nil
        auto.reset()
        bindDraft()
        applyTab(readTabFacts(), force: true)
        applyRing(readRing())
        refreshPopup()
    }

    func teardown() {
        closeMenu()
        closePlus()
        gen += 1
        cancellables.removeAll()
        Self.refocusNext = wantRefocus
    }

    // MARK: Build

    private func buildViews() {
        // Card: surface fill, continuous corners, soft shadow; the ring is a separate view over it.
        card.fill = ClaudeTheme.bg000NS
        card.radius = DT.L.cdsRadiusComposer
        card.layer?.masksToBounds = false
        card.layer?.shadowColor = NSColor.black.cgColor
        card.layer?.shadowRadius = 10.z
        addSubview(card)
        ringView.layer?.cornerCurve = .continuous
        card.addSubview(ringView)

        // Image strip.
        strip.drawsBackground = false
        strip.hasHorizontalScroller = false
        strip.hasVerticalScroller = false
        strip.horizontalScrollElasticity = .none
        strip.verticalScrollElasticity = .none
        strip.documentView = stripDoc
        strip.isHidden = true
        card.addSubview(strip)

        // + button.
        plus.radius = DT.L.cdsRadius
        let plusIcon = CIcon(glyph: .add, px: 16, fallback: "plus", color: ClaudeTheme.textPrimaryNS)
        plus.addSubview(plusIcon)
        plus.onLayout = { b in plusIcon.frame = b.bounds }
        plus.onClick = { [weak self] in self?.togglePlus() }
        plus.setAccessibilityLabel("Add")
        card.addSubview(plus)

        // Text view.
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        tv.delegate = self
        tv.font = ClaudeFonts.nsFont(size: ClaudeType.prose.size, cssWeight: 400)
        tv.isRichText = false
        tv.allowsUndo = true
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.drawsBackground = false
        tv.textContainerInset = NSSize(width: 2.z, height: 3.z)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        tv.registerForDraggedTypes([.fileURL, .png, .tiff])
        tv.onHasPopup = { [weak self] in self?.auto.isOpen ?? false }
        tv.onSend = { [weak self] in self?.send(steer: false) }
        tv.onSteer = { [weak self] in self?.send(steer: true) }
        tv.onMoveSelection = { [weak self] d in self?.moveSelection(d) }
        tv.onDismissPopup = { [weak self] in self?.dismissPopup() }
        tv.onFocusChanged = { [weak self] f in self?.isFocused = f }
        tv.onPasteImage = { [weak self] data in self?.attachImage(data, filename: nil) }
        tv.onDropFiles = { [weak self] urls in self?.handleDroppedFiles(urls) }
        tv.onHistory = { [weak self] d in self?.stepHistory(d) ?? false }
        scroll.documentView = tv
        card.addSubview(scroll)

        // Right group.
        hint.mode = .byTruncatingTail
        card.addSubview(hint)
        action.radius = DT.L.cdsRadius
        action.addSubview(actionIcon)
        action.onLayout = { [weak self] b in self?.actionIcon.frame = b.bounds }
        action.onClick = { [weak self] in self?.actionClicked() }
        card.addSubview(action)
        mic.radius = DT.L.cdsRadius
        mic.addSubview(micIcon)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.isHidden = true
        mic.addSubview(spinner)
        mic.onLayout = { [weak self] b in
            guard let self else { return }
            self.micIcon.frame = b.bounds
            let s = 16.z
            self.spinner.frame = NSRect(x: (b.bounds.width - s) / 2, y: (b.bounds.height - s) / 2, width: s, height: s)
        }
        mic.onClick = { [weak self] in self?.micClicked() }
        card.addSubview(mic)

        // Popups.
        popup.border = ClaudeTheme.borderMediumNS
        popupScroll.drawsBackground = false
        popupScroll.hasVerticalScroller = true
        popupScroll.autohidesScrollers = true
        popupScroll.borderType = .noBorder
        popupScroll.documentView = popupList
        popup.addSubview(popupScroll)
        popup.isHidden = true
        popupList.onPick = { [weak self] i in self?.pickPopup(i) }
        popupList.onHighlight = { [weak self] i in self?.highlightChanged(i) }
        addSubview(popup)
        descCard.border = ClaudeTheme.borderMediumNS
        descCard.addSubview(descLabel)
        descLabel.wraps = true
        descLabel.lineSpacing = 2.5.z
        descCard.isHidden = true
        addSubview(descCard)

        // Footer.
        let laptop = CIcon(glyph: .laptop, px: 16, fallback: "laptopcomputer", color: ClaudeTheme.textSecondaryNS)
        let chev1 = CIcon(glyph: .caretDown, px: 12, fallback: "chevron.down", color: ClaudeTheme.textSecondaryNS)
        envLeft.addSubview(laptop); envLeft.addSubview(envComputerLabel); envLeft.addSubview(chev1)
        let folder = CIcon(glyph: .folder, px: 16, fallback: "folder", color: ClaudeTheme.textSecondaryNS)
        let chev2 = CIcon(glyph: .caretDown, px: 12, fallback: "chevron.down", color: ClaudeTheme.textSecondaryNS)
        envFolder.addSubview(folder); envFolder.addSubview(envFolderLabel); envFolder.addSubview(chev2)
        envFolder.radius = DT.L.cdsRadius
        envFolder.onClick = { [weak self] in self?.state.pickFolderForNewTab() }
        envLeft.addSubview(envFolder)
        envLeft.isHidden = true
        addSubview(envLeft)
        addSubview(meter)

        modelTrigger.style = .trigger
        modelTrigger.radius = 6.z
        [modelName, effortLabel, fastLabel].forEach { modelTrigger.addSubview($0) }
        modelTrigger.onClick = { [weak self] in self?.toggleMenu(.model) }
        modelTrigger.setAccessibilityHelp("Model")
        addSubview(modelTrigger)
        permTrigger.style = .trigger
        permTrigger.radius = 6.z
        permTrigger.addSubview(permLabel)
        permTrigger.onClick = { [weak self] in self?.toggleMenu(.permission) }
        permTrigger.setAccessibilityHelp("Permission mode")
        addSubview(permTrigger)
        ringButton.style = .trigger
        ringButton.radius = 6.z
        ringButton.addSubview(usageRing)
        ringButton.onLayout = { [weak self] b in self?.usageRing.frame = b.bounds }
        ringButton.onClick = { [weak self] in self?.toggleMenu(.ring) }
        addSubview(ringButton)

        // The card's hover state (ring colour) and a click anywhere on it focuses the text.
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        card.addTrackingArea(area)
        styleCard()
    }

    override func mouseEntered(with event: NSEvent) { cardHovering = true }
    override func mouseExited(with event: NSEvent) { cardHovering = false }
    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if card.frame.contains(p) { window?.makeFirstResponder(tv) } else { super.mouseDown(with: event) }
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: Card style

    /// `--cmp-ring`: inset ring in dark (`--cds-ring-inner` 1px), outside ring in light
    /// (`--cds-ring-outer` 1px); focus and hover switch the colour to `--cds-border-strong`.
    /// Shadow: 0 0.25rem 1.25rem black at 3.5% (7.5% focused).
    private func styleCard() {
        let strong = isFocused || cardHovering
        ringView.border = strong ? DT.C.cdsBorderStrongNS : DT.C.cdsRingColorNS
        ringView.borderWidth = DT.L.cdsRingInner
        card.layer?.shadowOpacity = isFocused ? 0.075 : 0.035
        updateRingFrame()
    }

    private func updateRingFrame() {
        let r = DT.L.cdsRadiusComposer, w = DT.L.cdsRingInner
        if effectiveAppearance.isDark {
            ringView.frame = card.bounds
            ringView.radius = r
        } else {
            ringView.frame = card.bounds.insetBy(dx: -w, dy: -w)
            ringView.radius = r + w / 2
        }
    }

    override func appearanceDidChange() { updateRingFrame(); styleCard() }

    // MARK: Facts

    private func readTabFacts() -> TabFacts {
        ComposerProbe.facts += 1
        guard let i = state.tabs.firstIndex(where: { $0.id == tabId }) else { return TabFacts() }
        let t = state.tabs[i]
        return TabFacts(
            exists: true,
            isEmptyNewSession: !t.transcript.hasMessages && t.streamingBlocks.isEmpty && t.sessionId == nil,
            hasMessages: t.transcript.hasMessages,
            running: t.status == .running || t.status == .starting,
            cwd: t.cwd, model: t.model, effort: t.effort, fast: t.fastMode, permission: t.permissionMode)
    }

    private func readRing() -> RingFacts {
        ComposerProbe.facts += 1
        if let top = state.planUsage?.top {
            let pct = Int(top.percent.rounded())
            let title = top.kind == "session" ? "\(pct)% of 5-hour limit" : "\(top.label): \(pct)%"
            return RingFacts(percent: top.percent, title: title, sub: top.resetsAt.map { UsageCard.resetLabel($0) })
        }
        if let c = state.contextUsage[tabId] {
            return RingFacts(percent: c.percentage, title: "Context window: \(Int(c.percentage.rounded()))%",
                             sub: UsageCard.autoCompactHint(c) ?? "\(UsageCard.compact(c.totalTokens)) of \(UsageCard.compact(c.maxTokens))")
        }
        return RingFacts(percent: 0, title: "Usage", sub: nil)
    }

    private func startObservers() {
        Observe.values({ [weak self] in self?.readTabFacts() ?? TabFacts() }) { [weak self] f in self?.applyTab(f, force: false) }
        Observe.values({ [weak self] in self?.readRing() ?? RingFacts() }) { [weak self] f in self?.applyRing(f) }
        // The picker lists come from the CLI's model list and the catalog: rarely written.
        Observe.values({ [weak self] () -> Int in
            guard let s = self else { return 0 }
            _ = s.state.daemonInfo; _ = s.state.modelCatalog
            return 0
        }) { [weak self] _ in
            guard let self, self.tabFacts.exists else { return }
            self.refreshPicker()
        }
        Observe.values({ [weak self] () -> Int in self?.state.autocompleteFiles.count ?? 0 }) { [weak self] _ in
            guard let self, self.auto.kind == .file else { return }
            self.auto.refreshMentions(state: self.state, sessionId: self.currentTab?.sessionId)
            self.refreshPopup()
        }
        let dict = Dictation.shared
        dict.$phase.combineLatest(dict.$owner)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.dictationChanged() }
            .store(in: &cancellables)
        dict.$levels
            .receive(on: DispatchQueue.main)
            .sink { [weak self] l in
                guard let self, self.isDictating else { return }
                self.meter.levels = l
            }
            .store(in: &cancellables)
        HostUI.shared.$composerRequest.compactMap { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] req in
                guard let self, self.state.activeTab?.id == self.tabId, req.tabId == self.tabId else { return }
                self.closeMenu()
                switch req.kind {
                case .model, .effort: self.openMenu(.model, effort: req.kind == .effort)
                case .ring: self.openMenu(.ring)
                default: break
                }
            }
            .store(in: &cancellables)
        HostUI.shared.$permissionPickerTick.dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.state.activeTab?.id == self.tabId else { return }
                self.closeMenu()
                self.openMenu(.permission)
            }
            .store(in: &cancellables)
    }

    private func applyTab(_ f: TabFacts, force: Bool) {
        guard force || f != tabFacts else { return }
        let ownsPicker = f.model != tabFacts.model || f.effort != tabFacts.effort || f.fast != tabFacts.fast || f.permission != tabFacts.permission || force
        tabFacts = f
        ComposerProbe.applies += 1
        if ownsPicker { refreshPicker() }
        updatePlaceholder()
        updateRightGroup()
        envFolderLabel.text = URL(fileURLWithPath: f.cwd).lastPathComponent
        envLeft.isHidden = !f.isEmptyNewSession
        setNeedsLayoutAndMeasure()
        if let openedMenu { openedMenu.view.rebuild(); menuResized() }
    }

    private func refreshPicker() {
        guard let tab = currentTab else { return }
        let models = state.pickerModels
        let sel = ComposerPicker.selected(in: models, raw: tab.model)
        var p = PickerFacts()
        p.modelName = sel?.name ?? state.daemonInfo?.models.first(where: { $0.value == tab.model })?.displayName ?? tab.model
        if let sel, !sel.effortLevels.isEmpty { p.effortLabel = ComposerPicker.effortLabel(tab.effort) }
        p.fastLabel = tab.fastMode && sel?.supportsFast == true
        p.badge = sel?.selectorBadge?.message
        p.badgeWarning = sel?.selectorBadge?.variant == "warning"
        p.permissionLabel = ComposerPicker.permissionModes(current: tab.permissionMode, model: sel, bypassAllowed: ComposerPicker.bypassAllowed())
            .first(where: { $0.id == tab.permissionMode })?.label ?? tab.permissionMode
        p.plan = tab.permissionMode == "plan"
        guard p != picker || modelName.text.isEmpty else { return }
        picker = p
        modelName.text = p.modelName
        effortLabel.text = p.effortLabel ?? ""
        badgeView?.removeFromSuperview()
        badgeView = p.badge.map { CBadge($0, warning: p.badgeWarning) }
        if let b = badgeView { modelTrigger.addSubview(b) }
        permLabel.text = p.permissionLabel
        permLabel.color = p.plan ? ClaudeTheme.planAccentNS : ClaudeTheme.textPrimaryNS
        needsLayout = true
    }

    private func applyRing(_ r: RingFacts) {
        guard r != ringFacts || usageRing.percent < 0 else { return }
        ringFacts = r
        ComposerProbe.applies += 1
        usageRing.set(percent: r.percent, animated: window != nil)
        ringButton.tip = CTip(text: r.title, detail: r.sub)
        if openedMenu?.kind == .ring { openedMenu?.view.rebuild() }
    }

    // MARK: Draft

    private func bindDraft() {
        gen += 1
        let g = gen
        let b = box
        Observe.values({ [weak self] () -> String in
            guard let self, g == self.gen else { return "" }
            return b.text
        }) { [weak self] t in
            guard let self, g == self.gen else { return }
            self.externalText(t)
        }
        Observe.values({ [weak self] () -> Int in
            guard let self, g == self.gen else { return 0 }
            return b.images.count
        }) { [weak self] _ in
            guard let self, g == self.gen else { return }
            self.imagesChanged()
        }
    }

    /// The draft changed somewhere else (history, a quote, dictation, a rewind, a sent message):
    /// the field follows. A typed key wrote the same string, so it returns here as a no-op.
    private func externalText(_ t: String) {
        guard t != lastWritten || (tv.string != t) else { return }
        lastWritten = t
        if tv.string != t {
            tv.string = t
            tv.setSelectedRange(NSRange(location: (t as NSString).length, length: 0))
        }
        if t.isEmpty { auto.close(); refreshPopup() }
        textChanged(typed: false)
    }

    func textDidChange(_ notification: Notification) {
        let s = tv.string
        lastWritten = s
        box.text = s
        DraftStore.shared.edited(tabId)
        historyIfTyped()
        auto.dismissedSlashAt = auto.dismissedSlashAt   // (kept by `update`)
        if let q = auto.update(for: s, state: state, sessionId: currentTab?.sessionId) {
            Task { await state.fetchAutocompleteFiles(query: q) }
        }
        refreshPopup()
        textChanged(typed: true)
    }

    private func historyIfTyped() {}

    private func textChanged(typed: Bool) {
        let has = computeHasContent()
        if has != hasContent { hasContent = has; updateRightGroup() }
        tv.needsDisplay = tv.string.isEmpty || tv.needsDisplay
        let h = measureTextHeight()
        if abs(h - textH) > 1 { textH = h; setNeedsLayoutAndMeasure() }
    }

    private func computeHasContent() -> Bool {
        if !box.images.isEmpty { return true }
        return box.text.contains { !$0.isWhitespace && !$0.isNewline }
    }

    private func measureTextHeight() -> CGFloat {
        guard let tc = tv.textContainer, let lm = tv.layoutManager else { return 26 }
        lm.ensureLayout(for: tc)
        let h = ceil(lm.usedRect(for: tc).height) + 8
        return min(160, max(26, h))
    }

    // MARK: Placeholder, right group

    private var isDictating: Bool {
        Dictation.shared.owner == dictationId && Dictation.shared.phase == .listening
    }

    private func placeholder() -> String {
        if isDictating { return "Listening\u{2026}" }
        if tabFacts.running { return "\(ComposerKeys.queue) to queue" }
        if tabFacts.isEmptyNewSession { return "Describe something to build, change, or fix" }
        if tabFacts.hasMessages { return "Type / for commands" }
        return "Describe a task or ask a question"
    }

    private func updatePlaceholder() {
        let p = placeholder()
        if tv.placeholderText != p { tv.placeholderText = p; tv.needsDisplay = true }
    }

    private func updateRightGroup() {
        let running = tabFacts.running
        let has = hasContent
        hint.text = running && has ? "\(ComposerKeys.send) to send, \(ComposerKeys.queue) to queue for later" : ""
        hint.isHidden = hint.text.isEmpty
        if running && !has {
            actionIcon.glyph = .stopFilled; actionIcon.px = 20; actionIcon.symbol = "stop.fill"
            action.tip = CTip(text: "Stop generating", shortcut: "Esc")
            action.setAccessibilityLabel("Stop generating")
            action.isHidden = false
        } else if has {
            actionIcon.glyph = .arrowReturn; actionIcon.px = 20; actionIcon.symbol = "return.left"
            action.tip = CTip(text: running ? "Queue message" : "Send message", shortcut: ComposerKeys.queue)
            action.setAccessibilityLabel(running ? "Queue message" : "Send message")
            action.isHidden = false
        } else {
            action.isHidden = true
        }
        actionIcon.needsDisplay = true
        updatePlaceholder()
        setNeedsLayoutAndMeasure()
    }

    private func actionClicked() {
        if tabFacts.running && !hasContent { state.interruptActiveTab() } else { state.sendCurrentDraft() }
    }

    // MARK: Dictation

    private func dictationChanged() {
        let dict = Dictation.shared
        let mine = dict.owner == dictationId
        let phase = mine ? dict.phase : .idle
        let busy = phase == .starting || phase == .finishing
        spinner.isHidden = !busy
        if busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        micIcon.isHidden = busy
        micIcon.glyph = phase == .listening ? .microphoneFilled : .microphone
        micIcon.symbol = phase == .listening ? "mic.fill" : "mic"
        micIcon.color = phase == .listening ? DT.C.cdsTextAccentNS : ClaudeTheme.textSecondaryNS.withAlphaComponent(0.85)
        micIcon.needsDisplay = true
        mic.baseFill = phase == .listening ? DT.C.cdsTextAccentNS.withAlphaComponent(0.14) : nil
        mic.isEnabled = dict.phase == .idle || mine
        let label: String
        switch phase {
        case .idle: label = "Dictate"
        case .starting: label = "Starting dictation\u{2026}"
        case .listening: label = "Finish dictating"
        case .finishing: label = "Finishing dictation\u{2026}"
        }
        mic.tip = CTip(text: label, shortcut: "\u{2318}D")
        mic.setAccessibilityLabel(label)
        meter.isHidden = !isDictating
        if isDictating { meter.levels = dict.levels }
        updatePlaceholder()
        needsLayout = true
    }

    private func micClicked() {
        let id = tabId
        Dictation.shared.toggle(Dictation.Target(
            id: dictationId, cwd: currentTab?.cwd ?? "",
            get: { DraftStore.shared[id].text },
            set: { DraftStore.shared[id].text = $0 }))
    }

    // MARK: Sending, keys

    private func send(steer: Bool) {
        if !steer, auto.isOpen { acceptHighlighted(); return }
        auto.close()
        refreshPopup()
        state.sendCurrentDraft(steerNow: steer)
    }

    private func moveSelection(_ delta: Int) {
        guard auto.isOpen else { return }
        auto.highlighted = (auto.highlighted + delta + auto.count) % auto.count
        popupList.highlighted = auto.highlighted
        popupList.scrollToHighlighted()
        updateDescription()
        needsLayout = true
    }

    private func dismissPopup() {
        if auto.kind == .slash { auto.dismissedSlashAt = ComposerAutocomplete.slashTriggerStart(in: box.text) }
        auto.close()
        refreshPopup()
    }

    private func acceptHighlighted() {
        guard let t = auto.accepted(in: box.text) else { return }
        setDraft(t)
        auto.close()
        refreshPopup()
    }

    private func pickPopup(_ i: Int) {
        guard let t = auto.accepted(index: i, in: box.text) else { return }
        setDraft(t)
        auto.close()
        refreshPopup()
        window?.makeFirstResponder(tv)
    }

    private func highlightChanged(_ i: Int) {
        auto.highlighted = i
        updateDescription()
        needsLayout = true
    }

    /// Writes the draft from code: the field, the box and the derived state.
    private func setDraft(_ t: String) {
        box.text = t
        DraftStore.shared.edited(tabId)
        externalText(t)
    }

    // MARK: History

    /// Earlier prompts of this session, newest last (the text the user sent, as the feed shows it).
    private func promptHistory() -> [String] {
        guard let tab = currentTab else { return [] }
        let feed = FeedRowsCache.shared.rows(tabId: tab.id, messages: tab.messages, streaming: StreamText.shared.merged(tabId: tab.id, tab.streamingBlocks), viewMode: state.transcriptViewMode)
        return feed.rows.compactMap { row in
            guard case .userMessage(_, let prompt, _) = row else { return nil }
            let t = prompt.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
    }

    /// Up from an empty draft recalls the last prompt, further Up goes back, Down returns and
    /// finally restores the empty draft. Typing over a recalled prompt leaves history mode.
    private func stepHistory(_ delta: Int) -> Bool {
        let hist = promptHistory()
        let current = box.text
        if historyIndex == nil {
            guard delta < 0, current.isEmpty, !hist.isEmpty else { return false }
            historyIndex = hist.count - 1
        } else if let i = historyIndex {
            guard hist.indices.contains(i), hist[i] == current else { historyIndex = nil; return false }
            let n = i + delta
            if n >= hist.count { historyIndex = nil; setDraft(""); return true }
            historyIndex = min(max(n, 0), hist.count - 1)
        }
        if let i = historyIndex { setDraft(hist[i]) }
        return true
    }

    // MARK: Attachments

    private func attachImage(_ data: Data, filename: String?) {
        let id = tabId
        ImagePrep.prepare(data, filename: filename) { if let p = $0 {
            DraftStore.shared.box(id).images.append(p)
            DraftStore.shared.edited(id)
        } }
    }

    private func handleDroppedFiles(_ urls: [URL]) {
        guard state.activeTabIndex != nil else { return }
        for url in urls {
            if (UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) ?? false),
               let data = try? Data(contentsOf: url) {
                attachImage(data, filename: url.lastPathComponent)
            } else {
                var t = box.text
                if !t.isEmpty && !t.hasSuffix(" ") { t.append(" ") }
                t.append("@\(url.path) ")
                setDraft(t)
            }
        }
    }

    private func removeImage(at index: Int) {
        guard index < box.images.count else { return }
        box.images.remove(at: index)
        DraftStore.shared.edited(tabId)
    }

    private func pickImageFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .webP, .gif, .item]
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK { handleDroppedFiles(panel.urls) }
    }

    private var tileSlots: [ImageSlot] = []

    private func imagesChanged() {
        let imgs = box.images
        let had = !strip.isHidden
        tileSlots.forEach { $0.removeFromSuperview() }
        tileSlots = []
        strip.isHidden = imgs.isEmpty
        for (i, img) in imgs.enumerated() {
            let slot = ImageSlot(payload: img)
            slot.onRemove = { [weak self] in self?.removeImage(at: i) }
            stripDoc.addSubview(slot)
            tileSlots.append(slot)
        }
        let has = computeHasContent()
        if has != hasContent { hasContent = has; updateRightGroup() }
        if had == imgs.isEmpty { setNeedsLayoutAndMeasure() } else { needsLayout = true }
        needsLayout = true
    }

    // MARK: Plus popover

    private func togglePlus() {
        if plusPopover != nil { closePlus() } else { openPlus() }
    }

    private func closePlus() {
        plusPopover?.close()
        plusPopover = nil
        plus.isActive = false
    }

    func popoverDidClose(_ notification: Notification) { plusPopover = nil }

    private func openPlus() {
        closeMenu()
        let pop = NSPopover()
        pop.behavior = .transient
        pop.delegate = self
        let rows: [(CI, String, String?, () -> Void)] = [
            (.attachment, "Add files or photos", "\u{2318}U", { [weak self] in self?.closePlus(); self?.pickImageFile() }),
            (.folderPlus, "Add folder", nil, { [weak self] in self?.closePlus(); self?.state.addFolderToActiveComposer() }),
            (.slashShortcutCommand, "Slash commands", nil, { [weak self] in
                guard let self else { return }
                self.closePlus()
                self.setDraft("/")
                if let q = self.auto.update(for: "/", state: self.state, sessionId: self.currentTab?.sessionId) {
                    Task { await self.state.fetchAutocompleteFiles(query: q) }
                }
                self.refreshPopup()
            }),
            (.plugin, "Plugins", "\(state.daemonInfo?.commands.count ?? 0) \u{203A}", { [weak self] in self?.closePlus(); self?.state.toggleEnvironmentPanel() }),
        ]
        let content = CView()
        content.fill = ClaudeTheme.bg000NS
        var y = 6.z
        let w = 232.z
        for (icon, title, trailing, act) in rows {
            let r = CRow(radius: DT.L.cdsRadius)
            r.style = .ghost
            r.spacing = 10.z
            r.vPad = 7.z
            r.minHeight = 0
            let ic = CIcon(glyph: icon, px: 16, fallback: "circle", color: ClaudeTheme.textSecondaryNS)
            var lead: [NSView] = [ic, CLabel(title, role: .body)]
            _ = lead
            lead = [ic, CLabel(title, role: .body)]
            r.leading = lead
            if let trailing { r.trailing = [CLabel(trailing, role: .caption, mono: true, color: ClaudeTheme.textSecondaryNS.withAlphaComponent(0.75))] }
            r.onClick = act
            let h = r.preferredHeight
            r.frame = NSRect(x: 6.z, y: y, width: w - 12.z, height: h)
            content.addSubview(r)
            y += h + 2.z
        }
        content.frame = NSRect(x: 0, y: 0, width: w, height: y - 2.z + 6.z)
        let vc = NSViewController()
        vc.view = content
        pop.contentViewController = vc
        pop.contentSize = content.frame.size
        plusPopover = pop
        plus.isActive = true
        pop.show(relativeTo: plus.bounds, of: plus, preferredEdge: .maxY)
    }

    // MARK: Popup (slash and @)

    private func refreshPopup() {
        let open = auto.isOpen
        popup.isHidden = !open
        if !open { descCard.isHidden = true }
        if open {
            let list = popupList
            switch auto.kind {
            case .slash:
                list.rowHeight = (CFont.role(.body).ascender - CFont.role(.body).descender + CFont.role(.body).leading).rounded(.up) + 14.z + 1
            default:
                list.rowHeight = (CFont.role(.body).ascender - CFont.role(.body).descender + CFont.role(.body).leading).rounded(.up) + 14.z + 1
            }
            list.inset = 6.z
            list.count = auto.count
            list.highlighted = min(auto.highlighted, max(0, auto.count - 1))
            list.drawRow = { [weak self] i, rect, hi in self?.drawPopupRow(i, rect, hi) }
            list.setNeedsDisplay(list.bounds)
            list.scrollToTop()
            updateDescription()
        }
        setNeedsLayoutAndMeasure()
    }

    private func updateDescription() {
        guard auto.kind == .slash, auto.highlighted < auto.slash.count else { descCard.isHidden = true; return }
        let d = auto.slash[auto.highlighted].description
        descCard.isHidden = d.isEmpty || !auto.isOpen
        descLabel.text = d
    }

    private func drawPopupRow(_ i: Int, _ rect: NSRect, _ highlighted: Bool) {
        let rowH = rect.height - 1
        let row = NSRect(x: rect.minX + 6.z, y: rect.minY, width: rect.width - 12.z, height: rowH)
        if highlighted {
            ClaudeTheme.bg300NS.withAlphaComponent(ClaudeTheme.bg300NS.alphaComponent * 0.95).setFill()
            NSBezierPath(roundedRect: row, xRadius: 7.z, yRadius: 7.z).fill()
        }
        func text(_ s: String, font: NSFont, color: NSColor, x: CGFloat, maxW: CGFloat, mode: NSLineBreakMode = .byTruncatingTail) -> CGFloat {
            let p = NSMutableParagraphStyle(); p.lineBreakMode = mode
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: p]
            let natural = ceil((s as NSString).size(withAttributes: [.font: font]).width)
            let w = min(natural, max(0, maxW))
            let h = ceil(font.ascender - font.descender + font.leading)
            (s as NSString).draw(with: NSRect(x: x, y: row.minY + (rowH - h) / 2, width: w, height: h),
                                 options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attrs)
            return w
        }
        switch auto.kind {
        case .slash:
            guard i < auto.slash.count else { return }
            let font = CFont.role(.body, weight: highlighted ? 500 : 400)
            _ = text(auto.slash[i].name, font: font, color: ClaudeTheme.textPrimaryNS, x: row.minX + 12.z, maxW: row.width - 24.z)
        case .file:
            guard i < auto.mentions.count else { return }
            let pad = 11.z
            let icon = 16.z, gap = 9.z
            let body = CFont.role(.body), foot = CFont.role(.footnote)
            switch auto.mentions[i] {
            case .session(let s):
                drawSymbol(.chat, in: NSRect(x: row.minX + pad, y: row.minY, width: icon, height: rowH))
                var x = row.minX + pad + icon + gap
                let w = text(s.title, font: body, color: ClaudeTheme.textPrimaryNS, x: x, maxW: row.maxX - pad - x)
                x += w + gap
                _ = text(s.projectName, font: foot, color: ClaudeTheme.textSecondaryNS.withAlphaComponent(0.75), x: x, maxW: row.maxX - pad - x)
            case .file(let f):
                let isDir = f.hasSuffix("/") || !f.contains(".")
                drawSymbol(isDir ? .folder : .file, in: NSRect(x: row.minX + pad, y: row.minY, width: icon, height: rowH))
                // Provider `ccd-files` (cc3935490 `rE`): the file name is the label and the folder
                // path the secondary description.
                let trimmed = f.hasSuffix("/") ? String(f.dropLast()) : f
                let name = (trimmed as NSString).lastPathComponent + (f.hasSuffix("/") ? "/" : "")
                let dir = (trimmed as NSString).deletingLastPathComponent
                var x = row.minX + pad + icon + gap
                let w = text(name, font: body, color: ClaudeTheme.textPrimaryNS, x: x, maxW: row.maxX - pad - x)
                x += w + gap
                if !dir.isEmpty {
                    _ = text(dir, font: foot, color: ClaudeTheme.textSecondaryNS, x: x, maxW: row.maxX - pad - x, mode: .byTruncatingHead)
                }
            }
        case .none: break
        }
    }

    private func drawSymbol(_ glyph: CI, in r: NSRect) {
        guard let img = ClaudeIconFont.nsImage(glyph, px: 16) else { return }
        let tinted = NSImage(size: img.size, flipped: false) { b in
            img.draw(in: b)
            ClaudeTheme.textSecondaryNS.set()
            b.fill(using: .sourceAtop)
            return true
        }
        let s = tinted.size
        tinted.draw(in: NSRect(x: r.minX + (r.width - s.width) / 2, y: r.minY + (r.height - s.height) / 2, width: s.width, height: s.height),
                    from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    // MARK: Menus (model, mode, ring)

    func closeMenu() {
        guard let m = openedMenu else { return }
        ClickTrace.log("composer close \(m.kind) from \(ClickTrace.callers())")
        openedMenu = nil
        if let mon = monitor { NSEvent.removeMonitor(mon); monitor = nil }
        m.trigger.isActive = false
        let v = m.view
        if let layer = v.superview as? CMenuLayer {
            layer.fade(v, in: false) { v.removeFromSuperview() }
        } else {
            v.removeFromSuperview()
        }
    }

    private func toggleMenu(_ kind: ComposerMenuKind) {
        ClickTrace.log("composer toggle \(kind) opened=\(String(describing: openedMenu?.kind)) window=\(window != nil)")
        if openedMenu?.kind == kind { closeMenu() } else { closeMenu(); openMenu(kind) }
    }

    private func openMenu(_ kind: ComposerMenuKind, effort: Bool = false) {
        closePlus()
        guard let win = window, let layer = CMenuLayer.attach(to: win) else { return }
        let view: ComposerMenuView
        let trigger: CButton
        switch kind {
        case .model: view = ModelMenuView(ctx: self, openEffort: effort); trigger = modelTrigger
        case .permission: view = PermissionMenuView(ctx: self); trigger = permTrigger
        case .ring: view = UsageCardView(ctx: self); trigger = ringButton
        }
        trigger.isActive = true
        openedMenu = (kind, view, trigger)
        layer.addSubview(view)
        position(view, trigger: trigger, in: layer)
        ClickTrace.log("composer open \(kind) menu=\(view.convert(view.bounds, to: nil)) host=\(type(of: layer.superview!))")
        layer.fade(view, in: true)
        installMonitor()
    }

    func menuResized() {
        guard let m = openedMenu, let layer = m.view.superview else { return }
        position(m.view, trigger: m.trigger, in: layer)
    }

    /// The menu's anchor (its main column) hangs from the trigger's top-right corner, 8 px above it,
    /// and stays there whatever opens beside it: a flyout grows the menu around the anchor, never
    /// moves it (see `ComposerMenuView.anchor`).
    private func position(_ v: ComposerMenuView, trigger: NSView, in layer: NSView) {
        let r = trigger.convert(trigger.bounds, to: layer)
        let top = r.minY - 8.z - v.anchor.height
        v.headroom = max(0, top - 4.z)
        v.relayout()
        let a = v.anchor
        v.setFrameOrigin(NSPoint(x: max(4.z - a.minX, r.maxX - a.maxX), y: top - a.minY))
    }

    private func installMonitor() {
        if let m = monitor { NSEvent.removeMonitor(m) }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, let m = self.openedMenu, event.window === self.window else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 { self.closeMenu(); return nil }
                if m.view.handleKey(event) { return nil }
                return event
            }
            guard let layer = m.view.superview else { return event }
            let p = layer.convert(event.locationInWindow, from: nil)
            let t = m.trigger.convert(m.trigger.bounds, to: layer)
            if !m.view.frame.insetBy(dx: -2, dy: -2).contains(p) && !t.contains(p) { self.closeMenu() }
            return event
        }
    }

    private func applyTestOpen() {
        guard let want = ProcessInfo.processInfo.environment["CLAUDE_NATIVE_TEST_OPEN"], !want.isEmpty else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            switch want {
            case "model", "effort", "more": self?.openMenu(.model)
            case "permission": self?.openMenu(.permission)
            case "ring": self?.openMenu(.ring)
            default: break
            }
        }
    }

    // MARK: Layout

    private struct Plan {
        var popup = NSRect.zero, desc = NSRect.zero
        var card = NSRect.zero, strip = NSRect.zero
        var plus = NSRect.zero, scroll = NSRect.zero, hint = NSRect.zero, action = NSRect.zero, mic = NSRect.zero
        var footerY: CGFloat = 0
        var height: CGFloat = 0
    }

    private var lastPlanWidth: CGFloat = -1
    private var reportedHeight: CGFloat = 0

    private func setNeedsLayoutAndMeasure() {
        needsLayout = true
        let h = height(forWidth: bounds.width > 0 ? bounds.width : max(lastPlanWidth, 0))
        if abs(h - reportedHeight) > 0.5, bounds.width > 0 { reportedHeight = h; onHeightChange?() }
    }

    func height(forWidth w: CGFloat) -> CGFloat {
        let h = plan(width: w).height
        if bounds.width <= 0 { reportedHeight = h }
        return h
    }

    private func plan(width w: CGFloat) -> Plan {
        var p = Plan()
        let z1 = 1.z
        _ = z1
        var y: CGFloat = 0

        // Popups, above the card.
        if auto.isOpen {
            let rowH = popupList.rowHeight
            let maxH = 330.z
            let contentH = CGFloat(auto.count) * rowH + 12.z
            let h = min(maxH, contentH)
            let pw: CGFloat = auto.kind == .slash ? 245.z : min(440.z, w)
            p.popup = NSRect(x: 0, y: 0, width: pw, height: h)
            if auto.kind == .slash, !descCard.isHidden {
                let maxW = 255.z
                let textW = min(maxW - 24.z, descLabel.size.width)
                let lh = descLabel.height(forWidth: textW)
                p.desc = NSRect(x: pw + 8.z, y: 4.z, width: textW + 24.z, height: lh + 18.z)
            }
            y = h + 7.z
        }

        // Card.
        let stripH = strip.isHidden ? 0 : 14.z + 54.z + 2.z
        let rightW = rightGroupWidth()
        let plusW = 28.z
        let tvX = 12.z + plusW + 8.z
        let tvW = max(40, w - tvX - 8.z - rightW - 12.z)
        let rowH = max(textH + 20.z, 28.z + 9.z)
        p.card = NSRect(x: 0, y: y, width: w, height: stripH + rowH)
        p.strip = NSRect(x: 0, y: 0, width: w, height: stripH)
        p.plus = NSRect(x: 12.z, y: stripH + rowH - 9.z - 28.z, width: plusW, height: 28.z)
        p.scroll = NSRect(x: tvX, y: stripH + 10.z, width: tvW, height: textH)
        var rx = w - 12.z
        p.mic = NSRect(x: rx - 28.z, y: stripH + rowH - 9.z - 28.z, width: 28.z, height: 28.z)
        rx = p.mic.minX
        if !action.isHidden {
            rx -= 4.z
            p.action = NSRect(x: rx - 28.z, y: p.mic.minY, width: 28.z, height: 28.z)
            rx = p.action.minX
        }
        if !hint.isHidden {
            let hw = hint.size.width
            rx -= 4.z + 6.z
            p.hint = NSRect(x: rx - hw, y: p.mic.minY, width: hw, height: 28.z)
        }
        y += p.card.height + 7.z
        p.footerY = y + 1
        y += 1 + 24.z
        p.height = y
        return p
    }

    private func rightGroupWidth() -> CGFloat {
        var w = 28.z
        if !action.isHidden { w += 4.z + 28.z }
        if !hint.isHidden { w += 4.z + 6.z + hint.size.width }
        return w
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        guard w > 0 else { return }
        // Width first: the text container follows the scroll view, then the height is measured.
        let tvX = 12.z + 28.z + 8.z
        let tvW = max(40, w - tvX - 8.z - rightGroupWidth() - 12.z)
        if abs(scroll.frame.width - tvW) > 0.5 {
            scroll.setFrameSize(NSSize(width: tvW, height: scroll.frame.height))
            let h = measureTextHeight()
            if abs(h - textH) > 1 { textH = h }
        }
        let p = plan(width: w)
        lastPlanWidth = w
        popup.frame = p.popup
        popup.isHidden = !auto.isOpen
        if auto.isOpen {
            popupScroll.frame = popup.bounds
            popupList.frame.size.width = p.popup.width
            popupList.frame.size.height = popupList.contentHeight
        }
        descCard.frame = p.desc
        descCard.isHidden = p.desc == .zero
        if !descCard.isHidden {
            descLabel.frame = NSRect(x: 12.z, y: 9.z, width: p.desc.width - 24.z, height: p.desc.height - 18.z)
        }
        card.frame = p.card
        updateRingFrame()
        card.layer?.shadowPath = CGPath(roundedRect: card.bounds, cornerWidth: DT.L.cdsRadiusComposer, cornerHeight: DT.L.cdsRadiusComposer, transform: nil)
        card.layer?.shadowOffset = CGSize(width: 0, height: (card.layer?.contentsAreFlipped() ?? false) ? 4.z : -4.z)
        strip.frame = p.strip
        layoutStrip()
        plus.frame = p.plus
        scroll.frame = p.scroll
        hint.frame = p.hint
        action.frame = p.action
        mic.frame = p.mic
        parityProbe?.frame = card.frame
        layoutFooter(width: w, y: p.footerY)
        if let m = openedMenu { position(m.view, trigger: m.trigger, in: m.view.superview ?? self) }
    }

    private func layoutStrip() {
        guard !strip.isHidden else { return }
        let slotW = 54.z + 8.z, slotH = 54.z + 8.z
        var x = 14.z
        for s in tileSlots {
            s.frame = NSRect(x: x, y: 14.z - 8.z, width: slotW, height: slotH)
            x += 54.z + 8.z
        }
        stripDoc.frame = NSRect(x: 0, y: 0, width: max(strip.frame.width, x + 6.z), height: strip.frame.height)
    }

    private func layoutFooter(width w: CGFloat, y: CGFloat) {
        let h = 24.z
        let gap = 16.z
        var right = w - 6.z
        ringButton.frame = NSRect(x: right - 24.z, y: y, width: 24.z, height: h)
        right = ringButton.frame.minX - gap
        let pw = ceil(permLabel.size.width) + 16.z
        permTrigger.frame = NSRect(x: right - pw, y: y, width: pw, height: h)
        permLabel.frame = NSRect(x: 8.z, y: 0, width: pw - 16.z, height: h)
        right = permTrigger.frame.minX - gap
        // Dictation meter.
        if !meter.isHidden {
            let s = meter.intrinsicContentSize
            meter.frame = NSRect(x: right - s.width, y: y + (h - s.height) / 2, width: s.width, height: s.height)
            right = meter.frame.minX - gap
        }
        // Left group, only for an empty new session.
        var leftEnd: CGFloat = 6.z
        if !envLeft.isHidden {
            let laptop = envLeft.subviews[0], label = envComputerLabel, chev1 = envLeft.subviews[2]
            let ls = naturalSize(laptop), cs = naturalSize(chev1)
            var x: CGFloat = 0
            laptop.frame = NSRect(x: x, y: (h - ls.height) / 2, width: ls.width, height: ls.height); x += ls.width + 6.z
            label.frame = NSRect(x: x, y: (h - label.size.height) / 2, width: label.size.width, height: label.size.height); x += label.size.width + 6.z
            chev1.frame = NSRect(x: x, y: (h - cs.height) / 2, width: cs.width, height: cs.height); x += cs.width + 14.z
            // Folder button.
            let fi = envFolder.subviews[0], fl = envFolderLabel, fc = envFolder.subviews[2]
            let fis = naturalSize(fi), fcs = naturalSize(fc)
            let fw = fis.width + 6.z + fl.size.width + 6.z + fcs.width
            envFolder.frame = NSRect(x: x, y: 0, width: fw, height: h)
            fi.frame = NSRect(x: 0, y: (h - fis.height) / 2, width: fis.width, height: fis.height)
            fl.frame = NSRect(x: fis.width + 6.z, y: (h - fl.size.height) / 2, width: fl.size.width, height: fl.size.height)
            fc.frame = NSRect(x: fis.width + 6.z + fl.size.width + 6.z, y: (h - fcs.height) / 2, width: fcs.width, height: fcs.height)
            envLeft.frame = NSRect(x: 6.z, y: y, width: x + fw, height: h)
            leftEnd = envLeft.frame.maxX + gap
        }
        // Model trigger: badge goes first, then the effort label, and the name finally truncates.
        let avail = max(0, right - leftEnd)
        let sp = 6.z, pad = 8.z
        func width(_ views: [NSView]) -> CGFloat {
            var total: CGFloat = pad + pad
            for v in views { total += naturalSize(v).width }
            return total + CGFloat(max(0, views.count - 1)) * sp
        }
        var noBadge: [NSView] = [modelName]
        if picker.effortLabel != nil { noBadge.append(effortLabel) }
        if picker.fastLabel { noBadge.append(fastLabel) }
        var full = noBadge
        if let b = badgeView { full.append(b) }
        let nameOnly: [NSView] = [modelName]
        let chosen: [NSView]
        if width(full) <= avail { chosen = full }
        else if width(noBadge) <= avail { chosen = noBadge }
        else { chosen = nameOnly }
        [modelName, effortLabel, fastLabel].forEach { $0.isHidden = !chosen.contains($0) }
        badgeView?.isHidden = badgeView.map { b in !chosen.contains(b) } ?? true
        var mw = min(width(chosen), max(avail, 40.z))
        if chosen.count == 1 { mw = min(width(chosen), max(avail, 40.z)) }
        modelTrigger.frame = NSRect(x: right - mw, y: y, width: mw, height: h)
        var x = pad
        for (i, v) in chosen.enumerated() {
            let s = naturalSize(v)
            let isLast = i == chosen.count - 1
            let vw = (chosen.count == 1 || (isLast && v === modelName)) ? min(s.width, mw - 2 * pad) : s.width
            v.frame = NSRect(x: x, y: (h - s.height) / 2, width: vw, height: s.height)
            x += vw + sp
        }
    }

    // MARK: Focus

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { wantRefocus = tv.window?.firstResponder === tv; if !wantRefocus { Self.refocusNext = false } }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        if Self.refocusNext {
            Self.refocusNext = false
            DispatchQueue.main.async { [weak self] in
                guard let self, let w = self.window else { return }
                w.makeFirstResponder(self.tv)
            }
        }
        state.refreshContextUsage(tabId: tabId, allowProbe: false)
    }
}

// MARK: - Dictation level meter

/// The level meter shown while listening: the last levels as thin rounded bars.
final class CMeter: CView {
    var levels: [CGFloat] = [] { didSet { needsDisplay = true; if oldValue.count != levels.count { invalidateIntrinsicContentSize() } } }
    override var intrinsicContentSize: NSSize {
        let n = max(levels.count, Dictation.bars)
        return NSSize(width: CGFloat(n) * 2.z + CGFloat(max(0, n - 1)) * 3.z, height: 16.z)
    }
    override init(frame: NSRect) { super.init(frame: frame); isHidden = true }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ dirtyRect: NSRect) {
        ClaudeTheme.textSecondaryNS.setFill()
        for (i, v) in levels.enumerated() {
            let h = 3.z + 13.z * v
            let r = NSRect(x: CGFloat(i) * 5.z, y: (bounds.height - h) / 2, width: 2.z, height: h)
            NSBezierPath(roundedRect: r, xRadius: 1.z, yRadius: 1.z).fill()
        }
    }
}

// MARK: - Image tile

/// An attached image in the composer's strip. The remove button is Claude.app's tile
/// `RemoveButton` (shared-21 `fD`): a 20px circle on the popover surface with `shadow-card-ring`,
/// X icon, secondary text turning primary on hover, 8px outside the top-right corner, visible only
/// while the tile is hovered or focused. The slot is the tile plus the 8 px the button sticks out,
/// so the whole button takes clicks.
final class ImageSlot: CView {
    var onRemove: (() -> Void)?
    private let tile = CView()
    private let remove = CButton()
    private let x = CIcon(glyph: .x, px: 12, fallback: "xmark", color: DT.C.cdsTextSecondaryNS)
    private let payload: ImageAttachmentPayload
    private var over = false

    init(payload: ImageAttachmentPayload) {
        self.payload = payload
        super.init(frame: .zero)
        tile.fill = ClaudeTheme.bg300NS
        tile.radius = 8.z
        tile.border = DT.C.cdsRingColorNS
        tile.layer?.masksToBounds = true
        addSubview(tile)
        remove.showsHover = false
        remove.baseFill = ClaudeTheme.bg000NS
        remove.border = DT.C.cdsRingColorNS
        remove.addSubview(x)
        remove.onLayout = { [weak self] b in self?.x.frame = b.bounds; b.radius = b.bounds.height / 2 }
        remove.tip = CTip(text: "Remove", edge: .top)
        remove.setAccessibilityLabel("Remove")
        remove.onHover = { [weak self] inside in
            self?.x.color = inside ? DT.C.cdsTextPrimaryNS : DT.C.cdsTextSecondaryNS
            self?.over = inside
            self?.updateRemove()
        }
        remove.onClick = { [weak self] in self?.onRemove?() }
        remove.alphaValue = 0
        addSubview(remove)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        tile.frame = NSRect(x: 0, y: 8.z, width: 54.z, height: 54.z)
        remove.frame = NSRect(x: 54.z - 12.z, y: 0, width: 20.z, height: 20.z)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, tile.layer?.contents == nil else { return }
        let px = Int(54.z * (window?.backingScaleFactor ?? 2) * 2)
        let src = ThumbnailSource.base64(payload.data)
        let set: @MainActor (CGImage?) -> Void = { [weak self] img in
            guard let img, let l = self?.tile.layer else { return }
            l.contents = img
            l.contentsGravity = .resizeAspectFill
        }
        if let hit = ThumbnailStore.shared.cached(src, pixels: px) { set(hit) } else { ThumbnailStore.shared.load(src, pixels: px, done: set) }
    }

    private var area: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let a = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(a)
        area = a
    }
    private var inside = false
    override func mouseEntered(with event: NSEvent) { inside = true; updateRemove() }
    override func mouseExited(with event: NSEvent) { inside = false; updateRemove() }

    private func updateRemove() {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.12
            remove.animator().alphaValue = inside || over ? 1 : 0
        }
    }
}

// MARK: - Text view

final class NativeComposerNSTextView: NSTextView {
    var placeholderText: String = ""
    var hasAutocompletePopup: Bool { onHasPopup?() ?? false }
    var onHasPopup: (() -> Bool)?
    var onSend: (() -> Void)?
    var onSteer: (() -> Void)?
    var onMoveSelection: ((Int) -> Void)?
    var onDismissPopup: (() -> Void)?
    var onFocusChanged: ((Bool) -> Void)?
    var onPasteImage: ((Data) -> Void)?
    var onDropFiles: (([URL]) -> Void)?
    var onHistory: ((Int) -> Bool)?

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { onFocusChanged?(true) }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { onFocusChanged?(false) }
        return ok
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if string.isEmpty && !placeholderText.isEmpty {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font ?? ClaudeFonts.nsFont(size: ClaudeType.prose.size, cssWeight: 400),
                .foregroundColor: NSColor.placeholderTextColor
            ]
            placeholderText.draw(at: NSPoint(x: 7.z, y: 3.z), withAttributes: attrs)
        }
    }

    override func keyDown(with event: NSEvent) {
        // Ctrl+V pastes too (Claude Code's image paste key in a terminal).
        if event.charactersIgnoringModifiers?.lowercased() == "v",
           event.modifierFlags.intersection([.command, .option, .control, .shift]) == .control {
            paste(nil)
            return
        }
        // Escape while dictating stops it and keeps the words already settled (Claude.app's card).
        if event.keyCode == 53, Dictation.shared.phase != .idle {
            Dictation.shared.cancel()
            return
        }
        let popup = hasAutocompletePopup
        if popup {
            switch event.keyCode {
            case 125:
                onMoveSelection?(1)
                return
            case 126:
                onMoveSelection?(-1)
                return
            case 48:
                onSend?()
                return
            case 53:
                onDismissPopup?()
                return
            default:
                break
            }
        }
        // Claude.app shortcuts "up" / "down" (reuse_message): earlier prompts, from the first or
        // last line of the draft.
        if (event.keyCode == 126 || event.keyCode == 125), !popup, !hasMarkedText(),
           event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
            let up = event.keyCode == 126
            let sel = selectedRange()
            let atEdge = sel.length == 0 && (up ? !string.prefix(sel.location).contains("\n") : !string.suffix(from: string.index(string.startIndex, offsetBy: min(sel.location, string.count))).contains("\n"))
            if atEdge, onHistory?(up ? -1 : 1) == true { return }
        }
        if event.keyCode == 36 || event.keyCode == 76 {
            if !event.modifierFlags.contains(.shift) && !hasMarkedText() {
                if ComposerKeys.cmdEnterSends {
                    // "Enter starts a new line": only Cmd+Enter sends.
                    if event.modifierFlags.contains(.command) { onSend?(); return }
                } else {
                    if event.modifierFlags.contains(.command) { onSteer?() } else { onSend?() }
                    return
                }
            }
        }
        super.keyDown(with: event)
    }

    /// The pasteboard Paste reads; the test copy points it at a private one (the general
    /// pasteboard is the owner's).
    static var pasteboard: NSPasteboard = .general

    /// What a paste attaches instead of inserting text: files copied in Finder (like a drop), or
    /// image data unless the source offered text first (rich text from a page or a document also
    /// carries a picture of itself, and the source lists its preferred form first).
    private enum Attach { case files([URL]), image(Data) }
    private static func attachment(in pb: NSPasteboard) -> Attach? {
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            return .files(urls)
        }
        let types = pb.types ?? []
        let imageAt = types.firstIndex { t in UTType(t.rawValue)?.conforms(to: .image) ?? false }
        let textAt = types.firstIndex { [.string, .rtf, .html].contains($0) }
        if let imageAt, textAt.map({ imageAt < $0 }) ?? true, let data = pb.data(forType: types[imageAt]) {
            return .image(data)
        }
        return nil
    }

    /// A plain-text view disables Paste when the pasteboard holds no text, so Cmd+V on a copied
    /// screenshot or file never reached `paste` (2026-12-04: "ни файл ни скрин"). Enabled when
    /// there is something to attach.
    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)), Self.attachment(in: Self.pasteboard) != nil { return true }
        return super.validateUserInterfaceItem(item)
    }

    override func paste(_ sender: Any?) {
        let pb = Self.pasteboard
        switch Self.attachment(in: pb) {
        case .files(let urls): onDropFiles?(urls)
        case .image(let data): onPasteImage?(data)
        case nil:
            if pb === NSPasteboard.general { super.paste(sender) }
            else if let s = pb.string(forType: .string) { insertText(s, replacementRange: selectedRange()) }
        }
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let pb = sender.draggingPasteboard
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            onDropFiles?(urls)
            return true
        }
        return super.performDragOperation(sender)
    }
}

/// Test-mode frame report of the card (`t.sh parity`): a probe view with the card's frame.
@MainActor
enum ParityProbeHook {
    static func install(on host: NSView, card: NSView, set: (ProbeNSView?) -> Void) {
        guard TestHooks.enabled else { return }
        let p = ProbeNSView()
        p.name = "composer.card"
        p.declared = ["radius": Double(DT.L.cdsRadiusComposer / UIZoom.factor)]
        ParityProbe.probes.add(p)
        host.addSubview(p)
        set(p)
    }
}
