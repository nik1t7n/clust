import AppKit
import ApplicationServices
import CoreGraphics
import ScreenCaptureKit
import SwiftUI

/// Claude.app's computer-use tools (request_access, screenshot, zoom, clicks, type, key, scroll,
/// drag, clipboard, open_application, computer_batch ...) with its schemas, run by Clust.
///
/// Why in the app (docs/perf/host-mcp.md, "Computer use"): the CLI's own computer-use server only
/// works inside an interactive terminal session ("not wired to a session" in stream-json), and the
/// screen and accessibility grants of macOS belong to an app the user can see and allow; clauded is
/// a background process. clauded hands each call to the app (`host_tool_call`).
///
/// Rules, as Claude.app's descriptions state them: nothing works before request_access; the user
/// allows the listed apps in one dialog; a screenshot shows only granted apps (and the desktop);
/// input goes only to a granted app in front, at its tier (browsers are read-only, terminals and
/// editors take left clicks only); clipboard and system key combos need their own grants.
/// Coordinates are pixels of the last screenshot (points before the first one).
///
/// Safety, beyond the frontmost-app check: a pointer event lands only where the window on top at
/// that point belongs to a granted app at a tier that allows it (a screenshot hides ungranted
/// windows, so the model cannot see Clust, the Dock or another app it would hit); the app in front
/// is checked again before every chunk of typing and every repeated key; input from all sessions
/// runs one call at a time; a call stops at its deadline (the daemon has given up on it by then);
/// tiers and system combos are Claude.app's own lists (Generated/ComputerUseApps.swift).
@MainActor
final class ComputerUse {
    static let shared = ComputerUse()

    enum Tier: String { case read, click, full }

    struct Grant {
        var apps: [String: (name: String, tier: Tier)] = [:]   // bundle id -> name, tier
        var clipboardRead = false
        var clipboardWrite = false
        var systemKeyCombos = false
        var display: CGDirectDisplayID? = nil                     // nil = automatic
        /// Last screenshot: display, its bounds in global points, and pixels per point.
        var shotDisplay: CGDirectDisplayID? = nil
        var shotDisplayBounds: CGRect = .zero                    // the display's bounds when shot
        var shotBounds: CGRect = .zero
        var shotScale: CGFloat = 1
        var mouseHeld = false
    }

    private var grants: [String: Grant] = [:]
    /// When the current call must stop: the daemon stops waiting at its timeout and tells the model
    /// nothing happened, so nothing may happen after it.
    private var deadline: Date = .distantFuture

    // MARK: one call at a time

    /// The keyboard, mouse and frontmost app are shared by every session: one input call runs at a
    /// time, so session A cannot type into the app session B just brought forward.
    private var inputBusy = false
    private var inputWaiters: [CheckedContinuation<Void, Never>] = []
    private var dialogBusy = false
    private var dialogWaiters: [CheckedContinuation<Void, Never>] = []

    private func acquire(_ busy: ReferenceWritableKeyPath<ComputerUse, Bool>, _ waiters: ReferenceWritableKeyPath<ComputerUse, [CheckedContinuation<Void, Never>]>) async {
        if !self[keyPath: busy] { self[keyPath: busy] = true; return }
        await withCheckedContinuation { self[keyPath: waiters].append($0) }
    }

    private func release(_ busy: ReferenceWritableKeyPath<ComputerUse, Bool>, _ waiters: ReferenceWritableKeyPath<ComputerUse, [CheckedContinuation<Void, Never>]>) {
        if self[keyPath: waiters].isEmpty { self[keyPath: busy] = false } else { self[keyPath: waiters].removeFirst().resume() }
    }

    // MARK: entry

    /// `timeoutSecs`: how long clauded waits for this call; `sessionTitle` names the asking session
    /// in the access dialog.
    func call(tool: String, args: [String: Any], sessionId: String, sessionTitle: String?, timeoutSecs: Int) async -> (Bool, String) {
        guard !sessionId.isEmpty else { return (false, "Computer use needs a session id; this call came without one.") }
        // A margin so the answer reaches clauded before it gives up.
        let limit = Date().addingTimeInterval(Double(max(timeoutSecs - 5, 1)))
        do {
            let content: [[String: Any]]
            switch tool {
            case "request_access":
                await acquire(\.dialogBusy, \.dialogWaiters)
                defer { release(\.dialogBusy, \.dialogWaiters) }
                content = try await requestAccess(args, sid: sessionId, title: sessionTitle, until: limit)
            case "list_granted_applications":
                content = text(listGranted(sessionId))
            default:
                await acquire(\.inputBusy, \.inputWaiters)
                defer { release(\.inputBusy, \.inputWaiters) }
                deadline = limit
                stopped = false
                defer { deadline = .distantFuture }
                do {
                    try alive()
                    content = try await run(tool: tool, args: args, sid: sessionId)
                    if stopped { releaseHeld(sid: sessionId) }
                } catch {
                    releaseHeld(sid: sessionId)
                    throw error
                }
            }
            let data = try JSONSerialization.data(withJSONObject: ["content": content])
            return (true, String(data: data, encoding: .utf8) ?? "{}")
        } catch let e as CUError {
            return (false, e.message)
        } catch {
            return (false, error.localizedDescription)
        }
    }

