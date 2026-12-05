import AppKit
import SwiftUI

/// `t.sh tooltips`: every tooltip in the window checked the way a person would see it. For each control
/// with a tooltip that is on screen: the bubble's box is the box its text needs (same size at its own
/// size), it sits next to the control on the requested side or the flipped one, does not cover it and
/// stays inside the window; then one tip is really shown and the layer must put it where the geometry
/// said. Also counts system tooltips (`toolTip` on any view): those are the pale AppKit bubble that
/// Claude.app never shows. Why: docs/perf/tooltips.md.
@MainActor
enum TooltipAudit {
    static func run(_ win: NSWindow, _ arg: String = "") -> String {
        let center = TooltipCenter.shared
        guard let content = center.layer(in: win) else { return "err no tooltip layer" }
        if arg.hasPrefix("show ") {
            // tooltips show <text>: leave that tip on screen for a snap.
            let q = String(arg.dropFirst(5))
            guard let s = center.liveSources.first(where: { s in
                      s.text.contains(q) && s.view.flatMap { center.anchor(of: $0) }.map { content.bounds.intersects($0) } == true }),
                  let v = s.view, let a = center.anchor(of: v) else { return "err no tooltip \(q)" }
            center.show(TooltipCenter.Tip(id: UUID(), text: s.text, shortcut: s.shortcut, detail: s.detail, anchor: a, edge: s.edge, window: ObjectIdentifier(win)))
            return "ok anchor=\(fmt(a))"
        }
        let box = content.bounds.size
        var checked = 0, bad: [String] = []
        var firstTip: (TooltipCenter.Tip, CGRect)?
        var skipped: [String] = []
        for s in center.liveSources {
            if arg == "why", let v = s.view {
                let a = center.anchor(of: v)
                skipped.append("\(s.text.prefix(24)) win=\(v.window === win) hidden=\(v.isHiddenOrHasHiddenAncestor) vis=\(fmt(v.visibleRect)) anchor=\(a.map(fmt) ?? "nil")")
            }
            guard !s.text.isEmpty, let v = s.view, v.window === win, !v.isHiddenOrHasHiddenAncestor, !v.visibleRect.isEmpty,
                  let anchor = center.anchor(of: v), content.bounds.intersects(anchor) else { continue }
            checked += 1
            let name = s.text.replacingOccurrences(of: "\n", with: " ")
            let host = NSHostingController(rootView: TooltipBubble(text: s.text, shortcut: s.shortcut, detail: s.detail))
            let size = host.sizeThatFits(in: CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude))
            let again = host.sizeThatFits(in: size)
            if abs(again.width - size.width) > 0.5 || abs(again.height - size.height) > 0.5 {
                bad.append("\(name): box \(fmt(size)) vs text \(fmt(again))")
            }
            let f = TooltipGeometry.frame(size: size, anchor: anchor, edge: s.edge, container: box)
            if !content.bounds.insetBy(dx: -0.5, dy: -0.5).contains(f) { bad.append("\(name): outside window \(fmt(f))") }
            if f.insetBy(dx: 0.5, dy: 0.5).intersects(anchor) { bad.append("\(name): covers its control") }
            let gap: CGFloat
            switch s.edge {
            case .leading, .trailing: gap = max(f.minX - anchor.maxX, anchor.minX - f.maxX)
            default: gap = max(f.minY - anchor.maxY, anchor.minY - f.maxY)
            }
            if gap > 12.z { bad.append("\(name): \(Int(gap)) pt away from its control") }
            if firstTip == nil {
                firstTip = (TooltipCenter.Tip(id: UUID(), text: s.text, shortcut: s.shortcut, detail: s.detail, anchor: anchor, edge: s.edge, window: ObjectIdentifier(win)), f)
            }
        }
        if let (tip, f) = firstTip {
            center.show(tip)
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            content.layoutSubtreeIfNeeded()
            let p = center.placed
            if abs(p.minX - f.minX) > 1 || abs(p.minY - f.minY) > 1 || abs(p.width - f.width) > 1 {
                bad.append("live: drawn at \(fmt(p)), expected \(fmt(f))")
            }
            center.show(nil)
        }
        var system = 0
        var systemNames: [String] = []
        func walk(_ v: NSView) {
            if let t = v.toolTip, !t.isEmpty { system += 1; if systemNames.count < 5 { systemNames.append(t) } }
            v.subviews.forEach(walk)
        }
        if let root = win.contentView { walk(root) }
        if system > 0 { bad.append("system tooltips: \(system) (\(systemNames.joined(separator: " | ")))") }
        let lf = content.convert(content.bounds, to: nil)
        return (bad.isEmpty ? "ok" : "bad") + " checked=\(checked) sources=\(center.liveSources.count) bad=\(bad.count) layer=\(fmt(lf))"
            + (bad.isEmpty ? "" : "\n" + bad.prefix(40).joined(separator: "\n"))
            + (skipped.isEmpty ? "" : "\n" + skipped.joined(separator: "\n"))
    }

    private static func fmt(_ s: CGSize) -> String { "\(Int(s.width))x\(Int(s.height))" }
    private static func fmt(_ r: CGRect) -> String { "(\(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))x\(Int(r.height)))" }
}

/// The test copy's pointer for AppKit (`t.sh hover x y`): the copy's window ignores the real mouse, so
/// AppKit never sends its tracking areas mouseEntered/Exited/Moved. This walks every tracking area in
/// the window and sends what the window server would for a pointer at `p`: exited to the ones it left,
/// entered to the ones it reached, moved to those that ask for it. Generic: any AppKit view with a
/// tracking area reacts as for a real hand, with no per-view test wiring.
@MainActor
enum TestPointer {
    private static var inside: [ObjectIdentifier: (owner: NSResponder, area: NSTrackingArea)] = [:]

    static func move(to p: CGPoint?, in win: NSWindow) {
        guard let root = win.contentView?.superview ?? win.contentView else { return }
        let loc = p.map { NSPoint(x: $0.x, y: win.frame.height - $0.y) }
        var now: [ObjectIdentifier: (owner: NSResponder, area: NSTrackingArea)] = [:]
        var moved: [(NSResponder, NSView)] = []
        func walk(_ v: NSView) {
            guard !v.isHidden else { return }
            if let loc {
                let local = v.convert(loc, from: nil)
                for a in v.trackingAreas {
                    guard let owner = a.owner as? NSResponder else { continue }
                    let rect = a.options.contains(.inVisibleRect) ? v.visibleRect : a.rect
                    guard rect.contains(local) else { continue }
                    if a.options.contains(.mouseEnteredAndExited) { now[ObjectIdentifier(a)] = (owner, a) }
                    if a.options.contains(.mouseMoved) { moved.append((owner, v)) }
                }
            }
            v.subviews.forEach(walk)
        }
        walk(root)
        func event(_ type: NSEvent.EventType, _ a: NSTrackingArea?) -> NSEvent? {
            let at = loc ?? .zero
            if type == .mouseMoved {
                return NSEvent.mouseEvent(with: .mouseMoved, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: win.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)
            }
            return NSEvent.enterExitEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: win.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0,
                                          userData: nil)
        }
        for (k, e) in inside where now[k] == nil { if let ev = event(.mouseExited, e.area) { e.owner.mouseExited(with: ev) } }
        for (k, e) in now where inside[k] == nil { if let ev = event(.mouseEntered, e.area) { e.owner.mouseEntered(with: ev) } }
        if let ev = event(.mouseMoved, nil) { for (o, _) in moved { o.mouseMoved(with: ev) } }
        inside = now
    }
}
