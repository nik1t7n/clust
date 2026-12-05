import AppKit
import SwiftUI

/// Measurements for `tools/ax/t.sh parity` / `t.sh dump` (docs/TESTING.md).
///
/// Why (2026-12-03): "does Clust match Claude.app" was answered by eye from screenshots, one
/// agent at a time, and nothing kept the answer. The parity tool reads the expected values from
/// the extracted Claude.app and the actual ones from the running test copy; this file is the
/// copy's side. It exists only in test mode (`TestHooks.enabled`); the shipped app pays nothing.
///
/// What is measured, and what is only declared:
///  - frames: tagged views (`.parity("name")`) are measured live at dump time, in CSS px;
///  - pixels: the rendered colour just inside the left edge of every tagged frame;
///  - colours: the semantic colours the views use (`colors` below), resolved in both appearances;
///  - declared: numbers a view cannot report geometrically (corner radius). The call site passes
///    the constant the view itself uses; where the view has only a literal, the tag repeats it,
///    so a changed literal needs its tag changed too.
///
/// Add an item: tag the view (`.parity("area.thing")`), then add one line to ITEMS in
/// tools/ax/parity.py. Add a colour: one line in `colors` (CSS variable -> the NSColor Clust uses).
@MainActor
enum ParityProbe {
    /// Live probe views, weakly held: a lazy row's probe goes away with the row.
    static let probes = NSHashTable<ProbeNSView>.weakObjects()
    static var declared: [String: [String: Double]] = [:]

    /// CSS variable -> the colour Clust really draws for that role.
    static let colors: [(css: String, ns: NSColor)] = [
        ("--cds-surface-1", ClaudeTheme.bg100NS),
        ("--cds-surface-popover", ClaudeTheme.bg000NS),
        ("--df-sidebar-bg", ClaudeTheme.bg200NS),
        ("--cds-surface-panel", ClaudeTheme.bgPanelNS),
        ("--cds-bg-user-message", ClaudeTheme.bgUserBubbleNS),
        ("--cds-text-primary", ClaudeTheme.textPrimaryNS),
        ("--cds-text-secondary", ClaudeTheme.textSecondaryNS),
        ("--cds-text-muted", ClaudeTheme.textMutedNS),
        ("--cds-fill-accent", DT.C.cdsFillAccentNS),
        ("--cds-border-line-muted", ClaudeTheme.borderSubtleNS),
        ("--cds-border-strong", ClaudeTheme.borderMediumNS),
        ("--cds-fill-ghost-hover", ClaudeTheme.bg300NS),
        ("--cds-fill-card", ClaudeTheme.bgCodeNS),
        ("--cds-text-danger", ClaudeTheme.dangerNS),
        ("--cds-text-success", ClaudeTheme.successNS),
    ]

    /// One frame per name, read from the live view hierarchy at dump time (a GeometryReader's
    /// `.global` frame goes stale when a scroll view moves its content): the widest instance that
    /// shows in the window (the long user bubble is the one that shows the max width; rows of a
    /// list are all alike). Window points, top-left origin.
    private static func visibleFrames(in win: NSWindow) -> [String: CGRect] {
        let bounds = CGRect(origin: .zero, size: win.frame.size)
        var out: [String: CGRect] = [:]
        for v in probes.allObjects where v.window === win && !v.isHiddenOrHasHiddenAncestor {
            let w = v.convert(v.bounds, to: nil)
            let f = CGRect(x: w.minX, y: win.frame.height - w.maxY, width: w.width, height: w.height)
            guard f.width > 0, bounds.intersection(f).height > 8 else { continue }
            if let old = out[v.name], old.width >= f.width { continue }
            out[v.name] = f
            if !v.declared.isEmpty { declared[v.name] = v.declared }
        }
        return out
    }

    private static func hex(_ c: NSColor) -> String {
        guard let s = c.usingColorSpace(.sRGB) else { return "?" }
        func b(_ v: CGFloat) -> Int { Int((v * 255).rounded()) }
        return String(format: "#%02X%02X%02X%02X", b(s.redComponent), b(s.greenComponent), b(s.blueComponent), b(s.alphaComponent))
    }