    /// Fails once the call's deadline has passed.
    private func alive() throws {
        if Date() >= deadline { throw fail("Stopped: the call ran out of time, and nothing more was done after that.") }
    }

    /// A call that stopped part way (an error, a batch step that failed) leaves no button held.
    private var stopped = false
    private func releaseHeld(sid: String) {
        stopped = false
        if grants[sid]?.mouseHeld == true {
            post(CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: CGEvent(source: nil)?.location ?? .zero, mouseButton: .left))
            grants[sid]?.mouseHeld = false
        }
    }

    /// Sleeps, but never past the deadline.
    private func pause(_ seconds: Double) async throws {
        let left = deadline.timeIntervalSinceNow
        try? await Task.sleep(nanoseconds: UInt64(max(0, min(seconds, left)) * 1_000_000_000))
        try alive()
    }

    struct CUError: Error { let message: String }
    private func fail(_ m: String) -> CUError { CUError(message: m) }
    private func text(_ s: String) -> [[String: Any]] { [["type": "text", "text": s]] }

    private func number(_ v: Any?) -> Double? {
        if let d = v as? Double { return d }
        if let i = v as? Int { return Double(i) }
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String { return Double(s) }
        return nil
    }

    private func run(tool: String, args: [String: Any], sid: String) async throws -> [[String: Any]] {
        if tool == "list_granted_applications" { return text(listGranted(sid)) }
        if tool == "wait" {
            let d = min(max(number(args["duration"]) ?? 1, 0), 60)
            try await pause(d)
            return text("Waited \(d) s.")
        }
        guard let g = grants[sid], !g.apps.isEmpty || g.clipboardRead || g.clipboardWrite else {
            throw fail("No applications are granted for this session. Call request_access first.")
        }
        switch tool {
        case "screenshot": return try await screenshot(sid: sid, scale: args["scale"] as? Double)
        case "zoom": return try await zoom(sid: sid, region: args["region"] as? [Double] ?? (args["region"] as? [Int])?.map(Double.init) ?? [], scale: args["scale"] as? Double)
        case "switch_display": return text(try switchDisplay(sid: sid, name: args["display"] as? String ?? "auto"))
        case "cursor_position":
            let p = toImage(sid: sid, global: CGEvent(source: nil)?.location ?? .zero)
            return text("{\"x\": \(Int(p.x)), \"y\": \(Int(p.y))}")
        case "read_clipboard":
            guard g.clipboardRead else { throw fail("Reading the clipboard needs the clipboardRead grant (request_access with clipboardRead: true).") }
            return text(NSPasteboard.general.string(forType: .string) ?? "")
        case "write_clipboard":
            guard g.clipboardWrite else { throw fail("Writing the clipboard needs the clipboardWrite grant (request_access with clipboardWrite: true).") }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(args["text"] as? String ?? "", forType: .string)
            return text("Wrote the clipboard.")
        case "open_application": return text(try await openApp(sid: sid, name: args["app"] as? String ?? ""))
        case "computer_batch": return try await batch(sid: sid, actions: args["actions"] as? [[String: Any]] ?? [])
        default: return text(try await input(tool: tool, args: args, sid: sid))
        }
    }

    // MARK: access

    /// Claude.app's tier for an app: browsers, trading and remote-desktop apps are view-only,
    /// terminals, IDEs and script runners take left clicks only. By bundle id first, then by the
    /// words of its name (an unknown build of a known browser or terminal).
    static func tier(_ bundleId: String, name: String) -> Tier {
        let A = ComputerUseApps.self
        let id = bundleId
        let words = Set(name.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        let lower = name.lowercased()
        // A phrase matches when the name holds it and every word of it is a word of the name.
        func has(_ phrases: Set<String>) -> Bool {
            phrases.contains { p in
                lower.contains(p) && p.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).allSatisfy { words.contains(String($0)) }
            }
        }
        if A.remoteBundles.contains(id) || A.remotePrefixes.contains(where: { id.hasPrefix($0) }) || has(A.remoteNames) { return .read }
        if A.browserBundles.contains(id) || A.browserBundles.contains(where: { id.hasPrefix($0 + ".") }) || A.tradingBundles.contains(id) { return .read }
        if A.terminalBundles.contains(id) || id.hasPrefix("com.jetbrains.") { return .click }
        if A.tradingNames.contains(where: { lower.contains($0) }) || has(A.browserNames) { return .read }
        if has(A.terminalNames) { return .click }
        return .full
    }

    /// An app by display name or bundle id: running apps first, then the usual folders.
    private func resolve(_ name: String) -> (id: String, name: String)? {
        let n = name.trimmingCharacters(in: .whitespaces)
        if let r = NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleIdentifier == n || $0.localizedName?.caseInsensitiveCompare(n) == .orderedSame
        }), let id = r.bundleIdentifier {
            return (id, r.localizedName ?? n)
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: n), let b = Bundle(url: url), let id = b.bundleIdentifier {
            return (id, url.deletingPathExtension().lastPathComponent)
        }
        let dirs = ["/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities",
                    NSHomeDirectory() + "/Applications", "/System/Library/CoreServices"]
        for d in dirs {
            let url = URL(fileURLWithPath: d).appendingPathComponent(n.hasSuffix(".app") ? n : n + ".app")
            if let b = Bundle(url: url), let id = b.bundleIdentifier { return (id, url.deletingPathExtension().lastPathComponent) }
        }
        let lower = n.lowercased()
        for d in dirs {
            for f in (try? FileManager.default.contentsOfDirectory(atPath: d)) ?? [] where f.hasSuffix(".app") && f.lowercased() == lower + ".app" {
                if let b = Bundle(url: URL(fileURLWithPath: d).appendingPathComponent(f)), let id = b.bundleIdentifier { return (id, String(f.dropLast(4))) }
            }
        }
        return nil
    }

    private func requestAccess(_ args: [String: Any], sid: String, title: String?, until limit: Date) async throws -> [[String: Any]] {
        let names = args["apps"] as? [String] ?? (args["apps"] as? String).map { [$0] } ?? []
        let reason = args["reason"] as? String ?? ""
        let wantRead = args["clipboardRead"] as? Bool ?? false
        let wantWrite = args["clipboardWrite"] as? Bool ?? false
        let wantSys = args["systemKeyCombos"] as? Bool ?? false
        var found: [(id: String, name: String, tier: Tier)] = []
        var unknown: [String] = []
        let me = Bundle.main.bundleIdentifier ?? ""
        for n in names {
            guard let r = resolve(n) else { unknown.append(n); continue }
            if r.id == me || r.id == "com.anthropic.claudefordesktop" { unknown.append("\(n) (an app that runs this session cannot be controlled)"); continue }
            if !found.contains(where: { $0.id == r.id }) { found.append((r.id, r.name, Self.tier(r.id, name: r.name))) }
        }
        if found.isEmpty && !(wantRead || wantWrite || wantSys) {
            throw fail("None of the requested applications was found on this Mac: \(unknown.joined(separator: ", ")).")
        }
        // macOS grants: screen recording for screenshots, accessibility for input.
        let screenOK = CGPreflightScreenCaptureAccess()
        let axOK = AXIsProcessTrusted()

        let alert = NSAlert()
        let who = (title?.isEmpty == false) ? "The session \u{201C}\(title!)\u{201D}" : "A session"
        var asks: [String] = []
        if !found.isEmpty { asks.append("control \(found.map(\.name).joined(separator: ", "))") }
        alert.messageText = "\(who) asks to \(asks.first ?? "use the clipboard or system keys")?"
        var info = reason.isEmpty ? "" : "\(reason)\n\n"
        for f in found where f.tier != .full {
            info += "\(f.name): \(f.tier == .read ? "visible only, no clicks or typing" : "visible and left clicks only, no typing").\n"
        }
        var extras: [String] = []
        if wantRead { extras.append("read the clipboard") }
        if wantWrite { extras.append("write the clipboard") }
        if wantSys { extras.append("press system key combinations (quit, switch apps)") }
        if !extras.isEmpty { info += "It also asks to \(extras.joined(separator: ", ")).\n" }
        if !screenOK || !axOK {
            info += "\nmacOS has not yet allowed Clust \([!screenOK ? "Screen Recording" : nil, !axOK ? "Accessibility" : nil].compactMap { $0 }.joined(separator: " and ")); after Allow, System Settings asks for it."
        }
        alert.informativeText = info
        // Return must not approve: a person typing elsewhere could press it into a dialog they did
        // not read. Allow is a click; Return and Escape deny.
        let allow = alert.addButton(withTitle: "Allow")
        let deny = alert.addButton(withTitle: "Deny")
        allow.keyEquivalent = ""
        deny.keyEquivalent = "\r"
        NSApp.activate(ignoringOtherApps: true)
        // The dialog lives only as long as clauded waits for the answer; after that it closes as denied.
        let window = alert.window
        let answer = await withCheckedContinuation { (c: CheckedContinuation<NSApplication.ModalResponse, Never>) in
            var done = false
            let finish: (NSApplication.ModalResponse) -> Void = { r in if !done { done = true; c.resume(returning: r) } }
            let host = NSApp.windows.first(where: { $0.isVisible && $0.attachedSheet == nil && $0.canBecomeKey })
            if let w = host {
                alert.beginSheetModal(for: w) { finish($0) }
                DispatchQueue.main.asyncAfter(deadline: .now() + max(1, limit.timeIntervalSinceNow)) {
                    if !done { w.endSheet(window, returnCode: .abort) }
                }
            } else {
                window.level = .modalPanel
                window.center()
                window.makeKeyAndOrderFront(nil)
                // No window to attach to: a free-standing panel, closed at the deadline.
                allow.target = AlertCloser.shared; allow.action = #selector(AlertCloser.allow(_:))
                deny.target = AlertCloser.shared; deny.action = #selector(AlertCloser.deny(_:))
                AlertCloser.shared.handlers[ObjectIdentifier(window)] = { r in window.orderOut(nil); finish(r) }
                DispatchQueue.main.asyncAfter(deadline: .now() + max(1, limit.timeIntervalSinceNow)) {
                    if !done { window.orderOut(nil); finish(.abort) }
                    AlertCloser.shared.handlers[ObjectIdentifier(window)] = nil
                }
            }
        }
        if answer == .abort {
            return text("{\"granted\": [], \"note\": \"The dialog closed unanswered (the call timed out). Nothing was approved or declined. Ask again only if the user still needs this.\"}")
        }
        guard answer == .alertFirstButtonReturn else {
            return text("{\"granted\": [], \"denied\": \(json(found.map(\.name))), \"note\": \"The user denied access.\"}")
        }
        if !screenOK { _ = CGRequestScreenCaptureAccess() }
        if !axOK {
            let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
        }
        var g = grants[sid] ?? Grant()
        for f in found { g.apps[f.id] = (f.name, f.tier) }
        if wantRead { g.clipboardRead = true }
        if wantWrite { g.clipboardWrite = true }
        if wantSys { g.systemKeyCombos = true }
        grants[sid] = g
        let granted = g.apps.map { ["app": $0.value.name, "bundleId": $0.key, "tier": $0.value.tier.rawValue] }
        let out: [String: Any] = [
            "granted": granted, "notFound": unknown,
            "clipboardRead": g.clipboardRead, "clipboardWrite": g.clipboardWrite, "systemKeyCombos": g.systemKeyCombos,
            "screenshotFiltering": "native",
            "macOSPermissions": ["screenRecording": CGPreflightScreenCaptureAccess(), "accessibility": AXIsProcessTrusted()],
        ]
        return text(json(out))
    }

    private func json(_ v: Any) -> String {
        (try? JSONSerialization.data(withJSONObject: v, options: [.sortedKeys])).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    private func listGranted(_ sid: String) -> String {
        let g = grants[sid] ?? Grant()
        return json([
            "granted": g.apps.map { ["app": $0.value.name, "bundleId": $0.key, "tier": $0.value.tier.rawValue] },
            "clipboardRead": g.clipboardRead, "clipboardWrite": g.clipboardWrite, "systemKeyCombos": g.systemKeyCombos,
            "coordinateMode": g.shotDisplay == nil ? "points" : "screenshot pixels",
        ])
    }

    // MARK: screen

    private func targetDisplay(_ g: Grant) -> CGDirectDisplayID {
        if let d = g.display { return d }
        // Automatic: the display holding the frontmost granted app's main window, else the main one.
        if let front = NSWorkspace.shared.frontmostApplication, let id = front.bundleIdentifier, g.apps[id] != nil,
           let infos = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
           let w = infos.first(where: { ($0[kCGWindowOwnerPID as String] as? pid_t) == front.processIdentifier && ($0[kCGWindowLayer as String] as? Int) == 0 }),
           let b = w[kCGWindowBounds as String] as? [String: CGFloat] {
            let center = CGPoint(x: (b["X"] ?? 0) + (b["Width"] ?? 0) / 2, y: (b["Y"] ?? 0) + (b["Height"] ?? 0) / 2)
            var ids = [CGDirectDisplayID](repeating: 0, count: 8)
            var n: UInt32 = 0
            if CGGetDisplaysWithPoint(center, 8, &ids, &n) == .success, n > 0 { return ids[0] }
        }
        return CGMainDisplayID()
    }

    private func displayName(_ id: CGDirectDisplayID) -> String {
        NSScreen.screens.first(where: { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id })?.localizedName ?? "Display \(id)"
    }

    private func capture(sid: String, display: CGDirectDisplayID, rect: CGRect?, maxEdge: CGFloat) async throws -> (CGImage, CGRect) {
        guard CGPreflightScreenCaptureAccess() else {
            _ = CGRequestScreenCaptureAccess()
            throw fail("macOS has not allowed Clust to record the screen. Ask the user to turn on Clust in System Settings > Privacy & Security > Screen & System Audio Recording, then try again.")
        }
        let g = grants[sid] ?? Grant()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let d = content.displays.first(where: { $0.displayID == display }) else { throw fail("That display is no longer attached.") }
        let apps = content.applications.filter { g.apps[$0.bundleIdentifier] != nil }
        let filter = SCContentFilter(display: d, including: apps, exceptingWindows: [])
        let bounds = CGDisplayBounds(display)
        let region = rect ?? CGRect(origin: .zero, size: bounds.size)
        let cfg = SCStreamConfiguration()
        cfg.sourceRect = region
        let density = NSScreen.screens.first(where: { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display })?.backingScaleFactor ?? 1
        let scale = min(maxEdge / max(region.width, region.height), density)
        cfg.width = Int(region.width * scale)
        cfg.height = Int(region.height * scale)
        cfg.showsCursor = true
        let img = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
        return (img, CGRect(x: bounds.minX + region.minX, y: bounds.minY + region.minY, width: region.width, height: region.height))
    }

    private func encode(_ img: CGImage) -> String {
        let rep = NSBitmapImageRep(cgImage: img)
        let data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.8]) ?? Data()
        return data.base64EncodedString()
    }

    private func screenshot(sid: String, scale: Double?) async throws -> [[String: Any]] {
        let display = targetDisplay(grants[sid] ?? Grant())
        // Fits the long edge in 1456 px (about 1.15 MP at 16:10), the size Claude reads best.
        let edge = 1456 * CGFloat(min(max(scale ?? 1, 0.25), 1))
        let (img, region) = try await capture(sid: sid, display: display, rect: nil, maxEdge: edge)
        // Only the screenshot fields: other fields may have changed while the capture ran.
        grants[sid]?.shotDisplay = display
        grants[sid]?.shotDisplayBounds = CGDisplayBounds(display)
        grants[sid]?.shotBounds = region
        grants[sid]?.shotScale = CGFloat(img.width) / region.width
        let others = NSScreen.screens.compactMap { s -> String? in
            let id = (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
            return id == display ? nil : s.localizedName
        }
        var note = "Screenshot of \(displayName(display)), \(img.width)x\(img.height) px; coordinates of later clicks are pixels of this image."
        if !others.isEmpty { note += " Other displays: \(others.joined(separator: ", ")) (switch_display)." }
        return [["type": "image", "data": encode(img), "mimeType": "image/jpeg"], ["type": "text", "text": note]]
    }

    private func zoom(sid: String, region r: [Double], scale: Double?) async throws -> [[String: Any]] {
        guard r.count == 4 else { throw fail("region is [x0, y0, x1, y1] in the last screenshot's pixels.") }
        let g = grants[sid] ?? Grant()
        guard let d = g.shotDisplay else { throw fail("Take a screenshot first; zoom reads a region of it.") }
        let s = g.shotScale
        let rect = CGRect(x: min(r[0], r[2]) / s, y: min(r[1], r[3]) / s, width: abs(r[2] - r[0]) / s, height: abs(r[3] - r[1]) / s)
        guard rect.width >= 2, rect.height >= 2 else { throw fail("The region is too small.") }
        let (img, _) = try await capture(sid: sid, display: d, rect: rect, maxEdge: 1456 * CGFloat(min(max(scale ?? 1, 0.25), 1)))
        return [["type": "image", "data": encode(img), "mimeType": "image/jpeg"],
                ["type": "text", "text": "Zoomed region \(r.map { Int($0) }) at \(img.width)x\(img.height) px. Clicks still use the full screenshot's pixels."]]
    }

    private func switchDisplay(sid: String, name: String) throws -> String {
        var g = grants[sid] ?? Grant()
        g.shotDisplay = nil   // coordinates of the old screenshot no longer apply
        if name.lowercased() == "auto" {
            g.display = nil
            grants[sid] = g
            return "Screenshots follow the frontmost granted app again."
        }
        guard let s = NSScreen.screens.first(where: { $0.localizedName.caseInsensitiveCompare(name) == .orderedSame }),
              let id = (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value else {
            throw fail("No display named \(name); attached: \(NSScreen.screens.map(\.localizedName).joined(separator: ", ")).")
        }
        g.display = id
        grants[sid] = g
        return "Screenshots now capture \(name). Take a screenshot to see it."
    }

    // MARK: input

    /// Screenshot pixels (or points before any screenshot) to global screen points.
    private func toGlobal(sid: String, _ c: [Double]) throws -> CGPoint {
        guard c.count >= 2 else { throw fail("coordinate is [x, y].") }
        let g = grants[sid] ?? Grant()
        if g.shotDisplay == nil {
            let b = CGDisplayBounds(targetDisplay(g))
            return CGPoint(x: b.minX + c[0], y: b.minY + c[1])
        }
        guard let d = g.shotDisplay, CGDisplayBounds(d) == g.shotDisplayBounds, !g.shotDisplayBounds.isEmpty else {
            throw fail("The displays changed since the last screenshot; take a new screenshot before clicking.")
        }
        guard c[0] >= 0, c[1] >= 0, c[0] <= g.shotBounds.width * g.shotScale, c[1] <= g.shotBounds.height * g.shotScale else {
            throw fail("(\(Int(c[0])), \(Int(c[1]))) is outside the last screenshot.")
        }
        return CGPoint(x: g.shotBounds.minX + c[0] / g.shotScale, y: g.shotBounds.minY + c[1] / g.shotScale)
    }

    private func toImage(sid: String, global p: CGPoint) -> CGPoint {
        let g = grants[sid] ?? Grant()
        guard g.shotDisplay != nil else { return p }
        return CGPoint(x: (p.x - g.shotBounds.minX) * g.shotScale, y: (p.y - g.shotBounds.minY) * g.shotScale)
    }

    private func coord(_ args: [String: Any], _ key: String = "coordinate") -> [Double]? {
        guard let a = args[key] as? [Any] else { return nil }
        let xs = a.compactMap { number($0) }
        return xs.count == a.count ? xs : nil
    }

    /// The app in front must be granted, at a tier that allows the action.
    private func checkFront(sid: String, need: Tier) throws {
        guard AXIsProcessTrusted() else {
            throw fail("macOS has not allowed Clust to control the computer. Ask the user to turn on Clust in System Settings > Privacy & Security > Accessibility, then try again.")
        }
        let g = grants[sid] ?? Grant()
        guard let front = NSWorkspace.shared.frontmostApplication, let id = front.bundleIdentifier else {
            throw fail("No application is in front.")
        }
        guard let a = g.apps[id] else {
            throw fail("\(front.localizedName ?? id) is in front and is not granted for this session. Bring a granted app forward (open_application) or call request_access for it.")
        }
        try allows(a, need)
    }

    private func allows(_ a: (name: String, tier: Tier), _ need: Tier) throws {
        let rank: [Tier: Int] = [.read: 0, .click: 1, .full: 2]
        if (rank[a.tier] ?? 0) < (rank[need] ?? 2) {
            throw fail("\(a.name) is granted at tier \"\(a.tier.rawValue)\": \(a.tier == .read ? "visible only; use the browser tools for websites" : "left clicks only (no typing, keys, right or modifier clicks, drags or menu bar); run shell commands with Bash instead").")
        }
    }

    /// The window on top at a global point must belong to a granted app at a tier that allows the
    /// action. The menu bar belongs to the app in front, and only at tier full. Anything else there
    /// (Clust, the Dock, the desktop of an ungranted Finder, another app's window or menu) refuses.
    private func checkTarget(sid: String, at p: CGPoint, need: Tier) throws {
        let g = grants[sid] ?? Grant()
        guard let infos = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            throw fail("Cannot tell which window is at that point.")
        }
        // Front to back: the first window holding the point is the one a click reaches.
        for w in infos {
            guard let bd = w[kCGWindowBounds as String], let rect = CGRect(dictionaryRepresentation: bd as! CFDictionary), rect.contains(p) else { continue }
            if let alpha = w[kCGWindowAlpha as String] as? Double, alpha < 0.01 { continue }
            let pid = w[kCGWindowOwnerPID as String] as? pid_t ?? 0
            let owner = w[kCGWindowOwnerName as String] as? String ?? "another app"
            let layer = w[kCGWindowLayer as String] as? Int ?? 0
            if pid == ProcessInfo.processInfo.processIdentifier {
                throw fail("Clust's own window is at that point; it cannot be controlled.")
            }
            if let app = NSRunningApplication(processIdentifier: pid), let id = app.bundleIdentifier, let a = g.apps[id] {
                try allows(a, need)
                return
            }
            // The menu bar is drawn by the system for the app in front.
            if layer == Int(CGWindowLevelForKey(.mainMenuWindow)), let front = NSWorkspace.shared.frontmostApplication,
               let id = front.bundleIdentifier, let a = g.apps[id] {
                try allows(a, .full)
                return
            }
            throw fail("\(owner) is at that point and is not granted for this session; nothing was clicked.")
        }
        throw fail("No window is at that point; nothing was clicked.")
    }

    private func modifiers(_ s: String?) -> CGEventFlags {
        var f: CGEventFlags = []
        for p in (s ?? "").lowercased().split(whereSeparator: { $0 == "+" || $0 == " " }) {
            switch p {
            case "shift": f.insert(.maskShift)
            case "ctrl", "control": f.insert(.maskControl)
            case "alt", "option", "opt": f.insert(.maskAlternate)
            case "cmd", "command", "super", "meta", "win": f.insert(.maskCommand)
            case "fn": f.insert(.maskSecondaryFn)
            default: break
            }
        }
        return f
    }

    private func post(_ e: CGEvent?) { e?.post(tap: .cghidEventTap) }

    private func click(at p: CGPoint, button: CGMouseButton, count: Int, flags: CGEventFlags) {
        let (down, up): (CGEventType, CGEventType) = button == .left ? (.leftMouseDown, .leftMouseUp)
            : button == .right ? (.rightMouseDown, .rightMouseUp) : (.otherMouseDown, .otherMouseUp)
        post(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: button))
        for i in 1...count {
            let d = CGEvent(mouseEventSource: nil, mouseType: down, mouseCursorPosition: p, mouseButton: button)
            d?.setIntegerValueField(.mouseEventClickState, value: Int64(i))
            d?.flags = flags
            let u = CGEvent(mouseEventSource: nil, mouseType: up, mouseCursorPosition: p, mouseButton: button)
            u?.setIntegerValueField(.mouseEventClickState, value: Int64(i))
            u?.flags = flags
            post(d)
            post(u)
        }
    }

    private static let keyCodes: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15,
        "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29,
        "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44,
        "n": 45, "m": 46, ".": 47, "`": 50,
        "return": 36, "enter": 36, "tab": 48, "space": 49, "backspace": 51, "delete": 51, "escape": 53, "esc": 53,
        "forwarddelete": 117, "home": 115, "end": 119, "pageup": 116, "page_up": 116, "pagedown": 121, "page_down": 121,
        "left": 123, "right": 124, "down": 125, "up": 126,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
    ]

    /// "cmd+shift+a" -> key code and flags (xdotool-style names, as Claude's computer use writes them).
    private func parseCombo(_ s: String) throws -> (CGKeyCode, CGEventFlags) {
        let parts = s.split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let last = parts.last, !last.isEmpty else { throw fail("Empty key.") }
        let flags = modifiers(parts.dropLast().joined(separator: "+"))
        let k = last.lowercased().replacingOccurrences(of: "arrow", with: "")
        guard let code = Self.keyCodes[k] ?? Self.keyCodes[last] else { throw fail("Unknown key \"\(last)\".") }
        return (code, flags)
    }

    /// A combo in Claude.app's normal form: modifiers ordered ctrl, alt, shift, meta, then the key.
    private func normalCombo(_ s: String) -> (mods: [String], key: String) {
        let alias = ["meta": "meta", "super": "meta", "command": "meta", "cmd": "meta", "windows": "meta", "win": "meta",
                     "ctrl": "ctrl", "control": "ctrl", "lctrl": "ctrl", "rctrl": "ctrl", "shift": "shift", "lshift": "shift",
                     "rshift": "shift", "alt": "alt", "option": "alt", "opt": "alt"]
        let keys = ["esc": "escape", "del": "delete"]
        var mods: [String] = []
        var key = ""
        for raw in s.lowercased().split(separator: "+").map({ $0.trimmingCharacters(in: .whitespaces) }) where !raw.isEmpty {
            if let m = alias[raw] { if !mods.contains(m) { mods.append(m) } } else { key = keys[raw] ?? raw.replacingOccurrences(of: "arrow", with: "") }
        }
        let order = ["ctrl", "alt", "shift", "meta"]
        return (mods.sorted { (order.firstIndex(of: $0) ?? 9) < (order.firstIndex(of: $1) ?? 9) }, key)
    }

    /// Claude.app's rules: its macOS system combos need systemKeyCombos; paste reads the clipboard
    /// (clipboardRead), copy and cut write it (clipboardWrite).
    private func checkCombo(_ s: String, sid: String) throws {
        let (mods, key) = normalCombo(s)
        let full = (mods + (key.isEmpty ? [] : [key])).joined(separator: "+")
        let g = grants[sid] ?? Grant()
        if ComputerUseApps.systemCombos.contains(full) && !g.systemKeyCombos {
            throw fail("\(s) is a system key combination; it needs the systemKeyCombos grant (request_access with systemKeyCombos: true).")
        }
        let cmd = mods.contains("meta") || mods.contains("ctrl")
        if cmd && key == "v" && !g.clipboardRead { throw fail("\(s) pastes the clipboard; it needs the clipboardRead grant.") }
        if cmd && (key == "c" || key == "x") && !g.clipboardWrite { throw fail("\(s) writes the clipboard; it needs the clipboardWrite grant.") }
    }

    private func key(_ s: String, sid: String, down: Bool? = nil) throws {
        let (code, flags) = try parseCombo(s)
        if down != false { try checkCombo(s, sid: sid) }
        if down != false {
            let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)
            e?.flags = flags
            post(e)
        }
        if down != true {
            let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false)
            e?.flags = flags
            post(e)
        }
    }

    private func typeText(_ s: String, sid: String) async throws {
        for chunk in s.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            try checkFront(sid: sid, need: .full)
            if chunk.offset > 0 {
                post(CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: true))
                post(CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: false))
            }
            let utf16 = Array(String(chunk.element).utf16)
            var i = 0
            while i < utf16.count {
                // The app in front may change while typing: every chunk goes only to a granted one.
                try checkFront(sid: sid, need: .full)
                let part = Array(utf16[i..<min(i + 20, utf16.count)])
                let d = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)
                d?.keyboardSetUnicodeString(stringLength: part.count, unicodeString: part)
                let u = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false)
                u?.keyboardSetUnicodeString(stringLength: part.count, unicodeString: part)
                post(d)
                post(u)
                i += 20
                try await pause(0.008)
            }
        }
    }

    private func input(tool: String, args: [String: Any], sid: String) async throws -> String {
        switch tool {
        case "left_click", "double_click", "triple_click", "right_click", "middle_click":
            let flags = modifiers(args["text"] as? String)
            // Tier click allows a plain left click only (a modifier click opens links, jumps to code).
            let need: Tier = tool == "left_click" && flags.isEmpty ? .click : .full
            try checkFront(sid: sid, need: need)
            guard let c = coord(args) else { throw fail("coordinate is required.") }
            let p = try toGlobal(sid: sid, c)
            try checkTarget(sid: sid, at: p, need: need)
            let button: CGMouseButton = tool == "right_click" ? .right : tool == "middle_click" ? .center : .left
            let n = tool == "double_click" ? 2 : tool == "triple_click" ? 3 : 1
            click(at: p, button: button, count: n, flags: flags)
            try await pause(0.12)
            return "\(tool.replacingOccurrences(of: "_", with: " ")) at (\(Int(c[0])), \(Int(c[1]))). Take a screenshot to see the result."
        case "mouse_move":
            try checkFront(sid: sid, need: .click)
            guard let c = coord(args) else { throw fail("coordinate is required.") }
            let p = try toGlobal(sid: sid, c)
            let held = grants[sid]?.mouseHeld ?? false
            if held { try checkTarget(sid: sid, at: p, need: .full) }
            post(CGEvent(mouseEventSource: nil, mouseType: held ? .leftMouseDragged : .mouseMoved, mouseCursorPosition: p, mouseButton: .left))
            return "Moved the mouse to (\(Int(c[0])), \(Int(c[1])))."
        case "left_click_drag":
            try checkFront(sid: sid, need: .full)
            guard let c = coord(args) else { throw fail("coordinate is required.") }
            let to = try toGlobal(sid: sid, c)
            let from = try coord(args, "start_coordinate").map { try toGlobal(sid: sid, $0) } ?? (CGEvent(source: nil)?.location ?? to)
            try checkTarget(sid: sid, at: from, need: .full)
            try checkTarget(sid: sid, at: to, need: .full)
            post(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: from, mouseButton: .left))
            post(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: from, mouseButton: .left))
            for i in 1...12 {
                let t = CGFloat(i) / 12
                let p = CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)
                post(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: p, mouseButton: .left))
                try? await Task.sleep(nanoseconds: 12_000_000)
            }
            // The button is always let go, even past the deadline.
            post(CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: to, mouseButton: .left))
            return "Dragged to (\(Int(c[0])), \(Int(c[1])))."
        case "left_mouse_down":
            try checkFront(sid: sid, need: .full)
            if grants[sid]?.mouseHeld == true { throw fail("The left button is already held; call left_mouse_up first.") }
            let p = CGEvent(source: nil)?.location ?? .zero
            try checkTarget(sid: sid, at: p, need: .full)
            post(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: p, mouseButton: .left))
            grants[sid]?.mouseHeld = true
            return "Left button held."
        case "left_mouse_up":
            try checkFront(sid: sid, need: .click)
            let p = CGEvent(source: nil)?.location ?? .zero
            post(CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: p, mouseButton: .left))
            grants[sid]?.mouseHeld = false
            return "Left button released."
        case "scroll":
            try checkFront(sid: sid, need: .click)
            guard let c = coord(args) else { throw fail("coordinate is required.") }
            let p = try toGlobal(sid: sid, c)
            let amount = Int32(max(1, min(number(args["scroll_amount"]) ?? 3, 50)))
            let dir = args["scroll_direction"] as? String ?? "down"
            guard ["up", "down", "left", "right"].contains(dir) else { throw fail("scroll_direction must be 'up', 'down', 'left' or 'right'.") }
            try checkTarget(sid: sid, at: p, need: .click)
            post(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left))
            let (dy, dx): (Int32, Int32) = dir == "up" ? (amount, 0) : dir == "down" ? (-amount, 0) : dir == "left" ? (0, amount) : (0, -amount)
            post(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0))
            return "Scrolled \(dir) by \(amount) at (\(Int(c[0])), \(Int(c[1])))."
        case "type":
            try await typeText(args["text"] as? String ?? "", sid: sid)
            return "Typed \((args["text"] as? String ?? "").count) characters."
        case "key":
            try checkFront(sid: sid, need: .full)
            let k = args["text"] as? String ?? ""
            let n = max(1, min(Int(number(args["repeat"]) ?? 1), 100))
            for _ in 0..<n {
                try checkFront(sid: sid, need: .full)
                try key(k, sid: sid)
                try await pause(0.025)
            }
            return "Pressed \(k)\(n > 1 ? " \(n) times" : "")."
        case "hold_key":
            try checkFront(sid: sid, need: .full)
            let k = args["text"] as? String ?? ""
            let d = min(max(number(args["duration"]) ?? 1, 0), 30)
            try key(k, sid: sid, down: true)
            // Released even when the deadline cuts the hold short.
            try? await Task.sleep(nanoseconds: UInt64(max(0, min(d, deadline.timeIntervalSinceNow)) * 1_000_000_000))
            try key(k, sid: sid, down: false)
            return "Held \(k) for \(d) s."
        default:
            throw fail("Clust has no computer-use tool \(tool).")
        }
    }

    private func openApp(sid: String, name: String) async throws -> String {
        guard let r = resolve(name) else { throw fail("No application named \(name) on this Mac.") }
        guard grants[sid]?.apps[r.id] != nil else { throw fail("\(r.name) is not granted for this session; call request_access for it first.") }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: r.id) else { throw fail("Cannot find \(r.name) on disk.") }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        _ = try await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
        try? await Task.sleep(nanoseconds: 400_000_000)
        return "\(r.name) is open and in front."
    }

    private func batch(sid: String, actions: [[String: Any]]) async throws -> [[String: Any]] {
        var out: [[String: Any]] = []
        var log: [String] = []
        for (i, a) in actions.enumerated() {
            let name = (a["action"] as? String) ?? (a["tool"] as? String) ?? (a["type"] as? String) ?? ""
            guard !name.isEmpty, name != "computer_batch", name != "request_access" else {
                log.append("\(i + 1). \(name.isEmpty ? "(no action)" : name): not allowed in a batch")
                break
            }
            do {
                try alive()
                let r = try await run(tool: name, args: a, sid: sid)
                for c in r {
                    if c["type"] as? String == "image" { out.append(c) } else { log.append("\(i + 1). \(name): \(c["text"] as? String ?? "")") }
                }
            } catch {
                let m = (error as? CUError)?.message ?? error.localizedDescription
                log.append("\(i + 1). \(name): error: \(m) (stopped here)")
                stopped = true
                break
            }
        }
        out.append(["type": "text", "text": log.joined(separator: "\n")])
        return out
    }
}

/// Buttons of an access dialog shown without a window to attach to (no sheet, no modal loop).
@MainActor
final class AlertCloser: NSObject {
    static let shared = AlertCloser()
    var handlers: [ObjectIdentifier: (NSApplication.ModalResponse) -> Void] = [:]
    @objc func allow(_ b: NSButton) { close(b, .alertFirstButtonReturn) }
    @objc func deny(_ b: NSButton) { close(b, .alertSecondButtonReturn) }
    private func close(_ b: NSButton, _ r: NSApplication.ModalResponse) {
        if let w = b.window, let h = handlers.removeValue(forKey: ObjectIdentifier(w)) { h(r) }
    }
}