    private static func resolved(_ c: NSColor, _ appearance: NSAppearance.Name) -> String {
        var out = "?"
        NSAppearance(named: appearance)?.performAsCurrentDrawingAppearance { out = hex(c) }
        return out
    }

    /// JSON for `dump`: frames and declared values (CSS px), rendered pixels, colours of both themes.
    static func dump(window win: NSWindow) -> String {
        let z = Double(UIZoom.factor)
        var root: [String: Any] = [
            "zoom": z,
            "appearance": win.effectiveAppearance.isDark ? "dark" : "light",
            "window": [Double(win.frame.width) / z, Double(win.frame.height) / z],
        ]
        var rep: NSBitmapImageRep?
        if let view = win.contentView?.superview ?? win.contentView, let r = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: r)
            rep = r
        }
        let scale = Double(rep?.pixelsWide ?? 0) / max(1, Double(win.frame.width))
        var frames: [String: Any] = [:]
        var pixels: [String: String] = [:]
        for (name, f) in visibleFrames(in: win) {
            frames[name] = ["x": f.minX / z, "y": f.minY / z, "w": f.width / z, "h": f.height / z].mapValues { Double($0) }
            // Just inside the left edge, mid height: past a corner radius of up to 12 pt, inside a 1 px border.
            let shown = f.intersection(CGRect(origin: .zero, size: win.frame.size))
            if let rep, shown.width > 8, shown.height > 8 {
                let px = Int((shown.minX + 4) * scale), py = Int(shown.midY * scale)
                if px >= 0, py >= 0, px < rep.pixelsWide, py < rep.pixelsHigh, let data = rep.bitmapData, rep.samplesPerPixel >= 3 {
                    // The stored components, as the PNG a `snap` writes holds them: `colorAt` converts
                    // out of the bitmap's device colour space and shifts every grey by a few levels.
                    let o = py * rep.bytesPerRow + px * rep.bitsPerPixel / 8
                    pixels[name] = String(format: "#%02X%02X%02XFF", data[o], data[o + 1], data[o + 2])
                }
            }
        }
        root["frames"] = frames
        root["pixels"] = pixels
        root["declared"] = declared
        var cols: [String: [String: String]] = ["dark": [:], "light": [:]]
        for (css, ns) in colors {
            cols["dark"]?[css] = resolved(ns, .darkAqua)
            cols["light"]?[css] = resolved(ns, .aqua)
        }
        root["colors"] = cols
        let data = (try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}

final class ProbeNSView: NSView {
    var name = ""
    var declared: [String: Double] = [:]
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// The same probe for an AppKit view (the AppKit feed draws its bubble and column itself): nil
    /// outside test mode, so the shipped app adds nothing. The owner sets its frame.
    @MainActor
    static func attach(_ name: String, to parent: NSView, declared: [String: Double] = [:]) -> ProbeNSView? {
        guard TestHooks.enabled else { return nil }
        let v = ProbeNSView()
        v.name = name
        v.declared = declared
        parent.addSubview(v)
        ParityProbe.probes.add(v)
        return v
    }
}

private struct ProbeAnchor: NSViewRepresentable {
    let name: String
    let declared: [String: Double]
    /// Fills what it is offered; without this SwiftUI asks AppKit's constraint engine for a fitting
    /// size on every layout pass (5 percent of a resize frame across the window's representables).
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ProbeNSView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: .zero)
    }
    func makeNSView(context: Context) -> ProbeNSView {
        let v = ProbeNSView()
        v.name = name
        v.declared = declared
        ParityProbe.probes.add(v)
        return v
    }
    func updateNSView(_ v: ProbeNSView, context: Context) { v.declared = declared }
}

private struct ParityTag: ViewModifier {
    let name: String
    let declared: [String: Double]

    func body(content: Content) -> some View {
        if TestHooks.enabled {
            content.background(ProbeAnchor(name: name, declared: declared))
        } else {
            content
        }
    }
}

extension View {
    /// Reports this view's live frame (and declared CSS-px numbers) to `t.sh dump` / `t.sh parity`.
    /// A no-op outside test mode. See ParityProbe.
    func parity(_ name: String, _ declared: [String: Double] = [:]) -> some View {
        modifier(ParityTag(name: name, declared: declared))
    }
}
